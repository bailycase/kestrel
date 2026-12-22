import Foundation
import Dispatch
import AgentCore

#if os(macOS) || os(Linux)

public struct CommandResult: Sendable {
    public var exitCode: Int32
    public var output: String
    public var timedOut: Bool
    public var cancelled: Bool

    public init(exitCode: Int32, output: String, timedOut: Bool, cancelled: Bool = false) {
        self.exitCode = exitCode
        self.output = output
        self.timedOut = timedOut
        self.cancelled = cancelled
    }
}

/// Runs a child process with its output going to a temp file, so a chatty
/// command cannot fill a pipe buffer.
///
/// Uses `posix_spawn` + `waitpid` rather than Foundation's `Process`:
/// `waitUntilExit()` occasionally loses the child's termination and hangs
/// forever, which is fatal for an agent that must be able to stop a command.
public enum ProcessRunner {
    /// Largest string handed to `onOutput` at once. A burst of output is split
    /// into chunks of at most this many bytes.
    static let maxEmittedChunkBytes = 8 * 1024

    /// How often the output file is checked while the child runs.
    static let outputPollInterval: TimeInterval = 0.1

    public static func run(
        executable: String,
        arguments: [String],
        cwd: URL?,
        environment: [String: String]? = nil,
        timeout: Double = 120,
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        let childEnvironment = environment ?? EnvironmentFilter.sanitized()
        let outputURL = ToolOutputStore.temporaryDirectory(environment: childEnvironment)
            .appendingPathComponent("harness-process-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: outputURL) }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // Headless commands must not wait on the host's prompt or RPC input.
        let input = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        guard input == 0 else {
            throw ToolError.failed("could not configure command input: \(String(cString: strerror(input)))")
        }

        // Both streams land in the same file, opened without close-on-exec so
        // the child inherits it.
        let opened = posix_spawn_file_actions_addopen(
            &fileActions, STDOUT_FILENO, outputURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600
        )
        guard opened == 0 else {
            throw ToolError.failed("could not open command output: \(String(cString: strerror(opened)))")
        }
        posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        if let cwd {
            let changed = posix_spawn_file_actions_addchdir_np(&fileActions, cwd.path)
            guard changed == 0 else {
                throw ToolError.failed("could not enter \(cwd.path): \(String(cString: strerror(changed)))")
            }
        }

        // A new process group means a timeout can stop the shell and everything
        // it started, not just the direct child.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Swift worker threads may block SIGTERM. The shell must be able to
        // receive our timeout signal and run its cleanup traps.
        var mask = sigset_t()
        guard pthread_sigmask(SIG_SETMASK, nil, &mask) == 0,
              sigdelset(&mask, SIGTERM) == 0,
              posix_spawnattr_setsigmask(&attributes, &mask) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw ToolError.failed("could not configure command process group and signals")
        }

        let argv = CStringArray([executable] + arguments)
        let envp = CStringArray(childEnvironment.map { "\($0.key)=\($0.value)" })

        // A stop observed before spawn must not start the command.
        try Task.checkCancellation()
        if shouldStop() {
            return CommandResult(exitCode: 128 + SIGTERM, output: "", timedOut: false, cancelled: true)
        }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable, &fileActions, &attributes, argv.pointers, envp.pointers)
        guard spawned == 0 else {
            throw ToolError.failed("could not start \(executable): \(String(cString: strerror(spawned)))")
        }

        let started = DispatchTime.now()
        let deadline = started + timeout
        var status: Int32 = 0
        var timedOut = false
        var cancelled = false
        var readOffset = 0
        var pendingUTF8 = Data()
        var lastRead = started
        #if os(macOS)
        let liveOutput = onOutput.flatMap { _ in try? FileHandle(forReadingFrom: outputURL) }
        #endif

        // Reads only what the child has written since the last look, and only
        // while it is still running: no byte is published twice, and nothing is
        // published once the process has exited. The full output is read once
        // more below, so streaming never changes the result.
        func publishNewOutput() {
            guard let onOutput else { return }
            #if os(macOS)
            if let liveOutput {
                guard let appended = try? liveOutput.read(upToCount: 256 * 1024), !appended.isEmpty else { return }
                publish(appended, pending: &pendingUTF8, through: onOutput)
                return
            }
            #endif
            guard let handle = try? FileHandle(forReadingFrom: outputURL) else { return }
            defer { try? handle.close() }
            guard (try? handle.seek(toOffset: UInt64(readOffset))) != nil else { return }
            guard let appended = try? handle.read(upToCount: 256 * 1024), !appended.isEmpty else { return }
            readOffset += appended.count
            publish(appended, pending: &pendingUTF8, through: onOutput)
        }

        #if os(macOS)
        // Exit wakes the waiter as soon as the kernel sees it. The timer still
        // covers cancellation, streaming, and a child that exits before the
        // process source has registered with the kernel.
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let exited = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit)
        exited.setEventHandler { wake.yield(()) }
        exited.activate()
        // A vnode extension wakes the waiter as soon as the capture file grows.
        let writes = liveOutput.map { handle in
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: handle.fileDescriptor, eventMask: .extend
            )
            source.setEventHandler { wake.yield(()) }
            source.setCancelHandler { try? handle.close() }
            source.activate()
            return source
        }
        let heartbeat = DispatchSource.makeTimerSource()
        heartbeat.setEventHandler { wake.yield(()) }
        heartbeat.schedule(deadline: min(.now() + .milliseconds(50), deadline), repeating: .milliseconds(50))
        heartbeat.activate()
        defer {
            exited.cancel()
            writes?.cancel()
            heartbeat.cancel()
            wake.finish()
        }
        var iterator = wakeups.makeAsyncIterator()
        #endif

        do {
        while true {
            // If this waiter was delayed past the cutoff, clean up before
            // reaping the leader so its process group is still ours to stop.
            if DispatchTime.now() >= deadline {
                cancelled = shouldStop() || Task.isCancelled
                timedOut = !cancelled
                status = await stop(pid)
                break
            }
            let reaped = waitpid(pid, &status, WNOHANG)
            if reaped == pid {
                let observedAt = DispatchTime.now()
                cancelled = shouldStop() || Task.isCancelled
                timedOut = !cancelled && observedAt >= deadline
                break
            }
            if reaped == -1 && errno != EINTR { break }

            let pollDue = onOutput != nil && DispatchTime.now() >= lastRead + outputPollInterval
            #if os(macOS)
            let outputReady = writes != nil || pollDue
            #else
            let outputReady = pollDue
            #endif
            if outputReady {
                publishNewOutput()
                lastRead = .now()
            }

            cancelled = shouldStop()
            let now = DispatchTime.now()
            timedOut = !cancelled && now >= deadline
            if cancelled || timedOut {
                status = await stop(pid)
                break
            }
            #if os(macOS)
            // Do not round the final wait up to the next cancellation poll.
            if deadline < now + .milliseconds(50) { heartbeat.schedule(deadline: deadline) }
            _ = await iterator.next()
            try Task.checkCancellation()
            #else
            try await Task.sleep(nanoseconds: min(50_000_000, deadline.uptimeNanoseconds - now.uptimeNanoseconds))
            #endif
        }
        } catch {
            // The run was cancelled while the command was still going: take the
            // whole process group down, not just our await.
            _ = await stop(pid)
            throw CancellationError()
        }

        let exitCode: Int32 = (status & 0x7f) == 0
            ? (status >> 8) & 0xff
            : 128 + (status & 0x7f)

        // Read one byte beyond the limit to detect truncation without loading
        // the rest of a chatty command's output into memory.
        let cap = 1024 * 1024
        var data = Data()
        if let handle = try? FileHandle(forReadingFrom: outputURL) {
            defer { try? handle.close() }
            data = (try? handle.read(upToCount: cap + 1)) ?? Data()
        }
        var output = String(decoding: data.prefix(cap), as: UTF8.self)
        if data.count > cap {
            output += "\n[output truncated]"
        }
        return CommandResult(exitCode: exitCode, output: output, timedOut: timedOut, cancelled: cancelled)
    }

    private static func stop(_ pid: pid_t) async -> Int32 {
        kill(-pid, SIGTERM)
        // A cancelled task still owes the child its cleanup window. Keep the
        // leader unreaped until after the final group signal to prevent ID reuse.
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(200)) {
                kill(-pid, SIGKILL)
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                continuation.resume(returning: status)
            }
        }
    }

    /// Uses the user's login shell when configured, or a non-login /bin/sh for headless callers.
    public static func runShell(
        _ command: String,
        cwd: URL?,
        timeout: Double = 120,
        shouldStop: @escaping @Sendable () -> Bool = { false },
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> CommandResult {
        let environment = ProcessInfo.processInfo.environment
        let shell = environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 }
        // A fallback login shell can replace the PATH the host supplied (e.g. from Nix).
        return try await run(
            executable: shell ?? "/bin/sh", arguments: [shell == nil ? "-c" : "-lc", command],
            cwd: cwd, environment: EnvironmentFilter.sanitized(environment), timeout: timeout, shouldStop: shouldStop,
            onOutput: onOutput
        )
    }

    /// A write or event boundary can split a scalar. Keep at most three bytes
    /// for the next read instead of turning a partial scalar into replacement text.
    private static func publish(_ bytes: Data, pending: inout Data, through emit: @Sendable (String) -> Void) {
        let data = pending.isEmpty ? bytes : pending + bytes
        var start = data.startIndex
        while start < data.endIndex {
            var end = min(start + maxEmittedChunkBytes, data.endIndex)
            var lead = end - 1
            while lead > start && end - lead < 4 && data[lead] & 0xC0 == 0x80 {
                lead -= 1
            }
            let width: Int
            switch data[lead] {
            case 0xC2...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            default: width = 1
            }
            if end - lead < width { end = lead }
            if end == start { break }
            emit(String(decoding: data[start..<end], as: UTF8.self))
            start = end
        }
        pending = Data(data[start...])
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

public struct ShellTool: GuardedCheckTool {
    public let workspace: Workspace
    let shouldStop: @Sendable () -> Bool

    public init(workspace: Workspace, shouldStop: @escaping @Sendable () -> Bool = { false }) {
        self.workspace = workspace
        self.shouldStop = shouldStop
    }

    public var name: String { "shell" }
    public func mutationKey(arguments: JSONValue) -> String? { "shell" }

    /// pi's `bash` (the same arguments), and its `find` and `ls`, which Kestrel does with a command.
    public func alias(_ name: String, arguments: JSONValue) -> ToolAlias? {
        let q = ToolAliases.shellQuoted
        func limit(_ fallback: Int) -> Int { min(max(arguments["limit"]?.intValue ?? fallback, 1), 100_000) }
        let command: String
        switch name {
        case "bash":
            return ToolAlias(tool: self, arguments: arguments)
        case "find":
            // pi's find: files whose path matches a glob, relative to the folder searched, .gitignore respected.
            guard let pattern = arguments["pattern"]?.stringValue, !pattern.isEmpty else { return nil }
            let path = arguments["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "."
            command = "cd -- \(q(path)) && { if command -v rg >/dev/null 2>&1; then rg --files --hidden --glob '!.git' --glob \(q(pattern)); "
                + "else find . -name \(q(pattern)) -not -path '*/.git/*' | sed 's|^\\./||'; fi; } | head -n \(limit(1000))"
        case "ls":
            // pi's ls: the folder's entries, dotfiles too, a folder with a trailing slash.
            let path = arguments["path"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "."
            command = "entries=$(ls -1Ap -- \(q(path))) && if [ -n \"$entries\" ]; then printf '%s\\n' \"$entries\" | head -n \(limit(500)); "
                + "else echo '(empty directory)'; fi"
        default:
            return nil
        }
        return ToolAlias(tool: self, arguments: ["command": .string(command)])
    }
    public var description: String {
        "Run a shell command in the working directory. Returns the exit code and combined output."
    }
    public var parameters: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "command": .object(["type": .string("string"), "description": .string("Command line to run")]),
                "after_success": ["type": .string("boolean"), "description": .string("Top-level only. True runs this check only if earlier calls in this response succeeded.")],
                "timeout": .object(["type": .string("number"), "description": .string("Seconds before the command is killed (default 120)")]),
            ]),
            "required": .array([.string("command")]),
        ])
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        try await call(arguments: arguments, context: .silent)
    }

    public func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard let command = arguments["command"]?.stringValue, !command.isEmpty else {
            throw ToolError.invalidArguments("command is required")
        }
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? 120, 1), 600)
        // Only stream interim bytes when the caller consumes them. The final
        // result uses the same capture in either mode.
        let result = try await ProcessRunner.runShell(
            command, cwd: workspace.root, timeout: timeout, shouldStop: shouldStop,
            onOutput: context.outputSink
        )

        var text = result.output.isEmpty ? "(no output)" : result.output
        if result.cancelled {
            return .error("Error: command stopped because the run was cancelled.\n\(text)")
        }
        if result.timedOut {
            return .error("Error: command timed out after \(Int(timeout))s.\n\(text)")
        }
        text = "exit code: \(result.exitCode)\n" + text
        return result.exitCode == 0 ? .text(text) : ToolOutput(content: text, isError: true)
    }
}

#endif

public enum DefaultTools {
    public static var codingSystemPrompt: String {
        #if os(macOS)
        """
        You are a coding agent working in the current directory.
        Work directly. For a small, well-defined task aim for one short tool call, then the answer. Combine related commands with standard shell utilities when safe. Use codemode for file work; if tools.shell is available there, include short checks in the same script. Otherwise send the edit and its shell check together in one response, with after_success:true on the check. Throw on failed edits.
        Inspect relevant code before changing it. If a decision needs context, gather independent reads together first. Check unfamiliar helpers before use. Keep edits exact, stop on unexpected input, and diagnose failures instead of retrying blindly. Never skip requested verification. Report results concisely.
        """
        #else
        AgentLoop.defaultSystemPrompt
        #endif
    }

    /// What a read-only session (`--read-only`, a host's side question) is told about its tools.
    public static let readOnlySystemPrompt = """
        You are answering questions about the current directory, read-only.
        You can read and search files. You can't change anything, run commands or use other tools: say what you would do instead.
        """

    /// The tools of a read-only session (`--read-only`): `read`, `search` and, with a store for long output, `read_output`.
    /// They never write a file or run anything.
    public static func readOnly(workspace: Workspace, outputStore: ToolOutputStore? = nil,
                                shouldStop: @escaping @Sendable () -> Bool = { false }) -> [any Tool] {
        [ReadTool(workspace: workspace), SearchTool(workspace: workspace, shouldStop: shouldStop)]
            + (outputStore.map { [ReadOutputTool(store: $0)] } ?? [])
    }

    /// The built-in model-facing tools for the standalone coding agent.
    public static func coding(
        workspace: Workspace,
        outputStore: ToolOutputStore,
        shouldStop: @escaping @Sendable () -> Bool = { false }
    ) -> [any Tool] {
        let output = ReadOutputTool(store: outputStore)
        #if os(macOS)
        return [
            ShellTool(workspace: workspace, shouldStop: shouldStop),
            CodemodeTool(workspaceTools: [
                ReadTool(workspace: workspace), SearchTool(workspace: workspace, shouldStop: shouldStop),
                EditTool(workspace: workspace), WriteTool(workspace: workspace), output,
            ], shouldStop: shouldStop),
        ]
        #else
        return all(workspace: workspace, shouldStop: shouldStop) + [output]
        #endif
    }

    /// The tool set for a workspace. The shell tool is absent on platforms
    /// without `Process`, which keeps the core usable on iOS and iPadOS.
    public static func all(
        workspace: Workspace,
        shouldStop: @escaping @Sendable () -> Bool = { false }
    ) -> [any Tool] {
        var tools: [any Tool] = [
            ReadTool(workspace: workspace),
            WriteTool(workspace: workspace),
            EditTool(workspace: workspace),
        ]
        #if os(macOS) || os(Linux)
        tools.append(SearchTool(workspace: workspace, shouldStop: shouldStop))
        tools.append(ShellTool(workspace: workspace, shouldStop: shouldStop))
        #endif
        return tools
    }
}
