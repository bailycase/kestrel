#if os(macOS)
import AgentCore
import Darwin
import Foundation

/// Scripts can touch multiple paths. The barrier allows a later check in the same response, never a race.
public struct CodemodeTool: ToolBatchBarrier, ScriptInputTool, GatedScriptTool {
    package func includingShell(_ shell: any Tool) -> any Tool {
        guard let shell = shell as? ShellTool else { return self }
        var copy = self
        copy.tools[shell.name] = shell
        return copy
    }

    private var tools: [String: any Tool]

    package func includingHostTools(_ approved: [any Tool]) -> Self {
        var copy = self
        for tool in approved { copy.tools[tool.name] = tool }
        return copy
    }
    private let shouldStop: @Sendable () -> Bool

    public init(workspaceTools: [any Tool], shouldStop: @escaping @Sendable () -> Bool = { false }) {
        self.tools = Dictionary(workspaceTools.compactMap { tool -> (String, any Tool)? in
            // Deliberately exclude shell, subagents, and dynamically registered tools.
            guard tool is ReadTool || tool is SearchTool || tool is WriteTool || tool is EditTool
                || tool is ReadOutputTool else { return nil }
            return (tool.name, tool)
        }, uniquingKeysWith: { first, _ in first })
        self.shouldStop = shouldStop
    }

    public let name = "codemode"

    /// pi's file tools, which Kestrel offers only inside scripts: `read`, `edit` and `write` as they are (`EditTool` takes
    /// pi's field names), and `grep` as `search`.
    public func alias(_ name: String, arguments: JSONValue) -> ToolAlias? {
        switch name {
        case "read", "edit", "write":
            return tools[name].map { ToolAlias(tool: $0, arguments: arguments) }
        case "grep":
            return tools["search"].map { ToolAlias(tool: $0, arguments: SearchTool.fromGrep(arguments)) }
        default:
            return nil
        }
    }
    public var description: String {
        let signatures = [
            "shell": "shell({command, timeout?}) — gated command in the workspace, timeout in seconds; rejects on failure. Await before dependent edits.",
            "read": "read({path, from?, offset?, limit?}) — start at first line containing literal from (80 lines by default) or 1-based offset. Use from to jump straight to a definition.",
            "search": "search({pattern, path?, glob?, context?}) — regex matches with file and line",
            "edit": "edit({path, old_string, new_string, replace_all?}) or edit({path, edits: [{old_string, new_string, replace_all?}]}) — exact replacements",
            "write": "write({path, content}) — create or replace a file. In JS template strings escape inner backticks, including in comments and docstrings.",
            "read_output": "read_output({call_id, offset?, limit?}) — page spilled output by 1-based line",
        ]
        return """
        Run an async JavaScript function body for file work. Top-level scripts and shell calls run in the order sent.
        Use await for dependencies and Promise.all or Promise.allSettled for independent reads.
        Combine reads, checks and exact edits in one script when possible. Throw on unexpected input before writing.
        Calls return text or reject on errors. Use text(value), console.log, or return to show only what matters.
        No direct filesystem, process, network, or timer APIs. \(tools["shell"] == nil ? "Send a following shell check with after_success:true in the same response to skip it on failure." : "Prefer one script for multi-step work: await parallel reads, await tools.shell({command}), then edit or verify. Use top-level shell for long commands; scripts default to 30s.")
        """ + "\n" + tools.keys.sorted().compactMap { name in signatures[name].map { "tools." + $0 } ?? "tools.\(name)(args) — see registered \(name) tool" }.joined(separator: "\n")
    }
    public var parameters: JSONValue {
        ["type": .string("object"), "properties": ["script": ["type": .string("string")],
                                                  "timeout_ms": ["type": .string("integer"),
                                                                 "description": .string("100 to 300000; default 30000")]],
         "required": [.string("script")]]
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        try await call(arguments: arguments, context: .silent)
    }

    public func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard let script = arguments["script"]?.stringValue, !script.isEmpty, script.utf8.count <= 64 * 1024 else {
            throw ToolError.invalidArguments("script must be 1 to 65536 UTF-8 bytes")
        }
        let timeout = arguments["timeout_ms"]?.doubleValue ?? 30_000
        guard timeout.isFinite, timeout >= 100, timeout <= 300_000 else {
            throw ToolError.invalidArguments("timeout_ms must be between 100 and 300000")
        }
        return try await run(script, timeout: Int64(timeout), gate: context.gate, parent: context.callID)
    }

    private struct Start: Encodable { let script: String; let names: [String] }
    struct Call: Decodable { let id: Int; let name: String; let arguments: String }
    private struct Frame: Decodable {
        let done: Bool
        let error: String?
        let output: String
        let calls: [Call]
    }
    struct Reply: Encodable { let id: Int; let error: Bool; let content: String }

    private func run(_ script: String, timeout: Int64, gate: ToolGate? = nil, parent: String? = nil) async throws -> ToolOutput {
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(timeout)
        // Restricted environments can hide the bundle metadata from Foundation.
        guard let executable = Bundle.main.executableURL else {
            throw ToolError.failed("could not resolve the codemode worker executable")
        }
        let worker = Process()
        worker.executableURL = executable
        worker.arguments = [CodemodeWorker.argument]
        worker.environment = [:]
        worker.currentDirectoryURL = URL(fileURLWithPath: "/")
        let input = Pipe(), output = Pipe()
        worker.standardInput = input
        worker.standardOutput = output
        worker.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw ToolError.failed("could not configure codemode worker pipe")
        }
        try Task.checkCancellation()
        try worker.run()
        defer {
            if worker.isRunning { worker.terminate() }
            try? writer.close()
        }

        let reader = output.fileHandleForReading
        return try await withThrowingTaskGroup(of: ToolOutput.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await exchange(script, reader: reader, writer: writer, gate: gate, parent: parent)
                } onCancel: {
                    // Stop JavaScript and unblock pipe I/O even while a host tool is still unwinding.
                    if worker.isRunning { worker.terminate() }
                }
            }
            group.addTask {
                while true {
                    try await clock.sleep(until: min(deadline, clock.now + .milliseconds(25)))
                    if shouldStop() { throw CancellationError() }
                    if clock.now >= deadline {
                        throw ToolError.failed("codemode timed out after \(timeout) ms")
                    }
                    guard worker.isRunning else { continue }
                    var info = proc_taskinfo()
                    let size = Int32(MemoryLayout<proc_taskinfo>.size)
                    if proc_pidinfo(worker.processIdentifier, PROC_PIDTASKINFO, 0, &info, size) == size,
                       info.pti_resident_size > 256 * 1024 * 1024 {
                        throw ToolError.failed("codemode worker exceeded its 256 MiB resident memory budget")
                    }
                }
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func exchange(_ script: String, reader: FileHandle, writer: FileHandle, gate: ToolGate?, parent: String?) async throws -> ToolOutput {
        let lines = AsyncThrowingStream<Data, Error> { stream in
            DispatchQueue.global(qos: .utility).async {
                defer { try? reader.close() }
                do {
                    var buffer = Data()
                    var scanned = 0
                    var chunk = [UInt8](repeating: 0, count: 65536)
                    // Read once per wake-up. FileHandle.read(upToCount:) can wait to
                    // fill the buffer while the worker is waiting for our reply.
                    while true {
                        let count = Darwin.read(reader.fileDescriptor, &chunk, chunk.count)
                        if count == 0 { break }
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw ToolError.failed("could not read codemode worker output")
                        }
                        buffer.append(contentsOf: chunk[..<count])
                        if buffer.count > 2 * 1024 * 1024 + 1 { throw ToolError.failed("codemode frame too large") }
                        // Scan each partial frame only once, even when it spans many pipe reads.
                        while let lf = buffer[scanned...].firstIndex(of: 10) {
                            stream.yield(Data(buffer[..<lf]))
                            buffer = Data(buffer[buffer.index(after: lf)...])
                            scanned = 0
                        }
                        scanned = buffer.count
                    }
                    stream.finish()
                } catch { stream.finish(throwing: error) }
            }
        }
        func send(_ frame: some Encodable) throws {
            try Task.checkCancellation()
            var bytes = try JSONEncoder().encode(frame)
            bytes.append(10)
            try writer.write(contentsOf: bytes)
        }
        try send(Start(script: script, names: tools.keys.sorted()))

        var callCount = 0
        var changedRoot: URL?
        for try await data in lines {
            try Task.checkCancellation()
            let frame = try JSONDecoder().decode(Frame.self, from: data)
            if frame.done {
                let output = frame.output.isEmpty ? "" : "\n" + frame.output
                if let error = frame.error { return .error("Script failed: \(error)" + output) }
                // Leave the script's payload intact, including JSON return values.
                if let root = changedRoot, Self.missingGitMetadata(root) {
                    return .text("Script completed. No .git metadata found in the working directory or its parents." + output)
                }
                return .text("Script completed" + output)
            }
            guard !frame.calls.isEmpty else { throw ToolError.failed("script is waiting without any pending tool calls") }
            guard frame.calls.count <= 8, callCount + frame.calls.count <= 128,
                  frame.calls.enumerated().allSatisfy({ $0.element.id == callCount + $0.offset + 1 }) else {
                throw ToolError.failed("invalid codemode tool batch")
            }
            callCount += frame.calls.count
            let replies = try await runBatch(frame.calls, gate: gate, parent: parent)
            for (call, reply) in zip(frame.calls, replies) where !reply.error && changedRoot == nil {
                if let write = tools[call.name] as? WriteTool {
                    changedRoot = write.workspace.root
                } else if let edit = tools[call.name] as? EditTool, reply.content.hasPrefix("edited ") {
                    changedRoot = edit.workspace.root
                }
            }
            try send(replies)
        }
        try Task.checkCancellation()
        throw ToolError.failed("codemode worker exited without a result")
    }

    func runBatch(_ calls: [Call], gate: ToolGate?, parent: String?) async throws -> [Reply] {
        if calls.count == 1 { return [await invoke(calls[0], gate: gate, parent: parent)] }

        // Custom gates can depend on mixed batches being reviewed in call order.
        func isRead(_ call: Call) -> Bool { tools[call.name]?.isMutating == false }
        let serialize = gate?.supportsReadPhases == false && !calls.allSatisfy(isRead)
        var remaining = calls[...]
        var replies: [Reply] = []
        while let first = remaining.first {
            try Task.checkCancellation()
            let width = serialize ? 1 : remaining.prefix(while: isRead).count
            guard width > 1 else {
                // A mutation (or unknown tool) always runs alone, after all preceding reads.
                replies.append(await invoke(first, gate: gate, parent: parent))
                remaining.removeFirst()
                continue
            }
            let reads = remaining.prefix(width)
            let ordered = await withTaskGroup(of: Reply.self) { group in
                for call in reads {
                    group.addTask { await invoke(call, parallelLanes: width, gate: gate, parent: parent) }
                }
                var completed: [Reply] = []
                for await reply in group { completed.append(reply) }
                return completed.sorted { $0.id < $1.id }
            }
            replies.append(contentsOf: ordered)
            remaining.removeFirst(width)
        }
        return replies
    }

    private static func missingGitMetadata(_ root: URL) -> Bool {
        guard getenv("GIT_DIR") == nil else { return false }
        var directory = root.resolvingSymlinksInPath()
        while true {
            // Worktrees can have a .git file. Only ENOENT establishes absence.
            if access(directory.appendingPathComponent(".git").path, F_OK) == 0 || errno != ENOENT { return false }
            if directory.path == "/" { return true }
            directory.deleteLastPathComponent()
        }
    }

    /// A script's call to a tool: the host's gate is asked about it as about any call (`<parent>.<n>`), so a permission
    /// rule or hook covers what a script does too.
    private func invoke(_ call: Call, parallelLanes: Int = 1, gate: ToolGate?, parent: String?) async -> Reply {
        do {
            try Task.checkCancellation()
            guard let tool = tools[call.name] else { throw ToolError.failed("tool is not available in codemode") }
            if tool is ShellTool, gate?.allowsScriptShell != true {
                throw ToolError.failed("script shell requires the host gate")
            }
            guard call.arguments.utf8.count <= 256 * 1024,
                  case .object(let fields) = try JSONValue.parse(call.arguments) else {
                throw ToolError.invalidArguments("expected a bounded JSON object")
            }
            if tool is ShellTool, fields["after_success"] != nil {
                throw ToolError.invalidArguments("after_success applies only to top-level shell calls; await dependent script calls instead")
            }
            if shouldStop() { throw CancellationError() }
            var context = ToolContext.silent
            context.parallelLanes = parallelLanes
            let result: ToolOutput
            if let gate {
                let nested = ToolCall(id: "\(parent ?? "codemode").\(call.id)", name: call.name, arguments: call.arguments)
                result = await gate.run(nested, arguments: .object(fields)) { arguments in
                    try await tool.call(arguments: arguments, context: context)
                }.0
            } else {
                result = try await tool.call(arguments: .object(fields), context: context)
            }
            let prefix = result.content.utf8.prefix(64 * 1024)
            let content = String(decoding: prefix, as: UTF8.self)
                + (prefix.count < result.content.utf8.count ? "\n[tool output truncated]" : "")
            return Reply(id: call.id, error: result.isError, content: content)
        } catch {
            return Reply(id: call.id, error: true, content: String(String(describing: error).prefix(2048)))
        }
    }
}
#endif
