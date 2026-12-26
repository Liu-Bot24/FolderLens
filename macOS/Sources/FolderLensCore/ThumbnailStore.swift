import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// 原版 ThumbnailCache 的磁盘部分：只加快缩略图和视频封面的显示，文件列表每次照常扫描。
/// 上限 256 MiB、4096 项，7 天未用的自动清理，单项最多 16 MiB；磁盘可用空间不足 5 GiB 时不写入。
/// 只删除自己命名的缓存文件；清理缓存不会更改原文件。
public final class ThumbnailStore: Sendable {
    public static let marker = ".folderlens-thumbnail-cache-v1"
    public let directory: URL
    public let limitBytes: Int64
    public let limitEntries: Int
    let maxEntry: Int
    public let maxAge: TimeInterval
    let minimumFree: Int64

    public struct Statistics: Sendable {
        public var entries = 0
        public var bytes: Int64 = 0
        public var hits = 0
        public var misses = 0
        public var stores = 0
        public var removed = 0
    }

    public struct Cleanup: Sendable {
        public var entries = 0
        public var bytes: Int64 = 0
    }

    /// 缓存的内容：缩略图（可无图）和显示它所需的少量信息。
    public struct Record: @unchecked Sendable {
        public var image: CGImage?
        public var width = 0
        public var height = 0
        public var origin: UInt8 = 0
        public var frames = 1
        public var seconds: Double?
        public var audio = false
        public init(image: CGImage?) { self.image = image }
    }

    private struct State {
        var hits = 0, misses = 0, stores = 0, removed = 0
        var sinceTrim = 0
        var trimming = false
        var spaceChecked = Date.distantPast
        var spaceLow = false
    }
    private let state = Mutex(State())

    public init(directory: URL, limitBytes: Int64 = 256 << 20, limitEntries: Int = 4096, maxEntry: Int = 16 << 20,
                maxAge: TimeInterval = 7 * 86400, minimumFree: Int64 = 5 << 30) throws {
        self.directory = directory
        self.limitBytes = limitBytes
        self.limitEntries = limitEntries
        self.maxEntry = maxEntry
        self.maxAge = maxAge
        self.minimumFree = minimumFree
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent(Self.marker)
        if !FileManager.default.fileExists(atPath: marker.path) { try Data().write(to: marker) }
    }

    /// 键包含文件身份、大小、修改时间、尺寸和路径，任一变化都视为另一项。
    public static func key(_ kind: String, _ file: ScannedFile, edge: Int) -> String? {
        guard let identity = file.identity, let size = file.byteSize, let modified = file.modified else { return nil }
        let text = "v1|\(kind)|\(identity)|\(size)|\(modified.timeIntervalSinceReferenceDate.bitPattern)|\(edge)|\(file.url.path)"
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".flt") }

    private static let magic = Data("FLT1".utf8)

    public func load(_ key: String) -> Record? {
        let path = url(key).path
        guard let data = FileManager.default.contents(atPath: path), data.count >= 30, data.prefix(4) == Self.magic else {
            state.withLock { $0.misses += 1 }
            return nil
        }
        var reader = data.dropFirst(4)
        func int32() -> Int { defer { reader = reader.dropFirst(4) }; return Int(Int32(bigEndian: reader.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })) }
        var record = Record(image: nil)
        record.width = int32()
        record.height = int32()
        record.origin = reader.first ?? 0
        reader = reader.dropFirst()
        record.frames = max(1, int32())
        let bits = UInt64(bigEndian: reader.prefix(8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) })
        reader = reader.dropFirst(8)
        let seconds = Double(bitPattern: bits)
        record.seconds = seconds.isNaN ? nil : seconds
        record.audio = reader.first == 1
        reader = reader.dropFirst()
        let length = int32()
        guard length >= 0, length == reader.count else { state.withLock { $0.misses += 1 }; return nil }
        if length > 0 {
            guard let source = CGImageSourceCreateWithData(Data(reader) as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                state.withLock { $0.misses += 1 }
                return nil
            }
            record.image = image
        }
        // 用修改时间记录最近使用，清理时按它淘汰。
        utimes(path, nil)
        state.withLock { $0.hits += 1 }
        return record
    }

    public func save(_ key: String, _ record: Record) {
        guard !spaceLow() else { return }
        var payload = Data()
        if let image = record.image {
            let alpha: [CGImageAlphaInfo] = [.first, .last, .premultipliedFirst, .premultipliedLast]
            let type = alpha.contains(image.alphaInfo) ? UTType.png : UTType.jpeg
            let output = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(output as CFMutableData, type.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { return }
            payload = output as Data
        }
        guard payload.count <= maxEntry else { return }
        var data = Self.magic
        func append32(_ value: Int) { withUnsafeBytes(of: Int32(clamping: value).bigEndian) { data.append(contentsOf: $0) } }
        append32(record.width)
        append32(record.height)
        data.append(record.origin)
        append32(record.frames)
        withUnsafeBytes(of: (record.seconds ?? .nan).bitPattern.bigEndian) { data.append(contentsOf: $0) }
        data.append(record.audio ? 1 : 0)
        append32(payload.count)
        data.append(payload)
        let target = url(key)
        let temporary = directory.appendingPathComponent(key + "." + UUID().uuidString.prefix(8) + ".tmp")
        do {
            try data.write(to: temporary, options: .withoutOverwriting)
            if rename(temporary.path, target.path) != 0 { unlink(temporary.path); return }
        } catch {
            unlink(temporary.path)
            return
        }
        let trim = state.withLock { state -> Bool in
            state.stores += 1
            state.sinceTrim += 1
            guard state.sinceTrim >= 128, !state.trimming else { return false }
            state.sinceTrim = 0
            return true
        }
        if trim { self.trim() }
    }

    private func spaceLow() -> Bool {
        let now = Date()
        if let cached = state.withLock({ now.timeIntervalSince($0.spaceChecked) < 60 ? $0.spaceLow : nil }) { return cached }
        var info = statfs()
        let low = statfs(directory.path, &info) != 0 || Int64(info.f_bavail) * Int64(info.f_bsize) < minimumFree
        state.withLock { $0.spaceChecked = now; $0.spaceLow = low }
        return low
    }

    private struct Item { let path: String; let bytes: Int64; let used: TimeInterval }

    /// 本缓存命名的文件：64 位十六进制加 .flt，以及写入中断留下的 .tmp。
    private func items() -> (entries: [Item], leftovers: [Item]) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return ([], []) }
        var entries: [Item] = [], leftovers: [Item] = []
        for name in names {
            let isEntry = name.count == 68 && name.hasSuffix(".flt")
            let isLeftover = name.hasSuffix(".tmp") && name.count == 64 + 1 + 8 + 4
            guard isEntry || isLeftover, name.prefix(64).allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { continue }
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
            let item = Item(path: path, bytes: Int64(info.st_blocks) * 512,
                            used: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
            if isEntry { entries.append(item) } else { leftovers.append(item) }
        }
        return (entries, leftovers)
    }

    /// 删除 7 天未用的项目；超出上限时从最久未用的开始删到九成以下。
    @discardableResult
    public func trim(now: Date = Date()) -> Cleanup {
        guard state.withLock({ state -> Bool in
            guard !state.trimming else { return false }
            state.trimming = true
            return true
        }) else { return Cleanup() }
        defer { state.withLock { $0.trimming = false } }
        var cleanup = Cleanup()
        let (entries, leftovers) = items()
        let time = now.timeIntervalSince1970
        for item in leftovers where time - item.used > 3600 { if unlink(item.path) == 0 { cleanup.entries += 1; cleanup.bytes += item.bytes } }
        var kept: [Item] = []
        for item in entries {
            if time - item.used > maxAge, unlink(item.path) == 0 { cleanup.entries += 1; cleanup.bytes += item.bytes }
            else { kept.append(item) }
        }
        var total = kept.reduce(0) { $0 + $1.bytes }
        if total > limitBytes || kept.count > limitEntries {
            kept.sort { $0.used < $1.used }
            var count = kept.count
            for item in kept where total > limitBytes * 9 / 10 || count > limitEntries * 9 / 10 {
                if unlink(item.path) == 0 { cleanup.entries += 1; cleanup.bytes += item.bytes; total -= item.bytes; count -= 1 }
            }
        }
        state.withLock { $0.removed += cleanup.entries }
        return cleanup
    }

    /// 清空全部缓存项。
    public func clear() -> Cleanup {
        var cleanup = Cleanup()
        let (entries, leftovers) = items()
        for item in entries + leftovers where unlink(item.path) == 0 { cleanup.entries += 1; cleanup.bytes += item.bytes }
        state.withLock { $0.removed += cleanup.entries }
        return cleanup
    }

    private static let writer = DispatchQueue(label: "FolderLens.ThumbnailStore", qos: .utility)
    private let backlog = Atomic<Int>(0)

    /// 在后台低优先级写入，不拖慢显示；积压过多时放弃这次写入。
    public func saveLater(_ key: String, _ record: Record) {
        guard backlog.add(1, ordering: .relaxed).newValue <= 64 else {
            backlog.subtract(1, ordering: .relaxed)
            return
        }
        Self.writer.async { [self] in
            save(key, record)
            backlog.subtract(1, ordering: .relaxed)
        }
    }

    public func statistics() -> Statistics {
        let entries = items().entries
        return state.withLock { state in
            Statistics(entries: entries.count, bytes: entries.reduce(0) { $0 + $1.bytes }, hits: state.hits,
                       misses: state.misses, stores: state.stores, removed: state.removed)
        }
    }
}

extension DecodedImage {
    package var record: ThumbnailStore.Record {
        var record = ThumbnailStore.Record(image: cgImage)
        record.width = sourcePixelWidth
        record.height = sourcePixelHeight
        record.frames = frameCount
        record.origin = switch origin { case .standard: 0; case .camera: 1; case .full: 2; case .sampledRAW: 3 }
        return record
    }

    package init?(record: ThumbnailStore.Record) {
        guard let image = record.image, record.width > 0, record.height > 0 else { return nil }
        let origin: Origin = switch record.origin { case 1: .camera; case 2: .full; case 3: .sampledRAW; default: .standard }
        self.init(cgImage: image, sourcePixelWidth: record.width, sourcePixelHeight: record.height, origin: origin, frameCount: record.frames)
    }
}

extension MediaInfo {
    /// 网格只用封面、时长和是否为音频。
    package var record: ThumbnailStore.Record {
        var record = ThumbnailStore.Record(image: cover)
        record.seconds = seconds
        record.audio = audio
        return record
    }

    package static func cached(_ record: ThumbnailStore.Record) -> MediaInfo {
        var info = MediaInfo()
        info.cover = record.image
        info.seconds = record.seconds
        info.audio = record.audio
        return info
    }
}
