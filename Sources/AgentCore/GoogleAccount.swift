#if os(macOS)
import Foundation

package actor GoogleAccount {
    package static let shared = GoogleAccount()
    private var cached: (String, Date)?

    package static func command(_ args: [String]) throws -> Process {
        let process = Process()
        guard let path = ["/opt/homebrew/bin/gcloud", "/usr/local/bin/gcloud", NSHomeDirectory() + "/google-cloud-sdk/bin/gcloud"].first(where: FileManager.default.isExecutableFile) else {
            throw ProviderRoute.Invalid("Install Google Cloud CLI before using Gemini")
        }
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["auth"] + args
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLOUDSDK_") && !$0.key.hasPrefix("GOOGLE_") && !$0.key.hasSuffix("_API_KEY") }
        env["CLOUDSDK_CONFIG"] = NSHomeDirectory() + "/Library/Application Support/Kestrel/GoogleCloud"
        process.environment = env
        return process
    }

    package static func locallySignedIn() throws -> Bool {
        let process = try command(["list", "--filter=status:ACTIVE", "--format=value(status)", "--quiet"])
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ProviderRoute.Invalid("Cannot check Google sign-in") }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).contains("ACTIVE")
    }

    func accessToken(rejecting rejected: String? = nil) throws -> String {
        if let (token, expiry) = cached, expiry > Date(), token != rejected { return token }
        cached = nil
        let process = try Self.command(["print-access-token", "--quiet"])
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !token.isEmpty, token != rejected, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ProviderError.unauthorized(status: 401, body: "Run kestrel login gemini")
        }
        cached = (token, Date().addingTimeInterval(120))
        return token
    }
}
#endif
