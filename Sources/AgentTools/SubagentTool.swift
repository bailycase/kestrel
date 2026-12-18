import Foundation
import AgentCore

/// Delegates a self-contained task to a nested run with its own history and the
/// same tools. The child's messages never enter the parent's conversation: only
/// its final answer comes back, as this call's output. Text it writes is
/// published while it works, so a host shows progress like any other tool.
public struct SubagentTool: Tool {
    public let name = "subagent"

    public var description: String {
        "Give a self-contained task to another agent and get its final answer. "
            + "It starts with no memory of this conversation, so state everything it needs: "
            + "files, constraints, and what done looks like. It has the same tools."
    }

    public let parameters: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "prompt": .object([
                "type": .string("string"),
                "description": .string("The complete task, written as if to a colleague who has not seen this conversation."),
            ]),
            "max_turns": .object([
                "type": .string("integer"),
                "description": .string("Stop the child after this many model turns (default 12, at most 30)."),
            ]),
        ]),
        "required": .array([.string("prompt")]),
    ])

    /// A subagent edits files through its own tools, so it counts as mutating.
    public var isMutating: Bool { true }

    private let provider: any ChatProvider
    private let model: String
    private let systemPrompt: String
    private let tools: [any Tool]
    private let maxTurns: Int

    public init(
        provider: any ChatProvider,
        model: String,
        systemPrompt: String = AgentLoop.defaultSystemPrompt,
        tools: [any Tool],
        maxTurns: Int = 12
    ) {
        self.provider = provider
        self.model = model
        self.systemPrompt = systemPrompt
        self.tools = tools
        self.maxTurns = maxTurns
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        try await call(arguments: arguments, context: .silent)
    }

    public func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard let prompt = arguments["prompt"]?.stringValue,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ToolError.invalidArguments("prompt is required")
        }
        let requested = arguments["max_turns"]?.intValue ?? maxTurns
        let config = AgentConfig(
            model: model,
            systemPrompt: systemPrompt,
            maxTurns: min(max(requested, 1), 30)
        )

        var result: RunResult?
        var streamed = ""
        for await event in AgentLoop.run(
            messages: [.user(prompt)],
            provider: provider,
            tools: tools,
            config: config
        ) {
            switch event {
            case .textDelta(let delta):
                streamed += delta
                context.emitOutput(delta)
            case .finished(let runResult):
                result = runResult
            default:
                break
            }
        }

        guard let result else {
            throw ToolError.failed("the subagent produced no result")
        }
        if let failure = result.failure {
            return .error("Error: the subagent stopped: \(failure.message)")
        }
        let answer = result.text.isEmpty ? streamed : result.text
        let stats = result.stats
        let summary = "\(stats.turns) turns, \(stats.toolCalls) tool calls, "
            + "\(stats.inputTokens) in / \(stats.outputTokens) out"
        return .text(answer + "\n\n[subagent: \(summary)]")
    }
}
