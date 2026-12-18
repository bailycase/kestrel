import Foundation

/// Prices in dollars per million tokens, from DeepSeek's published table.
/// DeepSeek charges peak and off-peak rates: peak is 01:00-04:00 and 06:00-10:00
/// UTC, Monday through Friday, and off-peak is half price.
public struct ModelPricing: Sendable, Equatable {
    public var cacheHitInput: Double
    public var cacheMissInput: Double
    public var output: Double

    public init(cacheHitInput: Double, cacheMissInput: Double, output: Double) {
        self.cacheHitInput = cacheHitInput
        self.cacheMissInput = cacheMissInput
        self.output = output
    }
}

public enum Pricing {
    public static let peak: [String: ModelPricing] = [
        "deepseek-flash": ModelPricing(cacheHitInput: 0.006, cacheMissInput: 0.30, output: 1.20),
        "deepseek-v4-pro": ModelPricing(cacheHitInput: 0.044, cacheMissInput: 1.32, output: 3.96),
        "deepseek-chat": ModelPricing(cacheHitInput: 0.006, cacheMissInput: 0.30, output: 1.20),
    ]

    public static func isPeak(_ date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.weekday, .hour], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour else { return false }
        guard weekday != 1, weekday != 7 else { return false }
        return (1..<4).contains(hour) || (6..<10).contains(hour)
    }

    public static func pricing(for model: String, at date: Date = Date()) -> ModelPricing? {
        guard let peakPrice = peak[model] else { return nil }
        guard !isPeak(date) else { return peakPrice }
        return ModelPricing(
            cacheHitInput: peakPrice.cacheHitInput / 2,
            cacheMissInput: peakPrice.cacheMissInput / 2,
            output: peakPrice.output / 2
        )
    }

    public static func cost(for usage: Usage, model: String, at date: Date = Date()) -> Double? {
        guard let price = pricing(for: model, at: date) else { return nil }
        return (Double(usage.cacheMissTokens) * price.cacheMissInput
            + Double(usage.cacheHitTokens) * price.cacheHitInput
            + Double(usage.outputTokens) * price.output) / 1_000_000
    }
}
