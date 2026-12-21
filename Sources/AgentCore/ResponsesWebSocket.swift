#if os(macOS)
import Foundation

protocol ResponsesSocket: Sendable {
    var isOpen: Bool { get }
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close()
}

extension ResponsesSocket {
    var isOpen: Bool { true }
}

private struct PlanSocket: ResponsesSocket {
    let task: URLSessionWebSocketTask
    // Retire before the documented 60-minute connection lifetime.
    private let expires = ContinuousClock.now + .seconds(55 * 60)
    var isOpen: Bool { task.state == .running && task.closeCode == .invalid && .now < expires }

    static func open(_ request: URLRequest) async throws -> any ResponsesSocket {
        // Use the same ephemeral, no-redirect delegate as the HTTPS plan route.
        let task = ChatGPTHTTP.session.webSocketTask(with: request)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
        // resume() starts negotiation, it does NOT confirm an upgrade. Only a
        // control frame is safe to send while deciding whether to use HTTP.
        let (pong, signal) = AsyncStream<Bool>.makeStream()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            signal.finish()
        }
        defer { timeout.cancel() }
        task.sendPing { error in
            signal.yield(error == nil)
            signal.finish()
        }
        var iterator = pong.makeAsyncIterator()
        guard await iterator.next() == true, task.state == .running, !Task.isCancelled else {
            task.cancel()
            throw URLError(.cannotConnectToHost)
        }
        return PlanSocket(task: task)
    }

    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data):
            if let text = String(data: data, encoding: .utf8) { return text }
            fallthrough
        @unknown default: throw URLError(.cannotDecodeContentData)
        }
    }
    func close() { task.cancel() }
}

/// One implicit Responses lane per provider/conversation. No response IDs or
/// server-side history are needed, even after reconnects or credential rotation.
actor ResponsesWebSocket {
    typealias Connect = @Sendable (URLRequest) async throws -> any ResponsesSocket
    private let connect: Connect
    private var socket: (any ResponsesSocket)?
    private var authorization: String?
    private var retryAfter = ContinuousClock.now
    private var idle: Task<Void, Never>?
    private var lastActivity = ContinuousClock.now
    private var busy = false
    private var queue: [(UUID, CheckedContinuation<Bool, Never>)] = []

    init(connect: @escaping Connect = PlanSocket.open) { self.connect = connect }

    deinit {
        idle?.cancel()
        socket?.close()
    }

    // Actors are reentrant across await. Hold the lane through token lookup,
    // send, terminal event, and any pre-send HTTP fallback. Skip cancelled waiters.
    func withTurn(_ perform: @Sendable () async -> Void) async {
        if busy {
            let id = UUID()
            let acquired = await withTaskCancellationHandler {
                await withCheckedContinuation { queue.append((id, $0)) }
            } onCancel: { Task { await self.cancelWaiter(id) } }
            guard acquired else { return }
        }
        busy = true
        await perform()
        if queue.isEmpty { busy = false }
        else { queue.removeFirst().1.resume(returning: true) }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = queue.firstIndex(where: { $0.0 == id }) {
            queue.remove(at: index).1.resume(returning: false)
        }
    }

    private func disconnect() {
        idle?.cancel()
        idle = nil
        socket?.close()
        socket = nil
        authorization = nil
    }

    // URLSession's upgrade timeout doesn't bound waits for subsequent frames.
    // One timer per turn, not one per streamed token.
    private func watch(inactivity: Duration) {
        idle?.cancel()
        lastActivity = .now
        idle = Task { [weak self] in
            while let deadline = await self?.checkActivity(inactivity) {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
        }
    }

    private func checkActivity(_ inactivity: Duration) -> ContinuousClock.Instant? {
        guard !Task.isCancelled else { return nil }
        let deadline = lastActivity + inactivity
        if deadline > .now { return deadline }
        disconnect()
        return nil
    }

    // https://developers.openai.com/api/docs/guides/websocket-mode/
    // The create event is flat; stream and background are HTTP-only fields.
    static func frame(_ data: Data) throws -> String {
        guard var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderError.stream("invalid Responses request")
        }
        fields["type"] = "response.create"
        fields["stream"] = nil
        fields["background"] = nil
        let encoded = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: encoded, as: UTF8.self)
    }

    /// False means no inference frame was attempted. Never fall back on a
    /// failed send, missing completion, cancellation, or an in-band API error.
    func exchange(_ http: URLRequest, body: Data, scripts: Set<String>,
                  output: AsyncThrowingStream<ProviderEvent, Error>.Continuation) async throws -> Bool {
        guard http.url?.absoluteString == "https://api.openai.com/v1/responses",
              let bearer = http.value(forHTTPHeaderField: "Authorization"),
              ContinuousClock.now >= retryAfter else { return false }
        let frame = try Self.frame(body)
        try Task.checkCancellation()
        idle?.cancel()
        if authorization != bearer || socket?.isOpen == false { disconnect() }
        if socket == nil {
            var upgrade = URLRequest(url: URL(string: "wss://api.openai.com/v1/responses")!)
            for header in ["Authorization", "session-id", "x-client-request-id"] {
                upgrade.setValue(http.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
            }
            do {
                socket = try await connect(upgrade)
                authorization = bearer
            } catch {
                try Task.checkCancellation()
                retryAfter = .now + .seconds(300)
                return false
            }
        }
        guard let socket else { return false }
        do {
            watch(inactivity: .seconds(180))
            let terminal = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await socket.send(frame)
                var reader = ResponsesStream(scriptNames: scripts)
                while true {
                    let text = try await socket.receive()
                    try Task.checkCancellation()
                    lastActivity = .now
                    let events = try reader.consume("data:" + text)
                    if reader.completed { return events }
                    for event in events { output.yield(event) }
                }
            } onCancel: { socket.close() }
            // Consumers can stop as soon as .done is yielded. Disarm active
            // cancellation before publishing it so they don't kill a good lane.
            watch(inactivity: .seconds(45))
            for event in terminal { output.yield(event) }
            return true
        } catch {
            disconnect()
            try Task.checkCancellation()
            // An upgrade alone does not guarantee protocol support. Use HTTP
            // for future turns temporarily, never as a retry of this one.
            retryAfter = .now + .seconds(300)
            if let error = error as? ProviderError {
                switch error {
                case .stream(let message): throw UncertainDelivery(description: message)
                default: throw error
                }
            }
            throw UncertainDelivery(description: "OpenAI WebSocket interrupted; request may have been received")
        }
    }
}
#endif
