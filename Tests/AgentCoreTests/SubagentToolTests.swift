import Foundation
import Testing
@testable import AgentCore
@testable import AgentTools

private final class ChunkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [String] = []

    func append(_ chunk: String) {
        lock.lock()
        chunks.append(chunk)
        lock.unlock()
    }

    var joined: String {
        lock.lock()
        defer { lock.unlock() }
        return chunks.joined()
    }
}

private func collectSubagentRun(_ stream: AsyncStream<AgentEvent>) async -> RunResult {
    var result = RunResult(newMessages: [], failure: nil, stats: RunStats(), text: "")
    for await event in stream {
        if case .finished(let runResult) = event { result = runResult }
    }
    return result
}

struct SubagentToolTests {
    private func delegatingParent() -> ScriptedProvider {
        ScriptedProvider([
            .turn(AssistantTurn(
                text: "",
                toolCalls: [ToolCall(id: "s1", name: "subagent", arguments: #"{"prompt":"child task"}"#)],
                finishReason: .toolCalls
            )),
            .turn(AssistantTurn(text: "parent done")),
        ])
    }

    @Test func delegatesAndReturnsTheChildAnswer() async {
        let child = ScriptedProvider([.turn(AssistantTurn(text: "child answer"))])
        let tool = SubagentTool(provider: child, model: "m", tools: [])
        let parent = delegatingParent()

        let result = await collectSubagentRun(AgentLoop.run(
            messages: [.user("go")],
            provider: parent,
            tools: [tool],
            config: AgentConfig(model: "m")
        ))

        #expect(result.failure == nil)
        let toolMessage = result.newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let message) = message { return message }
            return nil
        }.first
        #expect(toolMessage?.isError == false)
        #expect(toolMessage?.content.contains("child answer") == true)
        #expect(toolMessage?.content.contains("[subagent: 1 turns") == true)
        #expect(child.requests.count == 1)
        // The child's conversation stayed out of the parent's: the call, its
        // result, and the parent's own final answer.
        #expect(result.newMessages.count == 3)
        #expect(!result.newMessages.contains { message in
            if case .user(let text) = message { return text == "child task" }
            return false
        })
    }

    @Test func publishesTheChildTextWhileItRuns() async throws {
        let child = ScriptedProvider([
            ScriptedProvider.Step(events: [
                .textDelta("child "),
                .textDelta("answer"),
                .done(turn: AssistantTurn(text: "child answer"), usage: nil),
            ]),
        ])
        let box = ChunkBox()
        let tool = SubagentTool(provider: child, model: "m", tools: [])

        let output = try await tool.call(
            arguments: ["prompt": .string("child task")],
            context: ToolContext(emitOutput: { box.append($0) })
        )

        #expect(output.isError == false)
        #expect(box.joined == "child answer")
    }

    @Test func aMissingPromptIsRefused() async {
        let tool = SubagentTool(provider: ScriptedProvider([]), model: "m", tools: [])
        await #expect(throws: ToolError.self) {
            _ = try await tool.call(arguments: .object([:]))
        }
    }

    @Test func aFailedChildBecomesAnErrorResult() async throws {
        // Authentication is not retried, so the child really fails.
        let child = ScriptedProvider([.failure(ProviderError.http(status: 401, body: "nope"))])
        let tool = SubagentTool(provider: child, model: "m", tools: [])

        let output = try await tool.call(arguments: ["prompt": .string("child task")])
        #expect(output.isError)
        #expect(output.content.contains("the subagent stopped"))
        #expect(output.content.contains("authentication"))
    }
}
