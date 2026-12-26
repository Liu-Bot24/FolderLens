import Foundation
import GRDB
import ImageIO
import Synchronization

package enum FilterField: String, Codable, Sendable, CaseIterable {
    /// 原版高级筛选“占用空间（字节）”；扫描时已读到，不需要读取文件内容。
    case allocated = "占用空间（字节）"
    case width = "宽度", height = "高度", long = "长边", short = "短边", pixels = "像素数", ratio = "宽高比"
    case duration = "时长（毫秒）", fps = "帧率", video = "视频编码", audio = "音频编码"
    case created = "创建日期", shot = "拍摄日期"
    package var date: Bool { self == .created || self == .shot }
    package var codec: Bool { self == .video || self == .audio }
    package func visible(_ category: Category) -> Bool {
        if category == .all || self == .created || self == .allocated { return true }
        switch self {
        case .duration, .audio: return [.media,.videos,.audio].contains(category)
        case .fps, .video: return [.media,.videos].contains(category)
        case .shot: return [.media,.images].contains(category)
        default: return [.images,.media,.videos].contains(category)
        }
    }
    var sql: String {
        switch self {
        case .allocated: "allocated"
        case .width: "mw"
        case .height: "mh"
        case .long: "max(mw,mh)"
        case .short: "min(mw,mh)"
        case .pixels: "mw*mh"
        case .ratio: "(1.0*mw/mh)"
        case .duration: "milliseconds"
        case .fps: "rate"
        case .video: "vcodec"
        case .audio: "acodec"
        case .created: "created"
        case .shot: "shot"
        }
    }
}

package struct Bounds: Codable, Sendable, Equatable {
    package var low, high: Double?
    package var choices: Set<String> = []
    package init(_ low: Double? = nil, _ high: Double? = nil, choices: Set<String> = []) {
        self.low = low; self.high = high; self.choices = choices
    }
    package func validate(_ field: FilterField) throws {
        guard [low,high].compactMap({ $0 }).allSatisfy({ $0.isFinite && (field.date || $0 >= 0) }),
              choices.count <= 64 else { throw ReadingError("请检查\(field.rawValue)的输入") }
        if let low, let high, low > high || (field.date && low == high) {
            throw ReadingError("\(field.rawValue)范围有误")
        }
    }
}

package struct Attributes: Sendable {
    var width, height, fps, milliseconds, shot: Double?
    var video, audio: String?
    /// 与查看器相同的判断：GIF、PNG、APNG、WebP 且多于一帧。
    var animated: Bool?
    private static let slots = DispatchSemaphore(value: 2)

    package static let active = Atomic<Int>(0)
    static func probe(_ file: ScannedFile, cancelled: () -> Bool) -> Attributes {
        active.wrappingAdd(1,ordering:.relaxed)
        defer { active.wrappingSubtract(1,ordering:.relaxed) }
        var value = Attributes()
        if file.kind.hasImageThumbnail, let source = CGImageSourceCreateWithURL(file.url as CFURL, nil) {
            if let image = image(source, url: file.url) { value = image }
        } else if file.kind == .audio || file.kind == .video {
            let result = Mutex(Attributes())
            let done = DispatchSemaphore(value: 0)
            let deadline = DispatchTime.now() + 10
            while slots.wait(timeout: .now()+0.05) == .timedOut {
                if cancelled() || DispatchTime.now() >= deadline { return value }
            }
            let task = Task.detached {
                defer { slots.signal(); done.signal() }
                let info = await MediaInfo.read(file, limit: 0)
                result.withLock { $0 = info.attributes }
            }
            while done.wait(timeout: .now()+0.05) == .timedOut {
                if cancelled() || DispatchTime.now() >= deadline { task.cancel(); return value }
            }
            return result.withLock { $0 }
        }
        return value
    }

    /// 图片源里的尺寸（按方向摆正）、拍摄时间和是否动图；读不到属性时为 nil。缩略图解码时用同一个图片源读，不再打开文件。
    static func image(_ source: CGImageSource, url: URL) -> Attributes? {
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any] else { return nil }
        var value = Attributes()
        value.animated = ImageDecoding.animatable(url) && CGImageSourceGetCount(source) > 1
        if let width = info[kCGImagePropertyPixelWidth] as? Double, width > 0 { value.width = width }
        if let height = info[kCGImagePropertyPixelHeight] as? Double, height > 0 { value.height = height }
        if (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5 {
            (value.width,value.height) = (value.height,value.width)
        }
        if let exif = info[kCGImagePropertyExifDictionary] as? [CFString:Any],
           let date = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
            value.shot = parser.date(from: date)?.timeIntervalSince1970
        }
        return value
    }
}

extension Attributes {
    /// 方向摆正后的像素尺寸，读不到时为 nil。
    package var pixels: (width: Double, height: Double)? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return (width, height)
    }
    package var isAnimated: Bool { animated == true }
}

/// 网格缩略图解码或读封面时顺带读到的内容信息，与列表补读得到的相同（原版 RecordMetadata、ApplyMediaMetadata）。
/// size 和 modified 是网格拿到的这一行的大小和修改时间：目录里这一行已经变了就不写。
package struct MetadataRecord: Sendable {
    package let id: Int64
    package let url: URL
    package let size: Int64
    package let modified: Double
    package let attributes: Attributes
    package init(id: Int64, url: URL, size: Int64, modified: Double, attributes: Attributes) {
        self.id = id; self.url = url; self.size = size; self.modified = modified; self.attributes = attributes
    }
}

/// 详情视图“尺寸”“时长”列的值。云端未下载的文件不读取，信息读不到时为 unknown。
package struct Metrics: Sendable, Equatable {
    package enum State: Sendable { case ready, unknown, cloud }
    package var width, height, milliseconds: Double?
    package var state: State
    package init(width: Double? = nil, height: Double? = nil, milliseconds: Double? = nil, state: State) {
        self.width = width; self.height = height; self.milliseconds = milliseconds; self.state = state
    }
}

extension Catalog {
    private func metadata(_ row: Row, content: Bool, cancelled: () -> Bool) -> (Double?, Attributes) {
        let path: String = row[2]
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: false)
            : root.appendingPathComponent(path, isDirectory: false)
        let file = ScannedFile(url: url, relativePath: path, name: url.lastPathComponent,
            kind: FileKind(rawValue: row[3]) ?? .other, byteSize: row[4], modified: nil)
        return autoreleasepool {
            guard (try? MediaInfo.checkLocal(file)) != nil else { return (nil, Attributes()) }
            let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970
            return (date, content ? Attributes.probe(file, cancelled: cancelled) : Attributes())
        }
    }

    /// 原版 RecordMetadata、ApplyMediaMetadata：网格读缩略图或封面时读到的内容信息写进目录，
    /// 列表“尺寸”“时长”和筛选不必再打开这些文件。只写还没读过内容、大小和修改时间仍相同的行，
    /// 与补读写入的字段和就绪级别相同；创建时间和补读一样从文件属性读。
    package func record(_ items: [MetadataRecord]) throws {
        guard !items.isEmpty else { return }
        let created = items.map { try? $0.url.resourceValues(forKeys: [.creationDateKey]).creationDate?.timeIntervalSince1970 }
        try pool.write { db in
            let statement = try db.cachedStatement(sql: """
                UPDATE files SET created=?,mw=?,mh=?,shot=?,milliseconds=?,rate=?,vcodec=?,acodec=?,animated=?,ready=2
                WHERE id=? AND size=? AND modified=? AND present=1 AND placeholder=0 AND ready<2
                """)
            for (item, created) in zip(items, created) {
                let a = item.attributes
                try statement.execute(arguments: [created, a.width, a.height, a.shot, a.milliseconds, a.fps, a.video, a.audio, a.animated,
                                                  item.id, item.size, item.modified])
            }
        }
    }

    private func saveMetadata(_ updates: [StatementArguments]) throws {
        try pool.write { db in
            let statement = try db.cachedStatement(sql: """
                UPDATE files SET created=?,mw=?,mh=?,shot=?,milliseconds=?,rate=?,vcodec=?,acodec=?,animated=?,ready=?
                WHERE id=? AND seen=? AND present=1 AND placeholder=0 AND ready<?
                """)
            for args in updates { try statement.execute(arguments: args) }
        }
    }

    /// 读取指定行的尺寸和时长；probe 为真时补读尚未读取的行并写回，和筛选读取共用就绪级别。
    package func metrics(_ ids: [Int64], probe: Bool, cancelled: @escaping @Sendable () -> Bool) throws -> [Int64: Metrics] {
        guard !ids.isEmpty else { return [:] }
        let params = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let rows = try pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id,seen,path,kind,size,mw,mh,milliseconds,ready,placeholder FROM files
                WHERE present=1 AND id IN (\(params))
                """, arguments: StatementArguments(ids))
        }
        var result: [Int64: Metrics] = [:]
        var updates: [StatementArguments] = []
        for row in rows {
            let id: Int64 = row[0]
            if row[9] as Bool {
                result[id] = Metrics(state: .cloud)
                continue
            }
            if (row[8] as Int) >= 2 {
                result[id] = Metrics(width: row[5], height: row[6], milliseconds: row[7], state: .ready)
                continue
            }
            guard probe, !cancelled() else { continue }
            let (date, a) = metadata(row, content: true, cancelled: cancelled)
            if cancelled() { break }
            result[id] = Metrics(width: a.width, height: a.height, milliseconds: a.milliseconds, state: .ready)
            let seen: Int64 = row[1]
            updates.append([date,a.width,a.height,a.shot,a.milliseconds,a.fps,a.video,a.audio,a.animated,2,id,seen,2])
        }
        if !updates.isEmpty { try saveMetadata(updates) }
        return result
    }

    /// 批量取候选，退出读事务再做 I/O；扫描已覆盖的记录不能写回旧值。
    /// 原版“重新读取文件信息”：当前分类中图片、视频和音频尚未读取的信息全部读取，已读过但缺尺寸或时长的重试一次。
    package func fillMetadata(_ query: FileQuery, _ flag: CancellationFlag?) throws {
        try populate(query, flag, everything: true)
    }

    func populate(_ query: FileQuery, _ flag: CancellationFlag?, everything: Bool = false,
                  paths: FileQuery.GroupPaths = .init()) throws {
        let fields = (query.filter.advanced ?? [:]).filter { $0.key != .allocated }
        let motion = query.filter.motion != nil
        guard everything || !fields.isEmpty || motion || query.sort.content else { return }
        let content = everything || motion || query.sort.content || fields.keys.contains { $0 != .created }
        var wanted = Set(FileKind.allCases.filter(query.category.includes))
        if everything {
            wanted.formIntersection(FileKind.allCases.filter { Category.images.includes($0) || $0 == .video || $0 == .audio })
        } else if fields.isEmpty {
            // 只为排序或动图筛选读取信息时，只读有这些信息的类型。
            var relevant = Set<FileKind>()
            if motion { relevant.formUnion(FileKind.allCases.filter(Category.images.includes)) }
            switch query.sort {
            case .width, .height, .pixels: relevant.formUnion(FileKind.allCases.filter { Category.images.includes($0) || $0 == .video })
            case .duration: relevant.formUnion([.video, .audio])
            default: break
            }
            wanted.formIntersection(relevant)
        }
        guard !wanted.isEmpty else { return }
        let kinds = FileKind.allCases.filter(wanted.contains).map { String($0.rawValue) }.joined(separator: ",")
        let sized = FileKind.allCases.filter { Category.images.includes($0) || $0 == .video }.map { String($0.rawValue) }.joined(separator: ",")
        // 重新读取时，已读过却没有尺寸（图片、视频）或时长（视频、音频）的文件也再读一次。
        let retry = everything ? " OR (ready=2 AND ((kind IN (\(sized)) AND mw IS NULL) OR (kind IN (\(FileKind.video.rawValue),\(FileKind.audio.rawValue)) AND milliseconds IS NULL)))" : ""
        let bound = everything ? 3 : content ? 2 : 1
        let ready = content ? 2 : 1
        let condition = "present=1 AND placeholder=0 AND (ready<?\(retry)) AND kind IN (\(kinds))"
        // Never hold a DB read transaction while probing files. Seek by ID
        // between batches; SQLite must not rescan the extension index to sort
        // the suffix on every batch. Explicit retry covers the whole category.
        let predicate: FileQuery.Predicate? = try everything ? nil : pool.read { db in
            var scoped = paths
            (scoped.folders, scoped.hiddenFolders) = try query.folderScope(db, root: root, cancellation: flag)
            return try query.predicates(scoped).1
        }
        let test = predicate.map { " AND (\($0.sql)) IS NOT FALSE" } ?? ""
        let args = predicate?.args ?? StatementArguments()
        var last: Int64 = 0
        while true {
            if flag?.abandoned == true { throw CancellationError() }
            // 停止仍须发布不完整快照。未探测行保留 NULL 和原就绪级别，后续可重试。
            if flag?.isSet == true { break }
            let batch = try pool.read { db in
                try query.withInterruption(db, flag) {
                    try Row.fetchAll(db, sql: """
                        SELECT id,seen,path,kind,size FROM files NOT INDEXED
                        WHERE \(condition) AND id>?\(test) ORDER BY id LIMIT 128
                        """, arguments: [ready,last] + args)
                }
            }
            if batch.isEmpty { break }
            var updates: [StatementArguments] = []
            for row in batch {
                if flag?.abandoned == true { throw CancellationError() }
                if flag?.isSet == true { break }
                last = row[0]
                let (date, a) = metadata(row, content: content) {
                    flag?.isSet == true || flag?.abandoned == true
                }
                if flag?.abandoned == true { throw CancellationError() }
                if flag?.isSet == true { break }
                let seen: Int64 = row[1]
                updates.append([date,a.width,a.height,a.shot,a.milliseconds,a.fps,a.video,a.audio,a.animated,content ? 2 : 1,last,seen,bound])
            }
            guard !updates.isEmpty else { break }
            try saveMetadata(updates)
        }
    }
}
