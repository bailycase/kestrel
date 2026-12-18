import Foundation
import Testing
@testable import AgentCore
import AgentTools

/// Collects the chunks a tool publishes while it runs. `emitOutput` is
/// `@Sendable`, so the box guards its own state.
final class EmittedChunks: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ chunk: String) {
        lock.lock()
        values.append(chunk)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    var joined: String { all.joined() }
}

/// Publishes each chunk through the context, then returns a fixed result.
struct StreamingTool: Tool {
    let name: String
    let chunks: [String]
    let answer: String

    init(name: String = "stream", chunks: [String] = ["one", "two"], answer: String = "streamed") {
        self.name = name
        self.chunks = chunks
        self.answer = answer
    }

    var description: String { "publishes output while it runs" }
    var parameters: JSONValue {
        .object(["type": .string("object"), "properties": .object([:])])
    }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        .text(answer)
    }

    func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        for chunk in chunks {
            context.emitOutput(chunk)
        }
        return .text(answer)
    }
}

/// Streams on its own mutation key, pausing between chunks so two calls overlap.
struct KeyedStreamingTool: Tool {
    let name: String
    let key: String
    let chunks: [String]
    var parallelStarts: EmittedChunks? = nil

    var description: String { "streams on a shared mutation key" }
    var parameters: JSONValue {
        .object(["type": .string("object"), "properties": .object([:])])
    }

    func mutationKey(arguments: JSONValue) -> String? { key }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        .text("finished \(name)")
    }

    func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        if let parallelStarts {
            parallelStarts.append(name)
            // A serialized scheduler can't reach the other tool before this returns.
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(2)
            while parallelStarts.all.count < 2 {
                guard clock.now < deadline else { throw ToolError.failed("independent tool did not start") }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        for chunk in chunks {
            context.emitOutput(chunk)
            try? await Task.sleep(for: .milliseconds(20))
        }
        return .text("finished \(name)")
    }
}

func streamedChunks(_ events: [AgentEvent]) -> [(callID: String, chunk: String)] {
    events.compactMap { event in
        if case .toolOutput(let callID, let chunk) = event { return (callID, chunk) }
        return nil
    }
}

struct ToolStreamingTests {
    private func makeWorkspace() throws -> Workspace {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tool-streaming-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    @Test func resultOnlyRunKeepsTheToolResult() async throws {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall("stream")], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        var config = AgentConfig(model: "m")
        config.streamsToolOutput = false
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [StreamingTool()], config: config
        ))
        #expect(streamedChunks(events).isEmpty)
        let finished = events.compactMap { event -> ToolMessage? in
            if case .toolFinished(let message) = event { return message }
            return nil
        }
        #expect(finished.count == 1)
        let message = try #require(finished.first)
        #expect(message.content == "streamed" && !message.isError)
        #expect(result?.failure == nil)
        #expect(provider.requests.last?.messages.contains(.tool(message)) == true)
    }

    @Test func chunksArriveInOrderBeforeTheResult() async {
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall("stream")], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider,
            tools: [StreamingTool(chunks: ["one", "two"])],
            config: AgentConfig(model: "m")
        ))

        let chunks = streamedChunks(events)
        #expect(chunks.map { $0.chunk } == ["one", "two"])
        #expect(chunks.allSatisfy { $0.callID == "call_1" })

        // Every chunk lands before the call's result.
        let finishedAt = events.firstIndex { event in
            if case .toolFinished = event { return true }
            return false
        }
        let lastChunkAt = events.lastIndex { event in
            if case .toolOutput = event { return true }
            return false
        }
        #expect(finishedAt != nil)
        #expect(lastChunkAt != nil)
        if let finishedAt, let lastChunkAt {
            #expect(lastChunkAt < finishedAt)
        }

        // Streaming does not change the result the model sees.
        #expect(result?.failure == nil)
        if case .tool(let message)? = result?.newMessages[1] {
            #expect(message.content == "streamed")
            #expect(message.isError == false)
        } else {
            Issue.record("expected the tool result at index 1")
        }
    }

    @Test func toolWithoutContextStillWorks() async throws {
        // EchoTool implements only `call(arguments:)`, so it runs on the
        // protocol's forwarding default.
        let output = try await EchoTool().call(arguments: ["text": .string("hi")], context: .silent)
        #expect(output.content == "echo: hi")

        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "ok")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [EchoTool()],
            config: AgentConfig(model: "m")
        ))

        #expect(streamedChunks(events).isEmpty)
        if case .tool(let message)? = result?.newMessages[1] {
            #expect(message.content == "echo: hi")
        } else {
            Issue.record("expected the tool result at index 1")
        }
    }

    #if os(macOS) || os(Linux)
    @Test(.timeLimit(.minutes(1))) func shellStreamsOutputWhileTheCommandRuns() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }

        let emitted = EmittedChunks()
        // The trailing sleep keeps the process alive after the last line, so a
        // poll sees it before the exit. Nothing is published after that.
        let output = try await ShellTool(workspace: workspace).call(
            arguments: ["command": .string("echo first; sleep 0.5; echo second; sleep 0.5")],
            context: ToolContext { chunk in emitted.append(chunk) }
        )

        #expect(emitted.all.count >= 2)
        #expect(emitted.joined == "first\nsecond\n")
        // The result must still carry the same complete output for the model.
        #expect(output.content == "exit code: 0\nfirst\nsecond\n")
        #expect(output.isError == false)
    }

    @Test(.timeLimit(.minutes(1))) func shellPreservesUTF8AcrossWrites() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let emitted = EmittedChunks()
        let padding = String(repeating: "x", count: 8192 - 5)
        // The emoji spans separate writes; é straddles an 8 KiB chunk boundary.
        let tail = Data([0x98, 0x80]) + Data((padding + "é last\n").utf8)
        try tail.write(to: workspace.root.appendingPathComponent("tail"))
        let output = try await ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", #"""
            printf 'first \360\237'
            until [ -f ready ]; do /bin/sleep 0.02; done
            /bin/cat tail
            until [ -f done ]; do /bin/sleep 0.02; done
            """#],
            cwd: workspace.root, timeout: 6,
            onOutput: { chunk in
                emitted.append(chunk)
                // Make the child wait until each part has been streamed, even on a loaded machine.
                let marker = chunk.hasPrefix("first") ? "ready" : emitted.joined.hasSuffix("last\n") ? "done" : nil
                if let marker {
                    _ = FileManager.default.createFile(atPath: workspace.root.appendingPathComponent(marker).path,
                                                       contents: Data())
                }
            }
        )
        #expect(output.exitCode == 0)
        #expect(!output.timedOut)
        #expect(output.output == "first 😀" + padding + "é last\n")
        #expect(emitted.joined == output.output)
        #expect(emitted.all.allSatisfy { $0.utf8.count <= 8192 })
    }
    @Test func shellSeesEarlierWriteAndPublishesBeforeLaterRead() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [
                toolCall("write", #"{"path":"input.txt","content":"ready"}"#, id: "write"),
                toolCall("shell", #"{"command":"test \"$(/bin/cat input.txt)\" = ready && printf verified > output.txt"}"#, id: "check"),
                toolCall("read", #"{"path":"output.txt"}"#, id: "read"),
            ], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("write, check, then read")], provider: provider,
            tools: [DelayedWrite(workspace: workspace), ShellTool(workspace: workspace), ReadTool(workspace: workspace)],
            config: AgentConfig(model: "m")
        ))
        let results = try #require(result).newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let tool) = message { return tool }
            return nil
        }
        #expect(results.map(\.callID) == ["write", "check", "read"])
        #expect(results.map(\.isError) == [false, false, false])
        #expect(results.last?.content == "verified")
    }

    @Test func callsAfterShellUseTheUpdatedFileAliases() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try Data("old".utf8).write(to: workspace.root.appendingPathComponent("note.txt"))
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [
                toolCall("shell", #"{"command":"/bin/ln -s note.txt alias.txt"}"#, id: "alias"),
                toolCall("write", #"{"path":"note.txt","content":"updated"}"#, id: "write"),
                toolCall("read", #"{"path":"alias.txt"}"#, id: "read"),
            ], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        var config = AgentConfig(model: "m")
        config.recordTurnTimings = true
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("make an alias, update the file, then read it through the alias")], provider: provider,
            tools: [ShellTool(workspace: workspace), DelayedWrite(workspace: workspace), ReadTool(workspace: workspace)],
            config: config
        ))
        let run = try #require(result)
        let tools = run.newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let tool) = message { return tool }
            return nil
        }
        #expect(tools.map(\.isError) == [false, false, false])
        #expect(tools.last?.content == "updated")
        let targets = try #require(run.stats.turnTimings.first?.toolOutcomes).compactMap(\.targetID)
        try #require(targets.count == 3)
        #expect(targets[1] == targets[2])
    }
    #endif

    private struct DelayedWrite: Tool {
        let workspace: Workspace
        let name = "write"
        let description = "Writes a test fixture after a delay"
        let parameters = JSONValue.object([:])
        func mutationKey(arguments: JSONValue) -> String? {
            WriteTool(workspace: workspace).mutationKey(arguments: arguments)
        }
        func call(arguments: JSONValue) async throws -> ToolOutput {
            try await Task.sleep(for: .milliseconds(200))
            return try await WriteTool(workspace: workspace).call(arguments: arguments)
        }
    }

    @Test func readSeesEarlierWriteToTheSameFile() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try Data("old".utf8).write(to: workspace.root.appendingPathComponent("note.txt"))
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [
                toolCall("read", #"{"path":"note.txt"}"#, id: "before"),
                toolCall("write", #"{"path":"note.txt","content":"updated"}"#, id: "write"),
                toolCall("read", #"{"path":"./note.txt"}"#, id: "after"),
            ], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("read, update, then read")], provider: provider,
            tools: [DelayedWrite(workspace: workspace), ReadTool(workspace: workspace)],
            config: AgentConfig(model: "m")
        ))
        let reads = try #require(result).newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let tool) = message, tool.name == "read" { return tool }
            return nil
        }
        #expect(reads.map(\.callID) == ["before", "after"])
        #expect(reads.map(\.content) == ["old", "updated"])
        #expect(reads.allSatisfy { !$0.isError })
    }

    #if os(macOS) || os(Linux)
    @Test(.enabled(if: MCPClient.resolveExecutable("rg") != "rg", "ripgrep is not installed"))
    func searchesRunInOrderAroundABatchedWrite() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        try Data("before\n".utf8).write(to: workspace.root.appendingPathComponent("note.txt"))
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [
                toolCall("search", #"{"pattern":"before","path":".","context":0}"#, id: "before"),
                toolCall("write", #"{"path":"note.txt","content":"after\n"}"#, id: "write"),
                toolCall("search", #"{"pattern":"after","path":".","context":0}"#, id: "after"),
            ], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "done")),
        ])
        let (_, result) = await collect(AgentLoop.run(
            messages: [.user("search, update, then search again")], provider: provider,
            tools: [DelayedWrite(workspace: workspace), SearchTool(workspace: workspace)],
            config: AgentConfig(model: "m")
        ))
        let outputs = try #require(result).newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let tool) = message { return tool }
            return nil
        }
        #expect(outputs.map(\.callID) == ["before", "write", "after"])
        #expect(outputs.map(\.isError) == [false, false, false])
        #expect(outputs.first?.content.contains("note.txt:1:before") == true)
        #expect(outputs.last?.content.contains("note.txt:1:after") == true)
    }
    #endif

    @Test func serialCallPublishesItsResultBeforeTheNextCallStreams() async throws {
        let tools: [any Tool] = [
            KeyedStreamingTool(name: "first", key: "shared", chunks: ["first output"]),
            KeyedStreamingTool(name: "second", key: "shared", chunks: ["second output"]),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(
                toolCalls: [toolCall("first", "{}", id: "first"), toolCall("second", "{}", id: "second")],
                finishReason: .toolCalls
            )),
            .turn(AssistantTurn(text: "done")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: tools,
            config: AgentConfig(model: "m")
        ))
        let firstFinished = try #require(events.firstIndex {
            if case .toolFinished(let message) = $0 { return message.callID == "first" }
            return false
        })
        let secondStarted = try #require(events.firstIndex {
            if case .toolStarted(let call) = $0 { return call.id == "second" }
            return false
        })
        let secondOutput = try #require(events.firstIndex {
            if case .toolOutput(let id, _) = $0 { return id == "second" }
            return false
        })
        #expect(firstFinished < secondStarted)
        #expect(secondStarted < secondOutput)
        #expect(result?.failure == nil)
    }

    @Test func independentCallsOverlapAndKeepTheirOwnCallID() async {
        let starts = EmittedChunks()
        let tools: [any Tool] = [
            KeyedStreamingTool(name: "left", key: "left", chunks: ["l1", "l2"], parallelStarts: starts),
            KeyedStreamingTool(name: "right", key: "right", chunks: ["r1", "r2"], parallelStarts: starts),
        ]
        let provider = ScriptedProvider([
            .turn(AssistantTurn(
                toolCalls: [toolCall("left", "{}", id: "call_left"), toolCall("right", "{}", id: "call_right")],
                finishReason: .toolCalls
            )),
            .turn(AssistantTurn(text: "done")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: tools,
            config: AgentConfig(model: "m")
        ))

        let chunks = streamedChunks(events)
        #expect(!chunks.isEmpty)
        #expect(chunks.allSatisfy { !$0.callID.isEmpty })
        #expect(Set(chunks.map { $0.callID }) == ["call_left", "call_right"])

        // Interleaving is fine; each call's own chunks still arrive in order.
        for (callID, expected) in [("call_left", ["l1", "l2"]), ("call_right", ["r1", "r2"])] {
            #expect(chunks.filter { $0.callID == callID }.map { $0.chunk } == expected)
        }

        #expect(result?.failure == nil)
        let results = result?.newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let tool) = message { return tool }
            return nil
        }
        #expect(results?.map(\.callID) == ["call_left", "call_right"])
        #expect(results?.map(\.content) == ["finished left", "finished right"])
    }
}
