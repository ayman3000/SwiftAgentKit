//
//  DelegateTaskTool.swift
//  SwiftAgentKit
//
//  Built-in tool that lets the model delegate a bounded task to a sub-agent.
//  Auto-registered when `AgentConfig.enableSubAgents` is on.
//

import Foundation

/// Delegates a self-contained task to a child agent and returns its final
/// answer as the tool result. Child events are wrapped in
/// `AgentEvent.subAgentEvent` and forwarded to the parent's observers.
public final class DelegateTaskTool: AgentTool, @unchecked Sendable {

    public let name = "delegate_task"

    /// Several in one reply run side by side: the spawner's gate holds them to
    /// the host's limit, and the file tools refuse to overwrite a file another
    /// agent changed.
    public var isConcurrencySafe: Bool { true }

    public var description: String {
        backgroundHost == nil ? Self.baseDescription : Self.baseDescription + "\n\n" + Self.backgroundDescription
    }

    static let backgroundDescription = """
    Background: with `background: true` the task runs as a background job and \
    this call returns at once — your reply can end and the person can keep \
    talking to you while it works. Its result arrives later as a message of \
    its own; you then tell the person what came back. Use it for long, \
    separate jobs nothing in your current reply needs, or when the person asks \
    to keep chatting meanwhile. Never wait or poll for a background job, and \
    never delegate the same job again because its result has not arrived yet. \
    Leave it off when you need the result to continue.
    """

    static let baseDescription = """
    Delegate a bounded, self-contained task to a sub-agent that runs it in a \
    fresh context and returns only its final answer. Use for multi-step side \
    tasks (research sweeps, multi-file analysis) whose intermediate steps you \
    don't need to see — they won't consume your context. The sub-agent has \
    your tools but cannot delegate further, and it sees NONE of this \
    conversation: put everything it needs in `prompt`.

    Several delegate_task calls in ONE reply run in parallel (as many at once \
    as the app allows; the rest wait their turn). Run tasks in parallel when \
    they are independent: separate research topics, separate analyses, or work \
    on files that don't overlap. Run them one after another, in separate \
    replies, when a task needs another's result or two tasks would change the \
    same files. For a mix, delegate the independent tasks together first, then \
    the dependent one with their results in its prompt. A reply that also \
    contains a tool that changes things runs one call at a time.

    If the sub-agent model cannot see images, describe any image yourself in the \
    prompt rather than asking the sub-agent to look at it. When a document \
    has been read with document_digest, give the sub-agent the notes path, \
    not the document.
    """

    public var parameters: ToolParameters {
        var properties: [String: ToolParameterProperty] = [
            "description": ToolParameterProperty(
                type: "string",
                description: "Short human-readable label for the task (3-8 words), shown in the UI."
            ),
            "prompt": ToolParameterProperty(
                type: "string",
                description: "The complete task for the sub-agent, including all context it needs."
            )
        ]
        if backgroundHost != nil {
            properties["background"] = ToolParameterProperty(
                type: "boolean",
                description: "Run as a background job: return at once and deliver the result later. Default false."
            )
        }
        return ToolParameters(properties: properties, required: ["description", "prompt"])
    }

    public var inputExamples: [String] { [
        #"""
        {"description": "Review data layer", "prompt": "Read every file under lib/services in /Users/me/proj and list correctness bugs. For each: file:line, what is wrong, why it matters, and how to confirm it. Report findings only; change nothing."}
        """#
    ] }

    private let spawner: SubAgentSpawner
    private let emit: @Sendable (AgentEvent) -> Void
    private let backgroundHost: (any BackgroundJobHost)?

    public init(spawner: SubAgentSpawner, emit: @Sendable @escaping (AgentEvent) -> Void,
                backgroundHost: (any BackgroundJobHost)? = nil) {
        self.spawner = spawner
        self.emit = emit
        self.backgroundHost = backgroundHost
    }

    public func execute(parameters: [String: Any]) async throws -> AgentToolResult {
        guard let label = parameters["description"] as? String, !label.isEmpty,
              let prompt = parameters["prompt"] as? String, !prompt.isEmpty
        else {
            return .error(
                toolCallId: "",
                toolName: name,
                message: "Error: `description` and `prompt` are both required."
            )
        }

        let id = UUID()

        if let host = backgroundHost, Self.flag(parameters["background"]) {
            // Held until the job ends: the spawner only knows its parent
            // unowned, and the host may replace the agent meanwhile.
            let parent = spawner.parentAgent
            host.startJob(id: id, label: label) { [self] in
                withExtendedLifetime(parent) {}
                let end = await self.runJob(id: id, label: label, prompt: prompt, background: true,
                                            emit: { [weak host] in host?.jobEvent($0) })
                withExtendedLifetime(parent) {}
                return end.outcome
            }
            return .success(toolCallId: "", toolName: name, result: """
                Started background job "\(label)". It is running now; its result will arrive \
                as a message of its own when it finishes. Don't wait for it — carry on, and \
                tell the person it has started.
                """)
        }
        return await runJob(id: id, label: label, prompt: prompt, background: false, emit: emit).result
    }

    /// `true`, "true" or 1 — models send booleans every way.
    static func flag(_ value: Any?) -> Bool {
        switch value {
        case let b as Bool: b
        case let s as String: ["true", "yes", "1"].contains(s.lowercased())
        case let n as NSNumber: n.boolValue
        default: false
        }
    }

    /// A finished job, as a tool result (foreground) and as an outcome (background).
    private struct JobEnd {
        let result: AgentToolResult
        let outcome: BackgroundJobOutcome
    }

    /// The whole job: its turn at the gate, the child, the fallback.
    private func runJob(id: UUID, label: String, prompt: String, background: Bool,
                        emit: @escaping @Sendable (AgentEvent) -> Void) async -> JobEnd {
        // Hold children to the host's limit (default 1): too many children on
        // one model backend cause a load-storm that fails them all. Acquire
        // the gate before spawning/running; release when done. Background
        // jobs have a gate of their own.
        let gate = background ? spawner.backgroundGate : spawner.gate
        await gate.acquire()
        defer { Task { await gate.release() } }
        if background, Task.isCancelled {
            emit(.subAgentStarted(id: id, label: label))
            emit(.subAgentFinished(id: id, summary: "stopped", failed: true))
            return JobEnd(result: .error(toolCallId: "", toolName: name, message: "Stopped."), outcome: .stopped)
        }

        emit(.subAgentStarted(id: id, label: label))
        // One try on the sub-agent model; if that model itself fails (not a
        // stop, not out of turns), one more on the parent's — a broken or
        // exhausted cheap model must not sink the task (model roles, 2026-09-26).
        var onParentModel = false
        while true {
            let child = await spawner.makeChild(onParentModel: onParentModel, background: background)
            emit(.subAgentModel(id: id, model: child.config.model, fellBack: onParentModel))
            let outcome = await runChild(child, id: id, prompt: prompt, tracked: !background, emit: emit)
            switch outcome {
            case .done(let end):
                return end
            case .failed(let error):
                let canFallBack = !onParentModel && spawner.hasDedicatedModel && !Self.isStop(error)
                if canFallBack {
                    let kind = await child.lastModelFailure ?? ModelFailureKind.of(error)
                    emit(.subAgentModelFailed(id: id, model: child.config.model,
                                              kind: kind,
                                              message: String(error.localizedDescription.prefix(600))))
                    onParentModel = true
                    continue
                }
                if background, Self.isStop(error) {
                    emit(.subAgentFinished(id: id, summary: "stopped", failed: true))
                    return JobEnd(result: .error(toolCallId: "", toolName: name, message: "Sub-agent stopped."),
                                  outcome: .stopped)
                }
                emit(.subAgentFinished(id: id, summary: "error: \(error.localizedDescription)", failed: true))
                return JobEnd(result: .error(toolCallId: "", toolName: name,
                                             message: "Sub-agent failed: \(error.localizedDescription)"),
                              outcome: .failed(error.localizedDescription))
            }
        }
    }

    private enum ChildOutcome { case done(JobEnd), failed(any Error) }

    /// A user stop or a cancelled parent is not a model failure — never retried.
    static func isStop(_ error: any Error) -> Bool {
        if error is CancellationError || Task.isCancelled { return true }
        if case AgentError.cancelled = error { return true }
        return false
    }

    /// `tracked`: reachable by the parent's Stop. A background job is not —
    /// it is stopped on its own, by cancelling the Task that runs it.
    private func runChild(_ child: Agent, id: UUID, prompt: String, tracked: Bool,
                          emit: @escaping @Sendable (AgentEvent) -> Void) async -> ChildOutcome {
        if tracked { spawner.track(id, child) }
        defer { if tracked { spawner.untrack(id) } }
        let forwarder = child.onEvent { [emit] event in
            emit(.subAgentEvent(id: id, event: event))
        }
        defer { child.removeObserver(forwarder) }
        do {
            // Task cancellation (parent stream cancelled mid-tool) must reach
            // the child's loop, not just this await.
            let answer = try await withTaskCancellationHandler {
                try await child.run(prompt)
            } onCancel: {
                child.markCancelled()
                Task { await child.cancel() }
            }
            let trimmed = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                emit(.subAgentFinished(id: id, summary: "(no answer)", failed: true))
                return .done(JobEnd(result: .error(toolCallId: "", toolName: name, message: "Sub-agent returned no answer."),
                                    outcome: .failed("It returned no answer.")))
            }
            emit(.subAgentFinished(id: id, summary: String(trimmed.prefix(200))))
            return .done(JobEnd(result: .success(toolCallId: "", toolName: name, result: trimmed),
                                outcome: .finished(trimmed)))
        } catch let error as AgentError {
            // Out of turns is NOT a failed task: the child did real work and may
            // have written its output already. Returning a bare error made the
            // parent re-delegate the same task again and again (observed
            // 2026-09-08: three children, seven minutes, nothing kept). Hand
            // back what it managed, clearly marked as partial.
            if case .maxTurnsReached(let turns) = error {
                let partial = Self.partialReport(child: child, turns: turns)
                emit(.subAgentFinished(id: id, summary: "partial (out of turns)"))
                return .done(JobEnd(result: .success(toolCallId: "", toolName: name, result: partial),
                                    outcome: .partial(partial)))
            }
            return .failed(error)
        } catch {
            return .failed(error)
        }
    }
}

// MARK: - Partial results

extension DelegateTaskTool {
    /// What a child that ran out of turns has to show for itself: its last
    /// words plus the tools it ran, so the parent can use the work (or read a
    /// file the child wrote) instead of delegating the same task again.
    static func partialReport(child: Agent, turns: Int) -> String {
        report(messages: child.conversation.messages, turns: turns)
    }

    /// Pure, for tests.
    static func report(messages: [AgentMessage], turns: Int) -> String {
        let lastText = messages.reversed()
            .first { $0.role == .assistant && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?
            .content.trimmingCharacters(in: .whitespacesAndNewlines)

        var tools: [String] = []
        for message in messages {
            for call in message.toolCalls ?? [] where !tools.contains(call.name) {
                tools.append(call.name)
            }
        }

        var out = "PARTIAL RESULT — the sub-agent used all \(turns) of its turns before finishing. "
        out += "This is not a failure to retry blindly: it did the work below, and may already have "
        out += "written its output to a file. Check what exists before delegating this task again; "
        out += "if you do re-delegate, narrow the scope.\n"
        if !tools.isEmpty { out += "\nTools it ran: \(tools.joined(separator: ", ")).\n" }
        if let lastText, !lastText.isEmpty {
            out += "\nIts last words:\n\(lastText.prefix(2000))\n"
        } else {
            out += "\nIt produced no text before running out.\n"
        }
        return out
    }
}
