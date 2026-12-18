import Foundation
import Testing
@testable import AgentCore
import AgentTools

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func set() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

struct ToolTests {
    private func makeWorkspace() throws -> Workspace {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tool-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Workspace(root: root)
    }

    @Test func writeThenRead() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }

        let write = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("dir/a.txt"), "content": .string("one\ntwo\nthree"),
        ])
        #expect(write.isError == false)

        let read = try await ReadTool(workspace: workspace).call(arguments: ["path": .string("dir/a.txt")])
        #expect(read.content == "one\ntwo\nthree")

        let offset = try await ReadTool(workspace: workspace).call(arguments: [
            "path": .string("dir/a.txt"), "offset": .number(2), "limit": .number(1),
        ])
        #expect(offset.content.contains("two"))
        #expect(offset.content.contains("showing lines 2-2 of 3"))
    }

    @Test func literalReadUsesFirstMatchingLineAndExistingPaging() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let read = ReadTool(workspace: workspace)
        let lines = ["intro", "let café[.] = 1", "let café[.] = 2"] + (4...90).map(String.init)
        try lines.joined(separator: "\r\n").write(to: workspace.root.appendingPathComponent("src"),
                                               atomically: true, encoding: .utf8)
        let result = try await read.call(arguments: ["path": .string("src"), "from": .string("café[.]")])
        let page = try await read.call(arguments: ["path": .string("src"), "offset": .number(2), "limit": .number(80)])
        #expect(result.content == page.content)
        #expect(result.content.hasSuffix("[showing lines 2-81 of 90]"))
        let last = try await read.call(arguments: ["path": .string("src"), "from": .string("90"), "limit": .number(1)])
        #expect(last.content == "90\n\n[showing lines 90-90 of 90]")
        for args: [String: JSONValue] in [["path": .string("src"), "from": .string("")], ["path": .string("src"), "from": .string("café"), "offset": .number(1)],
                                ["path": .string("src"), "from": .string("CAFÉ")], ["path": .string("src"), "from": .string("a\nb")]] {
            await #expect(throws: ToolError.self) { try await read.call(arguments: .object(args)) }
        }
    }

    @Test func pagesKeepLineEndingsAndUnicode() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let long = String(repeating: "👩🏽‍💻", count: 2000)
        try Data("α\r\n\n\(long)x\n".utf8).write(to: workspace.root.appendingPathComponent("page.txt"))
        let read = ReadTool(workspace: workspace)

        let first = try await read.call(arguments: ["path": .string("page.txt"), "limit": .number(1)])
        #expect(first.content == "α\r\n\n[showing lines 1-1 of 4]")
        let rest = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(2)])
        #expect(rest.content == "\n\(long)…\n")
        await #expect(throws: ToolError.self) {
            _ = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(5)])
        }
    }

    @Test func fullPagesKeepShortLinesAndClipOnlyOverlongGraphemeRuns() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("page.txt")
        let boundary = String(repeating: "x", count: 2000)
        let page = boundary + "\n" + String(repeating: "e\u{301}\r\n\n", count: 800)
        try Data(page.utf8).write(to: file)
        let read = ReadTool(workspace: workspace)
        let all = try await read.call(arguments: ["path": .string("page.txt"), "limit": .number(2000)])
        #expect(Array(all.content.utf8) == Array(page.utf8))

        let graphemes = String(repeating: "e\u{301}", count: 2000)
        try Data((boundary + "\n" + graphemes + "x").utf8).write(to: file)
        let clipped = try await read.call(arguments: ["path": .string("page.txt")])
        #expect(Array(clipped.content.utf8) == Array((boundary + "\n" + graphemes + "…").utf8))
    }

    @Test func clipsLargeSingleLineWithoutSplittingTheLastGrapheme() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("minified.txt")
        let tail = String(repeating: "z", count: 160_000)
        let read = ReadTool(workspace: workspace)

        // The 2,000th character is not the 2,000th UTF-8 byte. Keep its
        // original bytes, including the combining accent, before the ellipsis.
        let prefix = String(repeating: "a", count: 1999) + "e\u{301}"
        try Data((prefix + tail).utf8).write(to: file)
        let clipped = try await read.call(arguments: ["path": .string("minified.txt")])
        #expect(Array(clipped.content.utf8) == Array((prefix + "…").utf8))

        // An LF still separates lines even if the first line is very large.
        try Data((prefix + tail + "\r\nlast\n").utf8).write(to: file)
        let full = try await read.call(arguments: ["path": .string("minified.txt")])
        #expect(Array(full.content.utf8) == Array((prefix + "…\nlast\n").utf8))
    }

    @Test func clipsLargeTerminatedLineButKeepsItsEmptyLastLine() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("bundle.txt")
        let read = ReadTool(workspace: workspace)
        let arguments: JSONValue = ["path": .string("bundle.txt")]
        let prefix = String(repeating: "a", count: 1999) + "e\u{301}"
        let tail = String(repeating: "z", count: 140_000)

        for ending in ["\n", "\r\n"] {
            try Data((prefix + tail + ending).utf8).write(to: file)
            let clipped = try await read.call(arguments: arguments)
            #expect(clipped.content.utf8.elementsEqual((prefix + "…\n").utf8))
        }

        // Many bytes need not mean many graphemes. The 2,000th is the
        // trailing CR, which must be kept along with the final LF.
        let cluster = "e" + String(repeating: "\u{301}", count: 70_000)
        let source = cluster + String(repeating: "a", count: 1998) + "\r\n"
        try Data(source.utf8).write(to: file)
        let whole = try await read.call(arguments: arguments)
        #expect(whole.content.utf8.elementsEqual(source.utf8))
    }

    @Test func mixedLargePageKeepsUnchangedSpansAroundClippedLines() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let prefix = String(repeating: "a", count: 1999) + "e\u{301}"
        let tail = String(repeating: "z", count: 140_000)
        // Over 2,000 bytes, but only two graphemes including the CR.
        let short = "e" + String(repeating: "\u{301}", count: 1500) + "\r"
        let asciiPrefix = String(repeating: "b", count: 2000)
        let text = "skip\n前\r\n" + prefix + tail + "\r\n" + short + "\n\n"
            + asciiPrefix + tail + "\nlast\n"
        try Data(text.utf8).write(to: workspace.root.appendingPathComponent("bundle.txt"))
        let output = try await ReadTool(workspace: workspace).call(arguments: [
            "path": .string("bundle.txt"), "offset": .number(2), "limit": .number(5),
        ])
        let expected = "前\r\n" + prefix + "…\n" + short + "\n\n"
            + asciiPrefix + "…\n\n[showing lines 2-6 of 8]"
        #expect(output.content.utf8.elementsEqual(expected.utf8))
    }

    @Test func largeASCIIPagesPreserveLineCountsAndValidateUnrequestedBytes() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("page.txt")
        let long = String(repeating: "x", count: 2_001)
        // Leave a short tail so the ASCII scan checks both full words and leftover bytes.
        let source = Data((String(repeating: "a", count: 160_003) + "\r\n" + long + "\n").utf8)
        try source.write(to: file)
        let read = ReadTool(workspace: workspace)
        let second = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(2), "limit": .number(1)])
        #expect(second.content == String(long.dropLast()) + "…\n\n[showing lines 2-2 of 3]")
        let last = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(3)])
        #expect(last.content == "")
        await #expect(throws: ToolError.failed("offset 4 is past the end of page.txt (3 lines)")) {
            _ = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(4)])
        }

        try (source + Data([0xff])).write(to: file)
        await #expect(throws: ToolError.failed("not a UTF-8 text file: page.txt")) {
            _ = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(2), "limit": .number(1)])
        }
        try (source + Data("é".utf8)).write(to: file)
        let unicode = try await read.call(arguments: ["path": .string("page.txt"), "offset": .number(3)])
        #expect(unicode.content == "é")
    }

    @Test func largeASCIIPageCrossesBlockBoundaryWithoutLosingEmptyLines() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        // The first LF is byte 63 and the second is byte 64.
        let block = String(repeating: "a", count: 62) + "\r\n\nB\n"
        let source = Data((String(repeating: block, count: 2_000) + "last").utf8)
        try source.write(to: workspace.root.appendingPathComponent("dense.txt"))
        let read = ReadTool(workspace: workspace)
        let page = try await read.call(arguments: [
            "path": .string("dense.txt"), "offset": .number(2), "limit": .number(2),
        ])
        #expect(page.content == "\nB\n\n[showing lines 2-3 of 6001]")
        let last = try await read.call(arguments: [
            "path": .string("dense.txt"), "offset": .number(6_001), "limit": .number(Double(Int.max).nextDown),
        ])
        #expect(last.content == "last")
    }

    @Test func largeUTF8PagesKeepUnicodeAndStripOnlyLeadingBOM() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let first = String(repeating: "a", count: 63) + "é"
        let second = "👩🏽‍💻\u{FEFF}e\u{301}"
        let source = "\u{FEFF}\(first)\r\n\(second)\n" + String(repeating: "α\n", count: 50_000)
        try Data(source.utf8).write(to: workspace.root.appendingPathComponent("unicode.txt"))
        let read = ReadTool(workspace: workspace)
        let page = try await read.call(arguments: [
            "path": .string("unicode.txt"), "offset": .number(1), "limit": .number(2),
        ])
        let expected = "\(first)\r\n\(second)\n\n[showing lines 1-2 of 50003]"
        #expect(Array(page.content.utf8) == Array(expected.utf8))

        let path = workspace.root.appendingPathComponent("unicode.txt")
        for invalid: [UInt8] in [[0x80], [0xC0, 0xAF], [0xED, 0xA0, 0x80], [0xF0, 0x9F, 0x91]] {
            try (Data(source.utf8) + Data(invalid)).write(to: path)
            await #expect(throws: ToolError.failed("not a UTF-8 text file: unicode.txt")) {
                _ = try await read.call(arguments: ["path": .string("unicode.txt"), "limit": .number(1)])
            }
        }
    }

    @Test func editReplacesExactlyOnce() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("c.txt"), "content": .string("timeout=30\nretries=2\ntimeout=30"),
        ])

        await #expect(throws: ToolError.self) {
            _ = try await EditTool(workspace: workspace).call(arguments: [
                "path": .string("c.txt"), "old_string": .string("timeout=30"), "new_string": .string("timeout=90"),
            ])
        }

        let edit = try await EditTool(workspace: workspace).call(arguments: [
            "path": .string("c.txt"), "old_string": .string("retries=2"), "new_string": .string("retries=5"),
        ])
        #expect(edit.isError == false)
        let contents = try String(contentsOf: workspace.root.appendingPathComponent("c.txt"), encoding: .utf8)
        #expect(contents == "timeout=30\nretries=5\ntimeout=30")
    }

    @Test func editPreservesFileWhenFinalBytesAreUnchanged() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("source.txt")
        let original = Data("alpha\n".utf8)
        try original.write(to: file)
        let oldDate = Date(timeIntervalSince1970: 1_000_000_000)
        let fm = FileManager.default
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)
        let edit = EditTool(workspace: workspace)

        for arguments: JSONValue in [
            ["path": .string("source.txt"), "old_string": .string("alpha"), "new_string": .string("alpha")],
            ["path": .string("source.txt"), "edits": [
                ["old_string": .string("alpha"), "new_string": .string("beta")],
                ["old_string": .string("beta"), "new_string": .string("alpha")],
            ]],
        ] {
            let result = try await edit.call(arguments: arguments)
            #expect(!result.isError)
            #expect(result.content == "unchanged source.txt (edit produced identical bytes)")
            #expect(try Data(contentsOf: file) == original)
            #expect(try fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date == oldDate)
        }

        // Equivalent Unicode strings are not necessarily identical file bytes.
        try Data("é\n".utf8).write(to: file)
        let normalized = try await edit.call(arguments: [
            "path": .string("source.txt"), "old_string": .string("é"), "new_string": .string("e\u{301}"),
        ])
        #expect(normalized.content == "edited source.txt (1 replacement)")
        #expect(try Data(contentsOf: file) == Data("e\u{301}\n".utf8))
    }

    @Test func editReplaceAllCoversEveryOccurrence() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("r.py"), "content": .string("a = old\nb = old\n"),
        ])

        await #expect(throws: ToolError.self) {
            _ = try await EditTool(workspace: workspace).call(arguments: [
                "path": .string("r.py"), "old_string": .string("old"), "new_string": .string("new"),
            ])
        }

        let edited = try await EditTool(workspace: workspace).call(arguments: [
            "path": .string("r.py"), "old_string": .string("old"), "new_string": .string("new"),
            "replace_all": .bool(true),
        ])
        #expect(edited.isError == false)
        #expect(edited.content.contains("2 replacements"))
        let contents = try String(contentsOf: workspace.root.appendingPathComponent("r.py"), encoding: .utf8)
        #expect(contents == "a = new\nb = new\n")
    }

    @Test func largeReplaceAllPreservesMatchingAndLineEndings() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let path = "large.txt"
        let file = workspace.root.appendingPathComponent(path)
        let suffix = String(repeating: "Z", count: 160_000)
        let scenarios = [
            (source: "aaaaa\n\t aa\n", old: "aa", new: "é", expected: "ééa\n\t é\n", count: 3),
            (source: "e\u{301} e\n", old: "e", new: "x", expected: "e\u{301} x\n", count: 1),
            (source: "first\r\nsecond\n", old: "\n", new: "|", expected: "first\r|second|", count: 2),
        ]
        for scenario in scenarios {
            try Data((scenario.source + suffix).utf8).write(to: file)
            let edited = try await EditTool(workspace: workspace).call(arguments: [
                "path": .string(path), "old_string": .string(scenario.old), "new_string": .string(scenario.new),
                "replace_all": .bool(true),
            ])
            let plural = scenario.count == 1 ? "" : "s"
            #expect(edited.content == "edited \(path) (\(scenario.count) replacement\(plural))")
            #expect(try Data(contentsOf: file) == Data((scenario.expected + suffix).utf8))
        }
    }

    @Test func largeEditBatchPreservesOrderedChangesAcrossTextFallback() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("large.txt")
        let padding = String(repeating: "Z", count: 160_000)
        // Each step needs the preceding edit. The BOM is intentional edit content,
        // not a file encoding signature for the next step to discard.
        for signature in ["", "\u{FEFF}"] {
            try Data((signature + "old\n" + padding + "\ntail\n").utf8).write(to: file)
            let result = try await EditTool(workspace: workspace).call(arguments: [
                "path": .string("large.txt"), "edits": [
                    ["old_string": .string("old"), "new_string": .string("\u{FEFF}e\u{301}")],
                    ["old_string": .string("\u{FEFF}e\u{301}"), "new_string": .string("middle")],
                    ["old_string": .string("middle"), "new_string": .string("final")],
                    ["old_string": .string("tail"), "new_string": .string("end")],
                ],
            ])
            #expect(result.content == "edited large.txt (4 replacements)")
            #expect(try Data(contentsOf: file) == Data(("final\n" + padding + "\nend\n").utf8))
        }
    }

    @Test func largeEqualWidthReplaceAllPreservesNonoverlapAndRollback() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("large.txt")
        let padding = String(repeating: "Z", count: 160_000)
        let original = Data(("aaaaa\r\naa\n" + padding + "\naa").utf8)
        try original.write(to: file)
        let edit = EditTool(workspace: workspace)
        // The first edit uses the text fallback. The next searches its borrowed ASCII buffer.
        let changes: [JSONValue] = [
            ["old_string": .string("\r\n"), "new_string": .string("\n")],
            ["old_string": .string("aa"), "new_string": .string("ba"), "replace_all": .bool(true)],
        ]
        await #expect(throws: ToolError.failed("old_string was not found in edit 3 in large.txt. Read the file and copy the exact text.")) {
            _ = try await edit.call(arguments: ["path": .string("large.txt"), "edits": .array(changes + [
                ["old_string": .string("missing text"), "new_string": .string("unreachable")],
            ])])
        }
        #expect(try Data(contentsOf: file) == original)
        let result = try await edit.call(arguments: ["path": .string("large.txt"), "edits": .array(changes)])
        #expect(result.content == "edited large.txt (5 replacements)")
        #expect(try Data(contentsOf: file) == Data(("babaa\nba\n" + padding + "\nba").utf8))
    }

    @Test func largeByteEditRejectsInvalidUTF8OutsideTheMatch() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("large.txt")
        let edit = EditTool(workspace: workspace)
        var original = Data("change me\n".utf8)
        original.append(Data(repeating: 90, count: 160_000))
        original.append(0xFF) // Invalid byte in the scalar remainder, well beyond the match.
        try original.write(to: file)
        await #expect(throws: ToolError.failed("not a regular text file: large.txt")) {
            _ = try await edit.call(arguments: [
                "path": .string("large.txt"), "old_string": .string("change me"), "new_string": .string("updated"),
            ])
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func largeUniqueEditRejectsAmbiguityWithoutSavingPartialEdits() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let path = "large.txt"
        let file = workspace.root.appendingPathComponent(path)
        let padding = String(repeating: "Z", count: 160_000)
        let original = Data(("only once\n" + padding + "\naaaaa aa\n").utf8)
        try original.write(to: file)
        let edit = EditTool(workspace: workspace)
        await #expect(throws: ToolError.failed("old_string appears 3 times in edit 2 in large.txt. Include more surrounding text so it matches once, or pass replace_all.")) {
            _ = try await edit.call(arguments: ["path": .string(path), "edits": [
                ["old_string": .string("only once"), "new_string": .string("updated")],
                ["old_string": .string("aa"), "new_string": .string("x")],
            ]])
        }
        #expect(try Data(contentsOf: file) == original)
        await #expect(throws: ToolError.failed("old_string was not found in large.txt. Read the file and copy the exact text.")) {
            _ = try await edit.call(arguments: ["path": .string(path), "old_string": .string("missing"), "new_string": .string("")])
        }
        #expect(try Data(contentsOf: file) == original)
        let result = try await edit.call(arguments: [
            "path": .string(path), "old_string": .string("only once"), "new_string": .string("updated é"),
        ])
        #expect(result.content == "edited large.txt (1 replacement)")
        #expect(try Data(contentsOf: file) == Data(("updated é\n" + padding + "\naaaaa aa\n").utf8))
    }

    @Test func longEditLocatesLateMismatchWithoutWritingOrQuotingSource() async throws {
        let workspace = try makeWorkspace()
        let file = workspace.root.appendingPathComponent("sample")
        let prefix = "o1 = []\nvectstrs = []\n" + String(repeating: "café\n", count: 20)
        let old = prefix + "incorrect"
        for body in [prefix + "private", prefix, prefix + "private\n" + prefix] {
            let original = Data(("header\n" + body).utf8)
            try original.write(to: file)
            do {
                _ = try await EditTool(workspace: workspace).call(arguments: [
                    "path": .string("sample"), "old_string": .string(old), "new_string": .string("new")])
                Issue.record("inexact replacement succeeded")
            } catch ToolError.failed(let message) {
                #expect(!message.contains("private"))
                #expect(message.contains("first difference at line 24") == !body.contains("private\n"))
            }
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test func failedEditQuotesOnlyUniqueOriginalSource() async throws {
        let workspace = try makeWorkspace()
        let file = workspace.root.appendingPathComponent("sample")
        let anchor = "let message ="
        let block = anchor + "\n\t\"café\\n\""
        let tool = EditTool(workspace: workspace)
        for source in ["header\n" + block + "\nprivate tail", block + "\n" + block, anchor + "\n" + String(repeating: "x", count: 1100)] {
            try source.write(to: file, atomically: true, encoding: .utf8)
            do {
                _ = try await tool.call(arguments: ["path": .string("sample"),
                    "old_string": .string(anchor + "\nwrong\n"), "new_string": .string("replacement")])
                Issue.record("inexact edit succeeded")
            } catch ToolError.failed(let message) {
                if source.hasPrefix("header") {
                    #expect(message.contains("line 2"))
                    let start = try #require(message.range(of: "(JSON): ")).upperBound
                    #expect(try JSONDecoder().decode(String.self, from: Data(message[start...].utf8)) == block)
                } else {
                    #expect(message == "old_string was not found in sample. Read the file and copy the exact text.")
                }
            }
            #expect(try Data(contentsOf: file) == Data(source.utf8))
        }
    }

    @Test func editOnlyReplacesMatchesItCounted() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("unicode.txt")
        let padding = String(repeating: "Z", count: 160_000)
        try Data((padding + "\r\n🏽 👩🏽‍💻").utf8).write(to: file)

        let edited = try await EditTool(workspace: workspace).call(arguments: [
            "path": .string("unicode.txt"), "old_string": .string("🏽"), "new_string": .string("marked"),
        ])
        #expect(edited.content == "edited unicode.txt (1 replacement)")
        #expect(try Data(contentsOf: file) == Data((padding + "\r\nmarked 👩🏽‍💻").utf8))
    }

    @Test func editMissReportsMiss() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("c.txt"), "content": .string("alpha"),
        ])
        await #expect(throws: ToolError.self) {
            _ = try await EditTool(workspace: workspace).call(arguments: [
                "path": .string("c.txt"), "old_string": .string("beta"), "new_string": .string("gamma"),
            ])
        }
    }

    @Test func fileToolsUseRelativeAndAbsolutePathsOutsideWorkingDirectory() async throws {
        let root = try makeWorkspace().root
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(root: root.appendingPathComponent("workspace"))
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)

        let outside = root.appendingPathComponent("outside.txt")
        let write = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("../outside.txt"), "content": .string("before"),
        ])
        #expect(!write.isError)
        let edit = try await EditTool(workspace: workspace).call(arguments: [
            "path": .string(outside.path), "old_string": .string("before"), "new_string": .string("after"),
        ])
        #expect(!edit.isError)
        let link = workspace.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let read = try await ReadTool(workspace: workspace).call(arguments: ["path": .string("link")])
        #expect(read.content == "after")
        #expect(try String(contentsOf: outside, encoding: .utf8) == "after")
    }

    #if os(macOS)
    @Test func misplacedEditPathsAreNotInferred() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("target")
        try Data("before".utf8).write(to: file)
        do {
            _ = try await EditTool(workspace: workspace).call(arguments: ["edits": [[
                "path": .string("target"), "old_string": .string("before"), "new_string": .string("after"),
            ]]])
            Issue.record("inferred an edit target")
        } catch ToolError.invalidArguments(let message) {
            #expect(message.contains("tools.edit({path, edits})"))
        }
        #expect(try Data(contentsOf: file) == Data("before".utf8))
    }

    @Test func searchFindsMatchingLines() async throws {
        let probe = try? await ProcessRunner.run(
            executable: "/usr/bin/env", arguments: ["rg", "--version"], cwd: nil, timeout: 10
        )
        guard probe?.exitCode == 0 else { return }

        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("a.py"), "content": .string("VALUE = 1\nMAX_RETRIES = 3\n"),
        ])
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("b.py"), "content": .string("OTHER = 2\n"),
        ])

        let found = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("MAX_RETRIES"), "glob": .string("*.py"),
        ])
        #expect(found.content.hasPrefix("1 matching line in 1 file\n"))
        #expect(found.content.contains("MAX_RETRIES = 3"))
        #expect(!found.content.contains("seconds total"))
        #expect(found.content.split(separator: "\n").contains {
            $0.hasPrefix("a.py:2:") || $0.hasPrefix("./a.py:2:")
        })

        let emptyScope = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("MAX_RETRIES"), "path": .string(""), "glob": .string("*.py"),
        ])
        #expect(emptyScope.content == found.content)
        #expect(throws: ToolError.self) { try workspace.resolve("") }

        let direct = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("MAX_RETRIES"), "path": .string("a.py"), "context": .number(0),
        ])
        #expect(direct.content.hasPrefix("1 matching line in 1 file\n"))
        #expect(direct.content.contains("\n./a.py:2:MAX_RETRIES = 3"))

        _ = try await WriteTool(workspace: workspace).call(arguments: ["path": .string("-"), "content": .string("needle\n")])
        let dash = try await SearchTool(workspace: workspace).call(arguments: ["pattern": .string("needle"), "path": .string("-")])
        #expect(dash.content.contains("\n./-:1:needle"))

        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("pair.txt"), "content": .string("needle needle\n"),
        ])
        let multiple = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("needle"), "context": .number(0),
        ])
        #expect(multiple.content.hasPrefix("2 matching lines in 2 files\n"))
        #expect(!multiple.content.contains("seconds total"))

        for index in 0..<5 {
            let body = "import callsite\n\n\ndef caller():\n    return callsite()\n"
            try body.write(to: workspace.root.appendingPathComponent("caller-\(index).py"), atomically: true, encoding: .utf8)
        }
        let callers = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("callsite"), "glob": .string("*.py"),
        ])
        #expect(callers.content.hasPrefix("10 matching lines in 5 files; context omitted to fit preview\n"))
        for index in 0..<5 {
            #expect(callers.content.contains("caller-\(index).py:1:import callsite"))
            #expect(callers.content.contains("caller-\(index).py:5:    return callsite()"))
        }
        let withContext = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("callsite"), "glob": .string("*.py"), "context": .number(2),
        ])
        #expect(withContext.content.contains("preview truncated"))
        #expect(withContext.content.contains("-4-def caller():"))
        #expect(withContext.content.split(separator: "\n").count <= 21)
        for index in 0..<5 {
            #expect(withContext.content.contains("caller-\(index).py:1:import callsite"))
            #expect(withContext.content.contains("caller-\(index).py:5:    return callsite()"))
        }

        let preview = (1...20).map { "./many.txt:\($0):needle café" }.joined(separator: "\n")
        let search = SearchTool(workspace: workspace)
        let arguments: JSONValue = ["pattern": .string("needle"), "path": .string("many.txt"), "context": .number(0)]
        let file = workspace.root.appendingPathComponent("many.txt")
        let twenty = String(repeating: "needle café\n", count: 20)
        try twenty.write(to: file, atomically: true, encoding: .utf8)
        let complete = try await search.call(arguments: arguments)
        #expect(complete.content == "20 matching lines in 1 file\n" + preview)
        try (twenty + "needle extra\n").write(to: file, atomically: true, encoding: .utf8)
        let clipped = try await search.call(arguments: arguments)
        #expect(clipped.content == "21 matching lines in 1 file; preview truncated\n" + preview)

        let missing = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string("NOT_PRESENT_ANYWHERE"),
        ])
        #expect(missing.content.contains("no matches"))
    }

    @Test func singleFileSearchKeepsAllMatchesWhenImplicitContextDoesNotFit() async throws {
        let probe = try? await ProcessRunner.run(
            executable: "/usr/bin/env", arguments: ["rg", "--version"], cwd: nil, timeout: 10
        )
        guard probe?.exitCode == 0 else { return }
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let name = "é:3-mixed.txt"
        let matchingLines = [3, 11, 19, 27, 35]
        let source = (1...40).map { matchingLines.contains($0) ? "needle café \($0)" : "context-:\($0)" }
        try Data(source.joined(separator: "\r\n").utf8).write(to: workspace.root.appendingPathComponent(name))
        let search = SearchTool(workspace: workspace)
        let matches = try await search.call(arguments: ["pattern": .string("needle"), "path": .string(name)])
        let expected = matchingLines.map { "./\(name):\($0):needle café \($0)" }.joined(separator: "\n")
        #expect(matches.content == "5 matching lines in 1 file; context omitted to fit preview\n" + expected)

        let context = try await search.call(arguments: ["pattern": .string("needle"), "path": .string(name), "context": .number(2)])
        #expect(context.content.hasPrefix("5 matching lines in 1 file; preview truncated\n"))
        #expect(context.content.contains("./\(name)-2-context-:2"))
        #expect(context.content.contains("./\(name):35:needle café 35"))
    }

    @Test func broadContextSearchKeepsHitsWithinOriginalBudget() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("source.txt")
        let search = SearchTool(workspace: workspace)
        for count in [20, 35] {
            let lines = (1...count).flatMap { _ in ["before context", "needle", "after context"] }
            try Data(lines.joined(separator: "\r\n").utf8).write(to: file)
            let result = try await search.call(arguments: ["pattern": .string("needle"),
                "path": .string("source.txt"), "context": .number(1)])
            let rows = result.content.split(separator: "\n")
            #expect(rows.first == "\(count) matching lines in 1 file; preview truncated")
            #expect(rows.count == 21)
            #expect(rows[1] == "./source.txt-1-before context")
            #expect(rows.last == "./source.txt:56:needle")
            #expect(rows.filter { $0.hasSuffix(":needle") }.count == 19)
        }
    }

    @Test func contextualSearchShowsRareAlternativeAfterRepeatedCalls() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("func parse.swift")
        let calls = String(repeating: "// input\nparse()\n// output\n", count: 19)
        try Data((calls + "func parse() {}\n").utf8).write(to: file)
        let result = try await SearchTool(workspace: workspace).call(arguments: [
            "pattern": .string(#"func parse|parse\("#), "context": .number(1),
        ])
        let rows = result.content.split(separator: "\n")
        #expect(rows.first == "20 matching lines in 1 file; preview truncated")
        #expect(rows.contains("./func parse.swift:2:parse()"))
        #expect(rows.last == "./func parse.swift:58:func parse() {}")
        #expect(rows.count <= 21)
    }

    @Test func searchKeepsSeparatePreviewLinesInCRLFFiles() async throws {
        let probe = try? await ProcessRunner.run(
            executable: "/usr/bin/env", arguments: ["rg", "--version"], cwd: nil, timeout: 10
        )
        guard probe?.exitCode == 0 else { return }

        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let file = workspace.root.appendingPathComponent("mixed.txt")
        let search = SearchTool(workspace: workspace)
        let arguments: JSONValue = ["pattern": .string("needle"), "path": .string("mixed.txt"), "context": .number(0)]
        try Data("needle café\r\nneedle final\n".utf8).write(to: file)
        let short = try await search.call(arguments: arguments)
        #expect(short.content == "2 matching lines in 1 file\n./mixed.txt:1:needle café\n./mixed.txt:2:needle final")

        try Data((1...24).map { "needle café \($0)\r\n" }.joined().utf8).write(to: file)
        let broad = try await search.call(arguments: arguments)
        let preview = (1...20).map { "./mixed.txt:\($0):needle café \($0)" }.joined(separator: "\n")
        #expect(broad.content == "24 matching lines in 1 file; preview truncated\n" + preview)

        // Both files stay below ripgrep's per-file cap, but together exceed the preview cap.
        let otherFile = workspace.root.appendingPathComponent("other.txt")
        for path in [file, otherFile] {
            try Data((1...14).map { "needle café \($0)\r\n" }.joined().utf8).write(to: path)
        }
        let acrossFiles = try await search.call(arguments: ["pattern": .string("needle"), "context": .number(0)])
        let lines = acrossFiles.content.components(separatedBy: "\n")
        #expect(lines.first == "28 matching lines in 2 files; preview truncated")
        let allowed = Set(["mixed.txt", "other.txt"].flatMap { name in
            (1...14).map { "./\(name):\($0):needle café \($0)" }
        })
        let shown = lines.dropFirst()
        #expect(shown.count == 20 && Set(shown).count == 20 && Set(shown).isSubset(of: allowed))
    }

    @Test func contextFreeDirectorySearchCountsBelowAndAboveThePerFileCap() async throws {
        let probe = try? await ProcessRunner.run(
            executable: "/usr/bin/env", arguments: ["rg", "--version"], cwd: nil, timeout: 10
        )
        guard probe?.exitCode == 0 else { return }
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let names = ["café:3:first.txt", "café:3:second.txt", "regular.txt"]
        let search = SearchTool(workspace: workspace)
        let arguments: JSONValue = ["pattern": .string("needle"), "context": .number(0)]

        for (sizes, total) in [([14, 14, 14], 42), ([21, 14, 14], 49)] {
            var allowed: Set<String> = []
            for (name, count) in zip(names, sizes) {
                let source = (1...count).map { "needle café \($0)\r\n" }.joined()
                try Data(source.utf8).write(to: workspace.root.appendingPathComponent(name))
                allowed.formUnion((1...min(count, 20)).map { "./\(name):\($0):needle café \($0)" })
            }
            let result = try await search.call(arguments: arguments)
            let lines = result.content.components(separatedBy: "\n")
            #expect(lines.first == "\(total) matching lines in 3 files; preview truncated")
            let preview = Set(lines.dropFirst())
            #expect(lines.count == 21 && preview.count == 20 && preview.isSubset(of: allowed))
        }
    }

    @Test func searchKeepsExactCountsAcrossFilesAtThePreviewLimit() async throws {
        let probe = try? await ProcessRunner.run(
            executable: "/usr/bin/env", arguments: ["rg", "--version"], cwd: nil, timeout: 10
        )
        guard probe?.exitCode == 0 else { return }

        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        for index in 1...32 {
            try "needle\n".write(to: workspace.root.appendingPathComponent("fixture-\(index).txt"),
                                atomically: true, encoding: .utf8)
        }
        let search = SearchTool(workspace: workspace)
        let arguments: JSONValue = ["pattern": .string("needle"), "context": .number(0)]
        let sparse = try await search.call(arguments: arguments)
        let lines = sparse.content.split(separator: "\n")
        #expect(lines.first == "32 matching lines in 32 files; preview truncated")
        let allowed = Set((1...32).map { "./fixture-\($0).txt:1:needle" })
        let shown = Set(lines.dropFirst().map(String.init))
        #expect(lines.count == 21)
        #expect(shown.count == 20 && shown.isSubset(of: allowed))

        // With 20 preview matches in one file, the count must include
        // its hidden 21st line even when the other 31 files are sparse.
        let dense = workspace.root.appendingPathComponent("fixture-1.txt")
        try String(repeating: "needle\n", count: 21).write(to: dense, atomically: true, encoding: .utf8)
        let mixed = try await search.call(arguments: arguments)
        #expect(mixed.content.hasPrefix("52 matching lines in 32 files; preview truncated\n"))
    }

    @Test func shellReportsExitCodeAndOutput() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let tool = ShellTool(workspace: workspace)

        let ok = try await tool.call(arguments: ["command": .string("echo hello")])
        #expect(ok.isError == false)
        #expect(ok.content.contains("exit code: 0"))
        #expect(ok.content.contains("hello"))

        let bad = try await tool.call(arguments: ["command": .string("exit 3")])
        #expect(bad.isError)
        #expect(bad.content.contains("exit code: 3"))
    }

    @Test func rapidProcessExitKeepsStatusAndOutput() async throws {
        for code in [0, 13, 0, 29, 0, 7] {
            let result = try await ProcessRunner.run(
                executable: "/bin/sh", arguments: ["-c", "printf ready; exit \(code)"], cwd: nil
            )
            #expect(result.exitCode == Int32(code))
            #expect(result.output == "ready")
            #expect(!result.timedOut && !result.cancelled)
        }
    }

    @Test func shellTimesOutInsteadOfHanging() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let start = Date()
        let result = try await ShellTool(workspace: workspace).call(arguments: [
            "command": .string("sleep 60"), "timeout": .number(1),
        ])
        #expect(result.isError)
        #expect(result.content.contains("timed out"))
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test func shellTimeoutStopsDescendantAfterLeaderExits() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let result = try await ProcessRunner.run(
            executable: "/bin/sh", arguments: ["-c", """
            /bin/sh -c 'trap "" TERM; printf ready; /bin/sleep 1.6; printf survived > escaped.txt' &
            wait
            """], cwd: workspace.root, timeout: 1
        )
        #expect(result.timedOut)
        #expect(result.output == "ready")
        try await Task.sleep(for: .milliseconds(800))
        #expect(!FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("escaped.txt").path))
    }

    @Test func taskCancellationLetsTheShellFinishItsCleanup() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let (output, ready) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let run = Task {
            defer { ready.finish() }
            return try await ProcessRunner.run(
                executable: "/bin/sh", arguments: ["-c", """
                trap '/bin/sleep 0.04; printf cleaned > cleanup.txt; exit 0' TERM
                printf ready
                while :; do :; done
                """], cwd: workspace.root, timeout: 3,
                onOutput: { if $0.contains("ready") { ready.yield(()) } }
            )
        }
        defer { run.cancel() }
        var iterator = output.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
        let cleanup = try String(contentsOf: workspace.root.appendingPathComponent("cleanup.txt"), encoding: .utf8)
        #expect(cleanup == "cleaned")
    }

    @Test func alreadyStoppedRunDoesNotLaunchAChild() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        // An executable that cannot be launched distinguishes an early stop from
        // stopping the child immediately after spawn, without a timing race.
        let missing = workspace.root.appendingPathComponent("missing-executable").path
        let stopped = try await ProcessRunner.run(executable: missing, arguments: [], cwd: workspace.root,
                                                  shouldStop: { true })
        #expect(stopped.cancelled && !stopped.timedOut)

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ProcessRunner.run(executable: missing, arguments: [], cwd: nil)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func shellStopsWhenTheRunIsCancelled() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        let flag = StopFlag()
        let start = Date()
        let tool = ShellTool(workspace: workspace, shouldStop: { flag.isSet })
        Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            flag.set()
        }
        let result = try await tool.call(arguments: [
            "command": .string("sleep 60"), "timeout": .number(60),
        ])
        #expect(result.isError)
        #expect(result.content.contains("cancelled"))
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test func shellRunsInWorkspace() async throws {
        let workspace = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.root) }
        _ = try await WriteTool(workspace: workspace).call(arguments: [
            "path": .string("here.txt"), "content": .string("x"),
        ])
        let listing = try await ShellTool(workspace: workspace).call(arguments: ["command": .string("ls")])
        #expect(listing.content.contains("here.txt"))
    }
    #endif
}
