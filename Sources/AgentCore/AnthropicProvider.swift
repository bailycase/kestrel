#if os(macOS)
import Foundation

/// Native Anthropic Messages transport for a credential helper's bearer token, which the
/// OpenAI-compatible chat completions endpoint does not accept.
package struct AnthropicProvider: ChatProvider {
    private let credential: @Sendable () async throws -> AnthropicCredential
    private let session: URLSession
    private let retention: PromptCacheRetention
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    /// Uses the installed credential helper, looked up at each request so one installed later is found.
    package init(retention: PromptCacheRetention = .configured) {
        let resolved = HelperBox()
        self.init(credential: { try await resolved.helper().credential() }, session: AnthropicHTTP.session,
                  retention: retention)
    }

    private actor HelperBox {
        private var found: AnthropicCredentialHelper?
        func helper() throws -> AnthropicCredentialHelper {
            if let found { return found }
            guard let helper = AnthropicCredentialHelper.installed() else {
                throw ProviderError.unauthorized(status: 401, body: AnthropicCredentialHelper.missing)
            }
            found = helper
            return helper
        }
    }

    init(credential: @escaping @Sendable () async throws -> AnthropicCredential, session: URLSession,
         retention: PromptCacheRetention = .short) {
        self.credential = credential
        self.session = session
        self.retention = retention
    }

    /// Anthropic caches only up to a marked block, and takes at most four marks.
    static let maximumBreakpoints = 4

    /// Pi's marker: 5 minutes by default, an hour when asked for long retention.
    private var cacheControl: JSONValue? {
        switch retention {
        case .none: nil
        case .short: ["type": .string("ephemeral")]
        case .long: ["type": .string("ephemeral"), "ttl": .string("1h")]
        }
    }

    /// Marks the last block of the newest message when a user (or tool result) wrote it, as pi does.
    /// Each turn moves the mark forward; only the mark moves, so the earlier bytes still match a
    /// cached prefix, which Anthropic finds by looking back from the new mark.
    static func markLatestMessage(_ messages: inout [JSONValue], with marker: JSONValue) {
        guard let last = messages.last, last["role"] == .string("user"), case .array(var blocks) = last["content"],
              case .object(var block) = blocks.last,
              ["text", "image", "tool_result"].contains(block["type"]?.stringValue ?? "") else { return }
        block["cache_control"] = marker
        blocks[blocks.count - 1] = .object(block)
        messages[messages.count - 1] = ["role": .string("user"), "content": .array(blocks)]
    }

    private static func thinkingConfiguration(_ request: ChatRequest) -> (budget: Int, maxTokens: Int)? {
        guard let raw = request.thinkingLevel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty, raw != "off" else { return nil }
        let budget: Int
        switch raw {
        case "low", "minimal": budget = 2_048
        case "high": budget = 8_192
        case "max", "xhigh": budget = 12_000
        default: budget = 4_096
        }
        return (budget, max(32_000, budget + 8_192))
    }

    func requestBody(_ request: ChatRequest, systemPrefix: String?) throws -> Data {
        let thinking = Self.thinkingConfiguration(request)
        // Breakpoints as pi places them: every system block, the last tool and the newest user
        // message. Two system blocks at most, so never more than four.
        let marker = cacheControl
        func text(_ value: String) -> JSONValue {
            var block: [String: JSONValue] = ["type": .string("text"), "text": .string(value)]
            if let marker { block["cache_control"] = marker }
            return .object(block)
        }
        var messages = Self.wireMessages(request.messages)
        if let marker { Self.markLatestMessage(&messages, with: marker) }
        var body: [String: JSONValue] = [
            "model": .string(request.model),
            "max_tokens": .number(Double(thinking?.maxTokens ?? 16_384)),
            "stream": .bool(true),
            "messages": .array(messages),
        ]
        var system: [JSONValue] = []
        if let systemPrefix { system.append(text(systemPrefix)) }
        if let prompt = request.systemPrompt, !prompt.isEmpty, prompt != systemPrefix {
            system.append(text(prompt))
        }
        if !system.isEmpty { body["system"] = .array(system) }
        if !request.tools.isEmpty {
            var tools: [JSONValue] = request.tools.map { tool in
                ["name": .string(tool.name), "description": .string(tool.description),
                 "input_schema": tool.parameters]
            }
            if let marker, case .object(var last) = tools.last {
                last["cache_control"] = marker
                tools[tools.count - 1] = .object(last)
            }
            body["tools"] = .array(tools)
        }
        if let thinking {
            body["thinking"] = ["type": .string("enabled"), "budget_tokens": .number(Double(thinking.budget))]
        }
        // Sorted keys keep every turn's prefix, tool schemas included, byte-identical across processes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(body))
    }

    static func wireMessages(_ messages: [Message]) -> [JSONValue] {
        var wire: [JSONValue] = []
        func appendUser(_ blocks: [JSONValue]) {
            guard !blocks.isEmpty else { return }
            if let last = wire.last, last["role"] == .string("user"),
               case .array(let existing) = last["content"] {
                var merged = existing
                merged.append(contentsOf: blocks)
                wire[wire.count - 1] = ["role": .string("user"), "content": .array(merged)]
            } else {
                wire.append(["role": .string("user"), "content": .array(blocks)])
            }
        }
        for message in messages {
            switch message {
            case .user(let text):
                appendUser([["type": .string("text"), "text": .string(text)]])
            case .userImages(let text, let images):
                var blocks: [JSONValue] = []
                if !text.isEmpty { blocks.append(["type": .string("text"), "text": .string(text)]) }
                for image in images {
                    blocks.append([
                        "type": .string("image"),
                        "source": ["type": .string("base64"), "media_type": .string(image.mimeType),
                                   "data": .string(image.data)],
                    ])
                }
                appendUser(blocks)
            case .assistant(let turn):
                var blocks: [JSONValue] = []
                if let output = turn.anthropicOutput, !output.isEmpty {
                    blocks = output
                } else {
                    if !turn.text.isEmpty {
                        blocks.append(["type": .string("text"), "text": .string(turn.text)])
                    }
                    for call in turn.toolCalls {
                        let input: JSONValue
                        if let parsed = try? call.parsedArguments(), case .object = parsed {
                            input = parsed
                        } else {
                            input = .object([:])
                        }
                        blocks.append(["type": .string("tool_use"), "id": .string(call.id),
                                       "name": .string(call.name), "input": input])
                    }
                }
                if !blocks.isEmpty {
                    wire.append(["role": .string("assistant"), "content": .array(blocks)])
                }
            case .tool(let result):
                var block: [String: JSONValue] = [
                    "type": .string("tool_result"), "tool_use_id": .string(result.callID),
                    "content": .string(result.content),
                ]
                if let images = result.images {
                    block["content"] = .array([["type": .string("text"), "text": .string(result.content)]] + images.map {
                        ["type": .string("image"), "source": ["type": .string("base64"), "media_type": .string($0.mimeType), "data": .string($0.data)]]
                    })
                }
                // Anthropic refuses an error result that holds anything but text, and the refused request would be
                // replayed on every later turn. The images matter more than the flag; the text still says it failed.
                if result.isError, result.images?.isEmpty ?? true { block["is_error"] = .bool(true) }
                appendUser([.object(block)])
            }
        }
        return wire
    }

    package func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error> {
        AsyncThrowingStream { output in
            let work = Task {
                do {
                    let credential = try await credential()
                    let body = try requestBody(request, systemPrefix: credential.systemPrefix)
                    try Task.checkCancellation()
                    var http = URLRequest(url: Self.endpoint)
                    http.httpMethod = "POST"
                    http.timeoutInterval = 180
                    http.httpBody = body
                    for (name, value) in credential.headers { http.setValue(value, forHTTPHeaderField: name) }
                    http.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
                    http.setValue(AnthropicHTTP.apiVersion, forHTTPHeaderField: "anthropic-version")
                    http.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    http.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    let (bytes, response) = try await session.bytes(for: http)
                    let bodyTask = bytes.task
                    defer { bodyTask.cancel() }
                    guard let status = response as? HTTPURLResponse else {
                        throw ProviderError.stream("no HTTP response")
                    }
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
                        let seconds = status.statusCode == 429
                            ? status.value(forHTTPHeaderField: "Retry-After").flatMap {
                                OpenAIProvider.rateLimitDelay($0, elapsedSinceHeaders: .now - receivedHeadersAt)
                            } : nil
                        throw Self.responseError(body: body, status: status.statusCode, retryAfter: seconds)
                    }
                    var reader = AnthropicStream()
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        for event in try reader.consume(line: line) { output.yield(event) }
                        if reader.completed {
                            output.finish()
                            return
                        }
                    }
                    throw ProviderError.stream("Anthropic stream ended without message_stop")
                } catch is CancellationError {
                    output.finish(throwing: CancellationError())
                } catch let error as URLError {
                    output.finish(throwing: error.code == .cancelled ? CancellationError()
                                  : ProviderError.transport("Claude request failed (\(error.code.rawValue))"))
                } catch {
                    output.finish(throwing: error)
                }
            }
            output.onTermination = { _ in work.cancel() }
        }
    }

    static func responseError(body: Data, status: Int, retryAfter: Double? = nil) -> ProviderError {
        let envelope = try? JSONValue.parse(body)
        let error = envelope?["error"]
        let message = error?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let type = error?["type"]?.stringValue ?? ""
        let raw = String(decoding: body, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = !message.isEmpty ? message : (!type.isEmpty ? type : (!raw.isEmpty ? raw : "Claude request failed"))
        if status == 401 || status == 403 {
            let hint = detail.contains("kestrel login") ? "" : " Run `kestrel login anthropic` again."
            return .unauthorized(status: status, body: detail + hint)
        }
        if status == 404, detail.lowercased().contains("model") {
            return ProviderError.http(status: status,
                                      body: detail + " Run `kestrel models anthropic` to list available models.")
        }
        return ProviderError.http(status: status, body: detail, retryAfter: retryAfter)
    }
}

struct AnthropicStream {
    private enum BlockKind: Equatable { case text, thinking, redactedThinking, toolUse, other }
    private struct Block {
        var kind: BlockKind = .other
        var text = ""
        var signature = ""
        var toolID = ""
        var toolName = ""
        var toolArguments = ""
        var toolIndex = -1
        var initialInput: JSONValue?
        var raw: JSONValue?
        var finalized: ToolCall?
        var sawArgumentDelta = false
    }

    private var blocks: [Int: Block] = [:]
    private var order: [Int] = []
    private var text = ""
    private var reasoning = ""
    private var finishReason: FinishReason?
    private var inputTokens = 0
    private var cacheReadTokens = 0
    private var cacheCreationTokens = 0
    private var longCacheCreationTokens = 0
    private var outputTokens = 0
    private var hasUsage = false
    private var toolCount = 0
    private(set) var completed = false

    var hasContent: Bool { !text.isEmpty || !reasoning.isEmpty || !blocks.isEmpty }

    mutating func consume(line: String) throws -> [ProviderEvent] {
        guard !completed else { return [] }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else { return [] }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        guard !payload.isEmpty, payload != "[DONE]" else { return [] }
        guard let event = try? JSONValue.parse(payload), let type = event["type"]?.stringValue else {
            throw ProviderError.stream("invalid Anthropic event")
        }
        switch type {
        case "message_start":
            if let message = event["message"] {
                if let usage = message["usage"] { applyUsage(usage) }
                if let reason = message["stop_reason"]?.stringValue { finishReason = Self.finishReason(reason) }
            }
            return []
        case "content_block_start":
            return try startBlock(event)
        case "content_block_delta":
            return try deltaBlock(event)
        case "content_block_stop":
            guard let index = event["index"]?.intValue, var block = blocks[index] else {
                throw ProviderError.stream("invalid Anthropic content block")
            }
            var events: [ProviderEvent] = []
            if block.kind == .toolUse, block.finalized == nil {
                let call = Self.toolCall(block)
                block.finalized = call
                events.append(.toolCallFinished(index: block.toolIndex, call: call))
            }
            blocks[index] = block
            return events
        case "message_delta":
            if let delta = event["delta"], let reason = delta["stop_reason"]?.stringValue {
                finishReason = Self.finishReason(reason)
            }
            if let usage = event["usage"] { applyUsage(usage) }
            return []
        case "message_stop":
            return try finish()
        case "ping":
            return []
        case "error":
            let error = event["error"]
            let message = error?["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = error?["type"]?.stringValue ?? "Anthropic stream error"
            throw ProviderError.stream(message?.isEmpty == false ? message! : fallback)
        default:
            return []
        }
    }

    private mutating func startBlock(_ event: JSONValue) throws -> [ProviderEvent] {
        guard let index = event["index"]?.intValue, let value = event["content_block"] else {
            throw ProviderError.stream("invalid Anthropic content block start")
        }
        guard blocks[index] == nil else {
            throw ProviderError.stream("duplicate Anthropic content block")
        }
        var block = Block()
        var events: [ProviderEvent] = []
        switch value["type"]?.stringValue {
        case "text":
            block.kind = .text
            block.text = value["text"]?.stringValue ?? ""
            if !block.text.isEmpty {
                text += block.text
                events.append(.textDelta(block.text))
            }
        case "thinking":
            block.kind = .thinking
            block.text = value["thinking"]?.stringValue ?? ""
            block.signature = value["signature"]?.stringValue ?? ""
            if !block.text.isEmpty {
                reasoning += block.text
                events.append(.reasoningDelta(block.text))
            }
        case "redacted_thinking":
            block.kind = .redactedThinking
            block.raw = value
        case "tool_use":
            guard let id = value["id"]?.stringValue, !id.isEmpty,
                  let name = value["name"]?.stringValue, !name.isEmpty else {
                throw ProviderError.stream("invalid Anthropic tool use block")
            }
            block.kind = .toolUse
            block.toolID = id
            block.toolName = name
            block.toolIndex = toolCount
            toolCount += 1
            block.initialInput = value["input"]
            events.append(.toolCallStarted(index: block.toolIndex, id: id, name: name))
        default:
            block.kind = .other
            block.raw = value
        }
        blocks[index] = block
        order.append(index)
        return events
    }

    private mutating func deltaBlock(_ event: JSONValue) throws -> [ProviderEvent] {
        guard let index = event["index"]?.intValue, var block = blocks[index], let delta = event["delta"] else {
            throw ProviderError.stream("invalid Anthropic content block delta")
        }
        var events: [ProviderEvent] = []
        switch delta["type"]?.stringValue {
        case "text_delta":
            guard block.kind == .text else { throw ProviderError.stream("unexpected Anthropic text delta") }
            let fragment = delta["text"]?.stringValue ?? ""
            if !fragment.isEmpty {
                block.text += fragment
                text += fragment
                events.append(.textDelta(fragment))
            }
        case "thinking_delta":
            guard block.kind == .thinking else { throw ProviderError.stream("unexpected Anthropic thinking delta") }
            let fragment = delta["thinking"]?.stringValue ?? ""
            if !fragment.isEmpty {
                block.text += fragment
                reasoning += fragment
                events.append(.reasoningDelta(fragment))
            }
        case "signature_delta":
            guard block.kind == .thinking else { throw ProviderError.stream("unexpected Anthropic signature delta") }
            if let fragment = delta["signature"]?.stringValue { block.signature += fragment }
        case "input_json_delta":
            guard block.kind == .toolUse else { throw ProviderError.stream("unexpected Anthropic tool delta") }
            let fragment = delta["partial_json"]?.stringValue ?? ""
            if !fragment.isEmpty {
                block.sawArgumentDelta = true
                block.toolArguments += fragment
                events.append(.toolCallDelta(index: block.toolIndex, fragment: fragment))
            }
        default:
            break
        }
        blocks[index] = block
        return events
    }

    private mutating func applyUsage(_ usage: JSONValue) {
        if let value = usage["input_tokens"]?.intValue, value >= 0 { inputTokens = value; hasUsage = true }
        if let value = usage["cache_read_input_tokens"]?.intValue, value >= 0 { cacheReadTokens = value; hasUsage = true }
        if let value = usage["cache_creation_input_tokens"]?.intValue, value >= 0 { cacheCreationTokens = value; hasUsage = true }
        if let value = usage["cache_creation"]?["ephemeral_1h_input_tokens"]?.intValue, value >= 0 { longCacheCreationTokens = value }
        if let value = usage["output_tokens"]?.intValue, value >= 0 { outputTokens = value; hasUsage = true }
    }

    private static func finishReason(_ reason: String) -> FinishReason {
        switch reason {
        case "end_turn", "stop_sequence", "pause_turn": .stop
        case "tool_use": .toolCalls
        case "max_tokens": .length
        case "refusal": .contentFilter
        default: .unknown
        }
    }

    private static func toolCall(_ block: Block) -> ToolCall {
        let arguments: String
        if block.sawArgumentDelta {
            arguments = block.toolArguments.isEmpty ? "{}" : block.toolArguments
        } else if let input = block.initialInput, input != .object([:]) {
            arguments = (try? JSONEncoder().encode(input)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        } else {
            arguments = "{}"
        }
        return ToolCall(id: block.toolID, name: block.toolName, arguments: arguments)
    }

    private mutating func finish() throws -> [ProviderEvent] {
        var events: [ProviderEvent] = []
        for index in order {
            guard var block = blocks[index] else { continue }
            if block.kind == .toolUse, block.finalized == nil {
                let call = Self.toolCall(block)
                block.finalized = call
                blocks[index] = block
                events.append(.toolCallFinished(index: block.toolIndex, call: call))
            }
        }
        var outputBlocks: [JSONValue] = []
        var calls: [ToolCall] = []
        for index in order {
            guard let block = blocks[index] else { continue }
            switch block.kind {
            case .text:
                if !block.text.isEmpty {
                    outputBlocks.append(["type": .string("text"), "text": .string(block.text)])
                }
            case .thinking:
                if !block.signature.isEmpty {
                    outputBlocks.append([
                        "type": .string("thinking"), "thinking": .string(block.text),
                        "signature": .string(block.signature),
                    ])
                }
            case .redactedThinking:
                if let raw = block.raw { outputBlocks.append(raw) }
            case .toolUse:
                if let call = block.finalized {
                    calls.append(call)
                    let input: JSONValue
                    if let parsed = try? JSONValue.parse(call.arguments), case .object = parsed {
                        input = parsed
                    } else {
                        input = .object([:])
                    }
                    outputBlocks.append([
                        "type": .string("tool_use"), "id": .string(call.id),
                        "name": .string(call.name), "input": input,
                    ])
                }
            case .other:
                if let raw = block.raw { outputBlocks.append(raw) }
            }
        }
        var turn = AssistantTurn(text: text, reasoning: reasoning.isEmpty ? nil : reasoning,
                                 toolCalls: calls, finishReason: finishReason ?? .stop)
        if !outputBlocks.isEmpty { turn.anthropicOutput = outputBlocks }
        let usage = hasUsage ? Usage(inputTokens: inputTokens + cacheReadTokens + cacheCreationTokens,
                                     outputTokens: outputTokens, cacheHitTokens: cacheReadTokens,
                                     cacheWriteTokens: cacheCreationTokens,
                                     longCacheWriteTokens: min(longCacheCreationTokens, cacheCreationTokens)) : nil
        completed = true
        events.append(.done(turn: turn, usage: usage))
        return events
    }
}
#endif
