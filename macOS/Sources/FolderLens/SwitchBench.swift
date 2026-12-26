import AppKit
import FolderLensCore

/// 记录查看器的每次绘制：画的是哪个文件、是否已是完整适屏分辨率、这次绘制花了多久。
@MainActor
final class DrawLog {
    struct Entry {
        let time: Double
        let id: Int64?
        let sharp: Bool
        let ms: Double
    }
    private(set) var entries: [Entry] = []
    func reset() { entries.removeAll(keepingCapacity: true) }
    func add(_ entry: Entry) { entries.append(entry) }
    func first(_ id: Int64) -> Entry? { entries.first { $0.id == id } }
    func sharp(_ id: Int64) -> Entry? { entries.first { $0.id == id && $0.sharp } }
    var maxMs: Double { entries.map(\.ms).max() ?? 0 }
    var shown: Int { Set(entries.compactMap(\.id)).count }
}

extension VerificationRunner {
    /// 切图基准，对应原版 VerifyImageSwitch：在前 12 张之间往返切换 111 次。前 6 次画出清晰图后立即切下一张，
    /// 之后每次等预取全部结束再切（相当于看清再翻页）。时间从发出翻页命令算起，到画出目标图（首帧），
    /// 和画出完整适屏分辨率（清晰；RAW 相机预览没有细节读取，首帧即清晰）。
    /// 窗口预览和全屏预览各测一遍，每遍最后模拟按住方向键，每 50 ms 翻一张，连翻 11 张。
    static func imageSwitch(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root, let window = w.window else { throw VerificationError("缺少夹具") }
        let b = w.browser, g = w.grid, v = w.viewer
        b.open(root)
        try await waitUntil("夹具", timeout: .seconds(60)) { b.hasSummary && !b.isScanning && g.settled }
        let results = b.results
        try r.check("至少 12 张图片", results.count >= 12, "\(results.count)")
        let log = DrawLog()
        v.drawObserver = { [weak v] id, image, ms in
            guard let v else { return }
            let target = ImageDecoding.viewerTarget(width: image.sourcePixelWidth, height: image.sourcePixelHeight,
                                                    viewport: v.canvas.viewport, zoom: nil)
            log.add(.init(time: CACurrentMediaTime(), id: id,
                          sharp: image.origin != .standard || max(image.width, image.height) >= target - 1, ms: ms))
        }
        defer { v.drawObserver = nil }

        func poll(_ what: String, _ condition: () -> Bool) async throws {
            let deadline = CACurrentMediaTime() + 15
            while !condition() {
                guard CACurrentMediaTime() < deadline else { throw VerificationError("等待超时：\(what)") }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        func id(_ i: Int) throws -> Int64 {
            guard let id = results.id(at: i) else { throw VerificationError("缺少第 \(i) 项") }
            return id
        }
        /// 显示第 i 张，等清晰图画出、预取全部结束。
        func settle(_ i: Int) async throws {
            let target = try id(i)
            log.reset()
            v.show(i)
            try await poll("第 \(i) 张清晰") { log.sharp(target) != nil }
            try await poll("预取结束") { v.operations == 0 }
            try await Task.sleep(for: .milliseconds(100))
            try await poll("预取结束") { v.operations == 0 }
        }
        func stat(_ name: String, _ values: [Double]) {
            let sorted = values.sorted()
            guard let last = sorted.last else { return }
            r.metric(name + ".median", sorted[sorted.count / 2])
            r.metric(name + ".p90", sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))])
            r.metric(name + ".max", last)
        }
        func run(_ name: String) async throws {
            try await settle(0)
            let viewport = v.canvas.viewport
            r.metric(name + ".viewportWidth", Double(viewport.width))
            r.metric(name + ".viewportHeight", Double(viewport.height))
            let pulse = MainPulse()
            let starts = v.decodeStarts, discarded = v.discardedDecodes, details = v.detailDecodes
            var first = [Double](), sharp = [Double](), hit = [Double](), blank = [Double](), wait = [Double](), draw = [Double](), perform = [Double]()
            let ordinals = (1...111).map { s in s % 22 <= 11 ? s % 22 : 22 - s % 22 }
            for (sample, target) in ordinals.enumerated() {
                let wanted = try id(target)
                log.reset()
                let hits = v.prefetchHits
                let start = CACurrentMediaTime()
                v.perform(target > v.index ? .next : .previous)
                perform.append((CACurrentMediaTime() - start) * 1000)
                // 未命中预取时要等读取：原版保留上一帧并在顶部提示“正在打开”，没有可留的帧时画面才是空的。
                wait.append(v.loadingImage ? 1 : 0)
                blank.append(v.canvas.image == nil && !v.canvas.holdingFrame ? 1 : 0)
                try await poll("\(name) 第 \(sample) 次首帧") { log.first(wanted) != nil }
                try await poll("\(name) 第 \(sample) 次清晰") { log.sharp(wanted) != nil }
                first.append(((log.first(wanted)?.time ?? start) - start) * 1000)
                sharp.append(((log.sharp(wanted)?.time ?? start) - start) * 1000)
                hit.append(v.prefetchHits > hits ? 1 : 0)
                draw.append(log.maxMs)
                if sample >= 6 {
                    try await poll("预取结束") { v.operations == 0 }
                    try await Task.sleep(for: .milliseconds(30))
                    try await poll("预取结束") { v.operations == 0 }
                }
            }
            pulse.stop()
            r.series[name + ".firstMs"] = first
            r.series[name + ".sharpMs"] = sharp
            r.series[name + ".hit"] = hit
            r.series[name + ".blank"] = blank
            r.series[name + ".drawMs"] = draw
            stat(name + ".rapidFirstMs", Array(first.prefix(6)))
            stat(name + ".rapidSharpMs", Array(sharp.prefix(6)))
            stat(name + ".pacedFirstMs", Array(first.dropFirst(6)))
            stat(name + ".pacedSharpMs", Array(sharp.dropFirst(6)))
            stat(name + ".pacedPerformMs", Array(perform.dropFirst(6)))
            stat(name + ".drawMs", draw)
            r.metric(name + ".hits", Int(hit.reduce(0, +)))
            r.metric(name + ".blanks", Int(blank.reduce(0, +)))
            r.metric(name + ".waits", Int(wait.reduce(0, +)))
            r.metric(name + ".decodeStarts", v.decodeStarts - starts)
            r.metric(name + ".discardedDecodes", v.discardedDecodes - discarded)
            r.metric(name + ".detailDecodes", v.detailDecodes - details)
            r.metric(name + ".mainMaxGapMs", pulse.maximum)
            r.metric(name + ".mainP99GapMs", pulse.p99)
            try await r.snapshot(name, window.contentView?.superview)

            // 按住方向键：每 50 ms 翻一张，统计途中实际画出几张，以及松开后最后一张多久画出。
            try await settle(0)
            log.reset()
            var last = CACurrentMediaTime()
            for _ in 1...11 {
                v.perform(.next)
                last = CACurrentMediaTime()
                try await Task.sleep(for: .milliseconds(50))
            }
            let final = try id(11)
            try await poll("\(name) 按住后清晰") { log.sharp(final) != nil }
            r.metric(name + ".heldShown", log.shown)
            r.metric(name + ".heldFinalFirstMs", ((log.first(final)?.time ?? last) - last) * 1000)
            r.metric(name + ".heldFinalSharpMs", ((log.sharp(final)?.time ?? last) - last) * 1000)
        }

        g.select(index: 0)
        w.windowPreview()
        try await waitUntil("进入查看器", timeout: .seconds(10)) { w.viewing && v.displayedID != nil }
        try await run("window")
        w.toggleViewerFullScreen()
        try await waitUntil("进入全屏", timeout: .seconds(15)) {
            window.styleMask.contains(.fullScreen) && v.isImmersive && !w.transitioning
        }
        try await Task.sleep(for: .seconds(1))
        try await run("fullscreen")
        w.toggleViewerFullScreen()
        try await waitUntil("退出全屏", timeout: .seconds(15)) { !window.styleMask.contains(.fullScreen) && !w.transitioning }
        w.exitViewer()
        try r.check("切图基准完成", true)
    }
}
