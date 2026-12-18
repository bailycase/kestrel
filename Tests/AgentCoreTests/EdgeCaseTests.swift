import Foundation
import Testing
@testable import AgentCore
import AgentTools

/// A tool that returns whatever size of text the call asks for.
struct BigOutputTool: Tool {
    var name: String { "big" }
    var description: String { "returns a lot of text" }
    var parameters: JSONValue { .object(["type": .string("object"), "properties": .object([:])]) }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        let bytes = arguments["bytes"]?.intValue ?? 100
        return .text(String(repeating: "x", count: bytes))
    }
}

final class FlipFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flipped = false

    func flip() {
        lock.lock()
        flipped = true
        lock.unlock()
    }

    var isFlipped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flipped
    }
}

struct FlipTool: Tool {
    let flag: FlipFlag
    var name: String { "flip" }
    var description: String { "flips the stop flag" }
    var parameters: JSONValue { .object(["type": .string("object"), "properties": .object([:])]) }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        flag.flip()
        return .text("flipped")
    }
}

final class ConcurrencyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var peak = 0

    func begin() {
        lock.lock()
        active += 1
        peak = max(peak, active)
        lock.unlock()
    }

    func end() {
        lock.lock()
        active -= 1
        lock.unlock()
    }
}

struct KeyedTool: Tool {
    let key: String?
    let recorder: ConcurrencyRecorder
    var name: String { "keyed" }
    var description: String { "sleeps 300ms under a mutation key" }
    var parameters: JSONValue { .object(["type": .string("object"), "properties": .object([:])]) }
    var isMutating: Bool { key != nil }
    func mutationKey(arguments: JSONValue) -> String? { key }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        recorder.begin()
        defer { recorder.end() }
        try await Task.sleep(nanoseconds: 300_000_000)
        return .text("ok")
    }
}

/// Flips the stop flag while the first response is streaming.
struct FlippingProvider: ChatProvider {
    let flag: FlipFlag
    let call: ToolCall

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        let flag = flag
        let call = call
        return AsyncThrowingStream { continuation in
            flag.flip()
            continuation.yield(.done(
                turn: AssistantTurn(toolCalls: [call], finishReason: .toolCalls),
                usage: nil
            ))
            continuation.finish()
        }
    }
}

struct EdgeCaseTests {
    @Test func stoppingMidTurnStillPairsEveryCall() async {
        let flag = FlipFlag()
        let echoed = EchoTool()
        let call = ToolCall(id: "c1", name: "echo", arguments: #"{"text":"x"}"#)
        let provider = FlippingProvider(flag: flag, call: call)

        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echoed],
            config: AgentConfig(model: "m"), shouldStop: { flag.isFlipped }
        ))

        #expect(result?.failure == .cancelled)
        #expect(echoed.counter.count == 0)
        let messages = result?.newMessages ?? []
        #expect(messages.count == 2)
        if case .tool(let message) = messages[1] {
            #expect(message.callID == "c1")
            #expect(message.isError)
            #expect(message.content.contains("stopped before this call ran"))
        } else {
            Issue.record("the stopped call must still get a result")
        }
    }

    @Test func sameKeyRunsOneAtATimeAndUnkeyedRunsTogether() async {
        let serialised = ConcurrencyRecorder()
        let serialisedTool = KeyedTool(key: "shared.txt", recorder: serialised)
        let calls = [
            ToolCall(id: "c1", name: "keyed", arguments: "{}"),
            ToolCall(id: "c2", name: "keyed", arguments: "{}"),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        _ = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [serialisedTool], config: AgentConfig(model: "m")
        ))
        #expect(serialised.peak == 1)

        let parallel = ConcurrencyRecorder()
        let freeTool = KeyedTool(key: nil, recorder: parallel)
        let provider2 = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        _ = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider2, tools: [freeTool], config: AgentConfig(model: "m")
        ))
        #expect(parallel.peak == 2)
    }

    @Test func compactionStartsTheKeptTailAtAUserMessage() async throws {
        // Eleven messages where the naive cut would land on a tool result.
        var history: [Message] = [.user("start")]
        for index in 1...4 {
            history.append(.assistant(AssistantTurn(
                toolCalls: [ToolCall(id: "c\(index)", name: "echo", arguments: "{}")],
                finishReason: .toolCalls
            )))
            history.append(.tool(ToolMessage(callID: "c\(index)", name: "echo", content: "out", isError: false)))
        }
        history.append(.user("last question"))

        let summarizer = ScriptedProvider([.turn(AssistantTurn(text: "summary"))])
        let compacted = try await Compactor.compact(
            history, provider: summarizer, config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 3)
        )
        guard case .user(let first) = compacted[0] else {
            Issue.record("the summary should be a user message")
            return
        }
        #expect(first.contains("summary"))
        guard case .user = compacted[1] else {
            Issue.record("the kept tail must start at a user message, not a tool result")
            return
        }
    }

    @Test func retryAfterIsHonoured() async {
        let provider = ScriptedProvider([
            .failure(ProviderError.http(status: 429, body: "slow down", retryAfter: 0.15)),
            .turn(AssistantTurn(text: "ok")),
        ])
        let start = ContinuousClock.now
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 2, retryDelay: .milliseconds(1))
        ))
        let delays = events.compactMap { event -> Duration? in
            if case .retry(_, _, let delay) = event { return delay }
            return nil
        }
        #expect(delays == [.milliseconds(150)])
        #expect(ContinuousClock.now - start >= .milliseconds(150))
        #expect(provider.requests.count == 2)
        #expect(result?.text == "ok")
    }

    @Test func stoppedDuringRetryDoesNotSendAnotherRequest() async {
        let flag = FlipFlag()
        let history: [Message] = [.user("go")]
        let provider = ScriptedProvider([
            .failure(ProviderError.http(status: 429, body: "slow down", retryAfter: 3)),
            .turn(AssistantTurn(text: "should not be requested")),
        ])
        let stream = AgentLoop.run(
            messages: history, provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 2, retryDelay: .milliseconds(1)),
            shouldStop: { flag.isFlipped }
        )
        var stoppedAt: ContinuousClock.Instant?
        var result: RunResult?
        for await event in stream {
            switch event {
            case .retry:
                try? await Task.sleep(for: .milliseconds(30))
                stoppedAt = ContinuousClock.now
                flag.flip()
            case .finished(let finished): result = finished
            default: break
            }
        }
        #expect(stoppedAt.map { ContinuousClock.now - $0 < .seconds(1) } == true)
        #expect(provider.requests.count == 1)
        #expect(result?.failure == .cancelled)
        #expect(result?.conversation == history)
    }

    @Test(arguments: [Double.infinity, Double.greatestFiniteMagnitude, Double.nan, -1])
    func invalidRetryAfterUsesNormalBackoff(_ seconds: Double) async {
        let error = ProviderError.rateLimited(status: 429, body: "slow down", retryAfter: seconds)
        let provider = ScriptedProvider([.failure(error), .turn(AssistantTurn(text: "ok"))])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 2, retryDelay: .milliseconds(1))
        ))
        #expect(result?.text == "ok")
        #expect(events.contains { event in
            if case .retry(.rateLimited(retryAfter: nil, "slow down"), 2, .milliseconds(1)) = event { return true }
            return false
        })
        #expect(error.description == "rate limited: slow down")
    }

    @Test func truncatesHugeToolOutput() async {
        let tool = BigOutputTool()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(
                toolCalls: [ToolCall(id: "c1", name: "big", arguments: #"{"bytes":200000}"#)],
                finishReason: .toolCalls
            )),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [tool], config: AgentConfig(model: "m")
        ))
        guard case .tool(let message)? = result?.newMessages[1] else {
            Issue.record("expected a tool result")
            return
        }
        #expect(message.content.contains("[output truncated: 200000 bytes total]"))
        #expect(message.content.utf8.count < 70_000)
    }

    @Test func treatsEmptyArgumentsAsAnEmptyObject() throws {
        let call = ToolCall(id: "c1", name: "read", arguments: "")
        #expect(try call.parsedArguments() == .object([:]))
    }

    @Test func pairsResultsForDuplicateCallIDs() async {
        let echo = EchoTool()
        let calls = [
            ToolCall(id: "same", name: "echo", arguments: #"{"text":"one"}"#),
            ToolCall(id: "same", name: "echo", arguments: #"{"text":"two"}"#),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo], config: AgentConfig(model: "m")
        ))
        let contents = (result?.newMessages ?? []).compactMap { message -> String? in
            if case .tool(let toolMessage) = message { return toolMessage.content }
            return nil
        }
        #expect(contents == ["echo: one", "echo: two"])
    }

    @Test func mixesUnknownAndValidCallsInOneBatch() async {
        let echo = EchoTool()
        let calls = [
            ToolCall(id: "c1", name: "missing", arguments: "{}"),
            ToolCall(id: "c2", name: "echo", arguments: #"{"text":"here"}"#),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo], config: AgentConfig(model: "m")
        ))
        let toolResults = (result?.newMessages ?? []).compactMap { message -> ToolMessage? in
            if case .tool(let toolMessage) = message { return toolMessage }
            return nil
        }
        #expect(toolResults.count == 2)
        #expect(toolResults[0].isError)
        #expect(toolResults[1].content == "echo: here")
    }

    @Test func stopsWhenTheStopFlagFlips() async {
        let flag = FlipFlag()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(
                toolCalls: [ToolCall(id: "c1", name: "flip", arguments: "{}")],
                finishReason: .toolCalls
            )),
            .turn(AssistantTurn(text: "should not be requested")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [FlipTool(flag: flag)],
            config: AgentConfig(model: "m"), shouldStop: { flag.isFlipped }
        ))
        #expect(result?.failure == .cancelled)
        #expect(provider.requests.count == 1)
        #expect(result?.newMessages.count == 2)
    }

    @Test func compactionLeavesShortConversationsAlone() async throws {
        let provider = ScriptedProvider([])
        let history: [Message] = [.user("one"), .assistant(AssistantTurn(text: "two")), .user("three")]
        let compacted = try await Compactor.compact(
            history, provider: provider, config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 8)
        )
        #expect(compacted == history)
        #expect(provider.requests.isEmpty)
    }
}

struct PricingBoundaryTests {
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func cost(_ date: Date) -> Double {
        let usage = Usage(inputTokens: 1_000_000, outputTokens: 0, cacheHitTokens: 0)
        return Pricing.cost(for: usage, model: "deepseek-flash", at: date) ?? 0
    }

    @Test func peakWindowsAreExact() {
        // Monday 2026-05-04.
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 0, minute: 59))!) == 0.15)
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 1))!) == 0.30)
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 3, minute: 59))!) == 0.30)
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 4))!) == 0.15)
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 6))!) == 0.30)
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 4, hour: 10))!) == 0.15)
    }

    @Test func weekendsAreOffPeak() {
        // Saturday 2026-05-09 at 02:00 UTC would be peak on a weekday.
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 9, hour: 2))!) == 0.15)
        // Friday late night is off-peak.
        #expect(cost(utc.date(from: DateComponents(year: 2026, month: 5, day: 8, hour: 23))!) == 0.15)
    }
}

struct RetryClassificationTests {
    @Test func onlyTransientFailuresAreRetried() {
        #expect(AgentLoop.isTransient(.transport("lost")))
        #expect(AgentLoop.isTransient(.rateLimited(retryAfter: nil, "slow")))
        #expect(AgentLoop.isTransient(.server(500, "boom")))
        #expect(AgentLoop.isTransient(.server(503, "boom")))
        #expect(!AgentLoop.isTransient(.server(400, "bad request")))
        #expect(!AgentLoop.isTransient(.authentication("bad key")))
        #expect(!AgentLoop.isTransient(.contextOverflow("too long")))
        #expect(!AgentLoop.isTransient(.cancelled))
        #expect(!AgentLoop.isTransient(nil))
    }

    @Test func backoffDoublesBetweenAttempts() async {
        let provider = ScriptedProvider([
            .failure(ProviderError.transport("lost")),
            .failure(ProviderError.transport("lost")),
            .turn(AssistantTurn(text: "ok")),
        ])
        var delays: [Duration] = []
        let stream = AgentLoop.run(
            messages: [.user("go")], provider: provider,
            config: AgentConfig(model: "m", maxAttempts: 3, retryDelay: .milliseconds(5))
        )
        for await event in stream {
            if case .retry(_, _, let delay) = event { delays.append(delay) }
        }
        #expect(delays == [.milliseconds(5), .milliseconds(10)])
    }
}
