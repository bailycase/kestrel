import Foundation
import AgentCore
#if os(macOS)
import AgentTools
import AppKit

if CommandLine.arguments.dropFirst().elementsEqual([CodemodeWorker.argument]) {
    CodemodeWorker.run()
}
#endif

#if canImport(Darwin)
import Darwin
#endif

let arguments = Array(CommandLine.arguments.dropFirst())
#if os(macOS)
if arguments == ["providers", "--json"] {
    let env = ProcessInfo.processInfo.environment
    func localState(_ result: Bool?) -> String {
        guard let result else { return "unavailable" }
        return result ? "configured" : "not_configured"
    }
    let plan = try? await ChatGPTAccount().localPlanAuthorized()
    let google = try? GoogleAccount.locallySignedIn()
    let helper = AnthropicCredentialHelper.installed()
    let helperReady = await helper?.ready() ?? false
    let anthropicKey = !(env["ANTHROPIC_API_KEY"] ?? "").isEmpty
    var rows: [[String: Any]] = [
        ["id": "openai", "auth": "chatgpt", "state": localState(plan), "login": ["login", "openai"]],
        ["id": "anthropic", "auth": anthropicKey || helper == nil ? "api-key" : "credential-helper", "keyVariable": "ANTHROPIC_API_KEY",
         "state": localState(anthropicKey || helperReady), "login": helper == nil ? [] : ["login", "anthropic"]],
        ["id": "gemini", "auth": "google-cloud", "state": localState(google), "login": ["login", "gemini"],
         "projectConfigured": (try? ProviderRoute(name: "gemini", base: nil, key: nil, environment: env)) != nil],
    ]
    for (id, variable) in [("openai-api", "OPENAI_API_KEY"),
                           ("deepseek", "DEEPSEEK_API_KEY"), ("kimi", "KIMI_API_KEY"), ("compatible", "HARNESS_API_KEY")] {
        let route = try? ProviderRoute(name: id, base: nil, key: nil, environment: env)
        let configured = route.map { !$0.key.isEmpty } ?? false
        let effectiveVariable = (env["HARNESS_API_KEY"] ?? "").isEmpty ? variable : "HARNESS_API_KEY"
        rows.append(["id": id, "auth": "api-key", "keyVariable": effectiveVariable,
                     "state": localState(configured)])
    }
    let data = try JSONSerialization.data(withJSONObject: ["version": 1, "providers": rows], options: .sortedKeys)
    print(String(decoding: data, as: UTF8.self))
    exit(0)
}
if arguments.count == 3, arguments.first == "models", arguments.last == "--json" {
    do {
        let id = arguments[1]
        let env = ProcessInfo.processInfo.environment
        let ids: [String]
        if id == "openai" {
            ids = try await ChatGPTAccount().models().map(\.slug)
        } else if id == "anthropic", (env["ANTHROPIC_API_KEY"] ?? "").isEmpty {
            guard let helper = AnthropicCredentialHelper.installed() else { throw AnthropicError(AnthropicCredentialHelper.missing) }
            ids = try await helper.models().map(\.id)
        } else if id == "gemini" {
            log("kestrel: use a configured model ID for this provider")
            exit(2)
        } else {
            let route = try ProviderRoute(name: id, base: nil, key: nil, environment: env)
            ids = try await route.availableIDs()
        }
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "provider": id, "models": ids.map { ["id": $0] }])
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    } catch {
        log("kestrel: model discovery failed. Check the provider, credentials and catalog support.")
        exit(1)
    }
}
if arguments == ["login", "gemini"] || arguments == ["logout", "gemini"] {
    do {
        let login = arguments[0] == "login"
        let process = try GoogleAccount.command(login ? ["login"] : ["revoke", "--all", "--quiet"])
        try process.run()
        process.waitUntilExit()
        if login && process.terminationStatus == 0 { print("Set GOOGLE_CLOUD_PROJECT to a project with Vertex AI enabled. Gemini uses Cloud billing.") }
        exit(process.terminationStatus)
    } catch { log("kestrel: \(error)"); exit(1) }
}
#endif
// Reserve only these exact pairs. Quoted prompts containing these words still work.
if arguments.count == 2, arguments[1] == "anthropic", ["login", "models", "logout"].contains(arguments[0]) {
    #if os(macOS)
    guard let helper = AnthropicCredentialHelper.installed() else {
        log("kestrel: \(AnthropicCredentialHelper.missing)")
        exit(2)
    }
    do {
        switch arguments[0] {
        case "models":
            let models = try await helper.models()
            if models.isEmpty { log("No models are available to this Anthropic credential.") }
            for model in models {
                let name = model.displayName ?? model.id
                let safe = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
                print("\(model.id)\t\(String(String.UnicodeScalarView(safe)))")
            }
        default:
            // Signing in and out belong to the helper, which owns the credential.
            fflush(stdout)
            throw helper.interactive(arguments[0])
        }
        exit(0)
    } catch let error as URLError {
        log("kestrel: Anthropic request failed (\(error.code.rawValue))")
        exit(1)
    } catch {
        log("kestrel: \(error)")
        exit(1)
    }
    #else
    log("kestrel: \(arguments[0]) anthropic is not available here")
    exit(2)
    #endif
}
if arguments.count == 2, arguments[1] == "openai", ["login", "models", "logout"].contains(arguments[0]) {
    #if os(macOS)
    let account = ChatGPTAccount()
    do {
        switch arguments[0] {
        case "login":
            log("Continue with ChatGPT in your browser.")
            let status = try await account.signIn { NSWorkspace.shared.open($0) }
            let identity = status.email.map { " as \($0)" } ?? ""
            if status.planAuthorized {
                print("Connected to ChatGPT\(identity). Run `kestrel models openai` to see available models.")
            } else {
                print("Signed in\(identity), but ChatGPT plan usage wasn't authorized. Run `kestrel login openai` to enable it.")
            }
        case "models":
            let models = try await account.models()
            if models.isEmpty { log("No models are available to this ChatGPT account.") }
            for model in models {
                let safe = model.displayName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
                print("\(model.slug)\t\(String(String.UnicodeScalarView(safe)))")
            }
        default:
            let revoked = try await account.signOut()
            print("Signed out of ChatGPT locally.")
            if !revoked { log("OpenAI revocation could not be confirmed. You can disconnect Kestrel in ChatGPT Settings.") }
        }
        exit(0)
    } catch let error as URLError {
        log("kestrel: ChatGPT account request failed (\(error.code.rawValue))")
        exit(1)
    } catch {
        log("kestrel: \(error)")
        exit(1)
    }
    #else
    log("kestrel: ChatGPT sign-in is available on macOS")
    exit(2)
    #endif
}

let options: Options
do {
    options = try Options.parse(arguments)
} catch {
    FileHandle.standardError.write(Data("kestrel: \(error)\n\n\(Options.usage)\n".utf8))
    exit(2)
}

if options.tui {
    #if os(macOS)
    exit(await runTUI(options: options))
    #else
    log("kestrel: --tui is available on macOS")
    exit(2)
    #endif
}

var prompt = options.prompt
if prompt == nil, isatty(STDIN_FILENO) == 0 {
    var input = ""
    while let line = readLine() {
        input += line + "\n"
    }
    prompt = input.trimmingCharacters(in: .whitespacesAndNewlines)
}

guard let prompt, !prompt.isEmpty else {
    print(Options.usage)
    exit(2)
}

exit(await runOnce(prompt, options: options))
