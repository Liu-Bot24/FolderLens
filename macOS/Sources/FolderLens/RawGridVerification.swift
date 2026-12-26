import AppKit
import FolderLensCore

extension VerificationRunner {
    static func rawGrid(_ o: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = o.root, let data = w.browser.dataDir else { throw VerificationError("需要本地样本") }
        let dir = data.appendingPathComponent("raw-\(UUID())", isDirectory:true)
        let samples = try await Task.detached {
            let fm = FileManager.default
            let files = try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
                .filter { $0.pathExtension.lowercased() == "arw" }.sorted { $0.path < $1.path }
            guard files.count == 4 else { throw VerificationError("需要四张 ARW") }
            try fm.createDirectory(at:dir,withIntermediateDirectories:false)
            for i in 0..<500 {
                try fm.linkItem(at:files[i%4],to:dir.appendingPathComponent("\(i).arw"))
            }
            return files
        }.value
        let old = o.scenario == "raw-baseline"
        let grid = w.grid, cv = w.grid.collectionView!
        grid.thumbnails.measureBaseline = old
        func ready(_ i:Int) -> Bool {
            guard w.browser.results.count == 500 else { return false }
            let paths = cv.indexPathsForVisibleItems()
            return paths.contains(grid.path(i)) && paths.allSatisfy { (cv.item(at:$0) as? GridItem)?.cell.thumbnail != nil }
        }
        let start = CACurrentMediaTime()
        w.browser.open(dir)
        while !ready(0) {
            if CACurrentMediaTime()-start > 30 { throw VerificationError("首屏超时") }
            try await Task.sleep(for:.milliseconds(4))
        }
        cv.displayIfNeeded()
        r.metric("firstScreenMs",(CACurrentMediaTime()-start)*1000)
        r.metric("visible",cv.indexPathsForVisibleItems().count)
        let size = Int(GridViewController.thumbnailSide * (w.window?.backingScaleFactor ?? 2))
        let files = try await rows(w)
        for path in cv.indexPathsForVisibleItems() {
            let i = grid.ordinal(path), file = files[i]
            let image = grid.thumbnails.cached(file.url,pixelSize:size,file:file)
            try r.check("网格来源及方向 \(i)", image != nil && (image?.origin == .camera) == !old &&
                ((image?.width ?? 0) > (image?.height ?? 0)) == (i%4 == 0))
        }
        var gap = 0.0, last = CACurrentMediaTime()
        let pulse = Timer(timeInterval:0.005,repeats:true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                gap = max(gap,(now-last)*1000)
                last = now
            }
        }
        RunLoop.main.add(pulse,forMode:.common)
        defer { pulse.invalidate() }
        let scroll = CACurrentMediaTime()
        for i in stride(from:5,through:500,by:5) {
            grid.jump(to:min(499,i))
            try await Task.sleep(for:.milliseconds(12))
        }
        try await waitUntil("末屏加载",timeout:.seconds(125)) { ready(499) }
        pulse.invalidate()
        r.metric("scrollToLastMs",(CACurrentMediaTime()-scroll)*1000)
        r.metric("maxMainGapMs",gap)
        var usage = rusage()
        guard getrusage(RUSAGE_SELF,&usage) == 0 else { throw VerificationError("峰值读取失败") }
        r.metric("peakMiB",Double(usage.ru_maxrss)/1048576)
        let single = try await Task.detached {
            let t = CACurrentMediaTime()
            for url in samples {
                _ = try old ? ImageDecoding.baseline(url:url,size:size) : ImageDecoding.decode(url:url,maxPixelSize:size)
            }
            return (CACurrentMediaTime()-t)*250
        }.value
        r.metric("singleMs",single)
        try await Task.detached { try FileManager.default.removeItem(at:dir) }.value
        try r.check("主线程间隔",old || gap <= 50,"\(gap) ms")
    }
}
