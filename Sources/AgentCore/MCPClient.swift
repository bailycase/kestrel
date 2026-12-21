import Foundation

#if os(macOS) || os(Linux)

/// A tool an MCP server offers. `inputSchema` is the server's JSON Schema, passed
/// on unchanged so the model sees the same arguments the server expects.
public struct MCPTool: Sendable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
    /// The server marks it read-only (`annotations.readOnlyHint`).
    public let readOnly: Bool

    public init(name: String, description: String, inputSchema: JSONValue, readOnly: Bool = false) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.readOnly = readOnly
    }

    /// One entry of a `tools/list` result.
    init?(listed entry: JSONValue) {
        guard let name = entry["name"]?.stringValue else { return nil }
        self.init(name: name, description: entry["description"]?.stringValue ?? "", inputSchema: entry["inputSchema"] ?? .object([:]),
                  readOnly: entry["annotations"]?["readOnlyHint"]?.boolValue == true)
    }
}

/// What a server calls itself during the `initialize` handshake.
public struct MCPServerInfo: Sendable, Equatable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

public enum MCPError: Error, Sendable, CustomStringConvertible {
    /// The server process could not be started.
    case launchFailed(String)
    /// The server answered a request with a JSON-RPC error.
    case serverError(code: Int, message: String)
    /// No response arrived before the request's deadline.
    case timeout(String)
    /// The server closed its end of the connection, or the client was closed.
    case connectionClosed(String)
    /// A message arrived that was not a usable JSON-RPC response.
    case malformedMessage(String)
    /// A server its host signs in to refused it, and only a new sign-in helps (`MCPAuthorization`): what to tell the model.
    case signInRequired(String)

    public var description: String {
        switch self {
        case .launchFailed(let message): "could not launch the MCP server: \(message)"
        case .serverError(let code, let message): "MCP server error \(code): \(message)"
        case .timeout(let message): "MCP request timed out: \(message)"
        case .connectionClosed(let message): "MCP connection closed: \(message)"
        case .malformedMessage(let message): "malformed MCP message: \(message)"
        case .signInRequired(let message): message
        }
    }
}

/// A minimal Model Context Protocol client over the stdio transport.
///
/// The client owns one long-lived child process. Messages travel as
/// newline-delimited JSON-RPC 2.0 on the child's stdin and stdout, as the MCP
/// spec's stdio transport describes; there are no `Content-Length` headers.
/// A background thread reads stdout and hands each complete line to whichever
/// request is waiting for its id, so a half-written line never blocks a request
/// and a notification is never mistaken for a response.
///
/// `posix_spawn` + `waitpid` rather than Foundation's `Process`, matching
/// `ProcessRunner`: `waitUntilExit()` can lose a child's termination and hang.
public final class MCPClient: @unchecked Sendable {
    /// Protocol version sent with `initialize` unless the caller asks for another.
    public static let protocolVersion = "2025-06-18"

    /// What the client calls itself in `initialize`.
    public static let clientName = "harness"
    public static let clientVersion = "0.1.0"

    /// Code used when a tool result carries `isError`, which is a tool failure
    /// rather than a protocol failure but should still reach the caller as a throw.
    public static let toolErrorCode = -32000

    /// The server's process id, for hosts that must clean up after a crash.
    public let processIdentifier: pid_t

    private let requestTimeout: TimeInterval
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var nextRequestID = 1
    private var pending: [String: PendingRequest] = [:]
    private var closeReason: String?
    private var closeStarted = false
    private var stdinDescriptor: Int32

    /// Spawns the server immediately, so a command that cannot start fails here
    /// with a clear error instead of at the first request.
    /// `environment` is added to this process's own for the server.
    public init(command: [String], cwd: URL? = nil, timeout: TimeInterval = 30, environment: [String: String] = [:]) throws {
        // posix_spawn does not search PATH, so a bare name like "python3" has to
        // be resolved here or every such server fails with ENOENT.
        var command = command
        if let first = command.first, !first.contains("/") {
            command[0] = Self.resolveExecutable(first)
        }
        let spawned = try spawnMCPServer(command: command, cwd: cwd, environment: environment)
        self.processIdentifier = spawned.pid
        self.stdinDescriptor = spawned.stdin
        self.requestTimeout = timeout
        // The reader owns the pipe's read end and only points back at the client
        // weakly, so neither the thread nor the descriptor outlives its use.
        let reader = PipeReader(descriptor: spawned.stdout, client: self)
        Thread.detachNewThread { reader.run() }
    }

    /// The path of `name` on PATH, or `name` itself when nothing matches.
    static func resolveExecutable(
        _ name: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        guard !name.contains("/") else { return name }
        let path = environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory))
                .appendingPathComponent(name)
                .path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return name
    }

    deinit {
        close()
    }

    /// Runs the `initialize` handshake and then tells the server it may start
    /// sending notifications.
    public func initialize(protocolVersion: String = MCPClient.protocolVersion) async throws -> MCPServerInfo {
        let result = try await request(method: "initialize", params: .object([
            "protocolVersion": .string(protocolVersion),
            "capabilities": .object([:]),
            "clientInfo": .object([
                "name": .string(MCPClient.clientName),
                "version": .string(MCPClient.clientVersion),
            ]),
        ]))

        // The notification has no id, so the server sends nothing back for it.
        try notify(method: "notifications/initialized", params: nil)

        guard let serverInfo = result["serverInfo"], let name = serverInfo["name"]?.stringValue else {
            throw MCPError.malformedMessage("initialize result has no serverInfo name")
        }
        return MCPServerInfo(name: name, version: serverInfo["version"]?.stringValue ?? "")
    }

    /// Lists the server's tools. Pagination is not followed; a tool without a
    /// name is skipped rather than reported as an empty one.
    public func listTools() async throws -> [MCPTool] {
        let result = try await request(method: "tools/list", params: .object([:]))
        guard let entries = result["tools"]?.mcpArray else {
            throw MCPError.malformedMessage("tools/list result has no tools array")
        }

        var tools: [MCPTool] = []
        for entry in entries {
            if let tool = MCPTool(listed: entry) { tools.append(tool) }
        }
        return tools
    }

    /// Calls a tool and returns the text of its content blocks. A result marked
    /// `isError` throws, with the server's text as the message.
    public func callTool(name: String, arguments: JSONValue) async throws -> String {
        try await call(name: name, arguments: arguments).text
    }

    /// Calls a tool and answers its text and the pictures it returned.
    public func call(name: String, arguments: JSONValue) async throws -> (text: String, images: [ImageAttachment]) {
        let result = try await request(method: "tools/call", params: .object([
            "name": .string(name),
            "arguments": arguments,
        ]))

        var blocks: [String] = []
        var images: [ImageAttachment] = []
        for block in result["content"]?.mcpArray ?? [] {
            if block["type"]?.stringValue == "image", let data = block["data"]?.stringValue, let type = block["mimeType"]?.stringValue {
                images.append(ImageAttachment(data: data, mimeType: type))
            }
            guard block["type"]?.stringValue == "text", let text = block["text"]?.stringValue else { continue }
            blocks.append(text)
        }
        let text = blocks.joined(separator: "\n")

        if result["isError"]?.boolValue == true {
            let message = text.isEmpty ? "tool \(name) reported an error" : text
            throw MCPError.serverError(code: MCPClient.toolErrorCode, message: message)
        }
        return (text, images)
    }

    /// Closes the server's stdin so it can exit, then reaps it. Safe to call
    /// more than once, from any thread, and from `deinit`.
    public func close() {
        var waiters: [PendingRequest] = []
        let descriptor: Int32 = locked {
            guard !closeStarted else { return -1 }
            closeStarted = true
            closeReason = "the MCP client was closed"
            waiters = Array(pending.values)
            pending.removeAll()
            let openDescriptor = stdinDescriptor
            stdinDescriptor = -1
            return openDescriptor
        }
        guard descriptor >= 0 else { return }

        for waiter in waiters {
            waiter.deliver(.failure(MCPError.connectionClosed("the MCP client was closed")))
        }
        closeDescriptor(descriptor)
        terminateAndReap()
    }

    // MARK: - Requests

    /// Sends a request and waits for the response carrying the same id.
    private func request(method: String, params: JSONValue) async throws -> JSONValue {
        let id = locked {
            let value = String(nextRequestID)
            nextRequestID += 1
            return value
        }
        let waiter = PendingRequest()
        try locked {
            if let closeReason { throw MCPError.connectionClosed(closeReason) }
            pending[id] = waiter
        }

        do {
            try send(.object([
                "jsonrpc": .string("2.0"),
                "id": .string(id),
                "method": .string(method),
                "params": params,
            ]))
        } catch {
            _ = locked { pending.removeValue(forKey: id) }
            throw error
        }

        return try await awaitResponse(waiter, id: id, method: method)
    }

    /// Writes a message that gets no response, so no id and no deadline.
    private func notify(method: String, params: JSONValue?) throws {
        var message: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "method": .string(method),
        ]
        if let params { message["params"] = params }
        try send(.object(message))
    }

    /// Installs the continuation and a deadline. The waiter holds a result that
    /// arrived before this point, so a fast server cannot race the install.
    private func awaitResponse(_ waiter: PendingRequest, id: String, method: String) async throws -> JSONValue {
        let timeout = requestTimeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self else { return }
                    let stillWaiting: Bool = self.locked { self.pending.removeValue(forKey: id) != nil }
                    guard stillWaiting else { return }
                    waiter.deliver(.failure(MCPError.timeout(
                        "\(method) got no response from the server within \(timeout)s"
                    )))
                }
            }
        } onCancel: { [weak self, waiter] in
            guard let self else { return }
            self.locked {
                if let registered = self.pending[id], registered === waiter {
                    self.pending.removeValue(forKey: id)
                }
            }
            waiter.deliver(.failure(MCPError.connectionClosed("\(method) was cancelled")))
        }
    }

    /// Serialises the whole message plus its newline onto the child's stdin.
    private func send(_ message: JSONValue) throws {
        var data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            throw MCPError.malformedMessage("could not encode \(message): \(error)")
        }
        data.append(0x0A)

        writeLock.lock()
        defer { writeLock.unlock() }
        let descriptor = locked { stdinDescriptor }
        guard descriptor >= 0 else {
            throw MCPError.connectionClosed(closeReason ?? "the connection to the server is closed")
        }
        try writeAll(descriptor, data)
    }

    // MARK: - Reading

    /// One complete line of the server's output, already split by the reader.
    fileprivate func handle(_ line: [UInt8]) {
        let trimmed = line.drop { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }
        guard !trimmed.isEmpty, let value = try? JSONValue.parse(Data(trimmed)), case .object(let fields) = value else {
            // The spec forbids anything else on stdout; a stray log line cannot be
            // matched to a request, so it is dropped rather than failing the connection.
            return
        }

        if let method = fields["method"] {
            guard let id = jsonRPCID(fields["id"]) else { return }
            let name = method.stringValue ?? ""
            try? send(.object([
                "jsonrpc": .string("2.0"),
                "id": .string(id),
                "error": .object([
                    "code": .number(-32601),
                    "message": .string("method not found: \(name)"),
                ]),
            ]))
            return
        }

        guard let id = jsonRPCID(fields["id"]), let waiter = locked({ pending.removeValue(forKey: id) }) else {
            return
        }
        if let error = fields["error"] {
            waiter.deliver(.failure(MCPError.serverError(
                code: error["code"]?.intValue ?? 0,
                message: error["message"]?.stringValue ?? "the server reported an error"
            )))
        } else if let result = fields["result"] {
            waiter.deliver(.success(result))
        } else {
            waiter.deliver(.failure(MCPError.malformedMessage("response \(id) has neither result nor error")))
        }
    }

    /// The server closed its stdout: nothing more can arrive, so every waiting
    /// request fails instead of sitting until its deadline.
    fileprivate func connectionDidClose() {
        finishWaiters(reason: "the server closed its output")
    }

    /// Fails everything still waiting, after the connection is gone.
    private func finishWaiters(reason: String) {
        var waiters: [PendingRequest] = []
        locked {
            if closeReason == nil { closeReason = reason }
            waiters = Array(pending.values)
            pending.removeAll()
        }
        for waiter in waiters {
            waiter.deliver(.failure(MCPError.connectionClosed(reason)))
        }
    }

    // MARK: - Child process

    /// Closes stdin so a well-behaved server exits on its own, then escalates to
    /// SIGTERM and SIGKILL, taking the whole process group down.
    private func terminateAndReap() {
        let pid = processIdentifier
        guard pid > 0 else { return }
        var status: Int32 = 0
        if waitForExit(pid, status: &status, within: 1.0) { return }
        kill(-pid, SIGTERM)
        if waitForExit(pid, status: &status, within: 0.5) { return }
        kill(-pid, SIGKILL)
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
    }

    private func waitForExit(_ pid: pid_t, status: inout Int32, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid || (reaped == -1 && errno != EINTR) { return true }
            Thread.sleep(forTimeInterval: 0.01)
        } while Date() < deadline
        return false
    }

    // MARK: - Helpers

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }
}

/// One request's rendezvous with its response. Holds a response that arrives
/// before the awaiting task installs its continuation, so nothing is lost.
private final class PendingRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<JSONValue, any Error>?
    private var result: Result<JSONValue, any Error>?

    func install(_ continuation: CheckedContinuation<JSONValue, any Error>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// Delivers the first outcome only; a late response after a timeout is dropped.
    func deliver(_ result: Result<JSONValue, any Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            return
        }
        self.result = result
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}

/// Reads the server's stdout until EOF and closes the pipe afterwards. Sits on
/// its own thread: a partial line simply waits in `buffer` for the rest, and a
/// line is only handled once it is complete.
private final class PipeReader: @unchecked Sendable {
    private let descriptor: Int32
    private weak var client: MCPClient?

    init(descriptor: Int32, client: MCPClient) {
        self.descriptor = descriptor
        self.client = client
    }

    func run() {
        var buffer: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let count = readChunk(descriptor, into: &chunk)
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
                var start = 0
                while let newline = buffer[start...].firstIndex(of: 0x0A) {
                    let line = Array(buffer[start..<newline])
                    start = newline + 1
                    client?.handle(line)
                }
                if start > 0 { buffer.removeFirst(start) }
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }

        closeDescriptor(descriptor)
        client?.connectionDidClose()
    }
}

// MARK: - POSIX plumbing

/// Starts the server with pipes on stdin and stdout, and a process group of its
/// own so `close` can stop everything it started.
private func spawnMCPServer(command: [String], cwd: URL?, environment: [String: String] = [:]) throws -> (pid: pid_t, stdin: Int32, stdout: Int32) {
    guard let executable = command.first, !executable.isEmpty else {
        throw MCPError.launchFailed("no executable given")
    }

    var inputPipe: [Int32] = [-1, -1]
    guard pipe(&inputPipe) == 0 else {
        throw MCPError.launchFailed("could not create a pipe: \(String(cString: strerror(errno)))")
    }
    var outputPipe: [Int32] = [-1, -1]
    guard pipe(&outputPipe) == 0 else {
        closeDescriptor(inputPipe[0])
        closeDescriptor(inputPipe[1])
        throw MCPError.launchFailed("could not create a pipe: \(String(cString: strerror(errno)))")
    }
    // The child must not inherit our ends, or its stdout never reaches EOF.
    setCloseOnExec(inputPipe[1])
    setCloseOnExec(outputPipe[0])

    var fileActions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fileActions)
    defer { posix_spawn_file_actions_destroy(&fileActions) }
    posix_spawn_file_actions_adddup2(&fileActions, inputPipe[0], STDIN_FILENO)
    posix_spawn_file_actions_adddup2(&fileActions, outputPipe[1], STDOUT_FILENO)
    if let cwd {
        let changed = posix_spawn_file_actions_addchdir_np(&fileActions, cwd.path)
        guard changed == 0 else {
            closeDescriptor(inputPipe[0])
            closeDescriptor(inputPipe[1])
            closeDescriptor(outputPipe[0])
            closeDescriptor(outputPipe[1])
            throw MCPError.launchFailed("could not enter \(cwd.path): \(String(cString: strerror(changed)))")
        }
    }

    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
    posix_spawnattr_setpgroup(&attributes, 0)

    let argv = CStringArray(command)
    let envp = CStringArray(ProcessInfo.processInfo.environment.merging(environment) { $1 }.map { "\($0.key)=\($0.value)" })

    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, executable, &fileActions, &attributes, argv.pointers, envp.pointers)
    guard spawned == 0 else {
        closeDescriptor(inputPipe[0])
        closeDescriptor(inputPipe[1])
        closeDescriptor(outputPipe[0])
        closeDescriptor(outputPipe[1])
        throw MCPError.launchFailed("could not start \(executable): \(String(cString: strerror(spawned)))")
    }

    // The parent keeps the write end of the child's stdin and the read end of its stdout.
    closeDescriptor(inputPipe[0])
    closeDescriptor(outputPipe[1])
    return (pid, inputPipe[1], outputPipe[0])
}

private func closeDescriptor(_ descriptor: Int32) {
    guard descriptor >= 0 else { return }
    close(descriptor)
}

private func setCloseOnExec(_ descriptor: Int32) {
    guard descriptor >= 0 else { return }
    _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
}

private func writeAll(_ descriptor: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            guard let base = raw.baseAddress else { return }
            let written = write(descriptor, base.advanced(by: offset), raw.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                throw MCPError.connectionClosed(
                    "could not write to the server: \(String(cString: strerror(errno)))"
                )
            }
        }
    }
}

private func readChunk(_ descriptor: Int32, into storage: inout [UInt8]) -> Int {
    storage.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return 0 }
        return read(descriptor, base, raw.count)
    }
}

/// Owns the C strings handed to `posix_spawn` and frees them afterwards.
private final class CStringArray {
    let pointers: [UnsafeMutablePointer<CChar>?]

    init(_ strings: [String]) {
        var pointers = strings.map { strdup($0) }
        pointers.append(nil)
        self.pointers = pointers
    }

    deinit {
        for pointer in pointers where pointer != nil {
            free(pointer)
        }
    }
}

private extension JSONValue {
    /// `arrayValue` is missing on JSONValue, and a private extension keeps this
    /// file from widening the core type.
    var mcpArray: [JSONValue]? {
        guard case .array(let values) = self else { return nil }
        return values
    }
}

/// JSON-RPC ids are echoed as sent, but a server may render a numeric id as a
/// number, so both shapes match.
private func jsonRPCID(_ value: JSONValue?) -> String? {
    guard let value else { return nil }
    switch value {
    case .string(let id): return id
    case .number(let id):
        guard let number = Int(exactly: id) else { return nil }
        return String(number)
    default: return nil
    }
}

#endif
