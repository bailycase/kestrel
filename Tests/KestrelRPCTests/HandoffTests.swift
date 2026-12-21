import AgentCore
import Foundation
import Testing
@testable import KestrelRPC

/// A conversation another harness had, taken into a Kestrel session (`--seed-history`), and the checks a host relies on
/// to hold a run and continue it.
@Suite("Hand-off between harnesses")
struct HandoffTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ seed: [String: Any], in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("seed-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: seed).write(to: url)
        return url
    }

    private func lines(_ transcript: Transcript) throws -> [[String: Any]] {
        let reply = try #require(try JSONSerialization.jsonObject(with: transcript.response(id: nil)) as? [String: Any])
        return try #require((reply["data"] as? [String: Any])?["messages"] as? [[String: Any]])
    }

    /// A pi conversation: a picture, Anthropic's signed reasoning, an OpenAI Responses call id, and the call's result.
    nonisolated(unsafe) static let piMessages: [[String: Any]] = [
        ["role": "user", "timestamp": 1_000.0, "content": [["type": "text", "text": "what is in it?"],
                                                         ["type": "image", "data": "aGVsbG8=", "mimeType": "image/png"]]],
        ["role": "assistant", "timestamp": 1_001.0, "stopReason": "toolUse", "provider": "anthropic", "model": "claude", "api": "anthropic-messages",
         "content": [["type": "thinking", "thinking": "look closer", "thinkingSignature": "c2lnbmF0dXJl"],
                     ["type": "thinking", "thinking": "", "redacted": true, "thinkingSignature": "opaque"],
                     ["type": "text", "text": "Reading it.", "textSignature": "t"],
                     ["type": "toolCall", "id": "call_abc|fc_123", "name": "read", "arguments": ["path": "a.png"]]]],
        ["role": "toolResult", "timestamp": 1_002.0, "toolCallId": "call_abc|fc_123", "toolName": "read", "isError": false,
         "content": [["type": "text", "text": "a cat"]], "details": ["diff": "kept for display"]],
    ]

    @Test func aNewSessionTakesTheWholeConversationWithoutAnotherProvidersSeals() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let seed = try write(["version": 1, "messages": Self.piMessages], in: directory)
        let url = try SessionStore.path(in: directory, id: "t1")
        do {
            let session = try SessionStore(url: url, id: "t1", workingDirectory: directory)
            let transcript = Transcript(session: session, provider: "anthropic", model: "claude")
            #expect(try SeedHistory.apply(seed, session: session, transcript: transcript) == 3)
        }
        let context = try SessionStore.read(at: url).context
        #expect(context.count == 3)
        guard case .userImages(let text, let images) = context[0] else { Issue.record("the picture goes with the words"); return }
        #expect(text == "what is in it?" && images.map(\.mimeType) == ["image/png"])
        guard case .assistant(let turn) = context[1], case .tool(let result) = context[2] else { Issue.record("a reply and its result"); return }
        #expect(turn.reasoning == "look closer", "readable reasoning stays; nothing sealed does")
        #expect(turn.toolCalls.first?.id == result.callID, "the call and its result keep one id")
        #expect(turn.toolCalls.first?.id.contains("|") == false, "an id every provider takes")
        #expect(turn.toolCalls.first?.arguments == #"{"path":"a.png"}"#)
        #expect(turn.finishReason == .toolCalls)

        // The thread shows what pi showed, timed as pi timed it, without the seals.
        let session = try SessionStore(url: url, id: "t1", workingDirectory: directory)
        let shown = try lines(Transcript(session: session, provider: "anthropic", model: "claude"))
        #expect(shown.map { $0["timestamp"] as? Double } == [1_000, 1_001, 1_002])
        let blocks = try #require(shown[1]["content"] as? [[String: Any]])
        #expect(blocks.map { $0["type"] as? String } == ["thinking", "text", "toolCall"])
        #expect(blocks.allSatisfy { $0["thinkingSignature"] == nil && $0["textSignature"] == nil })
        #expect((shown[2]["details"] as? [String: Any])?["diff"] as? String == "kept for display")
    }

    @Test func theSameSeedTwiceAddsNothingAndANewerOneAddsOnlyWhatIsNew() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try SessionStore.path(in: directory, id: "t2")
        let first = try write(["messages": Self.piMessages], in: directory)
        let later: [[String: Any]] = Self.piMessages + [
            ["role": "assistant", "timestamp": 1_003.0, "stopReason": "stop", "content": [["type": "text", "text": "It is a cat."]]],
            ["role": "user", "timestamp": 1_004.0, "content": "thanks"],
        ]
        let second = try write(["messages": later], in: directory)
        for (seed, added) in [(first, 3), (first, 0), (second, 2)] {
            let session = try SessionStore(url: url, id: "t2", workingDirectory: directory)
            let transcript = Transcript(session: session, provider: "anthropic", model: "claude")
            #expect(try SeedHistory.apply(seed, session: session, transcript: transcript) == added)
        }
        let context = try SessionStore.read(at: url).context
        #expect(context.count == 5)
        if case .user("thanks")? = context.last {} else { Issue.record("the newest message comes last") }
    }

    @Test func aCompactionTakesTheContextTheOtherHarnessGaveItsModel() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try SessionStore.path(in: directory, id: "t3")
        let messages: [[String: Any]] = Self.piMessages + [
            ["role": "compactionSummary", "timestamp": 1_003.0, "summary": "a cat was read", "tokensBefore": 900],
            ["role": "user", "timestamp": 1_004.0, "content": "and then?"],
        ]
        let context: [[String: Any]] = [
            ["role": "compactionSummary", "timestamp": 1_003.0, "summary": "a cat was read", "tokensBefore": 900],
            Self.piMessages[1], Self.piMessages[2], ["role": "user", "timestamp": 1_004.0, "content": "and then?"],
        ]
        let seed = try write(["messages": messages, "context": context], in: directory)
        do {
            let session = try SessionStore(url: url, id: "t3", workingDirectory: directory)
            try SeedHistory.apply(seed, session: session, transcript: Transcript(session: session, provider: "p", model: "m"))
        }
        let read = try SessionStore.read(at: url)
        #expect(read.transcript.count == 5, "the whole conversation is kept")
        guard case .user(let summary) = read.context.first else { Issue.record("the summary leads the context"); return }
        #expect(summary == Compactor.summaryPrefix + "a cat was read")
        #expect(read.context.count == 4, "the summary, then what it kept")
        #expect(SeedHistory.withoutStrayResults([.user("s"), .tool(ToolMessage(callID: "gone", name: "t", content: "", isError: false))]).count == 1,
                "a result whose call was summarized away is no message to a model")
    }

    @Test func aCallLeftWithoutAResultGetsOneSayingSo() {
        let messages: [[String: Any]] = [
            ["role": "user", "timestamp": 1.0, "content": "go"],
            ["role": "assistant", "timestamp": 2.0, "content": [["type": "toolCall", "id": "c1", "name": "bash", "arguments": [:]]]],
            ["role": "user", "timestamp": 3.0, "content": "stop that"],
        ]
        let answered = SeedHistory.answeringOrphans(messages)
        #expect(answered.map { $0["role"] as? String } == ["user", "assistant", "toolResult", "user"])
        #expect(answered[2]["toolCallId"] as? String == "c1" && answered[2]["isError"] as? Bool == true)
    }

    @Test func aRunIsHeldOnlyWhereAnyHarnessCanContinueIt() {
        let call = ToolCall(id: "c", name: "t", arguments: "{}")
        #expect(BoundaryHold.isClean([.user("go")]))
        #expect(BoundaryHold.isClean([.user("go"), .assistant(AssistantTurn(toolCalls: [call], finishReason: .toolCalls)),
                                      .tool(ToolMessage(callID: "c", name: "t", content: "ok", isError: false))]))
        #expect(!BoundaryHold.isClean([.user("go"), .assistant(AssistantTurn(toolCalls: [call], finishReason: .toolCalls)),
                                       .tool(ToolMessage(callID: "c", name: "t", content: "boom", isError: true))]),
                "a failed result reads like an interrupted call")
        #expect(!BoundaryHold.isClean([.user("go"), .assistant(AssistantTurn(text: "done"))]))
    }

    @Test func restartRecoveryOffersACheckpointOnlyForAnUnfinishedTurn() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try SessionStore.path(in: directory, id: "t4")
        let seed = try write(["messages": Self.piMessages], in: directory)
        let session = try SessionStore(url: url, id: "t4", workingDirectory: directory)
        let transcript = Transcript(session: session, provider: "p", model: "m")
        try SeedHistory.apply(seed, session: session, transcript: transcript)
        let thread = AgentThread(sessionID: "t4", messages: try SessionStore.read(at: url).context, model: "m",
                                 provider: StubProvider(), tools: [])
        let ledger = RecoveryLedger(session: url)
        let state = RecoveryLedger.state(thread: thread, transcript: transcript, ledger: ledger, sessionID: "t4")
        let checkpoint = try #require(state["checkpoint"] as? [String: Any])
        let token = try #require(checkpoint["token"] as? String)
        #expect(token.count == 64)
        #expect(RecoveryLedger.state(thread: thread, transcript: transcript, ledger: ledger, sessionID: "t4")["checkpoint"] as? [String: String]
                    == checkpoint as? [String: String], "the same conversation seals the same way")

        // An accepted recovery that never settled, with nothing said since: its outcome is unknown.
        ledger.record(["operationID": "op", "token": token, "state": "accepted", "transcriptCount": transcript.position.count])
        #expect(RecoveryLedger.state(thread: thread, transcript: transcript, ledger: ledger, sessionID: "t4")["refusal"] as? String == "recovery_unknown")
        #expect(RecoveryLedger(session: url).receipt("op")?["state"] as? String == "accepted", "receipts outlive the process")

        let finished = AgentThread(sessionID: "t5", messages: [.user("hi"), .assistant(AssistantTurn(text: "hello"))], model: "m",
                                   provider: StubProvider(), tools: [])
        #expect(RecoveryLedger.state(thread: finished, transcript: Transcript(session: nil, provider: "p", model: "m"),
                                     ledger: RecoveryLedger(session: nil), sessionID: "t5")["refusal"] as? String == "recovery_completed")
    }
}

private struct StubProvider: ChatProvider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
