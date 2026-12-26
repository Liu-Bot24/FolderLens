import AppKit
import FolderLensCore

/// 只保留仍有视图订阅的任务。网格最多占两槽，另留一槽用于正在看的文件。
@MainActor
final class MediaLoader {
    static let shared = MediaLoader()
    private final class Entry {
        let value: MediaInfo
        init(_ value: MediaInfo) { self.value = value }
    }
    private final class Job {
        let file: ScannedFile
        let large: Bool
        var listeners: [UUID: (MediaInfo) -> Void] = [:]
        var task: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        init(_ file: ScannedFile, _ large: Bool) {
            self.file = file
            self.large = large
        }
        var key: NSString {
            "\(large)|\(file.modified?.timeIntervalSince1970.bitPattern ?? 0)|\(file.byteSize ?? -1)|\(file.url.path)" as NSString
        }
    }
    private var waiting: [Job] = []
    private var running: [Job] = []
    private let cache = NSCache<NSString, Entry>()
    /// 原版磁盘缩略图缓存：网格封面重开时不必重新读取视频。
    var store: ThumbnailStore?
    private(set) var lastLargeMilliseconds = 0.0
    private(set) var peak = 0, peakWaiting = 0, cancellations = 0, starts = 0
    var pending: Int { waiting.count + running.count }
    private let timeout: Duration
    private let decode: @Sendable (ScannedFile, Int) async -> MediaInfo
    init(timeout: Duration = .seconds(12),
         decode: @escaping @Sendable (ScannedFile, Int) async -> MediaInfo = { await MediaInfo.read($0, limit: $1) }) {
        self.timeout = timeout
        self.decode = decode
        cache.totalCostLimit = 48 * 1024 * 1024
        cache.countLimit = 300
    }

    func clearCache() { cache.removeAllObjects() }

    func request(_ file: ScannedFile, large: Bool, completion: @escaping (MediaInfo) -> Void) -> () -> Void {
        let candidate = Job(file, large)
        guard !file.placeholder else { completion(.failure("云端文件未下载")); return {} }
        if let hit = cache.object(forKey: candidate.key) { completion(hit.value); return {} }
        let id = UUID()
        let job = running.first { !$0.listeners.isEmpty && $0.key == candidate.key }
            ?? waiting.first { $0.key == candidate.key } ?? candidate
        job.listeners[id] = completion
        if job === candidate {
            waiting.append(job)
            peakWaiting = max(peakWaiting, waiting.count)
            pump()
        }
        return { [weak self, weak job] in
            guard let self, let job, job.listeners.removeValue(forKey: id) != nil else { return }
            cancellations += 1
            if job.listeners.isEmpty {
                job.timeout?.cancel()
                job.task?.cancel()
                waiting.removeAll { $0 === job }
            }
        }
    }

    private func deliver(_ value: MediaInfo, to job: Job) {
        for id in Array(job.listeners.keys) {
            job.listeners.removeValue(forKey: id)?(value)
        }
    }

    private var settling: Task<Void, Never>?
    func gridMoved() {
        settling?.cancel()
        settling = Task {
            do { try await Task.sleep(for: .milliseconds(110)) } catch { return }
            settling = nil
            pump()
        }
    }

    private func pump() {
        while running.count < 3 && !waiting.isEmpty {
            let priority = waiting.firstIndex { $0.large }
            guard priority != nil || (settling == nil && running.filter({ !$0.large }).count < 2) else { return }
            let job = waiting.remove(at: priority ?? 0)
            running.append(job)
            peak = max(peak, running.count)
            starts += 1
            // 从实际出队开始计时。超时或取消只撤销订阅，底层返回后才归还并发槽。
            job.timeout = Task { [weak self, weak job, timeout] in
                do { try await Task.sleep(for: timeout) } catch { return }
                guard let self, let job else { return }
                job.task?.cancel()
                deliver(.failure("读取媒体超时"), to: job)
            }
            job.task = Task {
                let start = CACurrentMediaTime()
                let store = job.large ? nil : store
                let key = store == nil ? nil : ThumbnailStore.key("cover", job.file, edge: 320)
                let result: MediaInfo
                if Task.isCancelled {
                    result = .failure("已取消")
                } else if let store, let key, let hit = await Task.detached(operation: { store.load(key) }).value {
                    result = .cached(hit)
                } else {
                    result = await decode(job.file, job.large ? 1280 : 320)
                    if let store, let key, result.error == nil { store.saveLater(key, result.record) }
                }
                job.timeout?.cancel()
                running.removeAll { $0 === job }
                if !job.listeners.isEmpty {
                    if result.error == nil {
                        cache.setObject(Entry(result), forKey: job.key,
                                        cost: result.cover.map { $0.bytesPerRow * $0.height } ?? 512)
                    }
                    if job.large { lastLargeMilliseconds = (CACurrentMediaTime() - start) * 1000 }
                    deliver(result, to: job)
                }
                pump()
            }
        }
    }
}

func drawDuration(_ value: String, in rect: CGRect) {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.white
    ]
    let width = ceil((value as NSString).size(withAttributes: attributes).width) + 10
    let box = NSRect(x: rect.maxX - width - 4, y: rect.maxY - 21, width: width, height: 17)
    NSColor.black.withAlphaComponent(0.65).setFill()
    NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
    (value as NSString).draw(at: NSPoint(x: box.minX + 5, y: box.minY + 1), withAttributes: attributes)
}
