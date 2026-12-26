import Foundation
import Testing
@testable import FolderLensCore

/// 文本卡片（原版 TextThumbnailLayout、ReadExcerpt）：显示多少行多少字、读多少字节、怎样截字，以及读开头。
struct TextCardLayoutTests {
    typealias Tree = DirectoryScannerTests.TempTree

    func file(_ root: URL, _ name: String, _ data: Data) throws -> ScannedFile {
        let url = root.appendingPathComponent(name, isDirectory: false)
        try data.write(to: url)
        return ScannedFile(url: url, relativePath: name, name: name, kind: .of(fileName: name),
                           byteSize: Int64(data.count), modified: Date())
    }

    /// 原版卡片的文字框（宽减 34，高为缩略图高减 26）代进来，行数、字数、字节数与原版公式一致。
    @Test func originalBoxesGiveTheOriginalNumbers() {
        for width in [144.0, 160, 200, 240, 300, 320] {
            let thumb = (width * 0.68).rounded()
            let lines = max(1, Int((thumb - 26) / 16))
            let characters = min(512, max(16, Int((width - 34) / 12) * lines * 2))
            let bytes = min(2048, (characters * 4 + 4 + 255) / 256 * 256)
            let layout = TextCardLayout(width: width - 34, height: thumb - 26)
            #expect(layout.lines == lines && layout.characters == characters && layout.readBytes == bytes, "\(width)")
        }
    }

    /// Mac 卡片：默认大小（文字框 96）显示文字，再小一点只显示图标；放大只多读，字数和字节有上限。
    @Test func macCardsShowTextFromTheDefaultSizeUp() {
        #expect(TextCardLayout(width: 95, height: 95) == .none)
        #expect(TextCardLayout(width: 200, height: 63) == .none)
        #expect(TextCardLayout(width: .nan, height: 200) == .none)
        let small = TextCardLayout(width: 96, height: 96)
        #expect(small.lines == 6 && small.characters == 96 && small.readBytes == 512)
        var last = 0
        for side in stride(from: 96.0, through: 400, by: 4) {
            let layout = TextCardLayout(width: side, height: side)
            #expect(layout.readBytes >= last && layout.readBytes <= 2048 && layout.characters <= 512)
            last = layout.readBytes
        }
        #expect(TextCardLayout(width: 264, height: 264).readBytes == 2048)
    }

    @Test func displaySkipsBlankLinesAndKeepsTheBudget() {
        let layout = TextCardLayout(width: 108, height: 108)
        let content = "文字摘录示例\n\n  \n在文件列表中，直接查看文档开头。\r\n\t缩进的一行\n"
        let shown = layout.display(content)
        #expect(shown == "文字摘录示例\n在文件列表中，直接查看文档开头。\n  缩进的一行")
        let long = String(repeating: content, count: 200)
        let cut = layout.display(long)
        #expect(cut.utf16.count <= layout.characters && cut.utf16.count >= layout.characters - 1)
        #expect(!cut.split(separator: "\n", omittingEmptySubsequences: false).contains { $0.allSatisfy(\.isWhitespace) })
        #expect(TextCardLayout.none.display(content).isEmpty)
        #expect(layout.display(" \n\t\n").isEmpty)
    }

    /// 截到上限时不拆开一个字：代理对、组合字符整个留下或整个去掉。
    @Test func displayNeverSplitsACharacter() {
        let layout = TextCardLayout(width: 96, height: 96)
        for pad in 0..<4 {
            let text = String(repeating: "a", count: layout.characters - 1 - pad) + String(repeating: "👩‍👩‍👧", count: 4)
            let shown = layout.display(text)
            #expect(shown.utf16.count <= layout.characters)
            #expect(shown.unicodeScalars.allSatisfy { $0 != "\u{FFFD}" })
            #expect(shown.hasPrefix(String(repeating: "a", count: layout.characters - 1 - pad)))
            #expect(shown.count == layout.characters - 1 - pad || shown.last == "👩‍👩‍👧")
        }
    }

    @Test func readsTheStartInTheReadersEncodings() throws {
        let tree = try Tree()
        let body = String(repeating: "在文件列表中，直接查看文档开头。English 123\n", count: 400)
        let utf8 = try file(tree.root, "notes.txt", Data(body.utf8))
        let start = try TextExcerpt.read(utf8, bytes: 512) { false }
        #expect(!start.atEnd && start.bytes == 512 && start.text.utf8.count <= 512 && body.hasPrefix(start.text))
        #expect(start.text.utf8.count >= 509)
        #expect(start.covers(TextCardLayout(width: 108, height: 108)))
        #expect(!start.covers(TextCardLayout(width: 264, height: 264)))
        let short = try file(tree.root, "readme.md", Data("# 项目使用说明\n\n正文".utf8))
        let whole = try TextExcerpt.read(short, bytes: 2048) { false }
        #expect(whole.atEnd && whole.text == "# 项目使用说明\n\n正文" && whole.covers(TextCardLayout(width: 400, height: 400)))
        let le = try file(tree.root, "le.txt", Data([0xff, 0xfe]) + "宽字符".data(using: .utf16LittleEndian)!)
        #expect(try TextExcerpt.read(le, bytes: 512) { false }.text == "宽字符")
        let gb = try file(tree.root, "gb.txt", "前言 中文".data(using: TextCodec.gb.encoding)!)
        #expect(try TextExcerpt.read(gb, bytes: 512) { false }.text == "前言 中文")
        let empty = try file(tree.root, "empty.txt", Data())
        let nothing = try TextExcerpt.read(empty, bytes: 512) { false }
        #expect(nothing.atEnd && nothing.text.isEmpty)
    }

    @Test func detectionAndBodyShareTheReadBudget() throws {
        let tree = try Tree()
        // 第 513 个字节才有 NUL，512 字节的卡片不应探测到它。
        let bytes = Data([0xef, 0xbb, 0xbf]) + Data(repeating: 65, count: 509) + Data([0])
        let f = try file(tree.root, "bounded.txt", bytes)
        let prefix = try TextExcerpt.read(f, bytes: 512) { false }
        #expect(prefix.text == String(repeating: "A", count: 509))
        #expect(prefix.bytes == 512 && !prefix.atEnd)
        #expect(throws: ReadingError.self) { try TextExcerpt.read(f, bytes: 1024) { false } }
        #expect(throws: ReadingError.self) { try TextExcerpt.read(f, bytes: 2049) { false } }
        let exact = try file(tree.root, "short.txt", Data("短".utf8))
        #expect(try TextExcerpt.read(exact, bytes: 512) { false }.bytes == 3)
        let wide = try file(tree.root, "wide.txt", Data([255, 254]) + "a🌙".data(using: .utf16LittleEndian)!)
        let partial = try TextExcerpt.read(wide, bytes: 6) { false }
        #expect(partial.text == "a" && !partial.atEnd)
    }

    /// 二进制、云端未下载、取消时报错，不当成空文件。
    @Test func unreadableFilesThrow() throws {
        let tree = try Tree()
        let binary = try file(tree.root, "binary.txt", Data([0x41, 0, 0x42, 0x43]))
        #expect(throws: ReadingError.self) { try TextExcerpt.read(binary, bytes: 512) { false } }
        var cloud = try file(tree.root, "cloud.txt", Data("text".utf8))
        cloud.placeholder = true
        #expect(throws: (any Error).self) { try TextExcerpt.read(cloud, bytes: 512) { false } }
        let plain = try file(tree.root, "plain.txt", Data("text".utf8))
        #expect(throws: CancellationError.self) { try TextExcerpt.read(plain, bytes: 512) { true } }
    }
}
