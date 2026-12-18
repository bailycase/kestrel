import Foundation
import Testing
@testable import AgentCore

/// Replays scripted provider events and records the requests it received.
final class ScriptedProvider: ChatProvider, @unchecked Sendable {
    struct Step {
        var events: [ProviderEvent]
        var error: (any Error)?

        static func turn(_ turn: AssistantTurn, usage: Usage? = nil) -> Step {
            Step(events: [.done(turn: turn, usage: usage)])
        }

        static func failure(_ error: any Error) -> Step {
            Step(events: [], error: error)
        }
    }

    private let lock = NSLock()
    private let steps: [Step]
    private var cursor = 0
    private var received: [ChatRequest] = []

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var requests: [ChatRequest] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        lock.lock()
        received.append(request)
        let step = cursor < steps.count ? steps[cursor] : Step.turn(AssistantTurn(text: "(no more scripted turns)"))
        cursor += 1
        lock.unlock()

        return AsyncThrowingStream { continuation in
            for event in step.events {
                continuation.yield(event)
            }
            continuation.finish(throwing: step.error)
        }
    }
}

struct EchoTool: Tool {
    let counter: Counter
    let name: String

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    init(name: String = "echo", counter: Counter = Counter()) {
        self.name = name
        self.counter = counter
    }

    var description: String { "echo back the arguments" }
    var parameters: JSONValue {
        .object(["type": .string("object"), "properties": .object([:])])
    }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        _ = counter.bump()
        if arguments["fail"]?.boolValue == true {
            throw ToolError.failed("tool refused")
        }
        return .text("echo: \(arguments["text"]?.stringValue ?? "")")
    }
}

func collect(_ stream: AsyncStream<AgentEvent>) async -> (events: [AgentEvent], result: RunResult?) {
    var events: [AgentEvent] = []
    var result: RunResult?
    for await event in stream {
        events.append(event)
        if case .finished(let runResult) = event {
            result = runResult
        }
    }
    return (events, result)
}

func toolCall(_ name: String = "echo", _ arguments: String = #"{"text":"hi"}"#, id: String = "call_1") -> ToolCall {
    ToolCall(id: id, name: name, arguments: arguments)
}

struct AgentLoopTests {
    @Test func textOnlyTurnFinishes() async {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "done"), usage: Usage(inputTokens: 10, outputTokens: 2))
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("hi")], provider: provider, config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == nil)
        #expect(result?.text == "done")
        #expect(result?.newMessages.count == 1)
        #expect(result?.stats.turns == 1)
        #expect(result?.stats.inputTokens == 10)
        let deltas = events.compactMap { event -> String? in
            if case .textDelta(let text) = event { return text }
            return nil
        }
        #expect(deltas.isEmpty) // deltas are published by the provider, not the script
    }

    @Test func executesToolAndFeedsResultBack() async {
        let echo = EchoTool()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "the tool said hi")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("use the tool")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == nil)
        #expect(echo.counter.count == 1)
        #expect(result?.newMessages.count == 3) // assistant, tool, assistant
        if case .tool(let message)? = result?.newMessages[1] {
            #expect(message.callID == "call_1")
            #expect(message.content == "echo: hi")
            #expect(message.isError == false)
        } else {
            Issue.record("second message should be the tool result")
        }

        // The follow-up request replays the assistant turn and the tool result.
        let second = provider.requests[1]
        #expect(second.messages.count == 3)
        if case .assistant(let turn) = second.messages[1] {
            #expect(turn.toolCalls.count == 1)
        } else {
            Issue.record("replayed assistant turn missing")
        }
        if case .tool(let message) = second.messages[2] {
            #expect(message.callID == "call_1")
        } else {
            Issue.record("replayed tool result missing")
        }
    }

    @Test func unknownToolBecomesErrorResult() async {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall("nope")], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "recovered")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [EchoTool()],
            config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == nil)
        if case .tool(let message)? = result?.newMessages[1] {
            #expect(message.isError)
            #expect(message.content.contains("no tool named nope"))
        } else {
            Issue.record("expected an error tool result")
        }
    }

    @Test func thrownToolErrorBecomesErrorResult() async {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall("echo", #"{"fail":true}"#)], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "ok")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [EchoTool()],
            config: AgentConfig(model: "m")
        ))

        if case .tool(let message)? = result?.newMessages[1] {
            #expect(message.isError)
            #expect(message.content.contains("tool refused"))
        } else {
            Issue.record("expected an error tool result")
        }
    }

    @Test(arguments: [false, true])
    func malformedArgumentsBecomeErrorResult(batched: Bool) async {
        let echo = EchoTool()
        let calls = [toolCall("echo", "{not json", id: "invalid")]
            + (batched ? [toolCall("echo", #"{"text":"unchanged"}"#, id: "valid")] : [])
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "ok")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m")
        ))
        let messages = provider.requests.last?.messages.compactMap { message -> ToolMessage? in
            if case .tool(let result) = message { return result }
            return nil
        }
        #expect(result?.failure == nil)
        #expect(messages?.map(\.callID) == calls.map(\.id))
        #expect(messages?.first?.isError == true)
        #expect(messages?.first?.content.contains("not valid JSON") == true)
        #expect(echo.counter.count == (batched ? 1 : 0))
        if batched {
            #expect(messages?.last?.isError == false)
            #expect(messages?.last?.content == "echo: unchanged")
        }
    }

    @Test func turnLimitStopsWithReplayableHistory() async {
        let echo = EchoTool()
        let loopStep = ScriptedProvider.Step.turn(
            AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)
        )
        let provider = ScriptedProvider(Array(repeating: loopStep, count: 5))
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("loop forever")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m", maxTurns: 3)
        ))

        #expect(result?.failure == .turnLimit)
        #expect(result?.stats.turns == 3)
        #expect(echo.counter.count == 3)
        // Every assistant tool call has a matching tool result, so a resumed
        // request would still be valid.
        guard let messages = result?.newMessages else {
            Issue.record("no messages")
            return
        }
        let calls = messages.flatMap { message -> [String] in
            if case .assistant(let turn) = message { return turn.toolCalls.map(\.id) }
            return []
        }
        let results = messages.compactMap { message -> String? in
            if case .tool(let tool) = message { return tool.callID }
            return nil
        }
        #expect(calls == results)
    }

    @Test func truncatedToolCallsAreNotExecuted() async {
        let echo = EchoTool()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "partial", toolCalls: [toolCall()], finishReason: .length)),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == .truncated)
        #expect(echo.counter.count == 0)
        if case .tool(let message)? = result?.newMessages.last {
            #expect(message.isError)
            #expect(message.callID == "call_1")
        } else {
            Issue.record("expected a paired error result for the truncated call")
        }
    }

    @Test(arguments: [FinishReason.contentFilter, .aborted])
    func interruptedToolCallsAreNeverExecuted(reason: FinishReason) async {
        let echo = EchoTool()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall()], finishReason: reason)),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [echo],
            config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == (reason == .aborted ? .cancelled : .contentFiltered))
        #expect(echo.counter.count == 0)
        #expect(provider.requests.count == 1)
        if case .tool(let message)? = result?.newMessages.last {
            #expect(message.isError)
            #expect(message.callID == "call_1")
        } else {
            Issue.record("an interrupted call still needs an error result")
        }
    }

    @Test func providerErrorKeepsCompletedWork() async {
        let first = ScriptedProvider.Step.turn(AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls))
        let provider = ScriptedProvider([first, .failure(ProviderError.http(status: 500, body: "boom"))])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [EchoTool()],
            config: AgentConfig(model: "m", maxAttempts: 1)
        ))

        #expect(result?.failure == .server(500, "boom"))
        #expect(result?.newMessages.count == 2) // assistant + tool result survive
        #expect(result?.stats.turns == 2)
    }

    @Test func rejectsConversationEndingWithAssistant() async {
        let provider = ScriptedProvider([])
        let history: [Message] = [.user("hi"), .assistant(AssistantTurn(text: "hello"))]
        let (_, result) = await collect(AgentLoop.run(
            messages: history, provider: provider, config: AgentConfig(model: "m")
        ))

        #expect(result?.failure == .invalidInput("the last message must be from the user or a tool result"))
        #expect(provider.requests.isEmpty)
    }

    @Test func rejectsEmptyConversation() async {
        let provider = ScriptedProvider([])
        let (_, result) = await collect(AgentLoop.run(
            messages: [], provider: provider, config: AgentConfig(model: "m")
        ))
        #expect(result?.failure == .invalidInput("no messages"))
    }

    @Test func sendsSystemPromptAndTools() async {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "ok"))])
        _ = await collect(AgentLoop.run(
            messages: [.user("hi")], provider: provider, tools: [EchoTool()],
            config: AgentConfig(model: "test-model", systemPrompt: "be terse")
        ))
        let request = provider.requests[0]
        #expect(request.model == "test-model")
        #expect(request.systemPrompt == "be terse")
        #expect(request.tools.map(\.name) == ["echo"])
    }
}
