import Foundation
import Synchronization

/// 仅在当前阅读会话保留稀疏行号。到达上限后减半采样，避免随文件增长。
package final class LineOffsets: Sendable {
    private struct State: Sendable {
        var offsets: [Int64:Int64] = [:]
        var step: Int64 = 4096
    }
    private let state = Mutex(State())
    package init() {}
    func nearest(_ line: Int64) -> (Int64,Int64)? {
        state.withLock { s in
            guard let key = s.offsets.keys.filter({ $0 <= line }).max(), let p = s.offsets[key] else { return nil }
            return (key,p)
        }
    }
    func add(_ line: Int64, _ p: Int64) {
        state.withLock { s in
            guard line % s.step == 0 else { return }
            if s.offsets.count >= 4096 {
                s.step *= 2
                let step = s.step
                s.offsets = s.offsets.filter { $0.key % step == 0 }
            }
            s.offsets[line] = p
        }
    }
}

package enum TextCodec: String, CaseIterable, Sendable {
    case auto = "自动", utf8 = "UTF-8", le = "UTF-16 LE", be = "UTF-16 BE", gb = "GB18030"
    var encoding: String.Encoding {
        switch self {
        case .auto, .utf8: .utf8
        case .le: .utf16LittleEndian
        case .be: .utf16BigEndian
        case .gb: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        }
    }
}

package struct TextPage: Sendable {
    package let text: String
    package let start, end, size: Int64
    package let codec: TextCodec
    package let first: Int64
    package var highlight = NSRange(location: 0, length: 0)
    package var hitEnd: Int64?
}

/// 原版“查找全部”的一处匹配：字节位置和长度、UTF-16 长度及从匹配处起最多 120 个字符的摘录。
package struct TextMatch: Sendable, Equatable {
    package let offset: Int64
    package let length: Int64
    package let units: Int
    package let preview: String
}

package struct ReadingError: LocalizedError {
    let reason: String
    package init(_ reason: String) { self.reason = reason }
    package var errorDescription: String? { reason }
}

/// 每个后台操作独占文件句柄。所有位置都从文件首字节开始计算，含 BOM。
package final class TextSource {
    private let autoFallback: Bool
    private let handle: FileHandle
    package let size: Int64
    package private(set) var first: Int64 = 0
    package private(set) var codec: TextCodec
    private let cancelled: () -> Bool
    private static let block = 32768
    private var wide: Bool { codec == .le || codec == .be }

    package convenience init(_ file: ScannedFile, _ requested: TextCodec = .auto,
                             cancelled: @escaping () -> Bool = { Task.isCancelled }) throws {
        try self.init(opening: file, requested, cancelled: cancelled)
        try detect(read(0, 65536))
    }

    private init(opening file: ScannedFile, _ requested: TextCodec, cancelled: @escaping () -> Bool) throws {
        try MediaInfo.checkLocal(file)
        autoFallback = requested == .auto
        self.cancelled = cancelled
        handle = try FileHandle(forReadingFrom: file.url)
        size = Int64(try handle.seekToEnd())
        codec = requested
    }

    /// 卡片只读一次，编码探测、BOM 和正文共用同一批字节，不先读取阅读器的 64 KiB 样本。
    static func excerpt(_ file: ScannedFile, bytes: Int, cancelled: @escaping () -> Bool) throws -> TextExcerpt {
        guard (4...2048).contains(bytes) else { throw ReadingError("卡片读取字节数超出范围") }
        let source = try TextSource(opening: file, .auto, cancelled: cancelled)
        let sample = try source.read(0, bytes)
        try source.detect(sample)
        let eof = sample.count == source.size
        let body = Array(sample.dropFirst(Int(source.first)))
        let count = try source.complete(body, eof: eof)
        return TextExcerpt(text: try source.decode(body.prefix(count)), bytes: sample.count, atEnd: eof)
    }

    private func detect(_ sample: [UInt8]) throws {
        let requested = codec
        for (encoding, mark): (TextCodec, [UInt8]) in [(.utf8,[239,187,191]),(.le,[255,254]),(.be,[254,255])] {
            if sample.starts(with: mark), requested == .auto || requested == encoding {
                codec = encoding
                first = Int64(mark.count)
                break
            }
        }
        if codec == .auto {
            codec = .utf8
            let n = try complete(sample, eof: size == sample.count)
            if String(validating: sample.prefix(n), as: UTF8.self) == nil { codec = .gb }
        }
        if !wide && sample.prefix(8192).contains(0) { throw ReadingError("文件可能是二进制，无法作为文本阅读") }
    }

    private func read(_ offset: Int64, _ length: Int) throws -> [UInt8] {
        if cancelled() { throw CancellationError() }
        let n = min(length, Int(size - offset))
        guard n > 0 else { return [] }
        return try autoreleasepool {
            try handle.seek(toOffset: UInt64(offset))
            guard let bytes = try handle.read(upToCount: n), bytes.count == n else {
                throw ReadingError("文件已变化或无法完整读取")
            }
            return Array(bytes)
        }
    }

    private func word(_ bytes: [UInt8], _ i: Int) -> Int {
        let a = Int(bytes[i]), b = Int(bytes[i+1])
        return codec == .le ? a + 256*b : 256*a + b
    }

    private func length(_ bytes: [UInt8], _ i: Int) -> Int {
        if wide {
            return i+1 < bytes.count && (0xd800...0xdbff).contains(word(bytes,i)) ? 4 : 2
        }
        let c = bytes[i]
        if c < 128 { return 1 }
        if codec == .gb { return i+1 < bytes.count && (48...57).contains(bytes[i+1]) ? 4 : 2 }
        return c < 224 ? 2 : c < 240 ? 3 : 4
    }

    private func complete(_ bytes: [UInt8], eof: Bool) throws -> Int {
        if eof { return bytes.count }
        if wide {
            let n = bytes.count & ~1
            return n >= 2 && (0xd800...0xdbff).contains(word(bytes,n-2)) ? n-2 : n
        }
        if codec == .utf8 {
            var i = bytes.count - 1
            while i > 0, bytes[i] & 0xc0 == 0x80 { i -= 1 }
            return i >= 0 && i + length(bytes,i) > bytes.count ? i : bytes.count
        }
        var i = 0
        while i < bytes.count {
            let next = i + length(bytes,i)
            if next > bytes.count { break }
            i = next
        }
        return i
    }

    private func aligned(_ position: Int64) throws -> Int64 {
        let pos = max(first, min(position, size))
        if pos == size || pos == first { return pos }
        if wide {
            let p = pos & ~1
            let b = try read(p,2)
            return p > first && b.count == 2 && (0xdc00...0xdfff).contains(word(b,0)) ? p-2 : p
        }
        if codec == .utf8 {
            let start = max(first, pos-3)
            let b = try read(start, Int(pos-start)+1)
            var i = b.count-1
            while i > 0 && b[i] & 0xc0 == 0x80 { i -= 1 }
            return start + Int64(i)
        }
        // GB 尾字节也可能是首字节。回溯到不可能成为尾字节的 ASCII，再向前解析。
        var p = pos
        while p > first {
            let start = max(first, p-32768)
            let b = try read(start, Int(p-start))
            if let i = b.indices.last(where: { i in
                let c = b[i]
                return c < 48 || (58...63).contains(c) || c == 127 ||
                    (i > 0 && b[i-1] < 128 && (64...126).contains(c))
            }) {
                p = start + Int64(i+1)
                break
            }
            p = start
        }
        while p < pos {
            let b = try read(p, min(32768, Int(pos-p)))
            let n = try complete(b, eof: false)
            if n == 0 { break }
            p += Int64(n)
        }
        return p
    }

    private func decode(_ bytes: ArraySlice<UInt8>) throws -> String {
        if codec == .utf8, let s = String(validating: bytes, as: UTF8.self) { return s }
        if codec != .utf8, let s = String(data: Data(bytes), encoding: codec.encoding) { return s }
        throw ReadingError("无法按 \(codec.rawValue) 解码，请切换编码")
    }

    private func chunk(_ p: Int64, _ count: Int) throws -> (TextPage, [UInt8]) {
        let b = try read(p, min(1048576, max(1,count)))
        let n = try complete(b, eof: p+Int64(b.count) == size)
        let text: String
        do { text = try decode(b.prefix(n)) }
        catch where autoFallback && first == 0 && codec == .utf8 {
            codec = .gb
            // 反向读取的右端固定。GB18030 的起点可能比 UTF-8 预判早 1～3 字节。
            let start = try aligned(p)
            return try chunk(start,min(count,1048576) + Int(p-start))
        }
        return (TextPage(text: text, start: p, end: p+Int64(n), size: size, codec: codec, first: first), b)
    }

    package func page(at offset: Int64 = 0, count: Int = 32768) throws -> TextPage {
        guard (0...size).contains(offset) else { throw ReadingError("字节位置超出文件范围") }
        return try chunk(aligned(offset), max(4,count)).0
    }

    package func previous(before end: Int64) throws -> TextPage {
        guard end > first && end <= size else { throw ReadingError("已到达文件开头") }
        let p = try aligned(end-32768)
        return try chunk(p, Int(end-p)).0
    }

    package func line(_ number: Int64, offsets: LineOffsets? = nil) throws -> TextPage {
        guard number > 0 else { throw ReadingError("行号从 1 开始") }
        var p = first, line: Int64 = 1, cr = false
        var atStart = true
        if let entry = offsets?.nearest(number) { (line,p) = entry }
        while p < size {
            let b = try read(p, 65536)
            for i in stride(from: 0, to: b.count-(wide ? 1 : 0), by: wide ? 2 : 1) {
                let c = wide ? word(b,i) : Int(b[i])
                if cr && c == 10 { cr = false; continue }
                if line == number { return try page(at: p+Int64(i)) }
                if atStart && line % 4096 == 0 { offsets?.add(line,p+Int64(i)) }
                cr = c == 13
                atStart = cr || c == 10
                if atStart { line += 1 }
            }
            p += Int64(b.count)
        }
        if line == number { return try page(at: size) }
        throw ReadingError("行号超出文件范围")
    }

    // 用原始字节走过匹配前的 UTF-16 单元，不依赖重新编码的规范化结果。
    private func offset(_ units: Int, bytes: [UInt8], text: NSString) throws -> Int {
        if wide { return units*2 }
        if codec == .utf8 { return text.substring(to: units).utf8.count }
        var i = 0, j = 0
        while j < units && i < bytes.count {
            i += length(bytes,i)
            j += (0xd800...0xdbff).contains(text.character(at: j)) ? 2 : 1
        }
        guard j == units else { throw ReadingError("无法定位字符") }
        return i
    }

    /// 原版“查找下一处”：查到文末仍没有时，从文档开头继续查到起点。
    package func findNext(_ term: String, from start: Int64, exact: Bool) throws -> (page: TextPage, wrapped: Bool)? {
        if let hit = try find(term, from: start, backward: false, exact: exact) { return (hit, false) }
        guard start > first, let hit = try find(term, from: first, backward: false, exact: exact, until: start) else { return nil }
        return (hit, true)
    }

    /// until 只用于向前查找：只接受起点在它之前的匹配。
    package func find(_ term: String, from start: Int64, backward: Bool, exact: Bool, until: Int64? = nil) throws -> TextPage? {
        guard !term.isEmpty, term.utf16.count <= 4096 else { throw ReadingError("请输入 1 至 4096 个字符") }
        var cursor = try aligned(start)
        let overlap = term.utf16.count*4+8
        let options: NSString.CompareOptions = exact ? [.literal] : [.literal,.caseInsensitive]
        let limit = min(size, until ?? size)
        while backward ? cursor > first : cursor < limit {
            let match = try autoreleasepool { () throws -> TextPage? in
                let p = backward ? try aligned(max(first,cursor-Int64(Self.block+overlap))) : cursor
                let (window,b) = try chunk(p, backward ? Int(cursor-p) : Self.block+overlap)
                let s = window.text as NSString
                let hit = s.range(of: term, options: backward ? options.union(.backwards) : options)
                if hit.location != NSNotFound {
                    let a = try offset(hit.location, bytes: b, text: s)
                    if !backward, window.start+Int64(a) >= limit { cursor = size; return nil }
                    let z = try offset(NSMaxRange(hit), bytes: b, text: s)
                    var result = try chunk(window.start+Int64(a), Self.block).0
                    result.highlight = NSRange(location: 0, length: hit.length)
                    result.hitEnd = window.start+Int64(z)
                    return result
                }
                if backward {
                    if window.start == first { cursor = first; return nil }
                    cursor = try aligned(window.start+Int64(overlap))
                } else {
                    if window.end == size { cursor = size; return nil }
                    cursor = window.start + Int64(try complete(Array(b.prefix(Self.block)), eof: false))
                }
                return nil
            }
            if let match { return match }
        }
        return nil
    }

    /// 原版“查找全部”的一个窗口：从 start 起读一段，返回起点落在本段的全部匹配（含重叠），
    /// 最多 room 处；next 为下一段的起点，到文末时等于 size。
    package func matches(_ term: String, from start: Int64, exact: Bool, room: Int) throws -> (hits: [TextMatch], next: Int64) {
        guard !term.isEmpty, term.utf16.count <= 4096 else { throw ReadingError("请输入 1 至 4096 个字符") }
        let cursor = try aligned(max(first, start))
        guard cursor < size, room > 0 else { return ([], size) }
        let span = Self.block*2
        let (window, b) = try chunk(cursor, span + term.utf16.count*4+8)
        let last = window.end == size
        let next = last ? size : window.start + Int64(try complete(Array(b.prefix(span)), eof: false))
        let s = window.text as NSString
        let options: NSString.CompareOptions = exact ? [.literal] : [.literal,.caseInsensitive]
        var hits: [TextMatch] = []
        var units = 0, bytes = 0, location = 0
        // 匹配按位置递增，字节位置从上一处接着数，不必每处从窗口开头重算。
        func advance(to target: Int) throws -> Int {
            if wide { return target*2 }
            if codec == .utf8 {
                bytes += s.substring(with: NSRange(location: units, length: target-units)).utf8.count
                units = target
                return bytes
            }
            while units < target && bytes < b.count {
                bytes += length(b, bytes)
                units += (0xd800...0xdbff).contains(s.character(at: units)) ? 2 : 1
            }
            guard units == target else { throw ReadingError("无法定位字符") }
            return bytes
        }
        while hits.count < room && location < s.length {
            if cancelled() { throw CancellationError() }
            let hit = s.range(of: term, options: options, range: NSRange(location: location, length: s.length-location))
            if hit.location == NSNotFound { break }
            let offset = window.start + Int64(try advance(to: hit.location))
            if !last && offset >= next { break }
            let matched = s.substring(with: hit)
            let count = wide ? hit.length*2 : codec == .utf8 ? matched.utf8.count : matched.data(using: codec.encoding)?.count ?? hit.length
            var n = min(120, s.length-hit.location)
            if n > 0, hit.location+n < s.length, (0xd800...0xdbff).contains(s.character(at: hit.location+n-1)) { n -= 1 }
            hits.append(TextMatch(offset: offset, length: Int64(count), units: hit.length,
                                  preview: s.substring(with: NSRange(location: hit.location, length: n))))
            location = hit.location + 1
        }
        return (hits, next)
    }

    /// 原版全文复制：从头读到尾，最多约 800 万个字符（16 MiB 字符数据）。
    package func document(limit: Int = 8*1048576, progress: (Int64) -> Void = { _ in }) throws -> String {
        var text = "", units = 0, p = first
        while p < size {
            let page = try chunk(p, 1048576).0
            units += page.text.utf16.count
            guard units <= limit else { throw ReadingError("全文超过复制上限（约 800 万个字符），请分段复制。") }
            text += page.text
            guard page.end > p else { throw ReadingError("文本读取未前进，已停止复制。") }
            p = page.end
            progress(p)
        }
        return text
    }

    package func markdown() throws -> String {
        guard size <= 8*1048576 else { throw ReadingError("超过 8 MiB，仅显示原文") }
        var s = "", p = first
        while p < size {
            let page = try chunk(p, 65536).0
            s += page.text
            p = page.end
        }
        var lines = 1
        for c in s where c.isNewline {
            lines += 1
            if lines > 50000 { throw ReadingError("超过 5 万行，仅显示原文") }
        }
        return s
    }
}
