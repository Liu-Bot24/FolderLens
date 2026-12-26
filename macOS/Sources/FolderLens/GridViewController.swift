import AppKit
import FolderLensCore
import UniformTypeIdentifiers

/// AppKit stores native grid selections as individual IndexPaths. Leave
/// normal gestures native and paint large ordinal ranges on reused items.
@MainActor
private final class FileGrid: NSCollectionView {
    weak var owner: GridViewController?
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else { return nil }
        guard let index = owner.fileIndex(path) else { return nil }
        return owner.fileMenu(at:index)
    }

    override func keyDown(with event: NSEvent) {
        if owner?.activate(event) != true { super.keyDown(with: event) }
    }

    override func scrollToBeginningOfDocument(_ sender: Any?) { owner?.jump(to: 0) }
    override func scrollToEndOfDocument(_ sender: Any?) { owner?.jumpToEnd() }
    override func moveToBeginningOfDocument(_ sender: Any?) { scrollToBeginningOfDocument(sender) }
    override func moveToEndOfDocument(_ sender: Any?) { scrollToEndOfDocument(sender) }
    override func selectAll(_ sender: Any?) { owner?.selectAllFiles() }
    override func deselectAll(_ sender: Any?) {
        if owner?.virtualSelection == true { owner?.clearVirtualSelection() }
        else { super.deselectAll(sender) }
    }

    // 原版拖入：拖到列表即拷贝或移动到当前文件夹。不显示插入位置。
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { owner?.dropUpdated(sender) ?? [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { owner?.dropUpdated(sender) ?? [] }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { owner?.dropEnded() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { owner?.performDrop(sender) ?? false }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { owner?.dropEnded() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { owner?.dropEnded() }

    private var pressedID: Int64?
    override func mouseDragged(with event: NSEvent) {
        guard pressedID != nil else { super.mouseDragged(with: event); return }
        pressedID = nil
        owner?.reportDragProblem()
    }

    override func mouseUp(with event: NSEvent) {
        guard let id = pressedID, let owner else { super.mouseUp(with: event); return }
        pressedID = nil
        if let index = owner.browser.results.index(of: id) { owner.select(index: index) }
    }

    override func mouseDown(with event: NSEvent) {
        pressedID = nil
        if event.clickCount == 2, GridViewController.plainClick(event.modifierFlags), let owner,
           let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            owner.openItem(at:path)
            return
        }
        if let owner, owner.virtualSelection {
            if event.modifierFlags.contains(.command),
               let p = indexPathForItem(at: convert(event.locationInWindow, from: nil)), let index = owner.fileIndex(p) {
                owner.toggle(index)
                return
            }
            if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)),
               let index = owner.fileIndex(path), owner.selected.contains(index) {
                pressedID = owner.browser.results.id(at:index)
                return
            }
            owner.clearVirtualSelection()
        }
        super.mouseDown(with: event)
    }
}

/// Shared viewport, selection and page cache for the grid and details.
@MainActor
final class GridViewController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout, NSMenuItemValidation {
    /// ⌘C 拷贝选中的文件（原版 Ctrl+C），可在访达中粘贴；搜索框等输入控件仍由自身处理。
    @objc func copy(_ sender: Any?) { fileActions?.copyFiles() }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return previewID != nil || !selected.isEmpty }
        return true
    }

    static let thumbnailSide: CGFloat = 144

    let browser: BrowserController
    let directories = DirectoryItems()
    weak var fileActions: FileActions?
    weak var libraryUI: LibraryController?
    func context(at index: Int) -> NSMenu? {
        guard browser.results.id(at: index) != nil else { return nil }
        if !selected.contains(index) { select(index: index) }
        return libraryUI?.context()
    }

    func fileMenu(at index: Int) -> NSMenu? {
        guard browser.results.id(at: index) != nil else { return nil }
        let menu = context(at: index) ?? NSMenu()
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        fileActions?.append(to: menu, context: true)
        return menu
    }

    func refreshStars() {
        guard !details else { return }
        for case let item as GridItem in collectionView.visibleItems() {
            if let path = item.starPath {
                libraryUI?.decorate(item, path: path)
            }
        }
    }

    let thumbnails = ThumbnailLoader()
    var selectionWillChange: (() -> Void)?
    var openImage: ((Int) -> Void)?
    /// 回车与原版 ToggleBrowser 一致：可预览的文件直接全屏查看。
    var enterFullScreen: ((Int) -> Void)?

    static func plainClick(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .shift, .control, .option]).isEmpty
    }

    func openItem(at path: IndexPath) {
        if path.section == 0, let directory = directories[path.item] {
            if directory == browser.selectedChild { browser.open(directory) }
        } else if let index = fileIndex(path) { openImage?(index) }
    }

    func activate(_ event: NSEvent) -> Bool {
        if let child = browser.selectedChild, document.window?.firstResponder === document,
           directories.index(of:child) != nil,
           ([36,76].contains(event.keyCode) && Self.plainClick(event.modifierFlags)) ||
           (event.keyCode == 125 && event.modifierFlags.intersection([.command,.control,.shift,.option]) == .command) {
            browser.open(child)
            return true
        }
        if event.charactersIgnoringModifiers == "s", Self.plainClick(event.modifierFlags),
           document.window?.firstResponder === document, let previewID, let index = browser.results.index(of: previewID) {
            libraryUI?.quick(index)
            return true
        }
        // Mac 文件列表中按空格是快速查看（访达习惯）。原版此键交给列表本身，不打开查看器。
        if event.keyCode == 49, Self.plainClick(event.modifierFlags), document.window?.firstResponder === document,
           previewID != nil || !selected.isEmpty {
            fileActions?.quickLook()
            return true
        }
        guard [36, 76].contains(event.keyCode),
              event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty,
              document.window?.firstResponder === document,
              let id = previewID, let index = browser.results.index(of: id) else { return false }
        (enterFullScreen ?? openImage)?(index)
        return true
    }

    private var savedPosition: (any Results, Int, CGFloat)?
    func historyFile(_ id: Int64?) -> ScannedFile? {
        guard let id else { return nil }
        return selectionFiles[id] ?? rows[id]
    }

    func savePosition() {
        guard let index = firstVisible, let frame = frame(at: index) else { return }
        savedPosition = (browser.results, index, document.visibleRect.minY - frame.minY)
    }

    func discardPosition() { savedPosition = nil }

    func restorePosition() {
        defer { savedPosition = nil }
        view.layoutSubtreeIfNeeded()
        document.layoutSubtreeIfNeeded()
        guard let (old, ordinal, offset) = savedPosition,
              let index = browser.results.restoredIndex(from: old, oldIndex: ordinal),
              let frame = frame(at: index) else { return }
        scrollTo(frame.minY + offset)
    }

    var onSelectionChanged: ((ScannedFile?) -> Void)?
    var folderRows = FolderRows()
    let pinned = NSButton()
    private var tops: [NSLayoutConstraint] = []
    private var underPinned: [NSLayoutConstraint] = []
    let table = FileTable()
    private(set) var details = false
    private(set) var awaitingReplacement = false
    var onSort: ((Catalog.Sort, Bool) -> Void)?
    /// 原版按分类记住详情视图显示的列（detail-column-visibility.json）；未选过的分类用默认列。
    var columnChoices: [String: [String]] = [:]
    var restoringColumns = false
    var columnSave: Task<Void, Never>?
    var onColumnsChanged: (([String: Double], [String: [String]]) -> Void)?
    private(set) var selected = IndexSet() {
        didSet {
            prepareDrag()
            if oldValue != selected || browser.applyingRecheck { fileActions?.gridChanged() }
        }
    }
    private(set) var previewID: Int64?
    private var interacted = false
    private var replacing = false
    private var live = false
    private var settle: Task<Void, Never>?
    /// 网格在动（拖动中，或停下还不到 180 毫秒）。这时不为卡片读尺寸：划过去的卡片不必读。
    private var moving = false
    private var keepPreviewVisible = false
    private var anchor: (old: any Results, index: Int, offset: CGFloat)?
    private var rows: [Int64: ScannedFile] = [:]
    let metrics = DetailMetrics()
    private var pageEpoch = 0
    private var waiting: [Int64: [(ScannedFile) -> Void]] = [:]
    var settled: Bool {
        !directories.loading && waiting.isEmpty && thumbnails.pendingCount == 0 && !coverUpdateScheduled && excerpts.pending == 0
    }
    /// 文本卡片的文档开头，只为可见卡片读。
    private(set) lazy var excerpts = TextExcerpts { [weak self] in self?.visiblePaths() ?? [] }
    private let activeTexts = NSHashTable<GridItem>.weakObjects()
    private var resizedTexts: Task<Void, Never>?

    // AppKit 会提前创建屏外卡片，异步页也可能在卡片离屏后才返回。
    // 等这一轮布局完成，只为可见卡片订阅封面。大视口分批补齐，不积压离屏任务。
    private let activeCovers = NSHashTable<GridItem>.weakObjects()
    private var coverUpdateScheduled = false
    private func updateCoversSoon() {
        guard !coverUpdateScheduled else { return }
        coverUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            coverUpdateScheduled = false
            let visible = details ? [] : collectionView.indexPathsForVisibleItems().compactMap {
                collectionView.item(at:$0) as? GridItem
            }
            let ids = Set(visible.map(ObjectIdentifier.init))
            for item in activeCovers.allObjects where !ids.contains(ObjectIdentifier(item)) {
                item.cancelSubscription()
                activeCovers.remove(item)
            }
            for item in visible where item.needsCover {
                if MediaLoader.shared.pending >= 72 { break }
                activeCovers.add(item)
                item.loadCover { [weak self] in self?.updateCoversSoon() }
            }
            // 文本卡片同样只为可见的读开头；划出去的还没读就作废（原版只为可见卡片读摘录）。
            for item in activeTexts.allObjects where !ids.contains(ObjectIdentifier(item)) {
                item.cancelExcerpt()
                activeTexts.remove(item)
            }
            excerpts.trim()
            let width = (collectionView.collectionViewLayout as? AdaptiveGridLayout)?.itemSize.width ?? 0
            for item in visible where item.needsExcerpt {
                activeTexts.add(item)
                item.loadExcerpt(cardWidth: width)
            }
        }
    }

    private func visiblePaths() -> Set<String> {
        guard !details else { return [] }
        return Set(collectionView.indexPathsForVisibleItems().compactMap {
            (collectionView.item(at: $0) as? GridItem)?.representedPath
        })
    }

    /// 卡片宽度变了（拖窗口、换大小）：停下 180 毫秒后为要更多字的文本卡片补读（原版 ScheduleTextThumbnails）。
    private func cardsResized() {
        resizedTexts?.cancel()
        resizedTexts = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { self?.updateCoversSoon() }
        }
    }
    private let pageSize = 128

    private(set) var collectionView: NSCollectionView!
    private let detailScroll = NSScrollView()
    private let gridScroll = NSScrollView()
    var scrollView: NSScrollView { details ? detailScroll : gridScroll }
    var document: NSView { details ? table : collectionView }
    var onStatusChanged: (() -> Void)?
    private(set) var statusText = ""
    /// Why the result is incomplete, with the permission hint; nil when it is complete.
    private(set) var incompleteDetail: String?
    /// 原版浏览区底部的状态栏，内容由窗口控制器更新。
    let statusBar = StatusBar()
    private let emptyTitle = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(labelWithString: "")
    private let emptyIcon = NSImageView()
    private let emptyButton = NSButton(title: "打开目录…", target: nil, action: nil)
    private var emptyStack: NSStackView!

    init(browser: BrowserController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func loadView() {
        let collectionView = FileGrid()
        collectionView.owner = self
        let layout = AdaptiveGridLayout()
        layout.resized = { [weak self] in self?.cardsResized() }
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColors = [.textBackgroundColor]
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(DirectoryItem.self,forItemWithIdentifier:DirectoryItem.identifier)
        collectionView.register(GridItem.self, forItemWithIdentifier: GridItem.identifier)
        collectionView.register(FolderHeader.self,forSupplementaryViewOfKind:FolderHeader.kind,withIdentifier:FolderHeader.reuse)
        self.collectionView = collectionView

        // The grid runs under the toolbar so the system scroll edge effect shows;
        // the clip view's top inset keeps the first row clear of it.
        setupDetails()
        // 原版拖出允许拷贝和移动：拖到访达时与访达之间拖动相同，同一卷默认移动。
        for local in [false, true] {
            collectionView.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: local)
            table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: local)
        }
        collectionView.registerForDraggedTypes([.fileURL])
        table.registerForDraggedTypes([.fileURL])
        detailScroll.documentView = table
        detailScroll.hasVerticalScroller = true
        detailScroll.hasHorizontalScroller = true
        detailScroll.autohidesScrollers = true
        detailScroll.translatesAutoresizingMaskIntoConstraints = false
        detailScroll.isHidden = true
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyTitle.font = .systemFont(ofSize: 15, weight: .semibold)
        emptyTitle.alignment = .center
        emptyTitle.lineBreakMode = .byWordWrapping
        emptyTitle.maximumNumberOfLines = 0
        emptyLabel.lineBreakMode = .byWordWrapping
        emptyLabel.maximumNumberOfLines = 0
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        emptyIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 44, weight: .light))
        emptyIcon.contentTintColor = .tertiaryLabelColor
        emptyButton.bezelStyle = .push
        emptyButton.controlSize = .large
        emptyButton.target = nil
        emptyButton.action = #selector(MainWindowController.openFolderPanel(_:))
        let empty = NSStackView(views: [emptyIcon, emptyTitle, emptyLabel, emptyButton])
        empty.orientation = .vertical
        empty.spacing = 6
        empty.setCustomSpacing(12, after: emptyIcon)
        empty.setCustomSpacing(16, after: emptyLabel)
        empty.translatesAutoresizingMaskIntoConstraints = false
        emptyStack = empty

        let root = NSView()
        root.addSubview(scrollView)
        root.addSubview(detailScroll)
        root.addSubview(empty)
        pinned.translatesAutoresizingMaskIntoConstraints = false
        pinned.isHidden = true
        root.addSubview(pinned)
        dropHighlight.isHidden = true
        dropHighlight.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dropHighlight)
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusBar)
        tops = [gridScroll,detailScroll].map { $0.topAnchor.constraint(equalTo:root.topAnchor) }
        underPinned = [gridScroll,detailScroll].map { $0.topAnchor.constraint(equalTo:pinned.bottomAnchor) }
        NSLayoutConstraint.activate(tops + [
            pinned.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor),
            pinned.heightAnchor.constraint(equalToConstant:32),
            pinned.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:12),
            pinned.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-12),
            detailScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            detailScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            detailScroll.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            emptyTitle.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            empty.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -48),
            empty.centerXAnchor.constraint(equalTo: root.safeAreaLayoutGuide.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: root.safeAreaLayoutGuide.centerYAnchor),
            dropHighlight.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 4),
            dropHighlight.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            dropHighlight.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            dropHighlight.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -4),
        ])
        view = root

        browser.rememberPosition = { [weak self] in self?.rememberVolumePosition() }
        browser.onFilesReset { [weak self] in self?.filesReset() }
        browser.willReplace = { [weak self] in self?.capture() }
        browser.selection = { [weak self] in self?.selected ?? [] }
        browser.didReplace = { [weak self] indexes in self?.replace(indexes) }
        let center = NotificationCenter.default
        for scrollView in [gridScroll, detailScroll] {
            scrollView.contentView.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            center.addObserver(self, selector: #selector(startScroll), name: NSScrollView.willStartLiveScrollNotification, object: scrollView)
            center.addObserver(self, selector: #selector(endScroll), name: NSScrollView.didEndLiveScrollNotification, object: scrollView)
        }
        browser.onScanStateChanged { [weak self] in
            guard let self else { return }
            directories.update(browser) { [weak self] in self?.refreshDirectories() }
            updateStatus()
            restoreVolumePosition()
        }
        updateStatus()
    }

    private var observingKey = false

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !observingKey else { return }
        observingKey = true
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.addObserver(self, selector: #selector(keyChanged), name: name, object: view.window)
        }
    }

    @objc private func keyChanged() {
        for case let item as DirectoryItem in collectionView.visibleItems() where item.isSelected { item.cell.needsDisplay = true }
        for case let item as GridItem in collectionView.visibleItems() where item.isSelected || item.rangeSelected {
            item.view.needsDisplay = true
        }
    }

    /// Top of the scrollable area: negative by the toolbar's height, because the
    /// content runs underneath it.
    private var insetTop: CGFloat { scrollView.contentView.contentInsets.top }
    private var top: CGFloat { -insetTop }
    /// The part of the grid not covered by the toolbar.
    var unobscuredRect: NSRect {
        var rect = document.visibleRect
        rect.origin.y += insetTop
        rect.size.height -= insetTop
        return rect
    }

    private func scrollTo(_ y: CGFloat) {
        document.scroll(NSPoint(x: document.visibleRect.minX, y: max(top, y)))
    }

    // 扫描中的小组可能从首屏移到末尾。临时补足末屏的可滚动空间，避免 AppKit
    // 把同一文件强行夹到视口底部。用户离开末屏或结果变长后即可收回。
    private var tailSpace: CGFloat = 0
    func allowRestoration(to y: CGFloat?) {
        let clip = scrollView.contentView
        let needed = y.map { max(0,ceil($0+clip.bounds.height-document.bounds.height)) } ?? 0
        guard needed != tailSpace else { return }
        var insets = clip.contentInsets
        insets.bottom = max(0,insets.bottom-tailSpace) + needed
        tailSpace = needed
        clip.contentInsets = insets
        // 写入自定义底边距会停用 AppKit 自动调整。离开末屏时交还工具栏和列头的边距。
        if needed == 0 { clip.automaticallyAdjustsContentInsets = true }
    }

    // MARK: Data updates

    @objc private func startScroll(_ note: Notification) {
        guard note.object as? NSScrollView === scrollView else { return }
        browser.userAction?()
        live = true
        moved()
    }

    @objc private func endScroll(_ note: Notification) {
        guard note.object as? NSScrollView === scrollView else { return }
        live = false
        moved()
    }

    @objc private func moved(_ note: Notification? = nil) {
        if let note, note.object as? NSClipView !== scrollView.contentView { return }
        guard !replacing, !awaitingReplacement, browser.results.count > 0 else { return }
        if tailSpace > 0 && scrollView.contentView.bounds.maxY < document.bounds.maxY {
            allowRestoration(to:nil)
        }
        updatePinned()
        if live || document.visibleRect.minY > top + 1 { interacted = true }
        if !details {
            MediaLoader.shared.gridMoved()
            if activeCovers.count > 0 || activeTexts.count > 0 { updateCoversSoon() }
        }
        browser.setScrolling(true)
        moving = true
        settle?.cancel()
        guard !live else { return }
        settle = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled {
                self?.browser.setScrolling(false)
                self?.moving = false
                self?.askCardSizes()
            }
        }
    }

    /// 卡片上要显示、缩略图和封面又没带来的尺寸（RAW 的相机预览、取自缓存的视频封面）向目录要：
    /// 和列表共用同一个读取器，只为可见的卡片读（原版 ReadDemandedMetadata）。网格在动时不读，
    /// 停下后由 askCardSizes 为露出来的卡片补读。
    func cardSize(_ id: Int64, then done: @escaping (Metrics) -> Void) -> Metrics? {
        guard !moving, let catalog = browser.catalog else { return nil }
        return metrics.request(id, catalog: catalog, revision: browser.resultsRevision, visible: { [weak self] in
            self?.visibleCardIDs() ?? []
        }, then: done)
    }

    private func visibleCardIDs() -> Set<Int64> {
        guard !details else { return [] }
        return Set(collectionView.indexPathsForVisibleItems().compactMap(fileIndex).compactMap(browser.results.id))
    }

    /// 滚动停下后，为露出来、还缺尺寸的卡片补读：滚动中没有读，屏外预先建好的卡片那时的请求也已作废。
    private func askCardSizes() {
        guard !details else { return }
        for path in collectionView.indexPathsForVisibleItems() {
            (collectionView.item(at: path) as? GridItem)?.askSize()
        }
    }

    private struct VolumePosition: Sendable {
        let ticket = UUID()
        let catalog:URL
        let snapshot:any Results
        let selected:IndexSet
        let focus:Int64?
        let first:Int?
        let offset:CGFloat
        let collapsed:Set<Data>
        let known:[Int64:ScannedFile]
    }
    private var volumePosition: VolumePosition?
    func forgetVolumePosition() { volumePosition = nil }

    private func rememberVolumePosition() {
        guard volumePosition == nil, browser.results.count > 0, let catalog = browser.catalog else { return }
        let first = firstVisible
        var known = selectionFiles
        for id in [first.flatMap(browser.results.id),previewID].compactMap({ $0 }) {
            if let file = rows[id] { known[id] = file }
        }
        volumePosition = VolumePosition(catalog:catalog.url,snapshot:browser.results,selected:selected,
            focus:previewID,first:first,offset:visibleOffset,collapsed:folderRows.closed,known:known)
    }

    private func restoreVolumePosition() {
        guard let saved = volumePosition, browser.hasSummary, !browser.reconciling,
              !browser.queryChanged, browser.results.count > 0 else { return }
        // 不跨运行库套用自增 ID。只对完成的快照重映射，避免首个扫描批次截断多选。
        guard let catalog = browser.catalog else { return }
        let revision = browser.resultsRevision, epoch = browser.rootEpoch, results = browser.results
        Task { [weak self] in
            let (selection,first,focus) = await Task.detached {
                let anchor = saved.first.flatMap { saved.snapshot.id(at:$0) }
                if catalog.url == saved.catalog {
                    return (results.remap(saved.selected,from:saved.snapshot),anchor.flatMap(results.index),
                            saved.focus.flatMap(results.index))
                }
                // SMB 内核读取挂起时旧数据库可能已隔离。只在相同卷键和卷内目录下
                // 使用断开前已读到的路径，映射到新库 ID，绝不复用旧库的序号。
                let ids = try? catalog.matchingPaths(saved.known.values.map(\.relativePath))
                func index(_ old:Int64) -> Int? {
                    guard let file = saved.known[old], let id = ids?[file.relativePath] else { return nil }
                    return results.index(of:id)
                }
                let indexes = IndexSet(saved.known.keys.compactMap { id -> Int? in
                    guard let i = saved.snapshot.index(of:id), saved.selected.contains(i) else { return nil }
                    return index(id)
                })
                return (indexes,anchor.flatMap(index),saved.focus.flatMap(index))
            }.value
            guard let self, volumePosition?.ticket == saved.ticket, browser.rootEpoch == epoch,
                  browser.resultsRevision == revision, !browser.queryChanged else { return }
            if case .finished(let summary) = browser.scanState, !summary.unavailable.isEmpty,
               selection.count < saved.selected.count || (saved.first != nil && first == nil) { return }
            forgetVolumePosition()
            document.layoutSubtreeIfNeeded()
            setSelection(selection,focus:focus ?? selection.last)
            if let first, let frame = frame(at:first) { scrollTo(frame.minY+saved.offset) }
        }
    }

    func filesReset() {
        metrics.reset()
        if !browser.disconnected && !browser.automaticRestart { forgetVolumePosition() }
        directories.reset()
        folderRows = FolderRows()
        if let saved = volumePosition { folderRows.closed = saved.collapsed }
        savedPosition = nil
        settle?.cancel()
        moving = false
        interacted = false
        live = false
        selected.removeAll()
        previewID = nil
        anchor = nil
        rows.removeAll()
        waiting.removeAll()
        thumbnails.removeAll()
        resetExcerpts()
        replace([])
        onSelectionChanged?(nil)
    }

    private func resetExcerpts() {
        resizedTexts?.cancel()
        for item in activeTexts.allObjects { item.cancelExcerpt() }
        activeTexts.removeAllObjects()
        excerpts.clear()
    }

    private func refreshDirectories() {
        let oldCount = folderRows.leading
        let oldOffset = document.visibleRect.minY
        let oldFirst = firstVisible
        let delta = oldFirst.flatMap(frame).map { oldOffset - $0.minY }
        let reveal = oldCount == 0 && browser.selectedChild != nil
        if directories.index(of:browser.selectedChild) == nil { browser.selectedChild = nil }
        replacing = true
        folderRows.leading = directories.count
        reload()
        if reveal { revealChild() }
        else if let i = oldFirst, let delta, let rect = frame(at:i), oldOffset > top || previewID != nil {
            scrollTo(rect.minY + delta)
        } else { scrollTo(oldOffset) }
        replacing = false
        updateStatus()
    }

    private func revealChild() {
        guard let index = directories.index(of:browser.selectedChild) else { return }
        if details { table.scrollRowToVisible(index) }
        else { collectionView.scrollToItems(at:[IndexPath(item:index,section:0)],scrollPosition:.nearestVerticalEdge) }
    }

    func ordinal(_ path: IndexPath) -> Int {
        browser.results.sections[path.section].lowerBound + path.item - (path.section == 0 ? folderRows.leading : 0)
    }

    fileprivate func fileIndex(_ path: IndexPath) -> Int? {
        guard browser.results.sections.indices.contains(path.section) else { return nil }
        let index = ordinal(path)
        return browser.results.sections[path.section].contains(index) ? index : nil
    }

    func path(_ i: Int) -> IndexPath {
        let sections = browser.results.sections
        let section = browser.results.sectionIndex(i)
        return IndexPath(item: i - sections[section].lowerBound + (section == 0 ? folderRows.leading : 0), section: section)
    }

    /// 列表顺序中相邻的文件，跳过折叠分组中的项。
    func neighbor(of index: Int, _ direction: Direction) -> Int? {
        var n = index + direction.rawValue
        while (0..<browser.results.count).contains(n) {
            guard let range = folderRows.hidden.rangeView.first(where: { $0.contains(n) }) else { return n }
            n = direction == .next ? range.upperBound : range.lowerBound - 1
        }
        return nil
    }

    func frame(at i: Int) -> NSRect? {
        guard (0..<browser.results.count).contains(i) else { return nil }
        if folderRows.hidden.contains(i) { return nil }
        if details {
            let extra = folderRows.groups.isEmpty ? folderRows.leading : browser.results.sectionIndex(i)+1-folderRows.hidden.count(in:0..<i)
            return table.rect(ofRow: i+extra)
        }
        return collectionView.collectionViewLayout?.layoutAttributesForItem(at: path(i))?.frame
    }

    var firstVisible: Int? {
        if details {
            let range = table.rows(in: unobscuredRect)
            return range.length == 0 ? nil : (range.location..<NSMaxRange(range)).lazy.compactMap { self.folderRows.file($0) }.first
        }
        return collectionView.indexPathsForVisibleItems().compactMap(fileIndex).min()
    }

    private var reorderCount: Int?
    private func capture() {
        reorderCount = details && browser.queryChanged && !awaitingReplacement && folderRows.groups.isEmpty
            ? browser.results.count : nil
        anchor = nil
        keepPreviewVisible = false
        if browser.queryChanged && !browser.showingFirstPage { interacted = false; return }
        if let previewID, let i = browser.results.index(of: previewID), let frame = frame(at: i) {
            keepPreviewVisible = contains(frame)
            if interacted && keepPreviewVisible && !folderRows.groups.isEmpty {
                anchor = (browser.results,i,document.visibleRect.minY-frame.minY)
                return
            }
        }
        guard interacted, let index = firstVisible, let frame = frame(at: index) else { return }
        anchor = (browser.results, index, document.visibleRect.minY - frame.minY)
    }

    private func contains(_ frame: NSRect) -> Bool {
        frame.minY >= unobscuredRect.minY && frame.maxY <= unobscuredRect.maxY
    }

    func switchView(details newValue: Bool) {
        browser.userAction?()
        guard details != newValue else { return }
        let old = browser.queryChanged ? nil : firstVisible
        replacing = true
        settle?.cancel()
        moving = false
        live = false
        awaitingReplacement = browser.queryChanged
        allowRestoration(to:nil)
        details = newValue
        if details { updateCoversSoon() }
        detailScroll.isHidden = !details
        gridScroll.isHidden = details
        // “相对路径”和缩略图大小只作用于网格。
        statusBar.paths.isEnabled = !details
        statusBar.slider.isEnabled = !details
        if details { fitNameColumn() }
        if details { collectionView.reloadData() } else { table.reloadData() }
        // The inactive control was emptied when hidden. Don't populate it
        // from a snapshot belonging to the previous category.
        if !awaitingReplacement {
            // 表格行高固定，先定位再由 AppKit 实例化可见行，避免深处切换
            // 时先构造整屏顶部单元格，随后又立刻将它们全部替换。
            if details {
                table.reloadData()
                reflectSelection()
            } else {
                view.layoutSubtreeIfNeeded()
                reload()
            }
            let target = previewID.flatMap { browser.results.index(of: $0) } ?? selected.first ?? old ?? 0
            if browser.selectedChild != nil { revealChild() }
            else if details, let frame = frame(at:target) {
                scrollTo(target == 0 ? top : frame.minY-insetTop)
            } else { jump(to: target) }
        }
        view.window?.makeFirstResponder(document)
        replacing = false
        pinned.tag = -1
        updatePinned()
        browser.setScrolling(false)
    }

    func jumpToEnd() {
        if browser.results.count > 0 { jump(to:browser.results.count - 1) }
        else if directories.count > 0 {
            if details { table.scrollRowToVisible(directories.count-1) }
            else { collectionView.scrollToItems(at:[IndexPath(item:directories.count-1,section:0)],scrollPosition:.bottom) }
        }
    }

    var visibleOffset: CGFloat {
        guard let firstVisible, let frame = frame(at: firstVisible) else { return 0 }
        return document.visibleRect.minY - frame.minY
    }

    func restore(_ selection: IndexSet, first: Int?, offset: CGFloat) {
        document.layoutSubtreeIfNeeded()
        if selection.isEmpty && browser.selectedChild != nil { revealChild(); return }
        setSelection(selection, focus: selection.last)
        if let first, let frame = frame(at: first) { scrollTo(frame.minY + offset) }
    }

    func jump(to index: Int) {
        browser.userAction?()
        if index == 0 {
            scrollTo(top)
        } else if let frame = frame(at:index) {
            scrollTo(frame.minY-insetTop)
        } else if folderRows.hidden.contains(index),
                  let header = folderHeaderFrame(browser.results.sectionIndex(index)) {
            scrollTo(header.minY-insetTop)
        } else { return }
        document.layoutSubtreeIfNeeded()
        updatePinned()
    }

    private(set) var showPaths = false
    func setPresentation(tile: Double? = nil, paths: Bool? = nil) {
        guard let layout = collectionView.collectionViewLayout as? AdaptiveGridLayout else { return }
        if let tile { layout.preferredTile = CGFloat(tile); layout.invalidateLayout() }
        if let paths { showPaths = paths }
        let first = firstVisible
        guard !details else { return }
        replacing = true
        reload(layoutParent:true)
        replacing = false
        if let first { jump(to:first) }
    }

    private func reload(layoutParent: Bool = false) {
        if details { table.reloadData() } else { collectionView.reloadData() }
        // 更新分节数量后才允许父视图布局，避免 AppKit 仍用旧路径请求新快照。
        if layoutParent { view.layoutSubtreeIfNeeded() }
        document.layoutSubtreeIfNeeded()
        reflectSelection()
    }

    static let dragLimit = 2048
    var virtualSelection: Bool { !details && selected.count > Self.dragLimit }

    func selectAllFiles() {
        if browser.deferSelectAll() { return }
        let range = IndexSet(integersIn: 0..<browser.results.count)
        setSelection(range, focus: firstVisible ?? range.first)
    }

    fileprivate func clearVirtualSelection() {
        guard !replacing else { return }
        setSelection([], focus: nil)
    }

    fileprivate func toggle(_ i: Int) {
        var indexes = selected
        if indexes.contains(i) { indexes.remove(i) } else { indexes.insert(i) }
        setSelection(indexes, focus: indexes.contains(i) ? i : nil)
    }

    /// 查看器打开期间列表隐藏：选中照常跟随翻页（原版 Navigate），只是不逐张改隐藏视图的选中外观，
    /// 回到列表时一次补上。
    var deferSelectionDisplay = false {
        didSet {
            guard oldValue, !deferSelectionDisplay else { return }
            replacing = true
            reflectSelection()
            replacing = false
        }
    }

    private func setSelection(_ indexes: IndexSet, focus: Int?) {
        updateSelection(indexes, focus: focus)
        guard !deferSelectionDisplay else { return }
        replacing = true
        reflectSelection()
        replacing = false
    }

    private func paintRanges() {
        for case let item as GridItem in collectionView.visibleItems() {
            item.rangeSelected = virtualSelection && selected.contains(item.ordinal)
        }
    }

    private func reflectSelection() {
        if let i = directories.index(of:browser.selectedChild) {
            if details { table.selectRowIndexes(IndexSet(integer:i),byExtendingSelection:false) }
            else { collectionView.selectionIndexPaths = [IndexPath(item:i,section:0)] }
            return
        }
        if details { table.selectRowIndexes(folderRows.convert(selected,toTable:true,results:browser.results), byExtendingSelection: false) }
        else {
            collectionView.selectionIndexPaths = virtualSelection ? [] : Set(selected.subtracting(folderRows.hidden).map(path))
            paintRanges()
        }
    }

    @objc func toggleFolder(_ sender: NSButton) {
        guard folderRows.groups.indices.contains(sender.tag) else { return }
        let section = sender.tag
        let group = folderRows.groups[section]
        var y = document.visibleRect.minY
        let wasPinned = !details && section == pinned.tag && folderRows.hidden.contains(group.range.lowerBound)
        folderRows.closed.formSymmetricDifference([Data(group.path.utf8)])
        replacing = true
        allowRestoration(to:nil)
        folderRows.reset(browser.results.folders)
        reload()
        if folderRows.hidden.contains(group.range.lowerBound), let header = folderHeaderFrame(section) {
            y = min(y,header.minY-insetTop)
        } else if wasPinned, let frame = frame(at:group.range.lowerBound) {
            y = frame.minY-insetTop
        }
        scrollTo(y)
        replacing = false
        pinned.tag = -1
        updatePinned()
    }

    private func replace(_ indexes: IndexSet) {
        replacing = true
        defer { replacing = false; anchor = nil; reorderCount = nil; updatePinned() }
        folderRows.reset(browser.results.folders)
        pinned.tag = -1
        let grouped = !folderRows.groups.isEmpty
        if !grouped || anchor == nil { allowRestoration(to:nil) }
        let changingHeaders = grouped == pinned.isHidden
        if changingHeaders {
            pinned.isHidden = !grouped
            NSLayoutConstraint.deactivate(grouped ? tops : underPinned)
            NSLayoutConstraint.activate(grouped ? underPinned : tops)
            if let layout = collectionView.collectionViewLayout as? AdaptiveGridLayout {
                layout.headerReferenceSize = grouped ? NSSize(width:1,height:32) : .zero
                layout.sectionInset = NSEdgeInsets(top:grouped ? 2 : 10,left:14,bottom:18,right:14)
            }
        }
        awaitingReplacement = false
        let results = browser.results
        if browser.applyingRecheck {
            // 同一收藏成员的 ID 不变，重挂后的绝对 URL 却可能已变化。
            if browser.collection != nil { selectionFiles.removeAll() }
            pageEpoch &+= 1
            waiting.removeAll()
            rows.removeAll()
            thumbnails.invalidateRequests()
            for item in activeTexts.allObjects { item.cancelExcerpt() }
            let focus = previewID.flatMap(results.index).flatMap { indexes.contains($0) ? $0 : nil }
            if let focus, let id = results.id(at: focus) {
                browser.read([id]) { [weak self] page in
                    guard let self, previewID == id else { return }
                    onSelectionChanged?(page[id])
                }
            }
        }
        selected = indexes
        if !indexes.isEmpty { browser.selectedChild = nil }
        if previewID.flatMap(results.index).map(indexes.contains) != true {
            showPreview(at: indexes.last)
        }
        if browser.extendingFirstPage && details && !grouped && !changingHeaders && !browser.applyingRecheck {
            // The realized rows are the exact prefix of the same SQL cursor.
            // Growing the backing range preserves their content and scroll offset.
            table.noteNumberOfRowsChanged()
            reflectSelection()
            return
        }
        // A query reset at a deep row must not lay out and request pages at
        // both the old and new offsets. Let AppKit lay out the new top once.
        if details && anchor == nil && !keepPreviewVisible {
            if !grouped && !changingHeaders && !browser.applyingRecheck && results.count > 0 &&
                reorderCount == results.count && table.numberOfRows == results.count {
                scrollTo(top)
                refreshRealizedDetails()
                reflectSelection()
                return
            }
            table.reloadData()
            if changingHeaders { view.layoutSubtreeIfNeeded() }
            scrollTo(top)
            reflectSelection()
            return
        }
        reload(layoutParent:grouped || changingHeaders)
        var y = top
        if let anchor, let index = results.restoredIndex(from: anchor.old, oldIndex: anchor.index),
           let frame = frame(at: index) {
            y = frame.minY + anchor.offset
        }
        if keepPreviewVisible, let previewID, let i = results.index(of: previewID), let frame = frame(at: i) {
            y = min(frame.minY - insetTop, max(y, frame.maxY - document.visibleRect.height))
        }
        if grouped && anchor != nil { allowRestoration(to:y) }
        scrollTo(y)
        document.layoutSubtreeIfNeeded()
    }

    /// 原版浏览区空状态：标题、说明，起始时带“打开文件夹”按钮。
    private func setEmpty(_ title: String, _ body: String, symbol: String, open: Bool = false) {
        emptyStack.isHidden = false
        emptyTitle.stringValue = title
        emptyLabel.stringValue = body
        emptyButton.isHidden = !open
        emptyIcon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: open ? 44 : 40, weight: .light))
    }

    private func updateStatus() {
        let count = browser.results.count
        emptyStack.isHidden = true
        if browser.root == nil {
            setEmpty("从一个目录开始", "集中浏览目录及各层子目录中的文件。\n点击“打开目录…”，或在工具栏的地址栏输入目录路径（⌘L）。",
                     symbol: "folder", open: true)
        }
        var text: String
        var problems: [String] = []
        switch browser.scanState {
        case .idle:
            text = "未打开目录"
        case .scanning:
            text = "正在扫描… 已发现 \(count) 个文件"
        case .finished(let summary):
            text = summary.cancelled
                ? "扫描已停止，已发现 \(count) 个文件（不完整）"
                : (browser.ordinary ? "\(count) 个文件" : "\(count) 个文件，\(summary.directories) 个目录")
            if summary.cancelled { problems.append("扫描在完成前被停止，只列出了已发现的文件。") }
        case .failed(let message):
            text = "无法读取此文件夹：" + String(message.prefix { !$0.isNewline })
            if count == 0 {
                setEmpty("暂时无法显示浏览结果", "无法读取此文件夹：" + message + "\n请检查文件夹是否可访问，或调整筛选条件后重试。",
                         symbol: "exclamationmark.triangle")
            }
        }
        if browser.query.filter != BasicFilter(), browser.isScanning || browser.hasSummary {
            let counts = browser.counts
            let prefix = browser.isScanning ? "正在扫描… " : ""
            var suffix = ""
            if case .finished(let summary) = browser.scanState, summary.cancelled { suffix = "，扫描已停止（不完整）" }
            if browser.query.filter.pendingOnly == true {
                text = prefix + "\(count) 个尚未判定的文件 / 共 \(counts.total) 个文件" + suffix
            } else {
                text = prefix + "显示 \(count) / 共 \(counts.total) 个文件" + suffix
                if counts.unknownMetadata > 0 { text += "，\(counts.unknownMetadata) 个缺少所需元数据，未计入" }
                if counts.unknownSize > 0 { text += "，\(counts.unknownSize) 个大小未知，未计入" }
                if counts.unknownDate > 0 { text += "，\(counts.unknownDate) 个修改日期未知，未计入" }
            }
        }
        if browser.showingFirstPage { text = "正在按名称排序…" }
        if browser.reconciling && browser.isScanning { text = "正在核对文件夹改动…" }
        if browser.fillingMetadata { text += "，正在读取文件信息…" }
        if browser.ordinary && browser.hasSummary { text = "\(directories.count) 个目录，" + text }
        if let error = directories.message { problems.append(error); text += "，无法列出子目录" }
        if browser.isScanning && browser.fileQuery.grouping != nil && browser.collection == nil { text += "，分组顺序尚未确定" }
        var denied = false
        if case .finished(let summary) = browser.scanState {
            if browser.collection != nil && browser.query.filter == BasicFilter() && !summary.cancelled {
                text = "\(count) 个文件"
            }
            if browser.collection != nil && count == 0 && !summary.unavailable.isEmpty {
                text = "收藏文件不可用"
                setEmpty(text, summary.unavailable.keys.sorted().joined(separator:"、") + "。重新连接后会自动恢复，也可按 ⌘R 刷新。",
                         symbol: "exclamationmark.triangle")
            }
            for (issue, number) in summary.unavailable.sorted(by: { $0.key < $1.key }) {
                text += "，\(number) 个\(issue)"
                problems.append("\(issue)（\(number)）。请在「收藏 › 未恢复的收藏」中查看。")
                if issue == "无权限" { denied = true }
            }
            if !summary.denied.isEmpty {
                text += "；\(summary.denied.count) 个无权限，结果不完整"
                problems.append("\(summary.denied.count) 个文件夹无权限读取：" + summary.denied.sorted().prefix(5).joined(separator: "、"))
                denied = true
            }
            if !summary.errors.isEmpty {
                text += "；\(summary.errors.count) 个读取失败，结果不完整"
                problems.append("\(summary.errors.count) 个文件夹读取失败：" + summary.errors.sorted().prefix(5).joined(separator: "、"))
            }
            if summary.skippedMountPoints > 0 {
                text += "；跳过 \(summary.skippedMountPoints) 个挂载点"
                problems.append("跳过了 \(summary.skippedMountPoints) 个其他卷的挂载点。")
            }
        }
        if browser.watchFailed { problems.append("无法监听外部改动，请用 ⌘R 刷新。") }
        if denied { problems.append(permissionHint) }
        if count == 0 && directories.count == 0 && browser.root != nil && emptyStack.isHidden {
            if browser.isScanning || directories.loading {
                setEmpty(browser.ordinary ? "正在扫描当前目录" : "正在扫描子目录", "首批文件准备好后会自动显示，随后继续加载。", symbol: "hourglass")
            } else if case .finished(let summary) = browser.scanState {
                if summary.cancelled {
                    setEmpty("扫描已停止", "扫描在完成前被停止，结果不完整。已发现的文件仍保留，可使用工具栏的刷新按钮（⌘R）继续核对目录。",
                             symbol: "stop.circle")
                } else if problems.isEmpty {
                    setEmpty("当前视图没有可显示的文件", "可调整工具栏中的类型、搜索或筛选条件，或选择其他文件夹。",
                             symbol: "doc.text.magnifyingglass")
                } else {
                    setEmpty("当前视图没有可显示的文件", "已读取的部分中没有符合当前条件的文件。结果不完整。\n" + problems[0],
                             symbol: "exclamationmark.triangle")
                }
            }
        }
        statusText = text
        incompleteDetail = problems.isEmpty ? nil : problems.joined(separator: "\n\n")
        // Stripes over an empty table read as rows; show them only with files.
        let stripes = count + directories.count > 0 && emptyStack.isHidden
        if table.usesAlternatingRowBackgroundColors != stripes {
            table.usesAlternatingRowBackgroundColors = stripes
            table.enclosingScrollView?.needsDisplay = true
        }
        onStatusChanged?()
    }

    var emptyMessage: String? { emptyStack.isHidden ? nil : emptyTitle.stringValue + "\n" + emptyLabel.stringValue }

    // MARK: Selection

    func select(index: Int, scroll: Bool = true) {
        guard let frame = frame(at: index) else { return }
        setSelection(IndexSet(integer: index), focus: index)
        if scroll && !contains(frame) {
            if index == 0 && directories.count > 0 { scrollTo(frame.minY-insetTop) }
            else { jump(to:index) }
        }
    }

    private(set) var selectionRevision: UInt64 = 0
    func updateSelection(_ indexes: IndexSet, focus: Int?, directory: URL? = nil) {
        guard !replacing else { return }
        browser.selectedChild = indexes.isEmpty ? directory : nil
        browser.selectionChanged()
        browser.userAction?()
        interacted = true
        selectionRevision &+= 1
        let wasVirtual = virtualSelection
        selected = indexes
        if wasVirtual || virtualSelection { paintRanges() }
        if focus == nil, let id = previewID, let index = browser.results.index(of: id), indexes.contains(index) { return }
        showPreview(at: focus ?? indexes.last)
    }

    private func showPreview(at focus: Int?) {
        let id = focus.flatMap { browser.results.id(at: $0) }
        guard id != previewID else { return }
        selectionWillChange?()
        previewID = id
        guard let id else { onSelectionChanged?(nil); return }
        browser.read([id]) { [weak self] rows in
            guard let self, self.previewID == id else { return }
            self.onSelectionChanged?(rows[id])
        }
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard !replacing, !details else { return }
        updateGridSelection(indexPaths.compactMap(fileIndex).max())
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        guard !replacing, !details else { return }
        updateGridSelection(nil)
    }

    private func updateGridSelection(_ focus: Int?) {
        let paths = collectionView.selectionIndexPaths
        let indexes = IndexSet(paths.compactMap(fileIndex))
        let child = paths.count == 1 ? paths.first.flatMap { directories[$0.item] } : nil
        updateSelection(indexes,focus:focus,directory:child)
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { browser.results.sections.count }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        guard !details, !awaitingReplacement, browser.results.sections.indices.contains(section) else { return 0 }
        let range = browser.results.sections[section]
        return folderRows.hidden.contains(range.lowerBound) ? 0 : range.count + (section == 0 ? folderRows.leading : 0)
    }

    // AppKit 逐项同步取 writer。独立保留整个选区的 URL，未就绪时整批拒绝。
    private(set) var selectionFiles: [Int64: ScannedFile] = [:]
    private var selectedURLs: [Int64: URL] = [:]
    private var selectionTicket = 0
    private var reportedDrag = false
    private var resolvingSelection = false
    var dragReady: Bool { !selected.isEmpty && selectedURLs.count == selected.count && selected.count <= Self.dragLimit }

    private func prepareDrag() {
        selectionTicket &+= 1
        let ticket = selectionTicket
        let results = browser.results
        let ids = selected.prefix(selected.count > Self.dragLimit ? 1 : Self.dragLimit).compactMap(results.id)
        var retained: [Int64: ScannedFile] = [:]
        var missing = [Int64]()
        for id in ids {
            if let file = selectionFiles[id] ?? rows[id] { retained[id] = file }
            else { missing.append(id) }
        }
        selectionFiles = retained
        selectedURLs = retained.mapValues(\.url)
        resolvingSelection = !missing.isEmpty
        guard resolvingSelection else { return }
        browser.read(missing) { [weak self] page in
            guard let self, ticket == selectionTicket else { return }
            resolvingSelection = false
            selectionFiles.merge(page,uniquingKeysWith: { old,_ in old })
            selectedURLs.merge(page.mapValues(\.url), uniquingKeysWith: { _, new in new })
        }
    }

    func reportDragProblem() {
        guard !reportedDrag else { return }
        reportedDrag = true
        let message: String
        if selected.count > Self.dragLimit { message = "一次最多拖出 \(Self.dragLimit) 个文件，请缩小选区。" }
        else if !folderRows.hidden.intersection(selected).isEmpty { message = "选区包含折叠分组，请展开后再拖出。" }
        else if resolvingSelection { message = "正在准备所选文件，请稍后再拖出。" }
        else { message = "无法取得完整选区，请重新选择文件。" }
        DispatchQueue.main.async { [weak self] in
            self?.reportedDrag = false
            self?.libraryUI?.report(message)
        }
    }

    func selectionURL(at index: Int) -> URL? {
        browser.results.id(at: index).flatMap { selectedURLs[$0] } ?? cachedURL(at: index)
    }

    private func dragURL(at index: Int) -> URL? {
        if selected.contains(index) && (!dragReady || !selected.intersection(folderRows.hidden).isEmpty) {
            reportDragProblem()
            return nil
        }
        return selectionURL(at: index)
    }

    func cachedURL(at index: Int) -> URL? {
        browser.results.id(at: index).flatMap { rows[$0]?.url }
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        fileIndex(indexPath).flatMap { dragURL(at:$0) } as NSURL?
    }

    // MARK: 拖入与拖出

    weak var transfer: TransferController?
    let dropHighlight = DropHighlight()

    func dropUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        let operation = transfer.map { $0.dropOperation(info, into: $0.browsedDirectory, fromList: false) } ?? []
        dropHighlight.isHidden = operation.isEmpty
        return operation
    }

    func dropEnded() { dropHighlight.isHidden = true }

    func performDrop(_ info: any NSDraggingInfo) -> Bool {
        dropHighlight.isHidden = true
        return transfer.map { $0.drop(info, into: $0.browsedDirectory, fromList: false) } ?? false
    }

    /// 拖到访达等处移动或删除后，按原位置核对。
    func draggedOut(_ operation: NSDragOperation) {
        guard !operation.isEmpty, operation != .copy, operation != .link else { return }
        let files = Array(selectionFiles.values)
        if !files.isEmpty { browser.filesChanged(files) }
    }

    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                        endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        draggedOut(operation)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                   operation: NSDragOperation) {
        draggedOut(operation)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        folderRows.file(row).flatMap(dragURL) as NSURL?
    }

    func fetch(_ index: Int, id: Int64, then apply: @escaping (ScannedFile) -> Void) {
        if let file = rows[id] { apply(file); return }
        if waiting[id] != nil {
            waiting[id]?.append(apply)
            return
        }
        let start = index / pageSize * pageSize
        let ids = browser.results.ids(in: start..<(start + pageSize)).filter {
            rows[$0] == nil && waiting[$0] == nil
        }
        for key in ids { waiting[key] = [] }
        waiting[id]?.append(apply)
        // BrowserController gates callbacks by root epoch. Requests survive
        // reordering because both the response and its listeners use row IDs.
        let epoch = pageEpoch
        browser.read(ids) { [weak self] page in
            guard let self, self.pageEpoch == epoch else { return }
            if self.rows.count + page.count > 12 * self.pageSize {
                let first = self.firstVisible ?? 0
                let visible = Set(self.browser.results.ids(in: first..<(first + self.pageSize)))
                self.rows = self.rows.filter { visible.contains($0.key) }
            }
            for key in ids {
                let callbacks = self.waiting.removeValue(forKey: key)
                guard let file = page[key] else { continue }
                self.rows[key] = file
                callbacks?.forEach { $0(file) }
            }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                        forRepresentedObjectAt indexPath: IndexPath) {
        if let card = item as? GridItem {
            card.cancelMedia()
            card.cancelExcerpt()
            activeTexts.remove(card)
            card.rowID = nil
            activeCovers.remove(card)
        }
    }

    /// 网格和全屏胶片条共用的缩略图像素尺寸，同一张图只解码一次。
    var thumbnailPixels: Int {
        let tile = (collectionView.collectionViewLayout as? AdaptiveGridLayout)?.preferredTile ?? 0
        return Int(max(Self.thumbnailSide, tile) * (view.window?.backingScaleFactor ?? 2))
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        if indexPath.section == 0, let directory = directories[indexPath.item] {
            let folder = collectionView.makeItem(withIdentifier:DirectoryItem.identifier,for:indexPath) as! DirectoryItem
            folder.show(directory)
            return folder
        }
        let item = collectionView.makeItem(withIdentifier: GridItem.identifier, for: indexPath) as! GridItem
        let i = ordinal(indexPath)
        guard let id = browser.results.id(at: i) else { return item }
        item.rowID = id
        item.ordinal = i
        item.cell.grouped = !folderRows.groups.isEmpty
        item.rangeSelected = virtualSelection && selected.contains(i)
        fetch(i, id: id) { [weak item, weak self] file in
            guard let self, let item, item.rowID == id else { return }
            self.libraryUI?.decorate(item, path: file.relativePath)
            item.configure(file: file, loader: self.thumbnails, pixelSize: self.thumbnailPixels,
                           record: self.browser.catalog.map { ($0, id) }, excerpts: self.excerpts) { [weak self] id, then in
                self?.cardSize(id, then: then)
            }
            if item.needsCover || item.needsExcerpt { self.updateCoversSoon() }
            if self.showPaths && !file.relativeDirectory.isEmpty { item.cell.subtitle = file.relativeDirectory }
        }
        return item
    }
}

@MainActor
final class GridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("GridItem")

    var ordinal = 0
    var rangeSelected = false { didSet { cell.isSelected = rangeSelected || isSelected } }
    var starPath: String?
    var rowID: Int64?
    var cell: GridCellView { view as! GridCellView }
    private var cancelCover: (() -> Void)?
    private var coverFile: ScannedFile?
    var needsCover: Bool { coverFile != nil && cancelCover == nil }
    /// 这张卡片在目录里的行：读缩略图、封面时读到的内容信息写进去（原版 RecordMetadata）。
    private var metadataRow: MetadataRecorder.Row?
    /// 向目录要尺寸；滤镜条等不显示信息行的地方为 nil。
    private var demand: ((Int64, @escaping (Metrics) -> Void) -> Metrics?)?
    /// 缩略图和封面没带来尺寸、还在等目录给的文件。
    private var sizeFile: ScannedFile?
    /// 文本卡片：要读开头的文件、已交给卡片的摘录和进行中的读取（原版 NeedsTextExcerpt）。
    private var textFile: ScannedFile?
    private var textShown: TextExcerpt?
    private var textRequest: CancellationFlag?
    private weak var excerpts: TextExcerpts?
    var needsExcerpt: Bool { textFile != nil && textRequest == nil && textShown?.atEnd != true }

    /// 为这样宽的卡片读够文档开头：已读的够用就不读；卡片太小、不显示文字时也不读。
    func loadExcerpt(cardWidth: CGFloat) {
        guard let file = textFile, textRequest == nil, let excerpts else { return }
        let box = GridCellView.textBox(cardWidth: cardWidth)
        let layout = TextCardLayout(width: Double(box.width), height: Double(box.height))
        guard layout.readBytes > 0, textShown?.covers(layout) != true else { return }
        if let known = excerpts.cached(file), known.excerpt?.covers(layout) != false {
            showText(known)
            return
        }
        let path = file.url.path
        textRequest = excerpts.request(file, bytes: layout.readBytes) { [weak self] state in
            guard let self, self.representedPath == path, self.textFile == file else { return }
            self.textRequest = nil
            self.showText(state)
            // 读取期间窗口可能变宽，按此刻的实际宽度补足。
            if self.needsExcerpt { self.loadExcerpt(cardWidth: self.cell.bounds.width) }
        }
    }

    /// 读到开头就显示；读不了时显示图标，提示里写原因，不再为这个版本重读。
    private func showText(_ state: TextCardState) {
        switch state {
        case .read(let excerpt):
            textShown = excerpt
            cell.excerpt = excerpt.text
        case .failed(let reason):
            textFile = nil
            cell.excerpt = nil
            cell.toolTip = reason
        }
    }

    func cancelExcerpt() {
        textRequest?.set()
        textRequest = nil
    }

    /// 向目录要这张卡片的尺寸（RAW、取自缓存的视频封面）；已经拿到或不需要时什么也不做。
    func askSize() {
        guard let file = sizeFile, let id = rowID, let demand else { return }
        let path = file.url.path
        let show: (Metrics) -> Void = { [weak self] value in
            guard let self, self.representedPath == path, self.rowID == id, self.sizeFile != nil else { return }
            guard value.state != .unknown || value.width != nil else { return }
            self.sizeFile = nil
            if let width = value.width, let height = value.height { self.cell.info = CardInfo(file, width: width, height: height) }
        }
        if let known = demand(id, show) { show(known) }
    }
    func cancelSubscription() {
        cancelCover?()
        cancelCover = nil
    }
    func cancelMedia() {
        request?.set()
        request = nil
        cancelSubscription()
        coverFile = nil
    }

    func loadCover(_ refill: @escaping () -> Void) {
        guard let file = coverFile, cancelCover == nil else { return }
        cancelCover = MediaLoader.shared.request(file, large:false) { [weak self] result in
            guard let self, coverFile == file else { return }
            coverFile = nil
            cell.thumbnail = result.cover
            if file.kind == .video { cell.duration = result.error == nil ? result.badge : "无法预览" }
            if let error = result.error { cell.toolTip = error }
            if let content = result.content {
                // 原版 ApplyMediaMetadata：读封面时读到的时长、尺寸、编码写进目录，列表不必再读这个文件。
                if let metadataRow { MetadataRecorder.shared.add(metadataRow, content) }
                if let pixels = content.pixels { cell.info = CardInfo(file, width: pixels.width, height: pixels.height) }
            } else if result.error == nil, file.kind == .video {
                sizeFile = file
                askSize()
            }
            refill()
        }
    }
    private var request: CancellationFlag?
    private(set) var representedPath: String?

    override func loadView() { view = GridCellView() }

    override var isSelected: Bool {
        didSet { cell.isSelected = rangeSelected || isSelected }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelMedia()
        cell.duration = nil
        rangeSelected = false
        rowID = nil
        representedPath = nil
        starPath = nil
        cell.starAction = nil
        cell.starred = false
        cell.subtitle = nil
        cell.title = ""
        cell.info = nil
        sizeFile = nil
        metadataRow = nil
        demand = nil
        cell.toolTip = nil
        cell.cloud = false
        cell.thumbnail = nil
        cell.icon = nil
        cancelExcerpt()
        textFile = nil
        textShown = nil
        cell.excerpt = nil
    }

    func configure(file: ScannedFile, loader: ThumbnailLoader, pixelSize: Int, record: (catalog: Catalog, id: Int64)? = nil,
                   excerpts: TextExcerpts? = nil, demand: ((Int64, @escaping (Metrics) -> Void) -> Metrics?)? = nil) {
        representedPath = file.url.path
        cell.title = file.name
        cell.info = CardInfo(file)
        metadataRow = MetadataRecorder.Row(catalog: record?.catalog, id: record?.id, file: file)
        self.demand = demand
        sizeFile = nil
        cell.toolTip = file.relativePath
        cell.isSelected = rangeSelected || isSelected
        cell.cloud = file.placeholder
        cancelMedia()
        cell.duration = nil
        cell.thumbnail = nil
        cancelExcerpt()
        textFile = nil
        textShown = nil
        cell.excerpt = nil
        self.excerpts = excerpts
        // 文本和 Markdown 卡片显示文档开头；读到之前和卡片太小时显示图标。云端未下载的不读。
        let preferred = (collectionView?.collectionViewLayout as? AdaptiveGridLayout)?.preferredTile
        if !file.placeholder, Category.text.includes(file.kind), let excerpts,
           (preferred ?? AdaptiveGridLayout.minimumTile) >= AdaptiveGridLayout.minimumTile {
            cell.icon = Self.icon(for: file)
            textFile = file
            if let known = excerpts.cached(file) { showText(known) }
            return
        }
        if !file.placeholder && (file.kind == .video || file.kind == .audio) {
            cell.icon = Self.icon(for: file)
            coverFile = file
            return
        }
        guard !file.placeholder, file.kind.hasImageThumbnail, !loader.hasFailed(file, pixelSize: pixelSize) else {
            cell.icon = Self.icon(for: file)
            return
        }
        let path = file.url.path
        request = loader.request(file.url, pixelSize: pixelSize, file: file, record: record) { [weak self] image in
            guard let self, self.representedPath == path else { return }
            if let image {
                self.cell.thumbnail = image.cgImage
                // 普通图片的缩略图记着原图尺寸（方向摆正后）；RAW 的相机预览只有预览的尺寸，向目录要。
                if image.origin == .standard {
                    self.cell.info = CardInfo(file, width: Double(image.sourcePixelWidth), height: Double(image.sourcePixelHeight),
                                              animated: image.frameCount > 1)
                } else {
                    self.sizeFile = file
                    self.askSize()
                }
            } else if loader.hasFailed(file, pixelSize: pixelSize) {
                self.cell.icon = Self.icon(for: file)
            }
        }
    }

    private static let icons = NSCache<NSString, NSImage>()
    static func clearIcons() { icons.removeAllObjects() }
    static func icon(for file: ScannedFile) -> NSImage {
        let ext = file.url.pathExtension
        if let icon = icons.object(forKey: ext as NSString) { return icon }
        let icon = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        icons.countLimit = 256
        icons.setObject(icon, forKey: ext as NSString)
        return icon
    }
}

/// Finder-style tiles that fill the width exactly: the column count follows the
/// available width and the leftover space is spread into the tiles, not the gaps.
@MainActor
final class AdaptiveGridLayout: NSCollectionViewFlowLayout {
    static let minimumTile: CGFloat = 132
    var preferredTile = minimumTile
    /// 两行名字，加原版卡片名字下面的尺寸、格式和大小一行。
    static let titleHeight: CGFloat = 34 + GridCellView.infoHeight
    private var laidOutWidth: CGFloat = 0
    /// 卡片大小变了。
    var resized: (() -> Void)?

    override init() {
        super.init()
        minimumInteritemSpacing = 4
        minimumLineSpacing = 8
        sectionInset = NSEdgeInsets(top: 10, left: 14, bottom: 18, right: 14)
        itemSize = NSSize(width: Self.minimumTile, height: Self.minimumTile + Self.titleHeight)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var maxPrepareMs: Double = 0
    override func prepare() {
        let start = CACurrentMediaTime()
        defer { maxPrepareMs = max(maxPrepareMs, (CACurrentMediaTime() - start) * 1000) }
        if let width = collectionView?.enclosingScrollView?.contentView.bounds.width { updateSize(for:width) }
        super.prepare()
    }

    // FlowLayout 在 prepare 之前抓取卡片尺寸。分栏拖动时先更新尺寸，
    // 避免按上一次宽度计算可容纳的列数和整份文档的高度。
    private func updateSize(for width:CGFloat) {
        guard width > sectionInset.left + sectionInset.right + 12 else { return }
        let available = width-sectionInset.left-sectionInset.right
        let columns = max(1,Int((available+minimumInteritemSpacing)/(preferredTile+minimumInteritemSpacing)))
        let tile = floor((available-CGFloat(columns-1)*minimumInteritemSpacing)/CGFloat(columns))
        let size = NSSize(width:tile,height:tile-12+Self.titleHeight)
        laidOutWidth = width
        if itemSize != size { itemSize = size; resized?() }
    }

    override func invalidationContext(forBoundsChange newBounds:NSRect) -> NSCollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forBoundsChange:newBounds)
        if newBounds.width != laidOutWidth, let flow = context as? NSCollectionViewFlowLayoutInvalidationContext {
            updateSize(for:newBounds.width)
            flow.invalidateFlowLayoutDelegateMetrics = true
            flow.invalidateFlowLayoutAttributes = true
        }
        return context
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != laidOutWidth || super.shouldInvalidateLayout(forBoundsChange: newBounds)
    }
}

/// Draws one grid cell directly, so window snapshots capture exactly what is shown.
@MainActor
final class GridCellView: NSView {
    var grouped = false
    var directory = false
    var thumbnail: CGImage? { didSet { needsDisplay = true } }
    var icon: NSImage? { didSet { needsDisplay = true } }
    var duration: String? { didSet { needsDisplay = true } }
    var cloud = false { didSet { needsDisplay = true } }
    var subtitle: String? { didSet { needsDisplay = true } }
    var title = "" { didSet { needsDisplay = true } }
    /// 名字下面的尺寸、格式和大小（原版卡片的 CardInfo、SizeText）；滤镜条不显示。
    var info: CardInfo? { didSet { if info != oldValue { needsDisplay = true } } }
    var showsInfo = true { didSet { if showsInfo != oldValue { needsDisplay = true } } }
    /// 文本卡片读到的文档开头（原版 TextExcerpt，按卡片大小截短之前）；为 nil 或截短后没有字时显示图标。
    var excerpt: String? { didSet { if excerpt != oldValue { needsDisplay = true } } }
    var isSelected = false { didSet { needsDisplay = true; updateStar() } }
    var starAction: (() -> Void)? { didSet { updateStar() } }
    var starred = false { didSet { updateStar() } }
    private var hover = false
    private var tracking: NSTrackingArea?
    private(set) lazy var star: NSButton = {
        let button = NSButton(title: "", target: self, action: #selector(toggleStar))
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.wantsLayer = true
        button.layer?.cornerRadius = 12
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.60).cgColor
        button.isHidden = true
        addSubview(button)
        return button
    }()

    override func layout() {
        super.layout()
        star.frame = NSRect(x: imageArea.maxX - 29, y: imageArea.minY + 5, width: 24, height: 24)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // inVisibleRect 随可见范围自动更新；换页、分栏缩放时无需反复注册。
        if tracking == nil {
            let area = NSTrackingArea(rect:.zero,options:[.mouseEnteredAndExited,.activeInKeyWindow,.inVisibleRect],
                                      owner:self,userInfo:nil)
            addTrackingArea(area)
            tracking = area
        }
        hover = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        updateStar()
    }

    override func mouseEntered(with event: NSEvent) { hover = true; updateStar() }
    override func mouseExited(with event: NSEvent) { hover = false; updateStar() }
    @objc private func toggleStar() { starAction?() }

    private func updateStar() {
        let hidden = starAction == nil || !(hover || isSelected)
        if star.isHidden != hidden { star.isHidden = hidden }
        // 离屏复用后不保留旧按钮的提示跟踪区，鼠标仍在同一单元格时也不重复注册。
        if hidden {
            if star.toolTip != nil { star.toolTip = nil }
            return
        }
        let label = starred ? "取消收藏" : "快速收藏"
        let hint = label + "（S）"
        guard star.toolTip != hint else { return }
        star.toolTip = hint
        star.setAccessibilityLabel(label)
        star.image = NSImage(systemSymbolName: starred ? "star.fill" : "star", accessibilityDescription: label)
        star.contentTintColor = starred ? .systemYellow : .white
    }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { false }

    /// Square area the picture is fitted into.
    private var imageArea: NSRect {
        let side = bounds.width - 12
        return NSRect(x: 6, y: 6, width: side, height: side)
    }

    private var emphasized: Bool {
        guard let window, window.isKeyWindow else { return false }
        return (window.firstResponder as? NSView)?.isDescendant(of: superview?.superview ?? self) == true
    }

    private(set) var drawCount = 0

    var contentFrame: NSRect {
        let area = imageArea
        var content = area
        // Pictures and icons sit on the name, as in Finder's icon view.
        if let thumbnail {
            content = aspectFit(CGSize(width: thumbnail.width, height: thumbnail.height), in: area.insetBy(dx: 5, dy: 5)).integral
            content.origin.y = area.maxY - 5 - content.height
        } else if shownExcerpt != nil {
            content = area.insetBy(dx: 5, dy: 5)
        } else {
            let side = directory ? round(min(area.width,area.height) * 0.91) : round(min(area.width * 0.56, 80))
            content = NSRect(x: round(area.midX - side / 2), y: area.maxY - 8 - side, width: side, height: side)
        }

        if grouped { content.origin.y = round(area.midY-content.height/2) }
        return content
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCount &+= 1
        let area = imageArea
        let content = contentFrame
        if isSelected {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.08)
            }.setFill()
            NSBezierPath(roundedRect: area, xRadius: 8, yRadius: 8).fill()
        }

        if let thumbnail, let context = NSGraphicsContext.current?.cgContext {
            let rect = content
            context.saveGState()
            let clip = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
            context.addPath(clip)
            context.clip()
            // The view is flipped; flip back so the image draws upright.
            context.translateBy(x: 0, y: rect.maxY + rect.minY)
            context.scaleBy(x: 1, y: -1)
            context.interpolationQuality = .high
            context.draw(thumbnail, in: rect)
            context.restoreGState()
            NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
            let border = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 3, yRadius: 3)
            border.lineWidth = 0.5
            border.stroke()
        } else if let excerpt = shownExcerpt {
            drawExcerpt(excerpt, in: content)
        } else if let icon {
            icon.draw(in: content)
        } else {
            NSColor.quaternarySystemFill.setFill()
            NSBezierPath(roundedRect: area.insetBy(dx: area.width * 0.18, dy: area.height * 0.18), xRadius: 6, yRadius: 6).fill()
        }

        if cloud, let badge = NSImage(systemSymbolName: "icloud.and.arrow.down", accessibilityDescription: "未下载")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold).applying(.init(paletteColors: [.white]))) {
            let pill = NSRect(x: content.maxX - 26, y: content.maxY - 20, width: 22, height: 16)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
            let size = badge.size
            badge.draw(in: NSRect(x: pill.midX - size.width / 2, y: pill.midY - size.height / 2, width: size.width, height: size.height))
        }

        if let duration { drawDuration(duration, in: content) }
        let bottom = drawTitle(below: area)
        if showsInfo, let info { drawInfo(info, top: bottom + 1) }
    }

    /// 文本卡片的文字离纸面边 7 点，纸面比图片区小 5 点：离卡片图片区边 12 点，与原版 Margin 相同。
    static let textInset: CGFloat = 7

    /// 这样宽的卡片里的文字框。
    static func textBox(cardWidth: CGFloat) -> CGSize {
        let side = max(0, cardWidth - 12 - 10 - 2 * textInset)
        return CGSize(width: side, height: side)
    }

    private var excerptLayout: (source: String, width: CGFloat, lines: ExcerptLines?)?
    /// 按现在的卡片大小截短、排好的文字；没有字或卡片太小时为 nil（这时显示图标）。
    var shownExcerpt: ExcerptLines? {
        guard let excerpt else { return nil }
        if excerptLayout?.source != excerpt || excerptLayout?.width != bounds.width {
            let box = Self.textBox(cardWidth: bounds.width)
            let layout = TextCardLayout(width: Double(box.width), height: Double(box.height))
            let text = layout.display(excerpt)
            excerptLayout = (excerpt, bounds.width, text.isEmpty ? nil : ExcerptLines(text, width: box.width, maxLines: layout.lines))
        }
        return excerptLayout?.lines
    }

    /// 纸面和文字：行高固定 16 点，字在行里上下居中（原版 LineStackingStrategy=BlockLineHeight）。
    private func drawExcerpt(_ excerpt: ExcerptLines, in page: NSRect) {
        NSColor.textBackgroundColor.setFill()
        NSBezierPath(roundedRect: page, xRadius: 3, yRadius: 3).fill()
        NSColor.separatorColor.setStroke()
        let border = NSBezierPath(roundedRect: page.insetBy(dx: 0.25, dy: 0.25), xRadius: 3, yRadius: 3)
        border.lineWidth = 0.5
        border.stroke()
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let font = ExcerptLines.font, height = CGFloat(TextCardLayout.lineHeight)
        let baseline = round((height - (font.ascender - font.descender)) / 2 + font.ascender)
        let box = page.insetBy(dx: Self.textInset, dy: Self.textInset)
        NSColor.textColor.setFill()
        context.saveGState()
        context.clip(to: page)
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for (index, line) in excerpt.lines.enumerated() {
            context.textPosition = CGPoint(x: box.minX, y: box.minY + CGFloat(index) * height + baseline)
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }

    /// 最近一次画出的信息行，和左边是否被截短（验证用）。
    var drawnInfo: (line: String, truncated: Bool)? { infoLayout.map { ($0.text, $0.truncated) } }

    /// 排好的信息行。排版（字形处理）比画字贵得多：内容和宽度不变就不重排，重画时直接画排好的行。
    private struct InfoLayout {
        let info: CardInfo
        let width: CGFloat
        /// 要画的行和各自相对行首的位置；放得下时只有一行。
        let lines: [(line: CTLine, x: CGFloat)]
        let lineWidth: CGFloat
        let text: String
        let truncated: Bool
    }
    private var infoLayout: InfoLayout?
    private static let infoFont = NSFont.systemFont(ofSize: infoFontSize)

    private static func typeset(_ string: String) -> (line: CTLine, width: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: infoFont, NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes))
        return (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    /// 名字下面一行，居中。放不下时先省掉格式（名字里已有扩展名），再省掉“动图”，
    /// 仍放不下才截短左边，文件大小总是完整显示（原版 SizeText 单独一列）。
    private func layoutInfo(_ info: CardInfo) -> InfoLayout {
        let room = bounds.width - 18
        func tail(_ text: String) -> String { text.isEmpty || info.size.isEmpty ? info.size : " · " + info.size }
        for text in info.variants {
            let whole = Self.typeset(text + tail(text))
            if whole.width <= room {
                return InfoLayout(info: info, width: bounds.width, lines: [(whole.line, 0)], lineWidth: whole.width,
                                  text: text + tail(text), truncated: false)
            }
        }
        let text = info.variants.last ?? ""
        let end = Self.typeset(tail(text)), start = Self.typeset(text)
        let available = max(0, room - end.width)
        let cut = CTLineCreateTruncatedLine(start.line, Double(available), .end, Self.typeset("…").line)
        let cutWidth = cut.map { CGFloat(CTLineGetTypographicBounds($0, nil, nil, nil)) } ?? 0
        var lines: [(line: CTLine, x: CGFloat)] = cut.map { [($0, 0)] } ?? []
        lines.append((end.line, cutWidth))
        return InfoLayout(info: info, width: bounds.width, lines: lines, lineWidth: cutWidth + end.width,
                          text: text + tail(text), truncated: start.width > available)
    }

    private func drawInfo(_ info: CardInfo, top: CGFloat) {
        if infoLayout?.info != info || infoLayout?.width != bounds.width { infoLayout = layoutInfo(info) }
        guard let layout = infoLayout, let context = NSGraphicsContext.current?.cgContext else { return }
        NSColor.secondaryLabelColor.setFill()
        context.saveGState()
        // 视图是翻转的，文字矩阵再翻一次字才是正的；基线在行顶往下一个上伸高度处，与 NSString 画法相同。
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let x = round((bounds.width - layout.lineWidth) / 2)
        for (line, offset) in layout.lines {
            context.textPosition = CGPoint(x: x + offset, y: top + Self.infoFont.ascender)
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }

    static let infoFontSize: CGFloat = 10.5
    /// 信息行占的高度（含与名字之间的 1 点间隔）。
    static var infoHeight: CGFloat { ceil(infoFont.ascender - infoFont.descender + infoFont.leading) + 1 }

    /// 排好的名字：名字、副标题和宽度不变就不重新量（量字比画字贵几倍）。
    private var titleLayout: (title: String, subtitle: String?, width: CGFloat, lines: [String], widths: [CGFloat])?
    private static let titleFont = NSFont.systemFont(ofSize: 11.5)

    /// Name under the picture: one or two centred lines, the second truncated in
    /// the middle, on an accent-coloured pill when selected (as in Finder).
    /// Returns the bottom of the name block.
    private func drawTitle(below area: NSRect) -> CGFloat {
        let font = Self.titleFont
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: isSelected && emphasized ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor,
        ]
        let padding: CGFloat = 5
        let textWidth = bounds.width - 8 - 2 * padding
        if titleLayout?.title != title || titleLayout?.subtitle != subtitle || titleLayout?.width != bounds.width {
            let ns = title as NSString
            var lines: [String] = [title]
            if let subtitle { lines.append(subtitle) }
            else if ns.size(withAttributes: attributes).width > textWidth, let split = Self.split(title, font: font, width: textWidth) {
                lines = [ns.substring(to: split), ns.substring(from: split)]
            }
            titleLayout = (title, subtitle, bounds.width, lines,
                           lines.map { min(textWidth, ceil(($0 as NSString).size(withAttributes: attributes).width)) })
        }
        let lines = titleLayout?.lines ?? [], widths = titleLayout?.widths ?? []
        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 1
        let width = (widths.max() ?? 0) + 2 * padding
        let box = NSRect(x: round((bounds.width - width) / 2), y: area.maxY + 3,
                         width: width, height: CGFloat(lines.count) * lineHeight + 2)
        if isSelected {
            (emphasized ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor).setFill()
            NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        }
        for (i, line) in lines.enumerated() {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = subtitle != nil || i == lines.count - 1 ? .byTruncatingMiddle : .byClipping
            var lineAttributes = attributes
            lineAttributes[.paragraphStyle] = paragraph
            (line as NSString).draw(in: NSRect(x: box.minX + padding, y: box.minY + 1 + CGFloat(i) * lineHeight,
                                              width: box.width - 2 * padding, height: lineHeight),
                                    withAttributes: lineAttributes)
        }
        return box.maxY
    }

    /// Where the first of two lines ends when a long name is wrapped: as many
    /// characters as fit, preferring a break after a space, dot, dash or underscore.
    private static func split(_ title: String, font: NSFont, width: CGFloat) -> Int? {
        let ns = title as NSString
        var fit = 0
        var low = 1, high = ns.length
        while low <= high {
            let mid = (low + high) / 2
            let w = ns.substring(to: mid).size(withAttributes: [.font: font]).width
            if w <= width { fit = mid; low = mid + 1 } else { high = mid - 1 }
        }
        guard fit > 0, fit < ns.length else { return nil }
        // Prefer a space, then a dash or underscore, in the second half of the line.
        for breakers in [CharacterSet(charactersIn: " "), CharacterSet(charactersIn: "-_")] {
            var i = fit
            while i > fit / 2 {
                if let scalar = Unicode.Scalar(ns.character(at: i - 1)), breakers.contains(scalar) { return i }
                i -= 1
            }
        }
        return fit
    }
}

func aspectFit(_ size: CGSize, in rect: CGRect) -> CGRect {
    guard size.width > 0, size.height > 0 else { return .zero }
    let scale = min(rect.width / size.width, rect.height / size.height)
    let fitted = CGSize(width: size.width * scale, height: size.height * scale)
    return CGRect(x: rect.midX - fitted.width / 2, y: rect.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
}

/// 卡片名字下面的一行（原版 VirtualResults.CardInfo、SizeText）：尺寸、格式和“动图”，再接文件大小。
/// 尺寸写法与列表“尺寸”列相同。
struct CardInfo: Equatable {
    var pixels: String?
    var format: String
    var animated: Bool
    var size: String

    init(_ file: ScannedFile, width: Double? = nil, height: Double? = nil, animated: Bool = false) {
        pixels = width.flatMap { w in height.flatMap { h in w > 0 && h > 0 ? "\(Int(w)) × \(Int(h))" : nil } }
        format = file.url.pathExtension.uppercased()
        self.animated = animated
        size = file.byteSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
    }

    /// 原版 CardInfo 的写法：“宽 × 高  格式 · 动图”。
    var text: String { describe(format: true, animated: animated) }

    /// 由长到短的写法。有尺寸时才省格式，否则这一行只剩大小。
    var variants: [String] {
        var list = [text]
        if pixels != nil, !format.isEmpty { list.append(describe(format: false, animated: animated)) }
        if pixels != nil, animated { list.append(describe(format: false, animated: false)) }
        return list
    }

    private func describe(format showFormat: Bool, animated showAnimated: Bool) -> String {
        var text = [pixels, showFormat && !format.isEmpty ? format : nil].compactMap { $0 }.joined(separator: "  ")
        if showAnimated { text += text.isEmpty ? "动图" : " · 动图" }
        return text
    }
}
