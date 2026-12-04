//
//  BackgroundJobTests.swift
//  SwiftAgentKit
//
//  delegate_task with `background: true` returns at once and hands the job
//  to the host; the job outlives the parent's run and its Stop (12-04).
//

import Testing
import Foundation
import LLMProviderKit
@testable import SwiftAgentKit

/// Keeps the jobs it is given; the test decides when they run.
final class HeldJobs: BackgroundJobHost, @unchecked Sendable {
    struct Job { let id: UUID; let label: String; let run: @Sendable () async -> BackgroundJobOutcome }
    private let lock = NSLock()
    private var jobs: [Job] = []
    var all: [Job] { lock.withLock { jobs } }
    func startJob(id: UUID, label: String, run: @escaping @Sendable () async -> BackgroundJobOutcome) {
        lock.withLock { jobs.append(Job(id: id, label: label, run: run)) }
    }
    private var _events: [AgentEvent] = []
    var events: [AgentEvent] { lock.withLock { _events } }
    func jobEvent(_ event: AgentEvent) { lock.withLock { _events.append(event) } }
}

/// Parent: one delegate call, then "all done". Child: waits `childDelay`, then answers.
final class BackgroundProvider: LLMProvider, @unchecked Sendable {
    static let name = "background-mock"
    static let providerName = "background-mock"
    let configuration = LLMProviderConfiguration(
        name: BackgroundProvider.providerName, baseURL: URL(string: "inproc://x")!)
    let call: LLMToolCall
    let childDelay: UInt64
    private let lock = NSLock()
    private var _parentToolResults: [String] = []
    var parentToolResults: [String] { lock.withLock { _parentToolResults } }

    init(background: Bool, childDelay: UInt64 = 0) {
        let flag = background ? #", "background": true"# : ""
        call = LLMToolCall(id: "d1", name: "delegate_task",
                           arguments: #"{"description": "review code", "prompt": "review the code"\#(flag)}"#)
        self.childDelay = childDelay
    }

    func complete(_ request: LLMRequest) async throws -> LLMResponse {
        let isChild = request.messages.contains {
            $0.role == .system && $0.content.contains("You are a sub-agent")
        }
        if isChild {
            if childDelay > 0 { try await Task.sleep(nanoseconds: childDelay) }
            return LLMResponse(text: "child done", finishReason: .stop,
                               request: request, providerName: Self.providerName)
        }
        let tools = request.messages.filter { $0.role == .tool }
        if !tools.isEmpty {
            lock.withLock { _parentToolResults = tools.map(\.content) }
            return LLMResponse(text: "all done", finishReason: .stop,
                               request: request, providerName: Self.providerName)
        }
        return LLMResponse(text: "", finishReason: .toolCalls, toolCalls: [call],
                           request: request, providerName: Self.providerName)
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

actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

@Suite("Background jobs")
struct BackgroundJobTests {

    private func agent(_ provider: BackgroundProvider, host: HeldJobs?) -> Agent {
        var config = AgentConfig(provider: provider, model: "m", maxTurns: 40, enableSubAgents: true)
        config.backgroundJobs = host
        return Agent(config: config)
    }

    @Test func noHostNoBackgroundOption() async {
        let a = agent(BackgroundProvider(background: false), host: nil)
        await a.flushRegistrations()
        let tool = await a.tools.allTools().first { $0.name == "delegate_task" }
        #expect(tool?.parameters.properties["background"] == nil)
        #expect(tool?.description.contains("background job") == false)
    }

    @Test func aBackgroundCallReturnsAtOnceAndTheRunEnds() async throws {
        let provider = BackgroundProvider(background: true)
        let host = HeldJobs()
        let a = agent(provider, host: host)
        let answer = try await a.run("go")
        #expect(answer == "all done")
        // The run ended with the job handed over, not run.
        #expect(host.all.count == 1)
        #expect(host.all.first?.label == "review code")
        #expect(provider.parentToolResults.first?.contains("Started background job") == true)
        // The host runs it later; it ends with the child's answer.
        let outcome = await host.all[0].run()
        #expect(outcome == .finished("child done"))
    }

    @Test func aJobsEventsGoToTheHostAndItOutlivesItsAgent() async throws {
        let provider = BackgroundProvider(background: true)
        let host = HeldJobs()
        var job: HeldJobs.Job?
        let seen = Counter()
        do {
            let a = agent(provider, host: host)
            _ = a.onEvent { event in
                if case .subAgentStarted = event { Task { await seen.bump() } }
            }
            _ = try await a.run("go")
            job = host.all.first
        }
        // The agent that started it is gone from here; the job still runs.
        let outcome = await job!.run()
        #expect(outcome == .finished("child done"))
        let started = host.events.contains { if case .subAgentStarted = $0 { return true }; return false }
        let finished = host.events.contains { if case .subAgentFinished = $0 { return true }; return false }
        #expect(started && finished)
        try await Task.sleep(nanoseconds: 20_000_000)
        #expect(await seen.value == 0)
    }

    @Test func withoutTheFlagTheChildIsAwaitedAsBefore() async throws {
        let provider = BackgroundProvider(background: false)
        let host = HeldJobs()
        let a = agent(provider, host: host)
        _ = try await a.run("go")
        #expect(host.all.isEmpty)
        #expect(provider.parentToolResults.first?.contains("child done") == true)
    }

    @Test func theParentsStopDoesNotReachAJob() async throws {
        let provider = BackgroundProvider(background: true, childDelay: 200_000_000)
        let host = HeldJobs()
        let a = agent(provider, host: host)
        _ = try await a.run("go")
        let job = host.all[0]
        let running = Task { await job.run() }
        try await Task.sleep(nanoseconds: 50_000_000)
        await a.cancel()
        #expect(await running.value == .finished("child done"))
    }

    @Test func cancellingTheJobStopsIt() async throws {
        let provider = BackgroundProvider(background: true, childDelay: 2_000_000_000)
        let host = HeldJobs()
        let a = agent(provider, host: host)
        _ = try await a.run("go")
        let job = host.all[0]
        let running = Task { await job.run() }
        try await Task.sleep(nanoseconds: 100_000_000)
        running.cancel()
        #expect(await running.value == .stopped)
    }

    @Test func theFlagIsReadEveryWayModelsSendIt() {
        #expect(DelegateTaskTool.flag(true))
        #expect(DelegateTaskTool.flag("true"))
        #expect(DelegateTaskTool.flag(NSNumber(value: 1)))
        #expect(!DelegateTaskTool.flag(nil))
        #expect(!DelegateTaskTool.flag("no"))
    }
}
