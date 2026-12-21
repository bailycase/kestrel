import Foundation
import Testing
@testable import AgentCore
@testable import AgentTools

#if os(macOS) || os(Linux)

/// Runs the fake MCP server over stdio and checks the client against it. The
/// fixture is plain standard-library Python, so the whole suite is skipped on a
/// machine without an interpreter rather than failing.
@Suite(.enabled(if: Python3.isAvailable, "python3 is not installed, so the fake MCP server cannot run"))
struct MCPClientTests {
    /// The fixture next to this file, found through `#filePath` so the test does
    /// not depend on the working directory.
    private func fixturePath() throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake_mcp_server.py")
        try #require(FileManager.default.fileExists(atPath: url.path), "missing fixture at \(url.path)")
        return url.path
    }

    private func makeClient(timeout: TimeInterval = 10) throws -> MCPClient {
        let command = try #require(Python3.command, "python3 is not installed")
        return try MCPClient(command: command + [try fixturePath()], timeout: timeout)
    }

    @Test func aBareExecutableNameIsResolvedOnPath() throws {
        let resolved = MCPClient.resolveExecutable("python3")
        #expect(resolved.contains("/"))
        // A name with no match stays as it was, so the launch error names it.
        #expect(MCPClient.resolveExecutable("definitely-not-a-command") == "definitely-not-a-command")
    }

    @Test func aToolsPicturesComeBackBesideItsText() async throws {
        let client = try makeClient()
        defer { client.close() }
        _ = try await client.initialize()
        let result = try await client.call(name: "picture", arguments: .object([:]))
        #expect(result.text == "a screenshot")
        #expect(result.images == [ImageAttachment(data: "aGk=", mimeType: "image/png")])
    }

    @Test func initializeReturnsServerInfo() async throws {
        let client = try makeClient()
        defer { client.close() }

        let info = try await client.initialize()
        #expect(info.name == "fake")
        #expect(info.version == "1.0")
        #expect(client.processIdentifier > 0)
    }

    @Test func initializeAcceptsAnOlderProtocolVersion() async throws {
        let client = try makeClient()
        defer { client.close() }

        let info = try await client.initialize(protocolVersion: "2024-11-05")
        #expect(info.name == "fake")
    }

    @Test func listToolsReturnsTheServersTools() async throws {
        let client = try makeClient()
        defer { client.close() }
        _ = try await client.initialize()

        let tools = try await client.listTools()
        #expect(tools.map(\.name) == ["echo", "fail"])

        let echo = try #require(tools.first { $0.name == "echo" })
        #expect(echo.description == "Return the text it is given.")
        #expect(echo.inputSchema["type"]?.stringValue == "object")
        #expect(echo.inputSchema["properties"]?["text"]?["type"]?.stringValue == "string")
        #expect(echo.inputSchema["required"] == .array([.string("text")]))

        let fail = try #require(tools.first { $0.name == "fail" })
        #expect(fail.inputSchema["type"]?.stringValue == "object")
    }

    @Test func aToolTheServerMarksReadOnlySaysSo() throws {
        let listed = try #require(MCPTool(listed: .object(["name": .string("lookup"), "annotations": .object(["readOnlyHint": .bool(true)])])))
        #expect(listed.readOnly && listed.inputSchema == .object([:]))
        #expect(MCPTool(listed: .object(["name": .string("post"), "annotations": .object(["readOnlyHint": .bool(false)])]))?.readOnly == false)
        #expect(MCPTool(listed: .object(["description": .string("no name")])) == nil)
    }

    @Test func callToolReturnsTheEchoedText() async throws {
        let client = try makeClient()
        defer { client.close() }
        _ = try await client.initialize()

        let text = try await client.callTool(name: "echo", arguments: ["text": .string("hello mcp")])
        #expect(text == "hello mcp")
    }

    @Test func callToolThrowsWhenTheResultIsAnError() async throws {
        let client = try makeClient()
        defer { client.close() }
        _ = try await client.initialize()

        do {
            _ = try await client.callTool(name: "fail", arguments: .object([:]))
            Issue.record("a tool result marked isError should throw")
        } catch let error as MCPError {
            guard case .serverError(_, let message) = error else {
                Issue.record("expected a serverError, got \(error)")
                return
            }
            #expect(message.contains("failed on purpose"))
        }
    }

    @Test func unknownToolSurfacesAsAServerError() async throws {
        let client = try makeClient()
        defer { client.close() }
        _ = try await client.initialize()

        do {
            _ = try await client.callTool(name: "does-not-exist", arguments: .object([:]))
            Issue.record("an unknown tool should throw")
        } catch let error as MCPError {
            guard case .serverError(let code, let message) = error else {
                Issue.record("expected a serverError, got \(error)")
                return
            }
            #expect(code == -32602)
            #expect(message.contains("unknown tool"))
        }
    }

    @Test func closeIsIdempotentAndReapsTheChild() async throws {
        let client = try makeClient()
        _ = try await client.initialize()
        let pid = client.processIdentifier

        client.close()
        client.close()

        // A reaped child leaves no process behind for the pid.
        let signalled = kill(pid, 0)
        let failure = errno
        #expect(signalled == -1)
        #expect(failure == ESRCH)

        // Requests after close fail instead of hanging.
        await #expect(throws: MCPError.self) {
            _ = try await client.callTool(name: "echo", arguments: ["text": .string("gone")])
        }
    }

    @Test func aRequestWithNoResponseTimesOut() async throws {
        // The fake answers `tools/call` for `slow` with nothing at all. No
        // initialize call first: its own deadline would be just as short.
        let client = try makeClient(timeout: 0.2)
        defer { client.close() }

        let started = Date()
        do {
            _ = try await client.callTool(name: "slow", arguments: .object([:]))
            Issue.record("a request with no response should time out")
        } catch let error as MCPError {
            guard case .timeout = error else {
                Issue.record("expected a timeout, got \(error)")
                return
            }
        }
        #expect(Date().timeIntervalSince(started) < 5)

        // The reader thread is still healthy, so the next request is answered.
        let text = try await client.callTool(name: "echo", arguments: ["text": .string("after timeout")])
        #expect(text == "after timeout")
    }
}

/// Spawning needs no interpreter, so these run even on a machine without python3.
@Suite struct MCPClientLaunchTests {
    @Test func aMissingExecutableFailsAtInit() {
        #expect(throws: MCPError.self) {
            _ = try MCPClient(command: ["/nonexistent/mcp-server"])
        }
        #expect(throws: MCPError.self) {
            _ = try MCPClient(command: [])
        }
    }

    @Test func theLaunchErrorNamesTheExecutable() throws {
        do {
            _ = try MCPClient(command: ["/nonexistent/mcp-server"])
            Issue.record("a missing executable should throw")
        } catch let error as MCPError {
            guard case .launchFailed(let message) = error else {
                Issue.record("expected a launchFailed, got \(error)")
                return
            }
            #expect(message.contains("/nonexistent/mcp-server"))
        }
    }
}

/// Finds a `python3` to run the fixture with. `/usr/bin/env python3` follows
/// PATH the way a shell would, which is what the harness itself would use.
enum Python3 {
    static let command: [String]? = {
        // /usr/bin/env python3 follows PATH the way a shell would.
        let viaPath = ["/usr/bin/env", "python3"]
        if runs(viaPath) { return viaPath }
        // Fall back to a search of PATH for the interpreter itself.
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            .split(separator: ":")
            .map(String.init)
        for directory in searchPaths {
            let interpreter = "\(directory)/python3"
            if FileManager.default.isExecutableFile(atPath: interpreter), runs([interpreter]) {
                return [interpreter]
            }
        }
        return nil
    }()

    static var isAvailable: Bool { command != nil }

    /// Asks the interpreter to start and exit, which also proves it is not a stub.
    private static func runs(_ command: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst()) + ["-c", "import sys"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

#endif

/// The adapter that turns an MCP tool into a harness tool, against the fake
/// server.
@Suite(.enabled(if: Python3.isAvailable, "python3 is not installed, so the fake MCP server cannot run"))
struct MCPToolAdapterTests {
    private func makeClientAndTools() async throws -> (MCPClient, [any Tool]) {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fake_mcp_server.py").path
        let command = try #require(Python3.command, "python3 is not installed")
        let client = try MCPClient(command: command + [fixture], timeout: 10)
        _ = try await client.initialize()
        let tools = try await client.listTools().map { MCPToolAdapter(client: client, tool: $0) }
        return (client, tools)
    }

    @Test func exposesTheServersSchemaAndCallsThrough() async throws {
        let (client, tools) = try await makeClientAndTools()
        defer { client.close() }

        let echo = try #require(tools.first { $0.name == "echo" })
        #expect(echo.description == "Return the text it is given.")
        #expect(echo.parameters["type"]?.stringValue == "object")
        #expect(echo.isMutating)

        let output = try await echo.call(arguments: ["text": .string("hello from mcp")])
        #expect(output.isError == false)
        #expect(output.content == "hello from mcp")
    }

    @Test func aFailingServerToolIsAnErrorResult() async throws {
        let (client, tools) = try await makeClientAndTools()
        defer { client.close() }

        let fail = try #require(tools.first { $0.name == "fail" })
        let output = try await fail.call(arguments: .object([:]))
        #expect(output.isError)
        #expect(output.content.contains("failed on purpose"))
    }
}
