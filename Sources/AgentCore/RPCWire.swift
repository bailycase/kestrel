import Foundation

extension FinishReason {
    /// The stop reason encoded in assistant RPC messages.
    public var rpcStopReason: String {
        switch self {
        case .stop, .unknown: "stop"
        case .toolCalls: "toolUse"
        case .length: "length"
        case .contentFilter: "error"
        case .aborted: "aborted"
        }
    }
}

// Kestrel's stdio wire types. Forwarded payloads stay as JSONValue. Unknown
// commands and events retain their type, and optional fields can be absent.

/// How to deliver a prompt sent while a run is already streaming.
public enum RPCStreamingBehavior: String, Sendable, Hashable, Codable {
    /// Delivered once the current assistant turn finishes its tool calls, before the next model call.
    case steer
    /// Delivered only after the agent stops.
    case followUp
}

// MARK: - Commands (stdin)

/// A tool the host offers to the engine. `parameters` is a JSON Schema object.
public struct RPCHostTool: Sendable, Hashable, Codable {
    public var name: String
    public var description: String
    public var parameters: JSONValue
    public var codemode: Bool?
    /// Explicit scheduling hint from the registering host, not a grant of access. Absent means serialize in scripts.
    public var parallelRead: Bool?

    public init(name: String, description: String, parameters: JSONValue, codemode: Bool? = nil) {
        self.codemode = codemode
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

/// One command sent by the host.
public enum RPCCommand: Sendable, Hashable, Codable {
    /// Starts a run. If one is in flight, `streamingBehavior` selects how to queue the prompt.
    case prompt(message: String, streamingBehavior: RPCStreamingBehavior? = nil, images: [RPCImagePayload]? = nil)
    case abort
    case getState
    case getMessages
    case getSessionStats
    /// Lists configured models.
    case getAvailableModels
    case getAvailableThinkingLevels
    /// The model's configured `id`, with the provider that serves it.
    case setModel(provider: String, modelId: String)
    case setThinkingLevel(level: String)
    /// `standard` or `fast`, from the next model call. Refused where the provider has no speeds.
    case setServiceTier(tier: String)
    /// Summarize the conversation now.
    case compact(customInstructions: String? = nil)
    /// Turn automatic compaction on or off.
    case setAutoCompaction(enabled: Bool)
    case getCommands
    /// Tools the host serves. The engine calls back with `tool_request` events
    /// and waits for `tool_response`.
    case registerTools(tools: [RPCHostTool])
    /// The host's answer to one `tool_request`: its text, and the pictures it returned beside it. On the wire `content`
    /// is a string, or a list of MCP-style blocks (`{"type":"text","text"}`, `{"type":"image","data","mimeType"}`).
    case toolResponse(id: String, content: String, isError: Bool, images: [RPCImagePayload] = [])
    /// Output the host publishes while a registered tool is still running.
    case toolChunk(id: String, chunk: String)
    /// A method this build does not model. Encodes back as just `{"type": ...}`.
    case unknown(type: String)

    /// The wire `type` field.
    public var type: String {
        switch self {
        case .prompt: return "prompt"
        case .abort: return "abort"
        case .getState: return "get_state"
        case .getMessages: return "get_messages"
        case .getSessionStats: return "get_session_stats"
        case .getAvailableModels: return "get_available_models"
        case .getAvailableThinkingLevels: return "get_available_thinking_levels"
        case .setModel: return "set_model"
        case .setThinkingLevel: return "set_thinking_level"
        case .setServiceTier: return "set_service_tier"
        case .compact: return "compact"
        case .setAutoCompaction: return "set_auto_compaction"
        case .getCommands: return "get_commands"
        case .registerTools: return "register_tools"
        case .toolResponse: return "tool_response"
        case .toolChunk: return "tool_output"
        case .unknown(let type): return type
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, message, streamingBehavior, images, provider, modelId, level, tier, customInstructions
        case id, enabled, tools, content, isError, chunk
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A record without a usable `type` is still a record: keep it as unknown rather
        // than throwing, so one odd line cannot break a reader.
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "prompt":
            // An unrecognized streaming behavior is dropped, not fatal: the method's own
            // name is what the caller acts on.
            self = .prompt(
                message: try c.decode(String.self, forKey: .message),
                streamingBehavior: try? c.decode(RPCStreamingBehavior.self, forKey: .streamingBehavior),
                images: try? c.decode([RPCImagePayload].self, forKey: .images)
            )
        case "abort":
            self = .abort
        case "get_state":
            self = .getState
        case "get_messages":
            self = .getMessages
        case "get_session_stats":
            self = .getSessionStats
        case "get_available_models":
            self = .getAvailableModels
        case "get_available_thinking_levels":
            self = .getAvailableThinkingLevels
        case "set_model":
            self = .setModel(
                provider: (try? c.decode(String.self, forKey: .provider)) ?? "",
                modelId: (try? c.decode(String.self, forKey: .modelId)) ?? ""
            )
        case "set_thinking_level":
            self = .setThinkingLevel(level: (try? c.decode(String.self, forKey: .level)) ?? "")
        case "set_service_tier":
            self = .setServiceTier(tier: (try? c.decode(String.self, forKey: .tier)) ?? "")
        case "compact":
            self = .compact(customInstructions: try? c.decode(String.self, forKey: .customInstructions))
        case "set_auto_compaction":
            // An absent or unreadable flag becomes false rather than a failed record.
            self = .setAutoCompaction(enabled: (try? c.decode(Bool.self, forKey: .enabled)) ?? false)
        case "get_commands":
            self = .getCommands
        case "register_tools":
            self = .registerTools(tools: try c.decode([RPCHostTool].self, forKey: .tools))
        case "tool_output":
            self = .toolChunk(
                id: (try? c.decode(String.self, forKey: .id)) ?? "",
                chunk: (try? c.decode(String.self, forKey: .chunk)) ?? ""
            )
        case "tool_response":
            let blocks = (try? c.decode(JSONValue.self, forKey: .content)) ?? .string("")
            let content = RPCToolResponseContent(blocks)
            self = .toolResponse(
                id: (try? c.decode(String.self, forKey: .id)) ?? "",
                content: content.text,
                isError: (try? c.decode(Bool.self, forKey: .isError)) ?? false,
                images: content.images
            )
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        switch self {
        case .prompt(let message, let streamingBehavior, let images):
            try c.encode(message, forKey: .message)
            try c.encodeIfPresent(streamingBehavior, forKey: .streamingBehavior)
            try c.encodeIfPresent(images, forKey: .images)
        case .setModel(let provider, let modelId):
            try c.encode(provider, forKey: .provider)
            try c.encode(modelId, forKey: .modelId)
        case .setThinkingLevel(let level):
            try c.encode(level, forKey: .level)
        case .setServiceTier(let tier):
            try c.encode(tier, forKey: .tier)
        case .compact(let customInstructions):
            try c.encodeIfPresent(customInstructions, forKey: .customInstructions)
        case .setAutoCompaction(let enabled):
            try c.encode(enabled, forKey: .enabled)
        case .registerTools(let tools):
            try c.encode(tools, forKey: .tools)
        case .toolResponse(let responseID, let responseContent, let responseError, let images):
            try c.encode(responseID, forKey: .id)
            // Plain text stays a string, so hosts and engines from before blocks read it as they did.
            if images.isEmpty {
                try c.encode(responseContent, forKey: .content)
            } else {
                try c.encode(RPCToolResponseContent(text: responseContent, images: images).blocks, forKey: .content)
            }
            try c.encode(responseError, forKey: .isError)
        case .toolChunk(let chunkID, let chunkText):
            try c.encode(chunkID, forKey: .id)
            try c.encode(chunkText, forKey: .chunk)
        case .abort, .getState, .getMessages, .getSessionStats, .getAvailableModels,
             .getAvailableThinkingLevels, .getCommands, .unknown:
            break
        }
    }
}

/// What a host's `tool_response` carries: a string, or MCP-style content blocks. Text blocks join with newlines, as an
/// MCP server's do; image blocks become pictures beside the text; any other block is skipped.
public struct RPCToolResponseContent: Sendable, Hashable {
    public var text: String
    public var images: [RPCImagePayload]

    public init(text: String, images: [RPCImagePayload] = []) {
        self.text = text
        self.images = images
    }

    public init(_ content: JSONValue) {
        switch content {
        case .string(let text):
            self.init(text: text)
        case .array(let blocks):
            var texts: [String] = []
            var images: [RPCImagePayload] = []
            for block in blocks {
                guard case .object(let fields) = block, case .string(let type)? = fields["type"] else { continue }
                if type == "text", case .string(let text)? = fields["text"] {
                    texts.append(text)
                } else if type == "image", case .string(let data)? = fields["data"], case .string(let mimeType)? = fields["mimeType"],
                          !data.isEmpty, !mimeType.isEmpty {
                    images.append(RPCImagePayload(data: data, mimeType: mimeType))
                }
            }
            self.init(text: texts.joined(separator: "\n"), images: images)
        default:
            self.init(text: "")
        }
    }

    /// As blocks: the text (when there is any) and then each picture.
    public var blocks: JSONValue {
        .array((text.isEmpty && !images.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])])
            + images.map { .object(["type": .string("image"), "data": .string($0.data), "mimeType": .string($0.mimeType)]) })
    }
}

// MARK: - Payloads

/// A model entry returned by `get_available_models`.
public struct RPCModelInfo: Sendable, Hashable, Codable {
    /// The model's configured `id`, which is what `set_model` passes as `modelId`.
    public var id: String
    /// Display name.
    public var name: String
    public var provider: String
    public var contextWindow: Int
    /// Maximum output tokens.
    public var maxTokens: Int
    /// Levels the model offers, when known.
    public var thinkingLevels: [String]?

    public init(
        id: String, name: String, provider: String, contextWindow: Int, maxTokens: Int,
        thinkingLevels: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.thinkingLevels = thinkingLevels
    }

    enum CodingKeys: String, CodingKey {
        case id, name, provider, contextWindow, maxTokens, thinkingLevels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        provider = (try? c.decode(String.self, forKey: .provider)) ?? ""
        contextWindow = (try? c.decode(Int.self, forKey: .contextWindow)) ?? 0
        maxTokens = (try? c.decode(Int.self, forKey: .maxTokens)) ?? 0
        thinkingLevels = try? c.decode([String].self, forKey: .thinkingLevels)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(provider, forKey: .provider)
        try c.encode(contextWindow, forKey: .contextWindow)
        try c.encode(maxTokens, forKey: .maxTokens)
        // No published levels, no field: absent stays absent through a round trip.
        try c.encodeIfPresent(thinkingLevels, forKey: .thinkingLevels)
    }
}

/// A tool call as the wire carries it: the call id, the tool name, and the arguments the
/// model produced. `arguments` stays JSON because this layer does not parse model output.
public struct RPCToolCallPayload: Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public var arguments: JSONValue?

    public init(id: String, name: String, arguments: JSONValue? = nil) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    enum CodingKeys: String, CodingKey { case type, id, name, arguments }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? ""
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        arguments = try? c.decode(JSONValue.self, forKey: .arguments)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("toolCall", forKey: .type)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(arguments, forKey: .arguments)
    }
}

/// An image content block: base64 `data`, `mimeType`, and `type: "image"`.
public struct RPCImagePayload: Sendable, Hashable, Codable {
    public var data: String
    public var mimeType: String

    public init(data: String, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }

    enum CodingKeys: String, CodingKey { case type, data, mimeType }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        data = (try? c.decode(String.self, forKey: .data)) ?? ""
        mimeType = (try? c.decode(String.self, forKey: .mimeType)) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode("image", forKey: .type)
        try c.encode(data, forKey: .data)
        try c.encode(mimeType, forKey: .mimeType)
    }
}

/// A message as the wire carries it, reduced to what crosses this boundary: the role, its
/// text, the tool calls it made, and — for a tool result — the call it answers.
///
/// Decoding accepts either a string or content blocks; encoding always writes blocks.
public struct RPCMessagePayload: Sendable, Hashable, Codable {
    public var role: String
    public var text: String
    public var toolCalls: [RPCToolCallPayload]
    public var toolCallId: String?
    public var toolName: String?
    public var isError: Bool?
    /// The wire stop reason: "stop", "toolUse", "length", "error" or "aborted".
    public var stopReason: String?

    public init(
        role: String, text: String = "", toolCalls: [RPCToolCallPayload] = [],
        toolCallId: String? = nil, toolName: String? = nil, isError: Bool? = nil,
        stopReason: String? = nil
    ) {
        self.role = role
        self.text = text
        self.toolCalls = toolCalls
        self.toolCallId = toolCallId
        self.toolName = toolName
        self.isError = isError
        self.stopReason = stopReason
    }

    enum CodingKeys: String, CodingKey { case role, content, toolCallId, toolName, isError, stopReason }

    /// One content block, read only as far as text and tool calls go; thinking, images and
    /// any later block type are skipped rather than rejected.
    private enum Block: Codable {
        case text(String)
        case toolCall(RPCToolCallPayload)
        case other

        private enum Keys: String, CodingKey { case type, text }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Keys.self)
            switch (try? c.decode(String.self, forKey: .type)) ?? "" {
            case "text": self = .text((try? c.decode(String.self, forKey: .text)) ?? "")
            case "toolCall": self = .toolCall(try RPCToolCallPayload(from: decoder))
            default: self = .other
            }
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .text(let text):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode("text", forKey: .type)
                try c.encode(text, forKey: .text)
            case .toolCall(let call):
                try call.encode(to: encoder)
            case .other:
                break
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = (try? c.decode(String.self, forKey: .role)) ?? ""
        if let text = try? c.decode(String.self, forKey: .content) {
            self.text = text
            toolCalls = []
        } else {
            let blocks = (try? c.decode([Block].self, forKey: .content)) ?? []
            text = blocks.compactMap { block in
                if case .text(let text) = block { return text }
                return nil
            }.joined()
            toolCalls = blocks.compactMap { block in
                if case .toolCall(let call) = block { return call }
                return nil
            }
        }
        toolCallId = try? c.decode(String.self, forKey: .toolCallId)
        toolName = try? c.decode(String.self, forKey: .toolName)
        isError = try? c.decode(Bool.self, forKey: .isError)
        stopReason = try? c.decode(String.self, forKey: .stopReason)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(role, forKey: .role)
        // Text leads, then the calls it made; a tool result's text is its output.
        var blocks = text.isEmpty ? [] : [Block.text(text)]
        blocks += toolCalls.map(Block.toolCall)
        try c.encode(blocks, forKey: .content)
        try c.encodeIfPresent(toolCallId, forKey: .toolCallId)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(isError, forKey: .isError)
        try c.encodeIfPresent(stopReason, forKey: .stopReason)
    }
}

/// `message_update.assistantMessageEvent`: `type` is the discriminator (start, text_start,
/// text_delta, text_end, thinking_*, toolcall_*, done, error). Unknown types keep
/// their discriminator and any recognized fields.
///
/// Buffer `delta` while streaming, then use `content` when the block ends.
public struct RPCAssistantMessageEvent: Sendable, Hashable, Codable {
    public var type: String
    public var contentIndex: Int?
    /// text_delta, thinking_delta, toolcall_delta or toolcall_start's serialized chunk.
    public var delta: String?
    /// text_end / thinking_end: the block's authoritative content.
    public var content: String?
    /// toolcall_start: the call's id (and `toolName` its name).
    public var id: String?
    public var toolName: String?
    /// toolcall_end: the completed call.
    public var toolCall: RPCToolCallPayload?
    /// done / error: why the provider stream ended, and the error text when it failed.
    public var reason: String?
    public var error: String?

    public init(
        type: String, contentIndex: Int? = nil, delta: String? = nil, content: String? = nil,
        id: String? = nil, toolName: String? = nil, toolCall: RPCToolCallPayload? = nil,
        reason: String? = nil, error: String? = nil
    ) {
        self.type = type
        self.contentIndex = contentIndex
        self.delta = delta
        self.content = content
        self.id = id
        self.toolName = toolName
        self.toolCall = toolCall
        self.reason = reason
        self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case type, contentIndex, delta, content, id, toolName, toolCall, reason, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = (try? c.decode(String.self, forKey: .type)) ?? ""
        contentIndex = try? c.decode(Int.self, forKey: .contentIndex)
        delta = try? c.decode(String.self, forKey: .delta)
        content = try? c.decode(String.self, forKey: .content)
        id = try? c.decode(String.self, forKey: .id)
        toolName = try? c.decode(String.self, forKey: .toolName)
        toolCall = try? c.decode(RPCToolCallPayload.self, forKey: .toolCall)
        reason = try? c.decode(String.self, forKey: .reason)
        error = try? c.decode(String.self, forKey: .error)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        try c.encodeIfPresent(contentIndex, forKey: .contentIndex)
        try c.encodeIfPresent(delta, forKey: .delta)
        try c.encodeIfPresent(content, forKey: .content)
        try c.encodeIfPresent(id, forKey: .id)
        try c.encodeIfPresent(toolName, forKey: .toolName)
        try c.encodeIfPresent(toolCall, forKey: .toolCall)
        try c.encodeIfPresent(reason, forKey: .reason)
        try c.encodeIfPresent(error, forKey: .error)
    }
}

// MARK: - Events (stdout)

/// One event sent to the host. Provider usage, tool payloads, and compaction
/// details stay as JSON values.
public enum RPCEvent: Sendable, Hashable, Codable {
    case agentStart
    /// The low-level run ended; retries, compaction or steering can still follow.
    case agentEnd(message: RPCMessagePayload?)
    /// The run and any queued follow-ups have ended.
    case agentSettled(aborted: Bool)
    case turnStart
    case turnEnd(message: RPCMessagePayload?, toolResults: [RPCMessagePayload])
    case messageStart(message: RPCMessagePayload)
    /// `usage` is the latest cumulative provider usage for the response.
    case messageUpdate(usage: JSONValue?, event: RPCAssistantMessageEvent)
    case messageEnd(message: RPCMessagePayload)
    case toolExecutionStart(toolCallId: String, toolName: String, args: JSONValue?)
    case toolExecutionUpdate(toolCallId: String, toolName: String, args: JSONValue?, partialResult: JSONValue?)
    /// `durationMs` is absent when the tool never ran.
    case toolExecutionEnd(toolCallId: String, toolName: String, result: JSONValue?, isError: Bool, durationMs: Double?)
    /// Both queues as they stand, not a change to them.
    case queueUpdate(steering: [String], followUp: [String])
    /// `reason`: manual, threshold, or overflow.
    case compactionStart(reason: String?)
    /// `result` when it succeeded; `aborted` when it was stopped; otherwise `errorMessage`
    /// says why. Overflow recovery sets `willRetry` before retrying the request.
    case compactionEnd(reason: String?, result: JSONValue?, aborted: Bool, willRetry: Bool, errorMessage: String?)
    /// An event type this build does not model. Encodes back as just `{"type": ...}`.
    case unknown(type: String)

    /// The wire `type` field.
    public var type: String {
        switch self {
        case .agentStart: return "agent_start"
        case .agentEnd: return "agent_end"
        case .agentSettled: return "agent_settled"
        case .turnStart: return "turn_start"
        case .turnEnd: return "turn_end"
        case .messageStart: return "message_start"
        case .messageUpdate: return "message_update"
        case .messageEnd: return "message_end"
        case .toolExecutionStart: return "tool_execution_start"
        case .toolExecutionUpdate: return "tool_execution_update"
        case .toolExecutionEnd: return "tool_execution_end"
        case .queueUpdate: return "queue_update"
        case .compactionStart: return "compaction_start"
        case .compactionEnd: return "compaction_end"
        case .unknown(let type): return type
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, aborted, message, messages, toolResults, usage, assistantMessageEvent
        case toolCallId, toolName, args, partialResult, result, isError, durationMs
        case steering, followUp, reason, willRetry, errorMessage
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = (try? c.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "agent_start":
            self = .agentStart
        case "agent_end":
            self = .agentEnd(message: try? c.decode(RPCMessagePayload.self, forKey: .message))
        case "agent_settled":
            self = .agentSettled(aborted: (try? c.decode(Bool.self, forKey: .aborted)) ?? false)
        case "turn_start":
            self = .turnStart
        case "turn_end":
            self = .turnEnd(
                message: try? c.decode(RPCMessagePayload.self, forKey: .message),
                toolResults: (try? c.decode([RPCMessagePayload].self, forKey: .toolResults)) ?? []
            )
        case "message_start":
            self = .messageStart(message: (try? c.decode(RPCMessagePayload.self, forKey: .message)) ?? RPCMessagePayload(role: ""))
        case "message_update":
            self = .messageUpdate(
                usage: try? c.decode(JSONValue.self, forKey: .usage),
                event: (try? c.decode(RPCAssistantMessageEvent.self, forKey: .assistantMessageEvent))
                    ?? RPCAssistantMessageEvent(type: "")
            )
        case "message_end":
            self = .messageEnd(message: (try? c.decode(RPCMessagePayload.self, forKey: .message)) ?? RPCMessagePayload(role: ""))
        case "tool_execution_start":
            self = .toolExecutionStart(
                toolCallId: (try? c.decode(String.self, forKey: .toolCallId)) ?? "",
                toolName: (try? c.decode(String.self, forKey: .toolName)) ?? "",
                args: try? c.decode(JSONValue.self, forKey: .args)
            )
        case "tool_execution_update":
            self = .toolExecutionUpdate(
                toolCallId: (try? c.decode(String.self, forKey: .toolCallId)) ?? "",
                toolName: (try? c.decode(String.self, forKey: .toolName)) ?? "",
                args: try? c.decode(JSONValue.self, forKey: .args),
                partialResult: try? c.decode(JSONValue.self, forKey: .partialResult)
            )
        case "tool_execution_end":
            self = .toolExecutionEnd(
                toolCallId: (try? c.decode(String.self, forKey: .toolCallId)) ?? "",
                toolName: (try? c.decode(String.self, forKey: .toolName)) ?? "",
                result: try? c.decode(JSONValue.self, forKey: .result),
                isError: (try? c.decode(Bool.self, forKey: .isError)) ?? false,
                durationMs: try? c.decode(Double.self, forKey: .durationMs)
            )
        case "queue_update":
            self = .queueUpdate(
                steering: (try? c.decode([String].self, forKey: .steering)) ?? [],
                followUp: (try? c.decode([String].self, forKey: .followUp)) ?? []
            )
        case "compaction_start":
            self = .compactionStart(reason: try? c.decode(String.self, forKey: .reason))
        case "compaction_end":
            self = .compactionEnd(
                reason: try? c.decode(String.self, forKey: .reason),
                result: try? c.decode(JSONValue.self, forKey: .result),
                aborted: (try? c.decode(Bool.self, forKey: .aborted)) ?? false,
                willRetry: (try? c.decode(Bool.self, forKey: .willRetry)) ?? false,
                errorMessage: try? c.decode(String.self, forKey: .errorMessage)
            )
        default:
            self = .unknown(type: type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        switch self {
        case .agentStart, .turnStart, .unknown:
            break
        case .agentEnd(let message):
            // Streaming clients read the array, our own decoder reads the single message.
            try c.encodeIfPresent(message, forKey: .message)
            try c.encodeIfPresent(message.map { [$0] }, forKey: .messages)
        case .agentSettled(let aborted):
            try c.encode(aborted, forKey: .aborted)
        case .turnEnd(let message, let toolResults):
            try c.encodeIfPresent(message, forKey: .message)
            try c.encode(toolResults, forKey: .toolResults)
        case .messageStart(let message), .messageEnd(let message):
            try c.encode(message, forKey: .message)
        case .messageUpdate(let usage, let event):
            try c.encodeIfPresent(usage, forKey: .usage)
            try c.encode(event, forKey: .assistantMessageEvent)
        case .toolExecutionStart(let toolCallId, let toolName, let args):
            try c.encode(toolCallId, forKey: .toolCallId)
            try c.encode(toolName, forKey: .toolName)
            try c.encodeIfPresent(args, forKey: .args)
        case .toolExecutionUpdate(let toolCallId, let toolName, let args, let partialResult):
            try c.encode(toolCallId, forKey: .toolCallId)
            try c.encode(toolName, forKey: .toolName)
            try c.encodeIfPresent(args, forKey: .args)
            try c.encodeIfPresent(partialResult, forKey: .partialResult)
        case .toolExecutionEnd(let toolCallId, let toolName, let result, let isError, let durationMs):
            try c.encode(toolCallId, forKey: .toolCallId)
            try c.encode(toolName, forKey: .toolName)
            try c.encodeIfPresent(result, forKey: .result)
            try c.encode(isError, forKey: .isError)
            try c.encodeIfPresent(durationMs, forKey: .durationMs)
        case .queueUpdate(let steering, let followUp):
            try c.encode(steering, forKey: .steering)
            try c.encode(followUp, forKey: .followUp)
        case .compactionStart(let reason):
            try c.encodeIfPresent(reason, forKey: .reason)
        case .compactionEnd(let reason, let result, let aborted, let willRetry, let errorMessage):
            try c.encodeIfPresent(reason, forKey: .reason)
            try c.encodeIfPresent(result, forKey: .result)
            try c.encode(aborted, forKey: .aborted)
            try c.encode(willRetry, forKey: .willRetry)
            try c.encodeIfPresent(errorMessage, forKey: .errorMessage)
        }
    }
}
