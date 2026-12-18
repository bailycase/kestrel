import Foundation
import Testing
@testable import AgentCore

/// Blocks every response until the test opens the gate, so the test can act on a
/// run that is in flight instead of racing it. Records the requests it received.
final class GatedProvider: ChatProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [ChatRequest] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Set by a `release()` that found nothing waiting: the next request passes
    /// without blocking, once.
    private var open = false

    var received: [ChatRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }

    var requestCount: Int { received.count }

    /// Lets exactly one blocked response through.
    func release() {
        lock.lock()
        if waiters.isEmpty {
            open = true
            lock.unlock()
        } else {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume()
        }
    }

    /// Records the request and numbers it. Called from the response task, so it
    /// keeps the lock out of an async context.
    private func register(_ request: ChatRequest) -> Int {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        return requests.count
    }

    private func waitForRelease() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if open {
                open = false
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let number = self.register(request)
                await self.waitForRelease()
                continuation.yield(.done(turn: AssistantTurn(text: "reply \(number)"), usage: nil))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
                // A run that stopped waiting must not leave its response blocked.
                self.release()
            }
        }
    }
}

/// Collects the events of a stream consumed on another task.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ThreadEvent] = []

    func append(_ event: ThreadEvent) {
        lock.lock()
        items.append(event)
        lock.unlock()
    }

    var events: [ThreadEvent] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }

    func has(_ check: (ThreadEvent) -> Bool) -> Bool {
        events.contains(where: check)
    }
}

struct QueueSteeringTests {
    /// Polls instead of awaiting a signal, because the thing waited on is a queue
    /// inside the thread, not an event it publishes.
    private func waitUntil(
        _ condition: @escaping @Sendable () -> Bool,
        timeout: Duration = .seconds(5)
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func newThread(_ provider: GatedProvider, session: SessionStore? = nil) -> AgentThread {
        AgentThread(sessionID: "s", session: session, model: "m", provider: provider, tools: [])
    }

    private func tempFile() throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("queue-steering-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("session.harness-session")
    }

    @Test func steeredMessageReachesTheNextRequestAndIsRecordedOnce() async throws {
        let url = try tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let provider = GatedProvider()
        let thread = newThread(provider, session: try SessionStore(url: url, id: "s", workingDirectory: url.deletingLastPathComponent()))
        let log = EventLog()
        let run = Task {
            for await event in thread.send("hello") { log.append(event) }
        }

        #expect(await waitUntil { provider.requestCount == 1 })
        #expect(thread.steer("be quick"))
        provider.release()

        #expect(await waitUntil { provider.requestCount == 2 })
        #expect(provider.received[0].messages == [.user("hello")])
        #expect(provider.received[1].messages.contains(.user("be quick")))

        provider.release()
        await run.value

        let history = thread.messages()
        #expect(history == [
            .user("hello"),
            .assistant(AssistantTurn(text: "reply 1")),
            .user("be quick"),
            .assistant(AssistantTurn(text: "reply 2")),
        ])
        #expect(history.filter { $0 == .user("be quick") }.count == 1)
        #expect(thread.queues().steering.isEmpty)
        // The file keeps the steered message where the loop consumed it, not at the end.
        #expect(try SessionStore.read(at: url).context == history)
    }

    @Test func enqueueWhileBusyStartsAFollowUpRunAfterTheFirstSettles() async throws {
        let provider = GatedProvider()
        let thread = newThread(provider)
        let log = EventLog()
        let run = Task {
            for await event in thread.send("hello") { log.append(event) }
        }

        #expect(await waitUntil { provider.requestCount == 1 })
        #expect(thread.enqueue("second"))
        #expect(thread.queues().followUp == ["second"])
        provider.release()

        // The follow-up is the second run's first request, sent after the first run
        // answered without asking for a tool.
        #expect(await waitUntil { provider.requestCount == 2 })
        #expect(provider.received[1].messages.last == .user("second"))
        provider.release()
        await run.value

        let events = log.events
        #expect(events.filter { if case .runStarted = $0 { return true } else { return false } }.count == 2)
        #expect(events.filter { if case .settled = $0 { return true } else { return false } }.count == 1)
        #expect(thread.messages() == [
            .user("hello"),
            .assistant(AssistantTurn(text: "reply 1")),
            .user("second"),
            .assistant(AssistantTurn(text: "reply 2")),
        ])
        #expect(thread.queues().followUp.isEmpty)
    }

    @Test func inputAcceptedAtSettlementRunsBeforeTheStreamEnds() async {
        struct ImmediateProvider: ChatProvider {
            func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
                AsyncThrowingStream { continuation in
                    continuation.yield(.done(turn: AssistantTurn(text: "done"), usage: nil))
                    continuation.finish()
                }
            }
        }

        // Race the stream consumer against settlement. Either acceptance or
        // rejection is valid, but a successful queue operation must do the work.
        for i in 0..<1_000 {
            let thread = AgentThread(sessionID: "handoff", model: "m", provider: ImmediateProvider(), tools: [])
            let stream = thread.send("first")
            let outcome = await Task.detached(priority: .high) {
                var accepted: Bool?
                var finished = 0
                var settled = 0
                for await event in stream {
                    switch event {
                    case .runFinished:
                        finished += 1
                        if accepted == nil {
                            accepted = i.isMultiple(of: 2) ? thread.enqueue("late") : thread.steer("late")
                        }
                    case .settled:
                        settled += 1
                    default:
                        break
                    }
                }
                return (accepted == true, finished, settled)
            }.value
            let (accepted, finished, settled) = outcome
            let pending = thread.queues()
            #expect(pending.steering.isEmpty && pending.followUp.isEmpty)
            #expect(finished == (accepted ? 2 : 1))
            #expect(settled == 1)
            let first = [Message.user("first"), .assistant(AssistantTurn(text: "done"))]
            let followUp: [Message] = [.user("late"), .assistant(AssistantTurn(text: "done"))]
            #expect(thread.messages() == first + (accepted ? followUp : []))
        }
    }

    @Test func clearQueueEmptiesBothQueues() async throws {
        let provider = GatedProvider()
        let thread = newThread(provider)
        let run = Task {
            for await _ in thread.send("hello") {}
        }

        #expect(await waitUntil { provider.requestCount == 1 })
        #expect(thread.steer("steer me"))
        #expect(thread.enqueue("later"))
        #expect(thread.queues().steering == ["steer me"])
        #expect(thread.queues().followUp == ["later"])

        thread.clearQueue()
        #expect(thread.queues().steering.isEmpty)
        #expect(thread.queues().followUp.isEmpty)

        provider.release()
        await run.value
        // Nothing was waiting by the time the run drained: no second request, no
        // follow-up run.
        #expect(provider.requestCount == 1)
        #expect(thread.messages() == [
            .user("hello"),
            .assistant(AssistantTurn(text: "reply 1")),
        ])
    }

    @Test func steerAndEnqueueOnAnIdleThreadReturnFalse() {
        let thread = newThread(GatedProvider())
        #expect(!thread.steer("nowhere to go"))
        #expect(!thread.enqueue("nothing running"))
        #expect(thread.queues().steering.isEmpty)
        #expect(thread.queues().followUp.isEmpty)
        #expect(thread.messages().isEmpty)
    }

    @Test func queueChangedReportsWhatIsWaiting() async throws {
        let provider = GatedProvider()
        let thread = newThread(provider)
        let log = EventLog()
        let run = Task {
            for await event in thread.send("hello") { log.append(event) }
        }

        #expect(await waitUntil { provider.requestCount == 1 })

        #expect(thread.steer("one"))
        #expect(await waitUntil {
            log.has {
                if case .queueChanged(let steering, let followUp) = $0 {
                    return steering == ["one"] && followUp.isEmpty
                }
                return false
            }
        })

        #expect(thread.enqueue("two"))
        #expect(await waitUntil {
            log.has {
                if case .queueChanged(let steering, let followUp) = $0 {
                    return steering == ["one"] && followUp == ["two"]
                }
                return false
            }
        })

        thread.clearQueue()
        #expect(await waitUntil {
            log.has {
                if case .queueChanged(let steering, let followUp) = $0 {
                    return steering.isEmpty && followUp.isEmpty
                }
                return false
            }
        })

        provider.release()
        await run.value
        #expect(provider.requestCount == 1)
    }
}
