import AppKit
import FolderLensCore

extension VerificationRunner {
    /// 网格缩略图和详情列表的加载测速。用相机样张（ARW 和 JPG 成对）在数据目录里硬链接出整夹照片，
    /// 量：没有缩略图缓存时的首屏、逐屏往下翻每屏补齐、快速划到末尾后末屏补齐、只有磁盘缓存时重开的首屏、
    /// 缓存和未缓存交错时的首屏（交错的是解码快的 JPG 或解码慢的大 PNG），以及详情列表首屏和末屏“尺寸”列读齐。样张内容已在系统文件缓存里，量的是解码和调度，不含磁盘读取。
    static func gridBench(_ o: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = o.root, let data = w.browser.dataDir else { throw VerificationError("需要本地样本") }
        func folder(_ pairs: Int) async throws -> URL {
            let dir = data.appendingPathComponent("bench-\(UUID())", isDirectory: true)
            try await Task.detached {
                let fm = FileManager.default
                let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                let raw = files.filter { $0.pathExtension.lowercased() == "arw" }.sorted { $0.path < $1.path }
                let jpg = files.filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.path < $1.path }
                guard !raw.isEmpty, raw.count == jpg.count else { throw VerificationError("需要成对的 ARW 和 JPG") }
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                for i in 0..<pairs {
                    let name = "DSC\(10000 + i)"
                    try fm.linkItem(at: raw[i % raw.count], to: dir.appendingPathComponent(name + ".ARW"))
                    try fm.linkItem(at: jpg[i % jpg.count], to: dir.appendingPathComponent(name + ".JPG"))
                }
            }.value
            return dir
        }
        func cpu() -> Double {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        }
        func peak() -> Double {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_maxrss) / 1048576
        }
        func until(_ what: String, _ seconds: Double = 60, _ condition: () -> Bool) async throws -> Double {
            let start = CACurrentMediaTime()
            while !condition() {
                if CACurrentMediaTime() - start > seconds { throw VerificationError("\(what)超时") }
                try await Task.sleep(for: .milliseconds(2))
            }
            return (CACurrentMediaTime() - start) * 1000
        }
        func stat(_ name: String, _ values: [Double]) {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return }
            r.metric(name + ".median", sorted[sorted.count / 2])
            r.metric(name + ".max", sorted.last!)
        }
        w.showGrid()
        let b = w.browser, grid = w.grid, cv = grid.collectionView!, pairs = 300
        let dir = try await folder(pairs)
        func complete(_ folder: URL) -> Bool {
            let paths = cv.indexPathsForVisibleItems()
            return b.results.count == pairs * 2 && !paths.isEmpty && paths.allSatisfy { p in
                guard let item = cv.item(at: p) as? GridItem, let path = item.representedPath else { return false }
                return path.hasPrefix(folder.path) && item.rowID == b.results.id(at: grid.ordinal(p)) && item.cell.thumbnail != nil
            }
        }

        // 首屏：没有缩略图缓存（新文件夹的路径不同，磁盘缓存里没有它们）。
        let cpu0 = cpu()
        var start = CACurrentMediaTime()
        b.open(dir)
        var scanMs: Double?, firstMs: Double?
        while scanMs == nil || firstMs == nil {
            let t = (CACurrentMediaTime() - start) * 1000
            if scanMs == nil, !b.isScanning, b.root?.path == dir.path, b.results.count == pairs * 2 { scanMs = t }
            if firstMs == nil, complete(dir) { firstMs = t }
            if t > 60000 { throw VerificationError("首屏超时") }
            try await Task.sleep(for: .milliseconds(2))
        }
        r.metric("scanMs", scanMs!)
        r.metric("coldFirstMs", firstMs!)
        let screen = cv.indexPathsForVisibleItems().count
        r.metric("visible", screen)
        // 原版 RecordMetadata：首屏解码过的 JPG 已把尺寸写进目录，列表不必再打开这些文件（RAW 是相机预览，不记）。
        if let catalog = b.catalog {
            let jpg = cv.indexPathsForVisibleItems().compactMap { p -> Int64? in
                guard let item = cv.item(at: p) as? GridItem, item.representedPath?.lowercased().hasSuffix(".jpg") == true else { return nil }
                return b.results.id(at: grid.ordinal(p))
            }
            var stored = 0
            for _ in 0..<50 {
                stored = try await Task.detached { try catalog.metrics(jpg, probe: false, cancelled: { false }) }.value
                    .values.filter { $0.state == .ready && $0.width != nil }.count
                if stored == jpg.count { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            r.metric("firstScreenJPG", jpg.count)
            r.metric("firstScreenRecorded", stored)
        }
        // 原版卡片名字下的尺寸、格式和大小：JPG 取自缩略图，ARW 是相机预览，向目录要原图尺寸。
        let shownPaths = cv.indexPathsForVisibleItems().compactMap { (cv.item(at: $0) as? GridItem)?.representedPath }
        let expected = await Task.detached { () -> [String: String] in
            var lines: [String: String] = [:]
            for path in shownPaths {
                let url = URL(fileURLWithPath: path)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
                      let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? nil else { continue }
                let turned = (info[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                lines[path] = "\(turned ? h : w) × \(turned ? w : h)  \(url.pathExtension.uppercased()) · \(size)"
            }
            return lines
        }.value
        func cardLines() -> [String: String] {
            var lines: [String: String] = [:]
            for p in cv.indexPathsForVisibleItems() {
                guard let item = cv.item(at: p) as? GridItem, let path = item.representedPath, let info = item.cell.info else { continue }
                lines[path] = info.text + " · " + info.size
            }
            return lines
        }
        let infoMs = try await until("卡片尺寸") { cardLines() == expected }
        r.metric("cardInfoMs", infoMs)
        try r.check("卡片显示原图尺寸、格式和大小（RAW 取原图尺寸而不是预览尺寸）",
                    expected.count == shownPaths.count && expected.keys.contains { $0.hasSuffix(".ARW") }, "\(expected.count)/\(shownPaths.count)")
        let drawn = cv.indexPathsForVisibleItems().compactMap { (cv.item(at: $0) as? GridItem)?.cell.drawnInfo }
        try r.check("默认宽度下信息行不截断数字（放不下时省掉格式）", drawn.count == shownPaths.count && drawn.allSatisfy { !$0.truncated },
                    drawn.map(\.line).prefix(2).joined(separator: " | "))

        // 逐屏往下翻，每屏等补齐再翻下一屏。翻页和下面的快速滑动都按固定位置（每屏按 25 张算），
        // 卡片高度不同、一屏张数不同时，各版本走过同样的文件。
        let page = 25
        var pages: [Double] = []
        for k in 1...8 {
            grid.jump(to: min(pairs * 2 - 1, k * page))
            pages.append(try await until("第 \(k) 屏") { complete(dir) })
        }
        stat("pageFillMs", pages)

        // 快速划到末尾：每帧前进 8 张（约三分之一屏），停下后量末屏补齐。
        let flickCPU = cpu()
        var index = 9 * page
        while index < pairs * 2 - 1 {
            grid.jump(to: index)
            try await Task.sleep(for: .milliseconds(16))
            index += 8
        }
        grid.jumpToEnd()
        start = CACurrentMediaTime()
        r.metric("flickLastMs", try await until("末屏") { complete(dir) })
        r.metric("flickCPUms", (cpu() - flickCPU) * 1000)
        r.metric("gridCPUms", (cpu() - cpu0) * 1000)
        r.metric("peakGridMiB", peak())
        r.metric("decodeRequests", grid.thumbnails.decodeStarts)
        let size = grid.thumbnailPixels
        let files = try await rows(w)
        for p in cv.indexPathsForVisibleItems() {
            let file = files[grid.ordinal(p)]
            guard let image = grid.thumbnails.cached(file.url, pixelSize: size, file: file) else {
                throw VerificationError("缺少缩略图 \(file.name)")
            }
            try r.check("缩略图尺寸和方向 \(file.name)", max(image.width, image.height) == size &&
                (image.width > image.height) == (image.sourcePixelWidth > image.sourcePixelHeight),
                "\(image.width)×\(image.height) 原图 \(image.sourcePixelWidth)×\(image.sourcePixelHeight)")
        }

        // 详情列表：另一个新文件夹，“尺寸”列尚未读取。
        let list = try await folder(150)
        grid.switchView(details: true)
        let table = grid.table
        func listed() -> Bool {
            let column = table.column(withIdentifier: .init(Catalog.Sort.pixels.rawValue))
            let range = table.rows(in: table.visibleRect)
            guard b.root?.path == list.path, b.results.count == 300, column >= 0, range.length > 0 else { return false }
            for row in range.location..<(range.location + range.length) {
                guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? DetailCell,
                      cell.textField?.stringValue.contains("×") == true else { return false }
            }
            return true
        }
        start = CACurrentMediaTime()
        b.open(list)
        _ = try await until("列表首屏") { listed() }
        r.metric("listFirstMs", (CACurrentMediaTime() - start) * 1000)
        grid.jumpToEnd()
        r.metric("listLastMs", try await until("列表末屏") { listed() })
        r.metric("peakListMiB", peak())

        // 只有磁盘缓存：清掉内存里的缩略图，回到第一个文件夹。
        grid.switchView(details: false)
        try await Task.sleep(for: .seconds(2))
        grid.thumbnails.removeAll()
        start = CACurrentMediaTime()
        b.open(dir)
        r.metric("warmFirstMs", try await until("磁盘缓存首屏") { complete(dir) })
        r.metric("peakWarmMiB", peak())

        // 缓存和未缓存交错：在已有磁盘缓存的文件之间插入新文件（名字排在它们后面），重开后量
        // 首屏里有缓存的卡片全部出图的时间，和整屏出图的时间。先插相机 JPG（有内嵌大预览，解码快），
        // 再插 5K PNG（没有内嵌缩略图，每张整张解码约 0.1 秒，代表慢盘、网络盘上解码慢的文件）。
        var total = pairs * 2
        func interleaved(_ tag: String, _ make: @escaping @Sendable () throws -> Set<String>) async throws {
            let fresh = try await Task.detached(operation: make).value
            total += fresh.count
            let expected = total
            func shown(_ include: (String) -> Bool) -> Bool {
                let paths = cv.indexPathsForVisibleItems()
                guard b.results.count == expected, !paths.isEmpty else { return false }
                return paths.allSatisfy { p in
                    guard let item = cv.item(at: p) as? GridItem, let path = item.representedPath else { return false }
                    return !include(path) || (item.rowID == b.results.id(at: grid.ordinal(p)) && item.cell.thumbnail != nil)
                }
            }
            // 等上一轮的磁盘缓存写完，这一轮只有新插入的文件没有缓存。
            try await Task.sleep(for: .seconds(1))
            grid.thumbnails.removeAll()
            let start = CACurrentMediaTime()
            b.open(dir)
            var cachedMs: Double?, allMs: Double?
            while cachedMs == nil || allMs == nil {
                let t = (CACurrentMediaTime() - start) * 1000
                if cachedMs == nil, shown({ !fresh.contains($0) }) { cachedMs = t }
                if allMs == nil, shown({ _ in true }) { allMs = t }
                if t > 60000 { throw VerificationError("交错首屏超时") }
                try await Task.sleep(for: .milliseconds(2))
            }
            let visible = cv.indexPathsForVisibleItems().compactMap { (cv.item(at: $0) as? GridItem)?.representedPath }
            r.metric(tag + "Fresh", visible.filter(fresh.contains).count)
            r.metric(tag + "CachedMs", cachedMs!)
            r.metric(tag + "FirstMs", allMs!)
        }
        try await interleaved("mixed") {
            let fm = FileManager.default
            let jpg = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.path < $1.path }
            var added = Set<String>()
            for i in 0..<24 {
                let link = dir.appendingPathComponent("DSC\(10000 + i)b.JPG")
                try fm.linkItem(at: jpg[(i + 1) % jpg.count], to: link)
                added.insert(link.path)
            }
            return added
        }
        let png = data.appendingPathComponent("bench-slow-\(UUID()).png")
        try await interleaved("slow") {
            // 5120×2880：横竖渐变加低位噪点，像截图，约 9 MB。
            let width = 5120, height = 2880
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let base = context.data?.assumingMemoryBound(to: UInt8.self) else { throw VerificationError("无法生成 PNG") }
            var seed: UInt32 = 7
            for y in 0..<height {
                let row = base + y * width * 4
                for x in 0..<width {
                    seed = seed &* 1664525 &+ 1013904223
                    row[x * 4] = UInt8(x * 255 / width)
                    row[x * 4 + 1] = UInt8(y * 255 / height)
                    row[x * 4 + 2] = UInt8(truncatingIfNeeded: (x ^ y) & 0xff | Int(seed >> 30))
                }
            }
            guard let image = context.makeImage(),
                  let out = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) else { throw VerificationError("无法生成 PNG") }
            CGImageDestinationAddImage(out, image, nil)
            guard CGImageDestinationFinalize(out) else { throw VerificationError("无法生成 PNG") }
            var added = Set<String>()
            for i in 0..<24 {
                let link = dir.appendingPathComponent("DSC\(10000 + i)c.PNG")
                try FileManager.default.linkItem(at: png, to: link)
                added.insert(link.path)
            }
            return added
        }

        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        r.metric("peakMiB", Double(usage.ru_maxrss) / 1048576)
        if let store = grid.thumbnails.store { r.metric("cacheStores", store.statistics().stores) }
        // 卡片截图放在所有读数之后：整窗口位图和 PNG 编码约 35 MiB，放在前面会算进峰值内存。
        _ = try await until("截图前卡片尺寸") {
            cv.indexPathsForVisibleItems().allSatisfy { (cv.item(at: $0) as? GridItem)?.cell.info?.pixels != nil }
        }
        try await r.snapshot("cards", w.window?.contentView?.superview)
        try await Task.detached {
            try FileManager.default.removeItem(at: dir)
            try FileManager.default.removeItem(at: list)
            try FileManager.default.removeItem(at: png)
        }.value
    }
}
