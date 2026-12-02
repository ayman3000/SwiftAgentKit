//
//  SubAgentTests.swift
//  SwiftAgentKit
//
//  Unit tests for sub-agent delegation: events, spawner inheritance rules,
//  DelegateTaskTool behavior — no network calls.
//

import Testing
import Foundation
import LLMProviderKit
import LLMProviderKitOllama
@testable import SwiftAgentKit

// MARK: - SubAgentSpawner inheritance rules

actor GateCounter { private(set) var n = 0; func bump() { n += 1 } }

@Test func testChildDoesNotInheritSkills() async throws {
    // Children run a focused delegated task and must stay lean — inheriting the
    // parent's skills would bloat the child's system prompt and starve its
    // context window.
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x")))
    await agent.registerSkill(AgentSkill(name: "big-skill", triggerKeywords: ["x"], instructions: String(repeating: "step ", count: 5000)))
    await agent.flushRegistrations()
    #expect(await agent.skillRegistry.allSkills().count == 1)   // parent has it

    let child = await SubAgentSpawner(parent: agent).makeChild()
    #expect(await child.skillRegistry.allSkills().isEmpty)      // child does not
}

@Test func testChildRunsOnTheSubAgentModelWhenSet() async throws {
    // Plan/verify on the strong model, execute on the cheap one: the child
    // takes `subAgentProvider`/`subAgentModel`, the parent keeps its own.
    let cheap = PlainAnswerProvider(text: "cheap")
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "strong"), model: "strong-1",
        subAgentProvider: cheap, subAgentModel: "cheap-1"))
    let child = await SubAgentSpawner(parent: agent).makeChild()
    #expect(child.config.model == "cheap-1")
    #expect(child.config.subAgentProvider == nil)
    #expect(agent.config.model == "strong-1")
    // Without a sub-agent pair the child inherits the parent's model.
    let plain = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"), model: "only"))
    #expect(await SubAgentSpawner(parent: plain).makeChild().config.model == "only")
}

@Test func testOutOfTurnsReturnsPartialWorkNotAFailure() {
    // A child that runs out of turns has usually written something; handing the
    // parent a bare error made it re-delegate the same task repeatedly.
    let messages: [AgentMessage] = [
        .user("Review widget consistency"),
        AgentMessage(role: .assistant, content: "Reading the widgets…",
                     toolCalls: [AgentToolCall(id: "1", name: "search_files")]),
        AgentMessage(role: .assistant, content: "Wrote 3 findings to naseem/reviews/2026-09-08/04-consistency.md",
                     toolCalls: [AgentToolCall(id: "2", name: "write_file")]),
    ]
    let report = DelegateTaskTool.report(messages: messages, turns: 15)
    #expect(report.hasPrefix("PARTIAL RESULT"))
    #expect(report.contains("all 15 of its turns"))
    #expect(report.contains("search_files, write_file"))
    #expect(report.contains("04-consistency.md"))
    #expect(report.contains("narrow the scope"))

    // Nothing said at all still explains itself.
    let silent = DelegateTaskTool.report(messages: [.user("x")], turns: 15)
    #expect(silent.contains("produced no text"))
}

@Test func testChildTurnCeilingIsConfigurable() async throws {
    // Default keeps the historical bound; a read-heavy child (reviewing a
    // codebase) needs more, so the app can raise it.
    let plain = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"), maxTurns: 100))
    #expect(await SubAgentSpawner(parent: plain).makeChild().config.maxTurns == SubAgentSpawner.maxChildTurns)

    let raised = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"),
                                           maxTurns: 100, maxSubAgentTurns: 40))
    #expect(await SubAgentSpawner(parent: raised).makeChild().config.maxTurns == 40)

    // Never more than the parent's own budget.
    let small = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"),
                                          maxTurns: 6, maxSubAgentTurns: 40))
    #expect(await SubAgentSpawner(parent: small).makeChild().config.maxTurns == 6)
}

@Test func testChildInheritsToolsMinusExcluded() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"),
        tools: [EchoTool(), DangerousTool()]))
    let spawner = SubAgentSpawner(parent: agent)
    let child = await spawner.makeChild()

    #expect(await child.tools.contains("echo"))
    #expect(await child.tools.contains("delete_everything"))
    #expect(await child.tools.contains("delegate_task") == false)
    #expect(await child.tools.contains("remember") == false)
    #expect(await child.tools.contains("learn_skill") == false)
}

/// A tool that only makes sense in the parent (the host's planner, say).
struct ParentOnlyTool: AgentTool {
    let name = "make_plan"
    let description = "Plan the task."
    let parameters = ToolParameters(properties: [:], required: [])
    var isParentOnly: Bool { true }
    func execute(parameters: [String: Any]) async throws -> AgentToolResult {
        .success(toolCallId: "", toolName: name, result: "plan")
    }
}

@Test func testChildDoesNotInheritParentOnlyTools() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"),
        tools: [EchoTool(), ParentOnlyTool()]))
    let child = await SubAgentSpawner(parent: agent).makeChild()

    #expect(await agent.tools.contains("make_plan"))
    #expect(await child.tools.contains("echo"))
    #expect(await child.tools.contains("make_plan") == false)
}

@Test func testChildInheritsGateNotVerifier() async throws {
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x")))
    let counter = GateCounter()
    let verifierCounter = GateCounter()
    var callbacks = AgentCallbacks()
    callbacks.onToolConfirmation = { _, _ in await counter.bump(); return false }
    callbacks.verifyCompletion = { _, _, _ in await verifierCounter.bump(); return .satisfied }
    try await agent.setCallbacks(callbacks)

    let child = await SubAgentSpawner(parent: agent).makeChild()

    let gate = try #require(await child.callbacks?.onToolConfirmation)
    let call = AgentToolCall(name: "delete_everything")
    let context = ToolContext(callId: call.id, toolName: call.name, parameters: [:], state: child.state)
    let approved = await gate(call, context)
    #expect(approved == false)
    #expect(await counter.n == 1)                       // parent's handler ran

    // The child carries the BUILT-IN empty-answer verifier, not the parent's
    // goal verifier: non-empty answers satisfy it, empty answers get nudged,
    // and the parent's verifier is never invoked.
    let verifier = try #require(await child.callbacks?.verifyCompletion)
    let onAnswer = await verifier("q", "a real answer", child.state)
    let onEmpty = await verifier("q", "   \n", child.state)
    #expect({ if case .satisfied = onAnswer { return true }; return false }())
    #expect({ if case .unsatisfied = onEmpty { return true }; return false }())
    #expect(await verifierCounter.n == 0)               // parent's verifier NOT inherited
}

@Test func testChildFreshConversationAndCappedTurns() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"),
        systemPrompt: "You are Naseem.",
        maxTurns: 40))
    agent.conversation.append(.user("parent history"))
    let child = await SubAgentSpawner(parent: agent).makeChild()

    #expect(child.config.maxTurns == 15)
    #expect(child.config.enableSubAgents == false)
    #expect(child.conversation.messages.filter { $0.role == .user }.isEmpty)
    // Child system prompt keeps the parent base and adds the sub-agent preamble.
    #expect(child.config.systemPrompt?.contains("You are Naseem.") == true)
    #expect(child.config.systemPrompt?.contains("sub-agent") == true)
}

@Test func testChildContextManagerSharesArtifactStore() async throws {
    let parentCM = ContextManager()
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"),
        contextManager: parentCM))
    let child = await SubAgentSpawner(parent: agent).makeChild()

    let childCM = try #require(child.config.contextManager)
    #expect(childCM !== parentCM)                                   // fresh manager
    #expect(childCM.store === parentCM.store)                       // shared store
    #expect(await child.tools.contains("artifact_read"))
}

@Test func testCancelAllCancelsTrackedChildren() async throws {
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x")))
    let spawner = SubAgentSpawner(parent: agent)
    let child = await spawner.makeChild()
    spawner.track(UUID(), child)

    spawner.cancelAll()
    #expect(child.isCancelled)
}

@Test func testTrackAfterCancelAllCancelsChildImmediately() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"), enableSubAgents: true))
    let spawner = try #require(agent.subAgentSpawner)
    spawner.cancelAll()                       // cancel lands before the child is tracked
    let child = await spawner.makeChild()
    spawner.track(UUID(), child)
    #expect(child.isCancelled)                // late-tracked child is cancelled on arrival
}

// MARK: - Event cases

@Test func testSubAgentEventCasesExist() {
    let id = UUID()
    let started = AgentEvent.subAgentStarted(id: id, label: "research task")
    let wrapped = AgentEvent.subAgentEvent(id: id, event: .started(query: "inner"))
    let finished = AgentEvent.subAgentFinished(id: id, summary: "done")

    if case .subAgentStarted(let eid, let label) = started {
        #expect(eid == id)
        #expect(label == "research task")
    } else { Issue.record("expected subAgentStarted") }

    if case .subAgentEvent(let eid, let inner) = wrapped {
        #expect(eid == id)
        if case .started(let query) = inner { #expect(query == "inner") }
        else { Issue.record("expected wrapped .started") }
    } else { Issue.record("expected subAgentEvent") }

    if case .subAgentFinished(let eid, let summary, _) = finished {
        #expect(eid == id)
        #expect(summary == "done")
    } else { Issue.record("expected subAgentFinished") }
}

// MARK: - DelegateTaskTool registration & recursion guard

@Test func testEnableSubAgentsRegistersDelegateTool() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"),
        tools: [EchoTool()],
        enableSubAgents: true))
    // Registration goes through Agent.register (fire-and-forget); flush the
    // pending registration tasks so the registry check is deterministic.
    await agent.flushRegistrations()
    #expect(await agent.tools.contains("delegate_task"))

    let child = await (try #require(agent.subAgentSpawner)).makeChild()
    #expect(child.config.enableSubAgents == false)
    #expect(await child.tools.contains("delegate_task") == false)
    #expect(child.subAgentSpawner == nil)
}

@Test func testDelegateToolRequiresBothParameters() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"), enableSubAgents: true))
    let spawner = try #require(agent.subAgentSpawner)
    let tool = DelegateTaskTool(spawner: spawner, emit: { _ in })

    let missing = try await tool.execute(parameters: ["description": "only a label"])
    #expect(missing.isError)
    #expect(missing.result.contains("`description`"))
    #expect(missing.result.contains("`prompt`"))
}

@Test func testParentCancelReachesLiveChildren() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"), enableSubAgents: true))
    let spawner = try #require(agent.subAgentSpawner)
    let child = await spawner.makeChild()
    spawner.track(UUID(), child)

    await agent.cancel()
    #expect(child.isCancelled)
}

// MARK: - End-to-end (scripted provider)

/// Returns scripted responses in order. Parent and child share the instance;
/// calls are sequential (parent turn → child turns → parent turn), so a flat
/// script drives the whole nested run.
final class SequenceProvider: LLMProvider, @unchecked Sendable {
    enum Step {
        case text(String)
        case toolCall(name: String, arguments: String)
        /// Empty content with separated reasoning — the GLM/Kimi "mid-thought
        /// stop" shape (Ollama `thinking` field, surfaced as `reasoning`).
        case reasoningOnly(String)
    }

    static let name = "sequence-mock"
    static let providerName = "sequence-mock"
    let configuration = LLMProviderConfiguration(
        name: SequenceProvider.providerName, baseURL: URL(string: "inproc://x")!)

    private let lock = NSLock()
    private var steps: [Step]

    init(steps: [Step]) { self.steps = steps }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let step: Step = lock.withLock {
            steps.isEmpty ? Step.text("(script exhausted)") : steps.removeFirst()
        }
        switch step {
        case .text(let text):
            return LLMResponse(text: text, finishReason: .stop,
                               request: request, providerName: Self.providerName)
        case .toolCall(let name, let arguments):
            return LLMResponse(
                text: "", finishReason: .toolCalls,
                toolCalls: [LLMToolCall(id: UUID().uuidString, name: name, arguments: arguments)],
                request: request, providerName: Self.providerName)
        case .reasoningOnly(let thinking):
            return LLMResponse(text: "", reasoning: thinking, finishReason: .stop,
                               request: request, providerName: Self.providerName)
        }
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let response = try await self.complete(request)
                if !response.text.isEmpty { continuation.yield(.text(response.text)) }
                continuation.yield(.finish(reason: .stop, usage: nil))
                continuation.finish()
            }
        }
    }
}

/// Thread-safe event recorder.
final class EventRecorder: AgentObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentEvent] = []
    var events: [AgentEvent] { lock.lock(); defer { lock.unlock() }; return _events }
    func onEvent(_ event: AgentEvent) { lock.lock(); _events.append(event); lock.unlock() }
}

private let delegateArgs = #"{"description": "echo task", "prompt": "answer the sub-question"}"#

@Test func testDelegateTaskEndToEnd() async throws {
    let provider = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 1
        .text("CHILD ANSWER"),                                      // child turn 1
        .text("final: composed from child")                         // parent turn 2
    ])
    let agent = Agent(config: AgentConfig(
        provider: provider, maxTurns: 6, tools: [EchoTool()], enableSubAgents: true))
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run("do the big task")
    #expect(answer.contains("final: composed from child"))

    var startedLabel: String?
    var finishedSummary: String?
    var wrappedCount = 0
    for event in recorder.events {
        switch event {
        case .subAgentStarted(_, let label): startedLabel = label
        case .subAgentFinished(_, let summary, _): finishedSummary = summary
        case .subAgentEvent: wrappedCount += 1
        default: break
        }
    }
    #expect(startedLabel == "echo task")
    #expect(finishedSummary == "CHILD ANSWER")
    #expect(wrappedCount > 0)   // child lifecycle events were forwarded
}

@Test func testDelegateTaskEmptyAnswerIsToolError() async throws {
    let provider = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 1
        // Child is PERSISTENTLY empty: initial turn + 3 empty-answer nudges
        // (maxVerificationRetries) — only then does the child give up with ""
        // and the delegation surface the "no answer" tool error.
        .text(""),                                                  // child turn 1
        .text(""),                                                  // child turn 2 (after nudge 1)
        .text(""),                                                  // child turn 3 (after nudge 2)
        .text(""),                                                  // child turn 4 (after nudge 3, cap reached)
        .text("first reply after tool error"),                      // parent turn 2 (no tool calls) — repair-retry sees the tool error and nudges
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 3 — retries after repair nudge
        .text("CHILD ANSWER AFTER RETRY"),                          // child: second attempt succeeds
        .text("recovered WITH the child")                           // parent turn 4 — final answer after retry succeeds
    ])
    let agent = Agent(config: AgentConfig(
        provider: provider, maxTurns: 6,
        tools: [EchoTool()], enableSubAgents: true))
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run("do it")
    #expect(answer.contains("recovered"))

    let errorResults = recorder.events.compactMap { event -> AgentToolResult? in
        if case .toolExecutionFinished(let call, let result) = event,
           call.name == "delegate_task" { return result }
        return nil
    }
    #expect(errorResults.first?.isError == true)
    #expect(errorResults.first?.result.contains("no answer") == true)
}

@Test func testChildEmptyAnswerIsNudgedToRetry() async throws {
    // Reasoning-heavy models (GLM/Kimi via Ollama) sometimes end a turn with
    // reasoning only — empty content, no tool calls. The child's built-in
    // empty-answer verifier must nudge it to produce a real answer instead of
    // terminating the delegation with "".
    let provider = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 1
        .text(""),                                                  // child turn 1: reasoning-only stop (empty)
        .text("real child answer"),                                 // child turn 2: after empty-answer nudge
        .text("final: built on the child")                          // parent turn 2
    ])
    let agent = Agent(config: AgentConfig(
        provider: provider, maxTurns: 6,
        tools: [EchoTool()], enableSubAgents: true))
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run("do it")
    #expect(answer.contains("final: built on the child"))

    let delegateResults = recorder.events.compactMap { event -> AgentToolResult? in
        if case .toolExecutionFinished(let call, let result) = event,
           call.name == "delegate_task" { return result }
        return nil
    }
    #expect(delegateResults.first?.isError == false)
    #expect(delegateResults.first?.result == "real child answer")

    let finishedSummaries = recorder.events.compactMap { event -> String? in
        if case .subAgentFinished(_, let summary, _) = event { return summary }
        return nil
    }
    #expect(finishedSummaries.first == "real child answer")
}

/// Fails `failures` times with a transient error, then delegates to scripted steps.
final class FlakyProvider: LLMProvider, @unchecked Sendable {
    static let name = "flaky-mock"
    static let providerName = "flaky-mock"
    let configuration = LLMProviderConfiguration(
        name: FlakyProvider.providerName, baseURL: URL(string: "inproc://x")!)
    private let lock = NSLock()
    private var failuresLeft: Int
    private let error: Error
    private let inner: SequenceProvider

    init(failures: Int, error: Error = LLMError.providerError("transient upstream failure"),
         then steps: [SequenceProvider.Step]) {
        self.failuresLeft = failures
        self.error = error
        self.inner = SequenceProvider(steps: steps)
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let shouldFail: Bool = lock.withLock {
            if failuresLeft > 0 { failuresLeft -= 1; return true }
            return false
        }
        if shouldFail { throw error }
        return try await inner.complete(request)
    }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamChunk, Error> {
        inner.stream(request)
    }
}

@Test func testTransientLLMErrorsAreRetriedWithBackoff() async throws {
    // Two transient failures, then a real answer: the loop must retry (with
    // backoff) instead of aborting the run on the first provider error.
    let provider = FlakyProvider(failures: 2, then: [.text("answer after retries")])
    let agent = Agent(config: AgentConfig(provider: provider, maxTurns: 4, tools: [EchoTool()]))
    await agent.setLlmRetryBaseDelay(0.01)   // fast backoff for tests
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run("do it")
    #expect(answer.contains("answer after retries"))

    let retryAttempts = recorder.events.compactMap { event -> Int? in
        if case .llmCallRetrying(_, let attempt, _) = event { return attempt }
        return nil
    }
    #expect(retryAttempts == [1, 2])
}

@Test func testRetryClassifierFailsFastOnPermanentErrors() {
    // Permanent client errors must NOT be retried (they'd only stall the run).
    #expect(Agent.isRetryableLLMError(LLMError.httpError(400, nil)) == false)
    #expect(Agent.isRetryableLLMError(LLMError.httpError(404, nil)) == false)
    #expect(Agent.isRetryableLLMError(LLMError.httpError(401, nil)) == false)
    #expect(Agent.isRetryableLLMError(LLMError.invalidRequest("bad")) == false)
    #expect(Agent.isRetryableLLMError(LLMError.unsupportedOperation("x")) == false)
    // Transient failures ARE retried.
    #expect(Agent.isRetryableLLMError(LLMError.httpError(429, nil)) == true)   // rate limit
    #expect(Agent.isRetryableLLMError(LLMError.httpError(503, nil)) == true)   // server
    #expect(Agent.isRetryableLLMError(LLMError.networkError("timeout")) == true)
    #expect(Agent.isRetryableLLMError(LLMError.invalidResponse("ollama load")) == true)
    #expect(Agent.isRetryableLLMError(LLMError.providerError("upstream")) == true)
}

@Test func testQuotaExhausted429IsNotRetried() {
    // A quota-exhausted 429 resets in HOURS (observed live: ChatGPT Plus
    // "usage_limit_reached", resets_in_seconds:10654) — backing off for
    // seconds only wastes ~30s per message. Rate-limit 429s (no quota
    // marker) stay retryable.
    let codexBody = Data(#"{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached","plan_type":"plus","resets_in_seconds":10654}}"#.utf8)
    #expect(Agent.isRetryableLLMError(LLMError.httpError(429, codexBody)) == false)
    #expect(Agent.isRetryableLLMError(LLMError.httpError(429, Data(#"{"error":{"type":"insufficient_quota"}}"#.utf8))) == false)
    // Same markers via providerError (some providers wrap the body).
    #expect(Agent.isRetryableLLMError(LLMError.providerError("Codex inference HTTP 429: usage_limit_reached")) == false)
    // Plain 429 with no quota marker: still a transient rate blip.
    #expect(Agent.isRetryableLLMError(LLMError.httpError(429, Data(#"{"error":"slow down"}"#.utf8))) == true)
}

@Test func testPermanentErrorNotRetried() async throws {
    // A 400 must surface immediately without cycling through retries.
    let provider = FlakyProvider(failures: 10, error: LLMError.httpError(400, nil), then: [.text("never")])
    let agent = Agent(config: AgentConfig(provider: provider, maxTurns: 4, tools: [EchoTool()]))
    await agent.setLlmRetryBaseDelay(0.01)
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    await #expect(throws: AgentError.self) { _ = try await agent.run("do it") }
    let retries = recorder.events.filter { if case .llmCallRetrying = $0 { return true }; return false }.count
    #expect(retries == 0)   // failed fast, no retries
}

@Test func testPersistentLLMErrorStillThrowsAfterRetries() async throws {
    let provider = FlakyProvider(failures: 10, then: [.text("never reached")])
    let agent = Agent(config: AgentConfig(provider: provider, maxTurns: 4, tools: [EchoTool()]))
    await agent.setLlmRetryBaseDelay(0.01)
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    await #expect(throws: AgentError.self) {
        _ = try await agent.run("do it")
    }
    let retryCount = recorder.events.filter {
        if case .llmCallRetrying = $0 { return true }; return false
    }.count
    #expect(retryCount == 5)   // capped at maxLLMRetries, then the error surfaces
}

@Test func testReasoningOnlyTurnAutoContinues() async throws {
    // A turn with empty content but non-empty reasoning is "mid-thought", not
    // "done" — the loop must continue instead of returning "".
    let provider = SequenceProvider(steps: [
        .reasoningOnly("let me think about this"),
        .text("done answer")
    ])
    let agent = Agent(config: AgentConfig(provider: provider, maxTurns: 6, tools: [EchoTool()]))
    let answer = try await agent.run("do the thing")
    #expect(answer.contains("done answer"))
}

@Test func testChildSurvivesMoreReasoningTurnsThanVerifierRetries() async throws {
    // GLM's real failure shape: SEVERAL consecutive reasoning-only stops.
    // 5 of them exceed maxVerificationRetries (3) — the empty-answer verifier
    // alone cannot save this; reasoning-aware continuation must, without
    // consuming the verifier budget.
    let provider = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 1
        .reasoningOnly("thinking 1"),                               // child turns 1-5:
        .reasoningOnly("thinking 2"),                               // mid-thought stops
        .reasoningOnly("thinking 3"),
        .reasoningOnly("thinking 4"),
        .reasoningOnly("thinking 5"),
        .text("real child answer after thinking"),                  // child turn 6
        .text("final: composed from child")                         // parent turn 2
    ])
    let agent = Agent(config: AgentConfig(
        provider: provider, maxTurns: 20,
        tools: [EchoTool()], enableSubAgents: true))
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run("do the big task")
    #expect(answer.contains("final: composed from child"))

    let delegateResults = recorder.events.compactMap { event -> AgentToolResult? in
        if case .toolExecutionFinished(let call, let result) = event,
           call.name == "delegate_task" { return result }
        return nil
    }
    #expect(delegateResults.first?.isError == false)
    #expect(delegateResults.first?.result == "real child answer after thinking")
}

@Test func testSubAgentGateSerializesExecution() async throws {
    // With limit 1, a second acquire must block until the first releases.
    let gate = SubAgentGate(limit: 1)
    await gate.acquire()

    let secondAcquired = LockedBool()
    let task = Task { await gate.acquire(); secondAcquired.set(true) }
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(secondAcquired.value == false)   // blocked while first holds the gate

    await gate.release()
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(secondAcquired.value == true)    // proceeds once released
    await gate.release()
    _ = await task.value
}

final class LockedBool: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    func set(_ b: Bool) { lock.lock(); v = b; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
}

// MARK: - Live integration (SAK_LIVE_TESTS=1, local Ollama with glm-5.2:cloud)

@Test(.enabled(if: ProcessInfo.processInfo.environment["SAK_LIVE_TESTS"] == "1"))
func liveDelegateTask() async throws {
    let provider = OllamaProvider(configuration: OllamaProvider.local(model: "glm-5.2:cloud"))
    let agent = Agent(config: AgentConfig(
        provider: provider,
        model: "glm-5.2:cloud",
        systemPrompt: "You are a helpful assistant. Use delegate_task for the research step.",
        maxTurns: 8,
        tools: [EchoTool()],
        enableSubAgents: true))
    let recorder = EventRecorder()
    agent.addObserver(recorder)

    let answer = try await agent.run(
        "Delegate this to a sub-agent: use the echo tool to echo the word " +
        "'pineapple', then report what it returned. Then tell me the sub-agent's answer.")

    #expect(answer.lowercased().contains("pineapple"))
    let sawStart = recorder.events.contains { if case .subAgentStarted = $0 { return true }; return false }
    let sawFinish = recorder.events.contains { if case .subAgentFinished = $0 { return true }; return false }
    #expect(sawStart)
    #expect(sawFinish)
}

// MARK: - A child only gets tools its model can use

private struct ViewImageStub: AgentTool {
    let name = "view_image"
    let description = "stub"
    let parameters = ToolParameters(properties: [:], required: [])
    func execute(parameters: [String: Any]) async throws -> AgentToolResult { .success(toolCallId: "", toolName: name, result: "") }
}

@Test func testChildWithoutVisionDoesNotInheritImageToolsAndIsToldSo() async throws {
    var config = AgentConfig(provider: PlainAnswerProvider(text: "x"), tools: [EchoTool(), ViewImageStub()])
    config.subAgentCanSeeImages = false
    let parent = Agent(config: config)          // the spawner holds its parent unowned
    let child = await SubAgentSpawner(parent: parent).makeChild()
    #expect(await child.tools.contains("echo"))
    #expect(await child.tools.contains("view_image") == false)
    #expect(child.config.systemPrompt?.contains("cannot view images") == true)
}

@Test func testChildWithVisionKeepsImageTools() async throws {
    let config = AgentConfig(provider: PlainAnswerProvider(text: "x"), tools: [EchoTool(), ViewImageStub()])
    let parent = Agent(config: config)
    let child = await SubAgentSpawner(parent: parent).makeChild()
    #expect(await child.tools.contains("view_image"))
    #expect(child.config.systemPrompt?.contains("cannot view images") != true)
}

// MARK: - Stop must not wait for a busy actor

/// The Stop button's problem: `cancel()` is actor-isolated, so it queues
/// behind whatever the agent is already doing. `requestCancel()` sets the
/// flag from outside, with no await at all.
@Test func testRequestCancelSetsTheFlagWithoutAwaitingTheActor() async throws {
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"), tools: [EchoTool()]))
    #expect(agent.isCancelled == false)
    agent.requestCancel()                       // no await, from a nonisolated context
    #expect(agent.isCancelled, "the flag is readable immediately after the synchronous call")
}

// MARK: - Sub-agent effort, reported model, fallback (model roles, 2026-09-26)

@Test func testChildUsesTheSubAgentEffortWhenSet() async throws {
    let agent = Agent(config: AgentConfig(
        provider: PlainAnswerProvider(text: "x"), model: "strong-1", reasoningEffort: .high,
        subAgentProvider: PlainAnswerProvider(text: "c"), subAgentModel: "cheap-1",
        subAgentReasoningEffort: .low))
    #expect(await SubAgentSpawner(parent: agent).makeChild().config.reasoningEffort == .low)
    // Unset: the child keeps the parent's effort.
    let same = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"), reasoningEffort: .high))
    #expect(await SubAgentSpawner(parent: same).makeChild().config.reasoningEffort == .high)
    // Falling back to the parent's model also takes the parent's effort.
    let fallback = await SubAgentSpawner(parent: agent).makeChild(onParentModel: true)
    #expect(fallback.config.model == "strong-1")
    #expect(fallback.config.reasoningEffort == .high)
}

@Test func testDelegateTaskReportsTheModelTheChildRanOn() async throws {
    let parent = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),
        .text("final")
    ])
    let agent = Agent(config: AgentConfig(
        provider: parent, model: "strong-1", maxTurns: 6, tools: [EchoTool()], enableSubAgents: true,
        subAgentProvider: PlainAnswerProvider(text: "CHILD"), subAgentModel: "cheap-1"))
    let recorder = EventRecorder()
    agent.addObserver(recorder)
    _ = try await agent.run("do it")
    let models = recorder.events.compactMap { e -> (String?, Bool)? in
        if case .subAgentModel(_, let m, let fell) = e { return (m, fell) }; return nil
    }
    #expect(models.count == 1)
    #expect(models.first?.0 == "cheap-1")
    #expect(models.first?.1 == false)
}

@Test func testAFailingSubAgentModelFallsBackToTheParentsOnce() async throws {
    // The dedicated model refuses permanently; the child is rebuilt on the
    // parent's model and answers from there.
    let parent = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),  // parent turn 1
        .text("CHILD ON PARENT"),                                   // fallback child
        .text("final")                                              // parent turn 2
    ])
    let broken = FlakyProvider(failures: 10, error: LLMError.httpError(400, nil), then: [.text("never")])
    let agent = Agent(config: AgentConfig(
        provider: parent, model: "strong-1", maxTurns: 6, tools: [EchoTool()], enableSubAgents: true,
        subAgentProvider: broken, subAgentModel: "cheap-1"))
    await agent.setLlmRetryBaseDelay(0.01)
    let recorder = EventRecorder()
    agent.addObserver(recorder)
    _ = try await agent.run("do it")
    let models = recorder.events.compactMap { e -> (String?, Bool)? in
        if case .subAgentModel(_, let m, let fell) = e { return (m, fell) }; return nil
    }
    #expect(models.map(\.0) == ["cheap-1", "strong-1"])
    #expect(models.map(\.1) == [false, true])
    let finished = recorder.events.compactMap { e -> (String, Bool)? in
        if case .subAgentFinished(_, let s, let f) = e { return (s, f) }; return nil
    }
    #expect(finished.first?.0 == "CHILD ON PARENT")
    #expect(finished.first?.1 == false)
}


/// The fallback says why: an expired key (401) is reported as `keyRejected`
/// with the provider's message, not hidden behind a bare "failed".
@Test func testAFallbackReportsWhyTheSubAgentModelFailed() async throws {
    let parent = SequenceProvider(steps: [
        .toolCall(name: "delegate_task", arguments: delegateArgs),
        .text("CHILD ON PARENT"),
        .text("final")
    ])
    let body = Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8)
    let broken = FlakyProvider(failures: 10, error: LLMError.httpError(401, body), then: [.text("never")])
    let agent = Agent(config: AgentConfig(
        provider: parent, model: "strong-1", maxTurns: 6, tools: [EchoTool()], enableSubAgents: true,
        subAgentProvider: broken, subAgentModel: "cheap-1"))
    await agent.setLlmRetryBaseDelay(0.01)
    let recorder = EventRecorder()
    agent.addObserver(recorder)
    _ = try await agent.run("do it")
    let failures = recorder.events.compactMap { e -> (String?, ModelFailureKind, String)? in
        if case .subAgentModelFailed(_, let m, let k, let msg) = e { return (m, k, msg) }; return nil
    }
    #expect(failures.count == 1)
    #expect(failures.first?.0 == "cheap-1")
    #expect(failures.first?.1 == .keyRejected)
    #expect(failures.first?.2.contains("invalid x-api-key") == true)
}

@Test func testFailureKindsFromProviderErrors() {
    #expect(ModelFailureKind.of(LLMError.httpError(401, nil)) == .keyRejected)
    #expect(ModelFailureKind.of(LLMError.httpError(403, nil)) == .keyRejected)
    #expect(ModelFailureKind.of(LLMError.httpError(429, nil)) == .rateLimited)
    #expect(ModelFailureKind.of(LLMError.networkError("offline")) == .noConnection)
    #expect(ModelFailureKind.of(LLMError.httpError(500, nil)) == .other)
    #expect(ModelFailureKind.of(AgentError.providerError("x")) == .other)
}

@Test func testChildInheritsTheHostsBeforeToolCheck() async throws {
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x")))
    var callbacks = AgentCallbacks()
    callbacks.beforeTool = { _, _ in nil }
    try await agent.setCallbacks(callbacks)
    let child = await SubAgentSpawner(parent: agent).makeChild()
    #expect(await child.callbacks?.beforeTool != nil)
}

/// A sub-agent's sim_ui/mac_ui reads are protected like the parent's: the
/// child manager used to drop readIdentityParams (and fall back to `path`,
/// which those tools don't have).
@Test func testChildContextManagerKeepsTheParentsReadProtection() async throws {
    let parentCM = ContextManager(readToolNames: ["read_file", "sim_ui"], readIdentityParams: ["sim_ui": "bundle_id"])
    parentCM.minEvictionBatchFraction = 0.3
    let agent = Agent(config: AgentConfig(provider: PlainAnswerProvider(text: "x"), contextManager: parentCM))
    let child = await SubAgentSpawner(parent: agent).makeChild()
    let childCM = try #require(child.config.contextManager)
    #expect(childCM !== parentCM)
    #expect(childCM.readToolNames == ["read_file", "sim_ui"])
    #expect(childCM.readIdentityParams == ["sim_ui": "bundle_id"])
    #expect(childCM.minEvictionBatchFraction == 0.3)
}
