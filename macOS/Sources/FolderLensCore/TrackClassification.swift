import Foundation
import Synchronization

extension Catalog {
    // 即使旧根的系统调用暂时无法取消，也不让后台探测无限增长。
    private static let trackSlots = DispatchSemaphore(value: 3)

    /// 按内容确认类型：MP4/MOV 看音视频轨，TIFF 看页数（原版多页 TIFF 是普通文件）。
    static func contentKind(_ file: ScannedFile) async -> FileKind? {
        file.kind == .image ? ImageDecoding.contentKind(file) : await MediaInfo.trackKind(file)
    }

    /// 仅在扫描写入队列调用。每个文件从取得槽位开始计时，等待期间继续发布结果、处理新查询。
    func storeClassified(_ files: [ScannedFile], generation: Int64, cancelled: () -> Bool,
                         timeout: Duration = .seconds(5),
                         probe: @escaping @Sendable (ScannedFile) async -> FileKind? = Catalog.contentKind,
                         pulse: (Bool) throws -> Void) throws {
        var pending: [ScannedFile] = []
        var ready: [ScannedFile] = []
        var confirmed = Set<String>()
        var last = ContinuousClock.now
        func flush() throws {
            let changed = !ready.isEmpty
            if changed {
                try store(ready, generation: generation, probed: confirmed)
                ready.removeAll(keepingCapacity: true)
                confirmed.removeAll(keepingCapacity: true)
            }
            try pulse(changed)
            last = .now
        }
        for var file in files {
            let ext = file.url.pathExtension.lowercased()
            if !file.placeholder && ((file.kind == .video && ["mp4","m4v","mov"].contains(ext))
                || (file.kind == .image && ["tif","tiff"].contains(ext))) {
                pending.append(file)
                continue
            }
            if !file.placeholder && file.kind == .other && file.url.pathExtension.isEmpty && !cancelled(),
               let page = try? TextSource(file).page(count: 4096),
               page.text.contains(where: { $0.isLetter || $0.isNumber || $0.isWhitespace }) {
                file.kind = .text
            }
            ready.append(file)
        }
        if generation > 1 && !pending.isEmpty {
            let cached = try knownTracks(pending)
            pending.removeAll { file in
                guard let kind = cached[file.relativePath] else { return false }
                var copy = file
                copy.kind = kind
                ready.append(copy)
                confirmed.insert(file.relativePath)
                return true
            }
        }
        guard !pending.isEmpty else { try flush(); return }
        if !ready.isEmpty { try flush() }
        let finished = Mutex<[(Int, FileKind?)]>([])
        let wake = DispatchSemaphore(value: 0)
        var active: [Int: (until: ContinuousClock.Instant, task: Task<Void, Never>)] = [:]
        defer { for job in active.values { job.task.cancel() } }
        var next = 0
        var blockedSince: ContinuousClock.Instant?
        while next < pending.count || !active.isEmpty {
            if cancelled() { return }
            while next < pending.count && active.count < 3 && Self.trackSlots.wait(timeout: .now()) == .success {
                blockedSince = nil
                let index = next, file = pending[index]
                next += 1
                let deadline = ContinuousClock.now + timeout
                let task = Task.detached(priority: .utility) {
                    defer { Self.trackSlots.signal(); wake.signal() }
                    Attributes.active.wrappingAdd(1,ordering:.relaxed)
                    defer { Attributes.active.wrappingSubtract(1,ordering:.relaxed) }
                    let kind = await probe(file)
                    finished.withLock { $0.append((index, ContinuousClock.now <= deadline ? kind : nil)) }
                }
                active[index] = (deadline, task)
            }
            _ = wake.wait(timeout: .now() + .milliseconds(40))
            let completed = finished.withLock { results in
                defer { results.removeAll(keepingCapacity: true) }
                return results
            }
            for (index, kind) in completed {
                guard active.removeValue(forKey: index) != nil else { continue }
                var file = pending[index]
                if let kind {
                    file.kind = kind
                    confirmed.insert(file.relativePath)
                }
                ready.append(file)
            }
            for (index, job) in active where ContinuousClock.now >= job.until {
                active[index] = nil
                job.task.cancel()
                ready.append(pending[index])
            }
            if active.isEmpty && next < pending.count {
                // 取消后给底层时间归还槽位。仅在所有系统调用持续不返回时停止等待。
                if let since = blockedSince, ContinuousClock.now - since >= timeout {
                    ready.append(contentsOf: pending[next...])
                    break
                }
                if blockedSince == nil { blockedSince = .now }
            }
            if ContinuousClock.now - last >= .milliseconds(100) { try flush() }
        }
        try flush()
    }
}
