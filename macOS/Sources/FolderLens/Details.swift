import AppKit
import FolderLensCore

@MainActor
final class FileTable: NSTableView {
    weak var owner: GridViewController?
    // 窗格变窄并出现水平滚动条时，AppKit 可能要求重绘到列表开头。
    // 只让系统为可见行及边缘预绘区绘制原有底色。
    override func drawBackground(inClipRect clipRect: NSRect) {
        let visible = visibleRect.insetBy(dx:0,dy:-rowHeight*2)
        let area = clipRect.intersection(visible)
        if !area.isEmpty { super.drawBackground(inClipRect:area) }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard let owner, let file = owner.folderRows.file(index) else { return nil }
        return owner.fileMenu(at:file)
    }
    override func keyDown(with event: NSEvent) {
        if owner?.activate(event) != true { super.keyDown(with: event) }
    }
    override func selectAll(_ sender: Any?) { owner?.selectAllFiles() }

    // 原版拖入：拖到列表即拷贝或移动到当前文件夹。不显示插入位置。
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { owner?.dropUpdated(sender) ?? [] }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { owner?.dropUpdated(sender) ?? [] }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { owner?.dropEnded() }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { owner?.performDrop(sender) ?? false }
    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { owner?.dropEnded() }
    override func draggingEnded(_ sender: any NSDraggingInfo) { owner?.dropEnded() }

    override func scrollToBeginningOfDocument(_ sender: Any?) { owner?.jump(to: 0) }
    override func scrollToEndOfDocument(_ sender: Any?) { owner?.jumpToEnd() }
    override func moveToBeginningOfDocument(_ sender: Any?) { scrollToBeginningOfDocument(sender) }
    override func moveToEndOfDocument(_ sender: Any?) { scrollToEndOfDocument(sender) }
}

@MainActor
final class DetailCell: NSTableCellView {
    var rowID: Int64?
    private(set) var loaded = false
    private static let bytes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()
    private static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    init(field: Catalog.Sort) {
        self.field = field
        super.init(frame: .zero)
    }

    private let field: Catalog.Sort

    /// 原版详情列：名称、相对路径、格式、尺寸、大小、占用空间、修改时间、时长。
    static let columns: [(field: Catalog.Sort, title: String, width: CGFloat)] = [
        (.name, "名称", 206), (.path, "所在目录", 157), (.format, "格式", 74), (.pixels, "尺寸", 110),
        (.size, "大小", 96), (.allocated, "占用空间", 96), (.modified, "修改日期", 151), (.duration, "时长", 80),
    ]

    private func prepareContent() {
        guard textField == nil else { return }
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        label.font = [.size, .allocated, .modified, .pixels, .duration].contains(field)
            ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular) : .systemFont(ofSize: 13)
        if [.size, .allocated, .pixels, .duration].contains(field) { label.alignment = .right }
        if field == .name {
            let icon = NSImageView()
            addSubview(icon)
            imageView = icon
        }
        addSubview(label)
        textField = label
        needsLayout = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        imageView?.frame = NSRect(x: 1, y: floor(bounds.midY - 9), width: 18, height: 18)
        let x: CGFloat = imageView == nil ? 2 : 25
        textField?.frame = NSRect(x: x, y: floor(bounds.midY - 8), width: max(0, bounds.width - x - 2), height: 17)
    }

    func reset(_ id: Int64) {
        rowID = id
        loaded = false
        textField?.stringValue = ""
        imageView?.image = nil
        toolTip = nil
    }

    func showDirectory(_ url: URL) {
        prepareContent()
        rowID = nil
        loaded = true
        imageView?.image = DirectoryItem.icon
        textField?.stringValue = field == .name ? url.lastPathComponent : (field == .format ? "目录" : "")
        toolTip = field == .name ? url.path : nil
    }

    func show(_ file: ScannedFile, field: Catalog.Sort) {
        prepareContent()
        let value: String
        switch field {
        case .name:
            imageView?.image = GridItem.icon(for: file)
            value = file.name + (file.placeholder ? "（在线）" : "")
        case .path: value = file.relativePath.hasPrefix("/") ? file.url.path : file.relativeDirectory.isEmpty ? "当前目录" : file.relativeDirectory
        case .format: value = file.url.pathExtension.isEmpty ? "无扩展名" : file.url.pathExtension.uppercased()
        case .size: value = file.byteSize.map(Self.bytes.string(fromByteCount:)) ?? "未知"
        case .allocated: value = file.allocatedSize.map(Self.bytes.string(fromByteCount:)) ?? "未知"
        case .modified: value = file.modified.map(Self.date.string(from:)) ?? "未知"
        case .width, .height, .pixels, .duration: value = Self.measured(file, field: field) ? "…" : ""
        }
        textField?.stringValue = value
        toolTip = value.isEmpty || value == "…" ? nil : value
        loaded = true
    }

    /// 这一列对此文件有意义：尺寸用于图片和视频，时长用于视频和音频。
    static func measured(_ file: ScannedFile, field: Catalog.Sort) -> Bool {
        switch field {
        case .width, .height, .pixels: file.kind.hasImageThumbnail || file.kind == .video
        case .duration: file.kind == .video || file.kind == .audio
        default: false
        }
    }

    func show(_ metrics: Metrics, field: Catalog.Sort) {
        prepareContent()
        let value: String
        switch metrics.state {
        case .cloud: value = "未下载"
        case .unknown: value = "未知"
        case .ready:
            if field == .duration {
                value = metrics.milliseconds.map { MediaInfo.clock(($0 / 1000).rounded()) } ?? "未知"
            } else if let w = metrics.width, let h = metrics.height {
                value = "\(Int(w)) × \(Int(h))"
            } else { value = "未知" }
        }
        textField?.stringValue = value
        toolTip = value
    }
}

extension GridViewController: NSTableViewDataSource, NSTableViewDelegate {
    func setupDetails() {
        table.owner = self
        table.target = self
        table.doubleAction = #selector(openRow)
        table.floatsGroupRows = false
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        let menu = NSMenu()
        for (field, title, width) in DetailCell.columns {
            let column = NSTableColumn(identifier: .init(field.rawValue))
            column.title = title
            column.minWidth = field == .name ? 110 : 62
            column.width = width
            column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: true)
            if [.size, .allocated, .pixels, .duration].contains(field) { column.headerCell.alignment = .right }
            table.addTableColumn(column)
            if field != .name {
                let item = menu.addItem(withTitle: column.title, action: #selector(toggleColumn), keyEquivalent: "")
                item.representedObject = column
                item.state = .on
                item.target = self
            }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "恢复默认列", action: #selector(resetColumns), keyEquivalent: "").target = self
        table.headerView?.menu = menu
        table.headerView?.toolTip = "单击列标题排序；右键选择显示的列；拖动列边界调整宽度"
        table.delegate = self
        table.dataSource = self
        syncSort()
        applyColumns()
    }

    /// 原版 DetailColumnDefaults：名称、所在文件夹、格式、大小和修改日期总是显示；尺寸只在图片、视频和
    /// 图片 + 视频中显示，时长只在音频、视频和图片 + 视频中显示，占用空间默认隐藏。
    static func defaultColumn(_ field: Catalog.Sort, _ category: FolderLensCore.Category) -> Bool {
        switch field {
        case .name, .path, .format, .size, .modified: true
        case .pixels: [.images, .videos, .media].contains(category)
        case .duration: [.audio, .videos, .media].contains(category)
        default: false
        }
    }

    /// 按当前分类显示列：该分类选过的列优先，否则用默认列。不适用于当前分类的字段不能点标题排序（原版 BrowserSortOptions）。
    func applyColumns() {
        let category = browser.query.category
        let chosen = columnChoices[category.rawValue]
        var changed = false
        for column in table.tableColumns {
            guard let field = Catalog.Sort(rawValue: column.identifier.rawValue) else { continue }
            let shown = field == .name || (chosen.map { $0.contains(field.rawValue) } ?? Self.defaultColumn(field, category))
            if column.isHidden == shown {
                column.isHidden = !shown
                changed = true
            }
            let sortable = field.applies(to: category)
            if (column.sortDescriptorPrototype != nil) != sortable {
                column.sortDescriptorPrototype = sortable ? NSSortDescriptor(key: field.rawValue, ascending: true) : nil
            }
        }
        for item in table.headerView?.menu?.items ?? [] {
            if let column = item.representedObject as? NSTableColumn { item.state = column.isHidden ? .off : .on }
        }
        if changed { fitNameColumn() }
    }

    /// 名称列占满其余可见列之外的宽度（不小于最小宽度），与访达列表一样随窗口伸缩。
    /// 恢复列宽、换分类改变可见列、切到详情时重排，右侧的列不会被挤出可见范围；
    /// 之后窗口和检查器宽度变化由表格只调整名称列。
    func fitNameColumn() {
        guard let clip = table.enclosingScrollView?.contentView, clip.bounds.width > 0,
              let name = table.tableColumns.first(where: { $0.identifier.rawValue == Catalog.Sort.name.rawValue })
        else { return }
        let spacing = table.intercellSpacing.width
        let others = table.tableColumns.filter { !$0.isHidden && $0 !== name }.reduce(CGFloat(0)) { $0 + $1.width + spacing }
        let width = max(name.minWidth, (clip.bounds.width - others - spacing).rounded(.down))
        if abs(name.width - width) >= 0.5 { name.width = width }
    }

    @objc func resetColumns() {
        columnChoices[browser.query.category.rawValue] = nil
        applyColumns()
        columnsChanged()
    }

    func restoreColumns(widths: [String: Double]?, choices: [String: [String]]?) {
        restoringColumns = true
        defer { restoringColumns = false }
        if let choices { columnChoices = choices }
        for column in table.tableColumns where column.identifier.rawValue != Catalog.Sort.name.rawValue {
            guard let width = widths?[column.identifier.rawValue], width.isFinite else { continue }
            column.width = max(column.minWidth, min(CGFloat(width), 2400))
        }
        applyColumns()
        fitNameColumn()
    }

    /// 记住拖动调整过的列宽；名称列占满剩余宽度，不记。
    var columnWidths: [String: Double] {
        Dictionary(uniqueKeysWithValues: table.tableColumns.filter { $0.identifier.rawValue != Catalog.Sort.name.rawValue }
            .map { ($0.identifier.rawValue, Double($0.width)) })
    }

    private func columnsChanged() {
        guard !restoringColumns else { return }
        columnSave?.cancel()
        columnSave = nil
        onColumnsChanged?(columnWidths, columnChoices)
    }

    /// 拖动列边界时连续触发，停下半秒后保存一次。
    func tableViewColumnDidResize(_ notification: Notification) {
        // 只记住拖动列边界的结果；窗口大小变化引起的自动调整不保存。
        guard !restoringColumns, details, onColumnsChanged != nil, (table.headerView?.resizedColumn ?? -1) >= 0 else { return }
        columnSave?.cancel()
        columnSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            columnsChanged()
        }
    }

    @objc private func openRow() {
        guard Self.plainClick(NSApp.currentEvent?.modifierFlags ?? []) else { return }
        openTableItem(table.clickedRow)
    }

    func openTableItem(_ row: Int) {
        if let url = directories[row] {
            if browser.selectedChild == url { browser.open(url) }
        } else if let file = folderRows.file(row) { openImage?(file) }
    }

    @objc func toggleColumn(_ item: NSMenuItem) {
        guard let column = item.representedObject as? NSTableColumn,
              column.identifier.rawValue != Catalog.Sort.name.rawValue else { return }
        column.isHidden.toggle()
        item.state = column.isHidden ? .off : .on
        fitNameColumn()
        columnChoices[browser.query.category.rawValue] = table.tableColumns.filter { !$0.isHidden }.map(\.identifier.rawValue)
        columnsChanged()
    }

    func syncSort() {
        let q = browser.query
        let first = table.sortDescriptors.first
        if first?.key != q.sort.rawValue || first?.ascending != q.ascending {
            table.sortDescriptors = [NSSortDescriptor(key: q.sort.rawValue, ascending: q.ascending)]
        }
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let field = Catalog.Sort(rawValue: first.key ?? "") else { return }
        if field != browser.query.sort || first.ascending != browser.query.ascending {
            onSort?(field, first.ascending)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { details && !awaitingReplacement ? browser.results.count + folderRows.leading + folderRows.groups.count - folderRows.hidden.count : 0 }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { row >= folderRows.leading && folderRows.file(row) == nil }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { directories[row] != nil || folderRows.file(row) != nil }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row input: Int) -> NSView? {
        if let directory = directories[input], let key = column?.identifier, let field = Catalog.Sort(rawValue:key.rawValue) {
            let cell = tableView.makeView(withIdentifier:key,owner:nil) as? DetailCell ?? DetailCell(field:field)
            cell.identifier = key
            cell.showDirectory(directory)
            return cell
        }
        guard let row = folderRows.file(input) else {
            let header = NSButton()
            configure(header,section:folderRows.section(input))
            return header
        }
        guard let key = column?.identifier, let field = Catalog.Sort(rawValue: key.rawValue),
              let id = browser.results.id(at: row) else { return nil }
        let cell = tableView.makeView(withIdentifier: key, owner: nil) as? DetailCell ?? DetailCell(field: field)
        cell.identifier = key
        populate(cell,field:field,row:row,id:id)
        return cell
    }

    private func populate(_ cell: DetailCell, field: Catalog.Sort, row: Int, id: Int64) {
        cell.reset(id)
        fetch(row, id: id) { [weak self, weak cell] file in
            guard let self, let cell, cell.rowID == id else { return }
            cell.show(file, field: field)
            guard DetailCell.measured(file, field: field), let catalog = browser.catalog else { return }
            if let known = metrics.request(id, catalog: catalog, revision: browser.resultsRevision, visible: { [weak self] in
                self?.visibleDetailIDs() ?? []
            }, then: { [weak cell] value in
                if cell?.rowID == id { cell?.show(value, field: field) }
            }) { cell.show(known, field: field) }
        }
    }

    /// 只为当前可见的行读取尺寸和时长，快速滚动时不为划过的行排队读取。
    func visibleDetailIDs() -> Set<Int64> {
        guard details else { return [] }
        let range = table.rows(in: table.visibleRect)
        var ids = Set<Int64>()
        for input in range.location..<(range.location + range.length) {
            if let row = folderRows.file(input), let id = browser.results.id(at: row) { ids.insert(id) }
        }
        return ids
    }

    // 同一目录内行数不变的重排不需要重建整个 NSTableView。先定位，再核对
    // AppKit 留存的行（含预备行）。新建的行已经按新快照填充，不重复请求。
    func refreshRealizedDetails() {
        table.enumerateAvailableRowViews { [self] view,row in
            guard row >= 0, let id = browser.results.id(at:row) else { return }
            for column in table.tableColumns.indices {
                guard let cell = view.view(atColumn:column) as? DetailCell, cell.rowID != id,
                      let key = cell.identifier, let field = Catalog.Sort(rawValue:key.rawValue) else { continue }
                populate(cell,field:field,row:row,id:id)
            }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard details, !awaitingReplacement else { return }
        let indexes = folderRows.convert(table.selectedRowIndexes,toTable:false,results:browser.results)
        let added = indexes.subtracting(selected)
        let focus: Int?
        if let file = folderRows.file(table.clickedRow), added.contains(file) {
            focus = file
        } else if let first = added.first, let previous = selected.first, first < previous {
            focus = first
        } else {
            focus = added.last
        }
        let child = table.numberOfSelectedRows == 1 ? directories[table.selectedRow] : nil
        updateSelection(indexes,focus:focus,directory:child)
    }
}

/// 详情视图的尺寸和时长：先读目录里已有的值，没有的再在后台逐批读取文件头并写回目录。
/// 每批只处理仍然可见的行；结果按目录和结果版本缓存。
@MainActor
final class DetailMetrics {
    private var cache: [Int64: Metrics] = [:]
    private var waiting: [Int64: [(Metrics) -> Void]] = [:]
    private var running = Set<Int64>()
    private weak var catalog: Catalog?
    private var revision: UInt64 = 0
    private var scheduled = false
    private var visible: () -> Set<Int64> = { [] }
    private var generation: UInt64 = 0
    private var stop = CancellationFlag()
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "FolderLens.DetailMetrics"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()

    func reset() {
        generation &+= 1
        stop.set()
        stop = CancellationFlag()
        queue.cancelAllOperations()
        cache.removeAll()
        waiting.removeAll()
        running.removeAll()
        catalog = nil
    }

    func request(_ id: Int64, catalog: Catalog, revision: UInt64, visible: @escaping () -> Set<Int64>,
                 then done: @escaping (Metrics) -> Void) -> Metrics? {
        if catalog !== self.catalog { reset(); self.catalog = catalog }
        if revision != self.revision { cache.removeAll(); self.revision = revision }
        if let value = cache[id] { return value }
        self.visible = visible
        waiting[id, default: []].append(done)
        if !scheduled {
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.flush() }
        }
        return nil
    }

    private func flush() {
        scheduled = false
        guard let catalog else { return }
        let shown = visible()
        // 已划出可见范围的请求作废，重新显示时会再次请求。
        for id in waiting.keys where !shown.contains(id) && !running.contains(id) { waiting[id] = nil }
        let ids = waiting.keys.filter { !running.contains($0) }.sorted()
        guard !ids.isEmpty else { return }
        running.formUnion(ids)
        let generation = generation
        let flag = stop
        queue.addOperation { [weak self] in
            let cancelled: @Sendable () -> Bool = { flag.isSet }
            // 先读目录中已有的值，再分小批读取文件，读完一批就显示一批。
            let known = (try? catalog.metrics(ids, probe: false, cancelled: cancelled)) ?? [:]
            Task { @MainActor [weak self] in self?.deliver(known, generation) }
            let rest = ids.filter { known[$0] == nil }
            for start in stride(from: 0, to: rest.count, by: 8) {
                if flag.isSet { break }
                let chunk = Array(rest[start..<min(start + 8, rest.count)])
                let values = (try? catalog.metrics(chunk, probe: true, cancelled: cancelled)) ?? [:]
                if flag.isSet { break }
                var filled = values
                for id in chunk where filled[id] == nil { filled[id] = Metrics(state: .unknown) }
                Task { @MainActor [weak self] in self?.deliver(filled, generation) }
            }
        }
    }

    private func deliver(_ values: [Int64: Metrics], _ generation: UInt64) {
        guard generation == self.generation else { return }
        for (id, value) in values {
            cache[id] = value
            running.remove(id)
            for done in waiting.removeValue(forKey: id) ?? [] { done(value) }
        }
        if !waiting.isEmpty && !scheduled {
            scheduled = true
            DispatchQueue.main.async { [weak self] in self?.flush() }
        }
    }
}
