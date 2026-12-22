import KestrelRPC

let arguments = Array(CommandLine.arguments.dropFirst())
#if os(macOS)
await KestrelServer.main(arguments: arguments, apiKeys: KestrelAccounts.launchKeys(arguments: arguments))
#else
await KestrelServer.main(arguments: arguments)
#endif
