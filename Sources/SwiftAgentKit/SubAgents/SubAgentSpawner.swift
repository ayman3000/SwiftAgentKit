//
//  SubAgentSpawner.swift
//  SwiftAgentKit
//
//  Builds child agents for `delegate_task` by cloning the parent's setup with
//  explicit deltas: tools minus excluded names, inherited confirmation/error
//  callbacks, fresh conversation/state, fresh ContextManager over the parent's
//  ArtifactStore, capped turns, and no further delegation (v1: one level deep).
//

import Foundation

/// An async counting gate that bounds how many sub-agents run at once.
///
/// The LLM backend is a single shared resource. Firing several sub-agents at a
/// single model in parallel (especially a cloud-hosted one) causes a
/// model-eviction reload storm — every request thrashes the others and they
/// all fail with load responses. Serializing sub-agent execution (limit 1)
/// makes each child hit a settled model; tool execution within a child still
/// runs freely. Raise the limit only when the backend genuinely serves
/// concurrent requests without thrashing.
public actor SubAgentGate {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(limit: Int) { self.limit = max(1, limit) }

    public func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        active += 1
    }

    public func release() {
        active -= 1
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}

/// Spawns and tracks sub-agents for a parent `Agent`.
///
/// Held by the parent when `AgentConfig.enableSubAgents` is on. Tracks live
/// children so `Agent.cancel()` can propagate into running sub-agent tools.
///
/// Constructed only by `Agent` when `enableSubAgents` is on; do not create directly.
public final class SubAgentSpawner: @unchecked Sendable {

    /// Tools a child never inherits: no recursive delegation, and memory/skill
    /// writes stay with the parent (children read memory via a prompt snapshot).
    public static let excludedToolNames: Set<String> = ["delegate_task", "remember", "learn_skill"]
    /// Tools that put an image in front of the model. Dropped for a child
    /// whose model cannot see (`AgentConfig.subAgentCanSeeImages`).
    public static let visionToolNames: Set<String> = ["view_image", "pdf_page_image", "mac_screenshot", "sim_screenshot"]

    /// Turn cap for children — a delegated task is bounded by design.
    public static let maxChildTurns = 15
    /// Turn cap for a background job: the long, separate ones (12-04).
    public static let maxBackgroundJobTurns = 30

    private unowned let parent: Agent
    private let lock = NSLock()
    private var liveChildren: [UUID: Agent] = [:]
    private var _cancelled = false

    /// Serializes sub-agent execution so parallel `delegate_task` calls don't
    /// thrash a single model backend. `DelegateTaskTool` acquires/releases it
    /// around each child run.
    public let gate: SubAgentGate
    /// Background jobs wait here, not at `gate`: a long job must never hold
    /// up a quick lookup the current reply is waiting for. Same limit.
    public let backgroundGate: SubAgentGate

    init(parent: Agent, concurrencyLimit: Int = 1) {
        self.parent = parent
        self.gate = SubAgentGate(limit: concurrencyLimit)
        self.backgroundGate = SubAgentGate(limit: concurrencyLimit)
    }

    /// Build a child agent per the inheritance rules in the sub-agents spec.
    /// Whether children run on a model of their own (so a failure there can
    /// fall back to the parent's).
    public var hasDedicatedModel: Bool { parent.config.subAgentProvider != nil }

    /// - Parameter onParentModel: ignore the dedicated sub-agent model and run
    ///   on the parent's provider, model and effort — the fallback when the
    ///   dedicated model failed.
    /// - Parameter background: a background job — its own, higher turn cap.
    public func makeChild(onParentModel: Bool = false, background: Bool = false) async -> Agent {
        // Ensure any fire-and-forget tool/skill registrations from the parent
        // have completed before we snapshot its registries.
        await parent.flushRegistrations()

        var config = parent.config
        let childCanSee = config.subAgentCanSeeImages
        // A dedicated sub-agent provider/model, when the app set one; the
        // parent's otherwise. Cleared on the child so a grandchild can't
        // inherit a stale pair (children can't spawn anyway).
        if !onParentModel {
            if let childProvider = config.subAgentProvider {
                config.provider = childProvider
                config.model = config.subAgentModel
            }
            if let effort = config.subAgentReasoningEffort { config.reasoningEffort = effort }
        }
        config.subAgentProvider = nil
        config.subAgentModel = nil
        config.subAgentReasoningEffort = nil
        config.enableSubAgents = false   // defense in depth vs. recursion
        // A child's prompt is built fresh, from current memory, on every
        // spawn; it runs one bounded task, so there is nothing to keep.
        config.freezeRunContext = false
        let cap = background ? config.maxBackgroundJobTurns : config.maxSubAgentTurns
        config.maxTurns = min(config.maxTurns, max(1, cap))
        config.backgroundJobs = nil
        config.tools = []                       // registered explicitly below

        var prompt = config.systemPrompt ?? ""
        prompt += """


        You are a sub-agent executing a delegated task. Your final message is \
        returned to the caller as data, not shown to a human — end with a \
        complete, self-contained answer containing the facts, paths, and \
        conclusions you found.
        """
        if !childCanSee {
            prompt += """


            You cannot view images: your model does not accept image input and \
            you have no image tools. If the task depends on a picture, diagram or \
            screenshot, say exactly that in your answer instead of trying.
            """
        }
        if let memoryStore = await parent.memoryStore {
            // A child works on the parent's project, so it sees the same
            // project memory — and, like the parent, no other project's.
            let block = await memoryStore.loadContextBlock(project: await parent.memoryProject)
            if !block.isEmpty {
                prompt += "\n\n" + block
            }
        }
        config.systemPrompt = prompt

        if let parentCM = config.contextManager {
            // Every setting, readIdentityParams included: without it a child's
            // sim_ui/mac_ui reads were never protected.
            config.contextManager = parentCM.childManager()
        }

        let child = Agent(config: config)
        // Flush the child's own fire-and-forget registrations (e.g. artifact
        // tools registered by ContextManager in Agent.init) before we snapshot
        // the parent's tool list — so the dedup filter below can see them.
        await child.flushRegistrations()
        await child.setLoadedToolGroups(await parent.loadedToolGroupIDs)

        // Direct actor calls (not Agent's fire-and-forget register) so the
        // child is fully wired when this method returns.
        let inherited = await parent.tools.allTools()
            .filter { !Self.excludedToolNames.contains($0.name) && !$0.isParentOnly }
            .filter { childCanSee || !Self.visionToolNames.contains($0.name) }
            // When the child has its own ContextManager it registers artifact_read /
            // artifact_search over the same shared store — skip the parent's copies.
            .filter { config.contextManager == nil || !["artifact_read", "artifact_search"].contains($0.name) }
        await child.tools.registerAll(inherited)
        // Sub-agents deliberately do NOT inherit skills. A child runs one bounded,
        // self-contained delegated task; matched skills would bloat its system
        // prompt (some skills are 6–28 KB), crowding a modest context window and
        // causing trim churn — which lost the child's working memory (turn-cap
        // loops, wrong answers) and, before the trim fix, emptied the request. The
        // parent keeps the skills; the child gets a lean, focused prompt.

        var childCallbacks = AgentCallbacks()
        if let parentCallbacks = await parent.callbacks {
            childCallbacks.onToolConfirmation = parentCallbacks.onToolConfirmation
            // The host's pre-execution checks (safety guards, change tracking)
            // must see a child's tool calls too, or delegation is a way around them.
            childCallbacks.beforeTool = parentCallbacks.beforeTool
            childCallbacks.onToolError = parentCallbacks.onToolError
            childCallbacks.onModelError = parentCallbacks.onModelError
            // verifyCompletion deliberately NOT inherited: the parent verifies
            // the overall goal; a child verifier would double-loop.
        }
        // Built-in minimal verifier (distinct from the parent's goal verifier):
        // reasoning-heavy models sometimes end a turn with reasoning only —
        // empty content, no tool calls — which would otherwise terminate the
        // delegation with "". Nudge until the child produces an actual answer
        // (bounded by maxVerificationRetries).
        childCallbacks.verifyCompletion = { _, answer, _ in
            answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? .unsatisfied(reason: "You returned an empty answer. Produce your final, self-contained answer now — it is returned to the caller as data.")
                : .satisfied
        }
        // A fresh child is always idle — this cannot throw.
        do {
            try await child.setCallbacks(childCallbacks)
        } catch {
            // A freshly constructed child is always idle; reaching here means the
            // invariant broke. Fail loudly in debug, and leave a trace in release.
            assertionFailure("SubAgentSpawner: fresh child rejected setCallbacks: \(error)")
        }
        return child
    }

    /// The agent this spawner belongs to — for a background job to hold.
    var parentAgent: Agent { parent }

    /// Track a live child so `cancelAll()` reaches it.
    func track(_ id: UUID, _ child: Agent) {
        lock.lock()
        liveChildren[id] = child
        let alreadyCancelled = _cancelled
        lock.unlock()
        // Close the cancel-vs-track race: if cancelAll() fired before this child
        // was registered, cancel it now so it does not run unguarded.
        if alreadyCancelled {
            child.markCancelled()              // synchronous, lock-guarded
            Task { await child.cancel() }      // propagate into child's run-loop
        }
    }

    /// Stop tracking a finished child.
    func untrack(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        liveChildren.removeValue(forKey: id)
    }

    /// Cancel every live child (called from `Agent.cancel()`).
    ///
    /// Sets `child.isCancelled` synchronously via `markCancelled()` (which is
    /// lock-guarded, nonisolated) so callers can observe cancellation without an
    /// async hop. The async `child.cancel()` task is still fired to trigger any
    /// in-flight run-loop cleanup (sub-agent spawner reset, etc.).
    public func cancelAll() {
        lock.lock()
        _cancelled = true
        let children = Array(liveChildren.values)
        lock.unlock()
        for child in children {
            child.markCancelled()              // synchronous, lock-guarded
            Task { await child.cancel() }      // propagate into child's run-loop
        }
    }

    /// Reset the cancellation flag so this spawner can be reused across runs.
    func resetCancellation() {
        lock.lock(); defer { lock.unlock() }
        _cancelled = false
    }
}
