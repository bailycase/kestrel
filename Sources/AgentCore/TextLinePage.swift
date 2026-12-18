import Foundation

private let vectorPageThreshold = 128 * 1024

/// Spill notices and pages both count LF, including an empty final line.
func utf8LineCount(_ text: String) -> Int {
    if text.utf8.count < vectorPageThreshold {
        return text.utf8.reduce(into: 1) { if $1 == 10 { $0 += 1 } }
    }
    var text = text
    return text.withUTF8 { bytes in
        let raw = UnsafeRawBufferPointer(bytes)
        var count = 1
        var i = 0
        while i <= raw.count - 64 {
            count += countLF(
                raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self),
                raw.loadUnaligned(fromByteOffset: i + 16, as: SIMD16<UInt8>.self),
                raw.loadUnaligned(fromByteOffset: i + 32, as: SIMD16<UInt8>.self),
                raw.loadUnaligned(fromByteOffset: i + 48, as: SIMD16<UInt8>.self)
            )
            i += 64
        }
        for byte in raw[i...] where byte == 10 { count += 1 }
        return count
    }
}

// Keep the vector operations in the scan loop rather than calling once per block.
@inline(__always)
private func countLF(_ a: SIMD16<UInt8>, _ b: SIMD16<UInt8>, _ c: SIMD16<UInt8>, _ d: SIMD16<UInt8>) -> Int {
    let lf = SIMD16<UInt8>(repeating: 10)
    let one = SIMD16<UInt8>(repeating: 1)
    let hits = SIMD16<UInt8>.zero.replacing(with: one, where: a .== lf)
        &+ SIMD16<UInt8>.zero.replacing(with: one, where: b .== lf)
        &+ SIMD16<UInt8>.zero.replacing(with: one, where: c .== lf)
        &+ SIMD16<UInt8>.zero.replacing(with: one, where: d .== lf)
    // The sum is at most 64, even when every byte is LF.
    return Int(hits.wrappedSum())
}

/// Validate the entire file; large files can decode just the returned page.
package func utf8LinePage(_ data: Data, offset: Int, limit: Int, clampToLast: Bool = false)
    -> (text: String?, firstLine: Int, lastLine: Int, totalLines: Int)? {
    if data.count >= vectorPageThreshold {
        if let ascii = data.withUnsafeBytes({
            vectorLinePage($0, offset: offset, limit: limit, validateASCII: true, clampToLast: clampToLast)
        }) {
            return ascii
        }
        #if compiler(>=6.2) && (os(macOS) || os(iOS))
        if #available(macOS 26.0, iOS 26.0, *) {
            return data.withUnsafeBytes { raw in
                do { _ = try UTF8Span(validating: Span<UInt8>(_unsafeBytes: raw)) }
                catch { return nil }
                // Match Foundation: an initial BOM is a signature, not page text.
                let bytes = raw[0] == 0xef && raw[1] == 0xbb && raw[2] == 0xbf
                    ? UnsafeRawBufferPointer(rebasing: raw[3...]) : raw
                return vectorLinePage(bytes, offset: offset, limit: limit, validateASCII: false, clampToLast: clampToLast)
            }
        }
        #endif
    }
    guard var text = String(data: data, encoding: .utf8) else { return nil }
    return textLinePage(&text, offset: offset, limit: limit, clampToLast: clampToLast)
}

private func vectorLinePage(
    _ raw: UnsafeRawBufferPointer, offset: Int, limit: Int, validateASCII: Bool, clampToLast: Bool
)
    -> (text: String?, firstLine: Int, lastLine: Int, totalLines: Int)? {
    // Count LF in 64-byte blocks, optionally checking that each byte is ASCII.
    var i = 0
    var line = 0
    var start = 0
    var end = raw.count
    var lastLFBlock = 0
    let stop = offset.addingReportingOverflow(limit)
    let endLine = stop.overflow ? Int.max : stop.partialValue
    while i <= raw.count - 64 {
        let a = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
        let b = raw.loadUnaligned(fromByteOffset: i + 16, as: SIMD16<UInt8>.self)
        let c = raw.loadUnaligned(fromByteOffset: i + 32, as: SIMD16<UInt8>.self)
        let d = raw.loadUnaligned(fromByteOffset: i + 48, as: SIMD16<UInt8>.self)
        if validateASCII && (a | b | c | d).max() >= 128 { return nil }
        let next = line + countLF(a, b, c, d)
        if clampToLast, next > line { lastLFBlock = i }
        // Only inspect individual offsets in blocks containing a page boundary.
        if (line < offset && offset <= next) || (line < endLine && endLine <= next) {
            for j in i..<(i + 64) where raw[j] == 10 {
                line += 1
                if line == offset { start = j + 1 }
                if line == endLine { end = j }
            }
        }
        line = next
        i += 64
    }
    while i < raw.count {
        let byte = raw[i]
        if validateASCII && byte >= 128 { return nil }
        if byte == 10 {
            if clampToLast { lastLFBlock = i }
            line += 1
            if line == offset { start = i + 1 }
            if line == endLine { end = i }
        }
        i += 1
    }
    let total = line + 1
    guard offset < total else {
        guard clampToLast else { return (nil, total, total, total) }
        // Find the final LF in its block, without scanning the rest of the file again.
        let stop = lastLFBlock + min(64, raw.count - lastLFBlock)
        let lastLF = line == 0 ? nil : raw[lastLFBlock..<stop].lastIndex(of: 10)
        let start = lastLF.map { $0 + 1 } ?? 0
        return (String(decoding: raw[start...], as: UTF8.self), total, total, total)
    }
    let text = String(decoding: raw[start..<end], as: UTF8.self)
    return (text, offset + 1, min(endLine, total), total)
}

/// Returns a page and an exact LF-based line count without allocating skipped lines.
private func textLinePage(
    _ text: inout String, offset: Int, limit: Int, clampToLast: Bool
) -> (text: String?, firstLine: Int, lastLine: Int, totalLines: Int) {
    text.withUTF8 { bytes in
        // The caller already validated UTF-8. LF cannot occur inside a multi-byte scalar.
        if bytes.count >= vectorPageThreshold,
           let page = vectorLinePage(UnsafeRawBufferPointer(bytes), offset: offset, limit: limit,
                                     validateASCII: false, clampToLast: clampToLast) {
            return page
        }
        return textLinePage(bytes, offset: offset, limit: limit, clampToLast: clampToLast)
    }
}

private func textLinePage(
    _ bytes: UnsafeBufferPointer<UInt8>, offset: Int, limit: Int, clampToLast: Bool = false
) -> (text: String?, firstLine: Int, lastLine: Int, totalLines: Int) {
    var line = 0
    var cursor = 0
    var start = 0
    var end = 0
    while true {
        if line == offset { start = cursor }
        let newline = bytes.baseAddress.flatMap { base in
            memchr(base + cursor, 10, bytes.count - cursor).map { UnsafeRawPointer(base).distance(to: $0) }
        }
        if line >= offset, line - offset < limit { end = newline ?? bytes.count }
        line += 1
        guard let newline else { break }
        cursor = newline + 1
    }
    if offset >= line {
        let last = clampToLast ? String(decoding: bytes[cursor...], as: UTF8.self) : nil
        return (last, line, line, line)
    }
    return (String(decoding: bytes[start..<end], as: UTF8.self),
            offset + 1, offset + min(limit, line - offset), line)
}
