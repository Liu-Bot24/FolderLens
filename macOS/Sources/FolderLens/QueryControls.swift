import AppKit
import FolderLensCore

extension MainWindowController: NSSearchFieldDelegate {
    func setupQueryControls() {
        categoryButton.addItems(withTitles: FolderLensCore.Category.allCases.map(\.rawValue))
        categoryButton.bezelStyle = .toolbar
        categoryButton.toolTip = "文件分类"
        for item in categoryButton.itemArray {
            item.target = self
            item.action = #selector(pickCategory)
        }
        categoryButton.sizeToFit()
        modes.controlRepresentation = .expanded
        modes.label = "视图"
        modes.selectedIndex = 0
        searchItem.label = "搜索"
        searchItem.preferredWidthForSearchField = 210
        searchItem.visibilityPriority = .high
        let field = searchItem.searchField
        field.placeholderString = "搜索文件名"
        field.delegate = self
        field.sendsWholeSearchString = true
        field.target = self
        field.action = #selector(searchNow)

        sortItem.label = "排序"
        sortItem.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "排序")
        sortItem.isBordered = true
        let menu = NSMenu()
        for field in Catalog.Sort.allCases where field.toolbar {
            menu.addItem(withTitle: field.rawValue, action: #selector(pickSort), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        for title in ["升序", "降序"] {
            menu.addItem(withTitle: title, action: #selector(pickDirection), keyEquivalent: "").target = self
        }
        sortItem.menu = menu
        grid.onSort = { [weak self] field, ascending in self?.sort(field, ascending) }
        grid.onColumnsChanged = { [weak self] widths, choices in
            guard let self else { return }
            var settings = viewer.settings
            settings.columnWidths = widths
            settings.columns = choices
            viewer.saveSettings(settings)
        }
        filterItem.action = #selector(openFilter)
        filterItem.target = self
        filterItem.isBordered = true
        syncControls()
        browser.onFilesReset { [weak self] in self?.popover.close(); self?.updateGroupingMenu() }
        browser.onScanStateChanged { [weak self] in
            guard let self, popover.isShown else { return }
            (popover.contentViewController as? FilterPanel)?.refresh()
        }
    }

    func syncControls() {
        syncLocation()
        let q = browser.query
        if categoryButton.titleOfSelectedItem != q.category.rawValue { categoryButton.selectItem(withTitle:q.category.rawValue) }
        let index = grid.details ? 1 : 0
        if modes.selectedIndex != index { modes.selectedIndex = index }
        grid.syncSort()
        grid.applyColumns()
        let direction = q.ascending ? "升序" : "降序"
        sortItem.toolTip = "按\(q.sort.rawValue)\(direction)"
        for item in sortItem.menu.items {
            item.state = item.title == q.sort.rawValue || item.title == direction ? .on : .off
            // 原版只列出当前分类适用的排序字段。
            if let field = Catalog.Sort(rawValue: item.title) { item.isHidden = !field.applies(to: q.category) }
        }
        updateGroupingMenu()
        let active = q.filter != BasicFilter()
        let label = active ? "已筛选" : "筛选"
        guard filterItem.label != label || filterItem.image == nil else { return }
        filterItem.label = label
        filterItem.toolTip = active ? "筛选已开启，点按修改或清除" : "按格式、大小和修改日期筛选"
        let symbol = active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: filterItem.label)
        filterItem.image = active ? image?.withSymbolConfiguration(.init(paletteColors: [.white, .controlAccentColor])) : image
    }

    @objc func pickCategory(_ sender: NSMenuItem) {
        if let value = FolderLensCore.Category(rawValue: sender.title) { category(value) }
    }

    func category(_ category: FolderLensCore.Category) {
        var q = browser.query
        q.category = category
        // 换到不适用当前排序字段的分类时改回按名称排序（原版 UpdateSortOptions）。
        if !q.sort.applies(to: category) { q.sort = .name }
        browser.change(q)
        grid.switchView(details: viewChoices[category] ?? ![.images, .media, .videos].contains(category))
        syncControls()
    }

    @objc func changeFileMode(_ sender: NSToolbarItemGroup) { chooseMode(sender.selectedIndex == 1) }
    @objc func showGrid() { chooseMode(false) }
    @objc func showDetails() { chooseMode(true) }

    private func chooseMode(_ details: Bool) {
        viewChoices[browser.query.category] = details
        grid.switchView(details: details)
        modes.selectedIndex = details ? 1 : 0
        window?.makeFirstResponder(grid.document)
    }

    @objc func firstFile() { grid.jump(to: 0) }
    @objc func lastFile() { grid.jump(to: browser.results.count - 1) }
    @objc func focusSearch() {
        if viewing && viewer.reading { viewer.reader.showSearch() }
        else { inBrowser { [weak self] in self?.searchItem.beginSearchInteraction() } }
    }
    @objc func searchNow() { search(delayed: false) }

    func controlTextDidChange(_ obj: Notification) {
        guard (searchItem.searchField.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        search(delayed: true)
    }

    private func search(delayed: Bool) {
        var q = browser.query
        q.search = searchItem.searchField.stringValue
        browser.change(q, delayed: delayed)
    }

    @objc func pickSort(_ item: NSMenuItem) {
        if let field = Catalog.Sort(rawValue: item.title) { sort(field, browser.query.ascending) }
    }

    @objc func pickDirection(_ item: NSMenuItem) { sort(browser.query.sort, item.title == "升序") }

    func sort(_ field: Catalog.Sort, _ ascending: Bool) {
        var q = browser.query
        q.sort = field
        q.ascending = ascending
        browser.change(q)
        syncControls()
    }

    @objc func openFilter() {
        if popover.isShown { popover.close(); return }
        // The previous popover can still be finishing its close animation.
        popover = NSPopover()
        popover.behavior = .transient
        let summary = [grid.statusText, activeFilterSummary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        let panel = FilterPanel(browser: browser, summary: summary) { [weak self] filter in
            guard let self else { return }
            popover.close()
            var q = browser.query
            q.filter = filter
            browser.change(q)
            syncControls()
        }
        panel.clearAll = { [weak self] in self?.clearFilters(nil) }
        panel.folderRules = { [weak self] in
            self?.popover.close()
            self?.openFolderRules(nil)
        }
        popover.contentViewController = panel
        popover.show(relativeTo: filterItem)
        panel.refresh()
    }

    /// 原版 UpdateDirectoryScopeBanner：有浏览范围时在列表上方显示范围和“显示整个根目录”。
    func syncScope() {
        let q = browser.query
        let scoped = browser.collection == nil && q.scoped
        let hidden = !scoped || viewing
        if scoped {
            let text = "浏览范围：" + (q.scopeFolder.isEmpty ? "根目录" : q.scopeFolder) + (q.scopeDirect == true ? " · 仅当前目录中的文件" : "")
            if scopeBar.label.stringValue != text { scopeBar.label.stringValue = text }
            scopeBar.label.toolTip = browser.root.map { q.scopeFolder.isEmpty ? $0.path : $0.appendingPathComponent(q.scopeFolder).path }
        }
        if scopeBar.isHidden != hidden { scopeBar.isHidden = hidden }
        scopeBar.clear.target = self
        scopeBar.clear.action = #selector(clearScope(_:))
    }

    /// 原版 ClearDirectoryScope：清除浏览范围，保留类型、格式及其他筛选。
    @objc func clearScope(_ sender: Any?) {
        var q = browser.query
        guard q.scoped else { return }
        q.scope = nil
        q.scopeDirect = nil
        browser.change(q)
        syncControls()
        syncScope()
    }

    /// 原版“目录容量…”：统计当前文件夹，窗口独立于主窗口的浏览，主窗口换到别的文件夹时关闭。
    @objc func showCapacity(_ sender: Any?) {
        guard browser.collection == nil, let root = browser.root, root.isFileURL, browser.catalog != nil else { return }
        if let capacity, capacity.root == root, capacity.window?.isVisible == true {
            capacity.window?.makeKeyAndOrderFront(nil)
            return
        }
        capacity?.close()
        let controller = CapacityWindowController(root: root, skip: Set(browser.query.filter.skip ?? [])) { [weak self] path, direct in
            self?.browseCapacity(root: root, path: path, direct: direct)
        }
        capacity = controller
        controller.showWindow(nil)
    }

    /// 原版 BrowseCapacityDirectory：在主窗口只浏览这个目录（或它的直属文件），保留根目录、扫描和其他筛选。
    func browseCapacity(root: URL, path: String, direct: Bool) -> String? {
        guard browser.root == root, browser.collection == nil else { return "主窗口已切换文件夹，请关闭此统计窗口后重新打开。" }
        if viewing { exitViewer() }
        var q = browser.query
        q.scope = path.isEmpty ? nil : path
        q.scopeDirect = direct ? true : nil
        browser.change(q)
        syncControls()
        syncScope()
        window?.makeKeyAndOrderFront(nil)
        return nil
    }

    /// 原版“清除筛选”：清空全部条件（含文件夹规则和不扫描的文件夹）与搜索。
    @objc func clearFilters(_ sender: Any?) {
        if popover.isShown { popover.close() }
        var q = browser.query
        q.filter = BasicFilter()
        q.search = ""
        searchItem.searchField.stringValue = ""
        browser.change(q)
        syncControls()
    }

    /// 原版“更多条件与目录排除…”中的文件夹筛选和不扫描的文件夹。
    @objc func openFolderRules(_ sender: Any?) {
        guard browser.root != nil, !viewing, let window, window.attachedSheet == nil else { return }
        if popover.isShown { popover.close() }
        let sheet = FolderRulesSheet(browser: browser) { [weak self] rules, skip in
            guard let self else { return }
            var q = browser.query
            q.filter.rules = rules.isEmpty ? nil : rules
            q.filter.skip = skip.isEmpty || browser.collection != nil ? nil : skip
            browser.change(q)
            syncControls()
        }
        folderRules = sheet
        window.contentViewController?.presentAsSheet(sheet)
    }

    /// 原版“重新读取文件信息”：补读当前范围内图片、视频和音频缺少的尺寸、时长和拍摄时间，并重试读不出的文件。
    @objc func fillMetadata(_ sender: Any?) { browser.fillMetadata() }

    /// 原版 ShowActiveFilters：列出生效的筛选条件。
    var activeFilterSummary: String? {
        let f = browser.query.filter
        var parts: [String] = []
        let names = Dictionary(browser.groups.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        func groups(_ ids: Set<String>) -> String { ids.map { names[$0] ?? "已删除的收藏夹" }.sorted().joined(separator: "、") }
        if !f.includeGroups.isEmpty { parts.append("包含收藏：" + groups(f.includeGroups)) }
        if !f.excludeGroups.isEmpty { parts.append("排除收藏：" + groups(f.excludeGroups)) }
        let search = browser.query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty { parts.append("文件名：" + search) }
        if let v = f.minimum { parts.append("大小 ≥ " + ByteCountFormatter.string(fromByteCount: v, countStyle: .file)) }
        if let v = f.maximum { parts.append("大小 ≤ " + ByteCountFormatter.string(fromByteCount: v, countStyle: .file)) }
        let day = Date.FormatStyle.dateTime.year().month(.twoDigits).day(.twoDigits)
        for field in FilterField.allCases {
            guard let b = f.advanced?[field] else { continue }
            if field.codec {
                if !b.choices.isEmpty { parts.append(field.rawValue + "：" + b.choices.sorted().joined(separator: "、")) }
            } else if field.date {
                if let v = b.low { parts.append(field.rawValue + " 从 " + Date(timeIntervalSince1970: v).formatted(day)) }
                if let v = b.high { parts.append(field.rawValue + " 到 " + Date(timeIntervalSince1970: v - 1).formatted(day)) }
            } else {
                let number = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2))
                if let v = b.low { parts.append(field.rawValue + " ≥ " + v.formatted(number)) }
                if let v = b.high { parts.append(field.rawValue + " ≤ " + v.formatted(number)) }
            }
        }
        if !f.formats.isEmpty { parts.append("格式：" + f.formats.sorted().map { $0.isEmpty ? "无扩展名" : $0.uppercased() }.joined(separator: "、")) }
        if let raw = f.raw { parts.append(raw == .only ? "仅 RAW" : "排除 RAW") }
        if f.hidePairedRAW == true { parts.append("隐藏与 JPG 同名的 RAW") }
        if let motion = f.motion { parts.append(motion == .animated ? "仅动图" : "仅静态图") }
        if browser.collection == nil, !browser.ordinary, let levels = browser.query.maxLevels { parts.append("最多查看 \(levels) 层（当前目录为第 1 层）") }
        if let skip = f.skip, !skip.isEmpty { parts.append("不扫描 \(skip.count) 个文件夹") }
        let enabled = f.rules?.filter(\.enabled).count ?? 0
        if enabled > 0 { parts.append("文件夹筛选：\(enabled) 条规则") }
        if let v = f.since { parts.append("修改日期 从 " + v.formatted(day)) }
        if let v = f.before { parts.append("修改日期 到 " + v.addingTimeInterval(-1).formatted(day)) }
        if f.hidden == true { parts.append("显示隐藏文件") }
        if f.pendingOnly == true { parts.append("仅显示尚未判定的文件") }
        return parts.isEmpty ? nil : "生效筛选：" + parts.joined(separator: " · ")
    }
}
