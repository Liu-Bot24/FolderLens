import AppKit
import FolderLensCore

extension VerificationRunner {
    // 长时间扫描或渲染期间其他应用可能取得焦点。只请求一次激活，
    // 等待真实键盘目标，不改第一响应者，也不向其他应用发送事件。
    static func prepareKeyboard(_ window: NSWindow?) async throws {
        guard let window else { throw VerificationError("缺少验证窗口") }
        if NSApp.isActive && NSApp.keyWindow === window { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await waitUntil("FolderLens 验证窗口取得键盘焦点", timeout: .seconds(3)) {
            NSApp.isActive && NSApp.keyWindow === window
        }
    }

    static func shortcut(_ key: String, code: UInt16, command: Bool = true) throws {
        // Key events need an active app. If another app is frontmost, macOS
        // refuses activation and the event would be dropped silently.
        guard NSApp.keyWindow != nil else {
            throw VerificationError("verification window is not key; frontmost app: "
                + (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"))
        }
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: command ? .command : .function, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else {
            throw VerificationError("cannot create event \(code)")
        }
        let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        guard handled == command else { throw VerificationError("unexpected menu handling for \(code)") }
        if !command { NSApp.keyWindow?.sendEvent(event) }
    }

    static func mixed(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("missing root") }
        let b = w.browser, g = w.grid, table = g.table
        let field = w.searchItem.searchField
        func settled() async throws {
            try await waitUntil("query \(b.query)", timeout: .seconds(10)) {
                !b.isScanning && !b.queryChanged && g.settled
            }
        }
        func search(_ text: String) {
            field.stringValue = text
            w.searchNow()
        }
        func names() async throws -> [String] {
            try await settled()
            return try await rows(w).map(\.name)
        }
        b.open(root)
        try await settled()
        try r.check("initial images", b.query.category == .images && !g.details && b.results.count == 2)
        try r.check("category menu", w.categoryButton.numberOfItems == 11)
        for (i, category) in FolderLensCore.Category.allCases.enumerated() {
            let wasDetails = g.details
            w.categoryButton.menu?.performActionForItem(at: i)
            if wasDetails != g.details {
                let visibleCount = g.details ? table.numberOfRows : g.collectionView.numberOfItems(inSection: 0)
                try r.check("new view waits for category", b.queryChanged && visibleCount == 0, "\(visibleCount)")
            }
            guard let overflow = w.window?.toolbar?.items.first(where: { $0.itemIdentifier.rawValue == "category" })?
                .menuFormRepresentation?.submenu else { throw VerificationError("no overflow menu") }
            overflow.update()
            try r.check("overflow \(category)", overflow.items.filter { $0.state == .on }.map(\.title) == [category.rawValue])
            try await settled()
            let files = try await rows(w)
            let expected = [2,3,1,1,8,1,1,2,1,1,18][i]
            try r.check(category.rawValue, b.query.category == category && files.count == expected &&
                files.allSatisfy { category.includes($0.kind) } && g.details == (i >= 3), "\(files.map(\.name))")
            if category == .audio {
                let shown = table.tableColumns.filter { !$0.isHidden }.map(\.title)
                try r.check("音频默认显示时长不显示尺寸", shown.contains("时长") && !shown.contains("尺寸"), shown.description)
            }
        }
        let visible = table.tableColumns.filter { !$0.isHidden }.map(\.title)
        try r.check("全部文件默认五列", table.tableColumns.count == 8 && visible == ["名称","所在目录","格式","大小","修改日期"],
                    visible.description)
        guard let menu = table.headerView?.menu else { throw VerificationError("missing header menu") }
        menu.performActionForItem(at: 0)
        try r.check("name protected", menu.numberOfItems == 9 && menu.item(withTitle: "名称") == nil &&
                    !table.tableColumns[0].isHidden && table.tableColumns[1].isHidden)
        menu.performActionForItem(at: 0)
        try r.check("restore folder", !table.tableColumns[1].isHidden)
        // 原版按分类记住显示的列；“恢复默认列”只恢复当前分类。
        let allocated = table.tableColumn(withIdentifier: .init(Catalog.Sort.allocated.rawValue))
        let all = FolderLensCore.Category.all.rawValue
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "占用空间"))
        try r.check("显示占用空间并保存", allocated?.isHidden == false &&
                    w.viewer.settings.columns?[all]?.contains(Catalog.Sort.allocated.rawValue) == true)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "恢复默认列"))
        try r.check("恢复默认列", allocated?.isHidden == true && w.viewer.settings.columns?[all] == nil)
        let files = try await rows(w)
        guard let red = files.firstIndex(where: { $0.name == "file2.png" }) else { throw VerificationError("no png") }
        table.selectRowIndexes(IndexSet(integer: red), byExtendingSelection: false)
        let id = b.results.id(at: red)
        try await waitUntil("table preview", timeout: .seconds(5)) { w.preview.shown?.path == files[red].url.path }
        try r.check("details linked", g.previewID == id && id != nil)
        guard let blue = files.firstIndex(where: { $0.name == "file10.jpg" }), blue < red else {
            throw VerificationError("missing earlier photo")
        }
        table.selectRowIndexes([0], byExtendingSelection: true)
        table.selectRowIndexes(IndexSet(integer: blue), byExtendingSelection: true)
        try await waitUntil("added earlier photo", timeout: .seconds(5)) { w.preview.shown?.path == files[blue].url.path }
        table.deselectRow(0)
        try r.check("removing unrelated row keeps focus", g.previewID == b.results.id(at: blue) && g.selected.count == 2)
        search("file2.png")
        try await settled()
        try await waitUntil("surviving preview", timeout: .seconds(5)) { w.preview.shown?.path == files[red].url.path }
        try r.check("remaining selection gets preview", g.previewID == id && table.selectedRowIndexes == [0])
        search("")
        try await settled()
        try await prepareKeyboard(w.window)
        try shortcut("1", code: 18)
        try r.check("grid follows", g.collectionView.selectionIndexPaths == [g.path(red)] &&
                    g.collectionView.indexPathsForVisibleItems().contains(g.path(red)))
        w.category(.images)
        try await settled()
        try await prepareKeyboard(w.window)
        try shortcut("2", code: 19)
        try r.check("preview retained after narrowing", g.previewID == id && table.selectedRow == b.results.index(of: id!) &&
                    w.preview.shown?.path == files[red].url.path)
        w.category(.all)
        try await settled()
        try r.check("all remembers grid", !g.details)
        w.category(.images)
        try await settled()
        try r.check("images remembers details", g.details)
        w.category(.all)
        w.showDetails()
        try await settled()
        try await prepareKeyboard(w.window)
        try shortcut("f", code: 3)
        try await waitUntil("search focus", timeout: .seconds(3)) { field.currentEditor() != nil }
        field.stringValue = "blue sky"
        w.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await Task.sleep(for: .milliseconds(100))
        try r.check("debounced", b.results.count == 18 && b.queryChanged)
        try r.check("case insensitive AND", Set(try await names()) == ["Blue Sky.MD", "sky deep BLUE.txt"])
        try r.check("preview removed", g.previewID == nil && w.preview.shown == nil && table.selectedRow == -1)
        search("\"Blue Sky\"")
        try r.check("quoted phrase", try await names() == ["Blue Sky.MD"])
        search("OnlyFolder")
        try r.check("filename only", try await names().isEmpty)
        try r.check("complete empty", g.emptyMessage == "当前视图没有可显示的文件\n可调整工具栏中的类型、搜索或筛选条件，或选择其他文件夹。")
        try r.check("no stripes when empty", !table.usesAlternatingRowBackgroundColors)
        try await r.snapshot("details-empty", w.window?.contentView?.superview)
        search("ＡＢＣ")
        try r.check("full width", try await names() == ["ＡＢＣ.txt"])
        try r.check("stripes with files", table.usesAlternatingRowBackgroundColors)
        search("Café")
        try r.check("canonical equivalent", try await names() == ["Cafe\u{301}.txt"])
        search("100%_")
        try r.check("wildcards literal", try await names() == ["100%_done.txt"])
        field.stringValue = "file10"
        w.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try r.check("first request pending", b.queryChanged && b.query.search == "file10")
        search("file2")
        try await settled()
        try await Task.sleep(for: .milliseconds(350))
        try r.check("last request wins", try await names() == ["file2.png"])
        guard let db = b.catalog else { throw VerificationError("missing db") }
        try await Task.detached {
            let unknown = ScannedFile(url: root.appendingPathComponent("D/file3.md", isDirectory: false),
                relativePath: "D/file3.md", name: "file3.md", kind: .markdown, byteSize: nil, modified: nil)
            try db.store([unknown], generation: 1)
        }.value
        search("file")
        try await settled()
        let namesByNumber = [2: "file2.png", 3: "file3.md", 4: "file4.zip", 10: "file10.jpg"]
        let orders: [(Catalog.Sort, [Int], [Int])] = [
            (.name, [2,3,4,10], [10,4,3,2]),
            (.path, [10,2,4,3], [3,4,2,10]),
            (.format, [10,3,2,4], [4,2,3,10]),
            (.size, [4,2,10,3], [10,2,4,3]),
            (.modified, [10,2,4,3], [4,2,10,3])
        ]
        for (sort, expectedUp, expectedDown) in orders {
            table.sortDescriptors = [NSSortDescriptor(key: sort.rawValue, ascending: true)]
            let up = try await names()
            if sort == .name {
                // The real scan discovered 18 files. The synthetic unknown
                // above was added after completion and still needs its key.
                let timing = (b.results as? Snapshot)?.nameTimings
                try r.check("scan prebuilt original names", timing?["startThrough"] == 18 && timing?["endThrough"] == 19)
            }
            try r.check("header to menu \(sort)", w.sortItem.menu.item(withTitle: sort.rawValue)?.state == .on &&
                w.sortItem.menu.item(withTitle: "升序")?.state == .on)
            try r.check("exact ascending \(sort)", up == expectedUp.map { namesByNumber[$0]! }, "\(up)")
            w.sortItem.menu.performActionForItem(at: w.sortItem.menu.indexOfItem(withTitle: "降序"))
            let down = try await names()
            try r.check("exact descending \(sort)", down == expectedDown.map { namesByNumber[$0]! } &&
                table.sortDescriptors.first?.ascending == false, "\(down)")
            if sort == .size || sort == .modified {
                try r.check("unknown last \(sort)", up.last == "file3.md" && down.last == "file3.md")
            }
        }
        search("Blue")
        try await settled()
        w.searchItem.endSearchInteraction()
        // 名称列占满剩余宽度：右侧的列都在可见范围内，也不留空白。
        if let clip = table.enclosingScrollView?.contentView, let last = table.tableColumns.lastIndex(where: { !$0.isHidden }) {
            let right = table.rect(ofColumn: last).maxX
            try r.check("详情列占满可见宽度", abs(right - clip.bounds.width) <= 2 && table.frame.width <= clip.bounds.width + 1,
                        "\(right) \(table.frame.width) \(clip.bounds.width)")
        }
        try await r.snapshot("details", w.window?.contentView?.superview)
        func panel() async throws -> FilterPanel {
            try await waitUntil("previous popover dismissed", timeout: .seconds(3)) { !w.popover.isShown }
            w.openFilter()
            guard let p = w.popover.contentViewController as? FilterPanel else { throw VerificationError("missing filter") }
            try await waitUntil("choices", timeout: .seconds(3)) { w.popover.isShown && !p.choices.isEmpty }
            return p
        }
        func choose(_ ext: String, _ p: FilterPanel) throws {
            guard let row = p.choices.firstIndex(where: { $0.ext == ext }) else { throw VerificationError("missing choice") }
            p.table.scrollRowToVisible(row)
            p.table.layoutSubtreeIfNeeded()
            guard let button = p.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSButton
            else { throw VerificationError("missing checkbox \(ext)") }
            button.performClick(nil)
            try r.check("checked \(ext)", p.formats.contains(ext), "row \(row) tag \(button.tag) selected \(p.formats)")
        }
        let p = try await panel()
        try r.check("scoped counts", p.choices.map(\.ext) == ["csv","md","txt"] && p.choices.allSatisfy { $0.count == 1 })
        try choose("csv", p)
        try choose("md", p)
        p.minimum.stringValue = "2"
        p.maximum.stringValue = "1"
        p.applyFilter()
        try r.check("invalid interval", !p.message.stringValue.isEmpty && b.results.count == 3 && w.popover.isShown)
        p.minimum.stringValue = "1"
        p.maximum.stringValue = "2"
        p.applyFilter()
        try r.check("multiple formats", Set(try await names()) == ["Blue Sky.MD", "Blue table.csv"])
        try r.check("active summary", w.filterItem.label == "已筛选" &&
                    w.grid.statusBar.label.stringValue.contains("显示 2 / 共 3 个文件"))
        let dates = try await panel()
        try r.check("other formats remain", dates.choices.count == 3 && dates.formats.count == 2)
        try await r.snapshot("filter", dates.view)
        dates.allFormats()
        dates.maximum.stringValue = "1"
        dates.applyFilter()
        try r.check("MiB inclusive", try await names() == ["Blue Sky.MD"])
        let datePanel = try await panel()
        datePanel.minimum.stringValue = ""
        datePanel.maximum.stringValue = ""
        datePanel.start.state = .on
        datePanel.end.state = .on
        datePanel.since.dateValue = Date(timeIntervalSince1970: 1_700_000_000 + 3 * 86400)
        datePanel.through.dateValue = datePanel.since.dateValue
        datePanel.toggleDates()
        datePanel.applyFilter()
        try r.check("whole day", try await names() == ["sky deep BLUE.txt"])
        try await panel().clearFilter()
        try await settled()
        // 原版“清除筛选”（ResetBrowserFilters）同时清空搜索框。
        try r.check("清除筛选同时清除搜索", b.query.search.isEmpty && w.searchItem.searchField.stringValue.isEmpty &&
                    b.query.filter == BasicFilter() && w.filterItem.label == "筛选" && b.results.count > 3, "\(b.results.count)")
        search("")
        try await settled()
        let noExt = try await panel()
        try r.check("date fields reset", noExt.start.state == .off && noExt.end.state == .off && b.query.filter == BasicFilter())
        try choose("", noExt)
        noExt.applyFilter()
        let actual = try await names()
        try r.check("extensionless", actual == ["无扩展名"], "\(actual) \(b.query)")
        try await panel().clearFilter()
        try await settled()
        let decimal = try await panel()
        decimal.minimum.stringValue = "0.1000001"
        decimal.maximum.stringValue = "0.1"
        decimal.applyFilter()
        try r.check("compare before rounding", decimal.message.stringValue.contains("最小值") && w.popover.isShown)
        decimal.minimum.stringValue = "0.1"
        decimal.applyFilter()
        try r.check("equal decimal MiB", try await names() == ["file2.png"] &&
                    b.query.filter.minimum == 104858 && b.query.filter.maximum == 104858)
        let reopened = try await panel()
        try r.check("decimal round trip", reopened.minimum.stringValue == "0.1" && reopened.maximum.stringValue == "0.1")
        reopened.clearFilter()
        try await settled()
        let pinned = try await panel()
        try choose("csv", pinned)
        pinned.applyFilter()
        try await settled()
        search("file2.png")
        try await settled()
        let zero = try await panel()
        try r.check("zero format pinned", b.results.count == 0 && zero.choices.first?.ext == "csv" &&
                    zero.choices.first?.count == 0 && zero.choices.last?.ext == "png")
        guard let toggle = zero.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSButton,
              toggle.state == .on else { throw VerificationError("missing checked zero format") }
        toggle.performClick(nil)
        zero.applyFilter()
        try r.check("remove zero format", try await names() == ["file2.png"] && b.query.filter.formats.isEmpty)
        search("")
        try await settled()
        let missing = try await panel()
        missing.minimum.stringValue = "0"
        missing.applyFilter()
        try await settled()
        try r.check("missing size in status", b.results.count == 18 && b.counts.total == 19 &&
                    w.grid.statusBar.label.stringValue.contains("1 个大小未知，未计入"))
        try await r.snapshot("summary", w.window?.contentView?.superview)
    }

    static func detailsScan(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("missing root") }
        let b = w.browser, g = w.grid
        w.category(.all)
        b.open(root)
        try await waitUntil("details scanning", timeout: .seconds(12)) { b.results.count > 3000 && g.settled }
        let count = b.results.count
        try r.check("intermediate", b.isScanning && count < 100000 && g.details)
        g.select(index: 300)
        let id = g.previewID
        let center = NotificationCenter.default
        center.post(name: NSScrollView.willStartLiveScrollNotification, object: g.scrollView)
        g.jump(to: 1200)
        guard let first = g.firstVisible, let anchor = b.results.id(at: first) else { throw VerificationError("no anchor") }
        try await Task.sleep(for: .milliseconds(500))
        try r.check("live table deferred", count == b.results.count && first > 1100)
        center.post(name: NSScrollView.didEndLiveScrollNotification, object: g.scrollView)
        try await waitUntil("table coalesced", timeout: .seconds(10)) { b.results.count > count }
        try r.check("kept offscreen selection and top", id != nil && id == b.results.id(at: g.table.selectedRow) &&
                    g.firstVisible.flatMap(b.results.id(at:)) == anchor)
        let selectedIDs = Set(b.results.ids(in: 0..<b.results.count))
        let visibleID = g.firstVisible.flatMap(b.results.id(at:))
        g.table.selectAll(nil)
        try r.check("all keeps visible focus", g.previewID == visibleID && visibleID != nil)
        w.showGrid()
        try r.check("selection visible after switch", g.collectionView.indexPathsForVisibleItems().contains {
            b.results.id(at: g.ordinal($0)) == visibleID
        })
        w.showDetails()
        try await waitUntil("files inserted", timeout: .seconds(10)) { b.results.count > selectedIDs.count }
        try r.check("new files not selected", g.selected.count < b.results.count &&
                    Set(g.selected.compactMap(b.results.id(at:))) == selectedIDs)
        try await prepareKeyboard(w.window)
        try shortcut("\u{F72B}", code: 119, command: false)
        try r.check("End", g.table.rows(in: g.table.visibleRect).upperBound == b.results.count,
                    "visibleEnd=\(g.table.rows(in: g.table.visibleRect).upperBound) count=\(b.results.count) scanning=\(b.isScanning)")
        try await prepareKeyboard(w.window)
        try shortcut("\u{F729}", code: 115, command: false)
        try r.check("Home", g.firstVisible == 0)
        try await prepareKeyboard(w.window)
        try shortcut("f", code: 3)
        try await waitUntil("search editor", timeout: .seconds(3)) { w.searchItem.searchField.currentEditor() != nil }
        try await prepareKeyboard(w.window)
        try shortcut("\u{F72B}", code: 119, command: false)
        try r.check("End leaves search and viewport alone", g.firstVisible == 0 && w.searchItem.searchField.currentEditor() != nil)
        w.searchItem.endSearchInteraction()
        w.window?.makeFirstResponder(g.document)
        g.select(index: 1500)
        try r.check("deep selection",g.previewID != nil && g.previewID == b.results.id(at:1500))
        // 中间快照的第 1500 项也可能是 PNG。清空预览的前提是所选文件不在新结果里。
        if b.results.kind(at:1500) != .text {
            guard let text = b.results.adjacent(to:1500,direction:.next,category:.text)
                ?? b.results.adjacent(to:1500,direction:.previous,category:.text) else {
                throw VerificationError("扫描中缺少文本样本")
            }
            g.select(index:text)
        }
        try r.check("selection excluded by image query",g.selected.count == 1 &&
                    g.selected.first.flatMap(b.results.kind) == .text && g.selected.first.flatMap(b.results.id) == g.previewID)
        try r.check("query during scan", b.isScanning)
        w.searchItem.searchField.stringValue = "文件"
        w.searchNow()
        w.category(.images)
        w.searchItem.searchField.stringValue = "png"
        w.searchNow()
        try await waitUntil("partial images", timeout: .seconds(10)) { !b.queryChanged && b.results.count > 0 }
        try r.check("query resets top", (g.firstVisible ?? -1) == 0 && g.previewID == nil)
        try await waitUntil("final images", timeout: .seconds(60)) { !b.isScanning && g.settled }
        let images = try await rows(w)
        try r.check("final uses latest spec", images.count == 200 && images.allSatisfy { $0.kind == .image })
        try await r.snapshot("images", w.window?.contentView?.superview)
        w.showGrid()
        try await prepareKeyboard(w.window)
        try shortcut("\u{F72B}", code: 119, command: false)
        try r.check("grid End", g.collectionView.indexPathsForVisibleItems().contains(g.path(images.count - 1)))
        try await prepareKeyboard(w.window)
        try shortcut("\u{F729}", code: 115, command: false)
        try r.check("grid Home", g.firstVisible == 0)
        w.searchItem.searchField.stringValue = "no-such-file"
        w.searchNow()
        b.open(root)
        b.stopScan()
        try await waitUntil("stopped empty", timeout: .seconds(8)) { !b.isScanning }
        try r.check("stopped is incomplete", b.results.count == 0 && g.emptyMessage?.contains("不完整") == true &&
                    g.emptyMessage?.contains("停止") == true)
    }
}
