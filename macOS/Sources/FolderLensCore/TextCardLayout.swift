import Foundation

/// 文本和 Markdown 卡片显示多少行、多少字，为此读多少字节（原版 TextThumbnailLayout）。
/// 字号和行高固定，卡片放大时多显示几行和几个字，不放大字；文字框太小时不显示文字，只显示图标。
package struct TextCardLayout: Equatable, Sendable {
    package static let fontSize: Double = 12, lineHeight: Double = 16
    /// 每行至少能放的汉字数。原版默认卡片（144）每行 9 个汉字，比它小的卡片只显示图标；
    /// Mac 默认卡片（132）的文字框每行 8 个汉字，以它为界：默认大小就能看到文档开头，更小时只显示图标。
    package static let minimumPerLine = 8
    package static let minimumLines = 4
    package static let none = TextCardLayout(lines: 0, characters: 0, readBytes: 0)

    package let lines: Int
    /// 最多显示的 UTF-16 字符数：每行按两倍汉字数估算西文。
    package let characters: Int
    /// 从文件开头读的字节数：每个字符最多 4 字节，再加 4 字节放 BOM，按 256 取整，不超过 2048。
    package let readBytes: Int

    private init(lines: Int, characters: Int, readBytes: Int) {
        self.lines = lines
        self.characters = characters
        self.readBytes = readBytes
    }

    /// 文字框的宽和高，单位点。
    package init(width: Double, height: Double) {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { self = .none; return }
        let perLine = Int(min(512, width / Self.fontSize))
        let lines = Int(min(512, height / Self.lineHeight))
        guard perLine >= Self.minimumPerLine, lines >= Self.minimumLines else { self = .none; return }
        let characters = min(512, max(16, perLine * lines * 2))
        self.init(lines: lines, characters: characters, readBytes: min(2048, (characters * 4 + 4 + 255) / 256 * 256))
    }

    /// 卡片上显示的文字：跳过空行，制表符换成两个空格，最多 characters 个 UTF-16 字符，不拆开一个字。
    package func display(_ prefix: String) -> String {
        var text = ""
        var units = 0
        for line in prefix.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if units >= characters { break }
            if line.allSatisfy(\.isWhitespace) { continue }
            if units > 0 {
                if units + 1 >= characters { break }
                text.append("\n")
                units += 1
            }
            var cut = false
            for character in line {
                let piece = character == "\t" ? "  " : String(character)
                let count = piece.utf16.count
                if units + count > characters { cut = true; break }
                text += piece
                units += count
            }
            if cut { break }
        }
        return text
    }
}

/// 卡片读到的文档开头，记着读了多少字节、是否已到文件末尾（原版 SetTextExcerpt）。
package struct TextExcerpt: Equatable, Sendable {
    package let text: String
    package let bytes: Int
    package let atEnd: Bool

    package init(text: String, bytes: Int, atEnd: Bool) {
        self.text = text
        self.bytes = bytes
        self.atEnd = atEnd
    }

    /// 已读的够不够这样大的卡片显示；不够时按 layout.readBytes 重读（原版 NeedsTextExcerpt）。
    package func covers(_ layout: TextCardLayout) -> Bool { atEnd || bytes >= layout.readBytes }

    /// 从文件开头读 bytes 个字节，编码判断和阅读器相同；云端未下载、二进制或无法解码时报错。
    package static func read(_ file: ScannedFile, bytes: Int, cancelled: @escaping () -> Bool) throws -> TextExcerpt {
        try TextSource.excerpt(file, bytes: bytes, cancelled: cancelled)
    }
}
