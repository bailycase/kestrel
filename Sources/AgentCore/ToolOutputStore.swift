import Foundation

/// Keeps the full text of tool results that were too large for the context.
/// An id names one result; ids are generated here and never come from a path.
public final class ToolOutputStore: @unchecked Sendable {
    public struct Page: Sendable, Equatable {
        public let text: String
        public let firstLine: Int
        public let lastLine: Int
        public let totalLines: Int
    }

    public let directory: URL
    private let lock = NSLock()
    // Shell captures are capped at 1 MiB. Leave room for their headers while
    // keeping multi-megabyte host output snapshots from accumulating in parallel.
    private static let parallelDecodeLimit = 2 * 1024 * 1024

    public init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public static func temporaryDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        // Foundation may ignore TMPDIR on macOS even when the host supplies it.
        if let path = environment["TMPDIR"], path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
    }

    public static var standard: ToolOutputStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return ToolOutputStore(directory: base.appendingPathComponent("harness/outputs", isDirectory: true))
    }

    public func write(_ content: String) -> String? {
        let id = UUID().uuidString
        lock.lock()
        defer { lock.unlock() }
        do {
            try Data(content.utf8).write(to: file(for: id))
            return id
        } catch {
            return nil
        }
    }

    public func read(id: String, offset: Int = 0, limit: Int = 400) -> Page? {
        guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), !id.isEmpty else { return nil }
        lock.lock()
        guard let data = try? Data(contentsOf: file(for: id)) else {
            lock.unlock()
            return nil
        }
        let large = data.count > Self.parallelDecodeLimit
        if !large { lock.unlock() }
        defer { if large { lock.unlock() } }
        guard let page = utf8LinePage(data, offset: max(offset, 0), limit: max(1, min(limit, 2_000)), clampToLast: true),
              let text = page.text else { return nil }
        return Page(text: text, firstLine: page.firstLine, lastLine: page.lastLine, totalLines: page.totalLines)
    }

    private func file(for id: String) -> URL {
        directory.appendingPathComponent(id).appendingPathExtension("txt")
    }
}
