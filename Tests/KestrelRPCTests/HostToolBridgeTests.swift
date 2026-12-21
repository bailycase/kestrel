import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

/// The host's side of a registered tool: what it is told, and what its answer becomes.
@Suite("Host tools")
struct HostToolBridgeTests {
    /// What the bridge writes to the host, in order.
    private final class Wire: @unchecked Sendable {
        private let lock = NSLock()
        private var records: [[String: Any]] = []
        var all: [[String: Any]] { lock.withLock { records } }
        func add(_ record: [String: Any]) { lock.withLock { records.append(record) } }
        func requests() -> [String] { all.filter { $0["type"] as? String == "tool_request" }.compactMap { $0["id"] as? String } }
        func cancels() -> [[String: String]] {
            all.filter { $0["type"] as? String == "tool_cancel" }.map { ["id": $0["id"] as? String ?? "", "reason": $0["reason"] as? String ?? ""] }
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func onlyExplicitHostReadsCanOverlapInScripts() throws {
        let bridge = HostToolBridge { _ in }
        for hint in ["", #","parallelRead":false"#, #","parallelRead":true"#] {
            let wire = #"{"name":"lookup","description":"query","parameters":{},"codemode":true\#(hint)}"#
            let definition = try JSONDecoder().decode(RPCHostTool.self, from: Data(wire.utf8))
            #expect(HostTool(definition, bridge: bridge).isMutating == !hint.hasSuffix("true"))
            #expect(try JSONDecoder().decode(RPCHostTool.self, from: JSONEncoder().encode(definition)) == definition)
        }
    }

    @Test func anAnswerWithPicturesReachesTheModelWithThem() async throws {
        let wire = Wire()
        let bridge = HostToolBridge { wire.add($0) }
        let call = Task { await bridge.request(tool: "screenshot", arguments: .object([:])) }
        try await waitFor { !wire.requests().isEmpty }
        let id = try #require(wire.requests().first)
        bridge.resume(id: id, content: "the window", isError: false, images: [ImageAttachment(data: "AAAA", mimeType: "image/png")])
        let output = await call.value
        #expect(output == ToolOutput(content: "the window", images: [ImageAttachment(data: "AAAA", mimeType: "image/png")]))
        #expect(wire.cancels().isEmpty, "an answered call cancels nothing")
    }

    @Test func anAbortTellsTheHostToStopEachWaitingCall() async throws {
        let wire = Wire()
        let bridge = HostToolBridge { wire.add($0) }
        let first = Task { await bridge.request(tool: "slow", arguments: .object([:])) }
        let second = Task { await bridge.request(tool: "slow", arguments: .object([:])) }
        try await waitFor { wire.requests().count == 2 }
        bridge.failAll("the run was aborted", notify: "aborted")
        #expect(await first.value == .error("the run was aborted"))
        #expect(await second.value == .error("the run was aborted"))
        #expect(Set(wire.cancels().map { $0["id"] ?? "" }) == Set(wire.requests()))
        #expect(wire.cancels().allSatisfy { $0["reason"] == "aborted" })
        // An answer after that changes nothing.
        bridge.resume(id: wire.requests()[0], content: "late", isError: false)
    }

    @Test func aHostThatHasGoneIsToldNothing() async throws {
        let wire = Wire()
        let bridge = HostToolBridge { wire.add($0) }
        let call = Task { await bridge.request(tool: "slow", arguments: .object([:])) }
        try await waitFor { !wire.requests().isEmpty }
        bridge.failAll("the host disconnected")
        #expect(await call.value == .error("the host disconnected"))
        #expect(wire.cancels().isEmpty)
    }

    @Test func aCancelledCallAndATimedOutOneAreCancelledOnTheHost() async throws {
        let wire = Wire()
        let bridge = HostToolBridge(timeout: 0.2) { wire.add($0) }
        let timed = await bridge.request(tool: "slow", arguments: .object([:]))
        #expect(timed == .error("the host did not answer the tool call"))
        #expect(wire.cancels() == [["id": wire.requests()[0], "reason": "timeout"]])

        let patient = HostToolBridge(timeout: 60) { wire.add($0) }
        let call = Task { await patient.request(tool: "slow", arguments: .object([:])) }
        try await waitFor { wire.requests().count == 2 }
        call.cancel()
        #expect(await call.value == .error("cancelled"))
        #expect(wire.cancels().last == ["id": wire.requests()[1], "reason": "cancelled"])
    }

    @Test func responseContentIsAStringOrBlocks() {
        #expect(toolResponseContent("plain") == RPCToolResponseContent(text: "plain"))
        #expect(toolResponseContent(nil) == RPCToolResponseContent(text: ""))
        #expect(toolResponseContent(42) == RPCToolResponseContent(text: ""))
        let blocks: [Any] = [["type": "text", "text": "a"], ["type": "image", "data": "AAAA", "mimeType": "image/png"],
                             ["type": "image", "mimeType": "image/png"], "stray", ["type": "text", "text": "b"]]
        #expect(toolResponseContent(blocks) == RPCToolResponseContent(text: "a\nb", images: [RPCImagePayload(data: "AAAA", mimeType: "image/png")]))
    }
}
