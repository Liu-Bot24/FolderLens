import AppKit
import FolderLensCore
import Synchronization

/// Decodes grid thumbnails on a small bounded queue and keeps a size-limited memory cache.
@MainActor
final class ThumbnailLoader {
    private final class Box {
        let image: DecodedImage
        init(_ image: DecodedImage) { self.image = image }
    }

    var measureBaseline = false
    /// 原版磁盘缩略图缓存；数据目录可用后设置。
    var store: ThumbnailStore?
    private let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    /// 同时解码的缩略图数。
    static let decodeSlots = 3
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "FolderLens.Thumbnails"
        queue.maxConcurrentOperationCount = decodeSlots
        queue.qualityOfService = .userInitiated
        return queue
    }()
    /// 原版 thumbnailPipelines（解码并发的两倍）：先在这里读磁盘缓存，命中的不排在解码后面；没命中再排队解码。
    private let lookups: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "FolderLens.ThumbnailLookups"
        queue.maxConcurrentOperationCount = 2 * decodeSlots
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var epoch = 0
    private var failed: Set<String> = []

    /// Requests still queued, looking up the disk cache or decoding. Used by verification to wait for a settled grid.
    var operations: Int { queue.operationCount + lookups.operationCount }
    var pendingCount: Int { inFlight.count }
    private struct Listener {
        let flag: CancellationFlag
        let deliver: @MainActor @Sendable (DecodedImage?) -> Void
    }
    /// 一张缩略图的读取：先查磁盘缓存（没有磁盘缓存时为 nil），没命中再解码。
    private struct Job {
        let lookup: BlockOperation?
        let decode: BlockOperation
        var started: Bool { decode.isExecuting || decode.isFinished || lookup?.isExecuting == true }
        func cancel() {
            lookup?.cancel()
            decode.cancel()
        }
    }
    private var queued: [String: Job] = [:]
    private var inFlight: [String: [Listener]] = [:]
    private(set) var decodeStarts = 0

    private func key(_ url: URL, _ pixelSize: Int, _ file: ScannedFile?) -> NSString {
        let date = file?.modified?.timeIntervalSinceReferenceDate.bitPattern
        return "\(file?.identity ?? "")|\(pixelSize)|\(String(describing: file?.byteSize))|\(String(describing: date))|\(url.path)" as NSString
    }

    func cached(_ url: URL, pixelSize: Int, file: ScannedFile? = nil) -> DecodedImage? {
        cache.object(forKey: key(url, pixelSize, file))?.image
    }

    func hasFailed(_ file: ScannedFile, pixelSize: Int) -> Bool {
        failed.contains(key(file.url, pixelSize, file) as String)
    }

    // 原版 QueueThumbnailViewport：离开视口的卡片，排队中尚未开始的解码作废，已开始的照常完成。
    // 新卡片发出请求时，丢弃所有订阅都已取消、尚未开始的请求，新卡片不必排在旧视口后面。
    private func trimQueue() {
        let obsolete = queued.compactMap { key, job in
            !job.started && inFlight[key]?.allSatisfy({ $0.flag.isSet }) == true ? key : nil
        }
        for key in obsolete {
            queued.removeValue(forKey: key)?.cancel()
            inFlight.removeValue(forKey: key)
        }
    }

    /// Starts decoding unless cached. `completion` runs on the main actor with the image,
    /// or nil on failure. Cancellation detaches just this subscriber.
    /// `record` 是这张图在目录里的行：解码时读到的尺寸等信息写进去，列表不必再打开文件。
    @discardableResult
    func request(_ url: URL, pixelSize: Int, file: ScannedFile? = nil, record: (catalog: Catalog, id: Int64)? = nil,
                 completion: @escaping @MainActor @Sendable (DecodedImage?) -> Void) -> CancellationFlag? {
        if let image = cached(url, pixelSize: pixelSize, file: file) {
            completion(image)
            return nil
        }
        let cacheKey = key(url, pixelSize, file) as String
        let flag = CancellationFlag()
        inFlight[cacheKey, default: []].append(Listener(flag: flag, deliver: completion))
        guard inFlight[cacheKey]?.count == 1 else { return flag }
        trimQueue()
        let ticket = epoch
        decodeStarts += 1
        let baseline = measureBaseline
        let store = baseline ? nil : store
        let diskKey = store == nil ? nil : file.flatMap { $0.placeholder ? nil : ThumbnailStore.key("image", $0, edge: pixelSize) }
        let finish: @Sendable (DecodedImage?) -> Void = { [weak self] result in
            Task { @MainActor in
                guard let self, self.epoch == ticket, self.inFlight[cacheKey]?.first?.flag === flag,
                      let listeners = self.inFlight.removeValue(forKey: cacheKey) else { return }
                self.queued.removeValue(forKey: cacheKey)
                if let result {
                    self.cache.setObject(Box(result), forKey: cacheKey as NSString, cost: result.width * result.height * 4)
                } else {
                    self.failed.insert(cacheKey)
                }
                for listener in listeners where !listener.flag.isSet {
                    listener.deliver(result)
                }
            }
        }
        let row = file.flatMap { MetadataRecorder.Row(catalog: record?.catalog, id: record?.id, file: $0) }
        let decode = BlockOperation {
            let result = autoreleasepool { () -> DecodedImage? in
                if baseline { return try? ImageDecoding.baseline(url: url, size: pixelSize) }
                guard let (image, info) = try? ImageDecoding.thumbnailAndInfo(url: url, maxPixelSize: pixelSize) else { return nil }
                if let store, let diskKey { store.saveLater(diskKey, image.record) }
                if let row, let info { MetadataRecorder.shared.add(row, info) }
                return image
            }
            finish(result)
        }
        guard let store, let diskKey else {
            queued[cacheKey] = Job(lookup: nil, decode: decode)
            queue.addOperation(decode)
            return flag
        }
        let decodes = queue
        let lookup = BlockOperation {
            let hit = autoreleasepool { store.load(diskKey).flatMap(DecodedImage.init(record:)) }
            if let hit {
                finish(hit)
            } else if !decode.isCancelled {
                decodes.addOperation(decode)
            }
        }
        queued[cacheKey] = Job(lookup: lookup, decode: decode)
        lookups.addOperation(lookup)
        return flag
    }

    // 核对时废弃旧订阅，但保留已完成且版本仍匹配的缩略图。
    func invalidateRequests() {
        epoch += 1
        // 先作废每个读取的解码：正在查缓存的读取没命中时不再排队解码。
        for job in queued.values { job.cancel() }
        lookups.cancelAllOperations()
        queue.cancelAllOperations()
        queued.removeAll()
        inFlight.removeAll()
        failed.removeAll()
    }

    func clearCache() { cache.removeAllObjects() }

    func removeAll() {
        invalidateRequests()
        clearCache()
    }
}

/// 网格读缩略图或封面时读到的内容信息，攒一小批写进目录（原版 QueueThumbnailMetadata → RecordMetadata、
/// ApplyMediaMetadata）。写入失败（目录已关闭、文件已变）时丢弃：列表需要时会照常补读。
final class MetadataRecorder: Sendable {
    static let shared = MetadataRecorder()

    /// 网格上的一行：所在目录、行号，和网格拿到的这一行的大小、修改时间。
    struct Row: Sendable {
        let catalog: Catalog
        let id: Int64
        let url: URL
        let size: Int64
        let modified: Double
        init?(catalog: Catalog?, id: Int64?, file: ScannedFile) {
            guard let catalog, let id, !file.placeholder, let size = file.byteSize, let modified = file.modified else { return nil }
            self.catalog = catalog
            self.id = id
            url = file.url
            self.size = size
            self.modified = modified.timeIntervalSince1970
        }
    }

    private struct Pending {
        var rows: [(Row, Attributes)] = []
        var scheduled = false
    }
    private let pending = Mutex(Pending())
    private let queue = DispatchQueue(label: "FolderLens.Metadata", qos: .utility)

    func add(_ row: Row, _ attributes: Attributes) {
        let schedule = pending.withLock { state -> Bool in
            state.rows.append((row, attributes))
            defer { state.scheduled = true }
            return !state.scheduled
        }
        if schedule { queue.asyncAfter(deadline: .now() + 0.2) { [self] in flush() } }
    }

    private func flush() {
        let rows = pending.withLock { state -> [(Row, Attributes)] in
            defer { state = Pending() }
            return state.rows
        }
        var groups: [ObjectIdentifier: (Catalog, [MetadataRecord])] = [:]
        for (row, attributes) in rows {
            let record = MetadataRecord(id: row.id, url: row.url, size: row.size, modified: row.modified, attributes: attributes)
            groups[ObjectIdentifier(row.catalog), default: (row.catalog, [])].1.append(record)
        }
        for (catalog, records) in groups.values { try? catalog.record(records) }
    }
}
