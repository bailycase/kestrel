#if os(macOS)
import Foundation
import Security

/// A bundled host and its RPC child have the same main bundle. Never select an
/// identity from the working directory, a provider label or an environment variable.
package struct CredentialProfile: Sendable {
    package static let current = CredentialProfile(home: FileManager.default.homeDirectoryForCurrentUser,
        application: Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleIdentifier : nil)
    package let root: URL
    package let service: String

    package init(home: URL, application: String?) {
        let base = home.appendingPathComponent("Library/Application Support/Kestrel", isDirectory: true)
        if let application, application.range(of: #"^[a-zA-Z0-9][a-zA-Z0-9.-]+$"#, options: .regularExpression) != nil {
            root = base.appendingPathComponent("Hosts/\(application)", isDirectory: true)
            service = application + ".kestrel" // preserve existing host Keychain items
        } else {
            root = base
            service = "kestrel.cli.provider-keys"
        }
    }

    package struct Failure: Error {}
    private func query(_ id: String? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecUseDataProtectionKeychain as String: false]
        if let id { q[kSecAttrAccount as String] = id }
        return q
    }

    package func configured() throws -> Set<String> {
        var q = query()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw Failure() }
        return Set(rows.compactMap { $0[kSecAttrAccount as String] as? String }).intersection(ProviderRoute.trustedEndpoints.keys)
    }

    package func key(_ id: String) -> String? {
        guard ProviderRoute.trustedEndpoints[id] != nil else { return nil }
        var q = query(id)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    package func save(_ key: String, for id: String) throws {
        guard ProviderRoute.trustedEndpoints[id] != nil, ProviderRoute.isUsableKey(key) else { throw Failure() }
        var q = query(id)
        let data = Data(key.utf8)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Failure() }
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = "Kestrel \(id)"
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Failure() }
    }

    package func remove(_ id: String) throws {
        guard ProviderRoute.trustedEndpoints[id] != nil else { throw Failure() }
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure() }
    }
}
#endif
