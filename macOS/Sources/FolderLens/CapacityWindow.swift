import AppKit
import FolderLensCore

/// 原版“目录容量”窗口：独立统计当前文件夹及子文件夹的文件大小，按层级排名，
/// 可双击进入子目录、返回上一级，或在主窗口只浏览选中的目录。
@MainActor
final class CapacityWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let root: URL
    private let skip: Set<String>
    private let browse: (String, Bool) -> String?
    private(set) var report: CapacityReport?
    private(set) var directory = ""
    private var selections: [String: String] = [:]
    private var flag = CancellationFlag()
    private var generation = 0
    private var finished = -1
    private var renderTicket = 0
    private(set) var items: [CapacityItem] = []
    private(set) var bars: [CapacityItem] = []
    private(set) var rendering = false

    let depth = NSPopUpButton(frame: .zero, pullsDown: false)
    let up = NSButton(title: "上一级", target: nil, action: nil)
    let refresh = NSButton(title: "刷新统计", target: nil, action: nil)
    let open = NSButton(title: "在主窗口浏览", target: nil, action: nil)
    let spinner = NSProgressIndicator()
    let size = NSTextField(labelWithString: "—")
    let count = NSTextField(labelWithString: "—")
    let location = NSTextField(labelWithString: "根目录")
    let heading = NSTextField(labelWithString: "目录排名")
    let note = NSTextField(wrappingLabelWithString: "")
    let status = NSTextField(wrappingLabelWithString: "")
    let table = NSTableView()
    private let chart = NSStackView()

    init(root: URL, skip: Set<String>, browse: @escaping (String, Bool) -> String?) {
        self.root = root
        self.skip = skip
        self.browse = browse
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "目录容量"
        window.subtitle = root.path
        window.minSize = NSSize(width: 760, height: 520)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        window.center()
        restart()
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func depthLabel(_ level: Int) -> String {
        switch level {
        case 1: "一级子文件夹"
        case 2: "二级子文件夹"
        case 3: "三级子文件夹"
        default: "\(level) 级子文件夹"
        }
    }

    private static let bytes: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private func metric(_ title: String, _ value: NSTextField, _ detail: String) -> NSView {
        value.font = .systemFont(ofSize: 26, weight: .regular)
        value.lineBreakMode = .byTruncatingTail
        let caption = NSTextField(labelWithString: title)
        caption.font = .systemFont(ofSize: 12, weight: .semibold)
        let hint = NSTextField(labelWithString: detail)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [caption, value, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        let box = NSBox()
        box.boxType = .custom
        box.cornerRadius = 10
        box.borderColor = .separatorColor
        box.fillColor = .quaternarySystemFill
        box.contentViewMargins = NSSize(width: 14, height: 12)
        box.contentView = stack
        return box
    }

    private func build() {
        guard let content = window?.contentView else { return }
        for level in 1...3 { depth.addItem(withTitle: Self.depthLabel(level)) }
        depth.toolTip = "按目录层级排名；较浅分支显示该分支最深的文件夹"
        depth.target = self
        depth.action = #selector(depthChanged)
        up.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: nil)
        up.imagePosition = .imageLeading
        up.toolTip = "返回上一级目录，并恢复之前选中的目录"
        up.target = self
        up.action = #selector(goUp)
        up.isEnabled = false
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refresh.imagePosition = .imageLeading
        refresh.toolTip = "重新统计当前文件夹及其子目录"
        refresh.target = self
        refresh.action = #selector(restartScan)
        open.image = NSImage(systemSymbolName: "rectangle.grid.2x2", accessibilityDescription: nil)
        open.imagePosition = .imageLeading
        open.toolTip = "查看选中目录的文件；未选中时查看当前目录。保持主窗口原有文件夹和其他筛选。"
        open.target = self
        open.action = #selector(browseSelection)
        open.isEnabled = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let commands = NSStackView(views: [depth, up, refresh, open, spinner])
        commands.spacing = 10

        let metrics = NSStackView(views: [metric("大小", size, "文件大小合计（含子文件夹）"),
                                          metric("文件数量", count, "含当前文件夹及子文件夹中的文件")])
        metrics.distribution = .fillEqually
        metrics.spacing = 16

        location.font = .systemFont(ofSize: 15, weight: .semibold)
        location.lineBreakMode = .byTruncatingMiddle
        heading.textColor = .secondaryLabelColor
        for (id, title, width) in [("name", "文件夹", 360.0), ("size", "大小", 120.0), ("files", "文件数", 110.0), ("share", "占比", 64.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = id == "name" ? 160 : 50
            if id != "name" { column.headerCell.alignment = .right }
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 36
        table.usesAlternatingRowBackgroundColors = true
        table.style = .inset
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(enterRow)
        let tableScroll = NSScrollView()
        tableScroll.documentView = table
        tableScroll.hasVerticalScroller = true
        let ranking = NSStackView(views: [location, heading, tableScroll])
        ranking.orientation = .vertical
        ranking.alignment = .leading
        ranking.spacing = 6
        tableScroll.widthAnchor.constraint(equalTo: ranking.widthAnchor).isActive = true

        let caption = NSTextField(labelWithString: "目录容量分布")
        caption.font = .systemFont(ofSize: 15, weight: .semibold)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        note.preferredMaxLayoutWidth = 270
        chart.orientation = .vertical
        chart.alignment = .leading
        chart.spacing = 12
        let chartDocument = FlippedView()
        chartDocument.translatesAutoresizingMaskIntoConstraints = false
        chartDocument.addSubview(chart)
        chart.translatesAutoresizingMaskIntoConstraints = false
        let chartScroll = NSScrollView()
        chartScroll.documentView = chartDocument
        chartScroll.hasVerticalScroller = true
        chartScroll.drawsBackground = false
        NSLayoutConstraint.activate([
            chart.topAnchor.constraint(equalTo: chartDocument.topAnchor),
            chart.leadingAnchor.constraint(equalTo: chartDocument.leadingAnchor),
            chart.trailingAnchor.constraint(equalTo: chartDocument.trailingAnchor),
            chart.bottomAnchor.constraint(equalTo: chartDocument.bottomAnchor),
            chartDocument.widthAnchor.constraint(equalTo: chartScroll.contentView.widthAnchor),
        ])
        let side = NSStackView(views: [caption, note, chartScroll])
        side.orientation = .vertical
        side.alignment = .leading
        side.spacing = 8
        side.widthAnchor.constraint(equalToConstant: 290).isActive = true
        chartScroll.widthAnchor.constraint(equalTo: side.widthAnchor).isActive = true

        let body = NSStackView(views: [ranking, side])
        body.alignment = .top
        body.spacing = 20
        body.setHuggingPriority(.defaultLow, for: .vertical)
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        let page = NSStackView(views: [commands, metrics, body, status])
        page.orientation = .vertical
        page.alignment = .leading
        page.spacing = 16
        page.edgeInsets = NSEdgeInsets(top: 18, left: 22, bottom: 16, right: 22)
        page.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: content.topAnchor),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            metrics.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -44),
            body.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -44),
            status.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -44),
            tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200),
            ranking.heightAnchor.constraint(equalTo: body.heightAnchor),
            side.heightAnchor.constraint(equalTo: body.heightAnchor),
        ])
    }

    // MARK: 统计

    @objc func restartScan() {
        saveSelection()
        restart()
    }

    private func restart() {
        flag.abandon()
        let ticket = CancellationFlag()
        flag = ticket
        generation += 1
        let current = generation
        report = CapacityReport(state: .scanning, rows: ["": CapacityRow(path: "")])
        spinner.startAnimation(nil)
        render()
        let root = root, skip = skip
        Task.detached(priority: .utility) { [weak self] in
            let final = CapacityScanner.scan(root: root, skip: skip, cancelled: { ticket.abandoned }) { next in
                Task { @MainActor [weak self] in self?.receive(next, generation: current, final: false) }
            }
            await MainActor.run { [weak self] in self?.receive(final, generation: current, final: true) }
        }
    }

    private func receive(_ next: CapacityReport, generation current: Int, final: Bool) {
        guard current == generation, finished != current, window?.isVisible == true || final else { return }
        if final {
            finished = current
            spinner.stopAnimation(nil)
        }
        if next.state == .cancelled && !final { return }
        saveSelection()
        report = next
        render()
    }

    /// 是否已完成当前一次统计（验证用）。
    var completed: Bool { finished == generation && !rendering }

    // MARK: 显示

    private func saveSelection() {
        if items.indices.contains(table.selectedRow) { selections[directory] = items[table.selectedRow].path }
    }

    private func render() {
        guard let report else { return }
        renderTicket += 1
        let ticket = renderTicket
        let path = directory, level = max(1, depth.indexOfSelectedItem + 1)
        let rows = report.rows, complete = report.complete
        rendering = true
        Task { [weak self] in
            let page = await Task.detached(priority: .userInitiated) {
                (rows[path], Capacity.rank(rows, in: path, depth: level),
                 complete ? Capacity.shares(rows, in: path, depth: level) : [], Capacity.depth(rows, in: path))
            }.value
            guard let self, ticket == renderTicket else { return }
            rendering = false
            apply(report, total: page.0, ranked: page.1, shares: page.2, deepest: page.3, level: level)
        }
    }

    private func apply(_ report: CapacityReport, total: CapacityRow?, ranked: [CapacityItem], shares: [CapacityItem], deepest: Int, level: Int) {
        while depth.numberOfItems < deepest { depth.addItem(withTitle: Self.depthLabel(depth.numberOfItems + 1)) }
        location.stringValue = directory.isEmpty ? "根目录" : directory
        location.toolTip = root.appendingPathComponent(directory).path
        up.isEnabled = !directory.isEmpty
        guard let total else {
            size.stringValue = "—"
            count.stringValue = "—"
            items = []
            bars = []
            table.reloadData()
            fillChart()
            open.isEnabled = false
            status.stringValue = report.state == .scanning ? "正在统计文件大小…" : "该目录已不在当前统计范围。请返回上层查看。"
            return
        }
        let complete = report.complete
        let lower = complete ? "" : "≥ "
        if !complete && total.files == 0 {
            size.stringValue = "未统计完整"
            count.stringValue = "未统计完整"
        } else {
            size.stringValue = lower + Self.bytes.string(fromByteCount: total.bytes)
            count.stringValue = lower + total.files.formatted()
        }
        size.toolTip = "\(total.bytes.formatted()) 字节"
        heading.stringValue = "\(Self.depthLabel(level))排名 · \(ranked.count.formatted()) 个目录 · 大小降序"
            + (deepest > 0 && level > deepest ? "（最深 \(deepest) 级）" : "")
        items = ranked
        bars = shares
        table.reloadData()
        if let selected = selections[directory], let row = items.firstIndex(where: { $0.path == selected }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        open.isEnabled = true
        if !complete {
            note.stringValue = "统计尚未完成，暂不计算占比。已统计的容量保留；没有统计到文件不表示目录为空。"
        } else {
            note.stringValue = deepest == 0 ? "当前目录没有子文件夹。"
                : "每条分支只列一个文件夹；层数不足时列该分支最深的文件夹。上层直属文件单独计入分布。"
        }
        fillChart()
        let time = report.calculated.formatted(date: .omitted, time: .standard)
        let state: String
        switch report.state {
        case .ready: state = "统计完成"
        case .scanning: state = "正在统计，当前数字不完整"
        case .cancelled: state = "统计已取消，当前数字不完整"
        case .partial: state = "部分统计，部分文件夹无法读取"
        }
        status.stringValue = "\(state) · 更新于 \(time)"
            + (report.pending > 0 ? " · 待统计 \(report.pending.formatted()) 个文件夹" : "")
            + (report.unresolvable > 0 ? " · \(report.unresolvable.formatted()) 个文件夹未能完整统计" : "")
    }

    private func fillChart() {
        for view in chart.arrangedSubviews { chart.removeArrangedSubview(view); view.removeFromSuperview() }
        for item in bars {
            let label = NSTextField(labelWithString: item.label)
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = item.label
            let level = NSLevelIndicator()
            level.levelIndicatorStyle = .continuousCapacity
            level.minValue = 0
            level.maxValue = 100
            level.doubleValue = 100 * (item.fraction ?? 0)
            level.isEditable = false
            let amount = NSTextField(labelWithString: Self.bytes.string(fromByteCount: item.bytes))
            let share = NSTextField(labelWithString: item.fraction.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—")
            for field in [amount, share] {
                field.font = .systemFont(ofSize: 11)
                field.textColor = .secondaryLabelColor
            }
            let numbers = NSStackView(views: [amount, NSView(), share])
            let row = NSStackView(views: [label, level, numbers])
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 4
            chart.addArrangedSubview(row)
            for view in [label, level, numbers] { view.widthAnchor.constraint(equalToConstant: 270).isActive = true }
        }
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row), let id = column?.identifier.rawValue, let report else { return nil }
        let item = items[row]
        let complete = report.complete
        let unconfirmed = !complete && item.files == 0
        if id == "name" {
            let cell = tableView.makeView(withIdentifier: .init("capacityName"), owner: nil) as? CapacityNameCell ?? CapacityNameCell()
            cell.identifier = .init("capacityName")
            cell.title.stringValue = item.label
            cell.title.toolTip = item.path
            cell.detail.stringValue = unconfirmed ? "扫描未完成，不能判断为空" : item.direct ? "当前文件夹中的文件" : "双击查看子目录"
            return cell
        }
        let field = tableView.makeView(withIdentifier: .init("capacityValue"), owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        field.identifier = .init("capacityValue")
        field.alignment = .right
        field.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.toolTip = nil
        switch id {
        case "size":
            field.stringValue = unconfirmed ? "未统计完整" : (complete ? "" : "≥ ") + Self.bytes.string(fromByteCount: item.bytes)
            field.toolTip = unconfirmed ? "尚无已统计文件，不能判断目录为空" : "\(item.bytes.formatted()) 字节" + (complete ? "" : "（已统计部分）")
        case "files":
            field.stringValue = unconfirmed ? "—" : (complete ? "" : "≥ ") + "\(item.files.formatted()) 文件"
        default:
            field.stringValue = complete ? (item.fraction.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? "—") : "—"
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) { saveSelection() }

    // MARK: 操作

    @objc private func depthChanged() {
        saveSelection()
        render()
    }

    func navigate(_ path: String) {
        saveSelection()
        directory = path
        table.deselectAll(nil)
        render()
    }

    @objc func enterRow() {
        let row = table.clickedRow >= 0 ? table.clickedRow : table.selectedRow
        guard items.indices.contains(row), !items[row].direct else { return }
        navigate(items[row].path)
    }

    @objc func goUp() {
        guard !directory.isEmpty else { return }
        navigate(Capacity.parent(directory))
    }

    @objc func browseSelection() {
        let row = items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
        if let problem = browse(row?.path ?? directory, row?.direct ?? false) { status.stringValue = "无法进入浏览：" + problem }
    }

    func windowWillClose(_ notification: Notification) {
        flag.abandon()
        generation += 1
        renderTicket += 1
        spinner.stopAnimation(nil)
    }
}

/// 两行单元格：目录名和说明。
final class CapacityNameCell: NSTableCellView {
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    init() {
        super.init(frame: .zero)
        title.lineBreakMode = .byTruncatingMiddle
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [title, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 自上而下排列的文档视图。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 原版 DirectoryScopePanel：列表上方的浏览范围条。
@MainActor
final class ScopeBar: NSSplitViewItemAccessoryViewController {
    let label = NSTextField(labelWithString: "")
    let clear = NSButton(title: "显示整个根目录", target: nil, action: nil)
    override func loadView() {
        let icon = NSImageView(image: NSImage(systemSymbolName: "scope", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        clear.controlSize = .small
        clear.toolTip = "清除目录浏览范围，保留类型、格式及其他筛选"
        let stack = NSStackView(views: [icon, label, NSView(), clear])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        stack.heightAnchor.constraint(equalToConstant: 32).isActive = true
        view = stack
        isHidden = true
    }
}
