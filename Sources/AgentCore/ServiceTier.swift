import Foundation

/// The speed a host picked for a thread, read by the provider on every request, so a change
/// applies from the next model call. Only providers that take OpenAI's `service_tier` hold one.
package final class ServiceTierSetting: @unchecked Sendable {
    package static let tiers = ["standard", "fast"]
    private let lock = NSLock()
    private var fast: Bool

    package init(fast: Bool = false) { self.fast = fast }

    package var isFast: Bool {
        get { lock.withLock { fast } }
        set { lock.withLock { fast = newValue } }
    }

    package var tier: String { isFast ? "fast" : "standard" }
    /// What the request carries: nothing for Standard.
    package var wireValue: String? { isFast ? "priority" : nil }
}
