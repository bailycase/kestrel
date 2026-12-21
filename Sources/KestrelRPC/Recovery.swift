import AgentCore
import Foundation

/// Message-free recovery, as a host asks for it: going on with a turn that failed or was stopped (`recover_checkpoint`, a
/// person's Continue) or that the process ending cut short (`get_restart_recovery`, then `resume_session`, after the host
/// restarts), with no message invented (`AgentThread.resume`). A host names each continuation by an operation id. Its receipt is
/// written, and synced, before any model call, in `<session-id>.harness-recovery` beside the session, so a repeated or lost
/// request never runs a continuation twice and a host that restarts can read what became of it (`get_recovery_operation`).
final class Recovery: @unchecked Sendable {
    static let fileExtension = "harness-recovery"

    private let lock = NSLock()
    private var receipts: [String: [String: Any]] = [:]
    private let file: FileHandle?

    /// The receipts beside `session`, or kept in memory without one.
    init(session: URL?) {
        guard let session else { file = nil; return }
        let url = session.deletingPathExtension().appendingPathExtension(Self.fileExtension)
        let fd = open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        file = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
        // One receipt a line; a later line for the same operation is its newer state. A partial last line is skipped.
        for line in ((try? file?.readToEnd()) ?? Data()).split(separator: 10) {
            guard let receipt = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let id = receipt["operationID"] as? String else { continue }
            receipts[id] = receipt
        }
    }

    func receipt(_ operationID: String) -> [String: Any]? { lock.withLock { receipts[operationID] } }

    /// Whether a continuation of the failure `failedEntryID` was taken, or may have been.
    func consumed(_ failedEntryID: String) -> Bool {
        lock.withLock { receipts.values.contains { $0["failedEntryID"] as? String == failedEntryID && $0["state"] as? String != "refused" } }
    }

    /// Saves `receipt` (synced) as its operation's state.
    func record(_ receipt: [String: Any]) throws {
        guard let id = receipt["operationID"] as? String else { return }
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys]) + Data([10])
        try lock.withLock {
            if let file {
                try file.write(contentsOf: data)
                try file.synchronize()
            }
            receipts[id] = receipt
        }
    }

    /// The continuation `operationID` ran to its end.
    func settle(_ operationID: String) {
        guard var receipt = receipt(operationID) else { return }
        receipt["state"] = "settled"
        try? record(receipt)
    }

    /// A stable digest of `parts`, for a checkpoint's token and fence: the same conversation at the same point gives the same one.
    static func digest(_ parts: String...) -> String {
        func fnv(_ seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in parts.joined(separator: "\u{0}").utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            return hash
        }
        return String(format: "%016llx%016llx", fnv(0xcbf29ce484222325), fnv(0x84222325cbf29ce4))
    }
}
