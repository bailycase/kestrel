import Foundation
import Testing
@testable import AgentCore
import AgentTools

@Suite("Stored tool output")
struct ToolOutputStoreTests {
    private func store() -> ToolOutputStore {
        ToolOutputStore(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("outputs-\(UUID().uuidString)", isDirectory: true))
    }

    @Test func pagesThroughLines() throws {
        let outputs = store()
        let content = (1...1_000).map { "line \($0)" }.joined(separator: "\n")
        let id = try #require(outputs.write(content))
        let first = try #require(outputs.read(id: id, offset: 0, limit: 10))
        #expect(first.text.hasPrefix("line 1\n"))
        #expect(first.lastLine == 10)
        #expect(first.totalLines == 1_000)
        let end = try #require(outputs.read(id: id, offset: 995, limit: 10))
        #expect(end.firstLine == 996)
        #expect(end.lastLine == 1_000)
    }

    @Test func pagesPreserveLineBytesAndClampBeyondTheEnd() async throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let id = try #require(outputs.write("α\r\n\n👩🏽‍💻\n"))
        let page = try #require(outputs.read(id: id, offset: 0, limit: 3))
        #expect(Array(page.text.utf8) == Array("α\r\n\n👩🏽‍💻".utf8))
        #expect(page.firstLine == 1)
        #expect(page.lastLine == 3)
        #expect(page.totalLines == 4)
        #expect(outputs.read(id: id, offset: Int.max) == .init(text: "", firstLine: 4, lastLine: 4, totalLines: 4))
        let first = try await ReadOutputTool(store: outputs).call(arguments: [
            "call_id": .string(id), "offset": .number(Double(Int.min)), "limit": .number(1),
        ])
        #expect(Array(first.content.utf8) == Array("[lines 1-1 of 4]\nα\r".utf8))
    }

    @Test func largeOutputRetainsExactPagesAndClampsToFinalLine() throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let prefix = String(repeating: "0123456789\r\n", count: 12_000)
        for tail in [String(repeating: "z", count: 161), "\u{FEFF}e\u{301}👩🏽‍💻", ""] {
            let id = try #require(outputs.write(prefix + tail))
            let page = try #require(outputs.read(id: id, offset: 11_998, limit: 2))
            #expect(page == .init(text: "0123456789\r\n0123456789\r",
                                  firstLine: 11_999, lastLine: 12_000, totalLines: 12_001))
            let last = try #require(outputs.read(id: id, offset: .max))
            #expect(last == .init(text: tail, firstLine: 12_001, lastLine: 12_001, totalLines: 12_001))
            #expect(Array(last.text.utf8) == Array(tail.utf8))
        }

        let id = try #require(outputs.write(prefix))
        try (Data(prefix.utf8) + Data([0xED, 0xA0, 0x80])).write(
            to: outputs.directory.appendingPathComponent(id + ".txt")
        )
        #expect(outputs.read(id: id, limit: 1) == nil)
    }

    @Test func concurrentPagesKeepTheirOwnBytesAndLineNumbers() async throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let prefix = String(repeating: "synthetic output line π\r\n", count: 40_000)
        let requests = try (0..<8).map { index in
            let tail = "saved output \(index) e\u{301}"
            return (id: try #require(outputs.write(prefix + tail)), tail: tail)
        }
        await withTaskGroup(of: Void.self) { group in
            for request in requests {
                group.addTask {
                    let page = outputs.read(id: request.id, offset: 40_000, limit: 1)
                    #expect(page == .init(text: request.tail, firstLine: 40_001, lastLine: 40_001, totalLines: 40_001))
                    #expect(page?.text.utf8.elementsEqual(request.tail.utf8) == true)
                }
            }
        }
    }

    @Test func refusesIdsThatArePaths() throws {
        let outputs = store()
        #expect(outputs.read(id: "../secrets", offset: 0, limit: 1) == nil)
        #expect(outputs.read(id: "", offset: 0, limit: 1) == nil)
    }

    @Test func usagePreviewPreservesDiagnosticsAndPagesTheExactOriginal() throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let prefix = "exit code: 129\nwarning: not a repository\nusage: example [options]\n"
        let options = String(repeating: "    --example  description of an option\n", count: 180)
        let suffix = "next command failed\n" + String(repeating: "    detail\n", count: 12)
        let original = prefix + options + suffix
        let preview = try #require(AgentLoop.pagedUsage(original, store: outputs))
        #expect(preview.hasPrefix(prefix))
        #expect(preview.hasSuffix(suffix))
        #expect(preview.contains("offset: 4, limit: 40"))
        let start = try #require(preview.range(of: "call_id: \"")).upperBound
        let page = try #require(outputs.read(id: String(preview[start...].prefix(36)), offset: 0, limit: 300))
        #expect(page.text == original)
        #expect(AgentLoop.pagedUsage(prefix + suffix + options, store: outputs) == nil)
        #expect(AgentLoop.pagedUsage(options, store: outputs) == nil)
        let file = outputs.directory.appendingPathComponent("file")
        try Data().write(to: file)
        let blocked = ToolOutputStore(directory: file)
        #expect(AgentLoop.pagedUsage(original, store: blocked) == nil)
    }

    @Test func truncationKeepsTheFullTextReachable() throws {
        let outputs = store()
        let content = String(repeating: "abcdefghij\n", count: 20_000)
        let message = AgentLoop.truncate(content, store: outputs, limit: 400)
        #expect(message.count < content.count / 10)
        let marker = "read_output call_id="
        let range = try #require(message.range(of: marker))
        let id = message[range.upperBound...].prefix(36)
        let page = try #require(outputs.read(id: String(id), offset: 0, limit: 5))
        #expect(page.text.hasPrefix("abcdefghij\n"))
        #expect(page.totalLines == 20_001)
        #expect(message.contains("220000 bytes, 20001 lines total"))
    }

    @Test func spillCountsOnlyLFIncludingInTheFinalPartialBlock() throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        // Dense LF blocks exercise the vector sum. CRLF counts once; the
        // Unicode separator and a bare CR do not start another stored line.
        let content = String(repeating: "\n", count: 131_072) + "café\u{2028}\r\nend\r\n"
        let message = AgentLoop.truncate(content, store: outputs, limit: 400)
        #expect(message.contains("131075 lines total"))
        let idStart = try #require(message.range(of: "read_output call_id=")).upperBound
        let page = try #require(outputs.read(id: String(message[idStart...].prefix(36)), offset: 131_072, limit: 3))
        #expect(page == .init(text: "café\u{2028}\r\nend\r\n", firstLine: 131_073, lastLine: 131_075, totalLines: 131_075))
        #expect(Array(page.text.utf8) == Array("café\u{2028}\r\nend\r\n".utf8))
    }

    @Test func truncationBoundsPreviewByBytesEvenForOneVeryLongGrapheme() throws {
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let content = "a" + String(repeating: "\u{301}", count: 4096) + "\nlast line"
        let message = AgentLoop.truncate(content, store: outputs, limit: 400)
        let separator = try #require(message.range(of: "\n\n[output truncated:"))
        let preview = message[..<separator.lowerBound]
        #expect(!preview.isEmpty)
        #expect(preview.utf8.count <= 100)
        #expect(content.utf8.starts(with: preview.utf8))
        #expect(message.contains("2 lines total"))
        let idStart = try #require(message.range(of: "read_output call_id=")).upperBound
        let page = try #require(outputs.read(id: String(message[idStart...].prefix(36)), limit: 2))
        #expect(page.text == content)
    }

    @Test func readToolReturnsAPage() async throws {
        let outputs = store()
        let id = try #require(outputs.write("one\ntwo\nthree"))
        let tool = ReadOutputTool(store: outputs)
        let output = try await tool.call(arguments: [
            "call_id": .string(id), "offset": .number(2), "limit": .number(2)
        ])
        #expect(!output.isError)
        #expect(output.content.contains("lines 2-3 of 3"))
        #expect(output.content.contains("two\nthree"))
    }

    @Test func readToolRejectsAnUnknownId() async throws {
        let tool = ReadOutputTool(store: store())
        let output = try await tool.call(arguments: ["call_id": .string("nope")])
        #expect(output.isError)
    }

    struct BigTool: Tool {
        let name = "big"
        let description = "returns a lot"
        let parameters: JSONValue = .object(["type": .string("object")])
        func call(arguments: JSONValue) async throws -> ToolOutput {
            .text(String(repeating: "data line\n", count: 5_000))
        }
    }

    @Test func theLoopSpillsOversizedResults() async throws {
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "c1", name: "big", arguments: "{}")], finishReason: .toolCalls)),
            .turn(.init(text: "done"))
        ])
        let outputs = store()
        defer { try? FileManager.default.removeItem(at: outputs.directory) }
        let config = AgentConfig(model: "m", outputStore: outputs, outputLimitBytes: 1_000)
        var result: RunResult?
        var published: ToolMessage?
        for await event in AgentLoop.run(
            messages: [.user("go")], provider: provider, tools: [BigTool()], config: config
        ) {
            if case .finished(let finished) = event { result = finished }
            if case .toolFinished(let message) = event { published = message }
        }
        let toolMessage = result?.newMessages.compactMap { message -> ToolMessage? in
            if case .tool(let stored) = message { return stored }
            return nil
        }.first
        #expect(toolMessage?.content.contains("read_output call_id=") == true)
        #expect((toolMessage?.content.count ?? 0) < 2_000)
        #expect(toolMessage == published)
        #expect(try FileManager.default.contentsOfDirectory(atPath: outputs.directory.path).count == 1)
    }
}
