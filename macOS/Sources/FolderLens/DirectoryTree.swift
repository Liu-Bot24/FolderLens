import AppKit
import FolderLensCore

let permissionHint = "请检查文件夹权限，或前往「系统设置 › 隐私与安全性 › 文件与文件夹」允许访问。"

/// 使用 NSOutlineView 的公开复用入口。每个展开按钮只关联当前行，
/// 不保留目录节点、文件 URL 或上一次展开时的回调。
@MainActor
private final class TreeDisclosure: NSButton {}

@MainActor
private final class DirectoryOutline: NSOutlineView {
    let liveButtons = NSHashTable<TreeDisclosure>.weakObjects()

    override func makeView(withIdentifier id: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        let reused = super.makeView(withIdentifier:id,owner:owner)
        guard id == NSOutlineView.disclosureButtonIdentifier || id == NSOutlineView.showHideButtonIdentifier else {
            return reused
        }
        if let button = reused as? TreeDisclosure { return button }
        let button = TreeDisclosure(frame:NSRect(x:0,y:0,width:16,height:16))
        button.identifier = id
        button.isBordered = false
        button.setButtonType(.onOff)
        button.title = ""
        button.imagePosition = .imageOnly
        button.image = NSImage(systemSymbolName:"chevron.forward",accessibilityDescription:"展开")
        button.alternateImage = NSImage(systemSymbolName:"chevron.down",accessibilityDescription:"折叠")
        button.symbolConfiguration = .init(pointSize:10,weight:.semibold)
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = #selector(toggleBranch)
        liveButtons.add(button)
        return button
    }

    @objc private func toggleBranch(_ sender: NSButton) {
        let index = row(for:sender)
        guard index >= 0, let item = item(atRow:index) else { return }
        if isItemExpanded(item) { collapseItem(item) }
        else { expandItem(item) }
    }
}

@MainActor
final class DirectoryTree: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    @MainActor private final class Node {
        let name: String
        let url: URL?
        var action: (() -> Void)?
        var symbol = "folder"
        let relative: String?
        var children: [Node]?
        var issue: String?
        var loading = false
        var refreshPending = false
        var wantsExpansion = false
        init(_ name: String, _ url: URL? = nil, relative: String? = nil, children: [Node]? = nil) {
            self.relative = relative
            self.name = name
            self.url = url
            self.children = children
        }
    }

    private let locations = Node("常用位置", children: [])
    private let volumes = Node("挂载卷", children: [])
    private var volumeEvents: VolumeEvents?
    var volumePaths: Set<String> {
        Set((volumes.children ?? []).compactMap { node in
            outline.row(forItem:node) >= 0 ? node.url?.path : nil
        })
    }
    private let current = Node("当前目录", children: [])
    private let favorites = Node("收藏夹", children: [])
    private let views = Node("保存的视图", children: [])
    private var groups: [Node] { [locations, favorites, views, volumes, current] }

    private var presentedLibrary: (groups:[FolderLensCore.LibraryItem],views:[FolderLensCore.LibraryItem],resolved:Bool)?
    func libraryChanged(_ ui: LibraryController) {
        if let old = presentedLibrary, old.groups == ui.items.groups, old.views == ui.items.views,
           old.resolved == ui.items.unresolved.isEmpty { return }
        presentedLibrary = (ui.items.groups,ui.items.views,ui.items.unresolved.isEmpty)
        func row(_ name: String, _ symbol: String, _ action: @escaping () -> Void) -> Node {
            let node = Node(name, children: [])
            node.action = action
            node.symbol = symbol
            return node
        }
        favorites.children = ui.items.groups.map { item in
            row(item.name, "star") { [weak self] in self?.browser.openCollection(item.id) }
        } + [row("新建收藏夹…", "plus") { [weak ui] in ui?.newGroup() }]
        if !ui.items.unresolved.isEmpty {
            favorites.children?.append(row("未恢复的收藏", "exclamationmark.triangle") { [weak ui] in ui?.manage() })
        }
        views.children = ui.items.views.map { item in
            row(item.name, "rectangle.stack") { [weak ui] in ui?.openView(item.id) }
        } + [row("保存当前视图…", "plus") { [weak ui] in ui?.newView() }]
        reloading = true
        defer { reloading = false }
        for group in [favorites, views] {
            outline.reloadItem(group, reloadChildren: true)
            outline.expandItem(group)
        }
    }
    private let outline = DirectoryOutline()
    var disclosureCount: Int { outline.liveButtons.allObjects.count }

    func verifyDisclosure() -> Bool {
        guard browser.verification, let root = current.children?.first, outline.isItemExpanded(root) else { return false }
        func click() -> Bool {
            let row = outline.row(forItem:root)
            guard row >= 0, let view = outline.rowView(atRow:row,makeIfNecessary:true),
                  let control = view.subviews.compactMap({ $0 as? TreeDisclosure }).first else { return false }
            control.performClick(nil)
            return true
        }
        return click() && !outline.isItemExpanded(root) && click() && outline.isItemExpanded(root)
    }
    private let queue = DispatchQueue(label: "FolderLens.Tree", qos: .userInitiated)
    private let browser: BrowserController
    private var reloading = false
    private var cancellation = CancellationFlag()

    init(browser: BrowserController) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        locations.children = [
            ("个人文件夹", "", "house"), ("桌面", "Desktop", "menubar.dock.rectangle"), ("文稿", "Documents", "doc"),
            ("下载", "Downloads", "arrow.down.circle"), ("图片", "Pictures", "photo"),
            ("音乐", "Music", "music.note"), ("影片", "Movies", "film"),
        ].map {
            let node = Node($0.0, $0.1.isEmpty ? home : home.appendingPathComponent($0.1, isDirectory: true))
            node.symbol = $0.2
            return node
        }
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.registerForDraggedTypes([.fileURL])
        outline.draggingDestinationFeedbackStyle = .sourceList
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = outline
        view = scroll
        outline.reloadData()
        for group in groups { outline.expandItem(group) }
        reloadRoot()
        browser.onFilesReset { [weak self] in self?.reloadRoot() }
        browser.directoriesUpdated = { [weak self] summary in
            guard let self, let root = current.children?.first else { return }
            @MainActor func refresh(_ node: Node) {
                if summary.fullRecheck || summary.changedParents.contains(node.relative ?? "") {
                    if node.loading { node.refreshPending = true }
                    else if node.children != nil { self.load(node, refresh: true) }
                }
                for child in node.children ?? [] { refresh(child) }
            }
            if summary.fullRecheck || !summary.changedParents.isEmpty { refresh(root) }
        }
        // Reordering or filtering an already finished scan does not change
        // directory permission badges. Avoid rebuilding the sidebar then.
        var previousState = browser.scanState
        browser.onScanStateChanged { [weak self] in
            guard let self, previousState != self.browser.scanState else { return }
            previousState = self.browser.scanState
            guard !self.browser.isScanning else { return }
            self.outline.enumerateAvailableRowViews { [self] view,index in
                guard let node = outline.item(atRow:index) as? Node, node.relative != nil,
                      let cell = view.view(atColumn:0) as? SidebarCell else { return }
                configure(cell,node)
            }
        }
        let base = browser.verification ? browser.dataDir?.path : nil
        volumeEvents = VolumeEvents(base:base) { [weak self] mounts,lost,added in
            guard let self else { return }
            updateVolumes(mounts,lost:lost)
            browser.volumesChanged(mounts,lost:lost,added:added)
        }
    }

    private func updateVolumes(_ mounts:[String:VolumeEvents.Mount],lost:Set<String>) {
        let previous = volumes.children ?? []
        let old = Dictionary(uniqueKeysWithValues:previous.compactMap { node in
            node.url.map { ($0.path,node) }
        })
        let visible = mounts.values.filter { !$0.hidden }.sorted { $0.path < $1.path }
        let nodes = visible.map { mount -> Node in
            if let node = old[mount.path], !lost.contains(mount.path) { return node }
            let url = URL(fileURLWithPath:mount.path,isDirectory:true)
            let node = Node(mount.path == "/" ? "启动磁盘" : url.lastPathComponent,url)
            node.symbol = mount.network ? "network" : mount.path == "/" ? "internaldrive" : "externaldrive"
            return node
        }
        guard !previous.elementsEqual(nodes,by:{ $0 === $1 }) else { return }
        reloading = true
        defer { reloading = false }
        let expanded = previous.isEmpty || outline.isItemExpanded(volumes)
        volumes.children = nodes
        outline.reloadItem(volumes,reloadChildren:true)
        if expanded { outline.expandItem(volumes) }
    }

    private func reloadRoot() {
        cancellation.set()
        cancellation = CancellationFlag()
        reloading = true
        defer { reloading = false }
        current.children = browser.collection != nil ? [] : browser.root.map { [Node($0.lastPathComponent, $0, relative: "")] } ?? []
        outline.deselectAll(nil)
        if browser.disconnected {
            current.children?.first?.issue = "卷不可用"
            current.children?.first?.children = []
        }
        outline.reloadItem(current,reloadChildren:true)
        outline.expandItem(current)
        if browser.disconnected { return }
        if let root = current.children?.first {
            root.wantsExpansion = true
            outline.expandItem(root)
            load(root)
        }
    }

    private func load(_ node: Node, refresh: Bool = false) {
        guard let url = node.url, refresh || node.children == nil, !node.loading,
              node.relative == nil || !browser.disconnected else { return }
        let base = browser.root, relative = node.relative
        // Verification must never probe a protected favorite or volume.
        if browser.verification && node.relative == nil { return }
        node.loading = true
        let epoch = browser.rootEpoch
        let flag = cancellation
        queue.async { [weak self, weak node] in
            let outcome = Result {
                let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
                var failure: Error?
                let folder: URL
                if let base, let relative {
                    guard let checked = try DirectoryScanner.checkedDirectory(root: base, relative: relative)
                    else { throw CocoaError(.fileReadNoSuchFile) }
                    folder = checked
                } else { folder = url.resolvingSymlinksInPath() }
                let volume = DirectoryScanner.volumeIdentifier(folder)
                guard let stream = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                    options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
                    errorHandler: { _, error in failure = error; return false }) else {
                    throw failure ?? CocoaError(.fileReadUnknown)
                }
                var children: [URL] = []
                while !flag.isSet, let entry = stream.nextObject() as? URL {
                    try autoreleasepool {
                        let v = try entry.resourceValues(forKeys: keys)
                        if v.isDirectory == true && v.isPackage != true && v.isSymbolicLink != true,
                           relative == nil || (volume != nil && DirectoryScanner.volumeIdentifier(entry) == volume) {
                            children.append(entry)
                        }
                    }
                }
                if let failure { throw failure }
                return children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            }
            DispatchQueue.main.async {
                guard let self, let node else { return }
                node.loading = false
                guard self.browser.rootEpoch == epoch else {
                    if self.outline.isItemExpanded(node) { self.load(node) }
                    return
                }
                if node.refreshPending {
                    node.refreshPending = false
                    self.load(node, refresh: true)
                    return
                }
                let selected = self.outline.item(atRow: self.outline.selectedRow) as? Node
                let expanded = (0..<self.outline.numberOfRows).compactMap { self.outline.item(atRow: $0) as? Node }
                    .filter { self.outline.isItemExpanded($0) }
                self.reloading = true
                defer { self.reloading = false }
                switch outcome {
                case .success(let urls):
                    node.issue = nil
                    let old = Dictionary(uniqueKeysWithValues: (node.children ?? []).map { ($0.name, $0) })
                    node.children = urls.map { entry in
                        let name = entry.lastPathComponent
                        let relative = node.relative.map { $0.isEmpty ? name : $0 + "/" + name }
                        return old[name] ?? Node(name, url.appendingPathComponent(name, isDirectory: true), relative: relative)
                    }
                case .failure(let error):
                    node.issue = isDenied(error) ? "无权限" : "读取失败"
                    if node.children == nil { node.children = [] }
                }
                self.outline.reloadItem(node, reloadChildren: true)
                if node.wantsExpansion && node.children?.isEmpty == false && self.outline.row(forItem: node) >= 0 {
                    self.outline.expandItem(node)
                }
                for item in expanded where self.outline.row(forItem: item) >= 0 && !self.outline.isItemExpanded(item) {
                    self.outline.expandItem(item)
                }
                if let selected {
                    let row = self.outline.row(forItem: selected)
                    if row >= 0 { self.outline.selectRowIndexes([row], byExtendingSelection: false) }
                }
            }
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? Node else { return groups.count }
        load(node)
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let node = item as? Node { return node.children![index] }
        return groups[index]
    }

    /// 原版拖到文件夹树：拷贝或移动到该文件夹。常用位置和挂载卷也可接收，与访达边栏相同。
    weak var transfer: TransferController?

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: any NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard let node = item as? Node, let url = node.url, url.isFileURL,
              let operation = transfer?.dropOperation(info, into: url, fromList: true), !operation.isEmpty else { return [] }
        outlineView.setDropItem(node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return operation
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: any NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let node = item as? Node, let url = node.url, url.isFileURL else { return false }
        return transfer?.drop(info, into: url, fromList: true) ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? Node else { return false }
        return node.children?.isEmpty != true
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? Node)?.url == nil && (item as? Node)?.action == nil }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? Node)?.url != nil || (item as? Node)?.action != nil }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if !reloading, let node = notification.userInfo?["NSObject"] as? Node { node.wantsExpansion = true }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if !reloading, let node = notification.userInfo?["NSObject"] as? Node { node.wantsExpansion = false }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !reloading, let node = outline.item(atRow: outline.selectedRow) as? Node else { return }
        if let action = node.action {
            outline.deselectAll(nil)
            action()
            return
        }
        guard let url = node.url, url != browser.root else { return }
        browser.open(url)
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        if node.url == nil && node.action == nil {
            let cell = outlineView.makeView(withIdentifier: SidebarHeaderCell.identifier, owner: nil) as? SidebarHeaderCell ?? SidebarHeaderCell()
            cell.textField?.stringValue = node.name
            return cell
        }
        let cell = outlineView.makeView(withIdentifier: SidebarCell.identifier, owner: nil) as? SidebarCell ?? SidebarCell()
        configure(cell,node)
        return cell
    }

    private func configure(_ cell: SidebarCell,_ node: Node) {
        var issue = node.issue
        if let path = node.relative, case .finished(let summary) = browser.scanState {
            if summary.denied.contains(path) { issue = "无权限" }
            if summary.errors.contains(path) { issue = "读取失败" }
        }
        cell.configure(name: node.name, symbol: node.symbol, issue: issue)
        cell.toolTip = issue == "无权限" ? permissionHint : node.url?.path
    }

    var selectedURL: URL? { (outline.item(atRow: outline.selectedRow) as? Node)?.url }

    func selectFolder(_ url: URL) -> Bool {
        guard let row = (0..<outline.numberOfRows).first(where: {
            (outline.item(atRow: $0) as? Node)?.url == url
        }) else { return false }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        return true
    }

    var visibleLabels: [String] {
        (0..<outline.numberOfRows).compactMap {
            (outline.view(atColumn: 0, row: $0, makeIfNecessary: false) as? NSTableCellView)?.textField?.stringValue
        }
    }
}

/// Sidebar row: SF Symbol plus name, as in Finder. A folder that could not be
/// read shows a warning symbol and says why after its name.
@MainActor
final class SidebarCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("SidebarCell")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let image = NSImageView()
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.cell?.truncatesLastVisibleLine = true
        for view in [image, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        image.symbolConfiguration = .init(scale: .medium)
        imageView = image
        textField = label
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(name: String, symbol: String, issue: String?) {
        if let issue {
            imageView?.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: issue)
            imageView?.contentTintColor = .systemOrange
            let text = NSMutableAttributedString(string: name)
            text.append(NSAttributedString(string: " · " + issue, attributes: [
                .foregroundColor: NSColor.systemOrange, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]))
            textField?.attributedStringValue = text
        } else {
            imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            imageView?.contentTintColor = nil
            textField?.stringValue = name
        }
    }
}

@MainActor
final class SidebarHeaderCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("SidebarHeaderCell")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        let label = NSTextField(labelWithString: "")
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}
