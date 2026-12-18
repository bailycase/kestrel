import Foundation

/// Static facts about one model, copied from the provider's published model list.
/// Data only: nothing here reaches the network or depends on the provider or the loop.
public struct ModelInfo: Sendable, Equatable {
    public var id: String
    /// Display name. DeepSeek's model list publishes none, so it is the id.
    public var name: String
    public var contextWindow: Int
    public var maxOutputTokens: Int
    public var supportsThinking: Bool
    /// Effort values the thinking parameter accepts, in the provider's order.
    /// Empty when thinking is unsupported, and also when thinking is supported
    /// but no effort values are published for the model.
    public var thinkingLevels: [String]
    /// Effort to send when the caller wants thinking but names no level.
    /// `nil` when nothing is published to fall back on.
    public var defaultThinkingLevel: String?
    public var supportsImages: Bool

    public init(
        id: String,
        name: String,
        contextWindow: Int,
        maxOutputTokens: Int,
        supportsThinking: Bool,
        thinkingLevels: [String] = [],
        defaultThinkingLevel: String? = nil,
        supportsImages: Bool = false
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.supportsThinking = supportsThinking
        self.thinkingLevels = thinkingLevels
        self.defaultThinkingLevel = defaultThinkingLevel
        self.supportsImages = supportsImages
    }
}

public enum ModelCatalog {
    /// Verified against https://api.deepseek.com/models on 2026-11-20. Only
    /// models confirmed there are listed; nothing is extrapolated from one id
    /// to another.
    public static let known: [ModelInfo] = [
        ModelInfo(
            id: "deepseek-flash",
            name: "deepseek-flash",
            contextWindow: 1_048_576,
            maxOutputTokens: 393_216,
            supportsThinking: true,
            thinkingLevels: ["low", "high", "max"],
            defaultThinkingLevel: "high",
            supportsImages: true
        ),
        // The model list confirms thinking support and no image input for this
        // id, but publishes no effort levels, so none are assumed here.
        ModelInfo(
            id: "deepseek-v4-pro",
            name: "deepseek-v4-pro",
            contextWindow: 1_048_576,
            maxOutputTokens: 393_216,
            supportsThinking: true,
            supportsImages: false
        ),
    ]

    public static func model(id: String) -> ModelInfo? {
        known.first { $0.id == id }
    }

    /// Empty for an unknown model, which callers read as "no thinking parameter".
    public static func thinkingLevels(for model: String) -> [String] {
        self.model(id: model)?.thinkingLevels ?? []
    }

    /// `nil` means "send no thinking parameter". A missing level on a model with
    /// a published default becomes that default; an unrecognised level does too,
    /// since the API would reject the value the caller typed.
    public static func normalizedThinkingLevel(_ level: String?, for model: String) -> String? {
        guard let info = self.model(id: model) else { return nil }
        return normalizedThinkingLevel(level, for: info)
    }

    /// Split out so tests can cover models the catalog deliberately omits.
    static func normalizedThinkingLevel(_ level: String?, for info: ModelInfo) -> String? {
        guard info.supportsThinking else { return nil }
        let trimmed = level?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let requested = (trimmed?.isEmpty ?? true) ? nil : trimmed
        // No published effort values: hand a named level through rather than
        // guess which ones the model accepts. Without a named level there is
        // nothing to send.
        if info.thinkingLevels.isEmpty { return requested }
        guard let requested, info.thinkingLevels.contains(requested) else {
            return info.defaultThinkingLevel
        }
        return requested
    }
}
