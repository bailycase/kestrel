import Foundation

public struct ToolDefinition: Sendable, Equatable {
    public var name: String
    public var description: String
    public var parameters: JSONValue
    package var acceptsRawScript = false

    public init(name: String, description: String, parameters: JSONValue) {
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

public struct ToolOutput: Sendable, Equatable {
    public var content: String
    public var isError: Bool
    /// Pictures the tool returns beside its text, such as a screenshot.
    public var images: [ImageAttachment]

    public init(content: String, isError: Bool = false, images: [ImageAttachment] = []) {
        self.content = content
        self.isError = isError
        self.images = images
    }

    public static func text(_ content: String) -> ToolOutput { ToolOutput(content: content) }
    public static func error(_ message: String) -> ToolOutput { ToolOutput(content: message, isError: true) }
}

public enum ToolError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidArguments(String)
    case failed(String)

    public var description: String {
        switch self {
        case .invalidArguments(let message): "invalid arguments: \(message)"
        case .failed(let message): message
        }
    }
}

/// Handed to a tool with each call. `emitOutput` publishes a chunk of output
/// while the tool runs, so a host can show progress instead of waiting for the
/// final result. Tools that have nothing to say mid-call can ignore it.
public struct ToolContext: Sendable {
    public var emitOutput: @Sendable (String) -> Void {
        get { outputSink ?? { _ in } }
        set { outputSink = newValue }
    }
    package private(set) var outputSink: (@Sendable (String) -> Void)?
    // Number of independent lanes that may be running alongside this call, including its own.
    package var parallelLanes = 1
    /// The host's say over calls this one makes on the model's behalf (a Codemode script's own tool calls).
    public var gate: ToolGate?
    /// The id of the model's tool call this is, when the loop runs it: a host ties what the call does to its row, and a
    /// Codemode script's nested calls are asked about as `<callID>.<n>`.
    public var callID: String?

    public init(emitOutput: @escaping @Sendable (String) -> Void) {
        self.outputSink = emitOutput
    }

    private init() {}

    /// Drops anything a tool publishes, for callers that only want the result.
    public static var silent: ToolContext { ToolContext() }
}

/// A capability the model can call. Implementations validate their own
/// arguments; anything they throw comes back to the model as an error result.
/// Asked before a tool call runs, with its parsed arguments: the call goes ahead, perhaps with other arguments, or the
/// model reads why it did not. This is how a host applies its own permission rules.
public struct ToolGate: Sendable {
    public enum Decision: Sendable, Equatable {
        case allow(replacing: JSONValue? = nil)
        case deny(String)
    }

    /// A multiplexed gate can process a run of reads in a mixed script like a read-only batch.
    /// Custom and composed gates keep their existing ordering unless explicitly opted in.
    package var supportsReadPhases = false
    package var allowsScriptShell = false
    public var decide: @Sendable (ToolCall, JSONValue) async -> Decision
    /// Asked after a call ran, with what it returned: nil keeps the output, another replaces what the model reads.
    /// This is how a host adds its own feedback to a result (a hook after a tool).
    public var review: (@Sendable (ToolCall, JSONValue, ToolOutput) async -> ToolOutput?)?

    public init(decide: @escaping @Sendable (ToolCall, JSONValue) async -> Decision,
                review: (@Sendable (ToolCall, JSONValue, ToolOutput) async -> ToolOutput?)? = nil) {
        self.decide = decide
        self.review = review
    }

    /// `first` is asked before `second`, with the arguments it allowed; a call either denies never runs. What a call
    /// returned is reviewed by `second`, else by `first`. Nil when both are.
    public static func chain(_ first: ToolGate?, _ second: ToolGate?) -> ToolGate? {
        guard let first else { return second }
        guard let second else { return first }
        return ToolGate(decide: { call, arguments in
            var current = arguments
            var replaced = false
            for gate in [first, second] {
                switch await gate.decide(call, current) {
                case .deny(let reason): return .deny(reason)
                case .allow(let replacement): if let replacement { current = replacement; replaced = true }
                }
            }
            return .allow(replacing: replaced ? current : nil)
        }, review: second.review ?? first.review)
    }

    /// Runs `body` as the gate says: asked first, then reviewed. A denied call never runs.
    public func run(_ call: ToolCall, arguments: JSONValue, _ body: (JSONValue) async throws -> ToolOutput) async -> (ToolOutput, ran: Bool) {
        var arguments = arguments
        switch await decide(call, arguments) {
        case .allow(let replaced): if let replaced { arguments = replaced }
        case .deny(let reason): return (.error(reason), false)
        }
        var output: ToolOutput
        do { output = try await body(arguments) } catch { output = .error("Error: \(error)") }
        if let review, let replaced = await review(call, arguments, output) { output = replaced }
        return (output, true)
    }
}

public protocol Tool: Sendable {
    var name: String { get }
    var description: String { get }
    var parameters: JSONValue { get }
    /// False for read-only tools, which codemode can run in parallel.
    var isMutating: Bool { get }
    /// A tool that manages its own batch must not race other tools in the same turn.
    var requiresExclusiveTurn: Bool { get }
    /// Identifies what this call needs to read or mutate in order. Calls with
    /// the same key run in request order; different keys can run concurrently.
    /// nil means the call does not need a shared lane.
    func mutationKey(arguments: JSONValue) -> String?
    func call(arguments: JSONValue) async throws -> ToolOutput
    /// The same call, with a context that can publish output as it arrives.
    /// Tools that only produce a final result inherit the forwarding default.
    func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput
    /// A call by another harness's name for a job this tool does (pi's `bash` for `shell`), in this tool's own terms: the
    /// tool that runs it and the arguments it takes. Asked only for a name no tool has, and never offered to the model: a
    /// conversation that moved here from another harness copies that harness's names from its history.
    func alias(_ name: String, arguments: JSONValue) -> ToolAlias?
}

/// What a call by another harness's name runs (`Tool.alias`).
public struct ToolAlias: Sendable {
    public var tool: any Tool
    public var arguments: JSONValue

    public init(tool: any Tool, arguments: JSONValue) {
        self.tool = tool
        self.arguments = arguments
    }
}

public enum ToolAliases {
    /// The tool that runs `call`, and the call in that tool's terms: the tool of its name, else one that takes the name
    /// as another harness's (`Tool.alias`), with the same id. Nil when none does, or the arguments aren't JSON.
    public static func resolve(_ call: ToolCall, in tools: [any Tool]) -> (tool: any Tool, call: ToolCall)? {
        if let tool = tools.first(where: { $0.name == call.name }) { return (tool, call) }
        guard let arguments = try? call.parsedArguments() else { return nil }
        for tool in tools {
            guard let alias = tool.alias(call.name, arguments: arguments) else { continue }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(alias.arguments) else { return nil }
            return (alias.tool, ToolCall(id: call.id, name: alias.tool.name, arguments: String(decoding: data, as: UTF8.self)))
        }
        return nil
    }

    /// `value` as one shell word.
    public static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// A command may read or change arbitrary files. Finish earlier calls before
// running it, and finish the command before starting later calls in its batch.
package protocol ToolBatchBarrier: Tool {
    var needsBarrier: Bool { get }
}
extension ToolBatchBarrier {
    package var needsBarrier: Bool { true }
}

// Reads a set of paths, so it can't share a single file's lane. These reads
// can overlap each other, but not mutations in the same batch phase.
package protocol ToolBatchWideRead: Tool {}

/// Opt-in only: a guarded check must own its phase so earlier results are final.
package protocol GuardedCheckTool: ToolBatchBarrier {}

package protocol ScriptInputTool: Tool {}

/// Augment only the run-local copy, after hidden tools have been removed.
package protocol GatedScriptTool: Tool {
    func includingShell(_ shell: any Tool) -> any Tool
}

extension Tool {
    public var definition: ToolDefinition {
        var definition = ToolDefinition(name: name, description: description, parameters: parameters)
        definition.acceptsRawScript = self is any ScriptInputTool
        return definition
    }

    public var isMutating: Bool { true }
    public var requiresExclusiveTurn: Bool { false }

    public func mutationKey(arguments: JSONValue) -> String? { nil }

    public func alias(_ name: String, arguments: JSONValue) -> ToolAlias? { nil }

    public func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        try await call(arguments: arguments)
    }
}
