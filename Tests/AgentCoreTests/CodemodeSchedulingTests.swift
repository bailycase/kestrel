#if os(macOS)
import Foundation
import Testing
import AgentCore
@testable import AgentTools

struct CodemodeSchedulingTests {
    private actor Probe {
        var events: [String] = []
        func record(_ event: String) { events.append(event) }

        // The first reader of a pair cannot finish until the other has read the file.
        func read(_ id: Int, file: URL) async throws -> String {
            record("start \(id)")
            let partner = id.isMultiple(of: 2) ? "read \(id + 1)" : "start \(id - 1)"
            let deadline = ContinuousClock.now + .seconds(2)
            while !events.contains(partner) {
                guard ContinuousClock.now < deadline else { throw ToolError.failed("reads did not overlap") }
                try await Task.sleep(for: .milliseconds(1))
            }
            let value = try String(contentsOf: file, encoding: .utf8)
            record("read \(id)")
            return "\(id):\(value)"
        }
    }

    private struct Reader: Tool {
        let probe: Probe
        let file: URL
        let name = "probe", description = "read test file", isMutating = false
        let parameters: JSONValue = [:]
        func call(arguments: JSONValue) async throws -> ToolOutput {
            try await call(arguments: arguments, context: .silent)
        }
        func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
            let value = try await probe.read(arguments["id"]!.intValue!, file: file)
            return .text("\(value):\(context.parallelLanes)")
        }
    }

    @Test(arguments: [true, false]) func readRunsOverlapBetweenMutationsAndReturnInCallOrder(gated: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        let audit = Probe()
        var gate = ToolGate(decide: { call, _ in
            await audit.record("allow " + call.id)
            return .allow()
        }, review: { call, _, _ in
            await audit.record("review " + call.id)
            return nil
        })
        gate.supportsReadPhases = true
        let reader = Reader(probe: Probe(), file: root.appendingPathComponent("file"))
        let tool = CodemodeTool(workspaceTools: [WriteTool(workspace: workspace), EditTool(workspace: workspace)])
            .includingHostTools([reader])
        let replies = try await tool.runBatch([
            .init(id: 1, name: "write", arguments: #"{"path":"file","content":"before"}"#),
            .init(id: 2, name: "probe", arguments: #"{"id":2}"#),
            .init(id: 3, name: "probe", arguments: #"{"id":3}"#),
            .init(id: 4, name: "edit", arguments: #"{"path":"file","old_string":"before","new_string":"after"}"#),
            .init(id: 5, name: "probe", arguments: #"{"id":4}"#),
            .init(id: 6, name: "probe", arguments: #"{"id":5}"#),
        ], gate: gated ? gate : nil, parent: "job")
        if gated {
            let events = await audit.events
            #expect(events.count == 12)
            #expect(events.prefix(2) == ["allow job.1", "review job.1"])
            #expect(events.dropFirst(6).prefix(2) == ["allow job.4", "review job.4"])
            for id in [2, 3, 5, 6] {
                let phase = id < 4 ? events[2..<6] : events[8..<12]
                #expect(phase.filter { $0.hasSuffix(".\(id)") } == ["allow job.\(id)", "review job.\(id)"])
            }
        }
        #expect(replies.map(\.id) == [1, 2, 3, 4, 5, 6])
        #expect(replies.filter(\.error).map(\.content).isEmpty)
        #expect(replies[1...2].map(\.content) == ["2:before:2", "3:before:2"])
        #expect(replies[4...5].map(\.content) == ["4:after:2", "5:after:2"])
    }

    @Test func shellNeedsVisibleToolAndExplicitGateAndHonorsDenyRewriteAndReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root)
        let base = CodemodeTool(workspaceTools: [ShellTool(workspace: workspace)])
        let tool = try #require(base.includingShell(ShellTool(workspace: workspace)) as? CodemodeTool)
        let command = CodemodeTool.Call(id: 1, name: "shell", arguments: #"{"command":"touch forbidden"}"#)
        var gate = ToolGate(decide: { _, _ in .allow() })
        #expect(try await tool.runBatch([command], gate: nil, parent: "job").first?.error == true)
        #expect(try await tool.runBatch([command], gate: gate, parent: "job").first?.error == true)
        gate.allowsScriptShell = true
        #expect(try await base.runBatch([command], gate: gate, parent: "job").first?.error == true)
        gate.decide = { call, _ in .deny("blocked \(call.name) \(call.id)") }
        #expect(try await tool.runBatch([command], gate: gate, parent: "job").first?.content == "blocked shell job.1")
        gate.decide = { _, _ in .allow(replacing: ["command": .string("printf approved > marker; cat marker")]) }
        gate.review = { _, args, output in
            #expect(args["command"]?.stringValue == "printf approved > marker; cat marker")
            #expect(output.content.contains("approved"))
            return .text("reviewed")
        }
        #expect(try await tool.runBatch([command], gate: gate, parent: "job").first?.content == "reviewed")
        #expect(try String(contentsOf: root.appendingPathComponent("marker"), encoding: .utf8) == "approved")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("forbidden").path))
    }

    @Test func mixedBatchPreservesGateAndReviewOrder() async throws {
        let probe = Probe()
        let gate = ToolGate(decide: { call, _ in
            await probe.record("decide \(call.id)")
            return call.name == "write" ? .deny("blocked") : .allow()
        }, review: { call, _, _ in
            await probe.record("review \(call.id)")
            return .text("reviewed")
        })
        let workspace = Workspace(root: FileManager.default.temporaryDirectory)
        let tool = CodemodeTool(workspaceTools: [ReadTool(workspace: workspace), WriteTool(workspace: workspace)])
        let replies = try await tool.runBatch([
            .init(id: 1, name: "read", arguments: "{}"),
            .init(id: 2, name: "read", arguments: "{}"),
            .init(id: 3, name: "write", arguments: "{}"),
            .init(id: 4, name: "read", arguments: "{}"),
        ], gate: gate, parent: "script")
        #expect(await probe.events == ["decide script.1", "review script.1", "decide script.2", "review script.2",
                                       "decide script.3", "decide script.4", "review script.4"])
        #expect(replies.map(\.content) == ["reviewed", "reviewed", "blocked", "reviewed"])
        #expect(replies.map(\.error) == [false, false, true, false])
    }
}
#endif
