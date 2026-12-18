import Foundation
import Testing
@testable import AgentCore

/// Answers after a delay, so a second send can race a live run.
struct SlowProvider: ChatProvider {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(nanoseconds: 300_000_000)
                continuation.yield(.done(turn: AssistantTurn(text: "slow"), usage: nil))
                continuation.finish()
            }
        }
    }
}

struct AgentThreadTests {
    private func tempFile() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("thread-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("session.harness-session")
    }

    @Test func abortSetsTheSharedStopFlag() {
        let thread = AgentThread(
            sessionID: "s", model: "m",
            provider: ScriptedProvider([]), tools: []
        )
        #expect(!thread.stopFlag.isStopped)
        thread.abort()
        #expect(thread.stopFlag.isStopped)
    }

    @Test func sendAppendsMessagesAndWritesANativeSession() async throws {
        let url = try tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let provider = ScriptedProvider([
            .turn(AssistantTurn(text: "hi there"), usage: Usage(inputTokens: 10, outputTokens: 2, cacheHitTokens: 8))
        ])
        let thread = AgentThread(
            sessionID: "s", session: try SessionStore(url: url, id: "s", workingDirectory: url.deletingLastPathComponent()), model: "m",
            provider: provider, tools: []
        )

        var settled = false
        for await event in thread.send("hello") {
            if case .settled = event { settled = true }
        }

        #expect(settled)
        #expect(thread.messages().count == 2)
        #expect(thread.snapshot().usage.inputTokens == 10)
        #expect(thread.snapshot().isStreaming == false)

        let written = try SessionStore.read(at: url)
        #expect(written.context == thread.messages())
        #expect(written.header.id == "s")
    }

    @Test func sessionStatsTrackPromptsAndCompaction() async throws {
        let call = ToolCall(id: "read-1", name: "read", arguments: #"{"path":"fixture.txt"}"#)
        let messages: [Message] = [
            .userImages(text: "Read the fixture", images: [.init(data: "AA==", mimeType: "image/png")]),
            .assistant(.init(toolCalls: [call], finishReason: .toolCalls)),
            .tool(.init(callID: call.id, name: call.name, content: "Fixture contents", isError: false)),
            .assistant(.init(text: "Read it.")),
            .user("Next question"), .assistant(.init(text: "Next answer.")),
            .user("Third question"), .assistant(.init(text: "Third answer.")),
        ]
        let provider = ScriptedProvider([
            .turn(.init(text: "Fourth answer.")), .turn(.init(text: "Earlier work summarized.")),
        ])
        let thread = AgentThread(sessionID: "stats", messages: messages, model: "m", provider: provider, tools: [])

        func roles() -> [Int] {
            let (snapshot, counts) = thread.snapshotWithMessageCounts()
            return [counts.user, counts.assistant, counts.toolResults, snapshot.messages.count]
        }

        #expect(roles() == [3, 4, 1, 8])
        for await _ in thread.send("Fourth question") {}
        #expect(roles() == [4, 5, 1, 10])
        let outcome = try await thread.compact(instructions: nil)
        #expect(outcome.summary == "Earlier work summarized.")
        // One summary plus the two retained user/assistant pairs.
        #expect(roles() == [3, 2, 0, 5])
    }

    @Test func secondSendWhileRunningIsRefused() async throws {
        let thread = AgentThread(
            sessionID: "s", model: "m",
            provider: SlowProvider(), tools: []
        )
        let first = Task {
            for await _ in thread.send("one") {}
        }
        // Let the first run start before racing it.
        try? await Task.sleep(nanoseconds: 50_000_000)
        // While the first stream is live, a second send is refused.
        var refused: RunFailure?
        for await event in thread.send("two") {
            if case .failed(let failure) = event { refused = failure }
        }
        await first.value
        if case .invalidInput = refused {} else {
            Issue.record("a concurrent send should be refused, got \(String(describing: refused))")
        }
    }
}
