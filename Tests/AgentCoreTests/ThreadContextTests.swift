import Foundation
import Testing
@testable import AgentCore

/// Context a host adds without a turn (`AgentThread.post` with `deliverAs: .context`), as another agent's report: when it joins the
/// conversation, and that it never starts or prolongs a run.
struct ThreadContextTests {
    /// Answers each request with the next scripted turn once the test lets it through.
    final class GatedScript: ChatProvider, @unchecked Sendable {
        private let lock = NSLock()
        private let turns: [AssistantTurn]
        private var received: [ChatRequest] = []
        private var gates: [Int: CheckedContinuation<Void, Never>] = [:]
        private var released = Set<Int>()

        init(_ turns: [AssistantTurn]) { self.turns = turns }

        var requests: [ChatRequest] { lock.withLock { received } }

        func release(_ number: Int) {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                released.insert(number)
                return gates.removeValue(forKey: number)
            }
            waiter?.resume()
        }

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
            AsyncThrowingStream { continuation in
                Task {
                    let number = self.lock.withLock { received.append(request); return received.count }
                    await withCheckedContinuation { (gate: CheckedContinuation<Void, Never>) in
                        let open = self.lock.withLock { () -> Bool in
                            if released.contains(number) { return true }
                            gates[number] = gate
                            return false
                        }
                        if open { gate.resume() }
                    }
                    let turn = number <= self.turns.count ? self.turns[number - 1] : AssistantTurn(text: "extra")
                    continuation.yield(.done(turn: turn, usage: nil))
                    continuation.finish()
                }
            }
        }
    }

    private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private func sessionFile() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("thread-context-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("session.harness-session")
    }

    private func added(_ events: [ThreadEvent]) -> [String] {
        events.compactMap { if case .hostMessage(let message) = $0 { message.content } else { nil } }
    }

    /// Posts context as `context_message` does: true when it joined at once, false when it waits.
    private func addContext(_ thread: AgentThread, _ text: String, _ type: String) -> Bool {
        if case .appended = thread.post(HostMessage(customType: type, content: text, display: false), deliverAs: .context) { return true }
        return false
    }

    @Test func onAnIdleThreadItJoinsNowIsSavedAndTheNextPromptCarriesIt() async throws {
        let url = try sessionFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let provider = GatedScript([AssistantTurn(text: "ok")])
        let thread = AgentThread(sessionID: "s", session: try SessionStore(url: url, id: "s", workingDirectory: url.deletingLastPathComponent()),
                                 model: "m", provider: provider, tools: [])
        #expect(addContext(thread, "report: tests green", "shepherd-peer-report"))
        #expect(!thread.isRunning, "context starts no turn")
        #expect(provider.requests.isEmpty)
        #expect(try SessionStore.read(at: url).context == [.user("report: tests green")])

        provider.release(1)
        for await _ in thread.send("hello") {}
        #expect(provider.requests.first?.messages == [.user("report: tests green"), .user("hello")])
    }

    @Test func duringARunItJoinsAfterTheToolBatchAndNeverAsksForAnotherTurn() async throws {
        let counter = EchoTool.Counter()
        let provider = GatedScript([AssistantTurn(toolCalls: [toolCall()], finishReason: .toolCalls), AssistantTurn(text: "done")])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [EchoTool(name: "echo", counter: counter)])
        let log = EventLog()
        let run = Task { for await event in thread.send("work") { log.append(event) } }
        #expect(await waitUntil { provider.requests.count == 1 })
        #expect(!addContext(thread, "first report", "r"), "a run is in flight: it waits")
        provider.release(1)
        #expect(await waitUntil { provider.requests.count == 2 })
        // After the tool's result, before the next request.
        let second = provider.requests[1].messages
        #expect(second.last == .user("first report"))
        if case .tool? = second.dropLast().last {} else { Issue.record("the report joins right after the tool's result: \(second)") }
        #expect(!addContext(thread, "second report", "r"))
        provider.release(2)
        await run.value
        // The final answer took no tools, so the second joins as the run ends and asks for nothing.
        #expect(provider.requests.count == 2)
        #expect(thread.messages().last == Message.user("second report"))
        #expect(added(log.events) == ["first report", "second report"])
        #expect(!thread.isRunning)
    }

    @Test func aStoppedRunStillKeepsItsContext() async throws {
        let provider = GatedScript([AssistantTurn(text: "never")])
        let thread = AgentThread(sessionID: "s", model: "m", provider: provider, tools: [])
        let log = EventLog()
        let run = Task { for await event in thread.send("work") { log.append(event) } }
        #expect(await waitUntil { provider.requests.count == 1 })
        #expect(!addContext(thread, "report", "r"))
        thread.abort()
        provider.release(1)
        await run.value
        #expect(added(log.events) == ["report"])
        #expect(thread.messages().last == Message.user("report"))
        #expect(provider.requests.count == 1)
    }
}
