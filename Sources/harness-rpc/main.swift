import Foundation
import CoreFoundation
import AgentCore
import AgentTools

#if canImport(Darwin)
import Darwin
#endif

// Kestrel's RPC server reads JSONL commands on stdin and writes responses and events on stdout.

/// Serialises every write so responses and events never interleave.
final class Output: @unchecked Sendable {
    private let lock = NSLock()

    func line(_ data: consuming Data) {
        // Append the delimiter without keeping another owner of the encoded bytes.
        var payload = consume data
        payload.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardOutput.write(payload)
    }

    func object(_ record: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else {
            return
        }
        line(data)
    }

    func event(_ event: RPCEvent) {
        _ = encode(event)
    }

    func encode(_ record: some Encodable) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(record) else { return false }
        line(data)
        return true
    }
}

private struct MessagesResponse: Encodable {
    struct Payload: Encodable {
        let messages: [RPCMessagePayload]
    }

    let type = "response"
    let command = "get_messages"
    let success = true
    let id: String?
    let data: Payload
}

struct Server {
    let thread: AgentThread
    let out: Output
    let bridge: HostToolBridge
    let providerID: String
    let useAnthropicHelper: Bool
    let allowHostTools: Bool
    let sessionID: String
    let sessionFile: URL?
    let contextWindow: Int
    let maxOutput: Int

    private let catalogRequests = DispatchGroup()

    func run() {
        defer {
            bridge.failAll("the host disconnected")
            // One-shot clients may close stdin immediately after a catalog query.
            _ = catalogRequests.wait(timeout: .now() + 30)
        }
        #if compiler(>=6.2) && os(macOS)
        if #available(macOS 26.0, *), let input = fdopen(STDIN_FILENO, "r") {
            readCommands(input)
            return
        }
        #endif
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            handle(Data(trimmed.utf8))
        }
    }

    #if compiler(>=6.2) && os(macOS)
    @available(macOS 26.0, *)
    private func readCommands(_ input: UnsafeMutablePointer<FILE>) {
        var buffer: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer {
            free(buffer)
            fclose(input)
        }
        while true {
            let count = getline(&buffer, &capacity, input)
            guard count > 0, let line = buffer else { break }
            defer {
                // One large attachment must not pin that much space while idle.
                if capacity > 1024 * 1024 {
                    free(buffer)
                    buffer = nil
                    capacity = 0
                }
            }
            var end = count
            if line[end - 1] == 10 {
                end -= 1
                if end > 0 && line[end - 1] == 13 { end -= 1 }
            }
            guard end > 0 else { continue }
            let bytes = UnsafeRawBufferPointer(start: line, count: end)
            // Pass typical JSONL records straight to the parser, but don't
            // let Foundation interpret a UTF-16/32 record as if it were UTF-8.
            if end >= 2, bytes[0] == 123, bytes[1] != 0, bytes[end - 1] == 125 {
                do {
                    _ = try UTF8Span(validating: Span<UInt8>(_unsafeBytes: bytes))
                    handle(Data(bytes))
                    continue
                } catch {
                    // Keep the same replacement decoding as readLine().
                }
            }
            let trimmed = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { handle(Data(trimmed.utf8)) }
        }
    }
    #endif

    private func handle(_ data: Data) {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            respond(id: nil, command: "unknown", success: false, error: "not a JSON object")
            return
        }
        let id = raw["id"] as? String
        let type = raw["type"] as? String
        let command: RPCCommand
        switch type {
        case "fork_session":
            let state = thread.snapshot()
            guard !state.isStreaming, !state.isCompacting, let file = state.sessionFile,
                  let target = raw["sessionId"] as? String else {
                respond(id: id, command: "fork_session", success: false, error: "Requires an idle saved session and a new sessionId")
                return
            }
            do {
                let point: Int
                if let value = raw["throughRecord"] {
                    guard let n = value as? Int, String(describing: value) == String(n), value is NSNumber,
                          CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() else { throw SessionStore.Failure.invalidForkPoint }
                    point = n
                } else { point = try SessionStore.read(at: file).recordCount }
                let branch = try SessionStore.fork(from: file, through: point, to: file.deletingLastPathComponent(), id: target)
                respond(id: id, command: "fork_session", data: ["sessionId": target, "recordCount": branch.initial.recordCount])
            } catch {
                respond(id: id, command: "fork_session", success: false, error: error.localizedDescription)
            }
            return
        case "get_capabilities":
            respond(id: id, command: "get_capabilities", data: [
                "engine": "kestrel", "protocolVersion": 1, "provider": providerID,
                "forkSession": thread.snapshot().sessionFile != nil,
                "sessionFormat": "harness-session", "providerChange": "relaunch",
                "tools": thread.currentTools().map(\.name),
                "codemodeHostTools": thread.currentTools().contains { $0 is CodemodeTool },
                "hostTools": allowHostTools, "promptImages": true, "systemPromptFile": true,
                "auth": providerID == "openai" ? "chatgpt" : providerID == "gemini" ? "google-cloud" : useAnthropicHelper ? "credential-helper" : "api-key"
            ])
            return
        case "steer":
            let text = raw["message"] as? String ?? ""
            let accepted = thread.steer(text)
            respond(id: id, command: "steer", success: accepted, error: accepted ? nil : "no run in flight")
            return
        case "follow_up":
            let text = raw["message"] as? String ?? ""
            let accepted = thread.enqueue(text)
            respond(id: id, command: "follow_up", success: accepted, error: accepted ? nil : "no run in flight")
            return
        case "clear_queue":
            thread.clearQueue()
            respond(id: id, command: "clear_queue")
            return
        case "tool_response":
            // Reuse the validated object; host results can be large.
            let flag = raw["isError"] as? NSNumber
            // NSNumber also represents JSON numbers. Only a Boolean sets this flag.
            let isError = flag.map { CFGetTypeID($0) == CFBooleanGetTypeID() && $0.boolValue } ?? false
            command = .toolResponse(id: id ?? "", content: raw["content"] as? String ?? "", isError: isError)
        case "tool_output":
            command = .toolChunk(id: id ?? "", chunk: raw["chunk"] as? String ?? "")
        default:
            do {
                command = try JSONDecoder().decode(RPCCommand.self, from: data)
            } catch {
                respond(id: id, command: type ?? "unknown", success: false, error: "unreadable command")
                return
            }
        }

        switch command {
        case .prompt(let message, let behavior, let images):
            let attachments = (images ?? []).map {
                ImageAttachment(data: $0.data, mimeType: $0.mimeType)
            }
            // An in-flight prompt must specify how the host wants it queued.
            if thread.isRunning {
                if !attachments.isEmpty {
                    respond(id: id, command: "prompt", success: false,
                            error: "images cannot be steered into a run that is already going")
                    return
                }
                switch behavior {
                case .steer:
                    let accepted = thread.steer(message)
                    respond(id: id, command: "prompt", success: accepted,
                            data: accepted ? ["disposition": "steered"] : nil,
                            error: accepted ? nil : "no run in flight")
                case .followUp:
                    let accepted = thread.enqueue(message)
                    respond(id: id, command: "prompt", success: accepted,
                            data: accepted ? ["disposition": "queued"] : nil,
                            error: accepted ? nil : "no run in flight")
                case nil:
                    respond(id: id, command: "prompt", success: false,
                            error: "a run is in flight; pass streamingBehavior to steer or queue")
                }
                return
            }
            respond(id: id, command: "prompt", data: ["disposition": "started"])
            runPrompt(message, images: attachments)
        case .abort:
            thread.abort()
            // A host tool may still be waiting for its answer; release it so the
            // run can settle instead of sitting until the timeout.
            bridge.failAll("the run was aborted")
            respond(id: id, command: "abort")
        case .getState:
            respond(id: id, command: "get_state", data: stateData())
        case .getMessages:
            let data = MessagesResponse.Payload(messages: thread.messages().map(payload(for:)))
            if !out.encode(MessagesResponse(id: id, data: data)) {
                respond(id: id, command: "get_messages", success: false, error: "could not encode messages")
            }
        case .getSessionStats:
            respond(id: id, command: "get_session_stats", data: statsData())
        case .getAvailableThinkingLevels:
            var levels = ["off"]
            if providerID == "openai" { levels += ["low", "medium", "high", "max"] }
            else if providerID == "anthropic" { levels += ["low", "medium", "high", "max"] }
            else if providerID == "deepseek" { levels += ModelCatalog.thinkingLevels(for: thread.snapshot().model) }
            respond(id: id, command: "get_available_thinking_levels", data: ["levels": levels])
        case .setModel(let provider, let modelId):
            guard provider == providerID, !modelId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                respond(id: id, command: "set_model", success: false, error: "Select a model on \(providerID); relaunch to change provider")
                return
            }
            thread.setModel(modelId)
            respond(id: id, command: "set_model", data: modelObject(modelId))
        case .setThinkingLevel(let level):
            thread.setThinkingLevel(level)
            respond(id: id, command: "set_thinking_level")
        case .compact(let instructions):
            Task {
                out.event(.compactionStart(reason: "manual"))
                do {
                    let outcome = try await thread.compact(instructions: instructions)
                    let result: JSONValue = .object([
                        "summary": .string(outcome.summary),
                        "tokensBefore": .number(Double(outcome.tokensBefore)),
                        "estimatedTokensAfter": .number(Double(outcome.estimatedTokensAfter)),
                    ])
                    out.event(.compactionEnd(reason: "manual", result: result, aborted: false, willRetry: false, errorMessage: nil))
                    respond(
                        id: id, command: "compact",
                        data: [
                            "summary": outcome.summary,
                            "tokensBefore": outcome.tokensBefore,
                            "estimatedTokensAfter": outcome.estimatedTokensAfter,
                        ]
                    )
                } catch {
                    out.event(.compactionEnd(reason: "manual", result: nil, aborted: false, willRetry: false, errorMessage: "\(error)"))
                    respond(id: id, command: "compact", success: false, error: "\(error)")
                }
            }
        case .getAvailableModels:
            #if os(macOS)
            if providerID == "openai" {
                catalogRequests.enter()
                Task {
                    defer { catalogRequests.leave() }
                    do {
                        let models = try await ChatGPTAccount().models().map { item in
                            var model = modelObject(item.slug)
                            model["name"] = item.displayName
                            return model
                        }
                        respond(id: id, command: "get_available_models", data: ["models": models])
                    } catch { respond(id: id, command: "get_available_models", success: false, error: "Cannot load ChatGPT models. Check kestrel login openai.") }
                }
                return
            }
            #endif
            let models = providerID == "deepseek" ? ModelCatalog.known.map(modelObject) : [modelObject(thread.snapshot().model)]
            respond(id: id, command: "get_available_models", data: ["models": models])
        case .setAutoCompaction(let enabled):
            thread.setAutoCompaction(enabled)
            respond(id: id, command: "set_auto_compaction")
        case .getCommands:
            respond(id: id, command: "get_commands", data: ["commands": [Any]()])
        case .registerTools(let tools):
            guard allowHostTools else {
                respond(id: id, command: "register_tools", success: false, error: "Tools disabled for this launch")
                return
            }
            let existing = Set(thread.currentTools().map(\.name))
            var names = existing
            let duplicates = tools.map(\.name).filter { !names.insert($0).inserted }
            guard duplicates.isEmpty else {
                respond(
                    id: id, command: "register_tools", success: false,
                    error: "already registered: \(duplicates.joined(separator: ", "))"
                )
                return
            }
            guard tools.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                respond(id: id, command: "register_tools", success: false, error: "Tool names must not be empty")
                return
            }
            let hostTools = tools.map { definition in
                HostTool(
                    name: definition.name,
                    description: definition.description,
                    parameters: definition.parameters,
                    bridge: bridge
                )
            }
            let approved = zip(tools, hostTools).filter { $0.0.codemode == true }
            let worker = thread.currentTools().compactMap { $0 as? CodemodeTool }.first
            let reserved = ["shell", "codemode", "read", "edit", "write", "search", "read_output", "then", "__proto__"]
            guard approved.isEmpty || (worker != nil && approved.allSatisfy({
                !reserved.contains($0.0.name) && $0.0.name.wholeMatch(of: /[a-zA-Z_][a-zA-Z_0-9]{0,63}/) != nil
            })) else {
                respond(id: id, command: "register_tools", success: false, error: "unsafe or unavailable Codemode registration")
                return
            }
            thread.addTools(hostTools, replacing: worker?.includingHostTools(approved.map { $0.1 }))
            respond(id: id, command: "register_tools", data: ["registered": hostTools.count])
        case .toolResponse(let responseID, let content, let isError):
            bridge.resume(id: responseID, content: content, isError: isError)
            respond(id: id, command: "tool_response")
        case .toolChunk(let chunkID, let text):
            bridge.chunk(id: chunkID, text: text)
            respond(id: id, command: "tool_output")
        case .unknown(let type):
            respond(id: id, command: type, success: false, error: "unsupported command: \(type)")
        }
    }

    // MARK: - Running a prompt

    private func runPrompt(_ text: String, images: [ImageAttachment] = []) {
        // Claim the run before returning: a second prompt arriving before the
        // consuming task starts would otherwise see an idle thread and be
        // acknowledged, then dropped by the thread's own guard.
        let stream = thread.send(text, images: images)
        let user = RPCMessagePayload(role: "user", text: text)
        out.event(.messageStart(message: user))
        out.event(.messageEnd(message: user))
        out.event(.agentStart)
        out.event(.turnStart)

        Task {
            var messageOpen = false
            var lastAssistant: RPCMessagePayload?
            var toolNames: [String: String] = [:]
            var lastContextTokens = 0
            var turnAssistant: RPCMessagePayload?
            var toolResults: [RPCMessagePayload] = []
            var decodedArguments: [String: (raw: String, parsed: JSONValue?)] = [:]

            func arguments(for call: ToolCall) -> JSONValue? {
                // Stream completion, the assistant message and tool start all expose the same arguments.
                if let cached = decodedArguments[call.id], cached.raw.utf8.elementsEqual(call.arguments.utf8) {
                    return cached.parsed
                }
                let parsed = try? call.parsedArguments()
                decodedArguments[call.id] = (call.arguments, parsed)
                return parsed
            }

            // A turn ends when the next assistant message starts, or when the
            // run ends. Emitting it lazily is what gives one turn_end per model
            // request instead of one per run.
            func closeTurn() {
                out.event(.turnEnd(message: turnAssistant, toolResults: toolResults))
                turnAssistant = nil
                toolResults = []
            }

            func openTurn() {
                closeTurn()
                out.event(.turnStart)
            }

            func openMessage() {
                guard !messageOpen else { return }
                messageOpen = true
                out.event(.messageStart(message: RPCMessagePayload(role: "assistant")))
            }

            for await event in stream {
                switch event {
                case .runStarted, .turnStarted:
                    break
                case .textDelta(let delta):
                    openMessage()
                    out.event(.messageUpdate(
                        usage: nil,
                        event: RPCAssistantMessageEvent(type: "text_delta", contentIndex: 0, delta: delta)
                    ))
                case .reasoningDelta(let delta):
                    openMessage()
                    out.event(.messageUpdate(
                        usage: nil,
                        event: RPCAssistantMessageEvent(type: "thinking_delta", contentIndex: 0, delta: delta)
                    ))
                case .toolCallStarted(let index, let id, let name):
                    openMessage()
                    out.event(.messageUpdate(
                        usage: nil,
                        event: RPCAssistantMessageEvent(
                            type: "toolcall_start", contentIndex: index, id: id, toolName: name
                        )
                    ))
                case .toolCallDelta(let index, let fragment):
                    openMessage()
                    out.event(.messageUpdate(
                        usage: nil,
                        event: RPCAssistantMessageEvent(
                            type: "toolcall_delta", contentIndex: index, delta: fragment
                        )
                    ))
                case .toolCallFinished(let index, let call):
                    openMessage()
                    out.event(.messageUpdate(
                        usage: nil,
                        event: RPCAssistantMessageEvent(
                            type: "toolcall_end", contentIndex: index,
                            toolCall: RPCToolCallPayload(
                                id: call.id, name: call.name, arguments: arguments(for: call)
                            )
                        )
                    ))
                case .assistantMessage(let turn, let usage):
                    if let usage { lastContextTokens = usage.inputTokens }
                    if turnAssistant != nil { closeTurn() }
                    let payload = payload(for: turn, arguments: arguments(for:))
                    turnAssistant = payload
                    if !messageOpen {
                        out.event(.messageStart(message: payload))
                    }
                    out.event(.messageEnd(message: payload))
                    messageOpen = false
                    lastAssistant = payload
                    if let usage {
                        out.event(.messageUpdate(
                            usage: usageObject(usage),
                            event: RPCAssistantMessageEvent(type: "done", reason: turn.finishReason.rawValue)
                        ))
                    }
                case .toolStarted(let call):
                    toolNames[call.id] = call.name
                    out.event(.toolExecutionStart(
                        toolCallId: call.id,
                        toolName: call.name,
                        args: arguments(for: call)
                    ))
                case .toolOutput(let callID, let chunk):
                    // A host draws this while the call runs; the final result
                    // still arrives with toolExecutionEnd.
                    out.event(.toolExecutionUpdate(
                        toolCallId: callID,
                        toolName: toolNames[callID] ?? "",
                        args: nil,
                        partialResult: toolResultPayload(chunk)
                    ))
                case .toolFinished(let message):
                    decodedArguments.removeValue(forKey: message.callID)
                    let payload = RPCMessagePayload(
                        role: "toolResult", text: message.content,
                        toolCallId: message.callID, toolName: message.name, isError: message.isError
                    )
                    toolResults.append(payload)
                    out.event(.toolExecutionEnd(
                        toolCallId: message.callID,
                        toolName: message.name,
                        result: toolResultPayload(message.content),
                        isError: message.isError,
                        durationMs: nil
                    ))
                case .compactionStarted:
                    out.event(.compactionStart(reason: "auto"))
                case .compactionFinished(let tokensAfter):
                    out.event(.compactionEnd(
                        reason: "auto",
                        result: .object([
                            "summary": .string(""),
                            "tokensBefore": .number(Double(lastContextTokens)),
                            "estimatedTokensAfter": .number(Double(tokensAfter))
                        ]),
                        aborted: false,
                        willRetry: false,
                        errorMessage: nil
                    ))
                case .runFinished(let result):
                    decodedArguments.removeAll()
                    if let failure = result.failure {
                        out.event(.messageUpdate(
                            usage: nil,
                            event: RPCAssistantMessageEvent(type: "error", error: failure.message)
                        ))
                    }
                    closeTurn()
                    out.event(.agentEnd(message: lastAssistant))
                case .queueChanged(let steering, let followUp):
                    out.event(.queueUpdate(steering: steering, followUp: followUp))
                case .settled(let aborted):
                    out.event(.agentSettled(aborted: aborted))
                case .failed:
                    break
                case .sessionWriteFailed(let message):
                    FileHandle.standardError.write(Data("harness-rpc: session write failed: \(message)\n".utf8))
                }
            }
        }
    }

    // MARK: - Payloads

    private func payload(
        for turn: AssistantTurn, arguments: (ToolCall) -> JSONValue? = { try? $0.parsedArguments() }
    ) -> RPCMessagePayload {
        RPCMessagePayload(
            role: "assistant",
            text: turn.text,
            toolCalls: turn.toolCalls.map {
                RPCToolCallPayload(id: $0.id, name: $0.name, arguments: arguments($0))
            },
            stopReason: turn.finishReason.rpcStopReason
        )
    }

    private func payload(for message: Message) -> RPCMessagePayload {
        switch message {
        case .user(let text):
            return RPCMessagePayload(role: "user", text: text)
        case .assistant(let turn):
            return payload(for: turn)
        case .userImages(let text, _):
            return RPCMessagePayload(role: "user", text: text.isEmpty ? "[image]" : text)
        case .tool(let result):
            return RPCMessagePayload(
                role: "toolResult", text: result.content,
                toolCallId: result.callID, toolName: result.name, isError: result.isError
            )
        }
    }

    private func modelObject(_ id: String) -> [String: Any] {
        if providerID == "deepseek", let info = ModelCatalog.model(id: id) { return modelObject(info) }
        var object: [String: Any] = ["id": id, "provider": providerID, "name": id, "reasoning": false,
                                     "api": "openai-completions", "contextWindow": contextWindow, "maxTokens": maxOutput]
        if providerID == "anthropic", useAnthropicHelper {
            object["api"] = "anthropic-messages"
            object["reasoning"] = true
            object["thinkingLevels"] = ["low", "medium", "high", "max"]
            object["thinkingLevelMap"] = levelMap(["low", "medium", "high", "max"])
            object["input"] = ["text", "image"]
        }
        if providerID == "openai" {
            object["api"] = "openai-responses"
            object["reasoning"] = true
            object["thinkingLevels"] = ["low", "medium", "high", "max"]
            object["thinkingLevelMap"] = levelMap(["low", "medium", "high", "max"])
            object["input"] = ["text", "image"]
        }
        return object
    }

    // Explicit null disables levels for clients that assume absent entries are supported.
    private func levelMap(_ levels: [String]) -> [String: Any] {
        var map: [String: Any] = ["off": "off"]
        for level in ["minimal", "low", "medium", "high", "xhigh", "max"] {
            if levels.contains(level) { map[level] = level } else { map[level] = NSNull() }
        }
        return map
    }

    /// Encodes a catalog entry for the host.
    private func modelObject(_ info: ModelInfo) -> [String: Any] {
        var object: [String: Any] = [
            "id": info.id,
            "name": info.name,
            "api": "openai-completions",
            "reasoning": info.supportsThinking,
            "input": info.supportsImages ? ["text", "image"] : ["text"],
            "thinkingLevelMap": levelMap(info.thinkingLevels),
            "provider": providerID,
            "contextWindow": info.contextWindow,
            "maxTokens": info.maxOutputTokens,
        ]
        if info.supportsThinking, !info.thinkingLevels.isEmpty {
            object["thinkingLevels"] = info.thinkingLevels
        }
        return object
    }

    /// Encode tool results as content blocks
    /// rather than the bare string our own decoder also accepts.
    private func toolResultPayload(_ text: String) -> JSONValue {
        .object(["content": .array([.object(["type": .string("text"), "text": .string(text)])])])
    }

    private func usageObject(_ usage: Usage) -> JSONValue {
        .object([
            "input": .number(Double(usage.inputTokens)),
            "output": .number(Double(usage.outputTokens)),
            "cacheRead": .number(Double(usage.cacheHitTokens)),
            "cacheWrite": .number(0),
            "totalTokens": .number(Double(usage.totalTokens)),
        ])
    }

    private func stateData() -> [String: Any] {
        let snapshot = thread.snapshot()
        var data: [String: Any] = [
            "model": modelObject(snapshot.model),
            "isStreaming": snapshot.isStreaming,
            "isCompacting": snapshot.isCompacting,
            "steeringMode": "all",
            "followUpMode": "one-at-a-time",
            "sessionId": sessionID,
            "autoCompactionEnabled": thread.autoCompactionEnabled,
            "messageCount": snapshot.messages.count,
            "pendingMessageCount": snapshot.pendingMessageCount,
        ]
        if let thinking = snapshot.thinkingLevel {
            data["thinkingLevel"] = thinking
        }
        if let file = sessionFile {
            data["sessionFile"] = file.path
        }
        return data
    }

    private func statsData() -> [String: Any] {
        let (snapshot, counts) = thread.snapshotWithMessageCounts()
        let window = ModelCatalog.model(id: snapshot.model)?.contextWindow ?? contextWindow
        let percent = window > 0 ? Double(snapshot.contextTokens) / Double(window) * 100 : 0
        var data: [String: Any] = [
            "sessionId": sessionID,
            "userMessages": counts.user,
            "assistantMessages": counts.assistant,
            "toolCalls": snapshot.stats.toolCalls,
            "toolResults": counts.toolResults,
            "totalMessages": snapshot.messages.count,
            "tokens": [
                "input": snapshot.usage.inputTokens,
                "output": snapshot.usage.outputTokens,
                "cacheRead": snapshot.usage.cacheHitTokens,
                "cacheWrite": 0,
                "total": snapshot.usage.totalTokens,
            ],
            "cost": Pricing.cost(for: snapshot.usage, model: snapshot.model) ?? 0,
            "contextUsage": [
                "tokens": snapshot.contextTokens,
                "contextWindow": window,
                "percent": percent,
            ],
        ]
        if let file = sessionFile { data["sessionFile"] = file.path }
        return data
    }

    private func respond(
        id: String?, command: String, success: Bool = true,
        data: [String: Any]? = nil, error: String? = nil
    ) {
        var record: [String: Any] = ["type": "response", "command": command, "success": success]
        if let id { record["id"] = id }
        if let data { record["data"] = data }
        if let error { record["error"] = error }
        out.object(record)
    }
}

// MARK: - Launch

struct Launch {
    var model = ProcessInfo.processInfo.environment["HARNESS_MODEL"] ?? "deepseek-flash"
    var baseURL = URL(string: "https://api.deepseek.com")!
    var providerID: String?
    var apiKey = ""
    var useChatGPT = false
    var useAnthropicHelper = false
    var speed: String?
    var sessionDirectory: URL?
    var sessionID = UUID().uuidString.lowercased()
    var thinking: String?
    var maxTurns: Int?
    var compactAfter: Int?
    var hostToolTimeout: Double = 120
    var systemPrompt: String?
    var subagents = false
    var noBuiltins = false
    var noTools = false
    var skillsDirectory: URL?
    var mcpCommands: [String] = []
    var cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

    static func parse(_ arguments: [String]) -> Launch {
        var launch = Launch()
        var index = 0
        var modelSpecified = false
        var noSession = false
        var noSkills = false
        var endpointSpecified = false
        var base: String?
        var keySpecified = false
        func optionError(_ message: String) -> Never {
            FileHandle.standardError.write(Data("harness-rpc: \(message)\n".utf8))
            exit(2)
        }
        func next(_ flag: String) -> String? {
            let argument = arguments[index]
            if argument.hasPrefix(flag + "=") { return String(argument.dropFirst(flag.count + 1)) }
            guard index + 1 < arguments.count else {
                FileHandle.standardError.write(Data("harness-rpc: \(flag) needs a value\n".utf8))
                return nil
            }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index].prefix(while: { $0 != "=" }) {
            case "--provider":
                guard launch.providerID == nil else { optionError("duplicate --provider") }
                guard let name = next("--provider") else { optionError("missing provider") }
                launch.providerID = name
                launch.useChatGPT = launch.providerID == "openai"
            case "--no-session": noSession = true
            case "--no-tools": launch.noTools = true; launch.noBuiltins = true
            case "--no-builtin-tools": launch.noBuiltins = true
            case "--no-skills": noSkills = true
            case "--model":
                guard let model = next("--model"), !model.isEmpty else { optionError("missing model") }
                launch.model = model; modelSpecified = true
            case "--base-url":
                endpointSpecified = true
                base = next("--base-url") ?? ""
            case "--api-key":
                keySpecified = true
                launch.apiKey = next("--api-key") ?? launch.apiKey
            case "--session-dir":
                if let raw = next("--session-dir") { launch.sessionDirectory = URL(fileURLWithPath: raw) }
            case "--session-id": launch.sessionID = next("--session-id") ?? launch.sessionID
            case "--speed":
                guard let speed = next("--speed") else { optionError("missing --speed value") }
                launch.speed = speed
            case "--thinking": launch.thinking = next("--thinking")
            case "--approve":
                FileHandle.standardError.write(Data("harness-rpc: --approve has been removed; tools run with your account's access\n".utf8))
                exit(2)
            case "--max-turns":
                if let raw = next("--max-turns"), let value = Int(raw), value > 0 { launch.maxTurns = value }
            case "--host-tool-timeout":
                if let raw = next("--host-tool-timeout"), let value = Double(raw) { launch.hostToolTimeout = value }
            case "--compact-after":
                if let raw = next("--compact-after"), let value = Int(raw) { launch.compactAfter = value }
            case "--system-prompt-file":
                guard let file = next("--system-prompt-file"), let text = try? String(contentsOfFile: file, encoding: .utf8), !text.isEmpty else { optionError("cannot read system prompt file") }
                launch.systemPrompt = text
            case "--subagents": launch.subagents = true
            case "--no-codemode":
                FileHandle.standardError.write(Data("harness-rpc: --no-codemode has been removed; Codemode is always available on macOS\n".utf8))
                exit(2)
            case "--skills":
                if let raw = next("--skills") { launch.skillsDirectory = URL(fileURLWithPath: raw) }
            case "--mcp":
                // One command line per flag, split on spaces.
                if let raw = next("--mcp") { launch.mcpCommands.append(raw) }
            case "--cwd":
                if let raw = next("--cwd") { launch.cwd = URL(fileURLWithPath: raw) }
            default:
                break
            }
            index += 1
        }
        if noSession { launch.sessionDirectory = nil }
        if noSkills || launch.noTools { launch.skillsDirectory = nil }
        if launch.noBuiltins { launch.subagents = false; launch.mcpCommands = [] }
        if let speed = launch.speed, !launch.useChatGPT || !["standard", "fast"].contains(speed) {
            optionError("--speed requires --provider openai and standard or fast")
        }
        if launch.useChatGPT {
            #if os(macOS)
            guard !endpointSpecified, !keySpecified else { optionError("--provider openai cannot be combined with --base-url or --api-key") }
            guard modelSpecified, !launch.model.isEmpty else { optionError("pass --model with a model from `kestrel models openai`") }
            return launch
            #else
            optionError("ChatGPT sign-in is available on macOS")
            #endif
        }
        do {
            let route = try ProviderRoute(name: launch.providerID, base: base, key: keySpecified ? launch.apiKey : nil,
                                          environment: ProcessInfo.processInfo.environment)
            if launch.providerID != nil, route.id != "deepseek", !modelSpecified || launch.model.isEmpty { optionError("pass --model for this provider") }
            launch.providerID = route.id
            launch.baseURL = route.endpoint
            launch.apiKey = route.key
            if route.id == "anthropic", route.key.isEmpty, !keySpecified {
                #if os(macOS)
                launch.useAnthropicHelper = true
                #else
                optionError("set ANTHROPIC_API_KEY to use Anthropic models")
                #endif
            }
        } catch { optionError(String(describing: error)) }
        return launch
    }
}

#if os(macOS)
if CommandLine.arguments.dropFirst().elementsEqual([CodemodeWorker.argument]) {
    CodemodeWorker.run()
}
#endif
let launch = Launch.parse(Array(CommandLine.arguments.dropFirst()))
if !launch.useChatGPT && !launch.useAnthropicHelper && launch.providerID != "gemini" && launch.apiKey.isEmpty {
    // Metadata commands work before sign-in; a prompt fails as authentication.
    FileHandle.standardError.write(Data("harness-rpc: no API key in the environment; prompts will fail\n".utf8))
}

let session: SessionStore?
do {
    session = try launch.sessionDirectory.map { directory in
        let url = try SessionStore.path(in: directory, id: launch.sessionID)
        return try SessionStore(url: url, id: launch.sessionID, workingDirectory: launch.cwd)
    }
} catch {
    FileHandle.standardError.write(Data("harness-rpc: could not open the session: \(error.localizedDescription)\n".utf8))
    exit(2)
}
let sessionFile = session?.url

let provider: any ChatProvider
#if os(macOS)
if launch.useChatGPT {
    provider = OpenAIResponsesProvider(fast: launch.speed == "fast")
} else if launch.useAnthropicHelper {
    provider = AnthropicProvider()
} else {
    provider = OpenAIProvider(baseURL: launch.baseURL, apiKey: launch.apiKey, providerID: launch.providerID)
}
#else
provider = OpenAIProvider(baseURL: launch.baseURL, apiKey: launch.apiKey)
#endif
let workspace = Workspace(root: launch.cwd)
let stop = StopFlag()
let skills = launch.skillsDirectory.map { SkillCatalog.discover(in: [$0]) } ?? []
let toolOutputs = ToolOutputStore.standard
var tools: [any Tool] = launch.noBuiltins ? [] : DefaultTools.coding(workspace: workspace, outputStore: toolOutputs, shouldStop: { stop.isStopped })
if !skills.isEmpty {
    tools.append(SkillTool(skills: skills))
}
if launch.subagents {
    // Built from the tools above, so the child cannot spawn another child.
    tools.append(SubagentTool(provider: provider, model: launch.model,
                              systemPrompt: DefaultTools.codingSystemPrompt, tools: tools))
}
var mcpClients: [MCPClient] = []
#if os(macOS) || os(Linux)
for command in launch.mcpCommands {
    let parts = command.split(separator: " ").map(String.init)
    guard !parts.isEmpty else { continue }
    do {
        let client = try MCPClient(command: parts, cwd: launch.cwd)
        let info = try await client.initialize()
        let remoteTools = try await client.listTools()
        mcpClients.append(client)
        var skipped: [String] = []
        for remote in remoteTools {
            // A server exposing the same name as a local tool would never be
            // reached; say so instead of shipping a dead tool.
            if tools.contains(where: { $0.name == remote.name }) {
                skipped.append(remote.name)
                continue
            }
            tools.append(MCPToolAdapter(client: client, tool: remote))
        }
        var report = "harness-rpc: mcp \(info.name) \(info.version): \(remoteTools.count - skipped.count) tool(s)"
        if !skipped.isEmpty { report += ", skipped duplicates: \(skipped.joined(separator: ", "))" }
        FileHandle.standardError.write(Data((report + "\n").utf8))
    } catch {
        FileHandle.standardError.write(Data(
            "harness-rpc: mcp \(command) failed: \(error)\n".utf8
        ))
    }
}
#endif
defer {
    for client in mcpClients { client.close() }
}
let contextWindow = ModelCatalog.model(id: launch.model)?.contextWindow ?? 1_000_000
let compactAfter = launch.compactAfter ?? (contextWindow * 3 / 4)
let thread = AgentThread(
    sessionID: launch.sessionID,
    session: session,
    model: launch.model,
    thinkingLevel: launch.thinking,
    provider: provider,
    tools: tools,
    systemPrompt: [launch.systemPrompt ?? (launch.noBuiltins ? "" : DefaultTools.codingSystemPrompt), SkillCatalog.promptSection(skills)]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n"),
    maxTurns: launch.maxTurns ?? 25,
    compaction: CompactionPolicy(thresholdTokens: compactAfter, keepRecentMessages: 4),
    outputStore: toolOutputs,
    stopFlag: stop
)

let out = Output()
let bridge = HostToolBridge(timeout: launch.hostToolTimeout) { record in out.object(record) }
Server(
    thread: thread,
    out: out,
    bridge: bridge,
    providerID: launch.providerID ?? "deepseek",
    useAnthropicHelper: launch.useAnthropicHelper,
    allowHostTools: !launch.noTools,
    sessionID: launch.sessionID,
    sessionFile: sessionFile,
    contextWindow: ModelCatalog.model(id: launch.model)?.contextWindow ?? 1_000_000,
    maxOutput: ModelCatalog.model(id: launch.model)?.maxOutputTokens ?? 384_000
).run()
