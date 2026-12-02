//
//  AgentEvent.swift
//  SwiftAgentKit
//
//  Agent observability — generalized from lightweight UI logging callbacks
//  and request-summary tracking.
//

import Foundation
import LLMProviderKit

/// The outcome of a loop detection action.
///
public enum LoopEventAction: Sendable, Equatable {
    case nudged
    case stopped
}

/// Events emitted during the agent lifecycle.
///
/// Conform to `AgentObserver` and register an observer to receive these events.
/// This is the primary observability mechanism for SwiftAgentKit —
/// you get real-time visibility into every step of the agent loop.
///
public enum AgentEvent: Sendable {

    // MARK: - Lifecycle

    /// The agent started processing a query.
    case started(query: String)

    /// The agent finished processing (successfully or with error).
    case finished(summary: AgentRunSummary)

    /// The agent was cancelled.
    case cancelled

    // MARK: - Skills

    /// Skills were activated for the current query (progressive disclosure).
    case skillsActivated(names: [String])

    // MARK: - Planning

    /// The planner started generating a plan.
    case planningStarted

    /// The planner produced a plan.
    case planGenerated(steps: [String])

    /// A plan step's status changed.
    case planStepUpdated(index: Int, step: String, status: AgentPlanStepStatus)

    // MARK: - LLM Calls

    /// About to call the LLM provider.
    case llmCallStarted(turn: Int)

    /// The LLM provider returned a response.
    case llmCallCompleted(turn: Int, response: AgentLLMResponse)

    /// An LLM call failed and will be retried.
    case llmCallRetrying(turn: Int, attempt: Int, error: String)

    /// Falling back to a different provider.
    case providerFallback(from: String, to: String)

    // MARK: - Tool Execution

    /// The model requested tool calls.
    case toolCallsReceived([AgentToolCall])

    /// A tool is about to be executed.
    case toolExecutionStarted(call: AgentToolCall)

    /// A tool finished executing.
    case toolExecutionFinished(call: AgentToolCall, result: AgentToolResult)
    /// A read-only tool failed transiently and was run once more.
    /// `recovered`: the second attempt succeeded (the model saw only that).
    case toolCallRetried(call: AgentToolCall, firstError: String, recovered: Bool)

    /// A tool that requires confirmation is awaiting an approval decision.
    /// The decision itself is made via `AgentCallbacks.onToolConfirmation`;
    /// this event is informational (e.g. for surfacing a prompt in a UI).
    case toolConfirmationRequired(call: AgentToolCall)

    /// A tool call was skipped (duplicate in same turn).
    case toolCallSkippedDuplicate(call: AgentToolCall)

    // MARK: - Repair & Retry

    /// The repair-retry policy triggered a nudge.
    case repairRetryTriggered(errors: [AgentToolResult], attempt: Int)

    /// Plan continuation nudge.
    case planContinuationTriggered(pendingSteps: [String], attempt: Int)

    /// Goal verification found the task not yet complete; re-nudged to continue.
    case completionVerificationFailed(reason: String, attempt: Int)

    /// Goal verification hit a real blocker; the run stops early.
    case completionBlocked(reason: String)

    /// The loop detector found a repeated tool call. `.nudged` = a corrective message was
    /// injected; `.stopped` = the run was ended gracefully (paired with a `.finished`
    /// and a thrown `AgentError.loopDetected`).
    case loopDetected(signature: String, count: Int, action: LoopEventAction)

    // MARK: - Memory

    /// History was trimmed: `removedCount` messages left out (or deleted,
    /// by `reason`), `remainingCount` kept. `.overflow` is the signal to
    /// compact: the request no longer fits without leaving steps out.
    case historyTrimmed(removedCount: Int, remainingCount: Int, reason: HistoryTrimReason)

    /// The older part of the history was replaced by a summary.
    case contextCompacted(tokensBefore: Int, tokensAfter: Int, reason: CompactionReason)

    // MARK: - Streaming

    /// A streaming text chunk was received.
    case streamChunk(String)
    /// A delta of the model's separated reasoning arrived while streaming.
    /// Distinct from `streamChunk` — never answer text.
    case reasoningChunk(String)

    /// Streaming completed.
    case streamFinished

    // MARK: - Sub-agents

    /// A sub-agent run started (spawned via the `delegate_task` tool).
    case subAgentStarted(id: UUID, label: String)

    /// An event from a running sub-agent, wrapped and forwarded to the
    /// parent's observers. One level deep only — sub-agents cannot spawn
    /// sub-agents, so wrapped events are never themselves `subAgentEvent`.
    indirect case subAgentEvent(id: UUID, event: AgentEvent)

    /// Which model a sub-agent runs on — emitted right after `subAgentStarted`
    /// and again when its own model failed and it was re-run on the parent's
    /// (`fellBack`). nil = the provider's default model. Lets a host say who
    /// did the work, and bill it to the right model.
    case subAgentModel(id: UUID, model: String?, fellBack: Bool)

    /// A sub-agent's own model failed and it is about to be re-run on the
    /// parent's (a `subAgentModel` with `fellBack: true` follows). Carries why,
    /// so a host can say "key rejected" instead of a bare "failed" — an expired
    /// API key otherwise hides behind a silent fallback (2026-12-02).
    case subAgentModelFailed(id: UUID, model: String?, kind: ModelFailureKind, message: String)

    /// A sub-agent run finished; `summary` is a truncated form of its final answer.
    /// `failed` is true when the child errored or answered nothing — a host
    /// should not draw a tick beside the word "error".
    case subAgentFinished(id: UUID, summary: String, failed: Bool = false)

    // MARK: - Reasoning

    /// The model produced reasoning but no answer and no tool calls (a
    /// "mid-thought stop", common for GLM/Kimi via Ollama). The loop nudged it
    /// to continue — this is NOT a completion and does not consume
    /// verification retries.
    case reasoningOnlyContinuation(attempt: Int)
}

/// Why a model call failed, in the few kinds a person can act on.
public enum ModelFailureKind: String, Sendable, Equatable {
    /// 401/403: the key was refused — expired, revoked or wrong.
    case keyRejected
    /// 429: rate limit, or no credit left.
    case rateLimited
    /// The provider could not be reached.
    case noConnection
    /// Anything else; the message says what.
    case other

    /// Classifies the typed provider error; never guesses from free text.
    public static func of(_ error: any Error) -> ModelFailureKind {
        guard let llm = error as? LLMError else { return .other }
        switch llm {
        case .httpError(let code, _):
            if code == 401 || code == 403 { return .keyRejected }
            if code == 429 { return .rateLimited }
            return .other
        case .networkError: return .noConnection
        default: return .other
        }
    }
}

/// A summary of a completed agent run.
///
public struct AgentRunSummary: Sendable, Equatable {

    public let query: String
    public let totalTurns: Int
    public let toolsExecuted: Int
    public let toolErrors: Int
    public let planStepsTotal: Int
    public let planStepsCompleted: Int
    public let finalResponse: String
    public let elapsed: TimeInterval

    public init(
        query: String,
        totalTurns: Int,
        toolsExecuted: Int,
        toolErrors: Int,
        planStepsTotal: Int,
        planStepsCompleted: Int,
        finalResponse: String,
        elapsed: TimeInterval
    ) {
        self.query = query
        self.totalTurns = totalTurns
        self.toolsExecuted = toolsExecuted
        self.toolErrors = toolErrors
        self.planStepsTotal = planStepsTotal
        self.planStepsCompleted = planStepsCompleted
        self.finalResponse = finalResponse
        self.elapsed = elapsed
    }
}

/// Observer protocol — receive agent events in real time.
///
/// Usage:
/// ```swift
/// class MyObserver: AgentObserver {
///     func onEvent(_ event: AgentEvent) {
///         switch event {
///         case .started(let query): print("Agent started: \(query)")
///         case .streamChunk(let text): print(text, terminator: "")
///         // ...
///         default: break
///         }
///     }
/// }
/// let agent = Agent(provider: ollama)
/// agent.addObserver(MyObserver())
/// ```
///
public protocol AgentObserver: AnyObject, Sendable {
    func onEvent(_ event: AgentEvent)
}

/// A simple block-based observer.
///
public final class BlockObserver: AgentObserver {

    private let block: @Sendable (AgentEvent) -> Void

    public init(_ block: @Sendable @escaping (AgentEvent) -> Void) {
        self.block = block
    }

    public func onEvent(_ event: AgentEvent) {
        block(event)
    }
}
/// Why history was trimmed (`AgentEvent.historyTrimmed`).
public enum HistoryTrimReason: String, Sendable {
    /// Without a ContextManager: this call sends the stored history trimmed
    /// to fit the window. Nothing stored is deleted.
    case fitToWindow
    /// The message-count cap (`maxMessages`) deleted the oldest stored messages.
    case messageCap
    /// Without a ContextManager: the token budget deleted the oldest stored
    /// messages after a step.
    case tokenBudget
    /// With a ContextManager: the sifted request, tool definitions counted,
    /// passed `ContextManager.overflowFraction` of the window, so calls now
    /// leave out the oldest whole steps (stored history is kept). Emitted
    /// when that cut is set or moves, not on every call it holds. An app
    /// that compacts should compact on it.
    case overflow
}
