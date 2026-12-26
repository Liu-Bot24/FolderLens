import AppKit
import FolderLensCore

extension MainWindowController {
    func setupLocationControls() {
        address.placeholderString = "输入目录路径"
        address.setAccessibilityLabel("地址")
        address.bezelStyle = .roundedBezel
        address.usesSingleLineMode = true
        address.lineBreakMode = .byTruncatingHead
        address.target = self
        address.action = #selector(openAddress)
        browseButton.bezelStyle = .toolbar
        browseButton.setAccessibilityLabel("浏览模式")
        browseButton.target = self
        browseButton.action = #selector(showBrowseOptions)
        browseButton.image = NSImage(systemSymbolName:"chevron.down",accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:10,weight:.medium))
        browseButton.imagePosition = .imageTrailing
        browsePopover.behavior = .transient
        let panel = NSViewController()
        panel.view = NSView(frame:NSRect(x:0,y:0,width:258,height:100))
        browsePopover.contentViewController = panel
        browseSegments.target = self
        browseSegments.action = #selector(changeBrowseMode)
        browseSegments.segmentStyle = .rounded
        browseSegments.alignment = .center
        for i in 0...1 { browseSegments.setWidth(110,forSegment:i) }
        browseSegments.sizeToFit()
        browseSegments.setFrameOrigin(NSPoint(x:round((258-browseSegments.frame.width)/2),y:74-round(browseSegments.frame.height/2)))
        browseOption.frame = NSRect(x:15,y:22,width:173,height:18)
        crossSwitch.target = self
        crossSwitch.action = #selector(toggleCrossDirectory)
        crossSwitch.controlSize = .small
        crossSwitch.setAccessibilityLabel("全屏时跨目录浏览")
        crossSwitch.toolTip = "全屏查看图片或视频时，前后切换可继续到相邻目录。"
        crossSwitch.sizeToFit()
        crossSwitch.setFrameOrigin(NSPoint(x:241-crossSwitch.frame.width,y:31-round(crossSwitch.frame.height/2)))
        for control in [browseSegments,browseOption,crossSwitch,depthButton] as [NSView] { panel.view.addSubview(control) }
        depthButton.bezelStyle = .rounded
        depthButton.setAccessibilityLabel("查看层级")
        depthButton.toolTip = "当前目录算第 1 层。仅限制显示范围，仍扫描所有子目录。"
        // 下拉按钮的第一个项目只显示标题。初始名称不可和可选项重复，否则 AppKit 会合并两项。
        depthButton.addItem(withTitle:"查看层级")
        for level in 0...6 {
            let title = level == 0 ? "所有层级" : level == 6 ? "自定义…" : "\(level) 层"
            depthButton.addItem(withTitle:title)
            let item = depthButton.lastItem!
            item.target = self
            item.action = #selector(chooseDepth)
            item.tag = level
        }
        depthButton.sizeToFit()
        let size = depthButton.frame.size
        let width = max(106,size.width)
        depthButton.frame = NSRect(x:246-width,y:31-round(size.height/2),width:width,height:size.height)
    }

    @objc func showBrowseOptions() {
        guard browser.collection == nil else { return }
        if browsePopover.isShown { browsePopover.close(); return }
        syncLocation()
        browsePopover.show(relativeTo:browseButton.bounds,of:browseButton,preferredEdge:.minY)
    }

    @objc func changeBrowseMode(_ sender: NSControl) {
        selectMode(browseSegments.selectedSegment == 0)
    }

    @objc func selectBrowseMode(_ item: NSMenuItem) { selectMode(item.tag == 0) }

    private func selectMode(_ ordinary: Bool) {
        guard browser.collection == nil else { return }
        var q = browser.query
        guard browser.ordinary != ordinary else { return }
        let saved = browser.captureVisit?()
        libraryUI.externalImageSession = nil
        q.ordinary = ordinary ? true : nil
        browser.change(q)
        if var state = saved, !state.selection.isEmpty, q.scopeFolder.isEmpty {
            state.query = q
            browser.restoreVisit?(state)
        }
        syncControls()
    }

    @objc func toggleCrossDirectory() {
        guard browser.ordinary else { return }
        crossEnabled.toggle()
        if !crossEnabled { viewer.cancelDirectoryMove() }
        syncLocation()
    }

    func syncLocation() {
        let enabled = browser.collection == nil
        let path = browser.collection.map { key in
            "收藏夹：" + (browser.groups.first { $0.id == key }?.name ?? "")
        } ?? browser.root.map { browser.query.scopeFolder.isEmpty ? $0.path : $0.appendingPathComponent(browser.query.scopeFolder).path } ?? ""
        if address.toolTip != path || address.isEditable != enabled {
            address.stringValue = path
            address.toolTip = path
            address.isEditable = enabled
        }
        let level = enabled ? browser.query.maxLevels : nil
        let ordinary = browser.ordinary
        let mode = ordinary ? "普通浏览" : "穿透浏览"
        if browseButton.title != mode {
            browseButton.title = mode
            browseButton.sizeToFit()
        }
        browseButton.isEnabled = enabled
        browseSegments.selectedSegment = ordinary ? 0 : 1
        browseOption.stringValue = ordinary ? "全屏时跨目录浏览" : "查看层级"
        crossSwitch.isHidden = !ordinary
        crossSwitch.state = crossEnabled ? .on : .off
        depthButton.isHidden = ordinary
        let label = level.map { "\($0) 层" } ?? "所有层级"
        browseButton.toolTip = ordinary ? "普通浏览" : "穿透浏览 · \(label)"
        if depthButton.item(at:0)?.title != label {
            depthButton.item(at:0)?.title = label
            depthButton.synchronizeTitleAndSelectedItem()
        }
        depthButton.isEnabled = enabled
        depthItem?.isEnabled = enabled
        for item in depthButton.itemArray.dropFirst() {
            item.state = item.tag == min(6,level ?? 0) ? .on : .off
        }
        if let item = depthItem {
            let overflow = NSMenuItem(title:mode,action:nil,keyEquivalent:"")
            overflow.submenu = depthMenu()
            overflow.isEnabled = enabled
            item.menuFormRepresentation = overflow
        }
    }

    private func depthMenu() -> NSMenu {
        let menu = NSMenu()
        for (i,name) in ["普通浏览","穿透浏览"].enumerated() {
            let item = menu.addItem(withTitle:name,action:#selector(selectBrowseMode),keyEquivalent:"")
            item.target = self
            item.tag = i
            item.state = browser.ordinary == (i == 0) ? .on : .off
        }
        menu.addItem(.separator())
        if browser.ordinary {
            let item = menu.addItem(withTitle:"全屏时跨目录浏览",action:#selector(toggleCrossDirectory),keyEquivalent:"")
            item.target = self
            item.state = crossEnabled ? .on : .off
            return menu
        }
        for item in depthButton.itemArray.dropFirst() {
            if let copy = item.copy() as? NSMenuItem { menu.addItem(copy) }
        }
        return menu
    }

    @objc func focusAddress() {
        guard browser.collection == nil else { return }
        inBrowser { [weak self] in
            guard let self else { return }
            // 窗口太窄时地址栏收进工具栏的溢出菜单，此时改用“前往文件夹”。
            guard window?.toolbar?.visibleItems?.contains(where: { $0.view === addressHost }) == true else { go(nil); return }
            address.selectText(nil)
        }
    }

    @objc func openAddress() {
        guard browser.collection == nil else { return }
        let path = address.stringValue
        window?.makeFirstResponder(grid.document)
        address.stringValue = browser.root?.path ?? ""
        Task {
            if let error = await browser.go(to:path) { libraryUI.report(error) }
        }
    }

    @objc func chooseDepth(_ sender: NSMenuItem) {
        guard browser.collection == nil else { return }
        if sender.tag == 6 {
            browsePopover.close()
            let epoch = browser.rootEpoch
            let alert = NSAlert()
            alert.messageText = "查看层级"
            alert.informativeText = "当前目录算第 1 层。选 2 层时，还会显示直接子目录中的文件。请输入 1 至 32767 的整数。"
            let input = NSTextField(string:String(browser.query.maxLevels ?? 3))
            input.frame = NSRect(x:0,y:0,width:250,height:24)
            alert.accessoryView = input
            alert.window.initialFirstResponder = input
            alert.addButton(withTitle:"应用")
            alert.addButton(withTitle:"取消")
            while alert.runModal() == .alertFirstButtonReturn {
                guard epoch == browser.rootEpoch else { return }
                if applyCustomDepth(input.stringValue) { return }
                alert.informativeText = "层级无效。请输入 1 至 32767 的整数。"
                input.selectText(nil)
            }
        } else { applyDepth(sender.tag == 0 ? nil : sender.tag) }
    }

    func applyCustomDepth(_ input: String) -> Bool {
        guard browser.collection == nil, let n = Int(input.trimmingCharacters(in:.whitespacesAndNewlines)),
              FileQuery.levelRange.contains(n) else { return false }
        applyDepth(n)
        return true
    }

    private func applyDepth(_ levels:Int?) {
        var query = browser.query
        query.ordinary = nil
        query.maxLevels = levels
        browser.change(query)
        syncLocation()
    }

    func setupStatusBar() {
        let bar = grid.statusBar
        bar.warning.target = self
        bar.warning.action = #selector(showIncomplete(_:))
        bar.paths.target = self
        bar.paths.action = #selector(togglePaths)
        bar.slider.target = self
        bar.slider.action = #selector(resizeTiles(_:))
    }

    func appendPresentation(to menu:NSMenu) {
        menu.addItem(withTitle:"显示相对路径",action:#selector(togglePaths),keyEquivalent:"").target = self
        let size = menu.addItem(withTitle:"缩略图大小",action:nil,keyEquivalent:"")
        let slider = NSSlider(value:132,minValue:100,maxValue:300,target:self,action:#selector(resizeTiles))
        slider.isContinuous = false
        slider.frame = NSRect(x:12,y:6,width:180,height:22)
        let box = NSView(frame:NSRect(x:0,y:0,width:204,height:34))
        box.addSubview(slider)
        let item = NSMenuItem()
        item.view = box
        size.submenu = NSMenu()
        size.submenu?.addItem(item)
        tileSlider = slider
    }

    func applyPreferences(_ settings:ViewerSettings) {
        viewer.settings = settings
        restoreInspector(settings)
        syncLocation()
        grid.restoreColumns(widths:settings.columnWidths,choices:settings.columns)
        if let size = settings.tile, (100...300).contains(size) {
            tileSlider?.doubleValue = size
            grid.statusBar.slider.doubleValue = size
        }
        if settings.tile != nil || settings.paths == true {
            grid.setPresentation(tile:tileSlider?.doubleValue ?? grid.statusBar.slider.doubleValue,paths:settings.paths)
        }
        refreshStatus()
    }

    @objc func resizeTiles(_ sender:NSSlider) {
        // 菜单和状态栏各有一个滑块，保持一致。
        for slider in [tileSlider, grid.statusBar.slider] where slider !== sender { slider?.doubleValue = sender.doubleValue }
        var settings = viewer.settings
        settings.tile = sender.doubleValue
        grid.setPresentation(tile:settings.tile)
        viewer.saveSettings(settings)
    }

    @objc func togglePaths() {
        var settings = viewer.settings
        settings.paths = !grid.showPaths
        grid.setPresentation(paths:settings.paths)
        viewer.saveSettings(settings)
        refreshStatus()
    }
}
