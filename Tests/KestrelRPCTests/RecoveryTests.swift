import Foundation
import Testing
@testable import KestrelRPC

/// Continuations' receipts outlive the process, so a host's repeated or lost request never runs one twice.
@Suite("Recovery receipts")
struct RecoveryTests {
    @Test func aReceiptIsKeptBesideTheSessionAndReadBack() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("kestrel-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = directory.appendingPathComponent("s.harness-session")
        let recovery = Recovery(session: session)
        try recovery.record(["operationID": "op", "token": "t", "state": "accepted", "failedEntryID": "failure:1"])
        #expect(recovery.consumed("failure:1") && !recovery.consumed("failure:2"))
        recovery.settle("op")

        let reopened = Recovery(session: session)
        #expect(reopened.receipt("op")?["state"] as? String == "settled")
        #expect(reopened.consumed("failure:1"))
        try reopened.record(["operationID": "busy", "token": "t", "state": "refused", "failedEntryID": "failure:2"])
        #expect(!reopened.consumed("failure:2"), "a refusal took nothing")
    }

    @Test func aDigestIsStableAndNamesItsParts() {
        #expect(Recovery.digest("a", "b") == Recovery.digest("a", "b"))
        #expect(Recovery.digest("a", "b") != Recovery.digest("ab"))
        #expect(Recovery.digest("a").count == 32)
    }
}
