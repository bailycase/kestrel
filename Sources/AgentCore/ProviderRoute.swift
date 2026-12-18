import Foundation

/// A process owns one credential boundary. Switching models never changes the destination.
package struct ProviderRoute {
    package let id: String
    package let endpoint: URL
    package let key: String

    #if os(macOS)
    package func availableIDs(session: URLSession = ChatGPTHTTP.session) async throws -> [String] {
        guard !key.isEmpty, id != "gemini" else { throw Invalid("Expected an API-key endpoint") }
        struct Page: Decodable {
            struct Model: Decodable { let id: String }
            let data: [Model]
        }
        struct ClaudeCursor: Decodable {
            let has_more: Bool?
            let last_id: String?
        }
        var ids = [String]()
        var seen = Set<String>()
        var cursors = Set<String>()
        var cursor: String?
        var remaining = 8 * 1024 * 1024
        for _ in 0..<10 {
            var request = URLRequest(url: endpoint.appendingPathComponent("models"), timeoutInterval: 15)
            if id == "anthropic" {
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue(AnthropicHTTP.apiVersion, forHTTPHeaderField: "anthropic-version")
                request.url?.append(queryItems: [URLQueryItem(name: "limit", value: "100")])
                if let cursor { request.url?.append(queryItems: [URLQueryItem(name: "after_id", value: cursor)]) }
            } else {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, status) = try await ChatGPTHTTP.data(request, session: session, maxBytes: remaining)
            guard status == 200 else { throw Invalid("Catalog HTTP \(status)") }
            remaining -= data.count
            let page = try JSONDecoder().decode(Page.self, from: data)
            for model in page.data where !model.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                model.id.rangeOfCharacter(from: .controlCharacters) == nil && seen.insert(model.id).inserted {
                ids.append(model.id)
            }
            guard id == "anthropic" else { return ids }
            let pagination = try JSONDecoder().decode(ClaudeCursor.self, from: data)
            guard pagination.has_more == true else { return ids }
            guard remaining > 0, let next = pagination.last_id, !next.isEmpty, cursors.insert(next).inserted else {
                throw Invalid("Invalid catalog cursor")
            }
            cursor = next
        }
        throw Invalid("Too many catalog pages")
    }
    #endif

    package struct Invalid: Error, CustomStringConvertible {
        package let description: String
        init(_ reason: String) { description = reason }
    }

    package init(name: String?, base: String?, key: String?, environment: [String: String]) throws {
        if name == "anthropic" {
            guard base == nil else { throw Invalid("Anthropic uses a fixed endpoint") }
            id = "anthropic"
            endpoint = URL(string: "https://api.anthropic.com/v1")!
            self.key = key ?? environment["ANTHROPIC_API_KEY"] ?? ""
            return
        }
        if name == "gemini" {
            guard base == nil, key == nil, let project = environment["GOOGLE_CLOUD_PROJECT"],
                  project.range(of: #"^[a-z0-9][a-z0-9-]{4,28}[a-z0-9]$"#, options: .regularExpression) != nil else {
                throw Invalid("Gemini requires GOOGLE_CLOUD_PROJECT and uses Google OAuth, not --base-url or --api-key")
            }
            id = "gemini"
            endpoint = URL(string: "https://aiplatform.googleapis.com/v1/projects/\(project)/locations/global/endpoints/openapi")!
            self.key = ""
            return
        }
        let defaults = ["deepseek":"https://api.deepseek.com", "kimi":"https://api.moonshot.ai/v1", "openai-api":"https://api.openai.com/v1"]
        let raw = base ?? name.flatMap { defaults[$0] } ?? environment["HARNESS_BASE_URL"] ?? "https://api.deepseek.com"
        guard let url = URL(string: raw), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]"].contains(host)) else {
            throw Invalid("use an HTTPS API base URL or HTTP on loopback, without credentials, query or fragment")
        }
        let known: String? = switch host {
        case "api.deepseek.com": "deepseek"
        case "api.moonshot.ai", "api.moonshot.cn": "kimi"
        case "api.openai.com": "openai-api"
        default: nil
        }
        let label = name ?? known ?? "compatible"
        guard label.range(of: #"^[a-z][a-z0-9_-]{0,63}$"#, options: .regularExpression) != nil,
              !["openai", "gemini", "anthropic"].contains(label) else { throw Invalid("invalid or reserved endpoint provider name") }
        if let name, defaults[name] == nil, base == nil, environment["HARNESS_BASE_URL"] == nil {
            throw Invalid("--provider \(name) requires --base-url")
        }
        id = label
        endpoint = url
        // Never forward an unrelated account key to an arbitrary endpoint.
        let variable = ["deepseek":"DEEPSEEK_API_KEY", "kimi":"KIMI_API_KEY", "openai-api":"OPENAI_API_KEY"][label]
        self.key = key ?? environment["HARNESS_API_KEY"] ?? (known == label ? variable.flatMap { environment[$0] } : nil) ?? ""
    }
}
