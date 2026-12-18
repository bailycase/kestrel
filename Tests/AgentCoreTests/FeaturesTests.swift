import Foundation
import Testing
@testable import AgentCore
import AgentTools

struct UsageAndPricingTests {
    @Test func readsCacheHitsFromTheWire() throws {
        var assembler = StreamAssembler()
        _ = try assembler.consume(payload: #"{"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}"#)
        _ = try assembler.consume(payload: #"{"choices":[],"usage":{"prompt_tokens":3000,"completion_tokens":40,"prompt_cache_hit_tokens":2816}}"#)
        let usage = try assembler.finish().compactMap { event -> Usage? in
            if case .done(_, let usage) = event { return usage }
            return nil
        }.first
        #expect(usage?.inputTokens == 3000)
        #expect(usage?.cacheHitTokens == 2816)
        #expect(usage?.cacheMissTokens == 184)
    }

    @Test func readsOpenAIStyleCachedTokens() throws {
        var assembler = StreamAssembler()
        _ = try assembler.consume(payload: #"{"choices":[{"delta":{"content":"hi"},"finish_reason":"stop"}]}"#)
        _ = try assembler.consume(payload: #"{"choices":[],"usage":{"prompt_tokens":1024,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":1024}}}"#)
        let usage = try assembler.finish().compactMap { event -> Usage? in
            if case .done(_, let usage) = event { return usage }
            return nil
        }.first
        #expect(usage?.cacheHitTokens == 1024)
        #expect(usage?.cacheMissTokens == 0)
    }

    @Test func pricesPeakAndOffPeak() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        // Monday 2026-05-04 02:00 UTC is peak; 12:00 UTC is off-peak; Saturday is off-peak.
        let mondayPeak = utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 2))!
        let mondayOffPeak = utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 12))!
        let saturday = utc.date(from: DateComponents(year: 2026, month: 5, day: 9, hour: 2))!

        let usage = Usage(inputTokens: 1_000_000, outputTokens: 1_000_000, cacheHitTokens: 0)
        let peak = Pricing.cost(for: usage, model: "deepseek-flash", at: mondayPeak)
        let offPeak = Pricing.cost(for: usage, model: "deepseek-flash", at: mondayOffPeak)
        let weekend = Pricing.cost(for: usage, model: "deepseek-flash", at: saturday)
        #expect(peak != nil)
        #expect(abs((peak ?? 0) - 1.5) < 0.0001)
        #expect(abs((offPeak ?? 0) - 0.75) < 0.0001)
        #expect(abs((weekend ?? 0) - 0.75) < 0.0001)
        #expect(Pricing.cost(for: usage, model: "unknown-model", at: mondayPeak) == nil)
    }

    @Test func cacheHitsAreCheaperThanMisses() {
        let hit = Usage(inputTokens: 1_000_000, outputTokens: 0, cacheHitTokens: 1_000_000)
        let miss = Usage(inputTokens: 1_000_000, outputTokens: 0, cacheHitTokens: 0)
        let date = Date(timeIntervalSince1970: 1_779_000_000)
        let hitCost = Pricing.cost(for: hit, model: "deepseek-flash", at: date) ?? 0
        let missCost = Pricing.cost(for: miss, model: "deepseek-flash", at: date) ?? 0
        #expect(hitCost < missCost)
    }
}

struct MessageCodingTests {
    @Test func roundTripsEveryMessageShape() throws {
        let messages: [Message] = [
            .user("hello"),
            .assistant(AssistantTurn(
                text: "reading",
                reasoning: "why not",
                toolCalls: [ToolCall(id: "call_1", name: "read", arguments: #"{"path":"a.txt"}"#)],
                finishReason: .toolCalls
            )),
            .tool(ToolMessage(callID: "call_1", name: "read", content: "body", isError: false)),
        ]
        let data = try JSONEncoder().encode(messages)
        let decoded = try JSONDecoder().decode([Message].self, from: data)
        #expect(decoded == messages)
    }
}

struct SteeringTests {
    @Test func appendsMessagesTypedWhileTheAgentWorks() async {
        let echo = EchoTool()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let steering = OneShotSteering(["also check the tests"])

        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m"), steering: { steering.next() }
        ))

        #expect(result?.failure == nil)
        let second = provider.requests[1]
        #expect(second.messages.contains(.user("also check the tests")))
        #expect(result?.newMessages.contains(.user("also check the tests")) == true)
    }
}

final class OneShotSteering: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String]

    init(_ messages: [String]) {
        pending = messages
    }

    func next() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let messages = pending
        pending = []
        return messages
    }
}

struct ParallelToolTests {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var active = 0
        private(set) var peak = 0

        func begin() -> Int {
            lock.withLock {
                active += 1
                peak = max(peak, active)
                return active
            }
        }

        func end() {
            lock.lock()
            active -= 1
            lock.unlock()
        }
    }

    struct SlowTool: Tool {
        let recorder: Recorder
        var rendezvous: (stream: AsyncStream<Bool>, continuation: AsyncStream<Bool>.Continuation)?
        var name: String { "slow" }
        var description: String { "waits before returning" }
        var parameters: JSONValue { .object(["type": .string("object"), "properties": .object([:])]) }

        func call(arguments: JSONValue) async throws -> ToolOutput {
            let tag = arguments["tag"]?.stringValue ?? "?"
            let active = recorder.begin()
            defer { recorder.end() }
            if let rendezvous {
                if active == 2 {
                    rendezvous.continuation.yield(true)
                    rendezvous.continuation.finish()
                } else {
                    // The first call can't finish until the second has started.
                    // Bound the wait so serial dispatch fails rather than hanging the suite.
                    let deadline = Task {
                        try await Task.sleep(for: .seconds(3))
                        rendezvous.continuation.finish()
                    }
                    defer { deadline.cancel() }
                    var arrivals = rendezvous.stream.makeAsyncIterator()
                    guard await arrivals.next() == true else { throw ToolError.failed("no overlapping call") }
                }
            } else {
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            if arguments["fail"]?.boolValue == true {
                throw ToolError.failed("failed on purpose")
            }
            return .text("done \(tag)")
        }
    }

    @Test func runsIndependentCallsAtTheSameTime() async {
        let recorder = Recorder()
        let tool = SlowTool(recorder: recorder, rendezvous: AsyncStream.makeStream(of: Bool.self))
        let calls = [
            ToolCall(id: "call_1", name: "slow", arguments: #"{"tag":"a"}"#),
            ToolCall(id: "call_2", name: "slow", arguments: #"{"tag":"b"}"#),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])

        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [tool], config: AgentConfig(model: "m")
        ))
        let outputs = (result?.newMessages ?? []).compactMap { message -> String? in
            if case .tool(let tool) = message, !tool.isError { return tool.content }
            return nil
        }
        #expect(result?.failure == nil)
        #expect(recorder.peak == 2, "both tools should have been running at once")
        #expect(outputs == ["done a", "done b"])
    }

    @Test func keepsResultsInCallOrderAndSurvivesOneFailure() async {
        let recorder = Recorder()
        let tool = SlowTool(recorder: recorder)
        let calls = [
            ToolCall(id: "call_1", name: "slow", arguments: #"{"tag":"first"}"#),
            ToolCall(id: "call_2", name: "slow", arguments: #"{"tag":"second","fail":true}"#),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [tool], config: AgentConfig(model: "m")
        ))

        let toolMessages = (result?.newMessages ?? []).compactMap { message -> ToolMessage? in
            if case .tool(let toolMessage) = message { return toolMessage }
            return nil
        }
        #expect(toolMessages.map(\.callID) == ["call_1", "call_2"])
        #expect(toolMessages[0].content == "done first")
        #expect(toolMessages[1].isError)
        #expect(toolMessages[1].content.contains("failed on purpose"))
        // The run continues after a failed call in the batch.
        #expect(provider.requests.count == 2)
    }
}

struct CompactionTests {
    @Test func replacesOlderMessagesWithASummary() async throws {
        let summarizer = ScriptedProvider([
            .turn(AssistantTurn(text: "The agent fixed calc.py and ran the tests."))
        ])
        let history: [Message] = (1...10).map { .user("message \($0)") }
        let policy = CompactionPolicy(thresholdTokens: 100, keepRecentMessages: 3)
        let compacted = try await Compactor.compact(
            history + [.assistant(AssistantTurn(text: "working"))],
            provider: summarizer,
            config: AgentConfig(model: "m"),
            policy: policy
        )

        #expect(compacted.count == 4)
        guard case .user(let first) = compacted[0] else {
            Issue.record("summary should be a user message")
            return
        }
        #expect(first.contains("The agent fixed calc.py"))
        #expect(compacted.contains(.user("message 10")))
        let request = summarizer.requests[0]
        #expect(request.tools.isEmpty)
        #expect(request.messages.count == 1)
    }

    @Test func needsCompactionComparesContextTokens() {
        var stats = RunStats()
        stats.contextTokens = 900
        #expect(Compactor.needsCompaction(stats, policy: CompactionPolicy(thresholdTokens: 800)))
        #expect(!Compactor.needsCompaction(stats, policy: CompactionPolicy(thresholdTokens: 1000)))
    }
}

struct TypedFailureTests {
    private func failure(for error: ProviderError) async -> RunFailure? {
        let provider = ScriptedProvider([.failure(error)])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 1)
        ))
        return result?.failure
    }

    @Test func retriesTransientFailuresThenSucceeds() async {
        let provider = ScriptedProvider([
            .failure(ProviderError.transport("connection lost")),
            .failure(ProviderError.server(status: 503, body: "down")),
            .turn(AssistantTurn(text: "finally")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 3, retryDelay: .zero)
        ))
        #expect(result?.failure == nil)
        #expect(result?.text == "finally")
        #expect(result?.stats.retries == 2)
        #expect(provider.requests.count == 3)
    }

    @Test func interruptedVisibleResponseIsNotRetried() async {
        let provider = ScriptedProvider([
            .init(events: [.textDelta("partial")], error: ProviderError.transport("lost")),
            .turn(AssistantTurn(text: "replacement")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 2, retryDelay: .zero)
        ))
        let streamed = events.compactMap { event -> String? in
            if case .textDelta(let text) = event { return text }
            return nil
        }
        #expect(streamed == ["partial"])
        #expect(result?.failure == .transport("lost"))
        #expect(result?.newMessages.isEmpty == true)
        #expect(provider.requests.count == 1)
    }

    @Test func finishedTurnIsNotReplacedByLateProviderEvents() async {
        let answer = AssistantTurn(text: "completed")
        let provider = ScriptedProvider([.init(events: [
            .textDelta(answer.text),
            .done(turn: answer, usage: Usage(inputTokens: 12, outputTokens: 3)),
            .textDelta("late text"),
            .done(turn: AssistantTurn(text: "late result"), usage: Usage(inputTokens: 20, outputTokens: 4)),
        ], error: ProviderError.transport("late disconnect"))])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, config: AgentConfig(model: "m")
        ))
        let streamed = events.compactMap { event -> String? in
            if case .textDelta(let text) = event { return text }
            return nil
        }
        #expect(streamed == ["completed"])
        #expect(result?.failure == nil)
        #expect(result?.newMessages == [.assistant(answer)])
        #expect(result?.stats.inputTokens == 12)
        #expect(result?.stats.outputTokens == 3)
    }

    @Test func givesUpAfterMaxAttempts() async {
        let provider = ScriptedProvider([
            .failure(ProviderError.transport("lost")),
            .failure(ProviderError.transport("lost")),
            .failure(ProviderError.transport("lost")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 3, retryDelay: .zero)
        ))
        #expect(result?.failure == .transport("lost"))
        #expect(provider.requests.count == 3)
    }

    @Test func doesNotRetryAuthenticationFailures() async {
        let provider = ScriptedProvider([
            .failure(ProviderError.http(status: 401, body: "bad key")),
            .turn(AssistantTurn(text: "should not happen")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 3, retryDelay: .zero)
        ))
        #expect(result?.failure == .authentication("bad key"))
        #expect(provider.requests.count == 1)
    }

    @Test func mapsProviderErrors() async {
        #expect(await failure(for: .http(status: 401, body: "bad key")) == .authentication("bad key"))
        #expect(await failure(for: .http(status: 429, body: "slow down", retryAfter: 2)) == .rateLimited(retryAfter: 2, "slow down"))
        #expect(await failure(for: .http(status: 400, body: "this model's maximum context length is exceeded")) == .contextOverflow("this model's maximum context length is exceeded"))
        #expect(await failure(for: .server(status: 503, body: "down")) == .server(503, "down"))
        #expect(await failure(for: .transport("offline")) == .transport("offline"))
    }
}
