import Foundation
#if os(macOS)
import Dispatch
import os
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The harness's versioned, append-only session file. A newline commits a
/// record. A killed writer can leave a partial final record, never half a turn
/// replayed as if it were complete.
public final class SessionStore: @unchecked Sendable {
    public struct Header: Codable, Sendable, Equatable {
        public let format: String
        public let version: Int
        public let id: String
        public let workingDirectory: String
        public let createdAt: Date
    }

    public struct Snapshot: Sendable {
        public let header: Header
        public let transcript: [Message]
        public let context: [Message]
        public let recordCount: Int
    }

    public enum Failure: Error, LocalizedError, Equatable {
        case invalidID, invalidHeader, unsupportedVersion(Int), wrongSession, alreadyOpen, invalidForkPoint, writeFailed

        public var errorDescription: String? {
            switch self {
            case .invalidID: "Session ID must contain 1–128 ASCII letters, digits, hyphens or underscores."
            case .invalidHeader: "Not a Swift harness session file."
            case .unsupportedVersion(let version): "Unsupported harness session version \(version)."
            case .wrongSession: "The session belongs to a different ID or working directory."
            case .alreadyOpen: "Another process is writing this session."
            case .invalidForkPoint: "That session record does not exist."
            case .writeFailed: "An earlier write failed. Reopen the session to recover its last complete record."
            }
        }
    }

    private enum Record: Codable, Sendable {
        case messages([Message])
        case checkpoint([Message])
        case aborted(AssistantTurn)
    }

    private static let format = "swift-agent-harness/session"
    private static let version = 1
    public static let fileExtension = "harness-session"
    public static var standardDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return base.appendingPathComponent("harness/sessions", isDirectory: true)
    }

    public static func path(in directory: URL, id: String) throws -> URL {
        guard (1...128).contains(id.utf8.count), id.utf8.allSatisfy({ byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }) else { throw Failure.invalidID }
        return directory.appendingPathComponent(id).appendingPathExtension(fileExtension)
    }

    public static func newest(in directory: URL = standardDirectory, workingDirectory: URL) -> URL? {
        let cwd = canonical(workingDirectory)
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { _ = close(dir) }
        // Rank metadata first so older sessions never need to be opened.
        let suffix = "." + fileExtension
        #if os(macOS)
        let candidates = bulkCandidates(dir, suffix: suffix) ?? statCandidates(dir, in: directory, suffix: suffix)
        #else
        let candidates = statCandidates(dir, in: directory, suffix: suffix)
        #endif
        let decoder = JSONDecoder()
        let suffixLength = suffix.count
        for (_, name) in candidates.sorted(by: { $0 > $1 }) {
            let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            // Most headers fit in one page. Keep the previous 64 KiB limit for longer ones.
            guard var bytes = try? handle.read(upToCount: 4096) else { continue }
            if !bytes.contains(10), let more = try? handle.read(upToCount: 65536 - bytes.count) {
                bytes.append(more)
            }
            // The caller opens the journal using the ID in its filename.
            guard let end = bytes.firstIndex(of: 10), let header = try? decodeHeader(bytes[..<end], decoder: decoder),
                  header.workingDirectory == cwd, header.id == name.dropLast(suffixLength) else { continue }
            return directory.appendingPathComponent(name)
        }
        return nil
    }

    private static func candidate(_ name: String, modified: timespec) -> (Date, String) {
        (Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9), name)
    }

    private static func statCandidates(_ fd: Int32, in directory: URL, suffix: String) -> [(Date, String)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard !name.hasPrefix("."), name.hasSuffix(suffix) else { return nil }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            #if canImport(Darwin)
            guard info.st_flags & UInt32(UF_HIDDEN) == 0 else { return nil }
            return candidate(name, modified: info.st_mtimespec)
            #else
            return candidate(name, modified: info.st_mtim)
            #endif
        }
    }

    #if os(macOS)
    private static func bulkCandidates(_ fd: Int32, suffix: String) -> [(Date, String)]? {
        let required = UInt32(ATTR_CMN_NAME) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_MODTIME) | UInt32(ATTR_CMN_FLAGS)
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = required | UInt32(ATTR_CMN_RETURNED_ATTRS)
        // getattrlistbulk packs length, returned bitmap, then the fixed fields
        // in attribute order. A timespec may have only four-byte alignment.
        let bitmapAt = MemoryLayout<UInt32>.size
        let nameAt = bitmapAt + MemoryLayout<attribute_set_t>.size
        let typeAt = nameAt + MemoryLayout<attrreference_t>.size
        let timeAt = typeAt + MemoryLayout<fsobj_type_t>.size
        let flagsAt = timeAt + MemoryLayout<timespec>.size
        let fieldsEnd = flagsAt + MemoryLayout<UInt32>.size
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
        defer { buffer.deallocate() }

        var entries: [(Date, String)] = []
        while true {
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, 0)
            if count == 0 { return entries }
            guard count > 0 else { return nil }
            var offset = 0
            for _ in 0..<count {
                guard offset <= buffer.count - fieldsEnd else { return nil }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length >= fieldsEnd, length <= buffer.count - offset else { return nil }
                let record = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)])
                offset += length
                let returned = record.loadUnaligned(fromByteOffset: bitmapAt, as: attribute_set_t.self).commonattr
                // Some file systems omit attributes. Discard all partial results
                // and fall back to the portable scan rather than skipping sessions.
                guard returned & required == required, returned & ~request.commonattr == 0 else { return nil }
                guard record.loadUnaligned(fromByteOffset: typeAt, as: fsobj_type_t.self) == UInt32(VREG.rawValue),
                      record.loadUnaligned(fromByteOffset: flagsAt, as: UInt32.self) & UInt32(UF_HIDDEN) == 0 else { continue }
                let ref = record.loadUnaligned(fromByteOffset: nameAt, as: attrreference_t.self)
                let start = nameAt + Int(ref.attr_dataoffset), count = Int(ref.attr_length)
                guard start >= fieldsEnd, start < length, count > 0, count <= length - start,
                      record[start + count - 1] == 0,
                      let name = String(bytes: record[start..<(start + count - 1)], encoding: .utf8) else { return nil }
                guard !name.hasPrefix("."), name.hasSuffix(suffix) else { continue }
                entries.append(candidate(name, modified: record.loadUnaligned(fromByteOffset: timeAt, as: timespec.self)))
            }
        }
    }
    #endif

    public let url: URL
    public let initial: Snapshot
    private let file: FileHandle
    private let lock = NSLock()
    private var writeFailed = false

    public convenience init(url: URL, id: String, workingDirectory: URL) throws {
        try self.init(url: url, id: id, workingDirectory: workingDirectory, seed: nil)
    }

    private struct ForkSeed {
        let bytes: Data
        let count: Int
        var history: Replay
    }

    private init(url: URL, id: String, workingDirectory: URL, seed: ForkSeed?) throws {
        let cwd = Self.canonical(workingDirectory)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let flags = O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (seed != nil ? O_EXCL : 0)
        let fd = open(url.path, flags, mode_t(0o600))
        guard fd >= 0 else { throw Self.ioError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw Self.ioError() }
            guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.invalidHeader }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw Failure.alreadyOpen }
                throw Self.ioError()
            }

            let data = try handle.readToEnd() ?? Data()
            if data.isEmpty {
                let header = Header(format: Self.format, version: Self.version, id: id, workingDirectory: cwd, createdAt: Date())
                try handle.write(contentsOf: Self.line(header))
                if var seed {
                    if !seed.bytes.isEmpty { try handle.write(contentsOf: seed.bytes) }
                    initial = seed.history.finish(header, count: seed.count)
                } else {
                    initial = Snapshot(header: header, transcript: [], context: [], recordCount: 0)
                }
            } else {
                let (snapshot, end) = try Self.load(data)
                guard snapshot.header.id == id, snapshot.header.workingDirectory == cwd else { throw Failure.wrongSession }
                // Repair only an uncommitted tail, and only while holding the writer lock.
                if end < data.count { try handle.truncate(atOffset: UInt64(end)) }
                initial = snapshot
            }
        } catch {
            try? handle.close()
            throw error
        }
        self.url = url
        file = handle
    }

    deinit {
        // Release ownership now even if FileHandle defers closing its descriptor.
        _ = flock(file.fileDescriptor, LOCK_UN)
        try? file.close()
    }

    public func append(_ messages: [Message]) throws {
        if !messages.isEmpty { try write(.messages(messages)) }
    }

    /// Replaces only model context; the original transcript is still available.
    public func checkpoint(_ context: [Message]) throws { try write(.checkpoint(context)) }

    public func record(_ event: AgentEvent) throws {
        switch event {
        case .userMessage(let message), .contextMessage(let message): try append([message])
        case .turn(let turn, _): try append([.assistant(turn)])
        case .toolFinished(let tool): try append([.tool(tool)])
        case .compactionFinished(_, let context): if let context { try checkpoint(context) }
        case .finished(let result): if let turn = Self.abortedTurn(result) { try write(.aborted(turn)) }
        default: break
        }
    }

    static func abortedTurn(_ result: RunResult) -> AssistantTurn? {
        guard result.failure == .cancelled else { return nil }
        for message in result.newMessages.reversed() {
            if case .assistant(let turn) = message { return turn }
        }
        return nil
    }

    private func write(_ record: Record) throws {
        let data = try Self.line(record)
        try lock.withLock {
            guard !writeFailed else { throw Failure.writeFailed }
            do { try file.write(contentsOf: data) }
            catch { writeFailed = true; throw error }
        }
    }

    public static func read(at url: URL) throws -> Snapshot {
        try load(Data(contentsOf: url)).snapshot
    }

    /// Copy the committed prefix into a new session. The source is never changed.
    public static func fork(from source: URL, through record: Int, to directory: URL, id: String) throws -> SessionStore {
        let data = try Data(contentsOf: source)
        var history = Replay()
        var cut: Int?
        let (header, count, records) = try decode(data) { decoded, index, end in
            if index < record {
                history.append(decoded)
                cut = end
            }
        }
        guard (0...count).contains(record) else { throw Failure.invalidForkPoint }
        // Validate even the committed records after the fork point. Copy only
        // the requested prefix, without re-encoding the records we just decoded.
        let start = records.lowerBound
        return try SessionStore(url: path(in: directory, id: id), id: id,
                                workingDirectory: URL(fileURLWithPath: header.workingDirectory),
                                seed: ForkSeed(bytes: data[start..<(cut ?? start)], count: record, history: history))
    }

    /// Writes a copy of the session at `source` into `directory`, as session `id` (its own when nil) of the folder
    /// `workingDirectory` (its own when nil): how a host moves a conversation with its folder, or branches all of it.
    /// The records are copied as they are; only the header changes. Nothing is written over, and the source stays.
    @discardableResult
    public static func copy(from source: URL, to directory: URL, id: String? = nil, workingDirectory: URL? = nil) throws -> URL {
        let data = try Data(contentsOf: source)
        // Read all of it first, so a damaged session is refused and not copied.
        let (header, _, records) = try decode(data) { _, _, _ in }
        let target = try path(in: directory, id: id ?? header.id)
        let copied = Header(format: header.format, version: header.version, id: id ?? header.id,
                            workingDirectory: workingDirectory.map(canonical) ?? header.workingDirectory, createdAt: header.createdAt)
        var bytes = try line(copied)
        bytes.append(data[records])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw Failure.alreadyOpen }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do { try handle.write(contentsOf: bytes); try handle.synchronize() } catch {
            try? FileManager.default.removeItem(at: target)
            throw Failure.writeFailed
        }
        return target
    }

    private static func canonical(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }

    private static func line(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(10)
        return data
    }

    private static func decodeHeader(_ data: Data, decoder: JSONDecoder = JSONDecoder()) throws -> Header {
        guard let header = try? decoder.decode(Header.self, from: data), header.format == format else {
            throw Failure.invalidHeader
        }
        guard header.version == version else { throw Failure.unsupportedVersion(header.version) }
        return header
    }

    private static func decode(_ data: Data, consume: (Record, Int, Int) -> Void)
        throws -> (Header, Int, Range<Int>) {
        guard let first = data.firstIndex(of: 10), let last = data.lastIndex(of: 10) else { throw Failure.invalidHeader }
        let header = try decodeHeader(data[..<first])
        let records = (first + 1)..<(last + 1)
        var count = 0
        func accept(_ record: Record, _ end: Int) {
            consume(record, count, end)
            count += 1
        }
        #if os(macOS)
        if records.count >= 2 * 1024 * 1024, ProcessInfo.processInfo.activeProcessorCount >= 4 {
            try decodeWindows(data, in: records, consume: accept)
            return (header, count, records)
        }
        #endif
        try decodeRecords(data, in: records, consume: accept)
        return (header, count, records)
    }

    private static func decodeRecords(_ data: Data, in range: Range<Int>, consume: (Record, Int) -> Void) throws {
        let decoder = JSONDecoder()
        let newline = Data([10])
        var start = range.lowerBound
        while let separator = data.range(of: newline, in: start..<range.upperBound) {
            consume(try decoder.decode(Record.self, from: data[start..<separator.lowerBound]), separator.upperBound)
            start = separator.upperBound
        }
    }

    #if os(macOS)
    private static func decodeWindows(_ data: Data, in range: Range<Int>, consume: (Record, Int) -> Void) throws {
        let newline = Data([10])
        let sliceSize = 512 * 1024
        func boundary(after start: Int) -> Int? {
            let limit = start + min(sliceSize, range.upperBound - start)
            return data.range(of: newline, options: .backwards, in: start..<limit)?.upperBound
        }
        var start = range.lowerBound
        while start < range.upperBound {
            guard let middle = boundary(after: start) else {
                // Decode an oversized record by itself, rather than staging it with another chunk.
                guard let end = data.range(of: newline, in: start..<range.upperBound)?.upperBound else {
                    throw Failure.invalidHeader
                }
                try decodeRecords(data, in: start..<end, consume: consume)
                start = end
                continue
            }
            guard middle < range.upperBound, let end = boundary(after: middle) else {
                try decodeRecords(data, in: start..<middle, consume: consume)
                start = middle
                continue
            }
            let chunks = [start..<middle, middle..<end]
            typealias Row = (Record, Int)
            let results = OSAllocatedUnfairLock(initialState: [Result<[Row], any Error>](repeating: .success([]), count: 2))
            DispatchQueue.concurrentPerform(iterations: 2) { index in
                let decoded = Result {
                    var rows: [Row] = []
                    try decodeRecords(data, in: chunks[index]) { rows.append(($0, $1)) }
                    return rows
                }
                results.withLock { $0[index] = decoded }
            }
            // Only decoding is concurrent. Checkpoints, fork offsets, and tool
            // result ordering are all applied in journal order.
            for chunk in results.withLock({ $0 }) {
                for (record, offset) in try chunk.get() { consume(record, offset) }
            }
            start = end
        }
    }
    #endif

    private static func load(_ data: Data) throws -> (snapshot: Snapshot, end: Int) {
        var history = Replay()
        let (header, count, records) = try decode(data) { record, _, _ in history.append(record) }
        return (history.finish(header, count: count), records.upperBound)
    }

    private struct Replay {
        var transcript = OrderedHistory()
        // Context is identical to the transcript until the first checkpoint.
        var compactedContext: OrderedHistory?

        mutating func append(_ record: Record) {
            switch record {
            case .messages(let messages):
                transcript.append(messages)
                compactedContext?.append(messages)
            case .checkpoint(let messages):
                compactedContext = OrderedHistory()
                compactedContext?.append(messages)
            case .aborted(let turn):
                markAborted(turn, in: &transcript.messages)
                if compactedContext != nil { markAborted(turn, in: &compactedContext!.messages) }
            }
        }

        mutating func finish(_ header: Header, count: Int) -> Snapshot {
            transcript.flush()
            compactedContext?.flush()
            return Snapshot(header: header, transcript: transcript.messages,
                            context: compactedContext?.messages ?? transcript.messages, recordCount: count)
        }
    }

    static func markAborted(_ original: AssistantTurn, in messages: inout [Message]) {
        guard let index = messages.lastIndex(where: { if case .assistant = $0 { true } else { false } }),
              messages[index] == .assistant(original) else { return }
        var turn = original
        turn.finishReason = .aborted
        messages[index] = .assistant(turn)
    }

    private struct OrderedHistory {
        var messages: [Message] = []
        private var calls: [ToolCall] = []
        private var results: [String: ToolMessage] = [:]

        mutating func append(_ batch: [Message]) {
            for message in batch {
                if case .tool(let result) = message {
                    results[result.callID] = result
                } else {
                    flush()
                    messages.append(message)
                    if case .assistant(let turn) = message { calls = turn.toolCalls }
                }
            }
        }

        mutating func flush() {
            for call in calls {
                messages.append(.tool(results.removeValue(forKey: call.id) ?? ToolMessage(
                    callID: call.id, name: call.name,
                    content: "Error: the run was interrupted before \(call.name) returned a result. It was not rerun.", isError: true
                )))
            }
            calls = []
            results.removeAll(keepingCapacity: true)
        }
    }

    private static func ioError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
