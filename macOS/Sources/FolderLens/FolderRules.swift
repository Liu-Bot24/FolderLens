import AppKit
import FolderLensCore

/// 原版“更多筛选”里的文件夹筛选与“不扫描的文件夹（高级）”。
/// 以表单附在主窗口上；应用时只替换这两项，其余筛选保持不变。
@MainActor
final class FolderRulesSheet: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let browser: BrowserController
    private let epoch: UInt64
    private let collection: Bool
    private let root: URL?
    private let submit: ([DirectoryRule], [String]) -> Void
    private(set) var rules: [DirectoryRule]
    private(set) var skip: [String]
    private(set) var editing: Int?
    private var previewTicket = 0
    private var targets: [(String, DirectoryRule.Target)]
    private static let actions: [(String, DirectoryRule.Action)] = [("排除", .exclude), ("仅查看", .include), ("例外保留", .keep)]
    private static let matches: [(String, DirectoryRule.Match)] = [
        ("完全相同", .equals), ("包含", .contains), ("开头是", .startsWith), ("通配符", .wildcard), ("正则表达式（高级）", .regex)
    ]

    let list = NSTableView()
    let skipList = NSTableView()
    let action = NSPopUpButton(frame: .zero, pullsDown: false)
    let target = NSPopUpButton(frame: .zero, pullsDown: false)
    let match = NSPopUpButton(frame: .zero, pullsDown: false)
    let pattern = NSTextField()
    let subfolders = NSButton(checkboxWithTitle: "包括匹配文件夹的子文件夹", target: nil, action: nil)
    let feedback = NSTextField(wrappingLabelWithString: "")
    let message = NSTextField(wrappingLabelWithString: "")
    private(set) var add = NSButton(title: "添加规则", target: nil, action: nil)
    private let cancelEdit = NSButton(title: "取消编辑", target: nil, action: nil)
    private let remove = NSButton(title: "删除选中规则", target: nil, action: nil)
    private let edit = NSButton(title: "编辑选中规则", target: nil, action: nil)
    private let removeSkip = NSButton(title: "删除选中项", target: nil, action: nil)
    let test = NSButton(title: "预览筛选结果", target: nil, action: nil)

    init(browser: BrowserController, submit: @escaping ([DirectoryRule], [String]) -> Void) {
        self.browser = browser
        self.submit = submit
        epoch = browser.rootEpoch
        collection = browser.collection != nil
        root = browser.collection == nil ? browser.root : nil
        var unique: [DirectoryRule] = []
        for rule in browser.query.filter.rules ?? [] where !unique.contains(rule) { unique.append(rule) }
        rules = unique
        skip = collection ? [] : (browser.query.filter.skip ?? [])
        targets = collection ? [("文件夹名称", .name), ("完整源目录路径", .sourcePath)] : [("文件夹名称", .name), ("相对路径", .path)]
        if !collection && unique.contains(where: { $0.target == .sourcePath }) { targets.append(("完整源目录路径", .sourcePath)) }
        super.init(nibName: nil, bundle: nil)
        title = "文件夹筛选"
    }
    required init?(coder: NSCoder) { fatalError() }

    private func label(_ text: String, secondary: Bool = true) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 12)
        if secondary { field.textColor = .secondaryLabelColor }
        field.preferredMaxLayoutWidth = 480
        return field
    }

    private func table(_ view: NSTableView, height: CGFloat) -> NSScrollView {
        view.headerView = nil
        view.addTableColumn(NSTableColumn(identifier: .init("value")))
        view.tableColumns[0].width = 470
        view.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        view.rowHeight = 22
        view.usesAlternatingRowBackgroundColors = true
        view.dataSource = self
        view.delegate = self
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        scroll.widthAnchor.constraint(equalToConstant: 480).isActive = true
        return scroll
    }

    override func loadView() {
        for (title, _) in Self.actions { action.addItem(withTitle: title) }
        for (title, _) in targets { target.addItem(withTitle: title) }
        for (title, _) in Self.matches { match.addItem(withTitle: title) }
        pattern.placeholderString = "例如：仅预览"
        subfolders.state = .on
        for (button, selector) in [(add, #selector(addRule)), (cancelEdit, #selector(endEdit)), (remove, #selector(removeRule)),
                                   (edit, #selector(editRule)), (removeSkip, #selector(removeSkipped)), (test, #selector(previewRules))] {
            button.target = self
            button.action = selector
        }
        cancelEdit.isHidden = true
        remove.isEnabled = false
        edit.isEnabled = false
        removeSkip.isEnabled = false
        feedback.font = .systemFont(ofSize: 12)
        feedback.textColor = .secondaryLabelColor
        feedback.preferredMaxLayoutWidth = 480
        feedback.isSelectable = true
        message.font = .systemFont(ofSize: 12)
        message.textColor = .systemRed
        message.preferredMaxLayoutWidth = 480

        let intro = label(collection
            ? "按来源文件夹名称或完整源目录路径筛选，不区分大小写，不检查文件名。例外保留优先于排除。刷新或重新打开收藏不会改变规则的起点。"
            : "按文件夹名称或相对路径筛选，不区分大小写，不检查文件名。例外保留优先于排除。规则只改变显示，不需要重新扫描。")
        let form = NSGridView(views: [
            [NSTextField(labelWithString: "操作"), action],
            [NSTextField(labelWithString: "匹配内容"), target],
            [NSTextField(labelWithString: "匹配方式"), match],
            [NSTextField(labelWithString: "名称或规则"), pattern]
        ])
        form.rowSpacing = 6
        form.columnSpacing = 8
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        pattern.widthAnchor.constraint(equalToConstant: 360).isActive = true
        let pick = NSButton(title: "选择文件夹…", target: self, action: #selector(pickRuleFolder))
        let entry = NSStackView(views: [pick, NSView(), cancelEdit, add])
        entry.widthAnchor.constraint(equalToConstant: 480).isActive = true
        let rulePage = NSStackView(views: [
            intro, table(list, height: 132), NSStackView(views: [edit, remove]), form, subfolders,
            label("通配符：* 匹配任意长度，? 匹配一个字符，都不跨越文件夹层级。例如 cache* 匹配 cache 和 cache01。子文件夹由上方勾选项控制。"),
            entry, test, feedback
        ])
        rulePage.orientation = .vertical
        rulePage.alignment = .leading
        rulePage.spacing = 8
        rulePage.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        let tabs = NSTabView()
        let first = NSTabViewItem(identifier: "rules")
        first.label = "文件夹筛选"
        first.view = rulePage
        tabs.addTabViewItem(first)
        if !collection {
            let addSkip = NSButton(title: "添加不扫描的文件夹…", target: self, action: #selector(pickSkippedFolder))
            let skipPage = NSStackView(views: [
                label("不会读取这些文件夹及其子文件夹，即使设置了保留规则也不会显示。应用后重新扫描当前文件夹。若只是暂时隐藏文件，请使用“文件夹筛选”。"),
                table(skipList, height: 132), NSStackView(views: [addSkip, removeSkip])
            ])
            skipPage.orientation = .vertical
            skipPage.alignment = .leading
            skipPage.spacing = 8
            skipPage.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
            let second = NSTabViewItem(identifier: "skip")
            second.label = "不扫描的文件夹（高级）"
            second.view = skipPage
            tabs.addTabViewItem(second)
            if rules.isEmpty && !skip.isEmpty { tabs.selectTabViewItem(second) }
        }

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelSheet))
        cancel.keyEquivalent = "\u{1b}"
        let apply = NSButton(title: "应用筛选", target: self, action: #selector(applyRules))
        apply.keyEquivalent = "\r"
        let buttons = NSStackView(views: [message, NSView(), cancel, apply])
        buttons.alignment = .centerY
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)
        message.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let stack = NSStackView(views: [tabs, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        tabs.widthAnchor.constraint(equalToConstant: 520).isActive = true
        buttons.widthAnchor.constraint(equalToConstant: 520).isActive = true
        view = stack
        list.reloadData()
        skipList.reloadData()
        stack.layoutSubtreeIfNeeded()
        preferredContentSize = stack.fittingSize
    }

    // MARK: 表格

    func numberOfRows(in tableView: NSTableView) -> Int { tableView === list ? rules.count : skip.count }

    static func describe(_ rule: DirectoryRule) -> String {
        let act = actions.first { $0.1 == rule.action }?.0 ?? ""
        let how = rule.match == .regex ? "正则" : (matches.first { $0.1 == rule.match }?.0 ?? "")
        return "\(act) · \(rule.target == .name ? "名称" : "路径") · \(how)：\(rule.pattern)"
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        if tableView === list {
            guard rules.indices.contains(row) else { return nil }
            let rule = rules[row]
            let box = tableView.makeView(withIdentifier: .init("rule"), owner: nil) as? NSButton
                ?? NSButton(checkboxWithTitle: "", target: self, action: #selector(toggleRule))
            box.identifier = .init("rule")
            box.title = Self.describe(rule)
            box.lineBreakMode = .byTruncatingMiddle
            box.state = rule.enabled ? .on : .off
            box.tag = row
            let how = rule.match == .regex ? "正则表达式" : (Self.matches.first { $0.1 == rule.match }?.0 ?? "")
            box.toolTip = box.title + "\n" + how + "；" + (rule.includeChildren ? "包括子文件夹" : "仅本层文件")
            return box
        }
        guard skip.indices.contains(row) else { return nil }
        let text = tableView.makeView(withIdentifier: .init("skip"), owner: nil) as? NSTextField ?? NSTextField(labelWithString: "")
        text.identifier = .init("skip")
        text.lineBreakMode = .byTruncatingMiddle
        text.stringValue = skip[row]
        text.toolTip = skip[row]
        return text
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        remove.isEnabled = list.selectedRow >= 0
        edit.isEnabled = list.selectedRow >= 0
        removeSkip.isEnabled = skipList.selectedRow >= 0
    }

    private func reload() {
        feedback.stringValue = ""
        message.stringValue = ""
        list.reloadData()
        tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
    }

    // MARK: 规则

    @objc private func toggleRule(_ sender: NSButton) {
        guard rules.indices.contains(sender.tag) else { return }
        rules[sender.tag].enabled = sender.state == .on
        list.selectRowIndexes([sender.tag], byExtendingSelection: false)
        feedback.stringValue = ""
    }

    private static func same(_ a: DirectoryRule, _ b: DirectoryRule) -> Bool {
        a.action == b.action && a.target == b.target && a.match == b.match && a.pattern == b.pattern && a.includeChildren == b.includeChildren
    }

    @objc func addRule() {
        let text = pattern.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var rule = DirectoryRule(action: Self.actions[max(0, action.indexOfSelectedItem)].1,
                                 target: targets[max(0, target.indexOfSelectedItem)].1,
                                 match: Self.matches[max(0, match.indexOfSelectedItem)].1,
                                 pattern: text, includeChildren: subfolders.state == .on)
        do {
            try rule.validate()
            if let i = editing, rules.indices.contains(i) {
                if rules.indices.contains(where: { $0 != i && Self.same(rules[$0], rule) }) {
                    throw ReadingError("已经存在相同规则，请编辑原规则或取消本次修改。")
                }
                rule.enabled = rules[i].enabled
                rules[i] = rule
            } else if let i = rules.firstIndex(where: { Self.same($0, rule) }) {
                rules[i].enabled = true
            } else {
                guard rules.count < 64 else { throw ReadingError("最多支持 64 条文件夹规则。") }
                rules.append(rule)
            }
            endEdit()
            reload()
        } catch {
            message.stringValue = error.localizedDescription
        }
    }

    @objc func editRule() {
        let i = list.selectedRow
        guard rules.indices.contains(i) else { return }
        editing = i
        let rule = rules[i]
        action.selectItem(at: Self.actions.firstIndex { $0.1 == rule.action } ?? 0)
        if !targets.contains(where: { $0.1 == rule.target }) {
            targets.append((rule.target == .path ? "相对路径" : "完整源目录路径", rule.target))
            target.addItem(withTitle: targets.last!.0)
        }
        target.selectItem(at: targets.firstIndex { $0.1 == rule.target } ?? 0)
        match.selectItem(at: Self.matches.firstIndex { $0.1 == rule.match } ?? 0)
        pattern.stringValue = rule.pattern
        subfolders.state = rule.includeChildren ? .on : .off
        add.title = "保存规则"
        cancelEdit.isHidden = false
        view.window?.makeFirstResponder(pattern)
    }

    @objc func endEdit() {
        editing = nil
        pattern.stringValue = ""
        add.title = "添加规则"
        cancelEdit.isHidden = true
        message.stringValue = ""
    }

    @objc func removeRule() {
        let i = list.selectedRow
        guard rules.indices.contains(i) else { return }
        rules.remove(at: i)
        endEdit()
        reload()
    }

    /// 原版 Read()：正在编辑或还有未添加的输入时不能应用，规则须全部有效。
    func read() throws -> [DirectoryRule] {
        if editing != nil { throw ReadingError("请先保存正在编辑的规则，或取消编辑。") }
        if !pattern.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ReadingError("还有未添加的文件夹规则，请先点击“添加规则”，或清空输入。")
        }
        _ = try DirectoryRuleSet(rules)
        return rules
    }

    @objc func previewRules() {
        let draft: [DirectoryRule]
        do { draft = try read() } catch { message.stringValue = error.localizedDescription; return }
        guard let catalog = browser.catalog else { return }
        previewTicket += 1
        let ticket = previewTicket
        test.isEnabled = false
        message.stringValue = ""
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { Result { try catalog.previewRules(draft) } }.value
            guard let self, ticket == previewTicket else { return }
            test.isEnabled = true
            guard draft == rules, browser.catalog === catalog else { return }
            switch outcome {
            case .success(let p):
                feedback.stringValue = "仅计算文件夹规则，按当前已扫描内容：保留 \(p.shownFiles.formatted()) 个文件；"
                    + "隐藏 \(p.hiddenFiles.formatted()) 个文件、\(p.hiddenFolders.formatted()) 个含文件的文件夹。\n"
                    + (p.examples.isEmpty ? "没有匹配的隐藏目录。" : "隐藏示例（最多 20 个）：\n" + p.examples.joined(separator: "\n"))
            case .failure(let error):
                message.stringValue = error.localizedDescription
            }
            view.layoutSubtreeIfNeeded()
            preferredContentSize = view.fittingSize
        }
    }

    // MARK: 选择文件夹

    /// 原版 PickDirectory：文件夹须在当前根目录内；收藏夹取完整路径。
    nonisolated static func relative(_ url: URL, to root: URL) -> String? {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = base == "/" ? "/" : base + "/"
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        guard !relative.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return relative
    }

    /// 验证时代替打开面板。
    var choosing: ((URL?) -> Void)?
    private var chooser: ((URL) -> Void)?

    private func choose(_ done: @escaping (String) -> Void) {
        message.stringValue = ""
        let finish: (URL) -> Void = { [weak self] url in
            guard let self else { return }
            if collection { done(url.resolvingSymlinksInPath().standardizedFileURL.path); return }
            guard let root, let relative = Self.relative(url, to: root) else {
                message.stringValue = "请选择当前根目录内的子文件夹。"
                return
            }
            done(relative)
        }
        if choosing != nil { chooser = finish; return }
        guard let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择"
        if let root { panel.directoryURL = root }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            finish(url)
        }
    }

    /// 验证：模拟在打开面板中选择了 url。
    func chose(_ url: URL) { chooser?(url); chooser = nil }

    @objc func pickRuleFolder() {
        choose { [weak self] path in
            guard let self else { return }
            target.selectItem(at: targets.firstIndex { $0.1 == (collection ? .sourcePath : .path) } ?? 1)
            match.selectItem(at: 0)
            pattern.stringValue = path
        }
        choosing?(root)
    }

    @objc func pickSkippedFolder() {
        choose { [weak self] path in
            guard let self else { return }
            if !skip.contains(path) { skip.append(path) }
            skipList.reloadData()
            tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
        }
        choosing?(root)
    }

    @objc func removeSkipped() {
        let i = skipList.selectedRow
        guard skip.indices.contains(i) else { return }
        skip.remove(at: i)
        skipList.reloadData()
        tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification))
    }

    // MARK: 应用

    @objc func applyRules() {
        guard browser.rootEpoch == epoch else { message.stringValue = "当前目录已变化，请重新打开筛选。"; return }
        do {
            let value = try read()
            submit(value, skip)
            dismiss(nil)
        } catch {
            message.stringValue = error.localizedDescription
        }
    }

    @objc func cancelSheet() { dismiss(nil) }
}

/// 分组标题菜单记住打开时的文件夹和根目录轮次，根目录变化后不再生效。
final class FolderMenuTarget: NSObject {
    let path: String
    let epoch: UInt64
    init(path: String, epoch: UInt64) { self.path = path; self.epoch = epoch }
}
