import AppKit
import FolderLensCore

extension VerificationRunner {
    // 子进程改变一次性夹具，验证 IgnoreSelf 下真实外部通知的完整链路。
    nonisolated static func external(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw VerificationError("夹具操作失败 \(tool)") }
    }

    static func events(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let fixtures = options.root else { throw VerificationError("缺少夹具") }
        guard let data = options.values["data-dir"] else { throw VerificationError("缺少临时目录") }
        let base = URL(fileURLWithPath: data, isDirectory: true).deletingLastPathComponent()
            .appendingPathComponent("watch-\(UUID())", isDirectory: true)
        do {
            try await eventChecks(fixtures, base, r, w)
        } catch {
            w.browser.abandonScan()
            try await Task.detached { try FileManager.default.removeItem(at: base) }.value
            throw error
        }
        w.browser.abandonScan()
        try await Task.detached { try FileManager.default.removeItem(at: base) }.value
        try r.check("临时目录已清理", await Task.detached { !FileManager.default.fileExists(atPath: base.path) }.value)
    }

    private static func eventChecks(_ fixtures: URL, _ base: URL, _ r: Recorder, _ w: MainWindowController) async throws {
        let root = base.appendingPathComponent("watched", isDirectory: true)
        let source = fixtures.appendingPathComponent("01.jpg")
        let replacement = fixtures.appendingPathComponent("13.jpg")
        try await Task.detached {
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for i in 100...219 { try fm.copyItem(at: source, to: root.appendingPathComponent("\(i).jpg")) }
        }.value
        let b = w.browser, g = w.grid, v = w.viewer
        w.showDetails()
        b.open(root)
        try await waitUntil("监听初始扫描", timeout: .seconds(8)) { b.hasSummary && b.results.count == 120 }
        try r.check("FSEvents 已启动", !b.watchFailed)
        g.jump(to: 55)
        g.select(index: 61)
        try await waitUntil("原始预览", timeout: .seconds(5)) { w.preview.shown?.pixelWidth == 640 }
        guard let focus = g.previewID, let first = g.firstVisible, let anchor = b.results.id(at: first),
              let originalY = g.frame(at: first)?.minY else { throw VerificationError("缺少锚点") }
        let offset = originalY - g.document.visibleRect.minY
        try r.check("深位置", first > 40)
        func stable(_ stage: String) throws {
            let i = b.results.index(of: anchor)
            let y = i.flatMap(g.frame)?.minY
            try r.check(stage + " 保持 ID 和首行偏移", g.previewID == focus &&
                        g.selected.first.flatMap(b.results.id) == focus && g.firstVisible == i &&
                        abs((y ?? -1e6) - g.document.visibleRect.minY - offset) < 1)
        }
        func change(_ label: String, _ tool: String, _ args: [String], _ matches: ([ScannedFile]) -> Bool) async throws {
            let start = CACurrentMediaTime(), previous = b.reconciliations
            try await Task.detached { try external(tool, args) }.value
            while CACurrentMediaTime() - start < 8 {
                if b.reconciliations > previous && b.hasSummary && !b.reconciling {
                    let files = try await rows(w)
                    if matches(files) {
                        r.metric(label + "Ms", (CACurrentMediaTime()-start)*1000)
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            throw VerificationError("外部变更超时 " + label)
        }

        let added = root.path + "/00.jpg", renamed = root.path + "/01.jpg"
        let selected = root.path + "/161.jpg"
        try await change("add", "/bin/cp", [source.path, added]) { $0.count == 121 && $0.first?.url.path == added }
        try stable("新增")
        try await change("rename", "/bin/mv", [added, renamed]) { $0.count == 121 && $0.first?.url.path == renamed }
        try stable("改名")
        let previous = try await rows(w).first { $0.url.path == selected }
        try await change("modify", "/bin/cp", [replacement.path, selected]) { files in
            files.contains { $0.url.path == selected && $0.byteSize != previous?.byteSize &&
                $0.modified != nil && $0.modified != previous?.modified }
        }
        try await waitUntil("检查器更新", timeout: .seconds(5)) { w.preview.shown?.pixelWidth == 6000 }
        try stable("修改")
        try await change("delete", "/bin/unlink", [renamed]) { $0.count == 120 && !$0.contains { $0.url.path == renamed } }
        try stable("删除")
        try await r.snapshot("position", w.window?.contentView?.superview)

        w.window?.makeFirstResponder(g.document)
        try await prepareKeyboard(w.window)
        w.windowPreview()
        try await waitUntil("查看选中图", timeout: .seconds(5)) { v.displayedID == focus }
        try await change("modifyViewed", "/bin/cp", [source.path, selected]) { files in
            files.contains { $0.url.path == selected && $0.byteSize == previous?.byteSize }
        }
        try await waitUntil("查看器更新", timeout: .seconds(5)) { v.canvas.image?.sourcePixelWidth == 640 }
        let moved = root.path + "/161-new.jpg"
        try await change("renameViewed", "/bin/mv", [selected, moved]) { files in
            files.contains { $0.url.path == moved } && !files.contains { $0.url.path == selected }
        }
        func unavailable() -> Bool {
            v.canvas.image == nil && v.displayedID == nil && !v.message.isHidden && v.message.stringValue.contains("改名")
        }
        try await waitUntil("改名后清除旧图", timeout: .seconds(5), unavailable)
        try await r.snapshot("renamed", w.window?.contentView?.superview)
        v.move(.next)
        try await waitUntil("改名后可继续切图", timeout: .seconds(5)) { v.displayedID != nil }
        guard let id = v.displayedID, let i = b.results.index(of: id) else { throw VerificationError("文件缺失") }
        let path = try await rows(w)[i].url.path
        try await change("deleteViewed", "/bin/unlink", [path]) { $0.count == 119 && !$0.contains { $0.url.path == path } }
        try await waitUntil("删除后清除旧图", timeout: .seconds(5), unavailable)
        try await r.snapshot("deleted", w.window?.contentView?.superview)
        v.closeViewer()

        w.showGrid()
        g.select(index: 0)
        func firstWidth() -> Int? {
            (g.collectionView.item(at: g.path(0))?.view as? GridCellView)?.thumbnail?.height
        }
        try await waitUntil("网格原图", timeout: .seconds(5)) { firstWidth() != nil && g.settled }
        let oldHeight = firstWidth(), originalCount = g.thumbnails.decodeStarts
        let visible = root.path + "/100.jpg"
        try await change("modifyGrid", "/bin/cp", [replacement.path, visible]) { files in
            files.first?.url.path == visible && files.first?.byteSize != previous?.byteSize
        }
        try await waitUntil("网格同路径内容更新", timeout: .seconds(5)) {
            firstWidth() != nil && firstWidth() != oldHeight && g.settled
        }
        let work = g.thumbnails.decodeStarts - originalCount
        r.metric("gridNewDecodes", work)
        try r.check("网格复用未变更的图片", work > 0 && work < g.collectionView.visibleItems().count)

        let hidden = b.reconciliations
        try await Task.detached {
            try external("/bin/mkdir", [root.path + "/.cache"])
            try external("/usr/bin/touch", [root.path + "/.DS_Store", root.path + "/.cache/photo.jpg"])
        }.value
        try await Task.sleep(for: .seconds(1.6))
        try r.check("隐藏路径不触发核对", b.reconciliations == hidden)
        try r.check("忽略根外同前缀目录", RootWatcher.relative(root.path+"2/file", to: root.path) == nil)

        // 在扫描器遍历第一项时暂停，直到第二批事件进入监听回调。
        let gate = DispatchSemaphore(value: 0), inside = CancellationFlag(), expired = CancellationFlag()
        let start = b.reconciliations, received = b.eventsDuringRecheck
        b.setScrolling(true)
        b.traversalProbe = {
            inside.set()
            if gate.wait(timeout: .now()+6) == .timedOut { expired.set() }
        }
        defer { gate.signal(); b.traversalProbe = nil }
        try await Task.detached { try external("/bin/cp", [source.path, added]) }.value
        try await waitUntil("进入目录遍历", timeout: .seconds(5)) { inside.isSet }
        b.traversalProbe = nil
        try r.check("快速后台核对不显示进度", b.reconciling && !b.isScanning)
        try await Task.detached {
            try external("/bin/cp", [source.path, renamed])
            try external("/bin/ln", ["-s", source.path, root.path + "/link.jpg"])
        }.value
        try await waitUntil("遍历中收到事件并延迟显示进度", timeout: .seconds(4)) {
            b.eventsDuringRecheck > received && b.isScanning
        }
        try r.check("事件到达时仍在遍历", !expired.isSet && b.reconciliations == start+1)
        gate.signal()
        b.setScrolling(false)
        try await waitUntil("首轮完成", timeout: .seconds(3)) { !b.reconciling }
        let slowMs = b.recheckMs
        try await waitUntil("补扫", timeout: .seconds(12)) { b.reconciliations >= start + 2 && b.hasSummary && !b.reconciling }
        let gap = (b.recheckStarts[start+1] - b.recheckStarts[start])*1000
        r.metric("slowRecheckMs", slowMs)
        r.metric("slowStartGapMs", gap)
        try r.check("慢核对后休息四倍耗时", gap + 1 >= slowMs*5)
        let final = try await rows(w)
        try r.check("重叠事件保留，符号链接跳过", final.count == 121 && !final.contains { $0.name == "link.jpg" })
        r.metric("burstScans", b.reconciliations-start)
        let alias = base.appendingPathComponent("Alias", isDirectory: true)
        try await Task.detached { try external("/bin/ln", ["-s",root.path,alias.path]) }.value
        b.open(alias)
        try await waitUntil("别名扫描", timeout: .seconds(6)) { b.hasSummary }
        let sub = root.path + "/Nested"
        try r.check("侧栏选择别名根", w.tree.selectFolder(alias))
        try await change("aliasAddDirectory", "/bin/mkdir", [sub]) { $0.count == 121 }
        if case .finished(let summary) = b.scanState {
            try r.check("新增目录改变根节点", summary.changedParents.contains("") || summary.fullRecheck, String(describing: summary))
        }
        try await waitUntil("侧栏新建", timeout: .seconds(5)) { w.tree.visibleLabels.contains("Nested") }
        try await change("child", "/bin/cp", [source.path, sub+"/photo.jpg"]) { $0.count == 122 }
        guard case .finished(let small) = b.scanState else { throw VerificationError("没有扫描结果") }
        try r.check("别名根只核对文件父目录", small.inspected == ["Nested"] && !small.fullRecheck, small.inspected.sorted().joined())
        try await change("renameTree", "/bin/mv", [sub,root.path+"/Renamed"]) { files in
            files.count == 122 && files.contains { $0.relativePath == "Renamed/photo.jpg" }
        }
        try await waitUntil("侧栏改名", timeout: .seconds(5)) {
            w.tree.visibleLabels.contains("Renamed") && !w.tree.visibleLabels.contains("Nested")
        }
        try await change("removeTree", "/bin/mv", [root.path+"/Renamed",base.path+"/Removed"]) { $0.count == 121 }
        try await waitUntil("侧栏移除", timeout: .seconds(5)) { !w.tree.visibleLabels.contains("Renamed") }
        try r.check("侧栏刷新保持根选择", w.tree.selectedURL == alias)
        let from = b.recheckStarts.count
        for i in 0..<24 {
            try await Task.detached { try external("/bin/cp", [source.path, root.path+"/burst-\(i).jpg"]) }.value
            try await Task.sleep(for: .milliseconds(145))
        }
        try await waitUntil("连续写入收敛", timeout: .seconds(8)) { !b.reconciling && b.results.count == 145 }
        let starts = Array(b.recheckStarts.dropFirst(from))
        let intervals = zip(starts.dropFirst(),starts).map { ($0-$1)*1000 }
        r.series["continuousIntervalsMs"] = intervals
        r.metric("continuousScans", starts.count)
        try r.check("24 次连续写入核对间隔", !intervals.isEmpty && intervals.allSatisfy { $0 >= 1000 })
        let last = b.results.count-1
        g.select(index: last)
        w.window?.makeFirstResponder(g.document)
        try await prepareKeyboard(w.window)
        w.windowPreview()
        try await waitUntil("末图", timeout: .seconds(5)) { v.displayedID == b.results.id(at: last) }
        let endFiles = try await rows(w)
        let survivor = b.results.id(at: last-2)
        try await change("removeLastTwo", "/bin/mv", [endFiles[last-1].url.path, endFiles[last].url.path, base.path]) {
            $0.count == 143
        }
        try await waitUntil("末图被移除", timeout: .seconds(5), unavailable)
        v.move(.previous)
        try await waitUntil("切到幸存邻居", timeout: .seconds(5)) { v.displayedID == survivor }
        try r.check("末两张消失仍能切图", survivor != nil && v.canvas.image != nil)
        let invalid = endFiles[last-2].url.path
        try await change("invalidViewed", "/bin/cp", [fixtures.path+"/12.txt", invalid]) {
            $0.last?.url.path == invalid && $0.last?.byteSize == 1
        }
        try await waitUntil("解码失败清空状态", timeout: .seconds(5)) {
            v.canvas.image == nil && v.displayedID == nil && !v.message.isHidden && v.message.stringValue.contains("无法读取")
        }
        try r.check("不可读时不保留缩放比例", v.scaleText.isEmpty)
        v.closeViewer()
        b.open(fixtures)
        try await waitUntil("换根", timeout: .seconds(8)) { b.hasSummary }
        let old = b.reconciliations
        try await Task.detached { try external("/bin/unlink", [added]) }.value
        try await Task.sleep(for: .seconds(1.4))
        try r.check("旧根事件不触发新扫描", b.reconciliations == old && b.results.count == 22)
        try await largeWatch(base, r, w)
    }

    private static func largeWatch(_ base: URL, _ r: Recorder, _ w: MainWindowController) async throws {
        let root = base.appendingPathComponent("large", isDirectory: true)
        let b = w.browser
        try await Task.detached {
            let fm = FileManager.default
            for i in 0..<200 {
                let dir = root.appendingPathComponent("bucket-\(i)", isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try autoreleasepool {
                    for j in 0..<500 { try Data([0]).write(to: dir.appendingPathComponent("\(j).txt")) }
                }
            }
        }.value
        w.category(.all)
        w.showDetails()
        b.open(root)
        try await waitUntil("十万文件扫描中", timeout: .seconds(40)) { b.isScanning && b.results.count > 0 }
        let target = root.path+"/bucket-99/123.txt"
        let before = b.reconciliations
        try await Task.detached { try external("/usr/bin/touch", [target]) }.value
        try await prepareKeyboard(w.window)
        try shortcut(".", code: 47)
        try await waitUntil("停止", timeout: .seconds(8)) { !b.isScanning }
        let partial = b.results.count
        try await Task.detached { try external("/usr/bin/touch", [target]) }.value
        try await Task.sleep(for: .seconds(1.8))
        try r.check("停止后不再自动扫描", partial < 100000 && b.results.count == partial && b.reconciliations == before)
        try await prepareKeyboard(w.window)
        try shortcut("r", code: 15)
        try await waitUntil("恢复扫描", timeout: .seconds(60)) { b.hasSummary && b.results.count == 100000 }
        let start = CACurrentMediaTime()
        try await Task.detached { try external("/bin/cp", [base.path+"/Removed/photo.jpg", target]) }.value
        try await waitUntil("十万文件增量核对", timeout: .seconds(12)) { b.reconciliations > before && !b.reconciling }
        r.metric("largeLatencyMs", (CACurrentMediaTime()-start)*1000)
        r.metric("largeRecheckMs", b.recheckMs)
        guard case .finished(let report) = b.scanState, let db = b.catalog else { throw VerificationError("缺少核对结果") }
        let changed = try await Task.detached {
            var q = FileQuery()
            q.search = "123.txt"
            let result = try db.snapshot(query: q)
            return try db.read(Array(result.ids(in: 0..<result.count))).values.contains {
                $0.url.path == target && ($0.byteSize ?? -1) > 1
            }
        }.value
        try r.check("十万文件核对范围", changed && !report.fullRecheck && report.inspected == ["bucket-99"] &&
                    report.files == 100000, report.inspected.sorted().joined(separator: ","))
    }
}
