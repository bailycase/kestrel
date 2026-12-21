#if os(macOS) || os(Linux)

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a tool adapter needs of an MCP server, whichever way it is reached.
public protocol MCPToolCalling: Sendable {
    func call(name: String, arguments: JSONValue) async throws -> (text: String, images: [ImageAttachment])
}

extension MCPClient: MCPToolCalling {}

/// Who signs a remote server's requests in when Kestrel's host does (`"auth":"host"`), as MCP's OAuth runs in pi: the
/// value is asked for before each request (a value about to expire is renewed first), a refusal (401, or 403 asking for
/// more scope) is reported once and the request goes again with whatever that left, and a second refusal means only a
/// new sign-in helps.
public protocol MCPAuthorization: Sendable {
    /// The `Authorization` value for the next request; nil sends none.
    func authorization() async throws -> String?
    /// The server refused the request that carried `sent` (nil: none); `challenge` is its `WWW-Authenticate`. Throws
    /// `MCPError.signInRequired` when only a new sign-in helps.
    func refused(_ sent: String?, challenge: String?) async throws
    /// The server refused the request again after `refused`: the error that says to sign in.
    func signInRequired(after sent: String?) -> MCPError
}

/// A client for an MCP server reached over HTTP (the Streamable HTTP transport): each request is a POST of one
/// JSON-RPC message, answered by a JSON body or by a server-sent event stream that carries the response. The
/// session id the server gives at `initialize` goes on every later request.
///
/// Authorization is the caller's: whatever headers it gives are sent as they are, and `authorization`, when given, signs
/// each request in (`MCPAuthorization`). Without it a 401 is reported as such, so a host that signs people in can say to
/// sign in.
public final class MCPHTTPClient: MCPToolCalling, @unchecked Sendable {
    public let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let timeout: TimeInterval
    private let authorization: (any MCPAuthorization)?
    private let lock = NSLock()
    private var nextID = 1
    private var sessionID: String?
    private var negotiated = MCPClient.protocolVersion
    /// What the last request was signed in with, for the session's closing request.
    private var lastAuthorization: String?

    public init(url: URL, headers: [String: String] = [:], timeout: TimeInterval = 30, session: URLSession = .shared,
                authorization: (any MCPAuthorization)? = nil) {
        self.url = url
        self.headers = headers
        self.timeout = timeout
        self.session = session
        self.authorization = authorization
    }

    public func initialize(protocolVersion: String = MCPClient.protocolVersion) async throws -> MCPServerInfo {
        let result = try await request(method: "initialize", params: .object([
            "protocolVersion": .string(protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string(MCPClient.clientName), "version": .string(MCPClient.clientVersion)]),
        ]))
        if let version = result["protocolVersion"]?.stringValue { lock.withLock { negotiated = version } }
        _ = try await post(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]), expecting: nil)
        guard let name = result["serverInfo"]?["name"]?.stringValue else {
            throw MCPError.malformedMessage("initialize result has no serverInfo name")
        }
        return MCPServerInfo(name: name, version: result["serverInfo"]?["version"]?.stringValue ?? "")
    }

    /// Lists the server's tools, following `nextCursor` for at most 20 pages.
    public func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<20 {
            let result = try await request(method: "tools/list", params: .object(cursor.map { ["cursor": .string($0)] } ?? [:]))
            guard case .array(let entries)? = result["tools"] else { throw MCPError.malformedMessage("tools/list result has no tools array") }
            for entry in entries {
                guard let name = entry["name"]?.stringValue else { continue }
                tools.append(MCPTool(name: name, description: entry["description"]?.stringValue ?? "", inputSchema: entry["inputSchema"] ?? .object([:])))
            }
            cursor = result["nextCursor"]?.stringValue
            if cursor?.isEmpty != false { break }
        }
        return tools
    }

    public func call(name: String, arguments: JSONValue) async throws -> (text: String, images: [ImageAttachment]) {
        let result = try await request(method: "tools/call", params: .object(["name": .string(name), "arguments": arguments]))
        var blocks: [String] = []
        var images: [ImageAttachment] = []
        if case .array(let content)? = result["content"] {
            for block in content {
                if block["type"]?.stringValue == "image", let data = block["data"]?.stringValue, let type = block["mimeType"]?.stringValue {
                    images.append(ImageAttachment(data: data, mimeType: type))
                } else if block["type"]?.stringValue == "text", let text = block["text"]?.stringValue {
                    blocks.append(text)
                }
            }
        }
        let text = blocks.joined(separator: "\n")
        if result["isError"]?.boolValue == true {
            throw MCPError.serverError(code: MCPClient.toolErrorCode, message: text.isEmpty ? "tool \(name) reported an error" : text)
        }
        return (text, images)
    }

    /// Tells the server the session is over. Nothing waits on it.
    public func close() {
        guard let (id, signedIn) = lock.withLock({ sessionID.map { ($0, lastAuthorization) } }) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let signedIn { request.setValue(signedIn, forHTTPHeaderField: "Authorization") }
        request.setValue(id, forHTTPHeaderField: "Mcp-Session-Id")
        session.dataTask(with: request).resume()
    }

    private func request(method: String, params: JSONValue) async throws -> JSONValue {
        let id = lock.withLock { () -> String in
            defer { nextID += 1 }
            return String(nextID)
        }
        let message: JSONValue = .object(["jsonrpc": .string("2.0"), "id": .string(id), "method": .string(method), "params": params])
        guard let response = try await post(message, expecting: id) else {
            throw MCPError.malformedMessage("\(method) got no response")
        }
        if let error = response["error"] {
            let code: Int
            if case .number(let number)? = error["code"] { code = Int(exactly: number) ?? 0 } else { code = 0 }
            throw MCPError.serverError(code: code, message: error["message"]?.stringValue ?? "unknown error")
        }
        guard let result = response["result"] else { throw MCPError.malformedMessage("\(method) response has no result") }
        return result
    }

    /// Posts one message and answers the response whose id is `expecting`, from a JSON body or an event stream. A
    /// notification (`expecting` nil) answers nil.
    private func post(_ message: JSONValue, expecting: String?) async throws -> JSONValue? {
        let body = try JSONEncoder().encode(message)
        var data = Data(), http: HTTPURLResponse?
        for attempt in 0..<2 {
            let signedIn = try await authorization?.authorization()
            var request = URLRequest(url: url, timeoutInterval: timeout)
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            let (known, version) = lock.withLock { (sessionID, negotiated) }
            if let known { request.setValue(known, forHTTPHeaderField: "Mcp-Session-Id") }
            request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            if authorization != nil {
                request.setValue(signedIn, forHTTPHeaderField: "Authorization")
                lock.withLock { lastAuthorization = signedIn }
            }

            let reply: URLResponse
            do { (data, reply) = try await session.data(for: request) } catch let error as URLError where error.code == .timedOut {
                throw MCPError.timeout("the server at \(url.host ?? url.absoluteString) did not answer within \(timeout)s")
            } catch {
                throw MCPError.connectionClosed("\(url.host ?? url.absoluteString): \(error.localizedDescription)")
            }
            guard let answer = reply as? HTTPURLResponse else { throw MCPError.malformedMessage("not an HTTP response") }
            http = answer
            guard let authorization, Self.asksForAuthorization(answer) else { break }
            // Refused once: whoever signs it in has its say, and the request goes again with what that left.
            if attempt == 0 {
                try await authorization.refused(signedIn, challenge: answer.value(forHTTPHeaderField: "WWW-Authenticate"))
                continue
            }
            throw authorization.signInRequired(after: signedIn)
        }
        guard let http else { throw MCPError.malformedMessage("not an HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw MCPError.serverError(code: http.statusCode, message: "\(url.host ?? "the server") refused the request: sign in to it again")
            }
            throw MCPError.serverError(code: http.statusCode, message: "HTTP \(http.statusCode) from \(url.host ?? "the server")")
        }
        if message["method"]?.stringValue == "initialize", let id = http.value(forHTTPHeaderField: "Mcp-Session-Id") {
            lock.withLock { sessionID = id }
        }
        guard let expecting else { return nil }
        let decoder = JSONDecoder()
        func matches(_ value: JSONValue) -> Bool {
            switch value["id"] {
            case .string(let id)?: return id == expecting
            case .number(let id)?: return Int(exactly: id).map(String.init) == expecting
            default: return false
            }
        }
        if (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream") {
            // Events are separated by a blank line; an event's `data:` lines join with newlines.
            for event in String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n") {
                let payload = event.split(separator: "\n", omittingEmptySubsequences: false)
                    .filter { $0.hasPrefix("data:") }
                    .map { $0.dropFirst(5).drop(while: { $0 == " " }) }
                    .joined(separator: "\n")
                guard !payload.isEmpty, let value = try? decoder.decode(JSONValue.self, from: Data(payload.utf8)), matches(value) else { continue }
                return value
            }
            throw MCPError.malformedMessage("the event stream ended without a response")
        }
        guard let value = try? decoder.decode(JSONValue.self, from: data) else { throw MCPError.malformedMessage("the response is not JSON") }
        // A batch answers as an array.
        if case .array(let values) = value { return values.first(where: matches) }
        guard matches(value) else { throw MCPError.malformedMessage("mismatched response id") }
        return value
    }

    /// A 401, or a 403 whose bearer challenge asks for more scope (step-up authorization).
    static func asksForAuthorization(_ response: HTTPURLResponse) -> Bool {
        if response.statusCode == 401 { return true }
        guard response.statusCode == 403, let challenge = response.value(forHTTPHeaderField: "WWW-Authenticate") else { return false }
        return challenge.range(of: #"(^|[\s,])error="?insufficient_scope"?"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

#endif
