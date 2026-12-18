import Foundation
import Testing
@testable import AgentCore

private final class ThreadBox: @unchecked Sendable {
    var thread: AgentThread?
}

/// Stops the run from inside a tool call, which is how a host aborts mid-turn.
private struct AbortTool: Tool {
    let name = "abort"
    let description = "Stops the run."
    let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([:]),
    ])
    let box: ThreadBox

    func mutationKey(arguments: JSONValue) -> String? { "abort-fixture" }

    func call(arguments: JSONValue) async throws -> ToolOutput {
        box.thread?.abort()
        return .text("stopping")
    }
}

/// A wide read without a ripgrep dependency, to exercise the scheduler on any host.
private struct BatchSearchFixture: ToolBatchWideRead {
    let name = "search"
    let description = "Reads the workspace."
    let parameters: JSONValue = .object(["type": .string("object")])
    let isMutating = false

    func call(arguments: JSONValue) async throws -> ToolOutput { .text("searched") }
}

/// One assistant message with text long enough to matter for an estimate.
private func conversation(_ count: Int) -> [Message] {
    (0..<count).map { index in
        index.isMultiple(of: 2)
            ? .user("Question \(index) with enough words to make a row.")
            : .assistant(AssistantTurn(text: "Answer \(index) that is a little longer than the question."))
    }
}

struct AbortAndCompactionTests {
    @Test func rpcStopReasonsMapEveryCase() {
        #expect(FinishReason.stop.rpcStopReason == "stop")
        #expect(FinishReason.toolCalls.rpcStopReason == "toolUse")
        #expect(FinishReason.length.rpcStopReason == "length")
        #expect(FinishReason.contentFilter.rpcStopReason == "error")
        #expect(FinishReason.aborted.rpcStopReason == "aborted")
        #expect(FinishReason.unknown.rpcStopReason == "stop")
        #expect(FinishReason(wire: "aborted") == .aborted)
    }

    @Test func compactionReturnsItsSummaryAndAnEstimate() async throws {
        let history = conversation(12)
        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "The work so far: edited A and B, tests green.")),
        ])
        let result = try await Compactor.summarize(
            history,
            provider: provider,
            config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4)
        )

        #expect(result.summary.contains("edited A and B"))
        #expect(result.messages.count < history.count)
        #expect(result.messages.first == .user("[Summary of the earlier conversation]\nThe work so far: edited A and B, tests green."))
        #expect(Compactor.estimatedTokens(result.messages) > 0)
    }

    @Test func largeContextEstimatesKeepGraphemeCounting() {
        // Every suffix adds four Characters even though the byte lengths differ.
        let prefix = String(repeating: "a\n", count: 8_192)
        for unit in ["!", "\r\n", "e\u{301}", "👩🏽‍💻"] {
            let text = prefix + String(repeating: unit, count: 4)
            #expect(Compactor.estimatedTokens([.user(text)]) == 4_097)
        }
        // CRLF must also count as one across the scanner's block boundary.
        let crlf = String(repeating: "x", count: 16_383) + "\r\nabc"
        #expect(Compactor.estimatedTokens([.user(crlf)]) == 4_096)

        // Each repeated block contains both a lone CR and a CRLF. Verify
        // vector edges, trailing CR, and a late non-ASCII grapheme fallback.
        let log = String(repeating: String(repeating: "x", count: 63) + "\r\ny\rz", count: 280)
        for offset in [0, 1, 15, 16, 31, 32, 47, 48, 63] {
            for suffix in ["\r", "\r\n", "\r\n👩🏽‍💻"] {
                let text = String(repeating: "x", count: offset) + log + suffix
                #expect(Compactor.estimatedTokens([.user(text)]) == text.count / 4)
            }
        }
    }

    @Test func manualCompactionUsesTheThreadsCurrentThinkingLevel() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "Summary."))])
        let thread = AgentThread(
            sessionID: "s", messages: conversation(12), model: "deepseek-flash",
            thinkingLevel: "high", provider: provider, tools: []
        )
        thread.setThinkingLevel("low")
        let result = try await thread.compact(instructions: nil)

        #expect(result.summary == "Summary.")
        let request = try #require(provider.requests.first)
        let wire = try OpenAIProvider(apiKey: "fixture").makeURLRequest(request)
        let data = try #require(wire.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["thinking"] as? [String: String] == ["type": "enabled"])
        #expect(body["reasoning_effort"] as? String == "low")
        #expect(body["tools"] == nil)
    }

    @Test func completedSummarySurvivesLateProviderDisconnect() async throws {
        let provider = ScriptedProvider([.init(
            events: [.done(turn: AssistantTurn(text: "The tests passed."), usage: nil)],
            error: ProviderError.transport("late disconnect")
        )])
        let result = try await Compactor.summarize(
            conversation(12), provider: provider, config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4)
        )
        #expect(result.messages.first == .user("[Summary of the earlier conversation]\nThe tests passed."))
    }

    @Test(arguments: [FinishReason.length, .contentFilter, .aborted, .toolCalls, nil])
    func incompleteSummaryCannotReplaceHistory(reason: FinishReason?) async {
        let partial = "An incomplete summary."
        var events: [ProviderEvent] = [.textDelta(partial)]
        if let reason {
            events.append(.done(turn: AssistantTurn(text: partial, finishReason: reason), usage: nil))
        }
        let provider = ScriptedProvider([.init(events: events)])
        await #expect(throws: RunFailure.self) {
            _ = try await Compactor.summarize(
                conversation(12), provider: provider, config: AgentConfig(model: "m"),
                policy: CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4)
            )
        }
    }

    @Test func compactionKeepsTheExactUnicodePrefix() async throws {
        // The last retained character is the CRLF at the next message separator.
        let text = String(repeating: "é", count: 239_993)
        let history: [Message] = [
            .user(text + "\r"), .assistant(AssistantTurn(text: "outside the budget")),
            .user("current question"), .assistant(AssistantTurn(text: "current answer")),
        ]
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "Summary."))])
        let result = try await Compactor.summarize(
            history, provider: provider, config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 2)
        )
        let request = try #require(provider.requests.first)
        #expect(request.messages == [.user("Conversation so far:\n\nUSER: " + text + "\r\n\n[transcript truncated]")])
        #expect(Array(result.messages.suffix(2)) == Array(history.suffix(2)))
    }

    @Test func compactionCountsCRLFAcrossLargeTranscriptLines() async throws {
        let question = String(repeating: "x\r\n", count: 70_000)
        // USER label + 140,000 Characters + two separators + ASSISTANT
        // label leave room for exactly 99,981 characters from the reply.
        let keptReply = String(repeating: "é", count: 99_981)
        let tail: [Message] = [.user("next question"), .assistant(.init(text: "answer"))]
        let provider = ScriptedProvider([.turn(.init(text: "Summary."))])
        let summary = try await Compactor.summarize(
            [.user(question), .assistant(.init(text: keptReply + "outside the budget"))] + tail,
            provider: provider, config: .init(model: "m"),
            policy: .init(thresholdTokens: 0, keepRecentMessages: 2)
        )
        let expected = "Conversation so far:\n\nUSER: " + question + "\n\nASSISTANT: "
            + keptReply + "\n[transcript truncated]"
        guard case .user(let prompt) = try #require(provider.requests.first).messages.last else {
            Issue.record("Missing compaction transcript")
            return
        }
        #expect(prompt.utf8.elementsEqual(expected.utf8))
        #expect(Array(summary.messages.suffix(2)) == tail)
    }

    @Test(arguments: ["{\"text\":\"", "\u{301}"])
    func compactionCutsLargeToolArgumentsAtTheExactCharacter(first: String) async throws {
        // A leading combining mark can join the label's final space. A CRLF
        // just inside the cutoff must survive as a single whole character.
        let label = "USER: prepare\n\nASSISTANT: \n  tool write " + first
        let padding = String(repeating: "e\u{301}", count: 240_000 - label.count - 1)
        let retained = label + padding + "\r\n"
        let args = first + padding + "\r\nremaining argument\"}"
        let calls = [ToolCall(id: "first", name: "write", arguments: args),
                     ToolCall(id: "second", name: "write", arguments: "{\"path\":\"later.txt\"}")]
        let tail = [Message.user("current question"), .assistant(.init(text: "current answer"))]
        let history = [Message.user("prepare"), .assistant(.init(toolCalls: calls, finishReason: .toolCalls)),
                       .tool(.init(callID: "first", name: "write", content: "done", isError: false)),
                       .tool(.init(callID: "second", name: "write", content: "done", isError: false))] + tail
        let provider = ScriptedProvider([.turn(.init(text: "Summary."))])
        let result = try await Compactor.summarize(
            history, provider: provider, config: .init(model: "m"),
            policy: .init(thresholdTokens: 0, keepRecentMessages: 2)
        )
        let request = try #require(provider.requests.first)
        guard case .user(let prompt) = request.messages.last else {
            Issue.record("Missing transcript in summary request")
            return
        }
        #expect(prompt.utf8.elementsEqual(("Conversation so far:\n\n" + retained + "\n[transcript truncated]").utf8))
        #expect(Array(result.messages.suffix(2)) == tail)
    }

    @Test func compactionForwardsCustomInstructions() async throws {
        let provider = ScriptedProvider([.turn(AssistantTurn(text: "Summary."))])
        _ = try await Compactor.summarize(
            conversation(12),
            provider: provider,
            config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4),
            instructions: "Focus on the failing migration tests"
        )
        let prompt = provider.requests.first?.systemPrompt ?? ""
        #expect(prompt.contains("Focus on the failing migration tests"))
    }

    @Test func abortInMutationSkipsTheNextSearchPhase() async {
        let box = ThreadBox()
        let provider = ScriptedProvider([
            .turn(AssistantTurn(toolCalls: [
                toolCall("search", "{}", id: "before"),
                toolCall("abort", "{}", id: "mutation"),
                toolCall("search", "{}", id: "after"),
            ], finishReason: .toolCalls)),
            .turn(AssistantTurn(text: "must not be requested")),
        ])
        let thread = AgentThread(
            sessionID: "search-abort", model: "m", provider: provider,
            tools: [BatchSearchFixture(), AbortTool(box: box)]
        )
        box.thread = thread
        defer { box.thread = nil }
        var started: [String] = []
        var finished: [ToolMessage] = []
        var failure: RunFailure?
        for await event in thread.send("search, mutate, then search again") {
            if case .toolStarted(let call) = event { started.append(call.id) }
            if case .toolFinished(let result) = event { finished.append(result) }
            if case .runFinished(let result) = event { failure = result.failure }
        }

        #expect(failure == .cancelled)
        #expect(started == ["before", "mutation"])
        #expect(finished.map(\.callID) == ["before", "mutation", "after"])
        #expect(finished.map(\.isError) == [false, false, true])
        #expect(finished.last?.content.contains("not executed") == true)
        #expect(provider.requests.count == 1)
    }

    @Test func anAbortedRunIsMarkedInterrupted() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("abort-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("session.harness-session")

        let box = ThreadBox()
        let provider = ScriptedProvider([
            .turn(
                AssistantTurn(
                    text: "working",
                    toolCalls: [
                        ToolCall(id: "call-1", name: "abort", arguments: "{}"),
                        ToolCall(id: "call-2", name: "abort", arguments: "{}"),
                    ],
                    finishReason: .toolCalls
                ),
                usage: Usage(inputTokens: 100, outputTokens: 5)
            ),
            .turn(AssistantTurn(text: "this must not be requested")),
        ])
        let thread = AgentThread(
            sessionID: "abort",
            session: try SessionStore(url: url, id: "abort", workingDirectory: url.deletingLastPathComponent()),
            model: "m",
            provider: provider,
            tools: [AbortTool(box: box)],
            maxTurns: 1
        )
        box.thread = thread

        var failure: RunFailure?
        var started: [String] = []
        for await event in thread.send("go") {
            if case .runFinished(let result) = event { failure = result.failure }
            if case .toolStarted(let call) = event { started.append(call.id) }
        }

        #expect(failure == .cancelled)
        #expect(started == ["call-1"])
        let assistant = thread.messages().compactMap { message -> AssistantTurn? in
            if case .assistant(let turn) = message { return turn }
            return nil
        }.first
        #expect(assistant?.finishReason == .aborted)

        let reread = try SessionStore.read(at: url).context
        let persisted = reread.compactMap { message -> AssistantTurn? in
            if case .assistant(let turn) = message { return turn }
            return nil
        }.first
        #expect(persisted?.finishReason == .aborted)
        #expect(reread.count == 4)
        let results = reread.compactMap { message -> ToolMessage? in
            if case .tool(let result) = message { return result }
            return nil
        }
        #expect(results.map(\.callID) == ["call-1", "call-2"])
        #expect(results.map(\.isError) == [false, true])
        #expect(results.last?.content.contains("not executed") == true)
        #expect(provider.requests.count == 1)
    }

}
