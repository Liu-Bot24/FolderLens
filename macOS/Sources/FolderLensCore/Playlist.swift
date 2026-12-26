import Foundation

public struct PlaylistError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// 原版 MediaTools.Playlist 与 PlaylistFiles：按结果顺序写 M3U8 并加归属标记，
/// 只清理本应用生成、超过 24 小时的列表，用户自己的播放列表不动。
public enum Playlist {
    public static let limit = 10_000
    static let marker = "#FolderLens-Playlist-v1:"

    public struct Batch: Sendable {
        public let url: URL
        public let count: Int
        /// 结果中的位置，从 0 开始。
        public let first: Int
        public let last: Int
    }

    /// `entries` 按结果顺序给出位置和绝对路径。
    public static func write(_ entries: [(index: Int, url: URL)], into directory: URL, now: Date = Date()) throws -> Batch {
        guard let head = entries.first, let tail = entries.last else { throw PlaylistError("该范围没有可播放的视频。") }
        guard entries.count <= limit else { throw PlaylistError("一次最多播放 10,000 个视频，请缩小筛选或选择范围。") }
        var text = "#EXTM3U\n" + marker + String(Int64(now.timeIntervalSince1970)) + "\n"
        for entry in entries {
            let path = entry.url.path
            guard entry.url.isFileURL, path.hasPrefix("/"),
                  !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                throw PlaylistError("播放列表包含无效路径。")
            }
            text += path + "\n"
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let target = directory.appendingPathComponent(name + ".m3u8")
        let temporary = directory.appendingPathComponent(name + ".m3u8.tmp")
        do {
            try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
            guard Transfer.exclusiveRename(temporary, target) == 0 else { throw PlaylistError("无法保存播放列表。") }
        } catch {
            unlink(temporary.path)
            throw error
        }
        return Batch(url: target, count: entries.count, first: head.index, last: tail.index)
    }

    /// 删除本应用生成且超过 24 小时的播放列表，返回删除数量。名称或标记不符的文件保留。
    @discardableResult
    public static func cleanup(_ directory: URL, now: Date = Date()) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names.prefix(10_000) {
            let stem: Substring
            if name.hasSuffix(".m3u8.tmp") { stem = name.dropLast(9) }
            else if name.hasSuffix(".m3u8") { stem = name.dropLast(5) }
            else { continue }
            guard stem.count == 32, stem.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { continue }
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  let handle = FileHandle(forReadingAtPath: path) else { continue }
            let head = (try? handle.read(upToCount: 128)) ?? Data()
            try? handle.close()
            let lines = String(decoding: head, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
            guard lines.count >= 3, lines[0] == "#EXTM3U", lines[1].hasPrefix(marker),
                  let seconds = Int64(lines[1].dropFirst(marker.count)), seconds >= 0,
                  now.timeIntervalSince1970 - Double(seconds) >= 24 * 3600 else { continue }
            if unlink(path) == 0 { removed += 1 }
        }
        return removed
    }
}
