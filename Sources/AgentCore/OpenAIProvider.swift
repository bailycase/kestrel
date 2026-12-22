import Foundation

/// Assembles OpenAI-style streaming chunks into one assistant turn.
///
/// Kept separate from the network code so the wire format can be tested from
/// fixtures: tool calls arrive split across chunks, keyed by `index`, with the
/// id and name sent once and `function.arguments` concatenated as string
/// fragments.
struct StreamAssembler {
    private struct PartialCall {
        var id: String = ""
        var name: String = ""
        var arguments: String = ""
    }

    private var text = ""
    private var reasoning = ""
    private var calls: [Int: PartialCall] = [:]
    private var finishReason: FinishReason?
    private var usage: Usage?
    private(set) var sawTerminalPayload = false
    private var sawError: String?
    var hasContent: Bool { !text.isEmpty || !reasoning.isEmpty || !calls.isEmpty }
    var hasFinishMarker: Bool { finishReason != nil }
    private let streamsProgress: Bool

    init(streamsProgress: Bool = true) {
        self.streamsProgress = streamsProgress
    }

    struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
                let reasoning_content: String?
                let tool_calls: [ToolCallDelta]?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        struct ToolCallDelta: Decodable {
            struct Function: Decodable {
                let name: String?
                let arguments: String?
            }
            let index: Int?
            let id: String?
            let function: Function?
        }
        struct ErrorBody: Decodable {
            let message: String?
        }
        let choices: [Choice]?
        let usage: UsageBody?
        let error: ErrorBody?
    }

    struct UsageBody: Decodable {
        struct Details: Decodable {
            let cached_tokens: Int?
        }
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let prompt_cache_hit_tokens: Int?
        let prompt_tokens_details: Details?
    }

    mutating func consume(line: String) throws -> [ProviderEvent] {
        if line.hasPrefix("data: {"), line.utf8.last == 125 {
            // A JSON object without surrounding whitespace needs no trimmed String.
            return try consumeJSON(Data(line.utf8.dropFirst(6)), preview: String(line.dropFirst(6).prefix(200)))
        }
        guard line.hasPrefix("data:") else { return [] }
        return try consume(payload: line.dropFirst(5).trimmingCharacters(in: .whitespaces))
    }

    /// Feeds one `data:` payload. Returns the deltas to publish.
    mutating func consume(payload: String) throws -> [ProviderEvent] {
        if payload == "[DONE]" {
            sawTerminalPayload = true
            return []
        }
        if payload.isEmpty || payload.hasPrefix(":") { return [] }
        return try consumeJSON(Data(payload.utf8), preview: String(payload.prefix(200)))
    }

    private mutating func consumeJSON(_ data: Data, preview: @autoclosure () -> String) throws -> [ProviderEvent] {
        let chunk: Chunk
        do {
            chunk = try JSONDecoder().decode(Chunk.self, from: data)
        } catch {
            throw ProviderError.stream("unreadable chunk: \(preview())")
        }

        if let message = chunk.error?.message {
            sawError = message
            throw ProviderError.stream(message)
        }

        if let body = chunk.usage {
            let cached = body.prompt_cache_hit_tokens ?? body.prompt_tokens_details?.cached_tokens ?? 0
            if let input = body.prompt_tokens, let output = body.completion_tokens,
               input >= 0, output >= 0, cached >= 0, cached <= input {
                usage = Usage(inputTokens: input, outputTokens: output, cacheHitTokens: cached)
            } else {
                usage = nil
            }
        }

        var events: [ProviderEvent] = []
        for choice in chunk.choices ?? [] {
            if let reason = choice.finish_reason {
                let finish = FinishReason(wire: reason)
                // A sentinel ends the stream; it does not turn an unfamiliar
                // termination status into permission to run buffered tools.
                guard finish != .unknown else {
                    let message = "unrecognized finish reason: \(String(reason.prefix(120)).debugDescription)"
                    sawError = message
                    throw ProviderError.stream(message)
                }
                finishReason = finish
            }
            if let content = choice.delta?.content, !content.isEmpty {
                text += content
                events.append(.textDelta(content))
            }
            if let thinking = choice.delta?.reasoning_content, !thinking.isEmpty {
                reasoning += thinking
                if streamsProgress { events.append(.reasoningDelta(thinking)) }
            }
            for delta in choice.delta?.tool_calls ?? [] {
                let index = delta.index ?? 0
                let isNew = calls[index] == nil
                if isNew { calls[index] = PartialCall() }
                if let id = delta.id, !id.isEmpty { calls[index]?.id = id }
                if let name = delta.function?.name, !name.isEmpty { calls[index]?.name = name }
                if streamsProgress, isNew, let call = calls[index] {
                    events.append(.toolCallStarted(index: index, id: call.id, name: call.name))
                }
                if let fragment = delta.function?.arguments, !fragment.isEmpty {
                    // Append in place rather than copying the growing argument string on each chunk.
                    calls[index]?.arguments += fragment
                    if streamsProgress { events.append(.toolCallDelta(index: index, fragment: fragment)) }
                }
            }
        }
        return events
    }

    /// A broken HTTP body can still contain an explicit finish reason. Keep that
    /// turn but don't report potentially interim usage as final.
    mutating func finishAfterDisconnect() throws -> [ProviderEvent] {
        guard let finishReason, finishReason != .unknown else {
            throw ProviderError.transport("connection lost before the response completed")
        }
        usage = nil
        return try finish()
    }

    /// The finished calls and the turn. Throws when the stream stopped without a
    /// complete response.
    mutating func finish() throws -> [ProviderEvent] {
        if let error = sawError {
            throw ProviderError.stream(error)
        }
        guard let finishReason else {
            throw ProviderError.stream("connection ended before the response completed")
        }

        var events: [ProviderEvent] = []
        var toolCalls: [ToolCall] = []
        // A provider can reuse an id across calls. Two tool results for one id
        // is a history the next request rejects, so later duplicates get a
        // suffix; the model's own order and arguments stay as they were.
        var usedIDs: Set<String> = []
        var nextSuffix: [String: Int] = [:]
        for index in calls.keys.sorted() {
            guard let call = calls[index] else { continue }
            var id = call.id.isEmpty ? "call_\(index)" : call.id
            if !usedIDs.insert(id).inserted {
                let base = id
                // Occupied IDs never become free during this pass. Resume from
                // the next suffix, but still skip IDs supplied by the provider.
                var suffix = nextSuffix[base] ?? 2
                repeat {
                    id = "\(base)_\(suffix)"
                    suffix += 1
                } while !usedIDs.insert(id).inserted
                nextSuffix[base] = suffix
            }
            let built = ToolCall(id: id, name: call.name, arguments: call.arguments)
            toolCalls.append(built)
            if streamsProgress { events.append(.toolCallFinished(index: index, call: built)) }
        }
        let turn = AssistantTurn(
            text: text,
            reasoning: reasoning.isEmpty ? nil : reasoning,
            toolCalls: toolCalls,
            finishReason: finishReason
        )
        events.append(.done(turn: turn, usage: usage))
        return events
    }
}

public struct OpenAIProvider: ChatProvider {
    public var baseURL: URL
    public var apiKey: String
    private let session: @Sendable () -> URLSession
    /// Toggle intermediate reasoning and tool events, not text or the finished turn.
    package var streamsProgress = true

    package struct RequestTiming: Sendable {
        package enum Outcome: String, Sendable { case finished, failed, cancelled }
        package let purpose: ChatRequest.Purpose?
        package let outcome: Outcome
        package let elapsed: Duration
        package let bodyReady: Duration?
        package let bodyBytes: Int?
        package let headers: Duration?
        package let firstContent: Duration?
        package let finishMarker: Duration?
    }
    package var recordRequestTiming: (@Sendable (RequestTiming) -> Void)?

    private static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.default
        // Don't send streamed completions through the on-disk HTTP cache.
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    public init(baseURL: URL = URL(string: "https://api.deepseek.com")!, apiKey: String) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = { Self.streamingSession }
    }

    public init(
        baseURL: URL = URL(string: "https://api.deepseek.com")!,
        apiKey: String,
        session: URLSession
    ) {
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = { session }
    }

    var googleToken: (@Sendable (String?) async throws -> String)?
    /// Set only for OpenAI's own API, which takes `service_tier`.
    package var speed: ServiceTierSetting?
    /// One conversation's `prompt_cache_key`. Sent only to OpenAI's own API, as pi does: other
    /// compatible services may reject an unknown field, and cache by prefix on their own.
    package var promptCacheKey: String?
    package var promptCacheRetention = PromptCacheRetention.configured

    package init(baseURL: URL, apiKey: String, providerID: String?) {
        #if os(macOS)
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.session = { ChatGPTHTTP.session }
        #else
        self.init(baseURL: baseURL, apiKey: apiKey)
        #endif
        promptCacheKey = UUID().uuidString.lowercased()
        #if os(macOS)
        if providerID == "gemini" {
            googleToken = { try await GoogleAccount.shared.accessToken(rejecting: $0) }
        }
        #endif
    }

    var chatCompletionsURL: URL {
        var base = baseURL.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + "/chat/completions") ?? baseURL
    }

    func forAppendOnlyRun(reusing previous: (any ChatProvider)?) -> any ChatProvider {
        RunStream(provider: self, history: (previous as? RunStream)?.history ?? EncodedHistory())
    }

    private struct RunStream: ChatProvider {
        let provider: OpenAIProvider
        let history: EncodedHistory
        let scope = UUID()

        func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
            provider.stream(request, history: history, scope: scope)
        }
    }

    public func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        stream(request, history: nil, scope: nil)
    }

    private func stream(_ request: ChatRequest, history: EncodedHistory?, scope: UUID?) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let clock = ContinuousClock()
                let start = recordRequestTiming == nil ? nil : clock.now
                var bodyReady: Duration?
                var bodyBytes: Int?
                var headers: Duration?
                var firstContent: Duration?
                var finishMarker: Duration?
                func report(_ outcome: RequestTiming.Outcome) {
                    guard let start, let recordRequestTiming else { return }
                    recordRequestTiming(.init(purpose: request.purpose, outcome: outcome, elapsed: clock.now - start,
                                              bodyReady: bodyReady, bodyBytes: bodyBytes,
                                              headers: headers, firstContent: firstContent, finishMarker: finishMarker))
                }
                do {
                    try Task.checkCancellation()
                    guard googleToken != nil || !apiKey.isEmpty else {
                        throw ProviderError.unauthorized(status: 401, body: "No API key configured for this provider")
                    }
                    var urlRequest = try makeURLRequest(request, history: history, scope: scope)
                    var firstToken: String?
                    if let googleToken {
                        guard urlRequest.url?.host == "aiplatform.googleapis.com", urlRequest.url?.scheme == "https", urlRequest.url?.port == nil else {
                            throw ProviderError.stream("Invalid Google Cloud endpoint")
                        }
                        let token = try await googleToken(nil)
                        firstToken = token
                        try Task.checkCancellation()
                        urlRequest.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
                    }
                    if let start {
                        bodyReady = clock.now - start
                        bodyBytes = urlRequest.httpBody?.count
                    }
                    let (bytes, response): (URLSession.AsyncBytes, URLResponse)
                    do {
                        let session = self.session()
                        let first = try await session.bytes(for: urlRequest)
                        if let googleToken, let firstToken, (first.1 as? HTTPURLResponse)?.statusCode == 401 {
                            first.0.task.cancel()
                            try Task.checkCancellation()
                            let fresh = try await googleToken(firstToken)
                            guard !fresh.isEmpty, fresh != firstToken else {
                                throw ProviderError.unauthorized(status: 401, body: "Run kestrel login gemini")
                            }
                            try Task.checkCancellation()
                            urlRequest.setValue("Bearer " + fresh, forHTTPHeaderField: "Authorization")
                            (bytes, response) = try await session.bytes(for: urlRequest)
                        } else {
                            (bytes, response) = first
                        }
                    } catch let error as URLError where error.code == .cancelled {
                        throw CancellationError()
                    } catch {
                        throw ProviderError.transport(error.localizedDescription)
                    }

                    if let start { headers = clock.now - start }
                    defer { bytes.task.cancel() }
                    guard let http = response as? HTTPURLResponse else {
                        throw ProviderError.stream("no HTTP response")
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        // The status is already known. A short, incomplete body must not
                        // hold the error until the full request timeout.
                        let receivedHeadersAt = clock.now
                        let bodyTask = bytes.task
                        let limit = Task {
                            do { try await Task.sleep(for: .seconds(1)) }
                            catch { return }
                            bodyTask.cancel()
                        }
                        defer { limit.cancel() }
                        var preview: [UInt8] = []
                        do {
                            for try await byte in bytes {
                                preview.append(byte)
                                if preview.count == 4096 { break }
                            }
                        } catch {
                            // The body is diagnostic only. Keep the status and any bytes received.
                        }
                        try Task.checkCancellation()
                        let retryAfter = http.statusCode == 429
                            ? http.value(forHTTPHeaderField: "Retry-After").flatMap {
                                Self.rateLimitDelay($0, elapsedSinceHeaders: clock.now - receivedHeadersAt)
                            } : nil
                        throw ProviderError.http(
                            status: http.statusCode,
                            body: String(decoding: preview, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
                            retryAfter: retryAfter
                        )
                    }

                    var assembler = StreamAssembler(streamsProgress: streamsProgress)
                    let finished: [ProviderEvent]
                    do {
                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            let events = try assembler.consume(line: line)
                            if let start {
                                if firstContent == nil, assembler.hasContent { firstContent = clock.now - start }
                                if finishMarker == nil, assembler.hasFinishMarker { finishMarker = clock.now - start }
                            }
                            for event in events { continuation.yield(event) }
                            if assembler.sawTerminalPayload { break }
                        }
                        finished = try assembler.finish()
                    } catch let error as URLError where error.code == .networkConnectionLost || error.code == .timedOut {
                        finished = try assembler.finishAfterDisconnect()
                    }

                    try Task.checkCancellation()
                    // A consumer can stop reading as soon as the terminal event arrives.
                    report(.finished)
                    for event in finished {
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    report(.cancelled)
                    continuation.finish(throwing: CancellationError())
                } catch {
                    report(.failed)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func rateLimitDelay(_ header: String, elapsedSinceHeaders: Duration) -> Double? {
        let value = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(value) {
            guard let seconds = ProviderError.validRetryAfter(seconds) else { return nil }
            // The response was already received while we collected its diagnostic body.
            let elapsed = elapsedSinceHeaders.components
            return max(0, seconds - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
        }

        // An absolute HTTP date already accounts for the time spent reading the body.
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return date.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }

    // MARK: - Wire encoding

    func makeURLRequest(_ request: ChatRequest) throws -> URLRequest {
        try makeURLRequest(request, history: nil, scope: nil)
    }

    private func makeURLRequest(_ request: ChatRequest, history: EncodedHistory?, scope: UUID?) throws -> URLRequest {
        var request = request
        request.serviceTier = speed?.wireValue
        if baseURL.scheme == "https", baseURL.host?.lowercased() == "api.openai.com", promptCacheRetention != .none {
            request.promptCacheKey = PromptCacheRetention.key(promptCacheKey)
            request.promptCacheRetention = promptCacheRetention == .long ? "24h" : nil
        }
        var urlRequest = URLRequest(url: chatCompletionsURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 180
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if baseURL.absoluteString == ProviderRoute.goBase {
            guard let conversation = PromptCacheRetention.headerValue(promptCacheKey), !conversation.isEmpty else {
                throw ProviderRoute.Invalid("OpenCode Go needs a valid conversation ID")
            }
            urlRequest.setValue("Kestrel/1", forHTTPHeaderField: "User-Agent")
            urlRequest.setValue(conversation, forHTTPHeaderField: "x-opencode-session")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        do {
            urlRequest.httpBody = try history?.encode(request, scope: scope, with: encoder) ?? encoder.encode(RequestBody(request: request))
        } catch {
            throw ProviderError.stream("request body is not valid JSON")
        }
        return urlRequest
    }

    /// Lives only for one append-only stretch. The complete request is still sent
    /// on every attempt; only local serialization of its unchanged prefix is reused.
    private final class EncodedHistory: @unchecked Sendable {
        private static let minimumBytes = 4 * 1024
        private static let firstRequestMinimumBytes = 32 * 1024
        private static let maximumBytes = 2 * 1024 * 1024
        private static let opening = Data(#"{"messages":["#.utf8)
        private struct Entry {
            let body: Data
            let messageCount: Int
            let insertion: Int
            let scope: UUID?
            let systemPrompt: String?
            /// The speed is in the envelope, so a change mid-run must not reuse the old one.
            let serviceTier: String?
            let promptCacheKey: String?
        }
        private let lock = NSLock()
        private var entry: Entry?
        private var encodedFirst = false

        func encode(_ request: ChatRequest, scope: UUID?, with encoder: JSONEncoder) throws -> Data {
            try lock.withLock {
                if let old = entry, request.messages.count >= old.messageCount, old.serviceTier == request.serviceTier,
                   old.promptCacheKey == request.promptCacheKey,
                   old.scope == scope || matchesEnvelope(request, entry: old, with: encoder) {
                    if request.messages.count == old.messageCount { return old.body }
                    let extra = try encoder.encode(WireMessages(messages: request.messages.dropFirst(old.messageCount)))
                    let bodySize = old.body.count + extra.count - 1 // replace the two array brackets with one comma
                    if bodySize <= Self.maximumBytes {
                        var body = Data(capacity: bodySize)
                        body.append(old.body[..<old.insertion])
                        body.append(44) // comma after the old last message
                        body.append(extra.dropFirst().dropLast())
                        let insertion = body.count
                        body.append(old.body[old.insertion...])
                        entry = Entry(body: body, messageCount: request.messages.count, insertion: insertion,
                                      scope: scope, systemPrompt: request.systemPrompt, serviceTier: request.serviceTier,
                                      promptCacheKey: request.promptCacheKey)
                        return body
                    }
                }

                entry = nil
                let body = try encoder.encode(RequestBody(request: request))
                // A short one-shot request may never need its prefix again.
                let minimumBytes = encodedFirst ? Self.minimumBytes : Self.firstRequestMinimumBytes
                encodedFirst = true
                guard (minimumBytes...Self.maximumBytes).contains(body.count), !request.messages.isEmpty,
                      body.starts(with: Self.opening) else { return body }
                // An empty array gives us the exact closing bracket and envelope.
                // No scan through user text or assumptions about escaped contents.
                guard let tail = encodeEnvelope(request, with: encoder) else { return body }
                if tail.first == 93, body.suffix(tail.count) == tail {
                    entry = Entry(body: body, messageCount: request.messages.count, insertion: body.count - tail.count,
                                  scope: scope, systemPrompt: request.systemPrompt, serviceTier: request.serviceTier,
                                  promptCacheKey: request.promptCacheKey)
                }
                return body
            }
        }

        private func encodeEnvelope(_ request: ChatRequest, with encoder: JSONEncoder) -> Data? {
            var empty = request
            empty.systemPrompt = nil
            empty.messages = []
            return (try? encoder.encode(RequestBody(request: empty)))?.dropFirst(Self.opening.count)
        }

        // Tool definitions may be computed anew by a host on each run. Compare
        // actual bytes, not Swift String equality (which normalizes Unicode).
        private func matchesEnvelope(_ request: ChatRequest, entry: Entry, with encoder: JSONEncoder) -> Bool {
            guard (request.systemPrompt ?? "").utf8.elementsEqual((entry.systemPrompt ?? "").utf8),
                  let tail = encodeEnvelope(request, with: encoder) else { return false }
            return entry.body[entry.insertion...] == tail
        }
    }

    private struct WireMessages: Encodable {
        let messages: ArraySlice<Message>
        func encode(to encoder: any Encoder) throws {
            var wire = encoder.unkeyedContainer()
            for message in Array(messages).carryingToolImagesAsUserMessages() { try wire.encode(WireMessage(message: message)) }
        }
    }

    private struct RequestBody: Encodable {
        let request: ChatRequest
        enum Key: String, CodingKey {
            case model, messages, stream, stream_options, tools, thinking, reasoning_effort, service_tier
            case prompt_cache_key, prompt_cache_retention
        }
        struct Tool: Encodable {
            let type = "function"
            let function: Definition
            struct Definition: Encodable {
                let name: String
                let description: String
                let parameters: JSONValue
            }
        }
        func encode(to encoder: any Encoder) throws {
            var wire = encoder.container(keyedBy: Key.self)
            try wire.encode(request.model, forKey: .model)
            try wire.encode(true, forKey: .stream)
            try wire.encode(["include_usage": true], forKey: .stream_options)
            try wire.encodeIfPresent(request.serviceTier, forKey: .service_tier)
            try wire.encodeIfPresent(request.promptCacheKey, forKey: .prompt_cache_key)
            try wire.encodeIfPresent(request.promptCacheRetention, forKey: .prompt_cache_retention)
            var messages = wire.nestedUnkeyedContainer(forKey: .messages)
            if let system = request.systemPrompt, !system.isEmpty {
                try messages.encode(["role": "system", "content": system])
            }
            for message in request.messages.carryingToolImagesAsUserMessages() { try messages.encode(WireMessage(message: message)) }
            if !request.tools.isEmpty {
                let tools = request.tools.map {
                    Tool(function: .init(name: $0.name, description: $0.description, parameters: $0.parameters))
                }
                try wire.encode(tools, forKey: .tools)
            }
            if let level = request.thinkingLevel?.trimmingCharacters(in: .whitespaces).lowercased(), !level.isEmpty {
                try wire.encode(["type": level == "off" ? "disabled" : "enabled"], forKey: .thinking)
                if level != "off", ModelCatalog.thinkingLevels(for: request.model).contains(level) {
                    try wire.encode(level, forKey: .reasoning_effort)
                }
            }
        }
    }

    private struct WireMessage: Encodable {
        let message: Message
        enum Key: String, CodingKey { case role, content, tool_calls, reasoning_content, tool_call_id }
        struct Call: Encodable {
            let id: String
            let type = "function"
            let function: Function
            struct Function: Encodable { let name: String; let arguments: String }
        }
        func encode(to encoder: any Encoder) throws {
            var wire = encoder.container(keyedBy: Key.self)
            switch message {
            case .user(let text):
                try wire.encode("user", forKey: .role)
                try wire.encode(text, forKey: .content)
            case .userImages(let text, let images):
                try wire.encode("user", forKey: .role)
                if images.isEmpty {
                    try wire.encode(text, forKey: .content)
                } else {
                    var parts = wire.nestedUnkeyedContainer(forKey: .content)
                    if !text.isEmpty { try parts.encode(["type": "text", "text": text]) }
                    for image in images {
                        let part: JSONValue = [
                            "type": .string("image_url"),
                            "image_url": ["url": .string("data:\(image.mimeType);base64,\(image.data)")],
                        ]
                        try parts.encode(part)
                    }
                }
            case .assistant(let turn):
                try wire.encode("assistant", forKey: .role)
                if !turn.text.isEmpty { try wire.encode(turn.text, forKey: .content) }
                if !turn.toolCalls.isEmpty {
                    let calls = turn.toolCalls.map {
                        Call(id: $0.id, function: .init(name: $0.name, arguments: $0.arguments))
                    }
                    try wire.encode(calls, forKey: .tool_calls)
                    // DeepSeek requires reasoning on replayed tool turns, not plain chat turns.
                    if let reasoning = turn.reasoning, !reasoning.isEmpty {
                        try wire.encode(reasoning, forKey: .reasoning_content)
                    }
                }
            case .tool(let result):
                try wire.encode("tool", forKey: .role)
                try wire.encode(result.callID, forKey: .tool_call_id)
                try wire.encode(result.content, forKey: .content)
            }
        }
    }
}

extension OpenAIProvider: RunScopedChatProvider {}
