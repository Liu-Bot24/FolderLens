import Foundation

/// The browsing category of a file, decided from its extension.
/// The extension decides the category only; it does not promise the file decodes.
public enum FileKind: UInt8, Sendable, CaseIterable, Codable {
    case image
    case raw
    case video
    case audio
    case text
    case markdown
    case pdf, word, spreadsheet, slides, csv
    case archive
    case other

    private static let table: [String: FileKind] = {
        var map: [String: FileKind] = [:]
        func add(_ kind: FileKind, _ extensions: String) {
            for ext in extensions.split(separator: " ") { map[String(ext)] = kind }
        }
        add(.image, "jpg jpeg jpe png gif bmp tif tiff webp heic heif avif jxl ico apng")
        add(.raw, "arw srf sr2 cr2 cr3 crw nef nrw raf orf rw2 pef dng srw 3fr iiq erf mef mos x3f")
        add(.video, "mp4 m4v mov mkv avi wmv webm mts m2ts mpg mpeg 3gp flv")
        add(.audio, "mp3 m4a aac flac wav aif aiff ogg opus wma alac caf")
        add(.text, "txt log cs cpp c h py js ts html css toml sql tsv json xml yaml yml ini cfg conf srt ass vtt")
        add(.markdown, "md markdown mdown mkd")
        add(.csv, "csv")
        add(.pdf, "pdf")
        add(.word, "doc docx docm dot dotx rtf odt pages")
        add(.spreadsheet, "xls xlsx xlsm xlsb ods numbers")
        add(.slides, "ppt pptx pptm pps ppsx odp key")
        add(.archive, "zip rar 7z tar gz tgz bz2 xz zst")
        return map
    }()

    public static func of(fileName: String) -> FileKind {
        guard let dot = fileName.lastIndex(of: "."), dot != fileName.startIndex else { return .other }
        let ext = fileName[fileName.index(after: dot)...].lowercased()
        return table[ext] ?? .other
    }

    /// Whether the grid can show a decoded thumbnail for this kind in the first slice.
    public var hasImageThumbnail: Bool { self == .image || self == .raw }
}

public enum Category: String, CaseIterable, Sendable, Codable {
    case images = "图片", media = "图片 + 视频", videos = "视频", audio = "音频"
    case text = "文本文件", pdf = "PDF", word = "Word 文档", sheets = "Excel 表格"
    case slides = "PPT 演示文稿", archives = "压缩文件", all = "全部文件"

    public func includes(_ kind: FileKind) -> Bool {
        switch self {
        case .images: kind.hasImageThumbnail
        case .media: kind.hasImageThumbnail || kind == .video
        case .videos: kind == .video
        case .audio: kind == .audio
        case .text: [.text, .markdown, .csv].contains(kind)
        case .pdf: kind == .pdf
        case .word: kind == .word
        case .sheets: kind == .spreadsheet || kind == .csv
        case .slides: kind == .slides
        case .archives: kind == .archive
        case .all: true
        }
    }
}
