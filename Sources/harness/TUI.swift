#if os(macOS)
import Darwin
import Dispatch
import Foundation
import AgentCore
import AgentTools

// The terminal handles line editing, wrapping and scrollback. No raw mode,
// alternate screen or dependency on the one-shot CLI's output format.
private enum ConsoleEvent: Sendable {
    case input(String)
    case endOfInput
    case interrupt
    case agent(ThreadEvent)
    case runEnded
}

private func displayText(_ text: String) -> String {
    // Provider and tool strings can contain terminal control sequences. Only
    // write printable text, tabs and newlines, even across streamed chunks.
    func printable(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return value == 9 || value == 10 || (value >= 32 && !(127...159).contains(value))
    }
    let scalars = text.unicodeScalars
    if scalars.allSatisfy(printable) { return text }
    return String(scalars.filter(printable))
}

func runTUI(options: Options) async -> Int32 {
    var terminal = termios()
    guard isatty(STDOUT_FILENO) == 1, tcgetattr(STDIN_FILENO, &terminal) == 0,
          terminal.c_lflag & tcflag_t(ICANON | ISIG) == tcflag_t(ICANON | ISIG) else {
        log("kestrel: --tui needs an interactive terminal; use a prompt or piped stdin for one-shot mode")
        return 2
    }

    let workspace = Workspace(root: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    let restored = options.resume ? SessionStore.newest(workingDirectory: workspace.root) : nil
    let id = restored?.deletingPathExtension().lastPathComponent ?? UUID().uuidString.lowercased()
    let temporaryOutputs = !options.saveSession ? ToolOutputStore.temporaryDirectory()
        .appendingPathComponent("harness-outputs-\(id)", isDirectory: true) : nil
    defer {
        if let temporaryOutputs { try? FileManager.default.removeItem(at: temporaryOutputs) }
    }
    let store = temporaryOutputs.map(ToolOutputStore.init(directory:)) ?? .standard
    func makeThread() throws -> AgentThread {
        // Merely opening the chat must not create an empty session that
        // displaces the last real conversation on --continue.
        let session = options.saveSession ? try SessionStore(
            url: restored ?? SessionStore.path(in: SessionStore.standardDirectory, id: id),
            id: id, workingDirectory: workspace.root
        ) : nil
        let stop = StopFlag()
        let skills = options.skillsDirectory.map { SkillCatalog.discover(in: [$0]) } ?? []
        var tools = DefaultTools.coding(workspace: workspace, outputStore: store, shouldStop: { stop.isStopped })
        if !skills.isEmpty { tools.append(SkillTool(skills: skills)) }
        var compatible = OpenAIProvider(baseURL: options.baseURL, apiKey: options.apiKey, providerID: options.providerID)
        compatible.streamsProgress = false
        if options.providerID == "opencode-go" { compatible.promptCacheKey = id }
        let provider: any ChatProvider
        if options.useChatGPT {
            provider = OpenAIResponsesProvider(fast: options.speed == "fast")
        } else if options.useAnthropicHelper {
            provider = AnthropicProvider()
        } else {
            provider = compatible
        }
        return AgentThread(
            sessionID: id, session: session, model: options.model, thinkingLevel: options.thinking,
            provider: provider, tools: tools,
            systemPrompt: [DefaultTools.codingSystemPrompt, SkillCatalog.promptSection(skills)]
                .filter { !$0.isEmpty }.joined(separator: "\n\n"),
            maxTurns: options.maxTurns, compaction: .standard(contextWindow: options.contextWindow),
            outputStore: store, stopFlag: stop
        )
    }

    let env = ProcessInfo.processInfo.environment
    let color = env["NO_COLOR"] == nil && env["TERM"] != "dumb"
    func style(_ text: String, _ code: String) -> String { color ? "\u{1b}[\(code)m\(text)\u{1b}[0m" : text }
    func write(_ text: String) { FileHandle.standardOutput.write(Data(text.utf8)) }
    func prompt() { write("\n" + style("you> ", "1;36")) }
    let help = "Enter sends a line. Ctrl-C stops a reply or exits at the prompt. /quit or Ctrl-D exits.\n"

    let (events, sink) = AsyncStream<ConsoleEvent>.makeStream()
    let input = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO)
    input.setEventHandler {
        var buffer = [UInt8](repeating: 0, count: 8192)
        // A canonical TTY returns at most one line per read.
        let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
        if count > 0 {
            let line = String(decoding: buffer.prefix(count), as: UTF8.self)
            sink.yield(.input(line.trimmingCharacters(in: .newlines)))
        } else if count == 0 || errno != EINTR {
            input.cancel()
            sink.yield(.endOfInput)
        }
    }
    // The CLI exits after runTUI returns. Keep SIGINT caught until then:
    // the Dispatch source can report it before delivery has finished.
    // A caught signal (unlike SIG_IGN) resets to default when a child execs.
    _ = signal(SIGINT) { _ in }
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
    interrupt.setEventHandler { sink.yield(.interrupt) }
    interrupt.activate()
    input.activate()
    defer {
        input.cancel()
        interrupt.cancel()
        sink.finish()
    }

    var thread: AgentThread?
    var busy = false
    var quitting = false
    var stopping = false
    var lineEnded = true
    var streamedText = false
    func line(_ message: String) {
        if !lineEnded { write("\n") }
        write(message + "\n")
        lineEnded = true
    }
    func start(_ text: String) -> Bool {
        let active: AgentThread
        do { active = try thread ?? makeThread() }
        catch {
            line("Could not open the session: \(displayText(error.localizedDescription))")
            return false
        }
        thread = active
        busy = true
        stopping = false
        streamedText = false
        line(style("kestrel", "1"))
        let reply = active.send(text)
        Task {
            for await event in reply { sink.yield(.agent(event)) }
            sink.yield(.runEnded)
        }
        return true
    }
    func stopReply(exitWhenDone: Bool) {
        quitting = quitting || exitWhenDone
        if !stopping {
            stopping = true
            thread?.abort()
            line("Stopping…")
        }
    }

    line(style("Kestrel", "1") + "  " + displayText(options.model))
    line(style(displayText(workspace.root.path), "2"))
    if restored != nil { line("Continuing the latest conversation in this directory.") }
    else if options.resume { line("No saved conversation in this directory. Starting a new one.") }
    if !options.saveSession { line("Session saving is off.") }
    line("/help for keys and commands")
    if let initial = options.prompt, !initial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        line(style("you> ", "1;36") + displayText(initial))
        if !start(initial) { return 1 }
    } else {
        prompt()
    }

    for await event in events {
        switch event {
        case .input(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "/quit" {
                if !busy { return 0 }
                stopReply(exitWhenDone: true)
            } else if busy {
                if !trimmed.isEmpty { line("A reply is running. Press Ctrl-C to stop it before sending another prompt.") }
            } else if trimmed == "/help" {
                line(help.trimmingCharacters(in: .newlines))
                prompt()
            } else if trimmed.isEmpty {
                prompt()
            } else if !start(text) {
                return 1
            }
        case .interrupt, .endOfInput:
            if !busy { line(""); return 0 }
            if case .endOfInput = event { stopReply(exitWhenDone: true) }
            else { stopReply(exitWhenDone: false) }
        case .agent(let update):
            switch update {
            case .textDelta(let text):
                streamedText = true
                let rendered = displayText(text)
                if !rendered.isEmpty { write(rendered); lineEnded = rendered.hasSuffix("\n") }
            case .assistantMessage(let turn, _):
                if !streamedText, !turn.text.isEmpty { line(displayText(turn.text)) }
                streamedText = false
            case .toolStarted(let call):
                line(style("[\(displayText(call.name))] running", "2"))
            case .toolFinished(let result):
                let status = result.isError ? "error" : "ok"
                line(style("[\(displayText(result.name))] \(status)  \(displayText(preview(result.content)))", "2"))
            case .compactionStarted: line(style("Compacting conversation…", "2"))
            case .sessionWriteFailed(let error): line("Session not saved: \(displayText(error))")
            case .failed(let failure):
                if failure != .cancelled { line("Error: \(displayText(failure.message))") }
            default: break
            }
        case .runEnded:
            busy = false
            if stopping { line("Stopped.") }
            else if !lineEnded { line("") }
            if quitting { return 0 }
            prompt()
        }
    }
    return 0
}
#endif
