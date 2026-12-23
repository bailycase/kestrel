import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

@Suite("Host transcript")
struct TranscriptTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func messages(_ transcript: Transcript) throws -> [[String: Any]] {
        let reply = try #require(try JSONSerialization.jsonObject(with: transcript.response(id: "q")) as? [String: Any])
        #expect(reply["id"] as? String == "q" && reply["success"] as? Bool == true && reply["command"] as? String == "get_messages")
        return try #require((reply["data"] as? [String: Any])?["messages"] as? [[String: Any]])
    }

    @Test func cacheWritesAreReportedApartFromInput() throws {
        let usage = Transcript.usage(Usage(inputTokens: 1_000, outputTokens: 5, cacheHitTokens: 600, cacheWriteTokens: 300, longCacheWriteTokens: 200),
                                     cost: nil)
        #expect(usage["input"] as? Int == 100 && usage["cacheRead"] as? Int == 600)
        #expect(usage["cacheWrite"] as? Int == 300 && usage["cacheWrite1h"] as? Int == 200)
        #expect(usage["totalTokens"] as? Int == 1_005)

        // Usage saved before the writes were kept apart.
        let old = try JSONDecoder().decode(Usage.self, from: Data(#"{"inputTokens":9,"outputTokens":1,"cacheHitTokens":4}"#.utf8))
        #expect(old == Usage(inputTokens: 9, outputTokens: 1, cacheHitTokens: 4))
    }

    @Test func timesAreUniqueAndIncreaseEvenWithinOneMillisecond() {
        let transcript = Transcript(session: nil, provider: "local", model: "m")
        let stamps = (0..<200).map { _ in transcript.stamp() }
        #expect(stamps == stamps.sorted() && Set(stamps).count == stamps.count)
    }

    @Test func aReopenedSessionReadsWhatWasSavedAndDropsAPartialLastLine() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cwd = URL(fileURLWithPath: "/tmp")
        do {
            let session = try SessionStore(url: SessionStore.path(in: directory, id: "s"), id: "s", workingDirectory: cwd)
            let transcript = Transcript(session: session, provider: "local", model: "m")
            transcript.append(Transcript.user("café\u{2028}x", at: transcript.stamp()))
            transcript.append(Transcript.assistant(thinking: "why", text: "ok", calls: [], stopReason: "stop", api: "openai-completions",
                                                   provider: "local", model: "m", at: transcript.stamp()))
            transcript.append(Transcript.compactionSummary("summary", tokensBefore: 12, at: transcript.stamp()))
        }
        let file = directory.appendingPathComponent("s.harness-transcript")
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"role":"user","content":[{"type":"te"#.utf8))
        try handle.close()

        let session = try SessionStore(url: SessionStore.path(in: directory, id: "s"), id: "s", workingDirectory: cwd)
        let reopened = Transcript(session: session, provider: "local", model: "m")
        let saved = try messages(reopened)
        #expect(saved.map { $0["role"] as? String } == ["user", "assistant", "compactionSummary"])
        #expect(((saved[0]["content"] as? [[String: Any]])?.first?["text"] as? String) == "café\u{2028}x")
        #expect((saved[1]["content"] as? [[String: Any]])?.map { $0["type"] as? String } == ["thinking", "text"])
        #expect(saved[2]["summary"] as? String == "summary" && saved[2]["tokensBefore"] as? Int == 12)
        #expect(reopened.counts.user == 1 && reopened.counts.assistant == 1 && reopened.counts.total == 2)
        let last = try #require(saved.last?["timestamp"] as? Double)
        #expect(reopened.stamp() > last, "a new message is later than every saved one")
        reopened.append(Transcript.user("next", at: reopened.stamp()))
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasSuffix("\n") && text.split(separator: "\n").count == 4, "the partial line is gone and the next one is whole")
    }

    @Test func aSessionFromBeforeTranscriptsGetsOneFromItsMessages() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cwd = URL(fileURLWithPath: "/tmp")
        do {
            let session = try SessionStore(url: SessionStore.path(in: directory, id: "old"), id: "old", workingDirectory: cwd)
            try session.append([.user("hi"), .assistant(AssistantTurn(text: "hello", reasoning: "greet"))])
        }
        let session = try SessionStore(url: SessionStore.path(in: directory, id: "old"), id: "old", workingDirectory: cwd)
        let saved = try messages(Transcript(session: session, provider: "local", model: "m"))
        #expect(saved.map { $0["role"] as? String } == ["user", "assistant"])
        let times = saved.compactMap { $0["timestamp"] as? Double }
        #expect(times.count == 2 && times[0] < times[1])
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("old.harness-transcript").path))
    }

    @Test func aCopiedSessionOpensUnderItsNewFolderAndIDWithTheSameConversation() throws {
        let directory = try scratch(), elsewhere = try scratch()
        defer { try? FileManager.default.removeItem(at: directory); try? FileManager.default.removeItem(at: elsewhere) }
        let old = URL(fileURLWithPath: "/tmp"), new = elsewhere
        do {
            let session = try SessionStore(url: SessionStore.path(in: directory, id: "s"), id: "s", workingDirectory: old)
            try session.append([.user("first"), .assistant(AssistantTurn(text: "reply"))])
        }
        let source = try SessionStore.path(in: directory, id: "s")
        let copy = try SessionStore.copy(from: source, to: elsewhere, id: "branch", workingDirectory: new)
        #expect(copy.lastPathComponent == "branch.harness-session")
        // It opens as the new id in the new folder, which the original's would refuse.
        let opened = try SessionStore(url: copy, id: "branch", workingDirectory: new)
        #expect(opened.initial.context.count == 2)
        #expect(opened.initial.header.createdAt == (try SessionStore.read(at: source)).header.createdAt)
        #expect(throws: SessionStore.Failure.self) { try SessionStore(url: source, id: "s", workingDirectory: new) }
        // Nothing is written over.
        #expect(throws: SessionStore.Failure.alreadyOpen) { try SessionStore.copy(from: source, to: elsewhere, id: "branch") }
    }
}
