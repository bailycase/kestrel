import Foundation

/// Credentials must not reach an agent's shell or a tool subprocess. Anything
/// that looks like a key or a token is dropped from the inherited environment.
public enum EnvironmentFilter {
    public static func sanitized(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        environment.filter { key, _ in
            let upper = key.uppercased()
            if upper.hasSuffix("_API_KEY") || upper.hasSuffix("API_KEY") { return false }
            if upper.hasSuffix("_TOKEN") || upper.hasSuffix("TOKEN") { return false }
            if upper.contains("SECRET") || upper.contains("PASSWORD") { return false }
            if upper.contains("CREDENTIAL") { return false }
            return true
        }
    }
}
