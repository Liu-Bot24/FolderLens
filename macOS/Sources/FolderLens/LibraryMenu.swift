import AppKit
import FolderLensCore

@MainActor
private final class CommandItem: NSMenuItem {
    var invoke: (() -> Void)?
    @objc func performCommand() { invoke?() }
}

private extension NSMenu {
    @MainActor func command(_ title: String, _ body: @escaping () -> Void) {
        let item = CommandItem(title: title, action: #selector(CommandItem.performCommand), keyEquivalent: "")
        item.target = item
        item.invoke = body
        addItem(item)
    }

    @MainActor func branch(_ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        addItem(item)
        return menu
    }
}

extension LibraryController {
    func rebuildMenu() {
        menu.removeAllItems()
        menu.command("收藏所选文件…") { [weak self] in self?.collectSelected() }
        menu.command("新建收藏夹…") { [weak self] in self?.newGroup() }
        menu.command("保存当前视图…") { [weak self] in self?.newView() }
        for view in [false, true] {
            menu.addItem(.separator())
            let label = view ? "保存的视图" : "收藏夹"
            let list = view ? items.views : items.groups
            let open = menu.branch("打开" + label)
            let rename = menu.branch("重命名" + label)
            let remove = menu.branch("删除" + label)
            for item in list {
                open.command(item.name) { [weak self] in
                    if view { self?.openView(item.id) } else { self?.browser.openCollection(item.id) }
                }
                rename.command(item.name) { [weak self] in self?.edit(item, view: view, delete: false) }
                remove.command(item.name) { [weak self] in self?.edit(item, view: view, delete: true) }
            }
        }
        menu.addItem(.separator())
        menu.command("未恢复的收藏…") { [weak self] in self?.manage() }
    }

    private func prompt(_ title: String, _ view: NSView? = nil, action: String = "确定", message: String = "") -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = view
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "取消")
        if let view { alert.window.initialFirstResponder = view }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func name(_ label: String, current: String = "") -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.stringValue = current
        guard prompt(label, field) else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { report("名称不能为空。"); return nil }
        return name
    }

    func newGroup(then: (@MainActor (String) -> Void)? = nil) {
        guard let value = name("新建收藏夹") else { return }
        guard !items.groups.contains(where: { $0.name == value }) else { report("已有同名收藏夹。"); return }
        run { [self] in
            let id = try await work { try $0.create(value) }
            refresh()
            then?(id)
        }
    }

    func newView() {
        guard session != nil, !host.viewing else { report("请先在浏览窗口打开一个位置。"); return }
        guard let value = name("保存当前视图") else { return }
        let old = items.views.first { $0.name == value }
        if old != nil && !prompt("覆盖视图“\(value)”？", action: "覆盖") { return }
        run { [self] in try await save(value, replacing: old?.id) }
    }

    private func edit(_ item: FolderLensCore.LibraryItem, view: Bool, delete: Bool) {
        let value: String?
        if delete {
            guard prompt("删除“\(item.name)”？", action: "删除",
                         message: view ? "将删除这个保存的视图。" : "只删除收藏关系，源文件保持不变。") else { return }
            value = nil
        } else {
            guard let entered = name("重命名", current: item.name) else { return }
            if (view ? items.views : items.groups).contains(where: { $0.name == entered && $0.id != item.id }) {
                report("名称已被使用。")
                return
            }
            value = entered
        }
        run { [self] in
            try await work { try $0.edit(item.id, view: view, rename: value) }
            if delete && !view {
                if browser.collection == item.id { deletedCurrent = true }
                browser.forgetCollection(item.id)
            }
            refresh()
        }
    }

    func context() -> NSMenu? {
        if grid.selected.count > UserLibrary.fileLimit {
            let menu = NSMenu()
            menu.addItem(withTitle: "一次最多操作 \(UserLibrary.fileLimit) 个文件", action: nil, keyEquivalent: "")
            return menu
        }
        guard let files = try? selection(grid.selected), !files.indexes.isEmpty else { return nil }
        let menu = NSMenu()
        // 原版文件右键菜单的第一项。
        menu.command("收藏所选文件…") { [weak self] in self?.collectSelected() }
        menu.addItem(.separator())
        for remove in [false, true] {
            let sub = menu.branch(remove ? "从收藏夹移除" : "加入收藏夹")
            if !remove {
                sub.command("新建收藏夹…") { [weak self] in
                    self?.newGroup { id in self?.change(files, [id], false) }
                }
            }
            if items.groups.count > 1 {
                sub.command("选择多个收藏夹…") { [weak self] in self?.multiple(files, remove) }
            }
            if !sub.items.isEmpty { sub.addItem(.separator()) }
            for group in items.groups {
                sub.command(group.name) { [weak self] in self?.change(files, [group.id], remove) }
            }
        }
        return menu
    }

    private func multiple(_ files: FileSelection, _ remove: Bool) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: CGFloat(min(280, items.groups.count * 26))))
        scroll.hasVerticalScroller = true
        let list = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: CGFloat(items.groups.count * 26)))
        let buttons = items.groups.enumerated().map { i, group in
            let button = NSButton(checkboxWithTitle: group.name, target: nil, action: nil)
            button.frame = NSRect(x: 0, y: CGFloat((items.groups.count - i - 1) * 26), width: 298, height: 25)
            list.addSubview(button)
            return button
        }
        scroll.documentView = list
        list.scroll(NSPoint(x: 0, y: list.frame.height))
        guard prompt("选择最多 64 个收藏夹", scroll, action: remove ? "移除" : "加入") else { return }
        let groups = Set(zip(buttons, items.groups).compactMap { $0.state == .on ? $1.id : nil })
        change(files, groups, remove)
    }

    /// 原版“收藏 › 收藏所选文件…”：勾选一个或多个收藏夹，或填写新收藏夹名称，
    /// 把所选文件加入，或从勾选的收藏夹移除。
    func collectSelected() { collect(grid.selected, quick: false) }

    /// 原版 CollectFiles。加入后记住目标收藏夹，供星标复用。
    func collect(_ indexes: IndexSet, quick: Bool) {
        guard indexes.count <= UserLibrary.fileLimit else {
            report("一次最多操作 \(UserLibrary.fileLimit) 个文件。")
            return
        }
        guard let files = try? selection(indexes), !files.indexes.isEmpty else {
            report("请先选择要收藏的文件。")
            return
        }
        let answer = browser.verification ? collectChoice?(items.groups.map(\.id)) : askCollection(files.indexes.count)
        guard let answer else { return }
        change(files, answer.groups, answer.remove, creating: answer.name) { [weak self] targets, changed in
            guard let self else { return }
            if !answer.remove {
                quickTargets = items.groups.map(\.id).filter(targets.contains)
                if quick { quickUsed = true }
            }
            host.note(answer.remove ? "已移除 \(changed.formatted()) 项收藏。" : "已添加 \(changed.formatted()) 项收藏。")
        }
    }

    private func askCollection(_ count: Int) -> (groups: Set<String>, name: String?, remove: Bool)? {
        let groups = items.groups
        let width: CGFloat = 340
        let rows = CGFloat(groups.count) * 26
        let listHeight = groups.isEmpty ? 0 : min(240, max(80, rows + 4))
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 50 + (groups.isEmpty ? 0 : listHeight + 10)))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        field.placeholderString = "输入收藏夹名称"
        let caption = NSTextField(labelWithString: groups.isEmpty ? "新建收藏夹" : "或新建收藏夹")
        caption.frame = NSRect(x: 0, y: 30, width: width, height: 18)
        box.addSubview(field)
        box.addSubview(caption)
        var checks: [NSButton] = []
        if !groups.isEmpty {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 60, width: width, height: listHeight))
            scroll.hasVerticalScroller = true
            scroll.borderType = .lineBorder
            let list = NSView(frame: NSRect(x: 0, y: 0, width: width - 18, height: max(rows + 4, listHeight - 2)))
            checks = groups.enumerated().map { i, group in
                let check = NSButton(checkboxWithTitle: group.name, target: nil, action: nil)
                check.frame = NSRect(x: 6, y: list.frame.height - 2 - CGFloat(i + 1) * 26, width: width - 30, height: 25)
                list.addSubview(check)
                return check
            }
            scroll.documentView = list
            list.scroll(NSPoint(x: 0, y: list.frame.height))
            box.addSubview(scroll)
        }
        let alert = NSAlert()
        alert.messageText = "收藏所选文件"
        let note = "已选 \(count.formatted()) 项，可加入多个收藏夹。"
        alert.informativeText = note
        alert.accessoryView = box
        alert.addButton(withTitle: "加入收藏夹")
        alert.addButton(withTitle: "从所选收藏夹移除")
        alert.addButton(withTitle: "取消")
        if groups.isEmpty { alert.window.initialFirstResponder = field }
        while true {
            let answer = alert.runModal()
            guard answer == .alertFirstButtonReturn || answer == .alertSecondButtonReturn else { return nil }
            let remove = answer == .alertSecondButtonReturn
            let chosen = Set(zip(checks, groups).compactMap { $0.state == .on ? $1.id : nil })
            let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let fresh = remove || typed.isEmpty ? nil : typed
            var problem: String?
            if let fresh, groups.contains(where: { $0.name == fresh }) { problem = "已有同名收藏夹。" }
            else if chosen.isEmpty && fresh == nil { problem = "请选择收藏夹，或填写新收藏夹名称。" }
            if let problem {
                alert.informativeText = note + "\n\n" + problem
                continue
            }
            return (chosen, fresh, remove)
        }
    }

    private func change(_ files: FileSelection, _ groups: Set<String>, _ remove: Bool, creating name: String? = nil,
                        done: (@MainActor (Set<String>, Int) -> Void)? = nil) {
        run { [self] in
            guard files.indexes.count <= UserLibrary.fileLimit else { throw LibraryError("一次最多操作 \(UserLibrary.fileLimit) 个文件。") }
            var targets = groups
            if let name {
                targets.insert(try await work { try $0.create(name) })
                refresh()
            }
            let groups = targets
            let (paths, changed) = try await work { db in
                let entries = try files.files()
                let changed = try db.change(entries.map(\.url), groups: groups, removing: remove)
                return (entries.map(\.relativePath), changed)
            }
            done?(groups, changed)
            guard files.catalog === browser.catalog else { loadStars(); return }
            updateStars(paths, groups: groups, remove: remove)
            if remove, let current = browser.collection, groups.contains(current) { browser.refresh() }
            else { browser.membershipsChanged() }
            refresh()
        }
    }

    func decorate(_ item: GridItem, path: String) {
        item.starPath = path
        let id = item.rowID
        item.cell.starAction = { [weak self, weak item] in
            guard let item, item.rowID == id else { return }
            self?.quick(item.ordinal)
        }
        let marked = browser.collection != nil || !memberships(path).isEmpty
        if item.cell.starred != marked { item.cell.starred = marked }
    }

    /// 原版 QuickCollect：已收藏的文件点星标即从所有收藏夹移除；未收藏时，星标第一次使用
    /// （或上次的目标收藏夹已删除）打开“收藏所选文件”，之后直接收藏到最近一次选定的收藏夹。
    func quick(_ index: Int) {
        guard let files = try? selection([index]) else { return }
        cancel()
        let epoch = browser.rootEpoch
        run { [self] in
            let file = try await work { _ in try files.files().first }
            guard let file, epoch == browser.rootEpoch else { return }
            let groups: Set<String>
            if starReady { groups = memberships(file.relativePath) }
            else { groups = try await work { try $0.memberships(file.url) } }
            guard epoch == browser.rootEpoch else { return }
            if !groups.isEmpty {
                change(files, groups, true) { [weak self] _, _ in self?.host.note("已取消收藏。") }
                return
            }
            let live = Set(items.groups.map(\.id))
            guard quickUsed, !quickTargets.isEmpty, quickTargets.allSatisfy(live.contains) else {
                collect([index], quick: true)
                return
            }
            let targets = Set(quickTargets)
            let names = items.groups.filter { targets.contains($0.id) }.map(\.name).joined(separator: "、")
            change(files, targets, false) { [weak self] _, changed in
                self?.host.note((changed == 0 ? "已在收藏夹中：" : "已收藏到：") + names)
            }
        }
    }

    func manage() {
        let links = items.unresolved
        guard !links.isEmpty else { report("没有未恢复的收藏。"); return }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 440, height: 26))
        for link in links {
            let name = items.groups.first { $0.id == link.group }?.name ?? ""
            picker.menu?.addItem(withTitle: "\(name) · \(link.issue ?? "") · \(link.location.path) · \(link.location.volume)", action: nil, keyEquivalent: "")
        }
        picker.selectItem(at: 0)
        let alert = NSAlert()
        alert.messageText = "未恢复的收藏"
        alert.informativeText = "重新连接磁盘后可刷新收藏夹。重新绑定会将所选收藏指向另一个文件。\n" + permissionHint
        alert.accessoryView = picker
        for title in ["重新绑定…", "取消", "移除"] { alert.addButton(withTitle: title) }
        let response = alert.runModal()
        let link = links[picker.indexOfSelectedItem]
        let replacement: URL?
        if response == .alertFirstButtonReturn {
            let panel = NSOpenPanel()
            panel.prompt = "重新绑定"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            replacement = url
        } else if response == .alertThirdButtonReturn { replacement = nil }
        else { return }
        run { [self] in
            try await work { try $0.repair(link, to: replacement) }
            loadStars()
            if browser.collection == link.group { browser.refresh() }
            else { browser.membershipsChanged() }
            refresh()
        }
    }
}
