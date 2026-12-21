import AgentCore
import Foundation

/// One `--mcp` value, read: a command line split on spaces, a JSON array of words, or a JSON object that names a
/// server, `{"name","command":[…],"env":{…},"cwd"}` (stdio) or `{"name","url","headers":{…}}` (Streamable HTTP), either
/// with an optional `"tools":[…]` allow-list and `"timeout"` in seconds. A named Streamable HTTP server with `"auth":"host"`
/// is one the host signs in to: Kestrel asks the host for each request's `Authorization` (`HostSignIns`) and holds no
/// refresh token or sign-in of its own. `"exclude":[…]` offers every tool but those. `"readOnly":{"writes":[…],"reason"}`
/// keeps its write tools from running: each is offered, and a call is answered with `reason` (`{tool}` is the tool's name).
/// A write is a tool whose name (`mcp__<name>__<tool>`, each character but letters, digits and `_` read as `_`) matches one
/// of `writes` (`*` matches anything), or, with none given, any tool the server doesn't mark read-only (`readOnlyHint`).
///
/// A named server's `url`, and its `env` and `headers` values, may hold `${NAME}`, or `${NAME:-fallback}`, which are expanded from this
/// process's environment at launch, so a host can hand a secret over in the environment rather than on the command line.
/// A variable that is not set fails that server alone, named in the error; a value never is.
struct MCPServerSpec: Equatable {
    enum Transport: Equatable {
        case stdio(command: [String], environment: [String: String], cwd: URL?)
        case http(url: URL, headers: [String: String])
    }

    /// Why a server can't start, said without any value it holds.
    struct Problem: Error, Equatable, CustomStringConvertible {
        let description: String
    }

    /// Prefixes its tools' names (`mcp__<name>__<tool>`) when given.
    var name: String?
    var transport: Transport
    /// Only these of the server's tools are offered, when given.
    var tools: Set<String>?
    /// How long one request may take, in place of `--mcp-timeout`.
    var timeout: Double?
    /// The host signs it in (`"auth":"host"`).
    var hostSignIn = false
    /// These of the server's tools are never offered.
    var exclude: Set<String> = []
    /// Its write tools may not run here.
    var readOnly: ReadOnly?

    struct ReadOnly: Equatable {
        /// Patterns over a tool's full name; empty: every tool the server doesn't mark read-only.
        var writes: [String]
        var reason: String
    }

    /// What a problem calls the server: its name, never its command or address, which may hold a token.
    static func label(_ raw: String) -> String {
        guard raw.hasPrefix("{"), let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              let name = object["name"] as? String else { return "server" }
        return String(name.prefix(200))
    }

    static func parse(_ raw: String, cwd: URL, environment: [String: String]) throws(Problem) -> MCPServerSpec {
        if raw.hasPrefix("[") {
            guard let words = try? JSONDecoder().decode([String].self, from: Data(raw.utf8)), !words.isEmpty else {
                throw Problem(description: "the command is not a JSON array of words")
            }
            return MCPServerSpec(transport: .stdio(command: words, environment: [:], cwd: nil))
        }
        guard raw.hasPrefix("{") else {
            let words = raw.split(separator: " ").map(String.init)
            guard !words.isEmpty else { throw Problem(description: "no command") }
            return MCPServerSpec(transport: .stdio(command: words, environment: [:], cwd: nil))
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            throw Problem(description: "not a JSON object")
        }
        var spec = MCPServerSpec(transport: .stdio(command: [], environment: [:], cwd: nil))
        if let name = object["name"] {
            guard let name = name as? String, !name.isEmpty,
                  name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }) else {
                throw Problem(description: "a name is letters, digits, - and _")
            }
            spec.name = name
        }
        if let tools = object["tools"] {
            guard let names = tools as? [String] else { throw Problem(description: "\"tools\" is a list of tool names") }
            spec.tools = Set(names)
        }
        if let excluded = object["exclude"] {
            guard let names = excluded as? [String] else { throw Problem(description: "\"exclude\" is a list of tool names") }
            spec.exclude = Set(names)
        }
        if let readOnly = object["readOnly"] {
            guard let rule = readOnly as? [String: Any], let reason = rule["reason"] as? String, !reason.isEmpty,
                  let writes = (rule["writes"] ?? [String]()) as? [String] else {
                throw Problem(description: "\"readOnly\" is {\"writes\":[…],\"reason\":\"…\"}")
            }
            spec.readOnly = ReadOnly(writes: writes, reason: reason)
        }
        if let timeout = object["timeout"] {
            guard let seconds = timeout as? Double, seconds > 0 else { throw Problem(description: "\"timeout\" is a number of seconds") }
            spec.timeout = seconds
        }
        func strings(_ key: String) throws(Problem) -> [String: String] {
            guard let value = object[key] else { return [:] }
            guard let map = value as? [String: String] else { throw Problem(description: "\"\(key)\" maps names to strings") }
            var expanded: [String: String] = [:]
            for (name, text) in map { expanded[name] = try expand(text, environment: environment) }
            return expanded
        }
        if let address = object["url"] {
            guard let address = address as? String else { throw Problem(description: "the url is not an http or https address") }
            guard let url = URL(string: try expand(address, environment: environment)), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                throw Problem(description: "the url is not an http or https address")
            }
            spec.transport = .http(url: url, headers: try strings("headers"))
            if let auth = object["auth"] {
                guard auth as? String == "host", spec.name != nil else {
                    throw Problem(description: "\"auth\" is \"host\", for a named server the host signs in to")
                }
                spec.hostSignIn = true
            }
        } else {
            if object["auth"] != nil { throw Problem(description: "\"auth\" is for a server with a url") }
            guard let words = object["command"] as? [String], !words.isEmpty else {
                throw Problem(description: "it needs a \"command\" (a list of words) or a \"url\"")
            }
            var folder: URL?
            if let path = object["cwd"] {
                guard let path = path as? String, !path.isEmpty else { throw Problem(description: "\"cwd\" is a folder") }
                let expanded = path == "~" || path.hasPrefix("~/") ? NSString(string: path).expandingTildeInPath : path
                let absolute = expanded.hasPrefix("/") ? expanded : cwd.appendingPathComponent(expanded).path
                folder = URL(fileURLWithPath: NSString(string: absolute).standardizingPath)
            }
            spec.transport = .stdio(command: words, environment: try strings("env"), cwd: folder)
        }
        return spec
    }

    /// `text` with each `${NAME}` and `${NAME:-fallback}` replaced from `environment`. A fallback stands in for a variable
    /// that is unset or empty; one with neither is a problem naming the variable. Anything else stays as written.
    static func expand(_ text: String, environment: [String: String]) throws(Problem) -> String {
        guard text.contains("${") else { return text }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            out += rest[..<open.lowerBound]
            let body = rest[open.upperBound...]
            guard let close = body.firstIndex(of: "}") else {
                out += rest[open.lowerBound...]
                return out
            }
            let inside = body[..<close]
            let name = inside.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
            let tail = inside.dropFirst(name.count)
            if let first = name.first, !first.isNumber, tail.isEmpty || tail.hasPrefix(":-") {
                if let value = environment[String(name)], !(value.isEmpty && !tail.isEmpty) {
                    out += value
                } else if !tail.isEmpty {
                    out += tail.dropFirst(2)
                } else {
                    throw Problem(description: "${\(name)} is not set")
                }
            } else {
                out += rest[open.lowerBound...close]
            }
            rest = body[body.index(after: close)...]
        }
        return out + rest
    }

    /// Whether the model is offered a tool of this server's.
    func offers(_ tool: String) -> Bool { (tools?.contains(tool) ?? true) && !exclude.contains(tool) }

    /// What the model is told instead of a call to `tool`, offered as `name`, when it may not run here.
    func refusal(_ tool: MCPTool, as name: String) -> String? {
        guard let readOnly else { return nil }
        let sanitized = String(name.unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") ? Character($0) : "_" })
        let write = readOnly.writes.isEmpty ? !tool.readOnly : readOnly.writes.contains { Self.matches(sanitized, pattern: $0) }
        return write ? readOnly.reason.replacingOccurrences(of: "{tool}", with: name) : nil
    }

    /// Whether `text` is `pattern`, where each `*` matches any run of characters.
    static func matches(_ text: String, pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return text == pattern }
        guard text.hasPrefix(parts[0]), text.hasSuffix(parts[parts.count - 1]),
              text.count >= parts[0].count + parts[parts.count - 1].count else { return false }
        var rest = Substring(text.dropFirst(parts[0].count).dropLast(parts[parts.count - 1].count))
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let found = rest.range(of: part) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
}
