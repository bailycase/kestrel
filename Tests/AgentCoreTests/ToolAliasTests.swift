import Foundation
import Testing
@testable import AgentCore
import AgentTools

/// A conversation that moved here from pi copies pi's tool names from its history: Kestrel runs each such call with its
/// own tool for the job, in that tool's terms, and never offers the names.
struct ToolAliasTests {
    private func makeWorkspace() throws -> Workspace {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("alias-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    private func coding(_ workspace: Workspace) -> [any Tool] {
        DefaultTools.coding(workspace: workspace, outputStore: ToolOutputStore(directory: workspace.root.appendingPathComponent(".outputs")))
    }

    private func arguments(_ call: ToolCall) throws -> JSONValue { try call.parsedArguments() }

    /// Runs one call in a loop over `tools`: its result, and the call the host's gate was asked about.
    private func run(_ call: ToolCall, tools: [any Tool]) async throws -> (ToolMessage, ToolCall?, [ChatRequest]) {
        let provider = ScriptedProvider([.turn(AssistantTurn(toolCalls: [call], finishReason: .toolCalls)), .turn(AssistantTurn(text: "done"))])
        let asked = Locked<ToolCall?>(nil)
        var config = AgentConfig(model: "m")
        config.toolGate = ToolGate(decide: { call, _ in asked.set(call); return .allow() })
        let (_, result) = await collect(AgentLoop.run(messages: [.user("go")], provider: provider, tools: tools, config: config))
        guard case .tool(let message)? = result?.newMessages.dropFirst().first else {
            Issue.record("no tool result: \(String(describing: result?.newMessages))")
            throw CancellationError()
        }
        return (message, asked.value, provider.requests)
    }

    @Test(arguments: ["success", "denied", "failed", "missing", "invalid"])
    func guardedCheckOnlyRunsAfterSuccess(_ mode: String) async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        var calls = [ToolCall(id: "a", name: "shell", arguments: mode == "failed" ? #"{"command":"exit 1"}"# : #"{"command":"printf ready"}"#)]
        if mode == "missing" { calls.removeAll() }
        calls.append(ToolCall(id: "b", name: "shell", arguments: mode == "invalid" ? #"{"after_success":"true","command":"touch checked"}"# : #"{"after_success":true,"command":"touch checked"}"#))
        let provider = ScriptedProvider([.turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)), .turn(AssistantTurn(text: "done"))])
        let authorized = Locked(false)
        var config = AgentConfig(model: "m")
        config.toolGate = ToolGate(decide: { call, _ in
            if call.id == "b" { authorized.set(true) }
            return mode == "denied" ? .deny("blocked") : .allow()
        })
        let (_, result) = await collect(AgentLoop.run(messages: [.user("go")], provider: provider, tools: coding(workspace), config: config))
        let messages = try #require(result).newMessages.compactMap { if case .tool(let m) = $0 { m } else { nil as ToolMessage? } }
        #expect(messages.last?.isError == (mode != "success"))
        #expect(authorized.value == (mode == "success"))
        #expect(FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("checked").path) == (mode == "success"))
    }

    @Test func scriptAndCheckInOneTurnReachTheGateInOrder() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let calls = [ToolCall(id: "a", name: "codemode", arguments: #"{"script":"return 1"}"#),
                     ToolCall(id: "b", name: "shell", arguments: #"{"command":"printf verified"}"#)]
        let provider = ScriptedProvider([.turn(AssistantTurn(toolCalls: calls, finishReason: .toolCalls)),
                                         .turn(AssistantTurn(text: "done"))])
        var config = AgentConfig(model: "m")
        let approved = Locked(false)
        config.toolGate = ToolGate(decide: { call, _ in
            if call.id == "a" {
                approved.set(true)
                return .deny("script blocked")
            }
            return approved.value ? .allow() : .deny("check ran early")
        })
        let (_, result) = await collect(AgentLoop.run(messages: [.user("go")], provider: provider,
                                                     tools: coding(workspace), config: config))
        let messages = try #require(result).newMessages.compactMap { if case .tool(let m) = $0 { m } else { nil as ToolMessage? } }
        #expect(messages.map(\.callID) == ["a", "b"])
        #expect(messages.first?.content == "script blocked")
        #expect(messages.last?.content.contains("verified") == true)
        #expect(provider.requests.count == 2)
    }

    @Test func pisBashRunsAsShellAndIsNeverOffered() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let (message, gated, requests) = try await run(ToolCall(id: "call_bash", name: "bash", arguments: #"{"command":"echo handed-over"}"#),
                                                       tools: coding(workspace))
        #expect(!message.isError, "\(message.content)")
        #expect(message.content.contains("handed-over"))
        #expect(message.name == "bash" && message.callID == "call_bash", "the result answers the model's own call")
        #expect(gated?.name == "shell" && gated?.id == "call_bash", "the host is asked about the call it runs")
        #expect(try gated.map(arguments) == ["command": .string("echo handed-over")])
        let offered = requests.first.map { $0.tools.map(\.name) } ?? []
        #expect(offered == ["shell", "codemode"], "never offered: \(offered)")
    }

    @Test func pisFileToolsRunAsKestrelsWithTheirArguments() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let tools = coding(workspace)
        let file = workspace.root.appendingPathComponent("notes.txt")

        let (wrote, _, _) = try await run(ToolCall(id: "w", name: "write", arguments: #"{"path":"notes.txt","content":"alpha\nbeta\n"}"#), tools: tools)
        #expect(!wrote.isError, "\(wrote.content)")

        let (read, readGate, _) = try await run(ToolCall(id: "r", name: "read", arguments: #"{"path":"notes.txt","offset":2,"limit":1}"#), tools: tools)
        #expect(!read.isError && read.content.hasPrefix("beta"), "\(read.content)")
        #expect(readGate?.name == "read")

        let (edited, editGate, _) = try await run(ToolCall(id: "e", name: "edit",
            arguments: #"{"path":"notes.txt","edits":[{"oldText":"beta","newText":"gamma"}]}"#), tools: tools)
        #expect(!edited.isError, "\(edited.content)")
        #expect(try String(contentsOf: file, encoding: .utf8) == "alpha\ngamma\n")
        #expect(try editGate.map(arguments)?["edits"] == .array([["oldText": .string("beta"), "newText": .string("gamma")]]), "the gate sees the call as made")

        let (legacy, _, _) = try await run(ToolCall(id: "l", name: "edit", arguments: #"{"path":"notes.txt","oldText":"alpha","newText":"delta"}"#), tools: tools)
        #expect(!legacy.isError, "\(legacy.content)")
        #expect(try String(contentsOf: file, encoding: .utf8) == "delta\ngamma\n")

        let (grep, grepGate, _) = try await run(ToolCall(id: "g", name: "grep", arguments: #"{"pattern":"GAMMA","ignoreCase":true}"#), tools: tools)
        #expect(!grep.isError && grep.content.contains("notes.txt:2:gamma"), "\(grep.content)")
        #expect(grepGate?.name == "search")
        #expect(try grepGate.map(arguments) == ["pattern": .string("(?i)GAMMA")])
    }

    @Test func pisFindAndLsRunAsCommands() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let tools = coding(workspace)
        let files = FileManager.default
        try files.createDirectory(at: workspace.root.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        for path in ["src/a.swift", "src/deep/b.swift", "src/c.txt", ".hidden"] {
            try "x".write(to: workspace.root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        let (found, gated, _) = try await run(ToolCall(id: "f", name: "find", arguments: #"{"pattern":"*.swift","path":"src"}"#), tools: tools)
        #expect(!found.isError, "\(found.content)")
        let lines = Set(found.content.split(separator: "\n").map(String.init))
        #expect(lines.isSuperset(of: ["a.swift", "deep/b.swift"]) && !lines.contains("c.txt"), "\(found.content)")
        #expect(gated?.name == "shell")

        let (listed, _, _) = try await run(ToolCall(id: "l", name: "ls", arguments: "{}"), tools: tools)
        #expect(!listed.isError, "\(listed.content)")
        #expect(Set(listed.content.split(separator: "\n").map(String.init)).isSuperset(of: [".hidden", "src/"]), "\(listed.content)")

        let (quoted, _, _) = try await run(ToolCall(id: "q", name: "ls", arguments: #"{"path":"it's; rm -rf src"}"#), tools: tools)
        #expect(quoted.isError, "a path is one word, never a command")
        #expect(files.fileExists(atPath: workspace.root.appendingPathComponent("src/a.swift").path))
    }

    @Test func grepArgumentsTranslate() {
        #expect(SearchTool.fromGrep(["pattern": .string("a.b(c)"), "literal": .bool(true), "ignoreCase": .bool(true), "path": .string("src"),
                                     "glob": .string("*.ts"), "context": .number(1), "limit": .number(5)])
                == ["pattern": .string(#"(?i)a\.b\(c\)"#), "path": .string("src"), "glob": .string("*.ts"), "context": .number(1)])
        #expect(SearchTool.fromGrep(["pattern": .string("x+")]) == ["pattern": .string("x+")])
    }

    @Test func aToolOfTheNameWinsAndAReadOnlySessionRunsNoCommand() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let echo = EchoTool(name: "bash")
        let (own, _, _) = try await run(ToolCall(id: "b", name: "bash", arguments: #"{"text":"mine"}"#), tools: [echo] + coding(workspace))
        #expect(own.content == "echo: mine" && echo.counter.count == 1)

        let (refused, _, _) = try await run(ToolCall(id: "b", name: "bash", arguments: #"{"command":"touch made"}"#),
                                            tools: DefaultTools.readOnly(workspace: workspace))
        #expect(refused.isError && refused.content.contains("no tool named bash"), "\(refused.content)")
        #expect(!FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("made").path))

        let (unknown, _, _) = try await run(ToolCall(id: "u", name: "nope", arguments: "{}"), tools: coding(workspace))
        #expect(unknown.isError && unknown.content.contains("no tool named nope"))
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
