import AppKit
import FolderLensCore

/// 文本卡片读到的：文档开头，或读不了的原因（二进制、无法解码、已变化等），不把读不了当成空文件。
enum TextCardState: Equatable {
    case read(TextExcerpt)
    case failed(String)

    var excerpt: TextExcerpt? { if case .read(let excerpt) = self { excerpt } else { nil } }
}

/// 网格里文本和 Markdown 卡片的文档开头（原版 MainWindow.TextThumbnails）：只为可见卡片读，一次读一个文件；
/// 读过的（包括读不了的）按文件大小和修改时间记住，离屏最多留 128 份；卡片放大到要更多字时才再读。
@MainActor
final class TextExcerpts {
    static let offscreenLimit = 128

    private struct Entry {
        let identity: String?
        let size: Int64?
        let modified: Date?
        let state: TextCardState

        func matches(_ file: ScannedFile) -> Bool {
            identity == file.identity && size == file.byteSize && modified == file.modified
        }
    }
    private var entries: [String: Entry] = [:]
    /// 最近用过的在后面。
    private var order: [String] = []
    private var waiting: [UUID: (TextCardState) -> Void] = [:]
    private let visible: @MainActor () -> Set<String>
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "FolderLens.TextExcerpts"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// 已排队、还没回到主线程的读取。
    private(set) var pending = 0
    /// 验证用：每次真正读文件时请求的字节数（原版 verifyTextExcerptRead）。
    var onRead: ((Int) -> Void)?

    /// visible：当前可见卡片的文件路径，淘汰时不动它们。
    init(visible: @escaping @MainActor () -> Set<String>) {
        self.visible = visible
    }

    var count: Int { entries.count }

    func clear() {
        entries.removeAll()
        order.removeAll()
    }

    /// 这个文件读过的结果；文件大小或修改时间变了就作废。
    func cached(_ file: ScannedFile) -> TextCardState? {
        let path = file.url.path
        guard let entry = entries[path] else { return nil }
        guard entry.matches(file) else {
            entries[path] = nil
            order.removeAll { $0 == path }
            return nil
        }
        touch(path)
        return entry.state
    }

    /// 在后台读文件开头 bytes 个字节；取消后不再回调。
    func request(_ file: ScannedFile, bytes: Int, then done: @escaping (TextCardState) -> Void) -> CancellationFlag {
        let flag = CancellationFlag()
        let token = UUID()
        waiting[token] = done
        pending += 1
        queue.addOperation { [weak self] in
            var state: TextCardState?
            if !flag.isSet {
                do { state = .read(try TextExcerpt.read(file, bytes: bytes) { flag.isSet }) }
                catch is CancellationError {}
                catch { state = .failed((error as? LocalizedError)?.errorDescription ?? "无法读取文本") }
            }
            Task { @MainActor [weak self, state] in self?.deliver(token, file, bytes, state, flag) }
        }
        return flag
    }

    private func deliver(_ token: UUID, _ file: ScannedFile, _ bytes: Int, _ state: TextCardState?, _ flag: CancellationFlag) {
        pending -= 1
        let done = waiting.removeValue(forKey: token)
        guard !flag.isSet, let state else { return }
        onRead?(state.excerpt?.bytes ?? bytes)
        store(file, state)
        done?(state)
    }

    /// 记下读到的结果；同一版本已有读得更多的开头就不换。
    func store(_ file: ScannedFile, _ state: TextCardState) {
        let path = file.url.path
        if let old = entries[path], old.matches(file),
           let had = old.state.excerpt, let now = state.excerpt, had.bytes > now.bytes, !now.atEnd {
            touch(path)
            return
        }
        entries[path] = Entry(identity: file.identity, size: file.byteSize, modified: file.modified, state: state)
        touch(path)
        trim()
    }

    private func touch(_ path: String) {
        if order.last == path { return }
        order.removeAll { $0 == path }
        order.append(path)
    }

    /// 离屏的最多留 offscreenLimit 份，先丢最久没用的；可见卡片的不丢。
    func trim() {
        guard entries.count > Self.offscreenLimit else { return }
        let shown = visible()
        var excess = entries.keys.count(where: { !shown.contains($0) }) - Self.offscreenLimit
        guard excess > 0 else { return }
        var kept: [String] = []
        for path in order {
            if excess > 0 && !shown.contains(path) {
                entries[path] = nil
                excess -= 1
            } else {
                kept.append(path)
            }
        }
        order = kept
    }
}

/// 排好的卡片文字：字号固定，按词换行，最多 maxLines 行，放不下时最后一行末尾加省略号
/// （原版 TextWrapping=Wrap、TextTrimming=CharacterEllipsis、MaxLines）。排版比画字贵得多，排好后缓存。
@MainActor
struct ExcerptLines {
    static let font = NSFont.systemFont(ofSize: TextCardLayout.fontSize)
    let lines: [CTLine]
    /// 显示的文字（已按卡片大小截短）。
    let text: String
    let truncated: Bool

    private static func attributed(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
    }

    init(_ text: String, width: CGFloat, maxLines: Int) {
        self.text = text
        let string = Self.attributed(text)
        let units = text as NSString
        let length = units.length
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        var lines: [CTLine] = []
        var starts: [Int] = []
        var start = 0
        while start < length && lines.count < maxLines {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
            guard count > 0 else { break }
            // 换行符留在上一行的范围里，不画。
            var shown = count
            while shown > 0, let scalar = Unicode.Scalar(units.character(at: start + shown - 1)),
                  CharacterSet.newlines.contains(scalar) { shown -= 1 }
            lines.append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: shown)))
            starts.append(start)
            start += count
        }
        var truncated = false
        if start < length, let last = starts.last {
            // 最后一行之后还有字：把这一段剩下的字接上省略号，截到一行宽。
            let rest = NSRange(location: last, length: length - last)
            let breakAt = units.rangeOfCharacter(from: .newlines, range: rest).location
            let end = breakAt == NSNotFound ? length : breakAt
            let paragraph = units.substring(with: NSRange(location: last, length: end - last))
            let wrapped = end > last + CTLineGetStringRange(lines[lines.count - 1]).length
            let tail = CTLineCreateWithAttributedString(Self.attributed(wrapped ? paragraph : paragraph + "…"))
            let ellipsis = CTLineCreateWithAttributedString(Self.attributed("…"))
            lines[lines.count - 1] = CTLineCreateTruncatedLine(tail, Double(width), .end, ellipsis) ?? tail
            truncated = true
        }
        self.lines = lines
        self.truncated = truncated
    }
}
