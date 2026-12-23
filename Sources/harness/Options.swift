import Foundation
import AgentCore

struct OptionsError: Error, CustomStringConvertible {
    let description: String
}

struct Options {
    var model = ProcessInfo.processInfo.environment["HARNESS_MODEL"] ?? "deepseek-flash"
    var baseURL = URL(string: "https://api.deepseek.com")!
    var providerID: String?
    var apiKey = ""
    var useChatGPT = false
    var useAnthropicHelper = false
    var speed: String?
    var maxTurns = 25
    var thinking: String?
    var contextWindow = 1_000_000
    var skillsDirectory: URL?
    var resume = false
    var tui = false
    var saveSession = true
    var prompt: String?

    static let usage = """
    Kestrel - a native Swift coding agent

    Usage:
      kestrel "question or task"     run once and print the answer
      kestrel --continue "next"      continue the last session in this directory
      kestrel --tui                  start an interactive terminal chat
      echo "task" | kestrel          read the prompt from stdin
      kestrel auth status            list configured accounts without showing keys
      kestrel login|logout <id>      manage API keys in this installation’s Keychain (macOS)
      kestrel login openai           connect an eligible ChatGPT plan (macOS)
      kestrel models openai          list models available to your ChatGPT account
      kestrel logout openai          disconnect your local ChatGPT session

      kestrel login gemini           sign in with Google Cloud CLI (Vertex AI billing)
      kestrel logout gemini          revoke Kestrel's Google Cloud authorization
      kestrel providers --json       list native providers and local setup state

    Options:

      --provider <id>       openai (ChatGPT), openai-api, gemini, anthropic, kimi, deepseek, opencode-go or endpoint label
      --model <id>          model id (default $HARNESS_MODEL or deepseek-flash)
      --base-url <url>      OpenAI-compatible endpoint (default $HARNESS_BASE_URL or https://api.deepseek.com)
      --api-key <key>       explicit API key (prefer a provider-specific environment variable)
      --max-turns <n>       model requests per prompt (default 25)
      --speed <mode>        OpenAI: standard (default) or fast (higher plan usage)
      --thinking <level>    off, low, high or max; omit for the provider default
      --context-window <n>  model context window, for compaction (default 1000000)
      --continue            resume the last session recorded for this directory
      --tui                 open the interactive terminal chat (macOS)
      --no-session          do not persist the session or its tool output
      -h, --help            this text
    """

    static func parse(_ arguments: [String], savedKey: (String) -> String? = { _ in nil }) throws -> Options {
        var options = Options()
        var index = 0
        var positional: [String] = []
        var modelSpecified = false
        var endpointSpecified = false
        var base: String?
        var keySpecified = false

        while index < arguments.count {
            let argument = arguments[index]
            let (flag, inlineValue) = split(argument)

            func value() throws -> String {
                if let inlineValue { return inlineValue }
                guard index + 1 < arguments.count else {
                    throw OptionsError(description: "\(flag) needs a value")
                }
                index += 1
                return arguments[index]
            }

            switch flag {
            case "-h", "--help":
                print(usage)
                exit(0)
            case "--provider":
                guard options.providerID == nil else { throw OptionsError(description: "duplicate --provider") }
                options.providerID = try value()
                options.useChatGPT = options.providerID == "openai"
            case "--model":
                options.model = try value()
                modelSpecified = true
            case "--base-url":
                endpointSpecified = true
                base = try value()
            case "--api-key":
                keySpecified = true
                options.apiKey = try value()
            case "--speed": options.speed = try value()
            case "--thinking":
                options.thinking = try value()
            case "--max-turns":
                let raw = try value()
                guard let turns = Int(raw), turns > 0 else {
                    throw OptionsError(description: "--max-turns needs a positive integer")
                }
                options.maxTurns = turns
            case "--context-window":
                let raw = try value()
                guard let window = Int(raw), window > 0 else {
                    throw OptionsError(description: "--context-window needs a positive integer")
                }
                options.contextWindow = window
            case "--continue":
                options.resume = true
            case "--tui":
                options.tui = true
            case "--no-session":
                options.saveSession = false
            case "--no-codemode":
                throw OptionsError(description: "--no-codemode has been removed; Codemode is always available on macOS")
            case "--approve":
                throw OptionsError(description: "--approve has been removed; tools run with your account's access")
            default:
                if argument.hasPrefix("-") {
                    throw OptionsError(description: "unknown option \(argument)")
                }
                positional.append(argument)
            }
            index += 1
        }

        if options.resume && !options.saveSession {
            throw OptionsError(description: "--continue cannot be combined with --no-session")
        }
        if !positional.isEmpty { options.prompt = positional.joined(separator: " ") }
        if let speed = options.speed, !options.useChatGPT || !["fast", "standard"].contains(speed) {
            throw OptionsError(description: "--speed requires --provider openai and standard or fast")
        }
        if options.useChatGPT {
            #if os(macOS)
            guard !endpointSpecified, !keySpecified else {
                throw OptionsError(description: "--provider openai cannot be combined with --base-url or --api-key")
            }
            guard modelSpecified, !options.model.isEmpty else {
                throw OptionsError(description: "pass --model with a model from `kestrel models openai`")
            }
            return options
            #else
            throw OptionsError(description: "ChatGPT sign-in is available on macOS")
            #endif
        }
        do {
            let route = try ProviderRoute(name: options.providerID, base: base, key: keySpecified ? options.apiKey : nil,
                                          environment: ProcessInfo.processInfo.environment)
            if options.providerID != nil, route.id != "deepseek", !modelSpecified || options.model.isEmpty { throw OptionsError(description: "pass --model for this provider") }
            options.providerID = route.id
            options.baseURL = route.endpoint
            options.apiKey = route.key
            if !keySpecified, base == nil, route.key.isEmpty, ProviderRoute.trustedEndpoints[route.id] == route.endpoint.absoluteString {
                options.apiKey = savedKey(route.id) ?? ""
            }
            if route.id == "anthropic", options.apiKey.isEmpty, !keySpecified {
                #if os(macOS)
                options.useAnthropicHelper = true
                #else
                throw OptionsError(description: "set ANTHROPIC_API_KEY to use Anthropic models")
                #endif
            }
        } catch { throw OptionsError(description: String(describing: error)) }
        if options.apiKey.isEmpty && options.providerID != "gemini" && !options.useAnthropicHelper {
            throw OptionsError(description: "no API key for \(options.providerID ?? "endpoint"): configure the provider key or pass --api-key")
        }
        return options
    }

    private static func split(_ argument: String) -> (String, String?) {
        guard argument.hasPrefix("-"), let equals = argument.firstIndex(of: "=") else {
            return (argument, nil)
        }
        return (String(argument[..<equals]), String(argument[argument.index(after: equals)...]))
    }
}
