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

/// A client for an MCP server reached over HTTP (the Streamable HTTP transport): each request is a POST of one
/// JSON-RPC message, answered by a JSON body or by a server-sent event stream that carries the response. The
/// session id the server gives at `initialize` goes on every later request.
///
/// Authorization is the caller's: whatever headers it gives are sent as they are. A 401 is reported as such, so a
/// host that signs people in can say to sign in.
public final class MCPHTTPClient: MCPToolCalling, @unchecked Sendable {
    public let url: URL
    private let headers: [String: String]
    private let session: URLSession
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var nextID = 1
    private var sessionID: String?
    private var negotiated = MCPClient.protocolVersion

    public init(url: URL, headers: [String: String] = [:], timeout: TimeInterval = 30, session: URLSession = .shared) {
        self.url = url
        self.headers = headers
        self.timeout = timeout
        self.session = session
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
        guard let id = lock.withLock({ sessionID }) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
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
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(message)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        let (known, version) = lock.withLock { (sessionID, negotiated) }
        if let known { request.setValue(known, forHTTPHeaderField: "Mcp-Session-Id") }
        request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let data: Data, reply: URLResponse
        do { (data, reply) = try await session.data(for: request) } catch let error as URLError where error.code == .timedOut {
            throw MCPError.timeout("the server at \(url.host ?? url.absoluteString) did not answer within \(timeout)s")
        } catch {
            throw MCPError.connectionClosed("\(url.host ?? url.absoluteString): \(error.localizedDescription)")
        }
        guard let http = reply as? HTTPURLResponse else { throw MCPError.malformedMessage("not an HTTP response") }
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
}

#endif
