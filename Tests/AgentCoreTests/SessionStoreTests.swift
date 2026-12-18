import Foundation
import Testing
@testable import AgentCore

@Suite("Native sessions")
struct SessionStoreTests {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("native-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func readResult(_ id: String) -> Message {
        .tool(ToolMessage(callID: id, name: "read", content: "result \(id)", isError: false))
    }

    @Test func reordersCompletedResultsAndRepairsInterruptedBatches() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "test")
        let assistant = Message.assistant(AssistantTurn(
            toolCalls: ["first", "second"].map { ToolCall(id: $0, name: "read", arguments: "{}") },
            finishReason: .toolCalls
        ))
        let partial: [Message] = [.user("read two files"), assistant, readResult("second")]
        do {
            let store = try SessionStore(url: url, id: "test", workingDirectory: dir)
            try store.append(partial)
            let saved = try SessionStore.read(at: url).context
            guard case .tool(let missing) = try #require(saved.dropFirst(2).first) else {
                Issue.record("Expected a result for the interrupted call")
                return
            }
            #expect(missing.callID == "first" && missing.isError)
            #expect(missing.content.contains("It was not rerun"))
            #expect(saved.last == readResult("second"))
            try store.append([readResult("first")])
        }
        let reopened = try SessionStore(url: url, id: "test", workingDirectory: dir)
        let expected: [Message] = [.user("read two files"), assistant, readResult("first"), readResult("second")]
        #expect(reopened.initial.transcript == expected)
        #expect(reopened.initial.context == expected)
    }

    @Test func reopeningDropsOnlyThePartialFinalRecordAndAllowsAppend() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "test")
        do {
            let store = try SessionStore(url: url, id: "test", workingDirectory: dir)
            try store.append([.user("committed")])
            #expect(throws: SessionStore.Failure.alreadyOpen) {
                _ = try SessionStore(url: url, id: "test", workingDirectory: dir)
            }
            withExtendedLifetime(store) {}
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"messages":{"_0":["#.utf8))
        try handle.close()
        #expect(try SessionStore.read(at: url).context == [.user("committed")])
        let reopened = try SessionStore(url: url, id: "test", workingDirectory: dir)
        try reopened.append([.assistant(.init(text: "next"))])
        #expect(try SessionStore.read(at: url).context == [.user("committed"), .assistant(.init(text: "next"))])
    }

    @Test func reopeningRejectsCorruptCommittedRecordsWithoutTruncating() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "test")
        do {
            let store = try SessionStore(url: url, id: "test", workingDirectory: dir)
            try store.append([.user("keep me")])
        }
        var bytes = try Data(contentsOf: url)
        // An empty line is a committed but invalid record. The last line is uncommitted.
        bytes.append(contentsOf: "\npartial".utf8)
        try bytes.write(to: url)
        #expect(throws: DecodingError.self) { _ = try SessionStore.read(at: url) }
        #expect(throws: DecodingError.self) { _ = try SessionStore(url: url, id: "test", workingDirectory: dir) }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func forkPreservesCheckpointWithoutTouchingOriginalTranscript() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "source")
        let source = try SessionStore(url: url, id: "source", workingDirectory: dir)
        let original: [Message] = [.user("original question"), .assistant(.init(text: "original answer"))]
        try source.append(original)
        try source.checkpoint([.user("summary")])
        let cut = try SessionStore.read(at: url).recordCount
        try source.append([.user("source continuation")])
        let fork = try SessionStore.fork(from: url, through: cut, to: dir, id: "fork")
        #expect(fork.initial.header.id == "fork")
        #expect(fork.initial.transcript == original)
        #expect(fork.initial.context == [.user("summary")])
        try fork.append([.user("fork continuation")])
        #expect(try SessionStore.read(at: url).context == [.user("summary"), .user("source continuation")])
        #expect(try SessionStore.read(at: fork.url).context == [.user("summary"), .user("fork continuation")])
        #expect(throws: (any Error).self) { _ = try SessionStore.fork(from: url, through: cut, to: dir, id: "source") }
    }

    @Test func forkCopiesOnlyRequestedCommittedBytesAndRejectsCorruptSuffix() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try SessionStore.path(in: dir, id: "source")
        do {
            let store = try SessionStore(url: source, id: "source", workingDirectory: dir)
            #expect(store.initial.recordCount == 0)
        }
        let header = try Data(contentsOf: source)
        // Include valid formatting the encoder would not reproduce.
        let kept = Data((#" { "messages": {"_0": [{"role":"user","text":"café"}]} } "# + "\r\n").utf8)
        let later = Data((#"{"messages":{"_0":[{"role":"user","text":"later"}]}}"# + "\n").utf8)
        let tail = Data("partial".utf8)
        let sourceBytes = header + kept + later + tail
        try sourceBytes.write(to: source)

        let fork = try SessionStore.fork(from: source, through: 1, to: dir, id: "prefix")
        let destination = try Data(contentsOf: fork.url)
        let endOfHeader = try #require(destination.firstIndex(of: 10))
        #expect(Data(destination[(endOfHeader + 1)...]) == kept)
        #expect(fork.initial.recordCount == 1 && fork.initial.context == [.user("café")])
        #expect(try SessionStore.read(at: fork.url).transcript == [.user("café")])
        #expect(try Data(contentsOf: source) == sourceBytes)

        let empty = try SessionStore.fork(from: source, through: 0, to: dir, id: "empty")
        #expect(try SessionStore.read(at: empty.url).recordCount == 0)
        let corruptBytes = sourceBytes + Data([10])
        try corruptBytes.write(to: source)
        let badURL = try SessionStore.path(in: dir, id: "rejected")
        #expect(throws: DecodingError.self) {
            _ = try SessionStore.fork(from: source, through: 1, to: dir, id: "rejected")
        }
        #expect(!FileManager.default.fileExists(atPath: badURL.path))
        #expect(try Data(contentsOf: source) == corruptBytes)
    }

    @Test func compactJournalAppendsToRecordsWithEscapedPaths() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "mixed")
        do {
            let store = try SessionStore(url: url, id: "mixed", workingDirectory: dir)
            #expect(store.initial.recordCount == 0)
        }
        let oldRecord = Data((#"{"messages":{"_0":[{"role":"user","text":"old\/café.txt"}]}}"# + "\n").utf8)
        let prefix = try Data(contentsOf: url) + oldRecord
        try prefix.write(to: url)

        let store = try SessionStore(url: url, id: "mixed", workingDirectory: dir)
        let next = Message.assistant(.init(text: "Read new/café.txt\nDone."))
        #expect(store.initial.context == [.user("old/café.txt")])
        try store.append([next])

        let journal = try Data(contentsOf: url)
        #expect(journal.starts(with: prefix))
        #expect(String(decoding: journal.dropFirst(prefix.count), as: UTF8.self).contains("new/café.txt"))
        let reopened = try SessionStore.read(at: url)
        #expect(reopened.recordCount == 2)
        #expect(reopened.transcript == [.user("old/café.txt"), next])
    }

    @Test func largeReplayKeepsRecordOrderAndRejectsCommittedCorruption() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "large")
        let messages: [Message] = (0..<32).map { index in
            let payload = String(repeating: "x", count: (index == 17 ? 600 : 56) * 1024)
            return .user("\(index): \(payload)\ncafé")
        }
        let checkpoint = Message.user("first half summarized")
        do {
            let store = try SessionStore(url: url, id: "large", workingDirectory: dir)
            for (i, message) in messages.enumerated() {
                if i == 16 { try store.checkpoint([checkpoint]) }
                try store.append([message])
            }
        }
        var bytes = try Data(contentsOf: url)
        #expect(bytes.count > 2 * 1024 * 1024)
        let fork = try SessionStore.fork(from: url, through: 20, to: dir, id: "prefix")
        #expect(fork.initial.transcript == Array(messages.prefix(19)))
        #expect(fork.initial.context == [checkpoint] + Array(messages[16..<19]))

        bytes.append(contentsOf: "incomplete".utf8)
        try bytes.write(to: url)
        let snapshot = try SessionStore.read(at: url)
        #expect(snapshot.recordCount == 33)
        #expect(snapshot.transcript == messages)
        #expect(snapshot.context == [checkpoint] + Array(messages.suffix(16)))

        bytes.append(10)
        try bytes.write(to: url)
        let rejected = try SessionStore.path(in: dir, id: "rejected")
        #expect(throws: DecodingError.self) { _ = try SessionStore.fork(from: url, through: 1, to: dir, id: "rejected") }
        #expect(!FileManager.default.fileExists(atPath: rejected.path))
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func reopeningPreservesAbortedBatchAfterCheckpoint() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "checkpointed")
        let turn = AssistantTurn(toolCalls: ["first", "second"].map {
            ToolCall(id: $0, name: "read", arguments: "{}")
        }, finishReason: .toolCalls)
        do {
            let store = try SessionStore(url: url, id: "checkpointed", workingDirectory: dir)
            try store.append([.user("original question")])
            try store.checkpoint([.user("summary")])
            try store.append([.assistant(turn)])
            try store.append([readResult("second")])
            try store.record(.finished(.init(newMessages: [.assistant(turn)], failure: .cancelled,
                                             stats: .init(), text: "")))
        }

        let reopened = try SessionStore(url: url, id: "checkpointed", workingDirectory: dir)
        var aborted = turn
        aborted.finishReason = .aborted
        let missing = Message.tool(.init(callID: "first", name: "read",
            content: "Error: the run was interrupted before read returned a result. It was not rerun.",
            isError: true))
        let tail: [Message] = [.assistant(aborted), missing, readResult("second")]
        #expect(reopened.initial.recordCount == 5)
        #expect(reopened.initial.transcript == [.user("original question")] + tail)
        #expect(reopened.initial.context == [.user("summary")] + tail)
    }

    @Test func locatorSkipsNewerHiddenLinkedAndInvalidEntries() throws {
        let dir = try directory()
        let fs = FileManager.default
        defer { try? fs.removeItem(at: dir) }
        let wanted = try SessionStore.path(in: dir, id: "wanted")
        do {
            let session = try SessionStore(url: wanted, id: "wanted", workingDirectory: dir)
            try session.append([.user("the session to resume")])
        }
        // Every other entry would win on modification time if treated as a candidate.
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: wanted.path)
        let suffix = ".\(SessionStore.fileExtension)"
        let dotHidden = dir.appendingPathComponent(".hidden" + suffix)
        try fs.copyItem(at: wanted, to: dotHidden)
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: dotHidden.path)
        let targets = dir.appendingPathComponent("targets", isDirectory: true)
        try fs.createDirectory(at: targets, withIntermediateDirectories: false)
        let linked = try SessionStore.path(in: targets, id: "linked")
        do {
            let session = try SessionStore(url: linked, id: "linked", workingDirectory: dir)
            try session.append([.user("never resume this through a symlink")])
        }
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: linked.path)
        try fs.createSymbolicLink(at: dir.appendingPathComponent("linked" + suffix), withDestinationURL: linked)
        try fs.createDirectory(at: dir.appendingPathComponent("directory" + suffix), withIntermediateDirectories: false)
        try Data("not a session\n".utf8).write(to: dir.appendingPathComponent("invalid" + suffix))
        #if os(macOS)
        var hidden = dir.appendingPathComponent("finder-hidden" + suffix)
        try fs.copyItem(at: wanted, to: hidden)
        var resource = URLResourceValues()
        resource.isHidden = true
        try hidden.setResourceValues(resource)
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: hidden.path)
        #endif
        #expect(SessionStore.newest(in: dir, workingDirectory: dir)?.lastPathComponent == wanted.lastPathComponent)
        #expect(SessionStore.newest(in: dir, workingDirectory: dir.deletingLastPathComponent()) == nil)
    }

    @Test func locatorSkipsJournalWhoseFileNameDoesNotMatchItsHeader() throws {
        let dir = try directory()
        let fs = FileManager.default
        defer { try? fs.removeItem(at: dir) }
        let wanted = try SessionStore.path(in: dir, id: "wanted")
        do {
            let store = try SessionStore(url: wanted, id: "wanted", workingDirectory: dir)
            try store.append([.user("resume this conversation")])
        }
        let renamed = try SessionStore.path(in: dir, id: "renamed")
        try fs.copyItem(at: wanted, to: renamed)
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: wanted.path)
        try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2)], ofItemAtPath: renamed.path)

        let selected = try #require(SessionStore.newest(in: dir, workingDirectory: dir))
        #expect(selected == wanted)
        let resumed = try SessionStore(url: selected, id: selected.deletingPathExtension().lastPathComponent,
                                       workingDirectory: dir)
        #expect(resumed.initial.context == [.user("resume this conversation")])
        #expect(try Data(contentsOf: renamed) == Data(contentsOf: wanted))
    }

    @Test func locatorFindsTheMostRecentSessionAcrossDirectoryBatches() throws {
        let dir = try directory()
        let fs = FileManager.default
        defer { try? fs.removeItem(at: dir) }

        // The names alone exceed the macOS metadata buffer. Equal timestamps
        // require the same filename tie-break regardless of enumeration order.
        let prefix = String(repeating: "s", count: 100)
        let tied = Date(timeIntervalSince1970: 1_000)
        let cwd = dir.resolvingSymlinksInPath().standardizedFileURL.path
        for index in 0..<700 {
            let id = prefix + String(format: "%04d", index)
            let header = SessionStore.Header(format: "swift-agent-harness/session", version: 1,
                                             id: id, workingDirectory: cwd, createdAt: tied)
            let url = try SessionStore.path(in: dir, id: id)
            try (JSONEncoder().encode(header) + Data([10])).write(to: url)
            try fs.setAttributes([.modificationDate: tied], ofItemAtPath: url.path)
        }
        let newest = try SessionStore.path(in: dir, id: prefix + "0699")
        #expect(SessionStore.newest(in: dir, workingDirectory: dir) == newest)
    }

    @Test func locatorAcceptsHeaderBeyondTheInitialRead() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "padded")
        do {
            let store = try SessionStore(url: url, id: "padded", workingDirectory: dir)
            try store.append([.user("continue this")])
        }
        var bytes = try Data(contentsOf: url)
        let newline = try #require(bytes.firstIndex(of: 10))
        // Trailing JSON whitespace keeps the header valid and moves its terminator past 4 KiB.
        bytes.insert(contentsOf: repeatElement(UInt8(32), count: 5000), at: newline)
        try bytes.write(to: url)
        #expect(SessionStore.newest(in: dir, workingDirectory: dir)?.lastPathComponent == url.lastPathComponent)
        #expect(try SessionStore.read(at: url).context == [.user("continue this")])
    }

    @Test func locatorFindsLatestActivityAndIgnoresLegacySessions() throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let olderURL = try SessionStore.path(in: dir, id: "older")
        let newerURL = try SessionStore.path(in: dir, id: "newer")
        let older = try SessionStore(url: olderURL, id: "older", workingDirectory: dir)
        let newer = try SessionStore(url: newerURL, id: "newer", workingDirectory: dir)
        try older.append([.user("continue this")])
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: newer.url.path)
        let legacy = dir.appendingPathComponent("legacy.jsonl")
        let legacyBytes = Data("legacy remains untouched\n".utf8)
        try legacyBytes.write(to: legacy)
        #expect(SessionStore.newest(in: dir, workingDirectory: dir)?.lastPathComponent == olderURL.lastPathComponent)
        let otherURL = try SessionStore.path(in: dir, id: "zzz-other")
        let other = try SessionStore(url: otherURL, id: "zzz-other", workingDirectory: dir.deletingLastPathComponent())
        let tied = Date(timeIntervalSince1970: 1_000)
        for url in [olderURL, newerURL, other.url] {
            try FileManager.default.setAttributes([.modificationDate: tied], ofItemAtPath: url.path)
        }
        #expect(SessionStore.newest(in: dir, workingDirectory: dir)?.lastPathComponent == olderURL.lastPathComponent)
        #expect(throws: SessionStore.Failure.invalidHeader) { _ = try SessionStore.read(at: legacy) }
        #expect(try Data(contentsOf: legacy) == legacyBytes)
    }
}
