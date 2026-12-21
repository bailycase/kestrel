import Foundation
import Testing
@testable import AgentCore

/// Old tool output kept out of what the model is sent, the conversation kept whole.
struct ContextTrimTests {
    private func run(_ calls: Int, resultSize: Int) -> [Message] {
        var messages: [Message] = [.user("start")]
        for index in 0..<calls {
            let call = ToolCall(id: "c\(index)", name: "shell", arguments: #"{"command":"cat file\#(index)"}"#)
            messages.append(.assistant(AssistantTurn(toolCalls: [call], finishReason: .toolCalls)))
            messages.append(.tool(ToolMessage(callID: call.id, name: "shell", content: String(repeating: "x", count: resultSize), isError: false)))
        }
        return messages
    }

    @Test func aHugeResultIsClippedEveryTime() {
        var limits = ContextTrim.Limits()
        limits.clipTokens = 500
        let messages = run(1, resultSize: 10_000)
        let trimmed = ContextTrim.trim(messages, before: 0, limits: limits)
        guard case .tool(let result) = trimmed[2] else { Issue.record("no result"); return }
        #expect(result.content.count < 2_100)
        #expect(result.content.contains("[output trimmed in context:"))
        #expect(ContextTrim.trim(messages, before: 0, limits: limits) == trimmed, "a pure function of the result")
    }

    @Test func aFullContextClearsItsOldestResultsInOneBatchAndKeepsTheNewest() {
        let trim = ContextTrim()
        let messages = run(30, resultSize: 20_000)
        trim.observe(promptTokens: 150_000)
        let first = trim.request(messages, window: 200_000)
        #expect(first.moved)
        guard case .tool(let oldest) = first.messages[2], case .tool(let newest) = first.messages.last! else { Issue.record("shape"); return }
        #expect(oldest.content.hasPrefix("[shell cat file0 output removed from context: about 5k tokens."))
        #expect(newest.content.count > 2000 && !newest.content.contains("removed from context"))
        // The next request clears the same, and makes no new batch until enough calls have passed.
        let again = trim.request(messages, window: 200_000)
        #expect(!again.moved && again.messages == first.messages)
    }

    @Test func aCopiedPlaceholderIsNoArgument() {
        let stub = ContextTrim.argumentStub(4200)
        #expect(ContextTrim.placeholder(in: .object(["path": .string("a.txt"), "content": .string(stub)])) == "arguments.content")
        #expect(ContextTrim.placeholder(in: .object(["command": .string("echo [1 characters removed]")])) == nil)
    }

    @Test func theBoundaryIsRememberedBesideTheSession() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("trim-\(UUID().uuidString).context-trim")
        defer { try? FileManager.default.removeItem(at: file) }
        let messages = run(30, resultSize: 20_000)
        let trim = ContextTrim(file: file)
        trim.observe(promptTokens: 150_000)
        let sent = trim.request(messages, window: 200_000).messages
        let reopened = ContextTrim(file: file)
        #expect(reopened.request(messages, window: 200_000).messages == sent)
    }
}
