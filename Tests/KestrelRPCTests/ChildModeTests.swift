import AgentCore
import AgentTools
import Foundation
import Testing
@testable import KestrelRPC

@Suite("Child mode")
struct ChildModeTests {
    @Test func longSleepsCountAndBackgroundedOnesDoNot() {
        #expect(ChildMode.sleepSeconds("sleep 120") == 120)
        #expect(ChildMode.sleepSeconds("sleep 2m && tail log") == 120)
        #expect(ChildMode.sleepSeconds("sleep 30; sleep 40") == 70)
        #expect(ChildMode.sleepSeconds("sleep infinity") == .infinity)
        #expect(ChildMode.sleepSeconds("sleep 90 &") == 0)
        #expect(ChildMode.sleepSeconds("(sleep 90; kill 1) &") == 0)
        #expect(ChildMode.sleepSeconds("git commit -m 'sleep 600'") == 0)
        #expect(ChildMode.sleepSeconds("cmd 2>&1 | sleep 61") == 61)
        #expect(ChildMode.sleepSeconds("sleep $N") == 0)
    }

    @Test func toolNamesMapOntoKestrelsTools() {
        let workspace = Workspace(root: FileManager.default.temporaryDirectory)
        let tools = ChildMode.tools(named: ["read", "grep", "find", "ls"], workspace: workspace, outputStore: .standard, shouldStop: { false })
        #expect(tools.map(\.name) == ["read", "search"])
        #expect(ChildMode.available(["read", "grep", "ls", "bash"], tools: tools) == ["read", "grep", "ls"])
        let worker = ChildMode.tools(named: ["read", "bash", "edit", "write"], workspace: workspace, outputStore: .standard, shouldStop: { false })
        #expect(worker.map(\.name) == ["read", "edit", "write", "shell", "read_output"])
    }

    @Test func aQuestionIsTheRecordItsParentReads() async throws {
        let output = try await ParentMessageTool().call(arguments: .object([
            "message": .string("Which?"), "needsReply": .bool(true), "options": .array([.string("a"), .string("")]), "short": .string(" two\nwords "),
        ]))
        let record = try JSONSerialization.jsonObject(with: Data(output.content.utf8)) as? [String: Any]
        #expect(record?["shepherdParentMessage"] as? String == "Which?")
        #expect(record?["needsReply"] as? Bool == true)
        #expect(record?["options"] as? [String] == ["a"])
        #expect(record?["short"] as? String == "two words")
        let progress = try await ParentMessageTool().call(arguments: .object(["message": .string("halfway"), "options": .array([.string("x")])]))
        #expect(!progress.content.contains("options"))
    }

    @Test func waitReturnsWhenTheParentWrites() async throws {
        let wait = WaitTool(cwd: FileManager.default.temporaryDirectory, pending: { true }, tick: .milliseconds(10))
        let output = try await wait.call(arguments: .object(["seconds": .number(30)]))
        #expect(output.content.hasPrefix("Stopped after 0s: your parent sent you a message"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wait-\(UUID().uuidString).log")
        try "building\nTest run with 3 tests passed\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        let met = try await WaitTool(cwd: URL(fileURLWithPath: "/"), pending: { false }, tick: .milliseconds(10))
            .call(arguments: .object(["seconds": .number(5), "file": .string(file.path), "pattern": .string("Test run with")]))
        #expect(met.content.hasPrefix("Done after 0s: \(file.path) has /Test run with/."))
        #expect(met.content.contains("Last lines of"))
    }

    @Test func wireMessagesReadBackWithoutAnOpenCall() {
        let lines = [
            #"{"role":"user","content":"hi"}"#,
            #"{"role":"custom","customType":"note","content":"a note","display":false}"#,
            #"{"role":"assistant","content":[{"type":"thinking","thinking":"hm"},{"type":"toolCall","id":"c1","name":"read","arguments":{"path":"a"}}],"stopReason":"toolUse"}"#,
            #"{"role":"toolResult","toolCallId":"c1","toolName":"read","content":[{"type":"text","text":"A"}],"isError":false}"#,
            #"{"role":"assistant","content":[{"type":"toolCall","id":"c2","name":"subagent","arguments":{}}],"stopReason":"toolUse"}"#,
            "not json",
        ].joined(separator: "\n")
        let messages = WireMessages.read(Data(lines.utf8))
        #expect(messages.count == 4)
        #expect(messages[0] == .user("hi"))
        #expect(messages[1] == .user("a note"))
        if case .assistant(let turn) = messages[2] {
            #expect(turn.toolCalls.map(\.name) == ["read"])
            #expect(turn.reasoning == "hm")
        } else { Issue.record("not an assistant turn") }
        #expect(messages[3] == .tool(ToolMessage(callID: "c1", name: "read", content: "A", isError: false)))
    }
}
