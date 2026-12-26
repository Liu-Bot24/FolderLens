import AppKit
import FolderLensCore

extension MainWindowController {
    func updateGroupingMenu() {
        let menu = sortItem.menu
        let old = menu.item(withTitle:"按文件夹分组")
        guard browser.collection == nil, !browser.ordinary else {
            if let old { menu.removeItem(old) }
            return
        }
        let group = browser.query.grouping
        let parent = old ?? menu.addItem(withTitle:"按文件夹分组",action:nil,keyEquivalent:"")
        let sub = parent.submenu ?? NSMenu()
        if parent.submenu == nil { parent.submenu = sub }
        parent.state = group == nil ? .off : .on
        let g = group ?? FolderGrouping()
        let choices = ["启用分组","全部层级","仅下一级（汇集深层文件）","容量","名称","匹配文件数","升序","降序","整个已扫描目录","当前匹配文件"]
        let checks = [group != nil,!g.nextOnly,g.nextOnly,g.sort == .size,g.sort == .name,g.sort == .count,
                      g.ascending,!g.ascending,!g.matchingOnly,g.matchingOnly]
        if !sub.items.isEmpty {
            for item in sub.items where !item.isSeparatorItem {
                item.state = checks[item.tag] ? .on : .off
            }
            return
        }
        for (i,title) in choices.enumerated() {
            if [1,3,6,8].contains(i) { sub.addItem(.separator()) }
            let item = sub.addItem(withTitle:title,action:#selector(groupAction),keyEquivalent:"")
            item.target = self
            item.tag = i
            item.state = checks[i] ? .on : .off
        }
    }

    @objc func groupAction(_ item: NSMenuItem) {
        guard browser.collection == nil, !browser.ordinary else { return }
        var query = browser.query
        var g = query.grouping ?? FolderGrouping()
        switch item.tag {
        case 1,2: g.nextOnly = item.tag == 2
        case 3...5: g.sort = FolderGrouping.Sort.allCases[item.tag-3]
        case 6,7: g.ascending = item.tag == 6
        case 8,9: g.matchingOnly = item.tag == 9
        default: break
        }
        query.grouping = item.tag == 0 && query.grouping != nil ? nil : g
        browser.change(query)
        syncControls()
    }
}

final class FolderHeader: NSView, NSCollectionViewElement {
    let button = NSButton()
    override init(frame frameRect: NSRect) {
        super.init(frame:frameRect)
        addSubview(button)
    }
    required init?(coder:NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        button.frame = bounds.insetBy(dx:12,dy:0)
    }
    static let reuse = NSUserInterfaceItemIdentifier("folderHeading")
    static let kind = NSCollectionView.elementKindSectionHeader
}

/// 文件索引维持快照顺序，仅在视图边界插入标题并减去折叠项。
struct FolderRows {
    var leading = 0
    var closed = Set<Data>()
    var hidden = IndexSet()
    var groups = [FolderSection]()
    mutating func reset(_ new: [FolderSection]) {
        groups = new
        hidden = []
        if !closed.isEmpty {
            for group in groups where closed.contains(Data(group.path.utf8)) {
                hidden.insert(integersIn:group.range)
            }
        }
    }
    func header(_ i: Int) -> Int {
        let start = groups[i].range.lowerBound
        return start+i-hidden.count(in:0..<start)
    }
    func section(_ row: Int) -> Int {
        var l = 0, r = groups.count
        while l+1 < r {
            let m = (l+r)/2
            if header(m) <= row { l = m } else { r = m }
        }
        return l
    }
    func file(_ row: Int) -> Int? {
        guard row >= 0 else { return nil }
        if groups.isEmpty { return row < leading ? nil : row-leading }
        let i = section(row)
        let index = groups[i].range.lowerBound + row-header(i)-1
        return groups[i].range.contains(index) ? index : nil
    }
    func convert(_ set: IndexSet, toTable: Bool, results: any Results) -> IndexSet {
        if set.isEmpty { return set }
        if groups.isEmpty {
            if leading == 0 { return set }
            var shifted = set
            if !toTable { shifted.remove(integersIn:0..<leading) }
            shifted.shift(startingAt:toTable ? 0 : leading,by:toTable ? leading : -leading)
            return shifted
        }
        var mapped = IndexSet()
        for range in set.rangeView {
            let first = toTable ? results.sectionIndex(range.lowerBound) : section(range.lowerBound)
            let last = toTable ? results.sectionIndex(range.upperBound-1) : section(range.upperBound-1)
            for i in first...last {
                let files = groups[i].range
                if hidden.contains(files.lowerBound) { continue }
                let delta = header(i)+1-files.lowerBound
                let start = max(files.lowerBound,range.lowerBound-(toTable ? 0 : delta))
                let end = min(files.upperBound,range.upperBound-(toTable ? 0 : delta))
                let offset = toTable ? delta : 0
                if end > start { mapped.insert(integersIn:(start+offset)..<(end+offset)) }
            }
        }
        return mapped
    }
}

extension GridViewController {
    func configure(_ button: NSButton, section i: Int) {
        guard folderRows.groups.indices.contains(i) else { return }
        let group = folderRows.groups[i]
        let current = browser.query.scopeDirect == true ? "" : browser.query.scopeFolder
        let name = group.path == current ? "当前文件夹（直属文件）" : group.path
        let bytes = group.bytes.map { ByteCountFormatter.string(fromByteCount:$0,countStyle:.file) } ?? "容量未知"
        let closed = folderRows.hidden.contains(group.range.lowerBound)
        button.isBordered = false
        button.alignment = .left
        button.lineBreakMode = .byTruncatingMiddle
        button.font = .systemFont(ofSize:13,weight:.semibold)
        button.imagePosition = .imageLeading
        button.image = NSImage(systemSymbolName:closed ? "chevron.right" : "chevron.down",accessibilityDescription:nil)
        button.title = "  \(name)   ·   \(group.range.count) 个文件   ·   \(bytes)"
        button.toolTip = button.title
        button.tag = i
        button.target = self
        button.action = #selector(toggleFolder)
        // 原版分组标题右键菜单：隐藏此文件夹及子文件夹，或打开文件夹筛选。
        let menu = NSMenu()
        menu.autoenablesItems = false
        let hide = menu.addItem(withTitle:"隐藏此文件夹及子文件夹",action:#selector(hideFolder(_:)),keyEquivalent:"")
        hide.target = self
        hide.representedObject = FolderMenuTarget(path:group.path,epoch:browser.rootEpoch)
        hide.isEnabled = !group.path.isEmpty && group.path != current
        menu.addItem(withTitle:"文件夹筛选…",action:#selector(MainWindowController.openFolderRules(_:)),keyEquivalent:"")
        button.menu = menu
    }

    /// 原版 ApplyDirectoryHideRule：加一条“排除 · 相对路径 · 完全相同”规则，只改变显示。
    @objc func hideFolder(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? FolderMenuTarget, target.epoch == browser.rootEpoch,
              !target.path.isEmpty, browser.collection == nil else { return }
        let rule = DirectoryRule(action:.exclude,target:.path,match:.equals,pattern:target.path)
        var q = browser.query
        var rules = (q.filter.rules ?? []).filter { $0 != rule && $0 != DirectoryRule(action:.exclude,target:.path,match:.equals,pattern:target.path,enabled:false) }
        rules.append(rule)
        do { _ = try DirectoryRuleSet(rules) } catch {
            if let window = view.window { NSAlert(error:error).beginSheetModal(for:window) }
            return
        }
        q.filter.rules = rules
        browser.change(q)
    }

    func collectionView(_ collectionView: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
                        at indexPath: IndexPath) -> NSView {
        let header = collectionView.makeSupplementaryView(ofKind:kind,withIdentifier:FolderHeader.reuse,for:indexPath) as! FolderHeader
        configure(header.button,section:indexPath.section)
        header.button.isHidden = pinned.tag == indexPath.section
        return header
    }

    func collectionView(_ collectionView:NSCollectionView, layout:NSCollectionViewLayout,
                        referenceSizeForHeaderInSection section:Int) -> NSSize {
        guard !folderRows.groups.isEmpty else { return .zero }
        // 第一组永远由固定栏显示。保留布局锚点，避免再空出一份标题高度。
        return NSSize(width:1,height:section == 0 ? 1 : 32)
    }

    func folderHeaderFrame(_ section: Int) -> NSRect? {
        guard folderRows.groups.indices.contains(section) else { return nil }
        if details { return table.rect(ofRow:folderRows.header(section)) }
        return collectionView.collectionViewLayout?.layoutAttributesForSupplementaryView(
            ofKind:FolderHeader.kind,at:IndexPath(item:0,section:section))?.frame
    }

    func updatePinned() {
        guard !folderRows.groups.isEmpty, !awaitingReplacement else { return }
        var i = 0
        if details {
            let row = table.rows(in:unobscuredRect).location
            if row != NSNotFound { i = folderRows.section(row) }
        } else {
            let y = document.visibleRect.minY + scrollView.contentView.contentInsets.top + 1
            var upper = folderRows.groups.count
            while i+1 < upper {
                let m = (i+upper)/2
                let frame = folderHeaderFrame(m)
                if let frame, frame.minY <= y { i = m } else { upper = m }
            }
        }
        if pinned.tag != i { configure(pinned,section:i) }
        if !details {
            for case let header as FolderHeader in collectionView.visibleSupplementaryViews(ofKind:FolderHeader.kind) {
                header.button.isHidden = header.button.tag == i
            }
        }
    }
}
