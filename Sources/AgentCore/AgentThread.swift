import Foundation

/// A stop request the thread and its tools share, so aborting reaches a command
/// that is already running instead of waiting for it.
public final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    public var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

public struct ThreadSnapshot: Sendable {
    public var sessionID: String
    public var sessionFile: URL?
    public var model: String
    public var thinkingLevel: String?
    public var isStreaming: Bool
    public var isCompacting: Bool = false
    public var pendingMessageCount: Int = 0
    public var messages: [Message]
    public var usage: Usage
    public var contextTokens: Int
    public var stats: RunStats
}

public struct CompactOutcome: Sendable {
    public var summary: String
    public var tokensBefore: Int
    public var estimatedTokensAfter: Int
    /// Host messages posted while it summarized (`AgentThread.post`), which joined the conversation after the summary.
    public var context: [HostMessage] = []
}

/// What should happen to input that arrives while a run is in flight.
public enum ThreadStreamingBehavior: String, Sendable {
    /// Delivered to the running loop, after the tool batch it is on, before the next request.
    case steer
    /// Held back and run on its own, once the run in flight settles.
    case queue
}

/// A message the host adds to the conversation, as a pi extension's custom message: the thread shows it as `customType`
/// says (when `display`), and the model reads `content` as a user message when `context` is true. One the model doesn't
/// read is the thread's alone (a hook ran, a notice).
public struct HostMessage: Sendable, Equatable {
    public var customType: String
    public var content: String
    public var display: Bool
    public var details: JSONValue?
    public var context: Bool

    public init(customType: String, content: String, display: Bool = true, details: JSONValue? = nil, context: Bool = true) {
        self.customType = customType
        self.content = content
        self.display = display
        self.details = details
        self.context = context
    }
}

/// Asked before a run settles, with how it ended: messages to add, and whether the agent carries on with them instead
/// of stopping (a goal not yet met, a hook that sends the agent back). Only a completed run carries on.
public struct SettleGate: Sendable {
    public enum Outcome: String, Sendable { case completed, aborted, failed }
    public struct Decision: Sendable, Equatable {
        public var messages: [HostMessage]
        public var continues: Bool
        public init(messages: [HostMessage] = [], continues: Bool = false) {
            self.messages = messages
            self.continues = continues
        }
    }

    public var decide: @Sendable (Outcome) async -> Decision

    public init(decide: @escaping @Sendable (Outcome) async -> Decision) { self.decide = decide }
}

/// When a host message the model reads joins a run in flight (`AgentThread.post`). On an idle thread each joins at once,
/// or starts a run of its own with `triggerTurn`.
public enum HostMessageDelivery: String, Sendable {
    /// With the person's steering: after the run's next tool batch, or after its final answer, where the run takes another
    /// turn to read it (pi's `deliverAs: "steer"`).
    case steer
    /// Context, as another agent's report: after the run's next tool batch, or as the run ends, and it never asks for
    /// another model request (pi's `sendMessage` without a turn).
    case context
    /// After the run settles: in a run of its own with `triggerTurn`, else it joins the conversation then (pi's `followUp`).
    case followUp
}

/// What became of a host message (`AgentThread.post`).
public enum HostMessageDisposition: Sendable {
    /// The model doesn't read it: the caller shows it.
    case shown
    /// Added to the conversation of an idle thread, for the next run.
    case appended
    /// Waiting for the run in flight to take it, which emits `.hostMessage`.
    case queued
    /// It started a run of its own, whose events these are.
    case started(AsyncStream<ThreadEvent>)
}

public enum ThreadError: Error, Equatable {
    /// Compaction needs a still conversation; a run in flight owns the history.
    case busy
}

public enum ThreadEvent: Sendable {
    case runStarted
    case turnStarted
    /// A user message entered the conversation: the prompt that starts a run, a queued one, or a steer the loop took.
    case userMessage(Message)
    /// A host message entered the conversation, or is shown beside it (`HostMessage.context` false).
    case hostMessage(HostMessage)
    case textDelta(String)
    case reasoningDelta(String)
    case toolCallStarted(index: Int, id: String, name: String)
    case toolCallDelta(index: Int, fragment: String)
    case toolCallFinished(index: Int, call: ToolCall)
    case assistantMessage(AssistantTurn, Usage?)
    case toolStarted(ToolCall)
    /// Output a running tool published mid-call, in the order it was emitted.
    case toolOutput(callID: String, chunk: String)
    case toolFinished(ToolMessage)
    case compactionStarted
    /// What a compaction left of the model's context: its summary, and how many of the latest messages it kept after it.
    /// Sent just before `compactionFinished`, and only when the context was replaced.
    case compacted(summary: String, keptMessages: Int)
    case compactionFinished(tokensAfter: Int)
    /// The run reached a boundary before its next model request (`AgentEvent.boundary`).
    case boundary
    /// What is still waiting to be delivered, sent whenever either queue changes.
    case queueChanged(steering: [String], followUp: [String])
    case runFinished(RunResult)
    case settled(aborted: Bool)
    case failed(RunFailure)
    case sessionWriteFailed(String)
}

/// One conversation with its own model, history and session file. The RPC server
/// and any embedding app drive this; it never touches stdio itself.
public final class AgentThread: @unchecked Sendable {
    private let lock = NSLock()
    private var history: [Message] {
        didSet { cachedMessageCounts = nil }
    }
    private var cachedMessageCounts: MessageCounts?
    private var modelID: String
    private var thinking: String?
    private var runID: UUID?
    private var running: Bool { runID != nil }
    private var activeRun: Task<Void, Never>?
    private var compacting = false
    private var stopRequested = false
    private var autoCompaction = true
    /// Input for the run in flight, drained by its loop between tool batches.
    private var steeringQueue: [String] = []
    /// Prompts that get a run of their own after the current one settles.
    private var followUpQueue: [String] = []
    /// Host messages waiting for the run in flight (or a compaction) to reach a point where they can join: `steer` ones
    /// are taken with steering, `context` ones after a tool batch, and what is left when the run ends joins then, or
    /// starts a run of its own when one of them has `trigger`.
    private var hostQueue: [(message: HostMessage, trigger: Bool, delivery: HostMessageDelivery)] = []
    /// Context the loop has taken (`takeContext`) and not yet reported, in order.
    private var contextTaken: [HostMessage] = []
    /// What the loop's next user messages are, in the order `takeSteering` handed them over: a host message, or nil for
    /// typed steering. The loop emits them in that order, so each is relabelled as it passes.
    private var relabel: [HostMessage?] = []
    private var settleGate: SettleGate?
    private var contextTrim: ContextTrim?
    private var imageDescriber: ImageDescriber?
    private var trimGeneration = 0
    private var contextWindow = 1_000_000
    private var compactionPolicy: CompactionPolicy?
    /// Tools kept from the model for now (`setHiddenTools`): registered, but not offered.
    private var hiddenTools: Set<String> = []
    /// The live stream of the run in flight, so input from another task can report
    /// a queue change to whoever is watching it.
    private var sink: AsyncStream<ThreadEvent>.Continuation?
    private var usage = Usage()
    private var contextTokens = 0
    private var lastStats = RunStats()

    private let provider: any ChatProvider
    // The cached stream sees only unchanged envelopes and append-only history.
    private var appendOnlyProvider: (any ChatProvider)?
    private var tools: [any Tool]
    private var systemPrompt: String
    private var toolGate: ToolGate?
    private var beforeRequest: (@Sendable ([Message]) async -> Void)?
    private var beforeRun: (@Sendable () async -> Void)?
    private let maxTurns: Int
    private let compaction: CompactionPolicy?
    private let outputStore: ToolOutputStore?
    private let session: SessionStore?
    private let sessionID: String
    public let stopFlag: StopFlag

    public init(
        sessionID: String,
        session: SessionStore? = nil,
        messages: [Message] = [],
        model: String,
        thinkingLevel: String? = nil,
        provider: any ChatProvider,
        tools: [any Tool],
        systemPrompt: String = AgentLoop.defaultSystemPrompt,
        maxTurns: Int = 25,
        compaction: CompactionPolicy? = nil,
        outputStore: ToolOutputStore? = nil,
        stopFlag: StopFlag = StopFlag()
    ) {
        self.sessionID = sessionID
        self.session = session
        self.history = session?.initial.context ?? messages
        self.modelID = model
        self.thinking = thinkingLevel
        self.provider = provider
        self.tools = tools
        self.systemPrompt = systemPrompt
        self.maxTurns = maxTurns
        self.compaction = compaction
        self.outputStore = outputStore
        self.stopFlag = stopFlag
    }

    /// Tools registered after the thread started apply to the next run, which is
    /// how a host adds its own tools over the wire.
    public func addTools(_ extra: [any Tool], replacing replacement: (any Tool)? = nil) {
        lock.lock()
        if let replacement, let i = tools.firstIndex(where: { $0.name == replacement.name }) {
            tools[i] = replacement
        }
        tools.append(contentsOf: extra)
        appendOnlyProvider = nil
        lock.unlock()
    }

    /// The system prompt of the runs that start after this.
    public func setSystemPrompt(_ prompt: String) {
        lock.lock()
        systemPrompt = prompt
        appendOnlyProvider = nil
        lock.unlock()
    }

    /// What is asked before each tool call of the runs that start after this; nil asks nothing.
    public func setToolGate(_ gate: ToolGate?) {
        lock.lock()
        if toolGate?.allowsScriptShell != gate?.allowsScriptShell { appendOnlyProvider = nil }
        toolGate = gate
        lock.unlock()
    }

    /// Tools the model is not offered from the next run on, though they stay registered: a host shows a tool only while
    /// it applies (a goal's tools while a goal runs).
    public func setHiddenTools(_ names: Set<String>) {
        lock.withLock {
            hiddenTools = names
            appendOnlyProvider = nil
        }
    }

    /// Keeps old tool output out of what the model is sent from the next run on (`ContextTrim`); nil sends it whole.
    public func setContextTrim(_ trim: ContextTrim?) {
        lock.withLock {
            contextTrim = trim
            appendOnlyProvider = nil
        }
    }

    /// Who describes pictures for the model from the next run on, when it can't view them; nil sends them as they are.
    public func setImageDescriber(_ describer: ImageDescriber?) {
        lock.withLock {
            imageDescriber = describer
            appendOnlyProvider = nil
        }
    }

    /// The model's context window, for trimming and compaction, and when to compact (nil keeps the launch's).
    public func setContext(window: Int, compaction: CompactionPolicy?) {
        lock.withLock {
            contextWindow = window
            if let compaction { compactionPolicy = compaction }
        }
    }

    /// What is asked before each run settles; nil settles every run as it ends.
    public func setSettleGate(_ gate: SettleGate?) {
        lock.withLock { settleGate = gate }
    }

    /// Adds a host message, the one way a host puts its own words in the conversation: shown only (the model doesn't read
    /// it), added for the next run on an idle thread, or, when `triggerTurn` and the thread is idle, the start of a run.
    /// While a run is in flight it waits to join as `deliverAs` says and arrives as `.hostMessage` on that run's stream;
    /// during a compaction it joins after the summary (`CompactOutcome.context`).
    public func post(_ message: HostMessage, triggerTurn: Bool = false, deliverAs: HostMessageDelivery = .steer) -> HostMessageDisposition {
        guard message.context else { return .shown }
        lock.lock()
        if running || compacting {
            // Context never asks for a turn; what waits for a compaction joins after it and starts nothing.
            hostQueue.append((message, triggerTurn && deliverAs != .context && running, deliverAs))
            lock.unlock()
            return .queued
        }
        if triggerTurn {
            lock.unlock()
            return .started(start([Entry(message)]))
        }
        history.append(.user(message.content))
        lock.unlock()
        try? session?.record(.userMessage(.user(message.content)))
        return .appended
    }

    /// Awaited before each model request of the runs that start after this (`AgentConfig.beforeRequest`); nil holds nothing.
    public func setBeforeRequest(_ hook: (@Sendable ([Message]) async -> Void)?) {
        lock.withLock { beforeRequest = hook }
    }

    /// Awaited as each pass of a run starts, before it reads its tools, so tools added meanwhile (`addTools`) are in it.
    public func setBeforeRun(_ hook: (@Sendable () async -> Void)?) {
        lock.withLock { beforeRun = hook }
    }

    /// Whether input waits for the run in flight: steering, a follow-up, or a host message that will get a reply.
    public var hasPendingInput: Bool {
        lock.withLock { !steeringQueue.isEmpty || !followUpQueue.isEmpty || hostQueue.contains { $0.delivery == .steer || $0.trigger } }
    }

    public func currentTools() -> [any Tool] {
        lock.lock()
        defer { lock.unlock() }
        return tools
    }

    package struct MessageCounts: Sendable {
        package var user = 0
        package var assistant = 0
        package var toolResults = 0
    }

    public func snapshot() -> ThreadSnapshot {
        lock.withLock { snapshotLocked() }
    }

    /// RPC can poll the same history many times. Count only on demand, and
    /// take the counts and metadata from the same revision under the lock.
    package func snapshotWithMessageCounts() -> (ThreadSnapshot, MessageCounts) {
        lock.withLock {
            if let counts = cachedMessageCounts { return (snapshotLocked(), counts) }
            var counts = MessageCounts()
            for message in history {
                switch message {
                case .user, .userImages: counts.user += 1
                case .assistant: counts.assistant += 1
                case .tool: counts.toolResults += 1
                }
            }
            cachedMessageCounts = counts
            return (snapshotLocked(), counts)
        }
    }

    private func snapshotLocked() -> ThreadSnapshot {
        ThreadSnapshot(
            sessionID: sessionID,
            sessionFile: session?.url,
            model: modelID,
            thinkingLevel: thinking,
            isStreaming: running,
            isCompacting: compacting,
            pendingMessageCount: steeringQueue.count + followUpQueue.count,
            messages: history,
            usage: usage,
            contextTokens: contextTokens,
            stats: lastStats
        )
    }

    public func messages() -> [Message] {
        lock.lock()
        defer { lock.unlock() }
        return history
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public func setModel(_ id: String) {
        lock.lock()
        modelID = id
        appendOnlyProvider = nil
        lock.unlock()
    }

    public func setAutoCompaction(_ enabled: Bool) {
        lock.lock()
        autoCompaction = enabled
        lock.unlock()
    }

    public var autoCompactionEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return autoCompaction
    }

    public func setThinkingLevel(_ level: String?) {
        lock.lock()
        thinking = level
        appendOnlyProvider = nil
        lock.unlock()
    }

    public func abort() { abort(run: nil) }

    private func abort(run expected: UUID?) {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard expected == nil || runID == expected else { return nil }
            stopRequested = true
            stopFlag.stop()
            return activeRun
        }
        task?.cancel()
    }

    /// Adds input the run in flight should pick up between tool batches. Returns
    /// false when nothing is running, so the caller can send it as a prompt instead.
    public func steer(_ text: String) -> Bool {
        lock.lock()
        guard running else {
            lock.unlock()
            return false
        }
        steeringQueue.append(text)
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        sink?.yield(event)
        return true
    }

    /// Adds a prompt that runs after the current run settles. Returns false when
    /// the thread is idle and the caller should send it directly.
    public func enqueue(_ text: String) -> Bool {
        lock.lock()
        guard running else {
            lock.unlock()
            return false
        }
        followUpQueue.append(text)
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        sink?.yield(event)
        return true
    }

    /// Drops everything still waiting. Steering the loop has already taken cannot
    /// be recalled: it is part of the conversation from then on.
    public func clearQueue() {
        lock.lock()
        steeringQueue.removeAll()
        followUpQueue.removeAll()
        let sink = self.sink
        lock.unlock()
        sink?.yield(.queueChanged(steering: [], followUp: []))
    }

    public func queues() -> (steering: [String], followUp: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (steeringQueue, followUpQueue)
    }

    /// One message a run starts with: the person's, or a host message (shown, and in the conversation when the model
    /// reads it).
    struct Entry: Sendable {
        var message: Message?
        var host: HostMessage?
        init(_ message: Message) { self.message = message }
        init(_ host: HostMessage) {
            self.host = host
            self.message = host.context ? .user(host.content) : nil
        }
    }

    /// Runs one prompt to completion, emitting the conversation as it goes.
    /// Follow-ups queued while it runs get a run of their own inside the same
    /// stream, so `.settled` still arrives once, after the last of them.
    public func send(_ text: String, images: [ImageAttachment] = []) -> AsyncStream<ThreadEvent> {
        start([Entry(images.isEmpty ? .user(text) : .userImages(text: text, images: images))])
    }

    /// Whether the conversation can go on where it stands with no new message (`resume`).
    public enum Continuation: Sendable, Equatable {
        /// A run or a compaction is in flight.
        case busy
        /// The model's last turn asked for tools whose results were never recorded: one may have run, and won't be run again.
        case uncertainTool
        /// The model answered last: there is nothing to go on with.
        case complete
        /// The conversation ends with input the model hasn't answered (a message, or tool results). `records` counts it.
        case ready(records: Int)
    }

    public func continuation() -> Continuation {
        lock.withLock {
            if running || compacting { return .busy }
            guard let last = history.last else { return .complete }
            if case .assistant(let turn) = last { return turn.toolCalls.isEmpty ? .complete : .uncertainTool }
            return .ready(records: history.count)
        }
    }

    /// Goes on with the conversation where it stands, with no new message: a host's continuation of a turn that a failure, a
    /// stop or the process ending cut short, or that another harness held at a boundary and handed over (`continuation()`
    /// is `.ready`). Otherwise there is nothing to continue, and the stream says so with `.failed(.invalidInput)`.
    public func resume() -> AsyncStream<ThreadEvent> { start([]) }

    /// Whether `resume` has something to continue: the conversation ends with the user's message or a tool's result.
    public var canResume: Bool { lock.withLock { history.last?.isUserOrTool == true } }

    /// A run that starts with `first`, or that continues the conversation as it is when there is none.
    private func start(_ first: [Entry]) -> AsyncStream<ThreadEvent> {
        AsyncStream { continuation in
            lock.lock()
            if running || compacting {
                lock.unlock()
                continuation.yield(.failed(.invalidInput("the thread is busy")))
                continuation.finish()
                return
            }
            if first.isEmpty, history.last?.isUserOrTool != true {
                lock.unlock()
                continuation.yield(.failed(.invalidInput("nothing to continue: the conversation does not end with a message or a tool result")))
                continuation.finish()
                return
            }
            let id = UUID()
            runID = id
            stopRequested = false
            stopFlag.reset()
            history.append(contentsOf: first.compactMap(\.message))
            sink = continuation
            lock.unlock()

            Task {
                // One pass per prompt: the caller's (none when continuing), then whatever was queued while
                // a run was in flight, or what the host carries it on with.
                var prompt: [Entry]? = first
                while let current = prompt {
                    continuation.yield(.runStarted)
                    continuation.yield(.turnStarted)
                    for entry in current {
                        if let host = entry.host { continuation.yield(.hostMessage(host)) }
                        else if let message = entry.message { continuation.yield(.userMessage(message)) }
                        if let message = entry.message { self.save(.userMessage(message), to: continuation) }
                    }
                    var outcome = SettleGate.Outcome.completed
                    // What must be in place before this pass reads its tools (MCP servers still connecting).
                    if let prepare = lock.withLock({ beforeRun }) { await prepare() }

                    let (base, config, tools, scoped) = lock.withLock {
                        appendOnlyProvider = (provider as? any RunScopedChatProvider)?
                            .forAppendOnlyRun(reusing: appendOnlyProvider)
                        var config = AgentConfig(
                            model: modelID, systemPrompt: systemPrompt, maxTurns: maxTurns,
                            contextWindow: contextWindow,
                            thinkingLevel: thinking, compaction: autoCompaction ? (compactionPolicy ?? compaction) : nil,
                            outputStore: outputStore
                        )
                        config.toolGate = toolGate
                        config.contextTrim = contextTrim
                        config.imageDescriber = imageDescriber
                        // A batch moved the boundary since the last run: its requests are no longer this one's prefix.
                        if let trim = contextTrim, trim.generation != trimGeneration {
                            trimGeneration = trim.generation
                            appendOnlyProvider = (provider as? any RunScopedChatProvider)?.forAppendOnlyRun(reusing: nil)
                        }
                        config.beforeRequest = beforeRequest
                        let offered = hiddenTools.isEmpty ? self.tools : self.tools.filter { !hiddenTools.contains($0.name) }
                        return (history, config, offered, appendOnlyProvider)
                    }
                    let run = AgentLoop.start(
                        messages: base,
                        provider: self.provider,
                        tools: tools,
                        config: config,
                        steering: { self.takeSteering() },
                        context: { self.takeContext() },
                        session: self.session,
                        shouldStop: { self.isStopped },
                        initialRunProvider: scoped
                    )
                    let alreadyStopped = lock.withLock {
                        activeRun = run.task
                        return stopRequested
                    }
                    if alreadyStopped { run.task.cancel() }

                    for await event in run.events {
                        switch event {
                        case .textDelta(let delta):
                            continuation.yield(.textDelta(delta))
                        case .reasoningDelta(let delta):
                            continuation.yield(.reasoningDelta(delta))
                        case .assistantToolCallStarted(let index, let id, let name):
                            continuation.yield(.toolCallStarted(index: index, id: id, name: name))
                        case .assistantToolCallDelta(let index, let fragment):
                            continuation.yield(.toolCallDelta(index: index, fragment: fragment))
                        case .assistantToolCallFinished(let index, let call):
                            continuation.yield(.toolCallFinished(index: index, call: call))
                        case .turn(let turn, let turnUsage):
                            self.record([.assistant(turn)], usage: turnUsage)
                            continuation.yield(.assistantMessage(turn, turnUsage))
                        case .toolStarted(let call):
                            continuation.yield(.toolStarted(call))
                        case .toolOutput(let callID, let chunk):
                            continuation.yield(.toolOutput(callID: callID, chunk: chunk))
                        case .userMessage(let message):
                            self.record([message], usage: nil)
                            let host = lock.withLock { relabel.isEmpty ? nil : relabel.removeFirst() }
                            continuation.yield(host.map(ThreadEvent.hostMessage) ?? .userMessage(message))
                        case .contextMessage(let message):
                            self.record([message], usage: nil)
                            if let host = self.reportTaken() { continuation.yield(.hostMessage(host)) }
                        case .toolFinished(let message):
                            self.record([.tool(message)], usage: nil)
                            continuation.yield(.toolFinished(message))
                        case .compactionStarted:
                            continuation.yield(.compactionStarted)
                        case .compactionFinished(let tokensAfter, let context):
                            if let context {
                                self.replaceHistory(context)
                                self.setContextTokens(tokensAfter)
                                let (summary, kept) = Self.summary(of: context)
                                continuation.yield(.compacted(summary: summary, keptMessages: kept))
                            }
                            continuation.yield(.compactionFinished(tokensAfter: tokensAfter))
                        case .retry:
                            break
                        case .boundary:
                            continuation.yield(.boundary)
                        case .sessionWriteFailed(let message):
                            continuation.yield(.sessionWriteFailed(message))
                        case .finished(let runResult):
                            self.settle(runResult, base: base)
                            outcome = runResult.failure == nil ? .completed : runResult.failure == .cancelled ? .aborted : .failed
                            continuation.yield(.runFinished(runResult))
                            if let failure = runResult.failure {
                                continuation.yield(.failed(failure))
                            }
                        }
                    }
                    prompt = await self.advanceOrSettle(to: continuation, outcome: outcome)
                }
                continuation.finish()
            }
            continuation.onTermination = { reason in
                guard case .cancelled = reason else { return }
                // Keep consuming the cancelled loop so history is settled even when the caller leaves.
                self.abort(run: id)
            }
        }
    }

    /// One reply from the thread's model (or `model` on the same provider), outside the conversation and without tools:
    /// what a host asks for a title or a short summary. Thinking is off.
    /// `tools` are offered for the model to answer through (a title as a tool call is more reliable than prose); none run.
    public func complete(prompt: String, systemPrompt: String = "", model: String? = nil,
                         tools: [ToolDefinition] = []) async throws -> AssistantTurn {
        let current = lock.withLock { modelID }
        let request = ChatRequest(model: model ?? current, systemPrompt: systemPrompt, messages: [.user(prompt)], tools: tools)
        var completed: AssistantTurn?
        do {
            for try await event in provider.stream(request) {
                try Task.checkCancellation()
                if case .done(let turn, _) = event { completed = turn; break }
            }
        } catch {
            throw RunFailure(error) ?? .transport("the request failed")
        }
        guard let completed else { throw RunFailure.transport("the reply ended before it was complete") }
        if completed.finishReason != .toolCalls, let failure = RunFailure(finishReason: completed.finishReason) { throw failure }
        return completed
    }

    /// Replaces older model context with a summary, without dropping the transcript.
    public func compact(instructions: String?) async throws -> CompactOutcome {
        guard beginCompacting() else { throw ThreadError.busy }
        defer { endCompacting() }
        let state = snapshot()
        let current = state.messages
        let policy = CompactionPolicy(thresholdTokens: 0, keepRecentMessages: 4)
        let result = try await Compactor.summarize(
            current,
            provider: provider,
            config: AgentConfig(model: state.model, thinkingLevel: state.thinkingLevel),
            policy: policy,
            instructions: instructions
        )
        let after = Compactor.estimatedTokens(result.messages)
        if !result.summary.isEmpty { try session?.checkpoint(result.messages) }
        replaceHistory(result.messages)
        lock.withLock { contextTrim }?.reset()
        setContextTokens(after)
        return CompactOutcome(
            summary: result.summary.isEmpty
                ? "the conversation was left as it was (\(current.count) messages)"
                : result.summary,
            tokensBefore: state.contextTokens,
            estimatedTokensAfter: after,
            context: flushContext()
        )
    }

    /// The summary a compacted context starts with and how many messages follow it.
    package static func summary(of context: [Message]) -> (summary: String, kept: Int) {
        guard case .user(let first) = context.first, first.hasPrefix(Compactor.summaryPrefix) else { return ("", context.count) }
        return (String(first.dropFirst(Compactor.summaryPrefix.count)), context.count - 1)
    }

    private func beginCompacting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !running, !compacting else { return false }
        compacting = true
        return true
    }

    private func endCompacting() {
        lock.lock()
        compacting = false
        lock.unlock()
    }

    /// Host messages that waited for a compaction join the conversation after it.
    private func flushContext() -> [HostMessage] {
        lock.withLock {
            let waiting = hostQueue.map(\.message)
            hostQueue.removeAll()
            for host in waiting {
                let message = Message.user(host.content)
                history.append(message)
                try? session?.record(.contextMessage(message))
            }
            return waiting
        }
    }

    /// Hands the loop the context waiting for it, after a tool batch.
    private func takeContext() -> [String] {
        lock.withLock {
            guard !stopRequested, hostQueue.contains(where: { $0.delivery == .context }) else { return [] }
            let taken = hostQueue.filter { $0.delivery == .context }.map(\.message)
            hostQueue.removeAll { $0.delivery == .context }
            contextTaken.append(contentsOf: taken)
            return taken.map(\.content)
        }
    }

    /// The labels of the next context the loop has appended.
    private func reportTaken() -> HostMessage? {
        lock.withLock { contextTaken.isEmpty ? nil : contextTaken.removeFirst() }
    }

    private func setContextTokens(_ tokens: Int) {
        lock.lock()
        contextTokens = tokens
        lock.unlock()
    }

    private func replaceHistory(_ messages: [Message]) {
        lock.lock()
        history = messages
        appendOnlyProvider = nil
        contextTokens = 0
        lock.unlock()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private func record(_ messages: [Message], usage turnUsage: Usage?) {
        lock.lock()
        history.append(contentsOf: messages)
        if let turnUsage {
            self.usage.inputTokens += turnUsage.inputTokens
            self.usage.outputTokens += turnUsage.outputTokens
            self.usage.cacheHitTokens += turnUsage.cacheHitTokens
            contextTokens = turnUsage.inputTokens
        }
        lock.unlock()
    }

    private func settle(_ result: RunResult, base: [Message]) {
        var finalHistory = result.conversation.isEmpty ? base + result.newMessages : result.conversation
        if let turn = SessionStore.abortedTurn(result) { SessionStore.markAborted(turn, in: &finalHistory) }
        lock.withLock {
            history = finalHistory
            if result.failure != nil { appendOnlyProvider = nil }
            lastStats = result.stats
        }
    }

    /// Hands the loop the input typed while it works, and the host's messages for it, emptying both queues. Called
    /// from the loop's own task between tool batches, so it never waits on the stream's reader.
    private func takeSteering() -> [String] {
        lock.lock()
        let steered = hostQueue.contains { $0.delivery == .steer }
        guard !stopRequested, !steeringQueue.isEmpty || steered else {
            lock.unlock()
            return []
        }
        let hosts = hostQueue.filter { $0.delivery == .steer }.map(\.message)
        let taken = hosts.map(\.content) + steeringQueue
        relabel += hosts.map(Optional.some) + steeringQueue.map { _ in nil }
        hostQueue.removeAll { $0.delivery == .steer }
        let typed = !steeringQueue.isEmpty
        steeringQueue.removeAll()
        let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
        let sink = self.sink
        lock.unlock()
        if typed { sink?.yield(event) }
        return taken
    }

    /// Queue selection and going idle must share a lock. Otherwise an input
    /// can be accepted after the last queue check but before the run ends.
    /// Before going idle the host is asked whether the run settles (`SettleGate`), once per run; the queues are looked
    /// at again after it answers, since input may have arrived while it decided.
    private func advanceOrSettle(to continuation: AsyncStream<ThreadEvent>.Continuation,
                                 outcome: SettleGate.Outcome) async -> [Entry]? {
        var asked = false
        while true {
            switch nextStep(asking: !asked, to: continuation) {
            case .run(let entries):
                return entries
            case .settled:
                return nil
            case .ask(let gate):
                asked = true
                let decision = await gate.decide(stopRequestedNow ? .aborted : outcome)
                if let entries = carryOn(decision, outcome: outcome) { return entries }
                // Said, but the run stops: what the model reads waits in the conversation for the next run.
                for host in decision.messages {
                    continuation.yield(.hostMessage(host))
                    if host.context { save(.userMessage(.user(host.content)), to: continuation) }
                }
            }
        }
    }

    private enum Step { case run([Entry]), ask(SettleGate), settled }

    private func nextStep(asking: Bool, to continuation: AsyncStream<ThreadEvent>.Continuation) -> Step {
        lock.lock()
        activeRun = nil
        relabel.removeAll()
        // Host messages no tool batch took: they join ahead of whatever runs next, even after a stop, and start a run of
        // their own only when one asked for a turn.
        let hosts = hostQueue.map { Entry($0.message) }
        if !stopRequested, !followUpQueue.isEmpty || !steeringQueue.isEmpty {
            // A steer that arrived after the last turn can start a new run.
            let next = Message.user(followUpQueue.isEmpty ? steeringQueue.removeFirst() : followUpQueue.removeFirst())
            hostQueue.removeAll()
            let entries = hosts + [Entry(next)]
            history.append(contentsOf: entries.compactMap(\.message))
            let event = ThreadEvent.queueChanged(steering: steeringQueue, followUp: followUpQueue)
            lock.unlock()
            continuation.yield(event)
            return .run(entries)
        }
        if !stopRequested, hostQueue.contains(where: \.trigger) {
            hostQueue.removeAll()
            history.append(contentsOf: hosts.compactMap(\.message))
            lock.unlock()
            return .run(hosts)
        }
        if asking, let gate = settleGate {
            lock.unlock()
            return .ask(gate)
        }
        // Host messages no run took stay in the conversation for the next one.
        history.append(contentsOf: hosts.compactMap(\.message))
        hostQueue.removeAll()
        let aborted = stopRequested
        runID = nil
        sink = nil
        lock.unlock()
        for entry in hosts {
            if let host = entry.host { continuation.yield(.hostMessage(host)) }
            if let message = entry.message { save(.userMessage(message), to: continuation) }
        }
        continuation.yield(.settled(aborted: aborted))
        return .settled
    }

    /// The host's answer before settling: the entries the run carries on with, or nil when it stops (what the model
    /// reads of it is added to the conversation either way).
    private func carryOn(_ decision: SettleGate.Decision, outcome: SettleGate.Outcome) -> [Entry]? {
        let entries = decision.messages.map(Entry.init)
        return lock.withLock {
            history.append(contentsOf: entries.compactMap(\.message))
            guard decision.continues, outcome == .completed, !stopRequested, entries.contains(where: { $0.message != nil }) else { return nil }
            return entries
        }
    }

    private var stopRequestedNow: Bool { lock.withLock { stopRequested } }

    private func save(_ event: AgentEvent, to sink: AsyncStream<ThreadEvent>.Continuation) {
        do { try session?.record(event) }
        catch { sink.yield(.sessionWriteFailed(error.localizedDescription)) }
    }
}
