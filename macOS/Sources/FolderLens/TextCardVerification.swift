import AppKit
import FolderLensCore

extension VerificationRunner {
    /// 原版 VerifyTextThumbnails：文本和 Markdown 卡片显示文档开头。最小卡片不读正文；放大只多读、不超过 2048 字节；
    /// 缩小再放大不重读；文件变了不沿用旧摘录；读不了的显示图标和原因；离屏摘录有上限。
    static func textCards(_ r: Recorder, _ w: MainWindowController) async throws {
        let b = w.browser, g = w.grid
        guard let data = b.dataDir else { throw VerificationError("缺少独立用户库") }
        let folder = data.appendingPathComponent("text-cards", isDirectory: true)
        let content = "文字摘录示例\n\n  \n在文件列表中，直接查看文档开头。\n缩略图放大后可以显示更多文字；缩小时保留清楚的排版。\n这是一份包含中文、English 和数字 123 的说明。\n"
        let readme = folder.appendingPathComponent("readme.md")
        try await Task.detached {
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            try Data(String(repeating: content, count: 20000).utf8).write(to: folder.appendingPathComponent("notes.txt"))
            try Data(("# 项目使用说明\n\n" + content + "\n![不加载网络图片](https://example.invalid/image.png)\n").utf8).write(to: readme)
            guard let narrow = "前言：GB18030 编码的文本\n第二行".data(using: gb),
                  let wide = "UTF-16 文本\n第二行".data(using: .utf16LittleEndian) else { throw VerificationError("无法编码夹具") }
            try narrow.write(to: folder.appendingPathComponent("gb.txt"))
            try (Data([0xff, 0xfe]) + wide).write(to: folder.appendingPathComponent("wide.txt"))
            try Data([0x41, 0, 0x42, 0x43]).write(to: folder.appendingPathComponent("binary.txt"))
            try Data().write(to: folder.appendingPathComponent("empty.txt"))
        }.value
        let readable = ["notes.txt", "readme.md", "gb.txt", "wide.txt"]
        var reads: [Int] = []
        g.excerpts.onRead = { reads.append($0) }
        defer { g.excerpts.onRead = nil }
        let slider = g.statusBar.slider
        func resize(_ size: Double) {
            slider.doubleValue = size
            _ = slider.sendAction(slider.action, to: slider.target)
        }
        func cards() -> [String: GridItem] {
            var items: [String: GridItem] = [:]
            for path in g.collectionView.indexPathsForVisibleItems() {
                if let item = g.collectionView.item(at: path) as? GridItem { items[item.cell.title] = item }
            }
            return items
        }
        w.category(.all)
        w.showGrid()
        // 留出三列最大卡片的宽度，六个夹具要能同时进入视口。
        guard let window = w.window, let split = w.tree.parent as? NSSplitViewController else {
            throw VerificationError("未找到分栏")
        }
        split.splitViewItems[2].isCollapsed = true
        window.contentView?.layoutSubtreeIfNeeded()
        resize(100)
        b.open(folder)
        try await waitUntil("扫描", timeout: .seconds(20)) { b.hasSummary }
        try await waitUntil("卡片", timeout: .seconds(10)) { cards().count == 6 && g.settled }
        try await Task.sleep(for: .milliseconds(300))
        try r.check("最小卡片不读正文", reads.isEmpty, "\(reads)")
        try r.check("最小卡片显示图标", cards().values.allSatisfy { $0.cell.shownExcerpt == nil && $0.cell.icon != nil })
        try await r.snapshot("text-100", w.window?.contentView?.superview)

        for size in [132.0, 160, 240, 300] {
            resize(size)
            try await waitUntil("卡片 \(Int(size))", timeout: .seconds(10)) {
                let shown = cards()
                return g.settled && shown.count == 6 && readable.allSatisfy { shown[$0]?.cell.shownExcerpt != nil }
            }
            let shown = cards()
            var lines: [String: Int] = [:]
            for name in readable {
                guard let cell = shown[name]?.cell, let excerpt = cell.shownExcerpt else { throw VerificationError("缺少 "+name) }
                let box = GridCellView.textBox(cardWidth: cell.bounds.width)
                let layout = TextCardLayout(width: Double(box.width), height: Double(box.height))
                let blank = excerpt.text.split(separator: "\n", omittingEmptySubsequences: false).contains { $0.allSatisfy(\.isWhitespace) }
                try r.check("\(name) \(Int(size)) 显示开头、不超过字数和行数、没有空行",
                            !excerpt.text.isEmpty && excerpt.text.utf16.count <= layout.characters &&
                            excerpt.lines.count <= layout.lines && !blank,
                            "\(excerpt.text.utf16.count)/\(layout.characters) \(excerpt.lines.count)/\(layout.lines)")
                lines[name] = excerpt.lines.count
            }
            try r.check("编码与阅读器相同 \(Int(size))",
                        shown["gb.txt"]?.cell.shownExcerpt?.text.hasPrefix("前言：GB18030") == true &&
                        shown["wide.txt"]?.cell.shownExcerpt?.text.hasPrefix("UTF-16 文本") == true &&
                        shown["readme.md"]?.cell.shownExcerpt?.text.hasPrefix("# 项目使用说明\n文字摘录示例") == true)
            try r.check("读不了的显示图标和原因 \(Int(size))",
                        shown["binary.txt"]?.cell.shownExcerpt == nil && shown["binary.txt"]?.cell.icon != nil &&
                        shown["binary.txt"]?.cell.toolTip?.contains("二进制") == true)
            try r.check("空文件显示图标 \(Int(size))",
                        shown["empty.txt"]?.cell.shownExcerpt == nil && shown["empty.txt"]?.cell.icon != nil)
            r.metric("lines\(Int(size))", Double(lines["notes.txt"] ?? 0))
            r.metric("reads\(Int(size))", Double(reads.count))
            try await r.snapshot("text-\(Int(size))", w.window?.contentView?.superview)
            if size == 160 {
                window.displayIfNeeded()
                try await r.mediaSnapshot("text-window", window)
            }
        }
        try r.check("大卡片补读更多字节", reads.contains(512) && reads.contains(2048), "\(reads)")
        let warm = reads.count
        for size in [160.0, 100, 300] {
            resize(size)
            try await Task.sleep(for: .milliseconds(250))
        }
        try await waitUntil("回到 300", timeout: .seconds(10)) {
            let shown = cards()
            return g.settled && readable.allSatisfy { shown[$0]?.cell.shownExcerpt != nil }
        }
        try r.check("缩小再放大不重读", reads.count == warm, "\(warm) → \(reads.count)")
        try r.check("每次读取不超过 2048 字节", reads.allSatisfy { $0 <= 2048 } && !reads.isEmpty, "\(reads)")

        // 文件内容变了：卡片显示新的开头，不沿用旧摘录。
        // RootWatcher 忽略本进程的写入，模拟编辑器从外部原子替换文件。
        try r.check("文件监听已启动", !b.watchFailed)
        try await Task.detached {
            let replacement = data.appendingPathComponent("replacement.md")
            try Data("# 改过的标题\n\n新的正文".utf8).write(to: replacement)
            try external("/bin/mv", [replacement.path, readme.path])
        }.value
        try await waitUntil("改过的文件", timeout: .seconds(15)) {
            cards()["readme.md"]?.cell.shownExcerpt?.text == "# 改过的标题\n新的正文"
        }
        try r.check("改过的文件显示新开头", true)

        // 离屏摘录最多 128 份，可见卡片的不丢。
        let visible = cards().count
        for n in 0..<150 {
            let url = folder.appendingPathComponent("offscreen-\(n).txt")
            let file = ScannedFile(url: url, relativePath: url.lastPathComponent, name: url.lastPathComponent,
                                   kind: .text, byteSize: 6, modified: Date(timeIntervalSince1970: 1))
            g.excerpts.store(file, .read(TextExcerpt(text: "cached", bytes: 1024, atEnd: true)))
        }
        let shown = cards()
        let kept = try await rows(w).filter { readable.contains($0.name) }.allSatisfy { g.excerpts.cached($0) != nil }
        try r.check("离屏摘录有上限、可见卡片保留",
                    g.excerpts.count <= TextExcerpts.offscreenLimit + visible && kept && shown.count == visible,
                    "\(g.excerpts.count) 份，可见 \(visible)")
        r.metric("excerptReads", Double(reads.count))

        // 排一张最大卡片的字要多久（主线程上，每张卡片每个大小排一次）。
        let full = TextCardLayout(width: 264, height: 264)
        let sample = full.display(String(repeating: content, count: 20))
        var times: [Double] = []
        for _ in 0..<50 {
            let start = CACurrentMediaTime()
            _ = ExcerptLines(sample, width: 264, maxLines: full.lines)
            times.append((CACurrentMediaTime() - start) * 1000)
        }
        r.metric("layoutMs", times.sorted()[times.count / 2])

        // 500 个文本文件快速滚到底：主线程最长间隔不超过 50 毫秒，停下后可见卡片都显示开头。
        let many = data.appendingPathComponent("text-scroll", isDirectory: true)
        try await Task.detached {
            try FileManager.default.createDirectory(at: many, withIntermediateDirectories: true)
            for n in 0..<500 {
                let body = (0..<40).map { "第 \(n) 份第 \($0) 行：在文件列表中直接查看文档开头。Line \($0) of file \(n)." }
                try Data(body.joined(separator: "\n").utf8).write(to: many.appendingPathComponent(String(format: "%03d.txt", n)))
            }
        }.value
        resize(160)
        let before = reads.count
        b.open(many)
        try await waitUntil("扫描 500", timeout: .seconds(20)) { b.hasSummary && b.results.count == 500 }
        func allShown() -> Bool {
            let shown = cards()
            return g.settled && !shown.isEmpty && shown.values.allSatisfy { $0.cell.shownExcerpt != nil }
        }
        try await waitUntil("首屏文字", timeout: .seconds(10)) { allShown() }
        var gap = 0.0, last = CACurrentMediaTime()
        let pulse = Timer(timeInterval: 0.005, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                gap = max(gap, (now - last) * 1000)
                last = now
            }
        }
        RunLoop.main.add(pulse, forMode: .common)
        defer { pulse.invalidate() }
        for i in stride(from: 5, through: 500, by: 5) {
            g.jump(to: min(499, i))
            try await Task.sleep(for: .milliseconds(12))
        }
        try await waitUntil("末屏文字", timeout: .seconds(20)) { allShown() }
        pulse.invalidate()
        r.metric("maxMainGapMs", gap)
        r.metric("scrollReads", Double(reads.count - before))
        try r.check("滚动时主线程间隔不超过 50 ms", gap <= 50, "\(gap) ms")
        let last499 = cards()["499.txt"]?.cell.shownExcerpt?.text.hasPrefix("第 499 份第 0 行") == true
        try r.check("停下后末屏卡片显示各自开头", last499)
        try await r.snapshot("text-scroll", w.window?.contentView?.superview)
    }
}
