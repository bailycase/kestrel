import Foundation
import Testing
@testable import AgentCore

@Suite("Mid-run compaction")
struct MidRunCompactionTests {
    private func config(threshold: Int) -> AgentConfig {
        AgentConfig(model: "m", thinkingLevel: "off",
                    compaction: CompactionPolicy(thresholdTokens: threshold, keepRecentMessages: 2))
    }

    private func history() -> [Message] {
        [.user("one"), .assistant(.init(text: "a")), .user("two")]
    }

    private func run(_ stream: AsyncStream<AgentEvent>) async -> RunResult {
        var result = RunResult(newMessages: [], failure: .transport("no result"), stats: RunStats(), text: "")
        for await event in stream {
            if case .finished(let finished) = event { result = finished }
        }
        return result
    }

    @Test func compactsWhenContextGrows() async {
        let earlier: [Message] = [.user(String(repeating: "earlier work ", count: 50)),
                                  .assistant(.init(text: "a")), .user("two")]
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")], finishReason: .toolCalls),
                  usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(.init(text: "summary: earlier work")),
            .turn(.init(text: "done"))
        ])
        let result = await run(AgentLoop.run(
            messages: earlier, provider: provider, tools: [EchoTool()], config: config(threshold: 1_000)
        ))
        #expect(result.stats.compactions == 1)
        #expect(provider.requests.count == 3)
        #expect((provider.requests[1].systemPrompt ?? "").lowercased().contains("summarize"))
        #expect(provider.requests.map(\.thinkingLevel) == ["off", "off", "off"])
        let carriesSummary = provider.requests[2].messages.contains { message in
            if case .user(let text) = message { return text.contains("summary: earlier work") }
            return false
        }
        #expect(carriesSummary)
    }

    @Test func anExpandingSummaryKeepsTheOriginalRequestAndSession() async throws {
        let original = history()
        let turn = AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)
        let provider = ScriptedProvider([
            .turn(turn, usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(.init(text: String(repeating: "unhelpful detail ", count: 500))),
            .turn(.init(text: "verified answer"))
        ])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "expanding-summary")
        let session = try SessionStore(url: url, id: "expanding-summary", workingDirectory: dir)
        try session.append(original)
        let result = await run(AgentLoop.run(
            messages: original, provider: provider, tools: [EchoTool()],
            config: config(threshold: 1_000), session: session
        ))
        let expected = original + [.assistant(turn), .tool(.init(
            callID: "call_1", name: "echo", content: "echo: hi", isError: false
        ))]
        #expect(result.failure == nil)
        #expect(result.text == "verified answer")
        #expect(result.stats.compactionAttempts == 1)
        #expect(result.stats.compactions == 0)
        #expect(provider.requests.last?.messages == expected)
        let saved = try SessionStore.read(at: url)
        #expect(saved.context == expected + [.assistant(.init(text: "verified answer"))])
        #expect(saved.context == saved.transcript)
    }

    @Test func leavesHistoryAloneBelowThreshold() async {
        let provider = ScriptedProvider([
            .turn(.init(text: "done"), usage: Usage(inputTokens: 500, outputTokens: 10))
        ])
        let result = await run(AgentLoop.run(
            messages: history(), provider: provider, tools: [], config: config(threshold: 1_000)
        ))
        #expect(result.stats.compactions == 0)
        #expect(provider.requests.count == 1)
    }

    @Test func aFailedSummaryDoesNotEndTheRun() async {
        let provider = ScriptedProvider([
            .turn(.init(text: "", toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")], finishReason: .toolCalls),
                  usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .failure(ProviderError.http(status: 401, body: "no")),
            .turn(.init(text: "done"))
        ])
        let result = await run(AgentLoop.run(
            messages: history(), provider: provider, tools: [EchoTool()], config: config(threshold: 1_000)
        ))
        #expect(result.failure == nil)
        #expect(result.stats.compactions == 0)
        #expect(provider.requests.count == 3)
    }

    @Test func boundsFailedProactiveSummariesWithoutBlockingOverflowRecovery() async throws {
        func toolTurn(_ index: Int) -> ScriptedProvider.Step {
            .turn(.init(toolCalls: [.init(id: "c\(index)", name: "echo", arguments: "{}")],
                        finishReason: .toolCalls), usage: Usage(inputTokens: 5_000, outputTokens: 10))
        }
        let unusable = ScriptedProvider.Step.turn(.init(text: " \n"))
        let overflow = ProviderError.contextOverflow(status: 400, body: "request exceeds the context window")
        let provider = ScriptedProvider([
            toolTurn(1), unusable, toolTurn(2), unusable, toolTurn(3), unusable,
            toolTurn(4), .failure(overflow), .turn(.init(text: "Earlier work is complete.")),
            .turn(.init(text: "answer after compaction")),
        ])
        let earlier: [Message] = [.user(String(repeating: "earlier task detail ", count: 50)),
                                  .assistant(.init(text: "a")), .user("two")]
        let result = await run(AgentLoop.run(
            messages: earlier, provider: provider, tools: [EchoTool()], config: config(threshold: 1_000)
        ))
        #expect(result.failure == nil)
        #expect(result.text == "answer after compaction")
        #expect(result.stats.compactions == 1)
        #expect(provider.requests.map { $0.tools.isEmpty } == [
            false, true, false, true, false, true, false, false, true, false,
        ])
        let last = try #require(provider.requests.last)
        #expect(last.messages.first == .user("[Summary of the earlier conversation]\nEarlier work is complete."))
        let toolResults = result.newMessages.filter { if case .tool = $0 { true } else { false } }
        #expect(toolResults.count == 4)
    }

    @Test(arguments: ["Earlier work is complete.", " \n", String(repeating: "Unhelpful detail. ", count: 2_000)])
    func retriesContextOverflowOnlyAfterShrinkingHistory(summary: String) async throws {
        let shrinksHistory = summary == "Earlier work is complete."
        let history: [Message] = [.user(String(repeating: "old work ", count: 2_000)),
                                  .assistant(.init(text: "ready")), .user("continue")]
        let overflow = ProviderError.contextOverflow(status: 400, body: "request exceeds the context window")
        let provider = ScriptedProvider([
            .failure(overflow),
            .turn(.init(text: summary)),
            .turn(.init(text: "answer after compaction")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: history, provider: provider, config: config(threshold: 1_000)
        ))
        let finished = try #require(result)
        let checkpoints = events.compactMap { event -> [Message]? in
            if case .compactionFinished(_, let context) = event { return context }
            return nil
        }
        if !shrinksHistory {
            #expect(finished.failure == RunFailure(overflow))
            #expect(finished.stats.compactions == 0)
            #expect(finished.conversation == history)
            #expect(checkpoints.isEmpty)
            #expect(provider.requests.count == 2)
        } else {
            #expect(finished.failure == nil)
            #expect(finished.stats.compactions == 1)
            #expect(finished.text == "answer after compaction")
            let checkpoint: [Message] = [.user("[Summary of the earlier conversation]\n\(summary)"), history[2]]
            #expect(checkpoints == [checkpoint])
            #expect(provider.requests.count == 3)
            #expect(provider.requests.last?.messages == checkpoint)
        }
    }

    @Test func stopDuringProactiveCompactionKeepsCompletedTools() async throws {
        let original = history()
        let turn = AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls)
        let provider = ScriptedProvider([
            .turn(turn, usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(.init(text: "summary completed after stop")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: original, provider: provider, tools: [EchoTool()], config: config(threshold: 1_000),
            shouldStop: { provider.requests.count >= 2 }
        ))
        let finished = try #require(result)
        #expect(provider.requests.count == 2)
        #expect(finished.failure == .cancelled)
        #expect(finished.conversation == original + [.assistant(turn), .tool(.init(
            callID: "call_1", name: "echo", content: "echo: hi", isError: false
        ))])
        #expect(!events.contains { if case .compactionFinished(_, _?) = $0 { true } else { false } })
    }

    @Test func stopDuringOverflowRecoveryDoesNotReplaceHistory() async throws {
        let original = history()
        let provider = ScriptedProvider([
            .failure(ProviderError.contextOverflow(status: 400, body: "request exceeds the context window")),
            .turn(.init(text: "summary completed after stop")),
        ])
        let (events, result) = await collect(AgentLoop.run(
            messages: original, provider: provider, config: config(threshold: 1_000),
            shouldStop: { provider.requests.count >= 2 }
        ))
        let finished = try #require(result)
        #expect(provider.requests.count == 2)
        #expect(finished.failure == .cancelled)
        #expect(finished.conversation == original)
        #expect(!events.contains { if case .compactionFinished = $0 { true } else { false } })
    }

    @Test func stopAfterOverflowDoesNotStartARecoveryRequest() async throws {
        let original = history()
        let provider = ScriptedProvider([
            .failure(ProviderError.contextOverflow(status: 400, body: "request exceeds the context window")),
            .turn(.init(text: "summary generated after stop")),
        ])
        // Model a stop request arriving with the provider's first error.
        let (events, result) = await collect(AgentLoop.run(
            messages: original, provider: provider, config: config(threshold: 1_000),
            shouldStop: { !provider.requests.isEmpty }
        ))
        let finished = try #require(result)
        #expect(provider.requests.count == 1)
        #expect(finished.failure == .cancelled)
        #expect(finished.conversation == original)
        #expect(!events.contains { if case .compactionFinished = $0 { true } else { false } })
    }

    @Test(arguments: [false, true])
    func doesNotSummarizeWithoutATurnToUseIt(overflowed: Bool) async throws {
        let overflow = ProviderError.contextOverflow(status: 400, body: "request exceeds the context window")
        let toolTurn = AssistantTurn(toolCalls: [.init(id: "c1", name: "echo", arguments: "{}")],
                                     finishReason: .toolCalls)
        let step: ScriptedProvider.Step = overflowed ? .failure(overflow)
            : .turn(toolTurn, usage: Usage(inputTokens: 5_000, outputTokens: 10))
        let provider = ScriptedProvider([step, .turn(.init(text: "summary that cannot be used"))])
        var limited = config(threshold: 1_000)
        limited.maxTurns = 1
        let original = history()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try SessionStore.path(in: dir, id: "turn-limit")
        let session = try SessionStore(url: url, id: "turn-limit", workingDirectory: dir)
        try session.append(original)
        let result = await run(AgentLoop.run(
            messages: original, provider: provider, tools: [EchoTool()], config: limited, session: session
        ))
        let saved = try SessionStore.read(at: url)
        #expect(saved.context == result.conversation)
        #expect(saved.context == saved.transcript)
        #expect(provider.requests.count == 1)
        #expect(result.stats.compactionAttempts == 0)
        #expect(result.failure == (overflowed ? RunFailure(overflow) : .turnLimit))
        if overflowed {
            #expect(result.conversation == original)
        } else {
            #expect(Array(result.conversation.dropLast()) == original + [.assistant(toolTurn)])
            if case .tool(let response) = result.conversation.last {
                #expect(response.callID == "c1")
                #expect(!response.isError)
            } else {
                Issue.record("The last tool result must remain available for resume")
            }
        }
    }

    @Test func theTailRespectsATokenBudget() async throws {
        var history: [Message] = [.user("start")]
        history.append(.assistant(.init(text: "working")))
        history.append(.user("make a big change"))
        history.append(.assistant(.init(
            toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")],
            finishReason: .toolCalls
        )))
        history.append(.tool(ToolMessage(
            callID: "c1", name: "echo",
            content: String(repeating: "x", count: 200_000), isError: false
        )))
        history.append(.assistant(.init(text: "done")))

        let provider = ScriptedProvider([.turn(.init(text: "summary"))])
        let compacted = try await Compactor.compact(
            history,
            provider: provider,
            config: AgentConfig(model: "m"),
            policy: CompactionPolicy(thresholdTokens: 1, keepRecentMessages: 8, keepRecentTokens: 2_000)
        )
        #expect(compacted.count < history.count)
        let hugeToolResult = compacted.contains { message in
            if case .tool(let result) = message { return result.content.count > 100_000 }
            return false
        }
        #expect(!hugeToolResult)
        #expect(Compactor.estimatedTokens(compacted) < 2_000)
        let pairedCall = compacted.contains { message in
            if case .tool(let result) = message { return result.callID == "c1" }
            return false
        }
        #expect(pairedCall, "the call and its result must stay paired")
    }
}

@Suite("Busy thread")
struct BusyThreadTests {
    struct SlowProvider: ChatProvider {
        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, any Error> {
            AsyncThrowingStream { continuation in
                Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    continuation.yield(.done(turn: AssistantTurn(text: "done"), usage: nil))
                    continuation.finish()
                }
            }
        }
    }

    @Test func refusesToCompactWhileARunIsInFlight() async {
        let thread = AgentThread(
            sessionID: "s", model: "m",
            provider: SlowProvider(), tools: []
        )
        let stream = thread.send("go")
        let consumer = Task { for await _ in stream {} }
        try? await Task.sleep(nanoseconds: 50_000_000)

        var refused = false
        do {
            _ = try await thread.compact(instructions: nil)
        } catch ThreadError.busy {
            refused = true
        } catch {}

        #expect(refused)
        _ = await consumer.value
        #expect(!thread.isRunning)
    }
}

@Suite("Durable compaction")
struct DurableCompactionTests {
    @Test func aCompactedRunResumesFromTheSummary() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("durable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("session.harness-session")

        let seeded: [Message] = [
            .user(String(repeating: "earlier work ", count: 50)),
            .assistant(AssistantTurn(text: "a")), .user("middle"),
        ]
        func seed() throws {
            let store = try SessionStore(url: url, id: "s", workingDirectory: dir)
            try store.append(seeded)
        }
        try seed()

        let provider = ScriptedProvider([
            .turn(AssistantTurn(
                toolCalls: [ToolCall(id: "c1", name: "echo", arguments: "{}")],
                finishReason: .toolCalls
            ), usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(AssistantTurn(text: "summary text")),
            .turn(AssistantTurn(text: "done")),
        ])
        let thread = AgentThread(
            sessionID: "s",
            session: try SessionStore(url: url, id: "s", workingDirectory: dir),
            model: "m",
            provider: provider,
            tools: [EchoTool()],
            compaction: CompactionPolicy(thresholdTokens: 100, keepRecentMessages: 2)
        )
        for await _ in thread.send("now") {}

        let history = thread.messages()
        #expect(history.first == .user("[Summary of the earlier conversation]\nsummary text"))
        let persisted = try SessionStore.read(at: url)
        #expect(persisted.context == history)
        #expect(persisted.transcript.first == seeded[0])
        #expect(persisted.transcript.last == .assistant(AssistantTurn(text: "done")))
    }
}

@Suite("Compaction boundary probe")
struct CompactionBoundaryProbeTests {
    @Test func singleUserTurnCompactsWithTheServerPolicy() async throws {
        var history: [Message] = [.user(String(repeating: "earlier work ", count: 50))]
        for index in 1...3 {
            history.append(.assistant(AssistantTurn(
                toolCalls: [ToolCall(id: "c\(index)", name: "echo", arguments: "{}")],
                finishReason: .toolCalls
            )))
            history.append(.tool(ToolMessage(callID: "c\(index)", name: "echo", content: "out", isError: false)))
        }
        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "", toolCalls: [ToolCall(id: "c4", name: "echo", arguments: "{}")], finishReason: .toolCalls),
                  usage: Usage(inputTokens: 5_000, outputTokens: 10)),
            .turn(AssistantTurn(text: "summary")),
            .turn(AssistantTurn(text: "done")),
        ])
        let config = AgentConfig(
            model: "m",
            compaction: CompactionPolicy(thresholdTokens: 100, keepRecentMessages: 4)
        )
        var result: RunResult?
        for await event in AgentLoop.run(messages: history, provider: provider, tools: [EchoTool()], config: config) {
            if case .finished(let finished) = event { result = finished }
        }
        #expect(result?.stats.compactions == 1)
        #expect(result?.conversation.first?.isSummary == true)
    }
}

private extension Message {
    var isSummary: Bool {
        if case .user(let text) = self { return text.hasPrefix("[Summary of the earlier conversation]") }
        return false
    }
}
