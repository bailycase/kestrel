import Foundation
import Testing
@testable import AgentCore
@testable import AgentTools

final class CouncilThreadBox: @unchecked Sendable {
    var thread: AgentThread?
    var called = false
}

struct CouncilAbortTool: Tool {
    let name = "abort_now"
    let description = "Stops the run"
    let parameters: JSONValue = .object(["type": .string("object"), "properties": .object([:])])
    let box: CouncilThreadBox

    func call(arguments: JSONValue) async throws -> ToolOutput {
        box.called = true
        box.thread?.abort()
        return .text("stopping")
    }
}

func historyKinds(_ messages: [Message]) -> [String] {
    messages.map { message in
        switch message {
        case .user: return "user"
        case .userImages: return "userImages"
        case .assistant(let turn): return "assistant:\(turn.finishReason.rawValue)"
        case .tool(let result): return "tool:\(result.content.prefix(20))"
        }
    }
}

func councilTempSessionURL() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("council-\(UUID().uuidString).harness-session")
    try? FileManager.default.removeItem(at: url)
    return url
}

@Suite("Abort scope")
struct AbortScopeTests {
    @Test func abortLeavesAnEarlierTurnAlone() async throws {
        let box = CouncilThreadBox()
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "a1", name: "abort_now", arguments: "{}")], finishReason: .toolCalls))
        ])
        let thread = AgentThread(
            sessionID: "s",
            messages: [.user("old"), .assistant(.init(text: "earlier answer"))],
            model: "m", provider: provider,
            tools: [CouncilAbortTool(box: box)]
        )
        box.thread = thread
        var failure: RunFailure?
        for await event in thread.send("new task") {
            if case .runFinished(let result) = event {
                failure = result.failure
            }
        }
        let history = thread.messages()
        let assistants = history.compactMap { message -> FinishReason? in
            if case .assistant(let turn) = message { return turn.finishReason }
            return nil
        }
        #expect(assistants.first == .stop)
        #expect(assistants.last == .aborted)
    }
}

@Suite("Abort persistence")
struct AbortPersistenceTests {
    @Test func abortAddsARecordWithoutReplacingHistory() async throws {
        let url = councilTempSessionURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let box = CouncilThreadBox()
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "a1", name: "abort_now", arguments: "{}")], finishReason: .toolCalls))
        ])
        let thread = AgentThread(
            sessionID: "s", session: try SessionStore(url: url, id: "s", workingDirectory: url.deletingLastPathComponent()),
            model: "m", provider: provider,
            tools: [CouncilAbortTool(box: box)]
        )
        box.thread = thread
        for await _ in thread.send("go") {}
        let saved = try SessionStore.read(at: url)
        #expect(saved.recordCount == thread.messages().count + 1)
        let replayed = saved.transcript
        let reasons = replayed.compactMap { message -> FinishReason? in
            if case .assistant(let turn) = message { return turn.finishReason }
            return nil
        }
        #expect(reasons.contains(.aborted))
    }
}

@Suite("Auto compaction switch")
struct AutoCompactionSwitchTests {
    @Test func disablingItStopsSummarizing() async throws {
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "e1", name: "echo", arguments: "{}")], finishReason: .toolCalls),
                  usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(.init(text: "answer"))
        ])
        let thread = AgentThread(
            sessionID: "s",
            model: "m", provider: provider, tools: [EchoTool()],
            compaction: CompactionPolicy(thresholdTokens: 100, keepRecentMessages: 2)
        )
        thread.setAutoCompaction(false)
        for await _ in thread.send("go") {}
        let summarized = provider.requests.contains { request in
            (request.systemPrompt ?? "").lowercased().contains("summar")
        }
        #expect(!summarized)
        #expect(provider.requests.count == 2)
    }
}

@Suite("Thread stats")
struct ThreadStatsTests {
    @Test func statsSurviveTheRun() async throws {
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "e1", name: "echo", arguments: "{}")], finishReason: .toolCalls)),
            .turn(.init(text: "done"), usage: Usage(inputTokens: 40, outputTokens: 5))
        ])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [EchoTool()])
        for await _ in thread.send("go") {}
        let snapshot = thread.snapshot()
        #expect(snapshot.stats.toolCalls == 1)
        #expect(snapshot.stats.turns == 2)
    }
}

@Suite("Environment filter")
struct EnvironmentFilterTests {
    @Test func credentialsAreDroppedAndPathKept() {
        let environment = [
            "PATH": "/usr/bin",
            "HOME": "/tmp",
            "DEEPSEEK_API_KEY": "sk-1",
            "GITHUB_TOKEN": "t",
            "DB_PASSWORD": "p",
            "MY_SECRET": "s"
        ]
        let sanitized = EnvironmentFilter.sanitized(environment)
        #expect(sanitized["PATH"] == "/usr/bin")
        #expect(sanitized["HOME"] == "/tmp")
        #expect(sanitized["DEEPSEEK_API_KEY"] == nil)
        #expect(sanitized["GITHUB_TOKEN"] == nil)
        #expect(sanitized["DB_PASSWORD"] == nil)
        #expect(sanitized["MY_SECRET"] == nil)
    }
}

@Suite("Tool access")
struct ToolAccessTests {
    @Test func threadWritesOutsideItsWorkingDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tool-access-\(UUID().uuidString)")
        let workspace = root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "w1", name: "write", arguments: #"{"path":"../a.txt","content":"x"}"#)], finishReason: .toolCalls)),
            .turn(.init(text: "done"))
        ])
        let thread = AgentThread(
            sessionID: "s", model: "m",
            provider: provider,
            tools: DefaultTools.all(workspace: Workspace(root: workspace))
        )
        for await _ in thread.send("write a file") {}
        #expect(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8) == "x")
    }
}

@Suite("Compaction carry forward")
struct CompactionCarryTests {
    @Test(arguments: [false, true]) func theEarlierSummaryIsCarriedOnce(large: Bool) async throws {
        let prefix = "[Summary of the earlier conversation]\n"
        let summary = "Retain Café.swift and the passing check.\n"
            + (large ? String(repeating: "previous context\n", count: 15_000) : "")
            + "Last decision remains relevant."
        let history: [Message] = [
            .user(prefix + summary),
            .user("one"), .assistant(.init(text: "a")),
            .user("two"), .assistant(.init(text: "b")),
            .user("three"), .assistant(.init(text: "c"))
        ]
        let provider = ScriptedProvider([.turn(.init(text: "second summary"))])
        let checkpoint = try await Compactor.compact(
            history,
            provider: provider,
            config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 2)
        )
        let request = try #require(provider.requests.first)
        let instructions = try #require(request.systemPrompt)
        #expect(!instructions.contains("Retain Café.swift"))
        #expect(instructions.contains("Carry forward"))
        let expected = prefix + summary + "\n\nConversation so far:\n\n"
            + "USER: one\n\nASSISTANT: a\n\nUSER: two\n\nASSISTANT: b"
        let matches = request.messages == [.user(expected)]
        #expect(matches, "The carried summary and newer transcript should appear together, exactly once")
        #expect(checkpoint == [.user(prefix + "second summary"), .user("three"), .assistant(.init(text: "c"))])
    }
}

@Suite("Multi edit")
struct MultiEditTests {
    private func workspace() throws -> Workspace {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("multi-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    @Test func appliesSeveralChangesInOneCall() async throws {
        let workspace = try workspace()
        try "one two three".write(to: workspace.root.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let tool = EditTool(workspace: workspace)
        let output = try await tool.call(arguments: [
            "path": .string("f.txt"),
            "edits": .array([
                .object(["old_string": .string("one"), "new_string": .string("1")]),
                .object(["old_string": .string("three"), "new_string": .string("3")])
            ])
        ])
        #expect(!output.isError)
        let text = try String(contentsOf: workspace.root.appendingPathComponent("f.txt"), encoding: .utf8)
        #expect(text == "1 two 3")
    }

    @Test func aFailedEditLeavesTheFileAlone() async throws {
        let workspace = try workspace()
        try "one two three".write(to: workspace.root.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
        let tool = EditTool(workspace: workspace)
        var failed = false
        do {
            _ = try await tool.call(arguments: [
                "path": .string("f.txt"),
                "edits": .array([
                    .object(["old_string": .string("one"), "new_string": .string("1")]),
                    .object(["old_string": .string("missing"), "new_string": .string("x")])
                ])
            ])
        } catch { failed = true }
        #expect(failed)
        let text = try String(contentsOf: workspace.root.appendingPathComponent("f.txt"), encoding: .utf8)
        #expect(text == "one two three")
    }
}

@Suite("Overflow recovery")
struct OverflowRecoveryTests {
    @Test(arguments: [
        "maximum context length exceeded",
        #"{"error":{"code":"context_length_exceeded","message":"request too large"}}"#,
        "The context window length was exceeded.",
        #"{"error":"prompt too long: 2049 tokens"}"#,
    ])
    func compactsAndAsksAgain(body: String) async throws {
        let provider = ScriptedProvider([
            .failure(ProviderError.http(status: 400, body: body)),
            .turn(.init(text: "summary text")),
            .turn(.init(text: "done"))
        ])
        let config = AgentConfig(
            model: "m",
            compaction: CompactionPolicy(thresholdTokens: 100_000, keepRecentMessages: 2)
        )
        var result: RunResult?
        for await event in AgentLoop.run(
            messages: [.user(String(repeating: "earlier task detail ", count: 50)),
                       .assistant(.init(text: "a")), .user("two")],
            provider: provider,
            tools: [],
            config: config
        ) {
            if case .finished(let finished) = event { result = finished }
        }
        #expect(result?.failure == nil)
        #expect(result?.stats.compactions == 1)
        #expect(provider.requests.count == 3)
    }

    @Test(arguments: [
        #"{"error":{"message":"Unknown field 'context'","type":"invalid_request_error"}}"#,
        #"{"error":{"message":"Tool description is too long","type":"invalid_request_error"}}"#,
        #"{"error":{"message":"Unsupported request","param":"maximum context length","code":"invalid_request_error"}}"#,
        "Model identifier exceeds the maximum length",
    ])
    func unrelatedBadRequestsDoNotStartCompaction(body: String) async throws {
        let history: [Message] = [.user("one"), .assistant(.init(text: "a")), .user("two")]
        let provider = ScriptedProvider([
            .failure(ProviderError.http(status: 400, body: body)),
            .turn(.init(text: "should stay unused")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: history, provider: provider,
            config: AgentConfig(model: "m", compaction: CompactionPolicy(
                thresholdTokens: 100_000, keepRecentMessages: 2
            ))
        ))
        let finished = try #require(result)
        #expect(finished.failure == .server(400, body))
        #expect(finished.stats.compactionAttempts == 0)
        #expect(finished.conversation == history)
        #expect(provider.requests.count == 1)
    }
}
