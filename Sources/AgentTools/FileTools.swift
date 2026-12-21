import Foundation
import Dispatch
import AgentCore
#if os(macOS)
import Darwin
#endif

private func writeAtomically(_ data: Data, to url: URL) throws {
    #if os(macOS)
    do {
        try data.write(to: url, options: .atomic)
    } catch let error as NSError {
        // Foundation may stage outside the destination directory. If that is
        // denied, stage beside the destination without relaxing OS permissions.
        guard let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError,
              cause.domain == NSPOSIXErrorDomain, cause.code == Int(EPERM) else { throw error }
        let source = open(url.path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 || errno == ENOENT else { throw error }
        defer { if source >= 0 { _ = close(source) } }
        if source >= 0 {
            var info = stat()
            guard fstat(source, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw error }
        }

        var template = url.deletingLastPathComponent().appendingPathComponent(".kestrel-write-XXXXXX").path.utf8CString
        let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
        guard fd >= 0 else { throw error }
        let staged = String(decoding: template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlink(staged) }
        try handle.write(contentsOf: data)
        if source >= 0 {
            guard fcopyfile(source, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0,
                  futimens(fd, nil) == 0 else { throw error }
        }
        try handle.close()
        try Task.checkCancellation()
        let status = source >= 0 ? rename(staged, url.path) : renamex_np(staged, url.path, UInt32(RENAME_EXCL))
        guard status == 0 else { throw error }
    }
    #else
    try data.write(to: url, options: .atomic)
    #endif
}

/// The working directory for relative tool paths and shell commands.
public struct Workspace: Sendable {
    public let root: URL

    public init(root: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)) {
        self.root = root.standardizedFileURL
    }

    public func resolve(_ path: String) throws -> URL {
        guard !path.isEmpty else {
            throw ToolError.invalidArguments("path is required")
        }
        let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
        let url = expanded.hasPrefix("/")
            ? URL(fileURLWithPath: expanded)
            : root.appendingPathComponent(expanded)
        // Keep a common path for mutations through symlinks or aliases.
        return url.resolvingSymlinksInPath().standardizedFileURL
    }
}

public struct ReadTool: Tool {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public var name: String { "read" }
    public var isMutating: Bool { false }
    public func mutationKey(arguments: JSONValue) -> String? {
        arguments["path"]?.stringValue.flatMap { try? workspace.resolve($0).path }
    }
    public var description: String { "Read a text file. Returns up to 2000 lines; use offset and limit for larger files." }
    public var parameters: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string"), "description": .string("Absolute path or path relative to the working directory")]),
                "from": .object(["type": .string("string"), "description": .string("Start at the first line containing this literal instead of offset; defaults to 80 lines")]),
                "offset": .object(["type": .string("number"), "description": .string("1-based line to start from")]),
                "limit": .object(["type": .string("number"), "description": .string("Maximum number of lines to return")]),
            ]),
            "required": .array([.string("path")]),
        ])
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let path = arguments["path"]?.stringValue else {
            throw ToolError.invalidArguments("path is required")
        }
        let url = try workspace.resolve(path)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = FileManager.default.contents(atPath: url.path) else {
            throw ToolError.failed("not a readable regular file: \(path)")
        }

        var offset = max(arguments["offset"]?.intValue ?? 1, 1) - 1
        let anchor = arguments["from"]
        if let anchor {
            guard let literal = anchor.stringValue, !literal.isEmpty, !literal.contains(where: \.isNewline),
                  arguments["offset"] == nil else {
                throw ToolError.invalidArguments("use a nonempty single-line from string instead of offset")
            }
            guard let match = data.range(of: Data(literal.utf8)) else {
                var message = "from text not found in \(path)"
                // Suggest offsets, never substitute a partial match for the requested literal.
                if data.count <= 1_048_576, literal.utf8.count <= 256,
                   let word = literal.matches(of: /[A-Za-z_][A-Za-z0-9_]{4,}/)
                    .map(\.output).max(by: { $0.count < $1.count }), word != literal {
                    let needle = Data(word.utf8)
                    var lines: [Int] = []
                    var start = data.startIndex
                    var line = 1
                    while lines.count < 5, let found = data.range(of: needle, in: start..<data.endIndex) {
                        line += data[start..<found.lowerBound].reduce(0) { $1 == 10 ? $0 + 1 : $0 }
                        lines.append(line)
                        guard let end = data[found.upperBound...].firstIndex(of: 10) else { break }
                        start = end + 1
                        line += 1
                    }
                    if !lines.isEmpty {
                        message += ". Lines containing '\(word)': \(lines.map(String.init).joined(separator: ", ")). Use offset instead of from."
                    }
                }
                throw ToolError.failed(message)
            }
            offset = data[..<match.lowerBound].reduce(0) { $1 == 10 ? $0 + 1 : $0 }
        }
        let limit = max(arguments["limit"]?.intValue ?? (anchor == nil ? 2000 : 80), 1)
        guard let page = utf8LinePage(data, offset: offset, limit: limit) else {
            throw ToolError.failed("not a UTF-8 text file: \(path)")
        }
        guard var pageText = page.text else {
            throw ToolError.failed("offset \(offset + 1) is past the end of \(path) (\(page.totalLines) lines)")
        }
        var text = pageText
        if needsLineClipping(&pageText) {
            let finalLF: Bool? = pageText.utf8.count >= 128 * 1024 ? pageText.withUTF8 { bytes in
                guard let base = bytes.baseAddress, let lf = memchr(base, 10, bytes.count) else { return false }
                return lf == UnsafeRawPointer(base + bytes.count - 1) ? true : nil
            } : nil
            if let finalLF {
                // With just a final LF there is also an empty last line. CRLF
                // counts as one grapheme, just as the CR alone would after a split.
                let prefix = pageText.prefix(2000)
                let lineBytes = pageText.utf8.count - (finalLF ? 1 : 0)
                if prefix.utf8.count < lineBytes {
                    text = String(prefix) + (finalLF ? "…\n" : "…")
                }
            } else if pageText.utf8.count >= 128 * 1024 {
                text = clipLargePage(&pageText) ?? pageText
            } else {
                text = pageText.components(separatedBy: "\n").map(clipLine).joined(separator: "\n")
            }
        }
        if anchor != nil || page.lastLine < page.totalLines {
            text += "\n\n[showing lines \(page.firstLine)-\(page.lastLine) of \(page.totalLines)]"
        }
        return .text(text)
    }

    private func clipLine(_ line: String) -> String {
        guard line.utf8.count > 2000 else { return line }
        let prefix = line.prefix(2000)
        return prefix.endIndex == line.endIndex ? line : String(prefix) + "…"
    }

    private func clipLargePage(_ text: inout String) -> String? {
        // Decode only lines that might need clipping. Copy each unmodified
        // span as bytes, including its original line endings and Unicode.
        text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return nil }
            var result = Data()
            var start = 0
            var copiedThrough = 0
            while start < bytes.count {
                let lf = memchr(base + start, 10, bytes.count - start)
                let end = lf.map { UnsafeRawPointer(base).distance(to: $0) } ?? bytes.count
                if end - start > 2000 {
                    let line = String(decoding: UnsafeBufferPointer(start: base + start, count: end - start),
                                      as: UTF8.self)
                    let prefixBytes = line.prefix(2000).utf8.count
                    if prefixBytes < end - start {
                        result.append(base + copiedThrough, count: start + prefixBytes - copiedThrough)
                        result.append(contentsOf: "…".utf8)
                        copiedThrough = end
                    }
                }
                guard lf != nil else { break }
                start = end + 1
            }
            guard copiedThrough != 0 else { return nil }
            result.append(base + copiedThrough, count: bytes.count - copiedThrough)
            return String(decoding: result, as: UTF8.self)
        }
    }

    private func needsLineClipping(_ text: inout String) -> Bool {
        guard text.utf8.count > 2000 else { return false }
        #if os(macOS)
        // A line of at most 2,000 bytes cannot contain more than 2,000 graphemes.
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            var start = UnsafeRawPointer(base)
            let end = start + bytes.count
            while end - start > 2000 {
                guard let lf = memchr(start, 10, 2001) else { return true }
                start = UnsafeRawPointer(lf) + 1
            }
            return false
        }
        #else
        return true
        #endif
    }
}

public struct WriteTool: Tool {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public var name: String { "write" }
    public func mutationKey(arguments: JSONValue) -> String? {
        arguments["path"]?.stringValue.flatMap { try? workspace.resolve($0).path }
    }
    public var description: String { "Create or overwrite a text file, creating parent directories as needed." }
    public var parameters: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string"), "description": .string("Absolute path or path relative to the working directory")]),
                "content": .object(["type": .string("string"), "description": .string("Full file contents")]),
            ]),
            "required": .array([.string("path"), .string("content")]),
        ])
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        guard let path = arguments["path"]?.stringValue else {
            throw ToolError.invalidArguments("path is required")
        }
        guard let content = arguments["content"]?.stringValue else {
            throw ToolError.invalidArguments("content is required")
        }
        let url = try workspace.resolve(path)
        if FileManager.default.fileExists(atPath: url.path),
           (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true {
            throw ToolError.failed("not a regular file: \(path)")
        }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(content.utf8)
        try writeAtomically(data, to: url)
        return .text("wrote \(path) (\(data.count) bytes)")
    }
}

public struct EditTool: Tool {
    public let workspace: Workspace

    public init(workspace: Workspace) {
        self.workspace = workspace
    }

    public var name: String { "edit" }

    /// pi's edit arguments (`oldText`, `newText`, alone or in `edits`) as this tool's.
    static func fromPi(_ arguments: JSONValue) -> JSONValue {
        guard case .object(var given) = arguments else { return arguments }
        func renamed(_ fields: [String: JSONValue]) -> [String: JSONValue] {
            var fields = fields
            if fields["old_string"] == nil, let old = fields.removeValue(forKey: "oldText") { fields["old_string"] = old }
            if fields["new_string"] == nil, let new = fields.removeValue(forKey: "newText") { fields["new_string"] = new }
            return fields
        }
        given = renamed(given)
        if case .array(let edits)? = given["edits"] {
            given["edits"] = .array(edits.map { edit in
                guard case .object(let fields) = edit else { return edit }
                return .object(renamed(fields))
            })
        }
        return .object(given)
    }
    public func mutationKey(arguments: JSONValue) -> String? {
        arguments["path"]?.stringValue.flatMap { try? workspace.resolve($0).path }
    }
    public var description: String {
        "Replace exact text in a file. Pass one old_string/new_string pair, or an edits array for several changes in one call. Each old_string must match once unless replace_all is true."
    }
    public var parameters: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "path": .object(["type": .string("string"), "description": .string("Absolute path or path relative to the working directory")]),
                "old_string": .object(["type": .string("string"), "description": .string("Exact text to replace")]),
                "new_string": .object(["type": .string("string"), "description": .string("Replacement text")]),
                "replace_all": .object(["type": .string("boolean"), "description": .string("Replace every occurrence, for renames (default false)")]),
                "edits": .object([
                    "type": .string("array"),
                    "description": .string("Several changes in one call, applied in order"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "old_string": .object(["type": .string("string")]),
                            "new_string": .object(["type": .string("string")]),
                            "replace_all": .object(["type": .string("boolean")]),
                        ]),
                        "required": .array([.string("old_string"), .string("new_string")]),
                    ]),
                ]),
            ]),
            "required": .array([.string("path")]),
        ])
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        // A conversation that moved here from pi writes pi's names for the same fields.
        let arguments = Self.fromPi(arguments)
        guard let path = arguments["path"]?.stringValue else {
            if case .array(let edits) = arguments["edits"], edits.contains(where: { $0["path"] != nil }) {
                throw ToolError.invalidArguments("edit requires one top-level path. Group edits by file and call tools.edit({path, edits}) for each file.")
            }
            throw ToolError.invalidArguments("path is required")
        }
        struct Change { let old: String; let new: String; let all: Bool }
        var changes: [Change] = []
        if case .array(let edits)? = arguments["edits"], !edits.isEmpty {
            for edit in edits {
                guard let old = edit["old_string"]?.stringValue, !old.isEmpty,
                      let new = edit["new_string"]?.stringValue else {
                    throw ToolError.invalidArguments("every edit needs old_string and new_string")
                }
                changes.append(Change(old: old, new: new, all: edit["replace_all"]?.boolValue ?? false))
            }
        } else if let old = arguments["old_string"]?.stringValue, !old.isEmpty,
                  let new = arguments["new_string"]?.stringValue {
            changes = [Change(old: old, new: new, all: arguments["replace_all"]?.boolValue ?? false)]
        } else {
            throw ToolError.invalidArguments("pass old_string and new_string, or an edits array")
        }

        let url = try workspace.resolve(path)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let data = FileManager.default.contents(atPath: url.path) else {
            throw ToolError.failed("not a regular text file: \(path)")
        }

        func checkMatches(_ count: Int, _ change: Change, index: Int, source: String? = nil) throws {
            let label = changes.count == 1 ? "" : "in edit \(index + 1) "
            guard count > 0 else {
                let failure = "old_string was not found \(label)in \(path)."
                // Only quote the on-disk version, never a rolled-back intermediate edit.
                if index == 0, let source, source.utf8.count < 128 * 1024,
                   let newline = change.old.firstIndex(of: "\n") {
                    var anchor = change.old[...newline]
                    if anchor.dropLast().trimmingCharacters(in: .whitespaces).utf8.count < 8 {
                        guard let next = change.old[anchor.endIndex...].firstIndex(of: "\n"),
                              change.old[anchor.endIndex..<next].trimmingCharacters(in: .whitespaces).utf8.count >= 8 else {
                            throw ToolError.failed("\(failure) Read the file and copy the exact text.")
                        }
                        anchor = change.old[...next]
                    }
                    if let start = source.range(of: anchor, options: .literal),
                       source[start.upperBound...].range(of: anchor, options: .literal) == nil {
                        let line = source[..<start.lowerBound].utf8.lazy.filter { $0 == 10 }.count + 1
                        let requested = change.old.utf8.lazy.filter { $0 == 10 }.count + (change.old.hasSuffix("\n") ? 0 : 1)
                        if requested > 12 {
                            // A prefix alone may hide the mismatch in a long replacement.
                            var mismatch = line
                            for (expected, actual) in zip(change.old.utf8, source[start.lowerBound...].utf8) {
                                if expected != actual { break }
                                if actual == 10 { mismatch += 1 }
                            }
                            throw ToolError.failed("\(failure) No edits applied. Unique prefix at line \(line); first difference at line \(mismatch) or end of file. Read around that line.")
                        }
                        let count = requested
                        let excerpt = source[start.lowerBound...].split(separator: "\n", maxSplits: count,
                            omittingEmptySubsequences: false).prefix(count).joined(separator: "\n")
                        if excerpt.utf8.count <= 1024, let quoted = try? JSONEncoder().encode(excerpt), quoted.count <= 1024 {
                            throw ToolError.failed("\(failure) No edits applied. Unique prefix at line \(line); source from that position (JSON): \(String(decoding: quoted, as: UTF8.self))")
                        }
                    }
                }
                throw ToolError.failed("\(failure) Read the file and copy the exact text.")
            }
            guard change.all || count == 1 else {
                throw ToolError.failed("old_string appears \(count) times \(label)in \(path). Include more surrounding text so it matches once, or pass replace_all.")
            }
        }

        func commit(_ bytes: Data, count: Int) throws -> ToolOutput {
            try Task.checkCancellation()
            // Compare final bytes, not String equality, to keep normalization edits.
            guard bytes != data else {
                return .text("unchanged \(path) (edit produced identical bytes)")
            }
            try writeAtomically(bytes, to: url)
            return .text("edited \(path) (\(count) replacement\(count == 1 ? "" : "s"))")
        }

        var bytes = data
        var text: String?
        var total = 0
        for (index, change) in changes.enumerated() {
            try Task.checkCancellation()
            let byteEdit: (edited: Data?, count: Int)?
            if var content = text {
                byteEdit = content.withUTF8 { view in
                    // Only the edited bytes leave this scope, never the borrowed view.
                    guard view.count >= 128 * 1024, let base = view.baseAddress else { return nil }
                    let source = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base),
                                      count: view.count, deallocator: .none)
                    return replaceLargeASCII(source, old: change.old, new: change.new, all: change.all)
                }
            } else {
                byteEdit = replaceLargeASCII(bytes, old: change.old, new: change.new, all: change.all)
            }
            if let byteEdit {
                try checkMatches(byteEdit.count, change, index: index)
                if let edited = byteEdit.edited {
                    bytes = edited
                    text = nil
                    total += byteEdit.count
                    continue
                }
            }

            // Decode the file strictly once. Later byte edits produced valid UTF-8
            // and may have inserted a leading BOM that is part of the edit.
            if text == nil {
                text = index == 0 ? String(data: bytes, encoding: .utf8) : String(decoding: bytes, as: UTF8.self)
                bytes = Data()
            }
            guard let content = text else { throw ToolError.failed("not a regular text file: \(path)") }
            let pieces = content.components(separatedBy: change.old)
            let count = pieces.count - 1
            try checkMatches(count, change, index: index, source: content)
            text = pieces.joined(separator: change.new)
            total += count
        }
        return try commit(text.map { Data($0.utf8) } ?? bytes, count: total)
    }

    // Keep Foundation's matching semantics for CRLF, Unicode, and control bytes.
    private func replaceLargeASCII(_ source: Data, old: String, new: String, all: Bool) -> (edited: Data?, count: Int)? {
        func isPlainASCII(_ byte: UInt8) -> Bool {
            byte == 9 || byte == 10 || (32...126).contains(byte)
        }
        guard source.count >= 128 * 1024, old.utf8.allSatisfy(isPlainASCII) else { return nil }
        let plainASCII = source.withUnsafeBytes { raw in
            let low = SIMD16<UInt8>(repeating: 32)
            let tab = SIMD16<UInt8>(repeating: 9)
            let lf = SIMD16<UInt8>(repeating: 10)
            var offset = 0
            while offset <= raw.count - 16 {
                let block = raw.loadUnaligned(fromByteOffset: offset, as: SIMD16<UInt8>.self)
                let invalidControl = (block .< low) .& (block .!= tab) .& (block .!= lf)
                if any(invalidControl) || block.max() > 126 { return false }
                offset += 16
            }
            return raw[offset...].allSatisfy(isPlainASCII)
        }
        guard plainASCII else { return nil }
        let needle = Data(old.utf8)
        guard let first = source.range(of: needle) else { return (nil, 0) }
        var cursor = first.upperBound
        var count = 1
        if !all {
            // Count the remaining matches for the error without allocating an edited copy.
            while let match = source.range(of: needle, in: cursor..<source.count) {
                count += 1
                cursor = match.upperBound
            }
            if count != 1 { return (nil, count) }
        }
        let inserted = Data(new.utf8)
        if all, inserted.count == needle.count,
           let second = source.range(of: needle, in: cursor..<source.count) {
            // Width and match positions are unchanged. Copy the file once,
            // and keep matching against the original rather than the edited bytes.
            var result = source
            inserted.withUnsafeBytes { replacement in
                result.withUnsafeMutableBytes { destination in
                    func replace(_ match: Range<Int>) {
                        UnsafeMutableRawBufferPointer(rebasing: destination[match]).copyMemory(from: replacement)
                    }
                    replace(first)
                    replace(second)
                    cursor = second.upperBound
                    count = 2
                    while let match = source.range(of: needle, in: cursor..<source.count) {
                        replace(match)
                        cursor = match.upperBound
                        count += 1
                    }
                }
            }
            return (result, count)
        }
        var result = Data()
        result.reserveCapacity(source.count)
        result.append(contentsOf: source[..<first.lowerBound])
        result.append(inserted)
        while all, let match = source.range(of: needle, in: cursor..<source.count) {
            count += 1
            result.append(contentsOf: source[cursor..<match.lowerBound])
            result.append(inserted)
            cursor = match.upperBound
        }
        result.append(contentsOf: source[cursor...])
        return (result, count)
    }
}

/// Content search. Exists so locating a line costs one call and a few hundred
/// bytes instead of reading whole files, which is most of the token bill on a
/// search-heavy task. Needs a child process, so it is not part of an iOS build.
#if os(macOS) || os(Linux)

public struct SearchTool: ToolBatchWideRead {
    private static let previewLimit = 20
    public let workspace: Workspace
    let shouldStop: @Sendable () -> Bool

    public init(workspace: Workspace, shouldStop: @escaping @Sendable () -> Bool = { false }) {
        self.workspace = workspace
        self.shouldStop = shouldStop
    }

    public var name: String { "search" }
    public var isMutating: Bool { false }

    public func alias(_ name: String, arguments: JSONValue) -> ToolAlias? {
        name == "grep" ? ToolAlias(tool: self, arguments: Self.fromGrep(arguments)) : nil
    }

    /// pi's `grep` arguments as this tool's: a literal pattern escaped and a case-insensitive one marked in the pattern
    /// (Rust regex syntax, which rg speaks); its `limit` has no counterpart, as the preview is always short.
    public static func fromGrep(_ arguments: JSONValue) -> JSONValue {
        guard case .object(let given) = arguments else { return arguments }
        var out: [String: JSONValue] = [:]
        for key in ["path", "glob", "context"] { out[key] = given[key] }
        if var pattern = given["pattern"]?.stringValue {
            if given["literal"]?.boolValue == true {
                pattern = String(pattern.flatMap { "\\.+*?()|[]{}^$#&-~".contains($0) ? ["\\", $0] : [$0] })
            }
            if given["ignoreCase"]?.boolValue == true { pattern = "(?i)" + pattern }
            out["pattern"] = .string(pattern)
        }
        return .object(out)
    }
    public var description: String {
        "Search file contents with a regular expression. Reports matching line counts and a preview of up to 20 lines, including context. Use a narrow pattern."
    }
    public var parameters: JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object([
                "pattern": .object(["type": .string("string"), "description": .string("Regular expression to find")]),
                "path": .object(["type": .string("string"), "description": .string("File or directory to search (default the working directory)")]),
                "glob": .object(["type": .string("string"), "description": .string("Only search files matching this glob, e.g. '*.py'")]),
                "context": .object(["type": .string("integer"), "description": .string("Lines of context around each match, default 2, max 6")]),
            ]),
            "required": .array([.string("pattern")]),
        ])
    }

    public func call(arguments: JSONValue) async throws -> ToolOutput {
        try await call(arguments: arguments, context: .silent)
    }

    public func call(arguments: JSONValue, context: ToolContext) async throws -> ToolOutput {
        guard let pattern = arguments["pattern"]?.stringValue, !pattern.isEmpty else {
            throw ToolError.invalidArguments("pattern is required")
        }
        // An empty search scope means the default directory, never an implicit file target.
        let scope = arguments["path"]?.stringValue ?? ""
        let path = scope.isEmpty ? "." : scope
        let target = try workspace.resolve(path)
        let type = try? target.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        guard type?.isRegularFile == true || type?.isDirectory == true else {
            throw ToolError.failed("not a regular file or directory: \(path)")
        }

        let root = workspace.root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        let searchPath = if target.path == root {
            "."
        } else if target.path.hasPrefix(prefix) {
            // A bare "-" makes rg read stdin instead of the file of that name.
            "./" + target.path.dropFirst(prefix.count)
        } else {
            target.path
        }
        let globArguments = arguments["glob"]?.stringValue.map { ["--glob", $0] } ?? []
        #if os(macOS)
        // Several rg processes using their default worker count compete for the same cores.
        let workers = ["--threads", String(min(ProcessInfo.processInfo.activeProcessorCount,
                                               context.parallelLanes > 1 ? 2 : 4))]
        #else
        let workers: [String] = []
        #endif
        var rgArguments = ["--with-filename", "--line-number", "--no-heading", "--color", "never", "--max-columns", "200", "--max-count", String(Self.previewLimit)]
        let requestedContext = arguments["context"]?.intValue
        let contextLines = min(max(requestedContext ?? 2, 0), 6)
        rgArguments += workers + globArguments
        rgArguments += ["--", pattern, searchPath]

        let environment = EnvironmentFilter.sanitized()
        // A preview, fallback, and recount share one budget. Starting another
        // process must not restart the clock for the same tool call.
        let deadline = DispatchTime.now() + .seconds(60)
        func runRG(_ arguments: [String]) async throws -> CommandResult? {
            try Task.checkCancellation()
            if shouldStop() { throw CancellationError() }
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            let result = try await ProcessRunner.run(
                executable: "/usr/bin/env",
                arguments: ["rg"] + arguments,
                cwd: workspace.root,
                environment: environment,
                timeout: Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000,
                shouldStop: shouldStop
            )
            if result.cancelled { throw CancellationError() }
            return result
        }
        func search(withStats: Bool, context: Int) async throws -> CommandResult {
            let contextArguments = context > 0 ? ["--context", String(context)] : []
            guard let result = try await runRG((withStats ? ["--stats"] : []) + contextArguments + rgArguments),
                  !result.timedOut else { throw ToolError.failed("search timed out") }
            return result
        }
        var result = try await search(withStats: true, context: contextLines)
        var output = result.output
        var broadPreview: String?
        if result.exitCode == 0, !output.hasSuffix("\n[output truncated]") {
            if let stats = searchStats(output) {
                output = stats.preview
                // The recount below corrects totals, not the preview. Use the
                // first pass's own count to validate its rows even at the cap.
                if contextLines > 0, stats.lines >= Self.previewLimit, environment["RIPGREP_CONFIG_PATH"] == nil {
                    let preview = truncateMatches(output)
                    if preview.truncated {
                        broadPreview = focusedPreview(output, matches: stats.lines, budget: preview.text.utf8.count + 1,
                                                      pattern: pattern)
                    }
                }
                // Each matching file contributes at least one line. For any
                // one file to have hit --max-count, the remaining matches
                // (above that one per file) must reach the cap minus one.
                if stats.lines - stats.files < Self.previewLimit - 1
                    || (contextLines == 0 && type?.isDirectory == true && environment["RIPGREP_CONFIG_PATH"] == nil
                        && countsFitPerFile(stats.preview, lines: stats.lines, files: stats.files)) {
                    let preview = truncateMatches(output)
                    if requestedContext != nil, contextLines > 0, preview.truncated,
                       stats.lines < Self.previewLimit, environment["RIPGREP_CONFIG_PATH"] == nil,
                       let focused = focusedPreview(output, matches: stats.lines, budget: preview.text.utf8.count + 1) {
                        return .text(matchHeader(lines: stats.lines, files: stats.files, truncated: true)
                                     + "\n" + focused)
                    }
                    // Drop implicit context only when the matching lines fit on their own.
                    if requestedContext == nil, stats.lines < Self.previewLimit, preview.truncated, DispatchTime.now() < deadline {
                        if type?.isRegularFile == true, stats.files == 1, environment["RIPGREP_CONFIG_PATH"] == nil,
                           let matches = singleFileMatches(output, path: searchPath, expectedCount: stats.lines) {
                            try Task.checkCancellation()
                            if shouldStop() { throw CancellationError() }
                            return .text(matchHeader(lines: stats.lines, files: 1, truncated: false)
                                         + "; context omitted to fit preview\n" + matches)
                        }
                        // The retry must not turn an already useful result into a search error.
                        let foreground = try? await search(withStats: true, context: 0)
                        try Task.checkCancellation()
                        if shouldStop() { throw CancellationError() }
                        if let foreground, foreground.exitCode == 0, let matches = searchStats(foreground.output),
                           matches.lines == stats.lines, matches.files == stats.files {
                            let complete = truncateMatches(matches.preview)
                            if !complete.truncated {
                                return .text(matchHeader(lines: matches.lines, files: matches.files, truncated: false)
                                             + "; context omitted to fit preview\n" + complete.text)
                            }
                        }
                    }
                    return .text(matchHeader(lines: stats.lines, files: stats.files,
                                             truncated: preview.truncated || stats.lines > Self.previewLimit)
                                 + "\n" + (broadPreview ?? preview.text))
                }
            } else {
                // Do not expose an unrecognized version's statistics in the preview.
                result = try await search(withStats: false, context: contextLines)
                output = result.output
            }
        }
        switch result.exitCode {
        case 0:
            let counts = try await runRG(
                ["--with-filename", "--count", "--color", "never"] + workers + globArguments + ["--", pattern, searchPath]
            )
            let preview = truncateMatches(output)
            var header = "Matches found; total unavailable" + (preview.truncated ? "; preview truncated" : "")
            if let counts, counts.exitCode == 0, !counts.timedOut, !counts.output.hasSuffix("\n[output truncated]") {
                let lines = counts.output.split(separator: "\n")
                let totals = lines.compactMap { line in
                    line.lastIndex(of: ":").flatMap { Int(line[line.index(after: $0)...]) }
                }
                if !totals.isEmpty, totals.count == lines.count {
                    let total = totals.reduce(0, +)
                    header = matchHeader(lines: total, files: totals.count, truncated: preview.truncated || total > Self.previewLimit)
                }
            }
            return .text(header + "\n" + (broadPreview ?? preview.text))
        case 1:
            return .text("no matches for \(pattern)")
        default:
            throw ToolError.failed("search failed: \(result.output)")
        }
    }

    private func matchHeader(lines: Int, files: Int, truncated: Bool) -> String {
        "\(lines) matching line\(lines == 1 ? "" : "s") in \(files) file\(files == 1 ? "" : "s")"
            + (truncated ? "; preview truncated" : "")
    }

    private func searchStats(_ output: String) -> (preview: String, lines: Int, files: Int)? {
        // rg can preserve a matched line's CR, then add an LF-only footer separator.
        guard let boundary = output.range(of: "\n\n", options: [.backwards, .literal]) else { return nil }
        let footer = output[boundary.upperBound...].split(separator: "\n")
        func count(_ line: Substring, suffix: String) -> Int? {
            line.hasSuffix(suffix) ? Int(line.dropLast(suffix.count)) : nil
        }
        guard footer.count == 8, footer[0].hasSuffix(" matches"),
              let lines = count(footer[1], suffix: " matched lines"), lines > 0,
              let files = count(footer[2], suffix: " files contained matches"), files > 0, files <= lines,
              footer[7].hasSuffix(" seconds total") else { return nil }
        // Keep the last match's LF so a CRLF stays one line separator.
        let lastSeparator = output.index(before: boundary.upperBound)
        return (String(output[..<lastSeparator]), lines, files)
    }

    /// Standard context-free output groups records by file. If every group
    /// is below the cap and the observed line and file counts reconcile with
    /// the footer, the preview did not hide matches. A colon in a filename
    /// may merge prefixes, but then the file count won't reconcile.
    private func countsFitPerFile(_ preview: String, lines: Int, files: Int) -> Bool {
        let bytes = preview.utf8
        guard bytes.count <= 256 * 1024, bytes.last == 10 else { return false }
        var seen: Set<String> = []
        var prior: String?
        var inFile = 0
        var remaining = lines
        for row in bytes.dropLast().split(separator: 10, omittingEmptySubsequences: false) {
            guard row.first == 46 || row.first == 47,
                  let separator = row.firstIndex(of: 58) else { return false }
            let path = String(decoding: row[..<separator], as: UTF8.self)
            let rest = row[row.index(after: separator)...]
            guard let firstDigit = rest.first, (49...57).contains(firstDigit),
                  let boundary = rest.firstIndex(of: 58),
                  rest[..<boundary].allSatisfy({ (48...57).contains($0) }) else { return false }
            if path != prior {
                guard seen.insert(path).inserted else { return false }
                prior = path
                inFile = 0
            }
            inFile += 1
            remaining -= 1
            if inFile >= Self.previewLimit || remaining < 0 { return false }
        }
        return remaining == 0 && seen.count == files
    }

    /// With a known filename, the colon/dash after it distinguishes matches
    /// from context even when the filename itself contains either separator.
    private func singleFileMatches(_ output: String, path: String, expectedCount: Int) -> String? {
        let matchPrefix = path + ":", contextPrefix = path + "-"
        var matches: [Substring] = []
        var previous = 0
        for line in output.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            if line == "--" { continue }
            let separator: Character = line.hasPrefix(matchPrefix) ? ":" : "-"
            if separator == "-", !line.hasPrefix(contextPrefix) { return nil }
            let prefix = separator == ":" ? matchPrefix : contextPrefix
            let fields = line.dropFirst(prefix.count)
            guard let boundary = fields.firstIndex(of: separator),
                  let number = Int(fields[..<boundary]), number > previous else { return nil }
            previous = number
            if separator == ":" { matches.append(line) }
        }
        guard matches.count == expectedCount, matches.reduce(0, { $0 + $1.utf8.count + 1 }) <= 8 * 1024 else { return nil }
        return matches.joined(separator: "\n")
    }

    // Reserve space for hits before spending the remaining rows on requested context.
    // Every normal rg hit contains :line:. If a path or context row also looks
    // like a hit, the count won't reconcile; keep the original preview instead.
    private func focusedPreview(_ output: String, matches: Int, budget: Int, pattern: String = "") -> String? {
        guard output.utf8.count <= 256 * 1024 else { return nil }
        let rows = output.split { $0 == "\n" || $0 == "\r\n" }
        var hits: [Int] = []
        var preferred: [Int] = []
        var terms: [Substring] = []
        if pattern.utf8.count <= 256, pattern.contains("|") {
            terms = pattern.split(separator: "|").prefix(4).filter { $0.wholeMatch(of: /[A-Za-z0-9_ ]+/) != nil }
        }
        for i in rows.indices {
            guard let marker = rows[i].firstMatch(of: /:[0-9]+:/) else { continue }
            hits.append(i)
            guard !terms.isEmpty else { continue }
            let content = rows[i][marker.range.upperBound...]
            let before = terms.count
            terms.removeAll { content.contains($0) }
            if terms.count < before { preferred.append(i) }
        }
        guard hits.count == matches, let last = hits.last, last >= Self.previewLimit else { return nil }
        if matches >= Self.previewLimit {
            // Retain the first context window, then favor subsequent hits.
            guard let first = hits.first else { return nil }
            let leading = min(4, first)
            var selected = Array((first - leading)..<first)
            selected.append(first)
            var used = selected.reduce(0) { $0 + rows[$1].utf8.count + 1 }
            // A rare literal alternative (e.g. "func parse|parse\\(") can be
            // buried under callers. Reserve one existing hit per plain term;
            // rg remains the sole matcher and the preview stays in file order.
            for i in preferred + hits where !selected.contains(i) {
                guard selected.count < Self.previewLimit else { break }
                let bytes = rows[i].utf8.count + 1
                guard used + bytes <= budget else { continue }
                selected.append(i)
                used += bytes
            }
            guard selected.count - leading > hits.prefix(while: { $0 < Self.previewLimit }).count else { return nil }
            return selected.sorted().map { rows[$0] }.joined(separator: "\n")
        }
        var keep = Set(hits)
        var remaining = budget - hits.reduce(0) { $0 + rows[$1].utf8.count + 1 }
        guard remaining >= 0 else { return nil }
        for i in rows.indices where !keep.contains(i) && rows[i] != "--" {
            if keep.count == Self.previewLimit { break }
            let bytes = rows[i].utf8.count + 1
            guard remaining >= bytes else { break }
            remaining -= bytes
            keep.insert(i)
        }
        return keep.sorted().map { rows[$0] }.joined(separator: "\n")
    }

    /// Keeps one broad search from spending the whole context window.
    private func truncateMatches(_ output: String) -> (text: String, truncated: Bool) {
        let limit = Self.previewLimit
        // One extra nonempty line detects clipping without splitting the rest.
        let lines = output.split(maxSplits: limit + 1) { $0 == "\n" || $0 == "\r\n" }
        let budget = 8 * 1024
        var kept: [Substring] = []
        var used = 0
        for line in lines.prefix(limit) {
            used += line.utf8.count + 1
            if used > budget { break }
            kept.append(line)
        }
        return (kept.joined(separator: "\n"), kept.count < lines.count || output.hasSuffix("\n[output truncated]"))
    }
}

#endif
