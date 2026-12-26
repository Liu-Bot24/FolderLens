import AppKit
import FolderLensCore

@MainActor
final class FilterPanel: NSViewController, NSTableViewDelegate, NSTableViewDataSource {
    private var include = Set<String>(), exclude = Set<String>()
    private let summary: String
    private let browser: BrowserController
    private let submit: (BasicFilter) -> Void
    private var revision = 0
    private(set) var choices: [FormatCount] = []
    private(set) var formats: Set<String>
    let paired = NSButton(checkboxWithTitle:"隐藏与 JPG 同名的 RAW",target:nil,action:nil)
    /// 原版筛选面板：RAW、静态图与动图、显示隐藏文件、仅显示尚未判定的文件。
    let raw = NSPopUpButton(frame:.zero,pullsDown:false)
    let motion = NSPopUpButton(frame:.zero,pullsDown:false)
    let hidden = NSButton(checkboxWithTitle:"显示隐藏文件",target:nil,action:nil)
    let pending = NSButton(checkboxWithTitle:"仅显示尚未判定的文件",target:nil,action:nil)
    let advanced = AdvancedEditor()
    private let basic = NSStackView()
    let table = NSTableView()
    let minimum = NSTextField(), maximum = NSTextField()
    let since = NSDatePicker(), through = NSDatePicker()
    let start = NSButton(checkboxWithTitle: "从", target: nil, action: nil)
    let end = NSButton(checkboxWithTitle: "到", target: nil, action: nil)
    let message = NSTextField(labelWithString: "")
    private let count = NSTextField(labelWithString: "")
    private let calendar = Calendar.current
    private let mib = 1_048_576.0

    init(browser: BrowserController, summary: String, submit: @escaping (BasicFilter) -> Void) {
        self.summary = summary
        self.browser = browser
        self.submit = submit
        formats = browser.query.filter.formats
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        var filter = browser.query.filter
        filter.restrictGroups(browser.groups)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        table.headerView = nil
        table.rowHeight = 23
        table.addTableColumn(NSTableColumn(identifier: .init("format")))
        table.tableColumns[0].width = 300
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        let all = NSButton(title: "全部格式", target: self, action: #selector(allFormats))
        let formatRow = NSStackView(views: [all, NSView(), count])
        count.textColor = .secondaryLabelColor
        minimum.placeholderString = "最小"
        maximum.placeholderString = "最大"
        let format = FloatingPointFormatStyle<Double>.number.locale(Locale(identifier: "en_US_POSIX"))
            .grouping(.never).precision(.fractionLength(0...2))
        if let value = filter.minimum { minimum.stringValue = (Double(value) / mib).formatted(format) }
        if let value = filter.maximum { maximum.stringValue = (Double(value) / mib).formatted(format) }
        let sizes = NSStackView(views: [minimum, NSTextField(labelWithString: "至"), maximum])
        for picker in [since, through] {
            picker.datePickerElements = .yearMonthDay
            picker.datePickerStyle = .textFieldAndStepper
            picker.dateValue = Date()
        }
        if let value = filter.since { start.state = .on; since.dateValue = value }
        if let value = filter.before { end.state = .on; through.dateValue = value.addingTimeInterval(-1) }
        for button in [start, end] { button.target = self; button.action = #selector(toggleDates) }
        toggleDates()
        let dates = NSStackView(views: [start, since, end, through])
        message.textColor = .systemRed
        message.font = .systemFont(ofSize: 12)
        let apply = NSButton(title: "应用", target: self, action: #selector(applyFilter))
        apply.keyEquivalent = "\r"
        let clear = NSButton(title: "清除", target: self, action: #selector(clearFilter))
        let actions = NSStackView(views: [clear, NSView(), apply])
        func heading(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            return label
        }
        let quick = advanced.shortcut { [weak self] a,b in
            guard let self else { return }
            since.dateValue = a
            through.dateValue = b
            start.state = .on
            end.state = .on
            toggleDates()
        }
        paired.state = filter.hidePairedRAW == true ? .on : .off
        raw.addItems(withTitles:["包含 RAW","仅 RAW","排除 RAW"])
        raw.selectItem(at: filter.raw == .only ? 1 : filter.raw == .exclude ? 2 : 0)
        motion.addItems(withTitles:["不限","仅静态图片","仅动图"])
        motion.selectItem(at: filter.motion == .still ? 1 : filter.motion == .animated ? 2 : 0)
        hidden.state = filter.hidden == true ? .on : .off
        hidden.toolTip = "扫描并显示以点开头或标记为隐藏的文件和文件夹；切换后重新扫描当前文件夹"
        pending.state = filter.pendingOnly == true ? .on : .off
        pending.toolTip = "仅显示尺寸、格式等信息尚未读全、暂时无法判断是否符合筛选条件的文件；已确认匹配的文件不显示"
        let modes = NSGridView(views:[[NSTextField(labelWithString:"RAW"),raw],[NSTextField(labelWithString:"静态图与动图"),motion]])
        modes.columnSpacing = 8
        modes.rowSpacing = 6
        basic.orientation = .vertical
        basic.alignment = .leading
        let modify = NSStackView(views:[heading("修改日期（含首尾两天）"),quick])
        for row in [heading("格式"),formatRow,scroll,modes,paired,heading("文件大小（MiB）"),sizes,modify,dates,hidden,pending] {
            basic.addArrangedSubview(row)
        }
        let more = NSButton(title:"更多条件",target:self,action:#selector(toggleMore))
        let folders = NSButton(title:"文件夹筛选…",target:self,action:#selector(openFolderRules))
        let enabledRules = filter.rules?.filter(\.enabled).count ?? 0
        if enabledRules > 0 || filter.skip?.isEmpty == false {
            folders.title = "文件夹筛选（\(enabledRules) 条规则" + (filter.skip?.isEmpty == false ? "，不扫描 \(filter.skip!.count) 个" : "") + "）…"
        }
        let hidden = advanced.configure(browser.query)
        advanced.stack.isHidden = true
        let stack = NSStackView(views:[NSStackView(views:[more,folders]),basic,advanced.stack,message,actions])
        if let hidden {
            let notice = NSTextField(wrappingLabelWithString:hidden)
            notice.widthAnchor.constraint(equalToConstant:340).isActive = true
            stack.insertArrangedSubview(notice,at:0)
        }
        if !browser.groups.isEmpty || filter.usesGroups {
            include = filter.includeGroups
            exclude = filter.excludeGroups
            let row = NSStackView()
            for (i, title) in ["包含任一收藏夹", "排除任一收藏夹"].enumerated() {
                let picker = NSPopUpButton(frame: .zero, pullsDown: true)
                picker.addItem(withTitle: title)
                let ids = i == 0 ? include : exclude
                for group in browser.groups {
                    guard let item = picker.menu?.addItem(withTitle: group.name, action: #selector(toggleGroup), keyEquivalent: "") else { continue }
                    item.target = self
                    item.tag = i
                    item.representedObject = group.id
                    item.state = ids.contains(group.id) ? .on : .off
                }
                row.addArrangedSubview(picker)
            }
            basic.insertArrangedSubview(row, at: 3)
        }
        if filter != BasicFilter() {
            let label = NSTextField(wrappingLabelWithString: summary)
            label.textColor = .secondaryLabelColor
            label.preferredMaxLayoutWidth = 340
            label.widthAnchor.constraint(equalToConstant: 340).isActive = true
            stack.insertArrangedSubview(label, at: 0)
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = .init(top: 16, left: 18, bottom: 16, right: 18)
        for row in [formatRow, scroll, sizes, actions] {
            row.widthAnchor.constraint(equalToConstant: 340).isActive = true
        }
        minimum.widthAnchor.constraint(equalTo: maximum.widthAnchor).isActive = true
        for field in [minimum, maximum] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        scroll.heightAnchor.constraint(equalToConstant: 154).isActive = true
        // Rows are 340 pt wide; pin the panel to that plus its insets so the
        // popover never sizes itself narrower and clips the right column.
        let width = 340 + stack.edgeInsets.left + stack.edgeInsets.right
        stack.widthAnchor.constraint(equalToConstant: width).isActive = true
        view = stack
        updateCount()
        stack.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: width, height: stack.fittingSize.height)
    }

    @objc func toggleMore(_ sender: NSButton) {
        basic.isHidden.toggle()
        advanced.stack.isHidden = !basic.isHidden
        sender.title = basic.isHidden ? "返回基本条件" : "更多条件"
        view.layoutSubtreeIfNeeded()
        preferredContentSize = view.fittingSize
    }

    func refresh() {
        guard let db = browser.catalog else { return }
        revision += 1
        let ticket = revision, spec = browser.fileQuery
        Task { [weak self] in
            let outcome = await Task.detached { Result { try db.formats(for: spec) } }.value
            guard let self, revision == ticket, browser.catalog === db, spec == browser.fileQuery else { return }
            switch outcome {
            case .success(let items):
                choices = items
                table.reloadData()
                updateCount()
            case .failure: message.stringValue = "无法读取格式列表，请重新打开筛选。"
            }
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { choices.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let choice = choices[row]
        let button = tableView.makeView(withIdentifier: .init("check"), owner: nil) as? NSButton
            ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleFormat))
        button.identifier = .init("check")
        button.title = (choice.ext.isEmpty ? "无扩展名" : choice.ext.uppercased()) + "（\(choice.count)）"
        button.state = formats.contains(choice.ext) ? .on : .off
        button.tag = row
        return button
    }

    private func updateCount() {
        count.stringValue = (formats.isEmpty ? "不限" : "已选 \(formats.count) / 64")
            + (choices.count >= 1024 ? " · 前 1024 种及已选格式" : "")
    }

    @objc func toggleFormat(_ button: NSButton) {
        guard choices.indices.contains(button.tag) else { return }
        let ext = choices[button.tag].ext
        message.stringValue = ""
        if button.state == .off { formats.remove(ext) }
        else if formats.count < 64 { formats.insert(ext) }
        else { button.state = .off; message.stringValue = "最多选择 64 种格式。" }
        updateCount()
    }

    @objc func allFormats() {
        formats.removeAll()
        message.stringValue = ""
        table.reloadData()
        updateCount()
    }

    @objc func toggleDates() {
        since.isEnabled = start.state == .on
        through.isEnabled = end.state == .on
    }

    @objc private func toggleGroup(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        if sender.tag == 0 { include.formSymmetricDifference([id]) }
        else { exclude.formSymmetricDifference([id]) }
        sender.state = sender.state == .on ? .off : .on
    }

    /// 原版“清除筛选”同时清空搜索。
    var clearAll: (() -> Void)?
    /// 打开文件夹筛选表单。
    var folderRules: (() -> Void)?
    @objc func openFolderRules() { folderRules?() }
    @objc func clearFilter() {
        if let clearAll { clearAll() } else { submit(BasicFilter()) }
    }

    @objc func applyFilter() {
        func number(_ field: NSTextField) throws -> Double? {
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return nil }
            guard let n = Double(text), n.isFinite, n >= 0 else { throw CocoaError(.coderInvalidValue) }
            return n
        }
        func bytes(_ n: Double) throws -> Int64 {
            guard let value = Int64(exactly: (n * mib).rounded()) else { throw CocoaError(.coderInvalidValue) }
            return value
        }
        var value = BasicFilter()
        // 文件夹规则和不扫描的文件夹在单独的表单中编辑，这里原样保留。
        value.rules = browser.query.filter.rules
        value.skip = browser.query.filter.skip
        value.hidePairedRAW = paired.state == .on ? true : nil
        value.raw = [nil, .only, .exclude][max(0, raw.indexOfSelectedItem)]
        value.motion = [nil, .still, .animated][max(0, motion.indexOfSelectedItem)]
        value.hidden = hidden.state == .on ? true : nil
        value.pendingOnly = pending.state == .on ? true : nil
        value.formats = formats
        value.includeGroups = include
        value.excludeGroups = exclude
        value.restrictGroups(browser.groups)
        do {
            let lo = try number(minimum), hi = try number(maximum)
            if let lo, let hi, lo > hi {
                message.stringValue = "最小值不能大于最大值。"
                return
            }
            value.minimum = try lo.map(bytes)
            value.maximum = try hi.map(bytes)
        } catch { message.stringValue = "请输入有效的非负文件大小。"; return }
        if start.state == .on { value.since = calendar.startOfDay(for: since.dateValue) }
        if end.state == .on { value.before = calendar.dateInterval(of: .day, for: through.dateValue)?.end }
        if let lo = value.since, let hi = value.before, lo >= hi {
            message.stringValue = "开始日期不能晚于结束日期。"
            return
        }
        do { value.advanced = try advanced.read() }
        catch { message.stringValue = error.localizedDescription; return }
        submit(value)
    }
}
