import Foundation

public struct ChatRequest: Sendable {
    public var model: String
    /// Prepended to `messages` on the wire. Not part of stored history.
    public var systemPrompt: String?
    public var messages: [Message]
    public var tools: [ToolDefinition]
    /// Provider thinking setting: "off" disables it, a level enables it.
    public var thinkingLevel: String?
    /// OpenAI's `service_tier` for this request. A provider sets it from its own `ServiceTierSetting`; callers leave it nil.
    package var serviceTier: String?
    /// OpenAI's `prompt_cache_key` and `prompt_cache_retention`. A provider sets them for endpoints that take them.
    package var promptCacheKey: String?
    package var promptCacheRetention: String?

    // Benchmark attribution only; never encoded into provider requests.
    package enum Purpose: Sendable {
        case chat(turn: Int, attempt: Int)
        case compaction
    }
    package var purpose: Purpose?

    public init(
        model: String,
        systemPrompt: String? = nil,
        messages: [Message],
        tools: [ToolDefinition] = [],
        thinkingLevel: String? = nil
    ) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.messages = messages
        self.tools = tools
        self.thinkingLevel = thinkingLevel
    }
}

/// Deltas as they arrive, then one complete turn. Assembling streamed tool-call
/// fragments is the provider's job, so the loop only ever sees a finished turn.
public enum ProviderEvent: Sendable {
    case textDelta(String)
    case reasoningDelta(String)
    /// The first fragment of a tool call, once its index and name are known.
    case toolCallStarted(index: Int, id: String, name: String)
    /// A piece of the call's JSON arguments, in arrival order.
    case toolCallDelta(index: Int, fragment: String)
    /// The assembled call, before `done` carries the whole turn.
    case toolCallFinished(index: Int, call: ToolCall)
    /// Terminal event. Include final usage here and close the stream promptly.
    case done(turn: AssistantTurn, usage: Usage?)
}

/// How long a provider is asked to keep a conversation's prompt cache, as pi's `cacheRetention`:
/// `short` is each provider's default (Anthropic 5 minutes), `long` asks for Anthropic's 1 hour
/// and OpenAI's 24 hours where the endpoint takes it, `none` sends no cache hints.
package enum PromptCacheRetention: String, Sendable {
    case none, short, long

    /// `KESTREL_CACHE_RETENTION=long` or `none`; anything else is `short`.
    package static let configured = from(ProcessInfo.processInfo.environment)

    package static func from(_ environment: [String: String]) -> Self {
        environment["KESTREL_CACHE_RETENTION"].flatMap { Self(rawValue: $0.lowercased()) } ?? .short
    }

    /// A conversation's cache key as OpenAI takes it: at most 64 characters, like pi's.
    package static func key(_ conversation: String?) -> String? {
        guard let conversation, !conversation.isEmpty else { return nil }
        return String(String.UnicodeScalarView(conversation.unicodeScalars.prefix(64)))
    }

    /// A key that can also go in a header: visible ASCII only.
    static func headerValue(_ key: String?) -> String? {
        guard let key, key.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        return key
    }
}

public protocol ChatProvider: Sendable {
    func stream(_ request: ChatRequest) -> AsyncThrowingStream<ProviderEvent, Error>
}

/// A private stream for one append-only stretch of an agent run. Requests are
/// sequential, with a fixed model, prompt, tools and thinking setting. Only
/// messages (by appending) and diagnostic attribution can change.
protocol RunScopedChatProvider: ChatProvider {
    func forAppendOnlyRun(reusing previous: (any ChatProvider)?) -> any ChatProvider
}

extension RunScopedChatProvider {
    func forAppendOnlyRun() -> any ChatProvider { forAppendOnlyRun(reusing: nil) }
}

/// Failures a provider can report, kept distinct so the loop can hand the caller
/// something it can act on instead of a string to parse.
public enum ProviderError: Error, Sendable, Equatable, CustomStringConvertible {
    case unauthorized(status: Int, body: String)
    case rateLimited(status: Int, body: String, retryAfter: Double?)
    case contextOverflow(status: Int, body: String)
    case server(status: Int, body: String)
    case stream(String)
    case transport(String)

    public var description: String {
        switch self {
        case .unauthorized(let status, let body):
            return "authentication failed (HTTP \(status)): \(body)"
        case .rateLimited(_, let body, let retryAfter):
            if let retryAfter = Self.validRetryAfter(retryAfter) {
                return "rate limited, retry after \(Int(retryAfter))s: \(body)"
            }
            return "rate limited: \(body)"
        case .contextOverflow(_, let body):
            return "context window exceeded: \(body)"
        case .server(let status, let body):
            return "provider error (HTTP \(status)): \(body)"
        case .stream(let message):
            return "stream error: \(message)"
        case .transport(let message):
            return "network error: \(message)"
        }
    }

    /// Ignore hints that cannot be represented as whole seconds, including NaN and infinity.
    static func validRetryAfter(_ seconds: Double?) -> Double? {
        guard let seconds, seconds >= 0, Int(exactly: seconds.rounded(.towardZero)) != nil else { return nil }
        return seconds
    }

    /// Maps an HTTP status and body onto the most specific failure we know.
    public static func http(status: Int, body: String, retryAfter: Double? = nil) -> ProviderError {
        switch status {
        case 401, 403:
            return .unauthorized(status: status, body: body)
        case 429:
            return .rateLimited(status: status, body: body, retryAfter: retryAfter)
        case 400, 413, 422:
            if isContextOverflow(body) {
                return .contextOverflow(status: status, body: body)
            }
            return .server(status: status, body: body)
        default:
            return .server(status: status, body: body)
        }
    }

    private static func isContextOverflow(_ body: String) -> Bool {
        let message: String
        if let envelope = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] {
            let error = envelope["error"] as? [String: Any] ?? envelope
            if [error["code"], error["type"]].contains(where: { $0 as? String == "context_length_exceeded" }) {
                return true
            }
            // Parameter names and other metadata can mention the context limit
            // without the provider rejecting the conversation for its size.
            message = error["message"] as? String ?? error["detail"] as? String ?? envelope["error"] as? String ?? ""
        } else {
            message = body
        }
        let text = message.lowercased()
        return ["maximum context length", "context length exceeded", "context length is exceeded",
                "exceeds the context length", "exceeds the context window", "exceeds the model's context window",
                "exceeds the available context", "context window exceeded", "context window length was exceeded",
                "context window limit exceeded", "prompt is too long", "prompt too long"].contains { text.contains($0) }
    }
}
