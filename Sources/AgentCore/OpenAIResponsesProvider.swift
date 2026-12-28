#if os(macOS)
import Foundation

/// Full-history Responses transport for the documented ChatGPT plan route.
/// Kestrel owns the conversation, the call results, and the local tools.
package struct OpenAIResponsesProvider: RunScopedChatProvider {
    private var history: EncodedInput?

    func forAppendOnlyRun(reusing previous: (any ChatProvider)?) -> any ChatProvider {
        var scoped = self
        scoped.history = (previous as? Self)?.history ?? EncodedInput()
        return scoped
    }
    private let accessToken: @Sendable () async throws -> String
    private let session: URLSession?
    private let webSocket: ResponsesWebSocket?
    private static let endpoint = URL(string: "https://api.openai.com/v1/responses")!
    static let toolNamespace = "workspace"

    private let speed: ServiceTierSetting
    /// One conversation's `prompt_cache_key`, also sent as its session headers, as pi does. It routes
    /// each turn to the server that holds the previous turn's prefix; without it the plan route
    /// reported no cached tokens at all.
    private let promptCacheKey: String?

    /// Astra's published Responses values: https://developers.openai.com/api/docs/models/gpt-6.3-astra.
    /// Other models keep the generic mapping below.
    package static func supportedThinkingLevels(for model: String) -> [String]? {
        model == "gpt-6.3-astra" ? ["low", "medium", "high", "xhigh", "max"] : nil
    }

    package init(account: ChatGPTAccount = ChatGPTAccount(), fast: Bool = false) {
        self.init(account: account, speed: ServiceTierSetting(fast: fast))
    }

    /// `conversation` is the session ID. Without one, this provider's requests share a fresh key.
    package init(account: ChatGPTAccount, speed: ServiceTierSetting, conversation: String? = nil,
                 retention: PromptCacheRetention = .configured) {
        self.init(accessToken: { try await account.accessToken() }, session: nil, speed: speed,
                  conversation: conversation ?? UUID().uuidString.lowercased(), retention: retention,
                  webSocket: ResponsesWebSocket())
    }

    init(accessToken: @escaping @Sendable () async throws -> String, session: URLSession, fast: Bool = false,
         conversation: String? = nil) {
        self.init(accessToken: accessToken, session: session, speed: ServiceTierSetting(fast: fast),
                  conversation: conversation)
    }

    init(accessToken: @escaping @Sendable () async throws -> String, session: URLSession?, speed: ServiceTierSetting,
         conversation: String? = nil, retention: PromptCacheRetention = .short,
         webSocket: ResponsesWebSocket? = nil) {
        self.webSocket = webSocket
        self.speed = speed
        self.accessToken = accessToken
        self.session = session
        // The plan route rejects `prompt_cache_retention`, so `long` sends the same key as `short`.
        promptCacheKey = retention == .none ? nil : PromptCacheRetention.key(conversation)
    }

    private static func input(_ messages: ArraySlice<Message>, system: String?, scriptCalls: inout Set<String>) -> [JSONValue] {
        var items: [JSONValue] = []
        // A leading developer item, not `instructions`: the server places instructions after the
        // input, so they would end the cached prefix instead of starting it. Pi does the same.
        if let system, !system.isEmpty {
            items.append(["role": .string("developer"), "content": .string(system)])
        }
        for message in messages {
            switch message {
            case .user(let text):
                items.append(["role": .string("user"), "content": .string(text)])
            case .userImages(let text, let images):
                var content: [JSONValue] = text.isEmpty ? [] : [["type": .string("input_text"), "text": .string(text)]]
                content += images.map { ["type": .string("input_image"),
                                         "image_url": .string("data:\($0.mimeType);base64,\($0.data)")] }
                items.append(["role": .string("user"), "content": .array(content)])
            case .assistant(let turn):
                if let output = turn.responsesOutput {
                    items += output
                    // A journal may contain both legacy JSON and native text calls.
                    for item in output where item["type"] == .string("custom_tool_call") {
                        if let id = item["call_id"]?.stringValue { scriptCalls.insert(id) }
                    }
                } else {
                    // Histories from the Chat Completions transport are still usable.
                    if !turn.text.isEmpty {
                        items.append(["role": .string("assistant"), "content": .string(turn.text)])
                    }
                    items += turn.toolCalls.map { ["type": .string("function_call"), "call_id": .string($0.id),
                                                    "name": .string($0.name), "arguments": .string($0.arguments)] }
                }
            case .tool(let result):
                let type = scriptCalls.remove(result.callID) != nil ? "custom_tool_call_output" : "function_call_output"
                var output: JSONValue = .string(result.content)
                if let images = result.images {
                    output = .array([["type": .string("input_text"), "text": .string(result.content)]] + images.map {
                        ["type": .string("input_image"), "image_url": .string("data:\($0.mimeType);base64,\($0.data)")]
                    })
                }
                items.append(["type": .string(type), "call_id": .string(result.callID), "output": output])
            }
        }
        return items
    }

    func requestBody(_ request: ChatRequest, socket: Bool = false) throws -> Data {
        var body: [String: JSONValue] = ["model": .string(request.model), "input": .array([]),
                                         "store": .bool(false)]
        if socket { body["type"] = .string("response.create") }
        else { body["stream"] = .bool(true) }
        if let tier = speed.wireValue { body["service_tier"] = .string(tier) }
        if let promptCacheKey { body["prompt_cache_key"] = .string(promptCacheKey) }
        if !request.tools.isEmpty {
            let functions: [JSONValue] = request.tools.map {
                if $0.acceptsRawScript {
                    return ["type": .string("custom"), "name": .string($0.name), "description": .string($0.description),
                            "format": ["type": .string("text")]]
                }
                return ["type": .string("function"), "name": .string($0.name), "description": .string($0.description),
                 "parameters": $0.parameters, "strict": .bool(false)]
            }
            body["tools"] = [["type": .string("namespace"), "name": .string(Self.toolNamespace),
                               "description": .string("Kestrel's local coding tools"), "tools": .array(functions)]]
        }
        // RPC and CLI levels are free-form. Leave unknown or model-unsupported values to the provider default.
        if let level = request.thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            let effort: String?
            if let supported = Self.supportedThinkingLevels(for: request.model) {
                effort = supported.contains(level) ? level : nil
            } else {
                effort = switch level {
                case "off": "none"
                case "max": "xhigh"
                case "none", "minimal", "low", "medium", "high", "xhigh": level
                default: nil
                }
            }
            if let effort { body["reasoning"] = ["effort": .string(effort)] }
        }
        // Sorted keys keep every turn's prefix, tool schemas included, byte-identical across processes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if let history {
            return try history.encode(request, envelope: body, encoder: encoder)
        }
        var pending = Set<String>()
        body["input"] = .array(Self.input(request.messages[...], system: request.systemPrompt, scriptCalls: &pending))
        return try encoder.encode(JSONValue.object(body))
    }

    // One AgentLoop append-only stretch, never shared by independent conversations.
    // The model still gets the entire input. No server-side storage or response IDs.
    private final class EncodedInput: @unchecked Sendable {
        private struct Prefix {
            let body: Data
            let end: Int
            let count: Int
            let system: String
            let pending: Set<String>
        }
        private let lock = NSLock()
        private var prefix: Prefix?

        func encode(_ request: ChatRequest, envelope: [String: JSONValue], encoder: JSONEncoder) throws -> Data {
            try lock.withLock {
                let system = request.systemPrompt ?? ""
                let count = request.messages.count
                let opening = Data(#"{"input":["#.utf8)
                // Encode the empty envelope instead of searching for delimiters in untrusted text.
                // This also picks up tier changes and newly registered tools on every request.
                let empty = try encoder.encode(JSONValue.object(envelope))
                let tail = empty.dropFirst(opening.count)
                let compatible = empty.starts(with: opening) && tail.first == 93
                if let old = prefix, compatible, count >= old.count, system.utf8.elementsEqual(old.system.utf8) {
                    if count == old.count, old.body[old.end...] == tail { return old.body }
                    var pending = old.pending
                    let items = OpenAIResponsesProvider.input(request.messages.dropFirst(old.count), system: nil, scriptCalls: &pending)
                    let extra = try encoder.encode(JSONValue.array(items))
                    var body = Data(capacity: old.end + extra.count + tail.count)
                    body.append(old.body[..<old.end])
                    if !items.isEmpty {
                        if old.end > opening.count { body.append(44) }
                        body.append(extra.dropFirst().dropLast())
                    }
                    let end = body.count
                    body.append(tail)
                    prefix = body.count <= 2 << 20 ? Prefix(body: body, end: end, count: count, system: system, pending: pending) : nil
                    return body
                }
                prefix = nil
                var pending = Set<String>()
                var full = envelope
                full["input"] = .array(OpenAIResponsesProvider.input(request.messages[...], system: system, scriptCalls: &pending))
                let body = try encoder.encode(JSONValue.object(full))
                if compatible, (4096...(2 << 20)).contains(body.count), count > 0,
                   body.starts(with: opening), body.suffix(tail.count) == tail {
                    prefix = Prefix(body: body, end: body.count - tail.count, count: count, system: system, pending: pending)
                }
                return body
            }
        }
    }

    package func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { output in
            @Sendable func perform() async {
                do {
                    try Task.checkCancellation()
                    let token = try await accessToken()
                    try Task.checkCancellation()
                    var http = URLRequest(url: Self.endpoint)
                    http.httpMethod = "POST"
                    http.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    http.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    if let conversation = PromptCacheRetention.headerValue(promptCacheKey) {
                        http.setValue(conversation, forHTTPHeaderField: "session-id")
                        http.setValue(conversation, forHTTPHeaderField: "x-client-request-id")
                    }
                    let scripts = Set(request.tools.filter(\.acceptsRawScript).map(\.name))
                    if let webSocket, try await webSocket.exchange(http, body: { try requestBody(request, socket: true) }, scripts: scripts, output: output) {
                        output.finish()
                        return
                    }
                    try Task.checkCancellation()
                    http.httpBody = try requestBody(request)
                    let (bytes, response) = try await (session ?? ChatGPTHTTP.session).bytes(for: http)
                    let bodyTask = bytes.task
                    defer { bodyTask.cancel() }
                    guard let status = response as? HTTPURLResponse else { throw ProviderError.stream("no HTTP response") }
                    guard status.statusCode == 200 else {
                        let receivedHeadersAt = ContinuousClock.now
                        let cutoff = Task {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            bodyTask.cancel()
                        }
                        defer { cutoff.cancel() }
                        var body = Data()
                        do {
                            for try await byte in bytes {
                                body.append(byte)
                                if body.count == 4_096 { break }
                            }
                        } catch { /* The HTTP status is still authoritative. */ }
                        try Task.checkCancellation()
                        let error = (try? JSONValue.parse(body))?["error"]
                        let seconds = status.statusCode == 429
                            ? status.value(forHTTPHeaderField: "Retry-After").flatMap {
                                OpenAIProvider.rateLimitDelay($0, elapsedSinceHeaders: .now - receivedHeadersAt)
                            } : nil
                        throw Self.responseError(error, status: status.statusCode, retryAfter: seconds,
                                                 requestID: status.value(forHTTPHeaderField: "x-request-id"))
                    }
                    var reader = ResponsesStream(scriptNames: scripts)
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        for event in try reader.consume(line) { output.yield(event) }
                        if reader.completed {
                            output.finish()
                            return
                        }
                    }
                    throw ProviderError.stream("Responses stream ended without response.completed")
                } catch is CancellationError {
                    output.finish(throwing: CancellationError())
                } catch let error as URLError {
                    output.finish(throwing: error.code == .cancelled ? CancellationError()
                                  : ProviderError.transport("OpenAI request failed (\(error.code.rawValue))"))
                } catch {
                    output.finish(throwing: error)
                }
            }
            let work = Task {
                if let webSocket { await webSocket.withTurn(perform) }
                else { await perform() }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    static func responseError(_ error: JSONValue?, status: Int? = nil, retryAfter: Double? = nil,
                              requestID: String? = nil) -> ProviderError {
        let code = error?["code"]?.stringValue ?? ""
        let invalidRequest = error?["type"]?.stringValue == "invalid_request_error"
            || ["invalid_request_error", "invalid_value", "unsupported_value", "invalid_type",
                "missing_required_parameter"].contains(code)
        let safeParams = ["reasoning.effort", "service_tier", "tools", "input"]
        let safeParam = invalidRequest ? error?["param"]?.stringValue.flatMap { field in
            safeParams.contains(field) ? field : nil
        } : nil
        let trace = requestID.flatMap { id -> String? in
            guard id.hasPrefix("req_"), id.utf8.count <= 80,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 })
            else { return nil }
            return " (request \(id))"
        } ?? ""
        switch code {
        case "subscription_sharing_usage_limit_exceeded":
            // A plan quota is not a transient rate limit. Do not send another turn.
            return .server(status: status ?? 429, body: "ChatGPT plan usage limit reached. See https://chatgpt.com/settings/usage." + trace)
        case "subscription_sharing_user_not_eligible":
            return .unauthorized(status: status ?? 403, body: "This account or workspace cannot use its ChatGPT plan in Kestrel." + trace)
        case "subscription_sharing_invalid_user":
            return .unauthorized(status: status ?? 401, body: "Sign in again with `kestrel login openai`." + trace)
        case "subscription_sharing_unsupported_capability":
            return .server(status: status ?? 400, body: "This model or feature is not available with ChatGPT plan usage." + trace)
        case "subscription_sharing_route_not_supported":
            return .unauthorized(status: status ?? 403, body: "OpenAI did not accept this request on the ChatGPT plan route." + trace)
        case "context_length_exceeded":
            return .contextOverflow(status: status ?? 400, body: code + trace)
        default:
            // Do not echo arbitrary response bodies; an upstream may echo supplied data.
            let safe = !code.isEmpty && code.utf8.count <= 80 && code.utf8.allSatisfy { (97...122).contains($0) || $0 == 95 }
                ? code : "OpenAI Responses request failed"
            let field = safeParam.map { " in \($0)" } ?? ""
            if let status { return ProviderError.http(status: status, body: safe + field + trace, retryAfter: retryAfter) }
            return .stream(safe + field + trace)
        }
    }
}

struct ResponsesStream {
    let scriptNames: Set<String>
    private(set) var completed = false
    private let decoder = JSONDecoder()
    private static let deltaMarker = Data(".delta".utf8)

    private static func delta(_ type: String, _ value: String?) -> [ProviderEvent] {
        guard type == "response.output_text.delta" || type == "response.refusal.delta",
              let value else { return [] }
        return [.textDelta(value)]
    }

    mutating func consume(_ line: String) throws -> [ProviderEvent] {
        guard !completed, line.hasPrefix("data:") else { return [] }
        // JSON accepts surrounding spaces. For token-sized frames, validate the whole
        // object without trimming or recursively probing every JSONValue case. Skip
        // this extra pass for large frames (notably the final output replay). The
        // substring is only a hint; escaped type names still use the full decoder.
        let data = Data(line.utf8.dropFirst(5))
        if data.count <= 4_096, data.range(of: Self.deltaMarker) != nil,
           let fields = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
           let type = fields["type"] as? String, type.hasSuffix(".delta") {
            return Self.delta(type, fields["delta"] as? String)
        }
        let event: [String: JSONValue]
        do {
            event = try decoder.decode([String: JSONValue].self, from: data)
        } catch {
            // Preserve the original sentinel and non-JSON whitespace handling.
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { return [] }
            guard let fields = try? decoder.decode([String: JSONValue].self, from: Data(payload.utf8)) else {
                throw ProviderError.stream("invalid Responses event")
            }
            event = fields
        }
        guard let type = event["type"]?.stringValue else {
            throw ProviderError.stream("invalid Responses event")
        }
        switch type {
        case let type where type.hasSuffix(".delta"):
            return Self.delta(type, event["delta"]?.stringValue)
        case "response.failed":
            let error = event["response"]?["error"]
            throw OpenAIResponsesProvider.responseError(error, requestID: Self.requestID(in: event, error: error))
        case "error":
            let error = event["error"] ?? .object(event)
            throw OpenAIResponsesProvider.responseError(error, requestID: Self.requestID(in: event, error: error))
        case "response.incomplete":
            throw ProviderError.stream("OpenAI returned an incomplete response; no tool calls were executed")
        case "response.completed":
            guard let response = event["response"], response["status"]?.stringValue == "completed",
                  case .array(let items) = response["output"] else { throw ProviderError.stream("invalid completed response") }
            var text = ""
            var calls: [ToolCall] = []
            var ids = Set<String>()
            for item in items {
                switch item["type"]?.stringValue {
                case "function_call", "custom_tool_call":
                    guard let id = item["call_id"]?.stringValue, !id.isEmpty, ids.insert(id).inserted,
                          let name = item["name"]?.stringValue, !name.isEmpty,
                          item["status"] == nil || item["status"] == .string("completed"),
                          item["namespace"] == nil || item["namespace"] == .string(OpenAIResponsesProvider.toolNamespace) else {
                        throw ProviderError.stream("invalid tool call in completed response")
                    }
                    let args: String
                    if item["type"] == .string("custom_tool_call") {
                        guard scriptNames.contains(name), let script = item["input"]?.stringValue else {
                            throw ProviderError.stream("invalid script tool call")
                        }
                        args = String(decoding: try JSONEncoder().encode(["script": script]), as: UTF8.self)
                    } else {
                        guard !scriptNames.contains(name), let json = item["arguments"]?.stringValue else {
                            throw ProviderError.stream("invalid function tool call")
                        }
                        args = json
                    }
                    calls.append(.init(id: id, name: name, arguments: args))
                case "message":
                    guard item["role"]?.stringValue == "assistant", case .array(let content) = item["content"] else {
                        throw ProviderError.stream("invalid message in completed response")
                    }
                    for part in content {
                        if part["type"]?.stringValue == "output_text" { text += part["text"]?.stringValue ?? "" }
                        if part["type"]?.stringValue == "refusal" { text += part["refusal"]?.stringValue ?? "" }
                    }
                case "reasoning": break // Preserve the encrypted item verbatim, not as visible prose.
                default: throw ProviderError.stream("unexpected item in completed response")
                }
            }
            var turn = AssistantTurn(text: text, toolCalls: calls, finishReason: calls.isEmpty ? .stop : .toolCalls)
            turn.responsesOutput = items
            let metering = response["usage"]
            var usage: Usage?
            if let input = metering?["input_tokens"]?.intValue, let generated = metering?["output_tokens"]?.intValue,
               input >= 0, generated >= 0 {
                let cached = metering?["input_tokens_details"]?["cached_tokens"]?.intValue ?? 0
                if cached >= 0 && cached <= input { usage = .init(inputTokens: input, outputTokens: generated, cacheHitTokens: cached) }
            }
            completed = true
            return [.done(turn: turn, usage: usage)]
        default: return []
        }
    }

    private static func requestID(in event: [String: JSONValue], error: JSONValue?) -> String? {
        event["request_id"]?.stringValue ?? event["response"]?["request_id"]?.stringValue
            ?? error?["request_id"]?.stringValue
    }
}
#endif
