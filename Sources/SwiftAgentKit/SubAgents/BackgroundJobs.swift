//
//  BackgroundJobs.swift
//  SwiftAgentKit
//
//  Sub-agents that outlive the reply that started them. With a host set
//  (`AgentConfig.backgroundJobs`), `delegate_task` takes `background: true`:
//  the child is built as usual but handed to the host, and the tool returns
//  at once — the parent's run can end and the person keeps talking while the
//  job works. The host runs the job, owns its cancellation, and brings its
//  outcome back into the conversation when it is done.
//

import Foundation

/// How a background job ended.
public enum BackgroundJobOutcome: Sendable, Equatable {
    /// The child's final answer.
    case finished(String)
    /// The child ran out of turns; what it managed (see `DelegateTaskTool.report`).
    case partial(String)
    /// The child's model failed (after the fallback, when there is one).
    case failed(String)
    /// Cancelled — by the person, or by the host shutting down.
    case stopped
}

/// The app side of background jobs.
public protocol BackgroundJobHost: AnyObject, Sendable {
    /// Start a job. `run` does the whole job — waits its turn at the
    /// background gate, runs the child, falls back to the parent's model
    /// when the child's own fails — and returns how it ended. Cancelling the
    /// Task that runs it stops the child. The job keeps its parent agent
    /// alive until it ends, so the host may replace that agent meanwhile.
    ///
    /// Called from the tool, off the main actor; must return promptly.
    func startJob(id: UUID, label: String, run: @escaping @Sendable () async -> BackgroundJobOutcome)

    /// The job's events — `subAgentStarted / subAgentEvent / subAgentModel /
    /// subAgentModelFailed / subAgentFinished` with its `id`. Sent here, NOT to
    /// the parent's observers: the job outlives the run, and the host may
    /// have rebuilt the parent agent (and dropped its observers) by the time
    /// they arrive. From any thread.
    func jobEvent(_ event: AgentEvent)
}
