import Foundation

/// One tool call the model asked for. `arguments` is the raw JSON string the
/// provider streamed, kept verbatim so replay sends back what the model produced.
public struct ToolCall: Sendable, Equatable, Codable {
    public var id: String
    public var name: String
    public var arguments: String

    public init(id: String, name: String, arguments: String) {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    public func parsedArguments() throws -> JSONValue {
        do {
            return try JSONValue.parse(arguments.isEmpty ? "{}" : arguments)
        } catch {
            throw ToolError.invalidArguments("arguments are not valid JSON: \(arguments)")
        }
    }
}

/// A user attachment containing base64 image data and its media type.
public struct ImageAttachment: Sendable, Equatable, Codable {
    public var data: String
    public var mimeType: String

    public init(data: String, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// What a tool returned, as it goes back to the model.
public struct ToolMessage: Sendable, Equatable, Codable {
    public var callID: String
    public var name: String
    public var content: String
    public var isError: Bool
    /// Pictures the tool returned beside its text; nil when it returned none, which is how older sessions read.
    public var images: [ImageAttachment]?

    public init(callID: String, name: String, content: String, isError: Bool, images: [ImageAttachment]? = nil) {
        self.callID = callID
        self.name = name
        self.content = content
        self.isError = isError
        self.images = images?.isEmpty == false ? images : nil
    }
}

extension Array where Element == Message {
    /// For an API whose tool results are text only: after each run of tool results, their pictures as one user
    /// message, so the model still sees them. The history itself is unchanged.
    package func carryingToolImagesAsUserMessages() -> [Message] {
        guard contains(where: { if case .tool(let result) = $0 { result.images != nil } else { false } }) else { return self }
        var out: [Message] = []
        var waiting: [(name: String, images: [ImageAttachment])] = []
        func flush() {
            guard !waiting.isEmpty else { return }
            let names = waiting.map(\.name).joined(separator: ", ")
            out.append(.userImages(text: "Images returned by \(names):", images: waiting.flatMap(\.images)))
            waiting = []
        }
        for message in self {
            if case .tool(let result) = message {
                out.append(message)
                if let images = result.images { waiting.append((result.name, images)) }
            } else {
                flush()
                out.append(message)
            }
        }
        flush()
        return out
    }
}

public enum FinishReason: String, Sendable, Equatable, Codable {
    case stop
    case length
    case toolCalls = "tool_calls"
    case contentFilter = "content_filter"
    /// The run was stopped after this turn; a host shows it as interrupted.
    case aborted
    case unknown

    public init(wire: String?) {
        guard let wire else {
            self = .unknown
            return
        }
        self = FinishReason(rawValue: wire) ?? .unknown
    }
}

/// A completed assistant response: what it said, what it thought, what it asked for.
public struct AssistantTurn: Sendable, Equatable, Codable {
    public var text: String
    public var reasoning: String?
    public var toolCalls: [ToolCall]
    public var finishReason: FinishReason
    // Opaque Responses output items used for stateless replay, never rendered as chat.
    var responsesOutput: [JSONValue]? = nil
    // Native Anthropic content blocks, including thinking signatures, for replay.
    var anthropicOutput: [JSONValue]? = nil

    public init(text: String = "", reasoning: String? = nil, toolCalls: [ToolCall] = [], finishReason: FinishReason = .stop) {
        self.text = text
        self.reasoning = reasoning
        self.toolCalls = toolCalls
        self.finishReason = finishReason
    }
}

public struct Usage: Sendable, Equatable, Codable {
    /// All prompt tokens the provider processed, cached or not.
    public var inputTokens: Int
    public var outputTokens: Int
    /// The part of `inputTokens` served from the provider's prompt cache.
    public var cacheHitTokens: Int
    /// The part of `inputTokens` written to the provider's prompt cache, which some providers charge more for.
    public var cacheWriteTokens: Int
    /// The part of `cacheWriteTokens` kept for an hour, which costs more again.
    public var longCacheWriteTokens: Int

    public init(inputTokens: Int = 0, outputTokens: Int = 0, cacheHitTokens: Int = 0, cacheWriteTokens: Int = 0,
                longCacheWriteTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheHitTokens = cacheHitTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.longCacheWriteTokens = longCacheWriteTokens
    }

    /// Usage saved before cache writes were kept apart has none.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inputTokens = try container.decode(Int.self, forKey: .inputTokens)
        outputTokens = try container.decode(Int.self, forKey: .outputTokens)
        cacheHitTokens = try container.decode(Int.self, forKey: .cacheHitTokens)
        cacheWriteTokens = try container.decodeIfPresent(Int.self, forKey: .cacheWriteTokens) ?? 0
        longCacheWriteTokens = try container.decodeIfPresent(Int.self, forKey: .longCacheWriteTokens) ?? 0
    }

    public static func += (total: inout Usage, usage: Usage) {
        total.inputTokens += usage.inputTokens
        total.outputTokens += usage.outputTokens
        total.cacheHitTokens += usage.cacheHitTokens
        total.cacheWriteTokens += usage.cacheWriteTokens
        total.longCacheWriteTokens += usage.longCacheWriteTokens
    }

    public var totalTokens: Int { inputTokens + outputTokens }
    public var cacheMissTokens: Int { max(inputTokens - cacheHitTokens, 0) }
}

/// The conversation as the provider sees it. The system prompt is not stored
/// here: the loop prepends it on every request.
public enum Message: Sendable, Equatable, Codable {
    case user(String)
    /// A user message with attached images. `text` may be empty when the images
    /// are the whole message.
    case userImages(text: String, images: [ImageAttachment])
    case assistant(AssistantTurn)
    case tool(ToolMessage)

    public var isUserOrTool: Bool {
        switch self {
        case .user, .userImages, .tool: true
        case .assistant: false
        }
    }

    private enum CodingKeys: String, CodingKey {
        case role
        case text
        case images
        case assistant
        case tool
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .role) {
        case "user":
            self = .user(try container.decode(String.self, forKey: .text))
        case "userImages":
            self = .userImages(
                text: try container.decode(String.self, forKey: .text),
                images: try container.decode([ImageAttachment].self, forKey: .images)
            )
        case "assistant":
            self = .assistant(try container.decode(AssistantTurn.self, forKey: .assistant))
        case "tool":
            self = .tool(try container.decode(ToolMessage.self, forKey: .tool))
        case let role:
            throw DecodingError.dataCorruptedError(forKey: .role, in: container, debugDescription: "Unknown message role \(role)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .user(let text):
            try container.encode("user", forKey: .role)
            try container.encode(text, forKey: .text)
        case .userImages(let text, let images):
            try container.encode("userImages", forKey: .role)
            try container.encode(text, forKey: .text)
            try container.encode(images, forKey: .images)
        case .assistant(let turn):
            try container.encode("assistant", forKey: .role)
            try container.encode(turn, forKey: .assistant)
        case .tool(let message):
            try container.encode("tool", forKey: .role)
            try container.encode(message, forKey: .tool)
        }
    }
}
