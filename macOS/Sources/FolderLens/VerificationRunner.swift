import AppKit
import CryptoKit
import ScreenCaptureKit
import FolderLensCore
import Foundation

/// Runs a scripted verification scenario inside the real app when launched with
/// `--verify <scenario> --out <dir> [--root <folder>]`. It drives the app the way the
/// UI would, writes window snapshots (PNG) and result.json, then quits.
/// Without those arguments it does nothing.
@MainActor
enum VerificationRunner {
    struct Options {
        let scenario: String
        let outputDirectory: URL
        let values: [String: String]
        var root: URL? { values["root"].map { URL(fileURLWithPath: $0, isDirectory: true) } }
    }

    static func parse(_ argv: [String]) -> Options? {
        var values: [String: String] = [:]
        var index = 1
        while index < argv.count {
            let key = argv[index]
            if key.hasPrefix("--"), index + 1 < argv.count {
                values[String(key.dropFirst(2))] = argv[index + 1]
                index += 2
            } else {
                index += 1
            }
        }
        guard let scenario = values["verify"], let out = values["out"] else { return nil }
        return Options(scenario: scenario, outputDirectory: URL(fileURLWithPath: out, isDirectory: true), values: values)
    }

    static func startIfRequested(browser: BrowserController, window: MainWindowController) {
        guard let options = parse(CommandLine.arguments) else { return }
        Task { @MainActor in
            let recorder = Recorder(options: options)
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "FolderLens 验证")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                try await Task.detached {
                    try FileManager.default.createDirectory(at: options.outputDirectory, withIntermediateDirectories: true)
                }.value
                try await waitUntil("main window visible", timeout: .seconds(10)) { window.window?.isVisible == true }
                try await Task.sleep(for: .milliseconds(300))
                recorder.metric("occluded", window.window?.occlusionState.contains(.visible) == true ? 0 : 1)
                if ["browse-preview", "browse-many", "scan-large", "scan-anchor", "switch-root",
                    "permission", "scan-photos", "navigation", "scale-million"].contains(options.scenario) {
                    window.category(.all)
                    window.showGrid()
                }
                switch options.scenario {
                case "inspector": try await verifyInspector(options,recorder,window)
                case "fullscreen-folders": try await verifyFullScreenFolders(options,recorder,window)
                case "directory-mode": try await verifyDirectoryMode(options,recorder,window)
                case "parity": try await parity(options,recorder,window)
                case "soak": try await soak(options,recorder,window)
                case "offline-stress": try await offlineStress(recorder,window)
                case "slow-fs": try await slowFS(recorder,window)
                case "raw-grid","raw-baseline": try await rawGrid(options,recorder,window)
                case "raw-view": try await rawView(options,recorder,window)
                case "grid-bench": try await gridBench(options,recorder,window)
                case "text-cards": try await textCards(recorder,window)
                case "motion": try await motion(recorder,window)
                case "file-edits": try await fileEdits(recorder,window)
                case "restart", "identity", "offline", "exfat", "exfat-weak", "corrupt", "collections", "stars", "saved-view":
                    try await verifyLibrary(options, recorder, window)
                case "media", "playback", "media-scroll", "finder":
                    try await media(options, recorder, window)
                case "reading","markdown","advanced","grouping","group-million":
                    try await sliceSeven(options,recorder,window)
                case "fsevents":
                    try await events(options, recorder, window)
                case "viewer-large":
                    try await viewerLarge(options, recorder, window)
                case "viewer-memory":
                    try await viewerMemory(options, recorder, window)
                case "image-switch":
                    try await imageSwitch(options, recorder, window)
                case "filmstrip": try await filmstrip(options, recorder, window)
                case "viewer":
                    try await viewer(options, recorder, window)
                case "raw-probe":
                    try await rawProbe(options, recorder, window)
                case "query-mixed":
                    try await mixed(options, recorder, window)
                case "details-scan":
                    try await detailsScan(options, recorder, window)
                case "scale-million":
                    try await scale(options, recorder, window)
                case "launch":
                    try await recorder.snapshot("main-window", window.window?.contentView?.superview)
                case "browse-preview":
                    try await browsePreview(options, recorder, window)
                case "browse-many":
                    try await browseMany(options, recorder, window)
                case "navigation":
                    try await navigation(options, recorder, window)
                case "scan-photos":
                    try await scanPhotos(options, recorder, window)
                case "scan-large", "scan-anchor", "switch-root", "permission":
                    try await scanScenario(options, recorder, window)
                default:
                    throw VerificationError("unknown scenario \(options.scenario)")
                }
                await recorder.finish(status: "PASS", detail: nil)
            } catch {
                try? await recorder.snapshot("failure", window.window?.contentView?.superview)
                await recorder.finish(status: "FAIL", detail: String(describing: error))
            }
            NSApp.terminate(nil)
        }
    }

    // MARK: Scenarios

    /// Colour fixture: open, scan, check the file set, select images and prove by pixel
    /// sampling that the preview shows the selected image; rapid selection keeps the last.
    private static func browsePreview(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("--root is required") }
        let before = try await Task.detached { try hashTree(root) }.value
        let expectedPaths = try await Task.detached { try visibleFiles(root) }.value
        try r.check("fixture folder has files", !expectedPaths.isEmpty, root.path)

        let started = ContinuousClock.now
        w.browser.open(root)
        try await waitUntil("scan finished", timeout: .seconds(60)) { !w.browser.isScanning }
        r.metric("scanMilliseconds", ms(ContinuousClock.now - started))
        let files = try await rows(w)
        let listed = files.map(\.relativePath)
        try r.check("all visible files listed", Set(listed) == Set(expectedPaths),
                    "listed \(listed.sorted()) expected \(expectedPaths.sorted())")
        try r.check("hidden files skipped", !listed.contains { $0.split(separator: "/").contains { $0.hasPrefix(".") } })
        try r.check("grid item count matches", w.grid.collectionView.numberOfItems(inSection: 0) == listed.count)

        try await waitUntil("thumbnails settled", timeout: .seconds(20)) { w.grid.settled }
        try await Task.sleep(for: .milliseconds(200))
        try r.check("visible image cells show thumbnails", visibleImageCellsMissingThumbnails(w).isEmpty,
                    "missing: \(visibleImageCellsMissingThumbnails(w))")

        // Select each colour image in turn and sample the preview.
        for (index, file) in files.enumerated() {
            guard let expected = fixtureColor(file.name) else { continue }
            w.grid.select(index: index)
            try await waitUntil("preview of \(file.name)", timeout: .seconds(10)) {
                w.preview.shown?.path == file.url.path && !w.preview.isLoading
            }
            let sample = try sampleCenter(w.preview.imageView, expecting: expected)
            try r.check("preview pixels of \(file.name)", sample.sampled.close(to: sample.expected, tolerance: 0.06),
                        "sampled \(sample.sampled) expected \(sample.expected)")
            // A different fixture colour must not also pass: the check has to tell colours apart.
            let other = fixtureColor(file.name == "red.png" ? "blue" : "red")!
            let wrong = try sampleCenter(w.preview.imageView, expecting: other)
            try r.check("pixel check rejects \(file.name) as another colour", !wrong.sampled.close(to: wrong.expected, tolerance: 0.06))
        }
        try await r.snapshot("preview-last", w.preview.view)

        // Rapid selection: only the last selection may end up on screen.
        let colourIndexes = files.indices.filter { fixtureColor(files[$0].name) != nil }
        try r.check("fixture has three or more colour images", colourIndexes.count >= 3)
        // End on a file other than the one already shown, so a stale preview cannot pass.
        let sequence = Array(colourIndexes.reversed().suffix(3))
        let previouslyShown = w.preview.shown?.path
        let last = files[sequence.last!]
        try r.check("rapid selection ends on a different file", last.url.path != previouslyShown)
        for index in sequence { w.grid.select(index: index) }
        try await waitUntil("rapid selection settled", timeout: .seconds(10)) { !w.preview.isLoading && w.preview.shown?.path == last.url.path }
        try await Task.sleep(for: .milliseconds(500))
        try r.check("rapid selection shows the last file", w.preview.shown?.path == last.url.path,
                    "shown \(w.preview.shown?.path ?? "nil") expected \(last.url.path)")
        let rapidSample = try sampleCenter(w.preview.imageView, expecting: fixtureColor(last.name)!)
        try r.check("rapid selection pixels", rapidSample.sampled.close(to: rapidSample.expected, tolerance: 0.06),
                    "sampled \(rapidSample.sampled) expected \(rapidSample.expected)")

        try await r.snapshot("main-window", w.window?.contentView?.superview)
        try r.check("source files unchanged", try await Task.detached { try hashTree(root) }.value == before)
    }

    /// Many-image fixture: open, scan, scroll to the end, check thumbnails stay bounded and complete.
    private static func browseMany(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("--root is required") }
        let expectedPaths = try await Task.detached { try visibleFiles(root) }.value
        try r.check("fixture folder has files", !expectedPaths.isEmpty, root.path)
        let started = ContinuousClock.now
        w.browser.open(root)
        try await waitUntil("scan finished", timeout: .seconds(120)) { !w.browser.isScanning }
        r.metric("scanMilliseconds", ms(ContinuousClock.now - started))
        try r.check("file count", w.browser.results.count == expectedPaths.count, "\(w.browser.results.count) vs \(expectedPaths.count)")
        try await waitUntil("first screen thumbnails", timeout: .seconds(30)) { w.grid.settled }
        r.metric("firstScreenMilliseconds", ms(ContinuousClock.now - started))
        try await Task.sleep(for: .milliseconds(200))
        try r.check("first screen thumbnails", visibleImageCellsMissingThumbnails(w).isEmpty)
        try await r.snapshot("grid-top", w.window?.contentView?.superview)

        let lastIndex = w.browser.results.count - 1
        w.grid.select(index: lastIndex)
        try await waitUntil("last screen thumbnails", timeout: .seconds(30)) { w.grid.settled && !w.preview.isLoading && w.grid.collectionView.indexPathsForVisibleItems().contains(w.grid.path(lastIndex)) }
        try await Task.sleep(for: .milliseconds(300))
        try r.check("last screen thumbnails", visibleImageCellsMissingThumbnails(w).isEmpty)
        let realized = w.grid.collectionView.visibleItems().count
        r.metric("realizedCells", realized)
        try r.check("cells are reused, not one per file", realized < w.browser.results.count / 2 || w.browser.results.count < 60, "\(realized) cells")
        try await r.snapshot("grid-bottom", w.window?.contentView?.superview)
    }

    static func rows(_ w: MainWindowController) async throws -> [ScannedFile] {
        guard let catalog = w.browser.catalog else { throw VerificationError("no catalog") }
        let ids = Array(w.browser.results.ids(in: 0..<w.browser.results.count))
        return try await Task.detached {
            let rows = try catalog.read(ids)
            return ids.compactMap { rows[$0] }
        }.value
    }

    private static func navigation(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("--root is required") }
        let b = w.browser
        func menus(_ stage: String, enabled: Set<String>) throws {
            let titles: Set<String> = ["停止扫描", "刷新", "后退", "前进", "上一级"]
            var found: Set<String> = [], active: Set<String> = []
            for menu in NSApp.mainMenu!.items.compactMap(\.submenu) where ["文件", "前往"].contains(menu.title) {
                menu.update()
                for item in menu.items where titles.contains(item.title) {
                    found.insert(item.title)
                    if item.isEnabled { active.insert(item.title) }
                }
            }
            try r.check("menus \(stage)", found == titles && active == enabled, "\(found), active \(active)")
        }
        try menus("idle", enabled: [])
        guard let window = w.window, let split = w.tree.parent as? NSSplitViewController else {
            throw VerificationError("未找到分栏")
        }
        for (id,index) in [(NSToolbarItem.Identifier.toggleSidebar,0),(.toggleInspector,2)] {
            guard let item = window.toolbar?.items.first(where:{ $0.itemIdentifier == id }),
                  let selector = item.action else { throw VerificationError("缺少分栏按钮") }
            let pane = split.splitViewItems[index]
            for hidden in [true,false] {
                try r.check("分栏按钮 \(id.rawValue) \(hidden)",item.isEnabled &&
                    NSApp.sendAction(selector,to:item.target,from:item))
                try await waitUntil("切换分栏",timeout:.seconds(3)) { pane.isCollapsed == hidden }
                try await Task.sleep(for:.milliseconds(350))
            }
        }
        let alias = root.appendingPathComponent("Alias", isDirectory: true)
        let result = await b.go(to: alias.path)
        try r.check("symlink directory accepted", result == nil && b.root?.path == alias.path)
        try menus("scanning", enabled: ["刷新", "停止扫描", "上一级"])
        // 原版刷新和停止是两个按钮，扫描只改变停止按钮是否可用，工具栏布局不变。
        let items = w.window?.toolbar?.items ?? []
        let refreshButton = items.first { $0.itemIdentifier == MainWindowController.refreshItem }
        let stopButton = items.first { $0.itemIdentifier == MainWindowController.stopItem }
        try r.check("扫描中立即提供停止操作",stopButton?.action == #selector(MainWindowController.stop(_:)) &&
                    stopButton?.isEnabled == true && refreshButton?.isEnabled == true &&
                    stopButton?.isHidden == false && refreshButton?.isHidden == false)
        try await waitUntil("symlink rows", timeout: .seconds(10)) {
            !b.isScanning && w.tree.visibleLabels.contains { $0.contains("Locked") && $0.contains("无权限") }
        }
        try r.check("symlink root visible", b.results.count == 1 && !b.canBack)
        let status = w.grid.statusBar
        try await waitUntil("结果不完整提示", timeout: .seconds(3)) { !status.warning.isHidden }
        try r.check("无权限时状态栏提供详情", status.warning.toolTip?.contains("无权限") == true &&
                    status.warning.action == #selector(MainWindowController.showIncomplete(_:)) && status.spinner.isHidden)
        try r.check("扫描结束停用停止按钮",stopButton?.isEnabled == false && refreshButton?.isEnabled == true &&
                    refreshButton?.action == #selector(MainWindowController.refresh(_:)))
        // 默认窗口宽度下工具栏全部放得下，地址栏可见。
        if let bar = w.window?.toolbar {
            let shown = bar.items.filter { !$0.isHidden }.count
            try r.check("默认宽度工具栏无溢出",bar.visibleItems?.count == shown &&
                        bar.visibleItems?.contains { $0.view === w.addressHost } == true,
                        "\(bar.visibleItems?.count ?? 0)/\(shown)")
        }
        try r.check("侧栏展开按钮能折叠并重新展开当前目录",w.tree.verifyDisclosure())
        try await r.snapshot("symlink", w.window?.contentView?.superview)
        let epoch = b.rootEpoch
        for input in ["Missing", "Open/visible.png", ""] {
            let message = await b.go(to: input)
            try r.check("rejected \(input)", message != nil && b.rootEpoch == epoch && !b.canBack && !b.canForward,
                        message ?? "")
        }
        let denied = await b.go(to: "Locked")
        try r.check("existing locked folder", denied == nil)
        try await waitUntil("unreadable root", timeout: .seconds(10)) { !b.isScanning }
        let explanation = w.grid.emptyMessage ?? ""
        try r.check("visible permission help", explanation.contains("无权限") &&
                    explanation.contains("系统设置 › 隐私与安全性"), explanation)
        try menus("denied", enabled: ["刷新", "后退", "上一级"])
        try await r.snapshot("denied", w.window?.contentView?.superview)
        b.back()
        try await waitUntil("history", timeout: .seconds(10)) { !b.isScanning }
        try menus("after back", enabled: ["刷新", "前进", "上一级"])
        try r.check("invalid inputs absent from history", b.root?.path == alias.path && !b.canBack)
        b.open(root.appendingPathComponent("Disappeared", isDirectory: true))
        try await waitUntil("missing root", timeout: .seconds(10)) { !b.isScanning }
        try r.check("visible missing root error", w.grid.emptyMessage?.contains("无法读取") == true, w.grid.emptyMessage ?? "")
        try await r.snapshot("missing", w.window?.contentView?.superview)
    }

    private static func scanPhotos(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("--root is required") }
        let b = w.browser, grid = w.grid, cv = grid.collectionView!
        // 夹具中只有最前面的 48 张照片先于其余目录发布。大屏可继续填入文本卡片，
        // 它们应有类型图标，不能要求它们有 JPEG 缩略图。
        func ready(_ paths: Set<IndexPath>) -> Bool {
            return !paths.isEmpty && paths.allSatisfy { p in
                guard let item = cv.item(at: p) as? GridItem, let cell = item.view as? GridCellView,
                      let path = item.representedPath else { return false }
                return item.rowID == b.results.id(at: grid.ordinal(p)) &&
                    cell.title == (path as NSString).lastPathComponent && !cell.title.isEmpty &&
                    (path.hasSuffix(".jpg") ? cell.thumbnail != nil : cell.icon != nil)
            }
        }
        func photos() -> Set<IndexPath> {
            Set(cv.indexPathsForVisibleItems().filter { grid.ordinal($0) < 48 })
        }
        b.open(root)
        try await waitUntil("first complete photo screen", timeout: .seconds(20)) {
            b.results.count >= 48 && ready(photos())
        }
        try r.check("thumbnails ready during scan", b.isScanning)
        let photoPaths = photos()
        let firstIDs = photoPaths.sorted().compactMap { b.results.id(at:grid.ordinal($0)) }
        try r.check("首批可见照片有唯一 ID", !photoPaths.isEmpty && Set(firstIDs).count == photoPaths.count &&
            photoPaths.allSatisfy { (cv.item(at:$0) as? GridItem)?.representedPath?.hasSuffix(".jpg") == true })
        r.metric("firstScreenCells", firstIDs.count)
        var checks = 0, failures = 0
        // Synchronous on the main actor immediately after didReplace. No
        // await, run loop tick or pending decode can mask an empty card.
        b.onScanStateChanged {
            guard b.isScanning else { return }
            checks += 1
            let ids = photos().sorted().compactMap { b.results.id(at:grid.ordinal($0)) }
            if ids != firstIDs || !ready(photoPaths) { failures += 1 }
        }
        try await r.snapshot("ready", w.window?.contentView?.superview)
        try await waitUntil("photo scan", timeout: .seconds(90)) { !b.isScanning }
        r.metric("checkedReplacements", checks)
        r.metric("flashingReplacements", failures)
        guard let db = b.catalog else { throw VerificationError("missing catalog") }
        let count = try await Task.detached { try db.count(ext: "jpg") }.value
        r.metric("jpegCount", count)
        try r.check("at least 2000 JPEG files", count >= 2000)
        try r.check("at least three intermediate replacements", checks >= 3, "\(checks)")
        try r.check("all visible titles and thumbnails retained", failures == 0 && photos() == photoPaths && ready(photoPaths), "\(failures) of \(checks)")
        try await waitUntil("新增可见文件标题和图标完整",timeout:.seconds(5)) {
            ready(Set(cv.indexPathsForVisibleItems()))
        }
        r.metric("finalScreenCells",cv.indexPathsForVisibleItems().count)
        try await r.snapshot("finished", w.window?.contentView?.superview)

        let loader = ThumbnailLoader()
        let url = root.appendingPathComponent("0 photo 1.jpg", isDirectory: false)
        var delivered = 0
        for _ in 0..<2 {
            loader.request(url, pixelSize: 192) { _ in delivered += 1 }?.set()
        }
        try await waitUntil("shared decode", timeout: .seconds(10)) { loader.pendingCount == 0 }
        try r.check("one decode, cancelled listeners detached, cached", loader.decodeStarts == 1 &&
                    delivered == 0 && loader.cached(url, pixelSize: 192) != nil)
        // 同一轮主队列内产生超过阈值的请求，保留第一个和最后一个订阅。
        var kept = Set<Int>()
        for size in 100...180 {
            let flag = loader.request(url,pixelSize:size) { image in
                if image != nil { kept.insert(size) }
            }
            if size != 100 && size != 180 { flag?.set() }
        }
        try r.check("离屏积压已回收",loader.pendingCount < 64)
        try await waitUntil("滚动队列排空",timeout:.seconds(10)) { loader.pendingCount == 0 }
        try r.check("回收不丢有效订阅",kept == [100,180])
    }

    private static func scanScenario(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("--root is required") }
        let b = w.browser, grid = w.grid, cv = grid.collectionView!
        let started = ContinuousClock.now
        b.open(root)
        if options.scenario == "permission" {
            try await waitUntil("permission result", timeout: .seconds(10)) { !b.isScanning && grid.settled }
            try await Task.sleep(for: .milliseconds(300))
            let files = try await rows(w)
            try r.check("sibling visible", files.map(\.relativePath) == ["Open/visible.png"])
            let status = grid.statusText
            try r.check("permission status", status.contains("无权限") && !status.contains("失败"), status)
            let labels = w.tree.visibleLabels
            try r.check("permission tree", labels.contains { $0.contains("Locked") && $0.contains("无权限") }, "\(labels)")
            r.metric("deniedDirectories", 1)
            try await r.snapshot("permission", w.window?.contentView?.superview)
            w.category(.images)
            w.searchItem.searchField.stringValue = "missing.png"
            w.searchNow()
            try await waitUntil("no readable match", timeout: .seconds(5)) { !b.queryChanged }
            try r.check("permission is not empty", b.results.count == 0 && grid.emptyMessage?.contains("不完整") == true &&
                        grid.emptyMessage?.contains("无权限") == true, grid.emptyMessage ?? "")
            try await r.snapshot("permission-empty", w.window?.contentView?.superview)
            return
        }
        let anchor = options.scenario == "scan-anchor"
        let name = anchor ? "z 1.png" : "0.png"
        let target = root.appendingPathComponent(name, isDirectory: false).path
        try await waitUntil("first visible image", timeout: .seconds(30)) {
            cv.visibleItems().contains { ($0 as? GridItem)?.representedPath == target && ($0.view as? GridCellView)?.thumbnail != nil }
                && grid.settled
        }
        r.metric("firstScreenMilliseconds", ms(.now - started))
        r.metric("firstCount", b.results.count)
        try r.check("first screen during scan", b.isScanning && b.results.count < (anchor ? 10001 : 100000))
        guard let index = cv.indexPathsForVisibleItems().first(where: { (cv.item(at: $0) as? GridItem)?.representedPath == target })
        else { throw VerificationError("image left the viewport") }
        grid.select(index: grid.ordinal(index))
        let id = grid.previewID
        try await waitUntil("early preview", timeout: .seconds(10)) { w.preview.shown?.path == target }
        try r.check("preview during scan", b.isScanning && id != nil)
        try await r.snapshot("during", w.window?.contentView?.superview)

        if options.scenario == "switch-root" {
            let colors = root.deletingLastPathComponent().appendingPathComponent("colors", isDirectory: true)
            func checkColors(_ stage: String) async throws {
                try await waitUntil(stage, timeout: .seconds(15)) { !b.isScanning && grid.settled }
                try await Task.sleep(for: .milliseconds(200))
                let files = try await rows(w)
                let names = Set(files.map(\.relativePath))
                let paths = Set(files.map(\.url.path))
                let cells = cv.visibleItems().compactMap { ($0 as? GridItem)?.representedPath }
                try r.check(stage, b.root == colors && cv.numberOfItems(inSection: 0) == 5 &&
                    names == ["A/red.png", "A/B/green.jpg", "yellow.jpg", "note.txt", "C/blue.png"] &&
                    !cells.isEmpty && cells.allSatisfy(paths.contains) && w.preview.shown == nil &&
                    visibleImageCellsMissingThumbnails(w).isEmpty, "\(names), \(cells)")
            }
            try r.check("switch before end", b.isScanning)
            b.open(colors)
            try await checkColors("only colors")
            try await Task.sleep(for: .seconds(2))
            try await checkColors("no late items")
            r.metric("isolationWaitMilliseconds", 2000)
            try await r.snapshot("colors", w.window?.contentView?.superview)
            w.back(nil)
            try await waitUntil("back", timeout: .seconds(15)) { b.root == root && b.results.count > 0 }
            try r.check("back restores large root", b.canForward && !b.canBack && b.isScanning)
            w.stop(nil)
            try await waitUntil("stop", timeout: .seconds(10)) { !b.isScanning }
            try r.check("stop preserves partial results", b.results.count > 0 && b.results.count < 100000 && grid.statusText.contains("不完整"), grid.statusText)
            try await r.snapshot("stopped", w.window?.contentView?.superview)
            w.forward(nil)
            try await checkColors("forward")
            try r.check("history cursor", b.canBack && !b.canForward)
            let child = colors.appendingPathComponent("A", isDirectory: true)
            try r.check("tree selects A", w.tree.selectFolder(child))
            try await waitUntil("tree navigation", timeout: .seconds(10)) { b.root == child && !b.isScanning }
            let subset = try await rows(w)
            try r.check("child is new root", Set(subset.map(\.relativePath)) == ["red.png", "B/green.jpg"])
            w.up(nil)
            try await checkColors("up to colors")
            return
        }

        if !anchor {
            try await waitUntil("scrollable batch", timeout: .seconds(15)) { b.results.count >= 1000 }
            let before = b.results.count
            let scroll = cv.enclosingScrollView!
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            cv.scroll(NSPoint(x: 0, y: 1600))
            try await Task.sleep(for: .milliseconds(500))
            try r.check("live scroll defers replacement", cv.visibleRect.minY > 1000 && before == b.results.count)
            let first = cv.indexPathsForVisibleItems().min()!
            let firstID = b.results.id(at: grid.ordinal(first))!
            NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
            try await waitUntil("coalesced batch", timeout: .seconds(15)) { b.results.count > before && grid.settled }
            try r.check("scrolled viewport retained", cv.indexPathsForVisibleItems().contains {
                b.results.id(at: grid.ordinal($0)) == firstID
            } && cv.visibleRect.minY > 1000 && grid.previewID == id)
            r.metric("afterScrollCount", b.results.count)
            try await r.snapshot("scrolled", w.window?.contentView?.superview)
            cv.scroll(NSPoint.zero)
        }
        try await waitUntil("final sequence", timeout: .seconds(140)) { !b.isScanning }
        r.metric("totalMilliseconds", ms(.now - started))
        guard let catalog = b.catalog else { throw VerificationError("no catalog") }
        let stats = try await Task.detached { (try catalog.count(), catalog.diskBytes) }.value
        r.metric("catalogBytes", stats.1)
        r.metric("catalogCount", stats.0)
        r.metric("gridCount", cv.numberOfItems(inSection: 0))
        var info = mach_task_basic_info()
        var length = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let code = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(length)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &length)
            }
        }
        try r.check("RSS available", code == KERN_SUCCESS)
        r.metric("rssBytes", Int(info.resident_size))
        try r.check("complete and matches catalog", stats.0 == (anchor ? 10001 : 100000) &&
                    stats.0 == cv.numberOfItems(inSection: 0) && stats.0 == b.results.count, grid.statusText)
        try await waitUntil("final page", timeout: .seconds(10)) { grid.settled }
        guard let id, let finalIndex = b.results.index(of: id) else { throw VerificationError("ID missing") }
        r.metric("finalIndex", finalIndex)
        if anchor { try r.check("inserted before selection", finalIndex == 10000) }
        let p = grid.path(finalIndex)
        try r.check("selected by ID", grid.previewID == id && cv.selectionIndexPaths == [p])
        try r.check("still visible", cv.indexPathsForVisibleItems().contains(p) && (cv.item(at: p) as? GridItem)?.representedPath == target)
        guard let item = cv.item(at: p), let cell = item.view as? GridCellView else {
            throw VerificationError("missing selected cell")
        }
        let frame = cell.convert(cell.bounds, to: cv)
        try r.check("whole selected cell visible", cv.visibleRect.contains(frame) && cell.thumbnail != nil && item.isSelected,
                    "frame \(frame), viewport \(cv.visibleRect)")
        let sample = try sampleCenter(w.preview.imageView, expecting: RGB(r: 1, g: 0, b: 0))
        try r.check("preview still matches", w.preview.shown?.path == target && sample.sampled.close(to: sample.expected, tolerance: 0.06))
        try await r.snapshot("finished", w.window?.contentView?.superview)
    }

    // MARK: Helpers

    static func visibleImageCellsMissingThumbnails(_ w: MainWindowController) -> [String] {
        w.grid.collectionView.visibleItems().compactMap { item in
            guard let item = item as? GridItem, let path = item.representedPath else { return "missing row" }
            guard
                  FileKind.of(fileName: path).hasImageThumbnail else { return nil }
            return (item.view as? GridCellView)?.thumbnail == nil ? (path as NSString).lastPathComponent : nil
        }
    }

    static func fixtureColor(_ name: String) -> RGB? {
        let stem = (name as NSString).deletingPathExtension.lowercased()
        return [
            "red": RGB(r: 1, g: 0, b: 0), "green": RGB(r: 0, g: 0.75, b: 0),
            "blue": RGB(r: 0, g: 0, b: 1), "yellow": RGB(r: 1, g: 0.8, b: 0),
        ][stem]
    }

    struct RGB: CustomStringConvertible {
        let r, g, b: Double
        func close(to other: RGB, tolerance: Double = 0.2) -> Bool {
            abs(r - other.r) <= tolerance && abs(g - other.g) <= tolerance && abs(b - other.b) <= tolerance
        }
        var description: String { String(format: "(%.2f, %.2f, %.2f)", r, g, b) }
    }

    /// Renders the view and averages a small patch at its centre. The rendered pixels are in
    /// the window's colour space (for example Display P3), so the expected sRGB colour is
    /// converted into that space before comparing. Returns (sampled, expected) in that space.
    static func sampleCenter(_ view: NSView, expecting srgb: RGB) throws -> (sampled: RGB, expected: RGB) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw VerificationError("cannot render view") }
        view.cacheDisplay(in: view.bounds, to: rep)
        let cx = rep.pixelsWide / 2, cy = rep.pixelsHigh / 2
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for dx in stride(from: -4, through: 4, by: 4) {
            for dy in stride(from: -4, through: 4, by: 4) {
                guard let color = rep.colorAt(x: cx + dx, y: cy + dy), color.numberOfComponents >= 3 else { continue }
                var components = [CGFloat](repeating: 0, count: color.numberOfComponents)
                color.getComponents(&components)
                sum.0 += components[0]; sum.1 += components[1]; sum.2 += components[2]; n += 1
            }
        }
        guard n > 0 else { throw VerificationError("no pixels sampled") }
        let space = view.window?.colorSpace ?? rep.colorSpace
        guard let target = NSColor(srgbRed: srgb.r, green: srgb.g, blue: srgb.b, alpha: 1).usingColorSpace(space) else {
            throw VerificationError("cannot convert expected colour to \(space)")
        }
        return (RGB(r: sum.0 / n, g: sum.1 / n, b: sum.2 / n),
                RGB(r: target.redComponent, g: target.greenComponent, b: target.blueComponent))
    }

    /// Regular, non-hidden files below root, as relative paths (what the scanner should list).
    nonisolated static func visibleFiles(_ root: URL) throws -> [String] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw VerificationError("cannot enumerate \(root.path)")
        }
        let base = root.standardizedFileURL.path + "/"
        var result: [String] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true && values.isSymbolicLink != true {
                result.append(String(url.standardizedFileURL.path.dropFirst(base.count)))
            }
        }
        return result
    }

    /// SHA-256 of every file below root (including hidden ones), keyed by path.
    nonisolated static func hashTree(_ root: URL) throws -> [String: String] {
        var result: [String: String] = [:]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return result }
        for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            let digest = SHA256.hash(data: try Data(contentsOf: url))
            result[url.path] = digest.map { String(format: "%02x", $0) }.joined()
        }
        return result
    }

    static func waitUntil(_ what: String, timeout: Duration, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { throw VerificationError("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func ms(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    @MainActor
    final class Recorder {
        let options: Options
        private var checks: [[String: String]] = []
        private var snapshots: [String] = []
        var operations: [[String: String]] = []
        var series: [String: [Double]] = [:]
        private var metrics: [String: Double] = [:]

        init(options: Options) { self.options = options }

        func check(_ name: String, _ passed: Bool, _ detail: String = "") throws {
            checks.append(["name": name, "status": passed ? "PASS" : "FAIL", "detail": detail])
            if !passed { throw VerificationError("\(name): \(detail)") }
        }

        func metric(_ name: String, _ value: Int) { metrics[name] = Double(value) }
        func metric(_ name: String, _ value: Double) { metrics[name] = value }

        // 只捕获本进程的指定窗口，包含 AVPlayer 的合成图层。
        func mediaSnapshot(_ name: String, _ window: NSWindow) async throws {
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
                throw VerificationError("无法定位播放窗口")
            }
            let filter = SCContentFilter(desktopIndependentWindow: target)
            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * window.backingScaleFactor)
            config.height = Int(window.frame.height * window.backingScaleFactor)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let url = options.outputDirectory.appendingPathComponent(name + ".png", isDirectory: false)
            try await Task.detached {
                let bitmap = NSBitmapImageRep(cgImage: frame)
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw VerificationError("播放快照编码失败")
                }
                try png.write(to: url)
            }.value
            snapshots.append(name + ".png")
        }

        /// Renders a view (normally the window frame view, which includes the title bar) into a PNG.
        func snapshot(_ name: String, _ view: NSView?) async throws {
            guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                throw VerificationError("no view to snapshot for \(name)")
            }
            view.cacheDisplay(in: view.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                throw VerificationError("PNG encoding failed")
            }
            let url = options.outputDirectory.appendingPathComponent("\(name).png", isDirectory: false)
            try await Task.detached { try png.write(to: url) }.value
            snapshots.append("\(name).png")
        }

        /// Writes result.json atomically, so a reader never sees a partial file.
        func finish(status: String, detail: String?) async {
            var result: [String: Any] = [
                "scenario": options.scenario,
                "status": status,
                "checks": checks,
                "snapshots": snapshots,
                "metrics": metrics,
                "finishedAt": ISO8601DateFormatter().string(from: Date()),
            ]
            if !operations.isEmpty { result["operations"] = operations }
            if !series.isEmpty { result["series"] = series }
            if let detail { result["detail"] = detail }
            let url = options.outputDirectory.appendingPathComponent("result.json", isDirectory: false)
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
                _ = await Task.detached { try? data.write(to: url, options: .atomic) }.value
            }
        }
    }
}

struct VerificationError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
