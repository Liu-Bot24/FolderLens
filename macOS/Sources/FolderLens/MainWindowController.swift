import AppKit
import Quartz
import FolderLensCore

@MainActor
private final class BrowserWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let host = windowController as? MainWindowController,
           event.modifierFlags.intersection([.command,.control,.option,.shift]) == [.command,.control],
           event.charactersIgnoringModifiers?.lowercased() == "f" {
            host.fullPreview()
            return true
        }
        return super.performKeyEquivalent(with:event)
    }

    override func sendEvent(_ event: NSEvent) {
        if let host = windowController as? MainWindowController, host.viewing, host.viewer.isImmersive,
           [.mouseMoved,.leftMouseDragged,.leftMouseDown,.rightMouseDown,.rightMouseDragged,
            .otherMouseDown,.otherMouseDragged,.scrollWheel].contains(event.type) {
            host.viewer.hud.motion(host.viewer.view.convert(event.locationInWindow,from:nil))
        }
        if event.type == .scrollWheel, let host = windowController as? MainWindowController,
           host.browseVideo(with:event,at:event.locationInWindow) { return }
        // AVKit 子控件可能先消费翻页和退出键，保留其余原生控件事件。
        if event.type == .keyDown, let host = windowController as? MainWindowController, host.viewing,
           let focus = firstResponder as? NSView, focus.isDescendant(of: host.viewer.media),
           event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           [36, 49, 51, 53, 76, 115, 116, 119, 121, 123, 124].contains(event.keyCode) {
            host.viewer.canvas.keyDown(with: event)
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate, NSToolbarItemValidation, NSMenuItemValidation {
    lazy var edits = FileEdits(self)
    lazy var fileActions = FileActions(self)
    var playerSheet: PlayerSettingsSheet?
    var diagnostics: DiagnosticsSheet?
    var help: HelpWindowController?
    var playlistSheet: PlaylistSheet?
    lazy var transfer = TransferController(self)
    lazy var properties = PropertiesWindowController()
    /// 拷贝、剪切等操作结果，在状态栏短暂显示。
    private(set) var transientNote: String?
    private var noteTask: Task<Void, Never>?
    func setNote(_ text: String?) {
        noteTask?.cancel()
        transientNote = text
        guard text != nil else { return }
        noteTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, let self else { return }
            transientNote = nil
            refreshStatus()
        }
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { MainActor.assumeIsolated { fileActions.previewRequested } }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { MainActor.assumeIsolated { panel.dataSource = fileActions } }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { MainActor.assumeIsolated { panel.dataSource = nil; fileActions.endControl() } }
    let browser: BrowserController
    let grid: GridViewController
    let preview = PreviewViewController()

    let tree: DirectoryTree
    lazy var libraryUI = LibraryController(self)
    private(set) lazy var viewer = ImageViewer(host: self)
    private(set) var viewing = false
    private var enteredFromFullScreen = false
    /// 进入查看时选中的文件。返回列表时若仍是它，回到进入前的滚动位置。
    private var entryID: Int64?
    private(set) var transitioning = false
    private(set) var exitingViewer = false
    private let split = NSSplitViewController()
    private let previewItem: NSSplitViewItem
    private var standardPane: (width:CGFloat,treeCollapsed:Bool,treeWidth:CGFloat)?
    private var savePaneWidth: Task<Void,Never>?
    private var paneReady = false
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.main)
    private static let navigationItem = NSToolbarItem.Identifier("navigation")
    private static let upItem = NSToolbarItem.Identifier("up")
    private var spinnerDelay: Task<Void,Never>?
    private var spinnerVisible = false
    private static let openItem = NSToolbarItem.Identifier("open")
    static let refreshItem = NSToolbarItem.Identifier("refresh")
    static let stopItem = NSToolbarItem.Identifier("stop")
    private static let viewerBack = NSToolbarItem.Identifier("viewerBack")
    private static let viewerStep = NSToolbarItem.Identifier("viewerStep")
    private static let viewerZoom = NSToolbarItem.Identifier("viewerZoom")
    private static let viewerScale = NSToolbarItem.Identifier("viewerScale")
    private static let viewerRotate = NSToolbarItem.Identifier("viewerRotate")
    private static let viewerFull = NSToolbarItem.Identifier("viewerFull")
    static let viewerExternal = NSToolbarItem.Identifier("viewerExternal")
    private let mainToolbar = NSToolbar(identifier: "MainToolbar")
    private let imageToolbar = NSToolbar(identifier:"ImageToolbar")
    private let readerToolbar = NSToolbar(identifier:"ReaderToolbar")
    private static let imageTools: [NSToolbarItem.Identifier] = [viewerZoom,viewerScale,viewerRotate,viewerExternal,viewerFull]
    private static let readingTools: [NSToolbarItem.Identifier] = [
        .init("翻页"),.init("减小字号"),.init("增大字号"),.init("换行"),.init("编码"),.init("Markdown"),.init("查找")
    ]

    weak var tileSlider: NSSlider?
    weak var depthItem: NSToolbarItem?
    let address = NSTextField()
    let browseButton = NSButton()
    let browsePopover = NSPopover()
    let browseSegments = NSSegmentedControl(labels:["普通浏览","穿透浏览"],trackingMode:.selectOne,target:nil,action:nil)
    let browseOption = NSTextField(labelWithString:"")
    // Applies only to this run, including subsequent Finder opens.
    var crossEnabled = true
    let crossSwitch = NSSwitch()
    let depthButton = NSPopUpButton(frame:.zero, pullsDown:true)
    /// 地址栏随窗口伸缩（原版占满剩余宽度）。
    private(set) lazy var addressHost = ToolbarHost(address, width: 150...480)
    private var afterExit: (() -> Void)?
    let categoryButton = NSPopUpButton()
    let searchItem = NSSearchToolbarItem(itemIdentifier: .init("search"))
    let sortItem = NSMenuToolbarItem(itemIdentifier: .init("sort"))
    let filterItem = NSToolbarItem(itemIdentifier: .init("filter"))
    var popover = NSPopover()
    /// 原版 DirectoryScopePanel：浏览范围提示条，列表上方。
    let scopeBar = ScopeBar()
    /// 原版目录容量窗口。
    var capacity: CapacityWindowController?
    /// 最近打开的文件夹筛选表单（验证用）。
    weak var folderRules: FolderRulesSheet?
    var viewChoices = [FolderLensCore.Category: Bool]()
    /// 打开文件夹或单个文件（启动参数、拖到程序坞图标、访达“打开方式”）。
    lazy var opener = FileOpener(host: self)
    lazy var modes = NSToolbarItemGroup(itemIdentifier: .init("mode"),
        images: [NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "网格")!,
                 NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "详情")!],
        selectionMode: .selectOne, labels: ["网格", "详情"], target: self, action: #selector(changeFileMode))

    init(browser: BrowserController) {
        self.browser = browser
        grid = GridViewController(browser: browser)
        tree = DirectoryTree(browser: browser)
        previewItem = NSSplitViewItem(inspectorWithViewController: preview)
        let window = BrowserWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "FolderLens"
        window.minSize = NSSize(width: 820, height: 480)
        if !browser.verification { window.setFrameAutosaveName("MainWindow") }
        if window.frame.origin == .zero { window.center() }
        super.init(window: window)
        window.delegate = self
        window.acceptsMouseMovedEvents = true

        let treeItem = NSSplitViewItem(sidebarWithViewController: tree)
        treeItem.minimumThickness = 180
        treeItem.maximumThickness = 360
        treeItem.preferredThicknessFraction = 0.17
        previewItem.minimumThickness = 260
        previewItem.maximumThickness = 8192
        previewItem.preferredThicknessFraction = 0.36
        previewItem.canCollapse = true
        let gridItem = NSSplitViewItem(viewController: grid)
        gridItem.minimumThickness = 360
        gridItem.addTopAlignedAccessoryViewController(scopeBar)
        split.addSplitViewItem(treeItem)
        split.addSplitViewItem(gridItem)
        split.addSplitViewItem(previewItem)
        if !browser.verification { split.splitView.autosaveName = "MainSplit" }
        // 两个页面始终属于同一个窗口，反复替换根控制器会累积系统观察记录。
        window.contentViewController = viewer
        viewer.addChild(split)
        let browserView = split.view
        browserView.frame = viewer.view.bounds
        browserView.autoresizingMask = [.width,.height]
        viewer.view.addSubview(browserView)
        viewer.canvas.isHidden = true
        window.setContentSize(NSSize(width: 1240, height: 800))
        split.splitView.setPosition(220, ofDividerAt: 0)
        split.splitView.setPosition(1240 - initialInspectorWidth(windowWidth:1240,sidebar:220),ofDividerAt:1)
        split.view.layoutSubtreeIfNeeded()
        // 分栏宽度优先于播放器和预览的理想尺寸，仍允许用户拖动分隔条。
        previewItem.holdingPriority = NSLayoutConstraint.Priority(900)

        setupLocationControls()
        setupStatusBar()
        setupQueryControls()
        for bar in [mainToolbar,imageToolbar,readerToolbar] {
            bar.delegate = self
            bar.displayMode = .iconOnly
        }
        window.toolbar = mainToolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden

        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.grid.thumbnails.clearCache()
                self?.viewer.releaseCache()
                self?.preview.tiles.release()
                MediaLoader.shared.clearCache()
                GridItem.clearIcons()
            }
        }
        pressure.resume()
        grid.fileActions = fileActions
        grid.transfer = transfer
        tree.transfer = transfer
        grid.selectionWillChange = { [weak self] in
            self?.preview.selectionWillChange()
            self?.preview.media.reset()
            self?.preview.animation.stop()
            self?.preview.autoplayID = nil
        }
        preview.media.willPlay = { [weak self] in self?.fileActions.stopForPlayback() }
        preview.media.restoreFocus = { [weak self] in
            guard let self, !viewing else { return }
            self.window?.makeFirstResponder(grid.document)
        }
        preview.media.openExternal = { [weak self] file in self?.fileActions.external([file]) }
        preview.pasteboard = { [weak self] in self?.fileActions.pasteboard ?? .general }
        preview.cloudFinished = { [weak self] file in self?.browser.filesChanged([file]) }
        preview.actions.wide.target = self
        preview.actions.wide.action = #selector(toggleWidePreview)
        preview.reader.returnToList = { [weak self] in
            if let self { self.window?.makeFirstResponder(grid.document) }
        }
        preview.rootDirectory = { [weak self] in
            guard let self, self.browser.collection == nil else { return nil }
            return self.browser.root
        }
        preview.counter = { [weak self] in
            guard let self, let id = grid.previewID, let i = browser.results.index(of:id) else { return "" }
            return "\(i+1) / \(browser.results.count)"
        }
        preview.saveInfo = { [weak self] height,collapsed in
            guard let self else { return }
            var settings = viewer.settings
            settings.inspectorInfoHeight = height.map { Double($0) }
            settings.inspectorInfoCollapsed = collapsed
            viewer.saveSettings(settings)
        }
        NotificationCenter.default.addObserver(self,selector:#selector(inspectorResized),
            name:NSSplitView.didResizeSubviewsNotification,object:split.splitView)
        preview.imageView.onStep = { [weak self] in self?.stepPreview($0) }
        preview.onNavigate = { [weak self] in self?.stepList($0) }
        preview.neighbors = { [weak self] in
            guard let self, !viewing, let id = grid.previewID, let i = browser.results.index(of: id) else { return (false, false) }
            return (grid.neighbor(of: i, .previous) != nil, grid.neighbor(of: i, .next) != nil)
        }
        preview.windowButton.target = self
        preview.windowButton.action = #selector(windowPreview)
        preview.fullButton.target = self
        preview.fullButton.action = #selector(fullPreview)
        preview.imageView.lensPercent = { [weak self] in self?.viewer.settings.percent ?? 250 }
        grid.openImage = { [weak self] in self?.openResult($0) }
        grid.enterFullScreen = { [weak self] in self?.fullScreenResult($0) }
        browser.onScanStateChanged { [weak self] in
            guard let self else { return }
            // 停止按钮在扫描开始和结束时立即启用或停用。
            self.window?.toolbar?.validateVisibleItems()
            if viewing && !browser.advancingMedia { viewer.reconcile() }
        }
        grid.onSelectionChanged = { [weak self] file in
            guard let self else { return }
            preview.show(viewing ? nil : file)
        }
        grid.onStatusChanged = { [weak self] in
            self?.updateTitle()
            self?.preview.updateActions()
            self?.window?.toolbar?.validateVisibleItems()
        }
        browser.onFilesReset { [weak self] in
            // 原版：目录容量窗口属于原来的根目录，主窗口换到别的文件夹时关闭。
            if let self, let capacity, browser.root != capacity.root {
                capacity.close()
                self.capacity = nil
            }
            self?.fileActions.dismiss()
            if self?.browser.advancingMedia == true { self?.entryID = nil }
            else { self?.exitViewer() }
            self?.syncLocation()
            self?.updateTitle()
        }
        updateTitle()
        window.makeFirstResponder(grid.document)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func initialInspectorWidth(windowWidth:CGFloat,sidebar:CGFloat) -> CGFloat {
        // 在小窗口保留原有详情列的可见空间。只用于首次分配，不限制用户手动加宽。
        let listWidth:CGFloat = 670
        return max(260,min(720,floor(windowWidth*0.36),windowWidth-sidebar-listWidth))
    }

    func restoreInspector(_ settings: ViewerSettings) {
        preview.restoreInfo(height:settings.inspectorInfoHeight,collapsed:settings.inspectorInfoCollapsed == true)
        if !paneReady, !previewItem.isCollapsed {
            split.view.layoutSubtreeIfNeeded()
            let saved = settings.inspectorWidth.flatMap { $0.isFinite && $0 >= 260 ? CGFloat($0) : nil }
            let sidebar = split.splitViewItems[0].isCollapsed ? 0 : tree.view.frame.width
            let width = saved ?? initialInspectorWidth(windowWidth:split.splitView.bounds.width,sidebar:sidebar)
            if abs(preview.view.frame.width-width) > 0.5 { positionInspector(width:width) }
        }
        paneReady = true
    }

    @objc private func inspectorResized() {
        guard paneReady, standardPane == nil, !viewing, !previewItem.isCollapsed,
              NSApp.currentEvent?.type == .leftMouseDragged, window?.inLiveResize == false else { return }
        savePaneWidth?.cancel()
        savePaneWidth = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
            guard let self, standardPane == nil, !previewItem.isCollapsed, !viewing else { return }
            var settings = viewer.settings
            settings.inspectorWidth = Double(preview.view.frame.width)
            viewer.saveSettings(settings)
        }
    }

    func positionInspector(width:CGFloat) {
        // 先完成侧边栏的布局，然后移动原生分隔线。拖动时 AppKit 的宽度约束先于静态保持优先级。
        let divider = split.splitView
        let hold = previewItem.holdingPriority
        previewItem.holdingPriority = .defaultLow
        let x = max(360,divider.bounds.width-width.rounded())
        divider.setPosition(x,ofDividerAt:1)
        split.view.layoutSubtreeIfNeeded()
        previewItem.holdingPriority = hold
    }

    @objc func toggleWidePreview() {
        let divider = split.splitView, sidebar = split.splitViewItems[0]
        let behavior = sidebar.collapseBehavior
        sidebar.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        defer { sidebar.collapseBehavior = behavior }
        if let saved = standardPane {
            positionInspector(width:saved.width)
            sidebar.isCollapsed = saved.treeCollapsed
            split.view.layoutSubtreeIfNeeded()
            if !saved.treeCollapsed { divider.setPosition(saved.treeWidth,ofDividerAt:0) }
            DispatchQueue.main.async { [weak self] in
                guard let self, standardPane == nil else { return }
                positionInspector(width:saved.width)
            }
            standardPane = nil
            preview.actions.wide.toolTip = "加宽预览"
        } else {
            standardPane = (preview.view.frame.width,sidebar.isCollapsed,tree.view.frame.width)
            sidebar.isCollapsed = true
            split.view.layoutSubtreeIfNeeded()
            let target = max(standardPane?.width ?? 0,divider.bounds.width*0.62)
            DispatchQueue.main.async { [weak self] in
                guard let self, standardPane != nil else { return }
                positionInspector(width:target)
            }
            preview.actions.wide.toolTip = "还原预览宽度"
        }
        preview.actions.wide.setAccessibilityLabel(preview.actions.wide.toolTip)
        split.view.layoutSubtreeIfNeeded()
    }

    /// 双击按类型打开（原版 OpenSelected）：图片全屏，文本在窗口中阅读，音频在检查器试听，
    /// 视频默认交给系统关联的播放器，设置为内置时在窗口中播放，其余类型交给系统打开。
    func openResult(_ index: Int) {
        guard !viewing, !transitioning, !exitingViewer, let kind = browser.results.kind(at:index) else { return }
        if grid.previewID != browser.results.id(at:index) { grid.select(index:index) }
        if kind.hasImageThumbnail {
            enterViewer(index)
            if viewing, !enteredFromFullScreen { toggleViewerFullScreen() }
        } else if Category.text.includes(kind) || (kind == .video && viewer.settings.internalVideo == true) {
            enterViewer(index)
        } else if kind == .audio {
            previewItem.isCollapsed = false
            if preview.media.file != nil { preview.media.playPause() }
            else { preview.autoplayID = browser.results.id(at: index) }
        } else {
            fileActions.openIndex(index)
        }
    }

    /// 列表中按回车（原版 ToggleBrowser → EnterFullScreen）：任何类型都进入全屏查看，
    /// 视频和音频不自动播放；查看器不能显示的类型显示文件信息和打开按钮。
    func fullScreenResult(_ index: Int) {
        guard !viewing, !transitioning, !exitingViewer, let id = browser.results.id(at:index) else { return }
        if grid.previewID != id { grid.select(index:index) }
        enterViewer(index, autoplay:false)
        if viewing, !enteredFromFullScreen { toggleViewerFullScreen() }
    }

    /// 窗口预览和全屏预览查看当前选中项；没有选中时从第一项开始（原版 EnterFullScreen）。
    private var previewIndex: Int? {
        let index = grid.previewID.flatMap(browser.results.index) ?? 0
        return browser.results.id(at:index) == nil ? nil : index
    }

    @objc func windowPreview() {
        if viewing { exitViewer(); return }
        guard let index = previewIndex else { return }
        if grid.previewID == nil { grid.select(index:index) }
        enterViewer(index, autoplay:false)
    }

    @objc func fullPreview() {
        if !viewing {
            windowPreview()
            if enteredFromFullScreen { return }
        }
        toggleViewerFullScreen()
    }

    func inBrowser(_ action: @escaping () -> Void) {
        if viewing || exitingViewer {
            afterExit = action
            exitViewer()
        } else { action() }
    }

    func enterViewer(_ index: Int, autoplay: Bool = true) {
        guard !viewing, !exitingViewer, !transitioning, let window else { return }
        let results = browser.results
        guard let kind = results.kind(at: index), let id = results.id(at: index) else { return }
        fileActions.dismiss()
        viewer.reading = Category.text.includes(kind)
        if grid.previewID != id { grid.select(index: index) }
        entryID = id
        preview.stopPlayback()
        if preview.animation.count > 1 || preview.isLoading { preview.show(nil) }
        grid.savePosition()
        viewing = true
        enteredFromFullScreen = window.styleMask.contains(.fullScreen)
        SoakTiming.measure("enterToolbar") {
            window.toolbar = viewer.reading ? readerToolbar : imageToolbar
            window.titleVisibility = .visible
            if viewer.reading { viewer.reader.wrapItem?.isHidden = false }
            else { imageTools(kind.hasImageThumbnail, video: kind == .video) }
        }
        SoakTiming.measure("attachViewer") {
            split.view.isHidden = true
            grid.deferSelectionDisplay = true
            viewer.canvas.isHidden = false
        }
        window.representedURL = nil
        window.toolbar?.isVisible = viewer.reading || !enteredFromFullScreen
        viewer.immersive(enteredFromFullScreen)
        SoakTiming.measure("layoutViewer") { viewer.view.layoutSubtreeIfNeeded() }
        window.makeFirstResponder(viewer.canvas)
        viewer.show(index, autoplay: autoplay)
    }

    /// 视频封面及 AVKit 的画面区与图片使用同一套滚轮导航，不接管传输条、胶片条或修饰键。
    func browseVideo(with event:NSEvent, at location:NSPoint) -> Bool {
        let media = viewing ? viewer.media : preview.media
        guard (!viewing || viewer.fullScreenMedia), !media.isHiddenOrHasHiddenAncestor,
              media.file?.kind == .video, event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty,
              let content = window?.contentView, let hit = content.hitTest(content.superview?.convert(location,from:nil) ?? location),
              hit === media || hit.isDescendant(of:media) else { return false }
        let point = media.convert(location,from:nil)
        if media.movie != nil && (point.y < 48 || (point.x < 54 && point.y > media.bounds.height-54)) { return false }
        if viewing { viewer.canvas.scrollWheel(with:event) }
        else { preview.imageView.browseWheel(with:event) }
        return true
    }

    /// 原版小预览上的滚轮：在图片和视频之间切换，列表选中跟随。
    /// 检查器“上一个文件”“下一个文件”：按列表顺序移动选择，跳过折叠的分组（原版 Navigate）。
    func stepList(_ direction: Direction) {
        guard !viewing, let id = grid.previewID, let i = browser.results.index(of: id),
              let n = grid.neighbor(of: i, direction) else { return }
        grid.select(index: n)
    }

    func stepPreview(_ direction: Direction) {
        guard !viewing, let id = grid.previewID, let i = browser.results.index(of: id),
              let n = browser.results.adjacent(to: i, direction: direction, category: .media) else { return }
        grid.select(index: n)
    }

    /// 缩放、适屏和旋转只对图片有效，视频、音频和其他类型时隐藏。
    /// “外部播放”只在视频时显示（原版 VideoExternalOpen），音频的按钮在播放控制行。
    func imageTools(_ visible: Bool, video: Bool = false) {
        guard viewing, !viewer.reading else { return }
        for item in imageToolbar.items {
            let shown: Bool
            switch item.itemIdentifier {
            case Self.viewerZoom, Self.viewerScale, Self.viewerRotate: shown = visible
            case Self.viewerExternal: shown = video
            default: continue
            }
            if item.isHidden == shown { item.isHidden = !shown }
        }
    }

    /// 查看时在文本和其他类型之间翻页，换上对应的工具栏和键盘焦点。
    func viewerModeChanged() {
        guard viewing, let window else { return }
        let bar = viewer.reading ? readerToolbar : imageToolbar
        if window.toolbar !== bar { window.toolbar = bar }
        if viewer.reading { viewer.reader.wrapItem?.isHidden = false }
        window.toolbar?.isVisible = viewer.reading || !viewer.isImmersive
        viewer.hud.activate(viewer.isImmersive)
        window.makeFirstResponder(viewer.reading ? viewer.reader.text : viewer.canvas)
    }

    /// 原版查看时翻到哪一项，列表就选中哪一项（Navigate）。浏览布局隐藏期间不滚动列表。
    func viewerFollowed(_ index: Int) {
        guard viewing else { return }
        grid.select(index: index, scroll: false)
    }

    func exitViewer() {
        guard viewing else { return }
        fileActions.dismiss()
        // 立即使旧根 ID 和解码代次失效，同时恢复列表，避免系统对空黑画布做退出动画。
        viewing = false
        exitingViewer = true
        viewer.stop()
        if let window {
            viewer.immersive(false)
            SoakTiming.measure("attachSplit") {
                viewer.canvas.isHidden = true
                split.view.isHidden = false
            }
            SoakTiming.measure("exitToolbar") {
                window.toolbar = mainToolbar
                window.titleVisibility = .hidden
            }
            window.toolbar?.isVisible = true
            window.representedURL = nil
            SoakTiming.measure("layoutSplit") { split.view.layoutSubtreeIfNeeded() }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        completeExit()
    }

    func toggleViewerFullScreen() {
        guard viewing, !transitioning, let window else { return }
        transitioning = true
        window.toggleFullScreen(nil)
    }

    private func completeExit(force: Bool = false) {
        guard exitingViewer, !transitioning, let window else { return }
        if !force && !enteredFromFullScreen && window.styleMask.contains(.fullScreen) {
            transitioning = true
            window.toggleFullScreen(nil)
            return
        }
        exitingViewer = false
        SoakTiming.measure("restoreGrid") {
            grid.deferSelectionDisplay = false
            // 原版返回列表：没有翻页时回到进入前的滚动位置，翻过页就显示并选中最后查看的文件。
            if let id = grid.previewID, id != entryID, let index = browser.results.index(of: id) {
                grid.discardPosition()
                grid.select(index: index)
            } else { grid.restorePosition() }
        }
        entryID = nil
        if let id = grid.previewID, preview.selectedFile == nil {
            browser.read([id]) { [weak self] files in
                guard let self, !viewing, grid.previewID == id else { return }
                preview.show(files[id])
            }
        }
        window.makeFirstResponder(grid.document)
        updateTitle()
        let action = afterExit
        afterExit = nil
        action?()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        transitioning = true
        if viewing {
            viewer.immersive(true)
            window?.toolbar?.isVisible = viewer.reading
        }
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        if viewing { viewer.cancelDirectoryMove() }
        transitioning = true
    }

    private func transitionFinished(full: Bool, failed: Bool = false) {
        transitioning = false
        if viewing {
            viewer.immersive(full)
            window?.toolbar?.isVisible = viewer.reading || !full
            window?.makeFirstResponder(viewer.reading ? viewer.reader.text : viewer.canvas)
        }
        if exitingViewer {
            DispatchQueue.main.async { [weak self] in self?.completeExit(force: failed) }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) { transitionFinished(full: true) }
    func windowDidExitFullScreen(_ notification: Notification) { transitionFinished(full: false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { transitionFinished(full: false, failed: true) }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { transitionFinished(full: true, failed: true) }

    /// 浏览时不显示标题：位置在地址栏，文件统计和扫描进度在底部状态栏（同原版）。
    /// 标题仍是当前文件夹名，用于“窗口”菜单和调度中心。查看时显示标题（文件名）和缩放比例。
    func viewerStatusChanged() {
        guard viewing, let window else { return }
        let title = viewer.titleText.isEmpty ? "FolderLens" : viewer.titleText
        if window.title != title { window.title = title }
        if window.subtitle != viewer.scaleText { window.subtitle = viewer.scaleText }
    }

    func updateTitle() {
        guard let window else { return }
        if viewing { viewerStatusChanged(); return }
        let title = browser.collection.map { id in libraryUI.items.groups.first { $0.id == id }?.name ?? "收藏夹" }
            ?? browser.root.map { $0.path == "/" ? "启动磁盘" : $0.lastPathComponent } ?? "FolderLens"
        if window.title != title { window.title = title }
        if !window.subtitle.isEmpty { window.subtitle = "" }
        refreshStatus()
        syncScope()
        if browser.query.filter != BasicFilter() {
            filterItem.toolTip = grid.statusText + "\n点按修改或清除筛选"
        }
        updateScanTools()
    }

    // 刷新和停止是两个固定按钮（同原版），扫描状态只改变它们是否可用。
    // 状态栏的转圈延后出现，短扫描不闪烁。
    private func updateScanTools() {
        let bar = grid.statusBar
        let busy = browser.isScanning
        if !busy {
            spinnerDelay?.cancel()
            spinnerDelay = nil
            if spinnerVisible {
                spinnerVisible = false
                bar.spinner.stopAnimation(nil)
            }
        } else if !spinnerVisible && spinnerDelay == nil {
            spinnerDelay = Task { [weak self] in
                do { try await Task.sleep(for:.milliseconds(350)) } catch { return }
                guard let self else { return }
                spinnerDelay = nil
                guard browser.isScanning, !viewing else { return }
                spinnerVisible = true
                grid.statusBar.spinner.startAnimation(nil)
                updateScanTools()
            }
        }
        if bar.spinner.isHidden == spinnerVisible { bar.spinner.isHidden = !spinnerVisible }
        let detail = grid.incompleteDetail
        if bar.warning.toolTip != detail { bar.warning.toolTip = detail }
        if bar.warning.isHidden != (detail == nil) { bar.warning.isHidden = detail == nil }
    }

    @objc func openFolderPanel(_ sender: Any?) {
        guard let window else { return }
        if viewing || exitingViewer { inBrowser { [weak self] in self?.openFolderPanel(nil) }; return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "浏览"
        panel.message = "选择要浏览的文件夹，FolderLens 会一并列出所有子文件夹中的文件。"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated { self?.browser.open(url) }
        }
    }

    @objc func refresh(_ sender: Any?) { browser.refresh() }

    func stopMedia() {
        fileActions.dismiss()
        preview.media.reset()
        if viewing { viewer.stop() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if viewing { viewer.canvas.endPress(); viewer.hud.revealCursor() }
    }

    func windowWillClose(_ notification: Notification) {
        preview.animation.stop()
        stopMedia()
        browser.abandonScan()
    }

    @objc func back(_ sender: Any?) { if viewing { exitViewer() } else { browser.back() } }
    @objc func forward(_ sender: Any?) { browser.forward() }
    @objc func up(_ sender: Any?) { browser.up() }
    @objc func stop(_ sender: Any?) { browser.stopScan() }
    @objc func togglePreview(_ sender: Any?) { previewItem.animator().isCollapsed.toggle() }

    @objc func navigate(_ sender: NSToolbarItemGroup) {
        sender.selectedIndex == 0 ? back(sender) : forward(sender)
    }

    @objc func showIncomplete(_ sender: Any?) {
        guard let window, let detail = grid.incompleteDetail else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "结果不完整"
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }

    @objc func go(_ sender: Any?) {
        guard let window else { return }
        if viewing || exitingViewer { inBrowser { [weak self] in self?.go(nil) }; return }
        let alert = NSAlert()
        alert.messageText = "前往文件夹"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        input.placeholderString = "输入绝对路径或以 ~/ 开头的路径"
        input.stringValue = browser.collection == nil ? browser.root?.path ?? "" : ""
        alert.accessoryView = input
        alert.addButton(withTitle: "前往")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            Task { @MainActor in
                guard let message = await self?.browser.go(to: input.stringValue) else { return }
                let error = NSAlert()
                error.messageText = "无法前往文件夹"
                error.informativeText = message
                _ = await error.beginSheetModal(for: window)
            }
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if viewing { return true }
        if let group = item as? NSToolbarItemGroup, item.itemIdentifier == Self.navigationItem {
            group.subitems[0].isEnabled = browser.canBack
            group.subitems[1].isEnabled = browser.canForward
            return browser.canBack || browser.canForward
        }
        return enabled(item.action)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(slides) {
            item.title = viewing && viewer.sliding ? "暂停幻灯片" : "播放幻灯片"
            guard let id = viewing ? viewer.currentID : grid.previewID, let i = browser.results.index(of:id) else { return false }
            if viewing && viewer.displayedID == nil && !viewer.loadingImage { return false }
            return browser.results.kind(at:i)?.hasImageThumbnail == true
        }
        if item.action == #selector(imageCommand(_:)) { return imageCommandsEnabled }
        if item.action == #selector(fullPreview) || item.action == #selector(windowPreview) {
            return !transitioning && !exitingViewer && (viewing || previewIndex != nil)
        }
        if item.action == #selector(togglePaths) {
            // 原版收藏夹中显示的是文件所在的完整路径，标签随之改为“文件路径”。
            item.title = browser.collection == nil ? "显示相对路径" : "显示文件路径"
            item.state = grid.showPaths ? .on : .off
            return !viewing && !grid.details
        }
        if viewing && [#selector(showGrid), #selector(showDetails), #selector(firstFile),
                       #selector(lastFile)].contains(where: { $0 == item.action }) {
            return false
        }
        if item.action == #selector(pickCategory(_:)) {
            item.state = item.title == browser.query.category.rawValue ? .on : .off
        }
        if item.action == #selector(togglePreview(_:)) {
            item.title = previewItem.isCollapsed ? "显示预览" : "隐藏预览"
        }
        return enabled(item.action)
    }

    private func enabled(_ action: Selector?) -> Bool {
        switch action {
        case #selector(back(_:)): viewing || browser.canBack
        case #selector(focusAddress): browser.collection == nil
        case #selector(forward(_:)): browser.canForward
        case #selector(stop(_:)): browser.isScanning
        case #selector(refresh(_:)): browser.root != nil
        case #selector(openFilter), #selector(openFolderRules(_:)): browser.root != nil && !viewing
        case #selector(fillMetadata(_:)): browser.catalog != nil && !browser.fillingMetadata && !viewing
        case #selector(clearFilters(_:)): !viewing && (browser.query.filter != BasicFilter() || !browser.query.search.isEmpty)
        case #selector(up(_:)): browser.collection == nil && browser.root != nil && (browser.root?.path != "/" || !browser.query.scopeFolder.isEmpty)
        case #selector(showCapacity(_:)): browser.collection == nil && browser.root?.isFileURL == true && browser.catalog != nil
        case #selector(copy(_:)): viewing ? viewer.currentID != nil : !grid.selected.isEmpty
        case #selector(cut(_:)), #selector(moveTo(_:)):
            !transfer.busy && !edits.busy && (viewing ? viewer.operationFile != nil : !grid.selected.isEmpty)
        case #selector(paste(_:)), #selector(moveItemsHere(_:)): transfer.canPaste
        case #selector(playResults(_:)):
            player != nil && viewer.settings.playlists == true && browser.catalog != nil && browser.results.count > 0 && !browser.queryChanged
        default: true
        }
    }

    // MARK: Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        // 三套工具栏各建一次。避免每次切换都移除并重新显示十多个玻璃控件。
        if toolbar !== mainToolbar {
            return [Self.viewerBack,.flexibleSpace,Self.viewerStep] +
                (toolbar === readerToolbar ? Self.readingTools : Self.imageTools)
        }
        // 跟踪分隔项在重新接入窗口时会累积玻璃交互状态，用原生间距布局。
        // 浏览时不显示标题，默认窗口宽度下全部放得下。标题可见且工具栏放不下时，
        // 每次重新布局都会累积系统玻璃控件状态。
        return [.toggleSidebar,Self.navigationItem,Self.upItem,
                Self.refreshItem,Self.stopItem,Self.openItem,.init("address"),.init("depth"),.flexibleSpace,
                .init("category"),modes.itemIdentifier,sortItem.itemIdentifier,filterItem.itemIdentifier,
                .flexibleSpace,searchItem.itemIdentifier,.toggleInspector]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [.space]
    }

    func toolbarWillAddItem(_ notification: Notification) {
        if let item = notification.userInfo?["item"] as? NSToolbarItem {
            if item.itemIdentifier == .toggleSidebar { item.isNavigational = true }
            if item.itemIdentifier == .toggleSidebar || item.itemIdentifier == .toggleInspector {
                item.target = split
            }
        }
        DispatchQueue.main.async { [weak self] in self?.updateTitle() }
    }

    @objc func viewerCommand(_ sender: NSToolbarItem) {
        let commands: [NSToolbarItem.Identifier: [ImageViewer.Command]] = [
            Self.viewerBack: [.close], Self.viewerStep: [.previous, .next], Self.viewerZoom: [.zoomOut, .zoomIn],
            Self.viewerScale: [.fit, .actual], Self.viewerRotate: [.rotateLeft, .rotateRight],
            Self.viewerFull: [.fullScreen]]
        guard let list = commands[sender.itemIdentifier] else { return }
        let index = (sender as? NSToolbarItemGroup)?.selectedIndex ?? 0
        if list.indices.contains(index) { viewer.perform(list[index]) }
    }

    private func readingItems(itemIdentifier id: NSToolbarItem.Identifier) -> NSToolbarItem? {
        let r = viewer.reader
        let item = NSToolbarItem(itemIdentifier:id)
        item.label = id.rawValue
        item.toolTip = id.rawValue
        item.target = r
        switch id.rawValue {
        case "换行":
            let control = NSStackView(views:[NSTextField(labelWithString:"自动换行"),r.wrap])
            control.spacing = 6
            control.setFrameSize(control.fittingSize)
            item.view = control
            item.isHidden = r.formatted != nil
            r.wrapItem = item
        case "翻页":
            let specs = [("chevron.up", "向上翻页", "向上翻页（↑ / 滚轮向上）"), ("chevron.down", "向下翻页", "向下翻页（↓ / 滚轮向下）")]
            let group = NSToolbarItemGroup(itemIdentifier: id,
                images: specs.map { NSImage(systemSymbolName: $0.0, accessibilityDescription: $0.1) ?? NSImage() },
                selectionMode: .momentary, labels: specs.map(\.1), target: r, action: #selector(ReaderPane.pageButtons(_:)))
            group.label = "翻页"
            group.controlRepresentation = .expanded
            for (sub, spec) in zip(group.subitems, specs) { sub.toolTip = spec.2 }
            return group
        case "编码": item.view = r.codec
        case "Markdown": item.view = r.layoutButton
        case "减小字号","增大字号","查找":
            let symbol = id.rawValue == "查找" ? "magnifyingglass" : id.rawValue == "减小字号" ? "textformat.size.smaller" : "textformat.size.larger"
            item.image = NSImage(systemSymbolName:symbol,accessibilityDescription:id.rawValue)
            item.action = id.rawValue == "查找" ? #selector(ReaderPane.showSearch) :
                id.rawValue == "减小字号" ? #selector(ReaderPane.smaller) : #selector(ReaderPane.larger)
        default: return nil
        }
        return item
    }

    private func viewerItem(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        func symbol(_ name: String, _ label: String) -> NSImage {
            NSImage(systemSymbolName: name, accessibilityDescription: label) ?? NSImage(size: NSSize(width: 16, height: 16))
        }
        let groups: [NSToolbarItem.Identifier: (String, [(String, String, String)])] = [
            Self.viewerStep: ("上一项/下一项", [("chevron.left", "上一项", "上一项（←、Page Up、退格）"),
                                         ("chevron.right", "下一项", "下一项（→、Page Down、空格）")]),
            Self.viewerZoom: ("缩放", [("minus.magnifyingglass", "缩小", "缩小（⌘−）"),
                                     ("plus.magnifyingglass", "放大", "放大（⌘+）")]),
            Self.viewerScale: ("适屏/实际像素", [("arrow.down.right.and.arrow.up.left", "适屏", "适屏（B）"),
                                          ("1.magnifyingglass", "实际像素", "实际像素 100%（⌘0）")]),
            Self.viewerRotate: ("旋转", [("rotate.left", "左转", "向左旋转（⇧R），不修改文件"),
                                       ("rotate.right", "右转", "向右旋转（R），不修改文件")])]
        if let (label, specs) = groups[identifier] {
            let group = NSToolbarItemGroup(itemIdentifier: identifier, images: specs.map { symbol($0.0, $0.1) },
                                           selectionMode: .momentary, labels: specs.map(\.1),
                                           target: self, action: #selector(viewerCommand(_:)))
            group.label = label
            group.controlRepresentation = .expanded
            for (item, spec) in zip(group.subitems, specs) { item.toolTip = spec.2 }
            return group
        }
        let spec: (String, String, String)
        switch identifier {
        case Self.viewerBack: spec = ("chevron.backward", "返回浏览", "返回浏览（Esc）")
        case Self.viewerFull: spec = ("arrow.up.left.and.arrow.down.right", "全屏", "全屏（⌃⌘F）")
        case Self.viewerExternal:
            let item = NSToolbarItem(itemIdentifier: identifier)
            item.label = "外部播放"
            item.toolTip = "使用设置中的外部播放器打开视频"
            item.image = symbol("arrow.up.forward.app", "外部播放")
            item.target = viewer
            item.action = #selector(ImageViewer.openOther)
            item.isBordered = true
            item.isHidden = true
            return item
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = spec.1
        item.toolTip = spec.2
        item.image = symbol(spec.0, spec.1)
        item.target = self
        item.action = #selector(viewerCommand(_:))
        item.isBordered = true
        if identifier == Self.viewerBack { item.isNavigational = true }
        return item
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if Self.readingTools.contains(itemIdentifier) { return readingItems(itemIdentifier: itemIdentifier) }
        if toolbar !== mainToolbar {
            let item = viewerItem(itemIdentifier)
            if toolbar === readerToolbar, let group = item as? NSToolbarItemGroup {
                group.label = "上一个文件 / 下一个文件"
                for (button,title) in zip(group.subitems,["上一个文件","下一个文件"]) {
                    button.label = title
                    button.toolTip = title
                }
            }
            return item
        }
        func symbol(_ name: String, _ label: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: label)
        }
        switch itemIdentifier {
        case .init("address"), .init("depth"):
            let item = NSToolbarItem(itemIdentifier:itemIdentifier)
            let depth = itemIdentifier.rawValue == "depth"
            item.label = depth ? "浏览模式" : "地址"
            item.view = depth ? browseButton : addressHost
            item.autovalidates = false
            item.visibilityPriority = depth ? .high : .low
            if depth { depthItem = item }
            else {
                let go = NSMenuItem(title:"编辑地址",action:#selector(focusAddress),keyEquivalent:"")
                go.target = self
                item.menuFormRepresentation = go
            }
            syncLocation()
            return item
        case .init("category"):
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "分类"
            item.view = categoryButton
            item.menuFormRepresentation = NSMenuItem()
            item.menuFormRepresentation?.title = "分类"
            item.menuFormRepresentation?.submenu = categoryButton.menu?.copy() as? NSMenu
            return item
        case modes.itemIdentifier: return modes
        case sortItem.itemIdentifier: return sortItem
        case filterItem.itemIdentifier: return filterItem
        case searchItem.itemIdentifier: return searchItem
        case Self.navigationItem:
            let group = NSToolbarItemGroup(itemIdentifier: itemIdentifier,
                                           images: [symbol("chevron.left", "后退")!, symbol("chevron.right", "前进")!],
                                           selectionMode: .momentary, labels: ["后退", "前进"],
                                           target: self, action: #selector(navigate(_:)))
            group.label = "后退/前进"
            group.isNavigational = true
            group.controlRepresentation = .expanded
            group.subitems[0].toolTip = "后退（⌘[）"
            group.subitems[1].toolTip = "前进（⌘]）"
            return group
        default: break
        }
        let spec: (String, String, String, Selector)
        switch itemIdentifier {
        case Self.upItem: spec = ("上一级", "上一级（⌘↑）", "arrow.up", #selector(up(_:)))
        case Self.refreshItem: spec = ("刷新", "重新扫描当前目录（⌘R）", "arrow.clockwise", #selector(refresh(_:)))
        case Self.stopItem: spec = ("停止扫描", "停止扫描，保留已发现的文件（⌘.）", "xmark", #selector(stop(_:)))
        case Self.openItem: spec = ("打开目录", "打开目录（⌘O）", "folder.badge.plus", #selector(openFolderPanel(_:)))
        default: return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = spec.0
        item.toolTip = spec.1
        item.image = symbol(spec.2, spec.0)
        item.action = spec.3
        item.target = self
        item.isBordered = true
        if itemIdentifier == Self.upItem { item.isNavigational = true }
        return item
    }
}
