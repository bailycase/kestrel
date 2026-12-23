import Foundation

/// The request may already be running remotely. Even before the first delta,
/// retrying it as a transient transport error could duplicate an inference.
struct UncertainDelivery: Error, CustomStringConvertible {
    let description: String
}

public struct AgentConfig: Sendable {
    public var model: String
    public var systemPrompt: String
    /// One turn is one model request plus the tools it asked for.
    public var maxTurns: Int
    /// Context window for the model, used to size compaction.
    public var contextWindow: Int
    /// Provider thinking setting, passed through with each request.
    public var thinkingLevel: String?
    /// Attempts per request when the failure is transient (transport, 5xx, 429).
    public var maxAttempts: Int
    /// First retry waits this long; each further retry doubles it.
    public var retryDelay: Duration
    /// Compact the history mid-run when the context grows past the threshold.
    /// Nil leaves the history alone.
    public var compaction: CompactionPolicy?
    /// Keeps full tool output that did not fit the context. Nil falls back to
    /// truncating with a note and no way to read the rest.
    public var outputStore: ToolOutputStore?
    /// Tool results larger than this are spilled and replaced with a preview.
    public var outputLimitBytes: Int
    /// Asked before each tool call runs; nil runs every call.
    public var toolGate: ToolGate?
    /// Keeps old tool output out of what the model is sent (`ContextTrim`); nil sends the conversation whole.
    public var contextTrim: ContextTrim?
    /// Turns pictures into words for a model that can't view them (`ImageDescriber`); nil sends them as they are.
    public var imageDescriber: ImageDescriber?
    /// Awaited before each model request with the conversation as it stands, which then ends with the user's message or
    /// the latest tool results: a host may hold the run at that boundary (to hand it to another process, or while a
    /// helper is paused) until it returns. A stop while it waits ends the run there. Nil never holds.
    public var beforeRequest: (@Sendable ([Message]) async -> Void)?
    package var streamsToolOutput = true
    package var recordTurnTimings = false
    // Called for each actual summary request, even if its result is discarded.
    package var recordCompactionUsage: (@Sendable (Usage?) -> Void)?
    package var tracePhase: (@Sendable (TracePhase) -> Void)?
    package var traceChatUsage: (@Sendable (Usage) -> Void)?
    // Batch index and name on entry, batch index and nil on return.
    package var traceTool: (@Sendable (Int, String?) -> Void)?

    package enum TracePhase: String, Sendable {
        case model, retry, tools, compaction, settling
    }

    public init(
        model: String,
        systemPrompt: String = AgentLoop.defaultSystemPrompt,
        maxTurns: Int = 25,
        contextWindow: Int = 1_000_000,
        thinkingLevel: String? = nil,
        maxAttempts: Int = 3,
        retryDelay: Duration = .milliseconds(500),
        compaction: CompactionPolicy? = nil,
        outputStore: ToolOutputStore? = nil,
        outputLimitBytes: Int = AgentLoop.maxToolOutputBytes
    ) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.maxTurns = maxTurns
        self.contextWindow = contextWindow
        self.thinkingLevel = thinkingLevel
        self.maxAttempts = maxAttempts
        self.retryDelay = retryDelay
        self.compaction = compaction
        self.outputStore = outputStore
        self.outputLimitBytes = outputLimitBytes
    }
}

public struct RunStats: Sendable, Equatable {
    public var turns: Int = 0
    public var toolCalls: Int = 0
    /// Turns where the model asked for more than one tool call at once.
    public var batchedTurns: Int = 0
    /// Requests repeated after a transient provider failure.
    public var retries: Int = 0
    public var inputTokens: Int = 0
    public var outputTokens: Int = 0
    public var cacheHitTokens: Int = 0
    public var turnsWithUsage: Int = 0
    /// Compaction requests are not included in these token totals.
    public var compactionAttempts: Int = 0
    /// Prompt tokens in the most recent request, which is what the context holds.
    public var contextTokens: Int = 0
    /// Times the history was summarized mid-run.
    public var compactions: Int = 0
    public var duration: Duration = .zero
    /// Time spent waiting for model streams, including failures but not backoff.
    public var providerDuration: Duration = .zero
    /// Wall time spent executing tool batches, not the sum of parallel calls.
    public var toolDuration: Duration = .zero

    package struct ToolOutcome: Sendable, Equatable {
        package enum Status: String, Sendable {
            case ok, error, skipped, cancelled
            case invalidArguments = "invalid_arguments"
            case unknownTool = "unknown_tool"
        }

        package var status: Status
        package var targetID: Int?
        package var duration: Duration? = nil
        // UTF-8 bytes of tool-message content, after applying the context budget.
        package var contextBytes: Int? = nil
        package var argumentBytes: Int? = nil
        package var invocationID: Int? = nil
        package var resultID: Int? = nil
    }

    package struct TurnTiming: Sendable, Equatable {
        package let modelDuration: Duration
        package let toolDuration: Duration
        package let toolNames: [String]
        package let usage: Usage?
        package let toolOutcomes: [ToolOutcome]?
        package let assistantTextBytes: Int?
        package let assistantReasoningBytes: Int?
        package let toolArgumentBytes: Int?
    }
    package var turnTimings: [TurnTiming] = []

    public init() {}

    public var totalTokens: Int { inputTokens + outputTokens }
    public var usage: Usage {
        Usage(inputTokens: inputTokens, outputTokens: outputTokens, cacheHitTokens: cacheHitTokens)
    }
}

public enum RunFailure: Error, Sendable, Equatable {
    case invalidInput(String)
    case authentication(String)
    case rateLimited(retryAfter: Double?, String)
    case contextOverflow(String)
    case server(Int, String)
    case transport(String)
    case truncated
    case contentFiltered
    case turnLimit
    case cancelled

    public var message: String {
        switch self {
        case .invalidInput(let detail): "invalid input: \(detail)"
        case .authentication(let detail): "authentication failed: \(detail)"
        case .rateLimited(_, let detail): "rate limited: \(detail)"
        case .contextOverflow(let detail): "context window exceeded: \(detail)"
        case .server(let status, let detail): "provider error (HTTP \(status)): \(detail)"
        case .transport(let detail): "network error: \(detail)"
        case .truncated: "output hit the token limit"
        case .contentFiltered: "the provider filtered the response"
        case .turnLimit: "turn limit reached"
        case .cancelled: "cancelled"
        }
    }

    init?(finishReason: FinishReason) {
        switch finishReason {
        case .length: self = .truncated
        case .contentFilter: self = .contentFiltered
        case .aborted: self = .cancelled
        case .stop, .toolCalls, .unknown: return nil
        }
    }

    public init?(_ error: any Error) {
        switch error {
        case let error as ProviderError:
            switch error {
            case .unauthorized(_, let body): self = .authentication(body)
            case .rateLimited(_, let body, let retryAfter):
                self = .rateLimited(retryAfter: ProviderError.validRetryAfter(retryAfter), body)
            case .contextOverflow(_, let body): self = .contextOverflow(body)
            case .server(let status, let body): self = .server(status, body)
            case .stream(let message): self = .transport(message)
            case .transport(let message): self = .transport(message)
            }
        case is CancellationError:
            self = .cancelled
        default:
            self = .transport(String(describing: error))
        }
    }
}

/// Everything produced by one run. `newMessages` is valid whatever `failure`
/// says: the caller appends it to its history and the conversation stays
/// replayable.
public struct RunResult: Sendable {
    /// Messages produced by this run, in order, ready to append to the caller's history.
    public var newMessages: [Message]
    /// The conversation the run actually ended with. It differs from
    /// `before + newMessages` when the loop compacted mid-run, and a caller that
    /// keeps history should prefer it.
    public var conversation: [Message]
    public var failure: RunFailure?
    public var stats: RunStats
    public var text: String

    public init(
        newMessages: [Message],
        failure: RunFailure?,
        stats: RunStats,
        text: String,
        conversation: [Message] = []
    ) {
        self.newMessages = newMessages
        self.conversation = conversation
        self.failure = failure
        self.stats = stats
        self.text = text
    }
}

public enum AgentEvent: Sendable {
    case textDelta(String)
    case reasoningDelta(String)
    /// A tool call is being streamed: first seen, then its JSON arguments, then
    /// the assembled call. A host draws an argument buffer from these.
    case assistantToolCallStarted(index: Int, id: String, name: String)
    case assistantToolCallDelta(index: Int, fragment: String)
    case assistantToolCallFinished(index: Int, call: ToolCall)
    case retry(RunFailure, attempt: Int, delay: Duration)
    case turn(AssistantTurn, Usage?)
    /// A call has reached dispatch. Calls skipped before dispatch only emit a result.
    case toolStarted(ToolCall)
    /// Output a running tool published mid-call. Chunks arrive in the order the
    /// tool emitted them, and never after that call's `.toolFinished`.
    case toolOutput(callID: String, chunk: String)
    case toolFinished(ToolMessage)
    /// A message the host steered in mid-run, delivered where the loop consumed it.
    case userMessage(Message)
    /// Context the host added mid-run (`AgentThread.addContext`): a user message the model reads, appended after a tool
    /// batch. It never keeps a run going on its own.
    case contextMessage(Message)
    case compactionStarted
    case compactionFinished(tokensAfter: Int, context: [Message]?)
    /// The run reached a boundary before its next model request and asks `AgentConfig.beforeRequest`. Sent only when
    /// there is one, so a reader that marks the point sees it after every event before it.
    case boundary
    case sessionWriteFailed(String)
    case finished(RunResult)
}

/// Supply user messages typed while the agent works. They are appended after
/// the current tool batch, before the next request.
public typealias SteeringSource = @Sendable () -> [String]

public enum AgentLoop {
    public static let defaultSystemPrompt = """
    You are a coding agent running in a terminal. You work in the current directory.

    - Use search to find code. Read only the lines you need, not whole large files.
    - Read a file before you change it, and keep edits exact.
    - When two tool calls do not depend on each other, make them in the same turn.
    - For a rename, use one edit call with replace_all instead of one call per occurrence.
    - Use the shell for builds and tests.
    - When a tool reports an error, read it and adjust instead of repeating the call.
    - Do not re-read a file you just wrote, and do not re-run a check that already passed.
    - When the task is done, stop and say what changed in one or two sentences.
    - Prefer relative paths for files in the current directory. Never ask the user to run something you can run yourself.
    """

    public static let maxToolOutputBytes = 64 * 1024

    /// Runs one conversation turn to completion. Never throws; failures arrive
    /// in the final `.finished` result with the messages produced so far.
    public static func run(
        messages: [Message],
        provider: any ChatProvider,
        tools: [any Tool] = [],
        config: AgentConfig,
        steering: SteeringSource? = nil,
        context: SteeringSource? = nil,
        session: SessionStore? = nil,
        shouldStop: @escaping @Sendable () -> Bool = { false }
    ) -> AsyncStream<AgentEvent> {
        start(messages: messages, provider: provider, tools: tools, config: config,
              steering: steering, context: context, session: session, shouldStop: shouldStop).events
    }

    package static func start(
        messages: [Message],
        provider: any ChatProvider,
        tools: [any Tool],
        config: AgentConfig,
        steering: SteeringSource?,
        context: SteeringSource? = nil,
        session: SessionStore?,
        shouldStop: @escaping @Sendable () -> Bool,
        initialRunProvider: (any ChatProvider)? = nil
    ) -> (events: AsyncStream<AgentEvent>, task: Task<Void, Never>) {
        let (events, continuation) = AsyncStream<AgentEvent>.makeStream()
        let task = Task {
            let emit: @Sendable (AgentEvent) -> Void = { event in
                // Commit the call before dispatch, and the checkpoint before the next request.
                do { try session?.record(event) }
                catch { continuation.yield(.sessionWriteFailed(error.localizedDescription)) }
                continuation.yield(event)
            }
            let result = await execute(
                messages: messages, provider: provider, tools: tools, config: config,
                steering: steering, context: context, shouldStop: shouldStop, initialRunProvider: initialRunProvider, emit: emit
            )
            emit(.finished(result))
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return (events, task)
    }

    private static func execute(
        messages: [Message],
        provider: any ChatProvider,
        tools: [any Tool],
        config: AgentConfig,
        steering: SteeringSource?,
        context: SteeringSource? = nil,
        shouldStop: @escaping @Sendable () -> Bool,
        initialRunProvider: (any ChatProvider)?,
        emit: @escaping @Sendable (AgentEvent) -> Void
    ) async -> RunResult {
        let clock = ContinuousClock()
        let start = clock.now
        var stats = RunStats()
        var produced: [Message] = []
        var text = ""
        var failure: RunFailure?

        var conversation = messages
        func finish() -> RunResult {
            stats.duration = clock.now - start
            return RunResult(
                newMessages: produced,
                failure: failure,
                stats: stats,
                text: text,
                conversation: conversation
            )
        }

        guard !messages.isEmpty else {
            failure = .invalidInput("no messages")
            return finish()
        }
        guard messages.last?.isUserOrTool == true else {
            failure = .invalidInput("the last message must be from the user or a tool result")
            return finish()
        }

        var completed = false
        let codemodePaging = tools.contains { $0.name == "codemode" } && !tools.contains { $0.name == "read_output" }

        /// Gives every call a result, so a stopped run still leaves history a
        /// provider will accept.
        func appendUnanswered(_ call: ToolCall, reason: String) {
            let message = ToolMessage(
                callID: call.id, name: call.name, content: "Error: \(reason)", isError: true
            )
            produced.append(.tool(message))
            conversation.append(.tool(message))
            emit(.toolFinished(message))
        }

        /// Appends any messages typed while the agent worked, and says whether
        /// the run should keep going because of them.
        func drainSteering() -> Bool {
            guard let steering else { return false }
            let pending = steering()
            guard !pending.isEmpty else { return false }
            for message in pending {
                let userMessage = Message.user(message)
                conversation.append(userMessage)
                produced.append(userMessage)
                emit(.userMessage(userMessage))
            }
            return true
        }

        // A hidden shell, a restricted child or a host that did not opt in cannot
        // gain command access through a script. Never mutate the registered tools.
        let tools: [any Tool] = {
            guard config.toolGate?.allowsScriptShell == true,
                  let shell = tools.first(where: { $0.name == "shell" }) else { return tools }
            return tools.map { ($0 as? any GatedScriptTool)?.includingShell(shell) ?? $0 }
        }()
        let definitions = tools.map(\.definition)
        let scopedProvider = provider as? any RunScopedChatProvider
        var runProvider = initialRunProvider ?? scopedProvider?.forAppendOnlyRun() ?? provider
        var traceTargetIDs: [String: Int] = [:]
        var toolTrace = config.recordTurnTimings ? ToolTrace() : nil
        var recoveredFromOverflow = false
        while stats.turns < config.maxTurns {
            if Task.isCancelled || shouldStop() {
                failure = .cancelled
                break
            }
            if let hold = config.beforeRequest {
                emit(.boundary)
                await hold(conversation)
                if Task.isCancelled || shouldStop() {
                    failure = .cancelled
                    break
                }
            }
            stats.turns += 1
            let modelBefore = stats.providerDuration
            let toolsBefore = stats.toolDuration
            var requestedTools: [String] = []
            var turnUsage: Usage?
            var toolOutcomes: [RunStats.ToolOutcome]?
            var turn: AssistantTurn?
            defer {
                if config.recordTurnTimings {
                    stats.turnTimings.append(.init(modelDuration: stats.providerDuration - modelBefore,
                                                   toolDuration: stats.toolDuration - toolsBefore,
                                                   toolNames: requestedTools, usage: turnUsage,
                                                   toolOutcomes: toolOutcomes,
                                                   assistantTextBytes: turn?.text.utf8.count,
                                                   assistantReasoningBytes: turn.map { $0.reasoning?.utf8.count ?? 0 },
                                                   toolArgumentBytes: toolOutcomes.map { outcomes in
                                                       outcomes.reduce(0) { $0 + ($1.argumentBytes ?? 0) }
                                                   } ?? turn.map { response in
                                                       response.toolCalls.reduce(0) { $0 + $1.arguments.utf8.count }
                                                   }))
                }
            }

            var sent = conversation
            if let trim = config.contextTrim {
                let trimmed = trim.request(conversation, window: config.contextWindow)
                // A batch rewrote earlier messages: what was sent before is no longer this request's prefix.
                if trimmed.moved { runProvider = scopedProvider?.forAppendOnlyRun() ?? provider }
                sent = trimmed.messages
            }
            if let describer = config.imageDescriber { sent = await describer.describing(sent) }
            var request = ChatRequest(
                model: config.model,
                systemPrompt: config.systemPrompt,
                messages: sent,
                tools: definitions,
                thinkingLevel: config.thinkingLevel
            )

            var emittedProgress = false
            var attempt = 1
            while true {
                guard !Task.isCancelled, !shouldStop() else {
                    failure = .cancelled
                    break
                }
                failure = nil
                config.tracePhase?(.model)
                if config.recordTurnTimings {
                    request.purpose = .chat(turn: stats.turns, attempt: attempt)
                }
                let requestStart = clock.now
                do {
                    events: for try await event in runProvider.stream(request) {
                        try Task.checkCancellation()
                        switch event {
                        case .textDelta(let delta):
                            emittedProgress = true
                            emit(.textDelta(delta))
                        case .toolCallStarted(let index, let id, let name):
                            emittedProgress = true
                            emit(.assistantToolCallStarted(index: index, id: id, name: name))
                        case .toolCallDelta(let index, let fragment):
                            emittedProgress = true
                            emit(.assistantToolCallDelta(index: index, fragment: fragment))
                        case .toolCallFinished(let index, let call):
                            emittedProgress = true
                            emit(.assistantToolCallFinished(index: index, call: call))
                        case .reasoningDelta(let delta):
                            emittedProgress = true
                            emit(.reasoningDelta(delta))
                        case .done(let assistantTurn, let usage):
                            turn = assistantTurn
                            turnUsage = usage
                            if let usage {
                                stats.turnsWithUsage += 1
                                stats.inputTokens += usage.inputTokens
                                stats.outputTokens += usage.outputTokens
                                stats.cacheHitTokens += usage.cacheHitTokens
                                stats.contextTokens = usage.inputTokens
                                config.contextTrim?.observe(promptTokens: usage.inputTokens)
                                config.traceChatUsage?(usage)
                            }
                            break events
                        }
                        if shouldStop() { break }
                    }
                } catch {
                    failure = Task.isCancelled ? .cancelled : RunFailure(error)
                    if error is UncertainDelivery { emittedProgress = true }
                }
                stats.providerDuration += clock.now - requestStart
                config.tracePhase?(.settling)

                if turn != nil { break }
                // Readers can't retract emitted deltas. Don't splice a second response onto a partial one.
                guard !emittedProgress, attempt < config.maxAttempts, isTransient(failure),
                      !Task.isCancelled, !shouldStop() else {
                    break
                }
                attempt += 1
                stats.retries += 1
                var delay = config.retryDelay * (1 << (attempt - 2))
                if case .rateLimited(retryAfter: let retryAfter?, _) = failure,
                   retryAfter > 0, delay < .seconds(retryAfter) {
                    delay = .seconds(retryAfter)
                }
                config.tracePhase?(.retry)
                emit(.retry(failure ?? .transport("transient failure"), attempt: attempt, delay: delay))
                do {
                    let deadline = clock.now + delay
                    // A host can stop through the callback without cancelling the task.
                    while !shouldStop() {
                        let now = clock.now
                        guard now < deadline else { break }
                        try await clock.sleep(until: min(deadline, now + .milliseconds(100)))
                    }
                } catch {
                    failure = .cancelled
                    break
                }
            }

            // An overflow is recoverable: summarize, then ask again with the
            // smaller conversation, if the run has a turn left to use it.
            if case .contextOverflow? = failure,
               stats.turns < config.maxTurns,
               !emittedProgress,
               let policy = config.compaction,
               !recoveredFromOverflow,
               conversation.count > 2 {
                guard !Task.isCancelled, !shouldStop() else {
                    failure = .cancelled
                    break
                }
                recoveredFromOverflow = true
                stats.compactionAttempts += 1
                config.tracePhase?(.compaction)
                let summary = try? await Compactor.summarize(
                    conversation,
                    provider: provider,
                    config: config,
                    policy: CompactionPolicy(
                        thresholdTokens: 0,
                        keepRecentMessages: policy.keepRecentMessages,
                        keepRecentTokens: policy.keepRecentTokens
                    )
                )
                config.tracePhase?(.settling)
                guard !Task.isCancelled, !shouldStop() else {
                    failure = .cancelled
                    break
                }
                if let summarized = summary, !summarized.summary.isEmpty {
                    // Replacing a prior checkpoint can shrink the request even
                    // when the number of messages stays the same.
                    let reduced = Compactor.estimatedTokens(summarized.messages)
                    if reduced < Compactor.estimatedTokens(conversation) {
                        emit(.compactionStarted)
                        conversation = summarized.messages
                        runProvider = scopedProvider?.forAppendOnlyRun() ?? provider
                        stats.contextTokens = reduced
                        stats.compactions += 1
                        config.contextTrim?.reset()
                        failure = nil
                        emit(.compactionFinished(tokensAfter: reduced, context: conversation))
                        continue
                    }
                }
            }

            guard let turn else {
                failure = failure ?? (shouldStop() ? .cancelled : .transport("the provider returned no response"))
                break
            }

            if config.recordTurnTimings {
                requestedTools = turn.toolCalls.map { call in
                    definitions.contains(where: { $0.name == call.name }) ? call.name : "unregistered"
                }
            }
            produced.append(.assistant(turn))
            conversation.append(.assistant(turn))
            emit(.turn(turn, turnUsage))
            text += turn.text

            if failure != nil {
                for call in turn.toolCalls {
                    appendUnanswered(call, reason: "the request failed before this call ran")
                }
                break
            }
            if shouldStop() || Task.isCancelled {
                for call in turn.toolCalls {
                    appendUnanswered(call, reason: "the run was stopped before this call ran")
                }
                failure = .cancelled
                break
            }

            if let interruption = RunFailure(finishReason: turn.finishReason) {
                // Keep the transcript replayable without acting on an interrupted response.
                for call in turn.toolCalls {
                    appendUnanswered(call, reason: "\(interruption.message); the call was not executed.")
                }
                failure = interruption
                break
            }

            // Independent calls run concurrently. Results keep the model's call order.
            stats.toolCalls += turn.toolCalls.count
            if turn.toolCalls.count > 1 { stats.batchedTurns += 1 }
            let calls = turn.toolCalls
            // Each call as the tool that runs it takes it: a name another harness gave the job resolved (`ToolAliases`). The
            // model's own call names its result.
            let resolved = calls.map { ToolAliases.resolve($0, in: tools) }
            let dispatched = zip(calls, resolved).map { call, resolved in resolved?.call ?? call }
            if !calls.isEmpty { config.tracePhase?(.tools) }
            let toolStart = clock.now
            var outputs = [ToolMessage?](repeating: nil, count: calls.count)

            var phases: [Range<Int>] = []
            if calls.count == 1 {
                phases.append(0..<1)
            } else if !calls.isEmpty {
                let batchTools = resolved.map { $0?.tool }
                for index in calls.indices where batchTools[index]?.requiresExclusiveTurn == true {
                    let call = calls[index]
                    let message = toolMessage(for: call, output: .error("Error: Call \(call.name) alone in a turn."), config: config, codemodePaging: codemodePaging)
                    outputs[index] = message
                    emit(.toolFinished(message))
                }

                func appendPhase(_ range: Range<Int>) {
                    guard !range.isEmpty else { return }
                    guard range.contains(where: { outputs[$0] == nil && batchTools[$0] is any ToolBatchWideRead }),
                          range.contains(where: { outputs[$0] == nil && batchTools[$0]?.isMutating == true }) else {
                        phases.append(range)
                        return
                    }
                    // Include adjacent searches in one phase. In read-only batches
                    // there is no split, and ordinary file calls still use keyed lanes.
                    var start = range.lowerBound
                    var wideRead = false
                    for index in range where outputs[index] == nil {
                        let next = batchTools[index] is any ToolBatchWideRead
                        if next != wideRead {
                            if start < index { phases.append(start..<index) }
                            start = index
                            wideRead = next
                        }
                    }
                    phases.append(start..<range.upperBound)
                }

                // Resolve keys after earlier phases finish: a command can create
                // or change a symlink.
                var start = 0
                for index in calls.indices where outputs[index] == nil && (batchTools[index] as? any ToolBatchBarrier)?.needsBarrier == true {
                    appendPhase(start..<index)
                    start = index + 1
                    phases.append(index..<start)
                }
                appendPhase(start..<calls.count)
            }

            typealias ScheduledCall = (index: Int, arguments: JSONValue?)
            enum LaneKey: Hashable { case shared(String), single(Int) }
            typealias Completion = (Int, ToolMessage, RunStats.ToolOutcome.Status, Duration?)
            let traceTools = config.recordTurnTimings
            let traceTool = config.traceTool
            let streamsToolOutput = config.streamsToolOutput
            if traceTools {
                toolOutcomes = calls.map { .init(status: .skipped, targetID: nil, argumentBytes: $0.arguments.utf8.count) }
            }
            for phase in phases {
                var byKey: [LaneKey: [ScheduledCall]] = [:]
                for index in phase where outputs[index] == nil {
                    let call = dispatched[index]
                    // Reuse parsed arguments in dispatch. A single-call phase only
                    // needs a key when collecting benchmark traces.
                    var arguments: JSONValue?
                    var target: String?
                    if (phase.count > 1 || traceTools), let tool = resolved[index]?.tool,
                       let decoded = try? call.parsedArguments() {
                        arguments = decoded
                        target = tool.mutationKey(arguments: decoded)
                    }
                    byKey[target.map(LaneKey.shared) ?? .single(index), default: []].append((index, arguments))
                    if traceTools {
                        if let target {
                            let id = traceTargetIDs[target, default: traceTargetIDs.count + 1]
                            traceTargetIDs[target] = id
                            toolOutcomes?[index].targetID = id
                        }
                        if let arguments, let size = toolOutcomes?[index].argumentBytes, size <= ToolTrace.byteLimit {
                            toolOutcomes?[index].invocationID = toolTrace?.invocation(call.name, arguments)
                        }
                    }
                }
                let parallelLanes = byKey.count
                var skip: String?
                if phase.count == 1, let index = phase.first,
                   resolved[index]?.tool is any GuardedCheckTool,
                   let args = try? dispatched[index].parsedArguments(), let guardValue = args["after_success"] {
                    if guardValue.boolValue == nil {
                        skip = "after_success must be a boolean"
                    } else if guardValue.boolValue == true {
                        if index == 0 { skip = "no preceding tool in this response" }
                        else if outputs[..<index].contains(where: { $0?.isError != false }) {
                            skip = "a preceding tool failed or was denied"
                        }
                    }
                }
                let skipReason = skip
                @Sendable func runCall(_ scheduled: ScheduledCall) async -> Completion {
                    let (index, arguments) = scheduled
                    let call = calls[index]
                    let result: (ToolOutput, RunStats.ToolOutcome.Status)
                    let duration: Duration?
                    if let skipReason {
                        duration = nil
                        result = (.error("Check not executed: \(skipReason)."), .skipped)
                    } else if Task.isCancelled || shouldStop() {
                        result = (.error("Error: the run was stopped; the call was not executed."), .skipped)
                        duration = nil
                    } else {
                        emit(.toolStarted(call))
                        traceTool?(index, call.name)
                        let started = traceTools ? clock.now : nil
                        result = await perform(dispatched[index], tool: resolved[index]?.tool, arguments: arguments, tools: tools, gate: config.toolGate, trimsContext: config.contextTrim != nil,
                                               parallelLanes: parallelLanes, streamsToolOutput: streamsToolOutput,
                                               emit: emit)
                        duration = started.map { clock.now - $0 }
                        traceTool?(index, nil)
                    }
                    let message = toolMessage(for: call, output: result.0, config: config, codemodePaging: codemodePaging,
                                              runBy: dispatched[index].name)
                    // Persist each result before starting the next mutation on this key.
                    emit(.toolFinished(message))
                    return (index, message, result.1, duration)
                }

                func record(_ result: Completion) {
                    let (index, message, status, duration) = result
                    outputs[index] = message
                    if toolOutcomes != nil {
                        toolOutcomes?[index].status = status
                        toolOutcomes?[index].duration = duration
                        toolOutcomes?[index].contextBytes = duration == nil ? nil : message.content.utf8.count
                    }
                }

                if parallelLanes == 1, let lane = byKey.values.first {
                    // One lane has nothing to run concurrently.
                    for scheduled in lane { record(await runCall(scheduled)) }
                } else if parallelLanes > 1 {
                    await withTaskGroup(of: [Completion].self) { group in
                        for lane in byKey.values {
                            group.addTask {
                                var results: [Completion] = []
                                for scheduled in lane { results.append(await runCall(scheduled)) }
                                return results
                            }
                        }
                        for await results in group {
                            for result in results { record(result) }
                        }
                    }
                }
            }

            for (index, call) in calls.enumerated() {
                let message = outputs[index] ?? ToolMessage(
                    callID: call.id, name: call.name,
                    content: "Error: \(call.name) did not finish because the run stopped.", isError: true
                )
                if let outcome = toolOutcomes?[index], outcome.status == .ok || outcome.status == .error {
                    toolOutcomes?[index].resultID = toolTrace?.result(message)
                }
                produced.append(.tool(message))
                conversation.append(.tool(message))
            }

            if !calls.isEmpty {
                stats.toolDuration += clock.now - toolStart
                config.tracePhase?(.settling)
            }
            if Task.isCancelled || shouldStop() {
                failure = .cancelled
                break
            }
            // Context joins after a tool batch, where the run goes on anyway; after a final answer it waits for the run to
            // end (`AgentThread`), so it never asks for another turn.
            if !calls.isEmpty, let context {
                for text in context() {
                    let message = Message.user(text)
                    conversation.append(message)
                    produced.append(message)
                    emit(.contextMessage(message))
                }
            }
            let steered = drainSteering()
            if turn.toolCalls.isEmpty {
                if steered { continue }
                completed = true
                break
            }

            if stats.turns < config.maxTurns,
               let policy = config.compaction,
               stats.contextTokens > policy.thresholdTokens,
               // Bound failed summaries too; overflow recovery above has its own limit.
               stats.compactionAttempts < Compactor.maxAutomaticAttempts,
               conversation.count > policy.keepRecentMessages + 1 {
                // Announce before summarizing: the request takes time and a host
                // should show that it is compacting, not freeze.
                config.tracePhase?(.compaction)
                emit(.compactionStarted)
                stats.compactionAttempts += 1
                let summary = try? await Compactor.summarize(
                    conversation, provider: provider, config: config, policy: policy
                )
                config.tracePhase?(.settling)
                guard !Task.isCancelled, !shouldStop() else {
                    emit(.compactionFinished(tokensAfter: stats.contextTokens, context: nil))
                    failure = .cancelled
                    break
                }
                // A failed or expanding summary must not replace the full history.
                var checkpoint: [Message]?
                if let summarized = summary,
                   let reduced = Compactor.reducedTokenEstimate(summarized.messages, comparedTo: conversation) {
                    conversation = summarized.messages
                    runProvider = scopedProvider?.forAppendOnlyRun() ?? provider
                    stats.contextTokens = reduced
                    stats.compactions += 1
                    config.contextTrim?.reset()
                    checkpoint = conversation
                }
                emit(.compactionFinished(tokensAfter: stats.contextTokens, context: checkpoint))
            }
        }

        if failure == nil, !completed, stats.turns >= config.maxTurns {
            failure = .turnLimit
        }
        return finish()
    }

    static func isTransient(_ failure: RunFailure?) -> Bool {
        switch failure {
        case .transport, .rateLimited:
            return true
        case .server(let status, _):
            return status >= 500
        default:
            return false
        }
    }

    private static func perform(
        _ call: ToolCall,
        tool: (any Tool)?,
        arguments: JSONValue?,
        tools: [any Tool],
        gate: ToolGate? = nil,
        trimsContext: Bool = false,
        parallelLanes: Int,
        streamsToolOutput: Bool,
        emit: @escaping @Sendable (AgentEvent) -> Void
    ) async -> (ToolOutput, RunStats.ToolOutcome.Status) {
        guard let tool else {
            let available = tools.map(\.name).joined(separator: ", ")
            return (.error("Error: no tool named \(call.name). Available tools: \(available)"), .unknownTool)
        }
        // Each chunk carries the id of the call that produced it, so a host can
        // attribute output while several calls run at once.
        var context = streamsToolOutput ? ToolContext { chunk in
            emit(.toolOutput(callID: call.id, chunk: chunk))
        } : .silent
        context.parallelLanes = parallelLanes
        context.gate = gate
        context.callID = call.id
        do {
            var arguments = try arguments ?? call.parsedArguments()
            if trimsContext, let path = ContextTrim.placeholder(in: arguments) {
                return (.error(ContextTrim.refusal(tool: call.name, path: path)), .error)
            }
            if let gate {
                switch await gate.decide(call, arguments) {
                case .allow(let replaced): if let replaced { arguments = replaced }
                case .deny(let reason): return (.error(reason), .error)
                }
            }
            var output: ToolOutput
            var status: RunStats.ToolOutcome.Status
            do {
                output = try await tool.call(arguments: arguments, context: context)
                status = output.isError ? .error : .ok
            } catch {
                guard let review = gate?.review else { throw error }
                // What the model would read of the failure is what the host reviews.
                output = .error("Error: \(error)")
                status = error is CancellationError ? .cancelled : .error
                if let replaced = await review(call, arguments, output) { output = replaced }
                return (output, status)
            }
            if let review = gate?.review, let replaced = await review(call, arguments, output) { output = replaced }
            return (output, status)
        } catch {
            let status: RunStats.ToolOutcome.Status
            if case .invalidArguments? = error as? ToolError { status = .invalidArguments }
            else if error is CancellationError { status = .cancelled }
            else { status = .error }
            return (.error("Error: \(error)"), status)
        }
    }

    // Keep only a bounded table for diagnostics. The IDs never leave this run
    // except in telemetry; identical inputs or outputs are not a cache hit.
    private struct ToolTrace {
        static let byteLimit = 8 * 1024
        private static let entryLimit = 256

        private enum Key: Hashable {
            case invocation(String, Data)
            case result(Bool, Data)
        }
        private var ids: [Key: Int] = [:]
        private let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }()

        mutating func invocation(_ name: String, _ arguments: JSONValue) -> Int? {
            guard let bytes = try? encoder.encode(arguments), bytes.count <= Self.byteLimit else { return nil }
            return id(for: .invocation(name, bytes))
        }

        mutating func result(_ message: ToolMessage) -> Int? {
            guard message.content.utf8.count <= Self.byteLimit else { return nil }
            return id(for: .result(message.isError, Data(message.content.utf8)))
        }

        private mutating func id(for key: Key) -> Int? {
            if let existing = ids[key] { return existing }
            guard ids.count < Self.entryLimit else { return nil }
            let id = ids.count + 1
            ids[key] = id
            return id
        }
    }

    private static func toolMessage(for call: ToolCall, output: ToolOutput, config: AgentConfig, codemodePaging: Bool,
                                    runBy tool: String? = nil) -> ToolMessage {
        let content = output.content
        let preview: String
        if (tool ?? call.name) == "shell", output.isError, codemodePaging, content.utf8.count <= config.outputLimitBytes,
           let store = config.outputStore, let compact = pagedUsage(content, store: store) {
            preview = compact
        } else {
            preview = truncate(content, store: config.outputStore, limit: config.outputLimitBytes, codemodePaging: codemodePaging)
        }
        return ToolMessage(
            callID: call.id,
            name: call.name,
            content: preview,
            isError: output.isError,
            images: output.images
        )
    }

    // Long option lists otherwise follow every subsequent model request. Keep
    // the diagnostic, synopsis and tail; never shorten if paging fails.
    static func pagedUsage(_ content: String, store: ToolOutputStore) -> String? {
        guard content.utf8.count > 4096, let usage = content.range(of: "\nusage: "),
              let end = content[usage.upperBound...].firstIndex(of: "\n") else { return nil }
        let rest = content[end...].split(separator: "\n", omittingEmptySubsequences: false)
        guard rest.count > 32, rest.filter({ $0.hasPrefix("    -") }).count >= 16 else { return nil }
        let boundary = rest.indices.first { i in
            let line = rest[i]
            return !line.isEmpty && !line.hasPrefix(" ") && !line.hasSuffix(" options")
        } ?? rest.count
        let tail = rest[min(boundary, rest.count - 8)].startIndex
        guard content[end..<tail].utf8.count > 4096, let id = store.write(content) else { return nil }
        let line = utf8LineCount(String(content[..<end])) + 1
        return String(content[..<end]) + "\n[option list excerpted; full output: codemode: return await tools.read_output({call_id: \"\(id)\", offset: \(line), limit: 40})]\n" + content[tail...]
    }

    static func truncate(
        _ content: String, store: ToolOutputStore?, limit: Int = maxToolOutputBytes, codemodePaging: Bool = false
    ) -> String {
        let bytes = content.utf8
        let byteCount = bytes.count
        guard byteCount > max(0, limit) else { return content }
        var end = bytes.index(bytes.startIndex, offsetBy: max(0, limit / 4))
        // Back up to a scalar boundary rather than splitting a UTF-8 sequence.
        while end > bytes.startIndex, bytes[end] & 0b1100_0000 == 0b1000_0000 {
            bytes.formIndex(before: &end)
        }
        let kept = String(decoding: bytes[..<end], as: UTF8.self)
        guard let store, let id = store.write(content) else {
            return kept + "\n\n[output truncated: \(byteCount) bytes total]"
        }
        let lines = utf8LineCount(content)
        let route = codemodePaging
            ? "codemode: return await tools.read_output({call_id: \"\(id)\", offset: 1, limit: 40})"
            : "read_output call_id=\(id) offset=<line> limit=<lines>; the first line is 1"
        return kept + "\n\n[output truncated: \(byteCount) bytes, \(lines) lines total. Read more with \(route).]"
    }
}
