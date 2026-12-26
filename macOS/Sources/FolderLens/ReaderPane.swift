import AppKit
import FolderLensCore

final class ReadingText: NSTextView {
    weak var reader: ReaderPane?
    override func keyDown(with event: NSEvent) {
        guard let reader, event.modifierFlags.intersection([.shift,.command,.control,.option]).isEmpty else {
            super.keyDown(with:event); return
        }
        if reader.inspector {
            switch event.keyCode {
            case 123 where selectedRange().length == 0,124 where selectedRange().length == 0:
                reader.onStep?(event.keyCode == 123 ? .previous : .next)
            case 125,126: page(event.keyCode == 125)
            case 53: reader.returnToList?()
            default: super.keyDown(with:event)
            }
            return
        }
        switch event.keyCode {
        case 36,53,76: reader.owner?.closeViewer()
        case 51,116: reader.owner?.move(.previous)
        case 49,121: reader.owner?.move(.next)
        case 123,124:
            if selectedRange().length == 0 { reader.owner?.move(event.keyCode == 123 ? .previous : .next) }
            else { super.keyDown(with:event) }
        // 原版阅读时上下键按一屏的九成翻动正文，翻页键和空格留给切换文件。
        case 125,126: page(event.keyCode == 125)
        default: super.keyDown(with:event)
        }
    }
    func page(_ down: Bool) {
        guard let reader, !reader.advance(down) else { return }
        let step = max(32, visibleRect.height * 0.9)
        scroll(NSPoint(x:visibleRect.minX,y:visibleRect.minY+(down ? step : -step)))
    }
    /// 原版“全选文档”：原文只显示当前片段时，全选后拷贝会读取整个文档。
    override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        reader?.selectedWholeDocument()
    }
    override func copy(_ sender: Any?) {
        if reader?.copyWholeDocument() == true { return }
        super.copy(sender)
    }
    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaY != 0 && event.momentumPhase.isEmpty,
           reader?.advance(event.scrollingDeltaY < 0) == true { return }
        // 原版鼠标滚轮在正文中每格翻九成屏；触控板保持连续滚动。
        if !event.hasPreciseScrollingDeltas, event.scrollingDeltaY != 0,
           event.modifierFlags.intersection([.shift,.command,.control,.option]).isEmpty {
            page(event.scrollingDeltaY < 0); return
        }
        super.scrollWheel(with:event)
    }
}

@MainActor
final class ReaderPane: NSView, NSTextViewDelegate, NSSearchFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    weak var owner: ImageViewer?
    let inspector: Bool
    var onStep: ((Direction) -> Void)?
    var returnToList: (() -> Void)?
    var onPresentation: (() -> Void)?
    let text = ReadingText(frame:.zero)
    let scroll = NSScrollView()
    let status = NSTextField(labelWithString:"")
    let search = NSSearchField()
    let exact = NSButton(checkboxWithTitle:"区分大小写",target:nil,action:nil)
    let codec = NSPopUpButton()
    let wrap = NSSwitch()
    weak var wrapItem: NSToolbarItem?
    let jumps = NSStackView()
    let layoutButton = NSButton()
    private let bar = NSStackView()
    private let number = NSTextField()
    private var file: ScannedFile?
    private var root: URL?
    private var offsets = LineOffsets()
    private var points: CGFloat = 16
    private var revision = 0
    private var job: Task<Output,Error>?
    var loading: Bool { job != nil }
    private(set) var page: TextPage?
    private(set) var formatted: MarkdownLayout?
    private var wrapping = true
    private var hitQuery: (term:String, exact:Bool)?
    private var detectedGB = false
    /// 原版阅读书签：保存视图时记下的位置、手选编码、滚动和是否按排版显示。
    struct Resume: Sendable, Equatable {
        let offset: Int64
        let codec: TextCodec?
        let scroll: Double
        let rendered: Bool
    }
    private var startOffset: Int64 = 0
    private var pendingScroll: CGFloat?
    /// 最近一次停止阅读时的状态。返回列表后保存视图，仍能记下刚才读到的位置。
    private(set) var last: (file: ScannedFile, state: Resume)?

    private var current: Resume? {
        guard file != nil, let page else { return nil }
        let choice = TextCodec.allCases[codec.indexOfSelectedItem]
        let y = scroll.contentView.bounds.minY
        return Resume(offset: page.start, codec: choice == .auto ? nil : choice,
                      scroll: y.isFinite ? max(0, Double(y)) : 0, rendered: formatted != nil)
    }

    /// 正在阅读或刚读过这个文件（同一版本）时返回其位置；其他文件没有书签。
    func state(for item: ScannedFile) -> Resume? {
        func same(_ other: ScannedFile?) -> Bool {
            guard let other else { return false }
            return other.url == item.url && other.byteSize == item.byteSize && other.modified == item.modified && other.kind == item.kind
        }
        if same(file), let current { return current }
        if let last, same(last.file) { return last.state }
        return nil
    }
    var effectiveCodec: TextCodec {
        let choice = TextCodec.allCases[codec.indexOfSelectedItem]
        return choice == .auto && detectedGB ? .gb : choice
    }
    enum Request: Sendable {
        case go(Int64), line(Int64), previous(Int64), find(String,Bool,Bool,Int64), layout, match(TextMatch)
    }
    // 原版“查找全部”：最多列出 10,000 处，点按一处跳到该处并选中匹配文字。
    static let hitLimit = 10_000
    let findAllButton = NSButton()
    let summary = NSTextField(wrappingLabelWithString:"")
    let hitsTable = NSTableView()
    private let results = NSStackView()
    private(set) var hits: [TextMatch] = []
    private var hitsQuery: (term:String, exact:Bool)?
    private var findAllJob: Task<Void,Never>?
    private var findAllTicket = 0
    var findingAll: Bool { findAllJob != nil }
    // 原版全选文档后拷贝：读取整个文档，可停止，停止时不改剪贴板。
    private(set) var wholeSelected = false
    private var copyJob: Task<Void,Never>?
    private var copyTicket = 0
    let stopCopy = NSButton()
    var copying: Bool { copyJob != nil }
    struct Output: Sendable {
        let page: TextPage
        var layout: MarkdownLayout?
        var notice = ""
    }

    init(frame: NSRect, inspector: Bool = false) {
        self.inspector = inspector
        super.init(frame:frame)
        isHidden = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = text
        text.reader = self
        text.delegate = self
        text.isEditable = false
        text.isSelectable = true
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isVerticallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width:32,height:20)
        text.layoutManager?.allowsNonContiguousLayout = true
        text.backgroundColor = .textBackgroundColor
        codec.addItems(withTitles:TextCodec.allCases.map(\.rawValue))
        codec.target = self
        codec.action = #selector(changeCodec)
        codec.toolTip = "文本编码"
        codec.sizeToFit()
        wrap.setAccessibilityLabel("自动换行")
        wrap.controlSize = .small
        wrap.state = .on
        wrap.target = self
        wrap.action = #selector(toggleWrap)
        layoutButton.target = self
        layoutButton.action = #selector(toggleLayout)
        layoutButton.title = "排版"
        if inspector {
            points = 14
            text.textContainerInset = NSSize(width:8,height:10)
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = 6
            scroll.layer?.masksToBounds = true
            addSubview(scroll)
            NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo:leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo:trailingAnchor),scroll.topAnchor.constraint(equalTo:topAnchor),
                scroll.bottomAnchor.constraint(equalTo:bottomAnchor)])
            applyWrap()
            return
        }
        number.placeholderString = "行号或字节"
        number.widthAnchor.constraint(equalToConstant:110).isActive = true
        number.target = self
        number.action = #selector(goLine)
        jumps.addArrangedSubview(number)
        jumps.addArrangedSubview(NSButton(title:"跳到行",target:self,action:#selector(goLine)))
        jumps.addArrangedSubview(NSButton(title:"跳到字节",target:self,action:#selector(goByte)))
        let footer = NSStackView(views:[status,NSView(),jumps])
        status.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingMiddle
        status.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        search.placeholderString = "在整个文档中搜索"
        search.target = self
        search.delegate = self
        search.sendsWholeSearchString = true
        search.action = #selector(next)
        exact.state = .on
        exact.target = self
        exact.action = #selector(queryChanged)
        findAllButton.title = "查找全部"
        findAllButton.bezelStyle = .rounded
        findAllButton.target = self
        findAllButton.action = #selector(findAll)
        for v in [search,exact,NSButton(title:"上一处",target:self,action:#selector(previous)),
                  NSButton(title:"下一处",target:self,action:#selector(next)),findAllButton,
                  NSButton(title:"取消",target:self,action:#selector(cancel))] { bar.addArrangedSubview(v) }
        bar.isHidden = true
        let column = NSTableColumn(identifier:NSUserInterfaceItemIdentifier("hit"))
        column.resizingMask = .autoresizingMask
        hitsTable.addTableColumn(column)
        hitsTable.headerView = nil
        hitsTable.rowHeight = 20
        hitsTable.style = .plain
        hitsTable.usesAlternatingRowBackgroundColors = true
        hitsTable.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        hitsTable.dataSource = self
        hitsTable.delegate = self
        hitsTable.target = self
        hitsTable.action = #selector(openHit)
        hitsTable.setAccessibilityLabel("全文搜索结果")
        let hitsScroll = NSScrollView()
        hitsScroll.documentView = hitsTable
        hitsScroll.hasVerticalScroller = true
        hitsScroll.autohidesScrollers = true
        hitsScroll.borderType = .lineBorder
        hitsScroll.heightAnchor.constraint(equalToConstant:180).isActive = true
        summary.font = .systemFont(ofSize:12)
        summary.textColor = .secondaryLabelColor
        results.orientation = .vertical
        results.alignment = .leading
        results.spacing = 4
        results.addArrangedSubview(summary)
        results.addArrangedSubview(hitsScroll)
        hitsScroll.widthAnchor.constraint(equalTo:results.widthAnchor).isActive = true
        results.isHidden = true
        stopCopy.title = "停止复制"
        stopCopy.bezelStyle = .rounded
        stopCopy.controlSize = .small
        stopCopy.target = self
        stopCopy.action = #selector(cancelCopy)
        stopCopy.isHidden = true
        footer.insertArrangedSubview(stopCopy,at:1)
        let stack = NSStackView(views:[bar,results,scroll,footer])
        stack.orientation = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.edgeInsets = .init(top:6,left:12,bottom:8,right:12)
        addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo:topAnchor),stack.bottomAnchor.constraint(equalTo:bottomAnchor),
            stack.leadingAnchor.constraint(equalTo:leadingAnchor),stack.trailingAnchor.constraint(equalTo:trailingAnchor)]
            + [bar,results,scroll,footer].map { $0.widthAnchor.constraint(equalTo:widthAnchor,constant:-24) })
        applyWrap()
    }
    required init?(coder:NSCoder) { fatalError() }

    func stop() {
        if let file, let current { last = (file, current) }
        startOffset = 0
        pendingScroll = nil
        clearHits()
        cancelCopy()
        wholeSelected = false
        offsets = LineOffsets()
        revision += 1
        job?.cancel()
        job = nil
        isHidden = true
        page = nil
        hitQuery = nil
        detectedGB = false
        formatted = nil
        jumps.isHidden = false
        text.string = ""
        file = nil
        bar.isHidden = true
    }

    /// 原版：8 MiB 以内的 Markdown 默认按排版显示；恢复书签时沿用当时的编码、位置和显示方式。
    func show(_ file: ScannedFile, root: URL, resume: Resume? = nil) {
        stop()
        self.file = file
        self.root = root
        codec.selectItem(at:resume?.codec.flatMap { TextCodec.allCases.firstIndex(of:$0) } ?? 0)
        layoutButton.isEnabled = file.kind == .markdown
        layoutButton.title = "阅读排版"
        isHidden = false
        if !inspector { window?.makeFirstResponder(text) }
        if let resume {
            startOffset = min(max(0,resume.offset),max(0,(file.byteSize ?? 0)-1))
            pendingScroll = resume.scroll.isFinite ? CGFloat(max(0,resume.scroll)) : nil
        }
        let render = file.kind == .markdown && (file.byteSize ?? .max) <= 8*1048576 && resume?.rendered != false
        load(render ? .layout : .go(startOffset))
    }

    func load(_ request: Request) {
        guard let file, let root else { return }
        revision += 1
        job?.cancel()
        let ticket = revision, mode = effectiveCodec, size = points
        status.stringValue = "正在读取…"
        if case .find = request { status.stringValue = "正在查找…" }
        let offset = page?.start ?? startOffset, index = offsets
        let work = Task.detached(priority:.userInitiated) { () throws -> Output in
            let source = try TextSource(file,mode)
            switch request {
            case .go(let p): return Output(page:try source.page(at:p))
            case .line(let n): return Output(page:try source.line(n, offsets:index))
            case .previous(let end): return Output(page:try source.previous(before:end))
            case .find(let s,let back,let exact,let from):
                if back {
                    guard let match = try source.find(s,from:from,backward:true,exact:exact) else { throw ReadingError("此方向未找到匹配") }
                    return Output(page:match)
                }
                // 原版“查找下一处”到文末后从开头继续。
                guard let found = try source.findNext(s,from:from,exact:exact) else { throw ReadingError("整个文档中未找到匹配。") }
                return Output(page:found.page,notice:found.wrapped ? "已从文档开头继续" : "")
            case .match(let hit):
                var page = try source.page(at:hit.offset)
                page.highlight = NSRange(location:0,length:min(hit.units,(page.text as NSString).length))
                page.hitEnd = hit.offset + hit.length
                return Output(page:page,notice:"搜索结果 · 字节 \(hit.offset.formatted())")
            case .layout:
                let page = try source.page(at:offset)
                do {
                    let document = try MarkdownLayout(source.markdown(),file:file,root:root,size:size)
                    return Output(page:page,layout:document)
                } catch let error as ReadingError { return Output(page:page,notice:error.localizedDescription) }
            }
        }
        job = work
        Task { [weak self] in
            let result = await work.result
            guard let self, revision == ticket else { return }
            job = nil
            defer { onPresentation?() }
            switch result {
            case .failure(let error):
                status.stringValue = (error as? ReadingError)?.localizedDescription ?? "无法读取文件，请检查位置和权限"
                if let page, case .go = request { codec.selectItem(withTitle:page.codec.rawValue) }
                if inspector, page == nil { text.string = status.stringValue }
            case .success(let output):
                if mode == .auto && output.page.codec == .gb { detectedGB = true }
                switch request {
                case .find(let term,_,let exact,_): hitQuery = (term,exact)
                case .match: hitQuery = hitsQuery
                default: hitQuery = nil
                }
                wholeSelected = false
                page = output.page
                formatted = output.layout
                present(output)
                if case .previous = request { text.scrollToEndOfDocument(nil) }
            }
        }
    }

    private func present(_ output: Output) {
        let p = output.page
        layoutButton.title = formatted == nil ? "阅读排版" : "查看原文"
        wrapItem?.isHidden = formatted != nil
        jumps.isHidden = formatted != nil
        applyWrap()
        if let formatted {
            let string = NSMutableAttributedString(attributedString:formatted.displayContent)
            for (index,image) in formatted.localImages {
                let attachment = NSTextAttachment()
                let available = inspector ? max(40,scroll.contentSize.width-2*text.textContainerInset.width-12) : 500
                let scale = min(1,available/CGFloat(image.width))
                attachment.image = NSImage(cgImage:image,size:NSSize(width:CGFloat(image.width)*scale,height:CGFloat(image.height)*scale))
                string.addAttribute(.attachment,value:attachment,range:NSRange(location:index,length:1))
            }
            text.textStorage?.setAttributedString(string)
        } else {
            text.textStorage?.setAttributedString(NSAttributedString(string:p.text,attributes:[
                .font:NSFont.monospacedSystemFont(ofSize:points,weight:.regular),.foregroundColor:NSColor.labelColor]))
        }
        text.setSelectedRange(p.highlight)
        text.scrollToBeginningOfDocument(nil)
        if let y = pendingScroll {
            pendingScroll = nil
            restoreScroll(y)
        }
        status.stringValue = formatted == nil
            ? "\(p.codec.rawValue)   [\(p.start), \(p.end)) / \(p.size) 字节   \(output.notice)"
            : "\(p.codec.rawValue)   ·   Markdown"
        status.toolTip = status.stringValue
        if !inspector { window?.makeFirstResponder(text) }
    }

    /// 只排到书签位置所需的范围，不为长文档一次排完全文。
    private func restoreScroll(_ y: CGFloat) {
        guard y > 0, let manager = text.layoutManager, let container = text.textContainer else { return }
        layoutSubtreeIfNeeded()
        let height = scroll.contentView.bounds.height
        manager.ensureLayout(forBoundingRect: NSRect(x: 0, y: 0, width: container.size.width, height: y + height), in: container)
        text.sizeToFit()
        let target = min(y, max(0, text.frame.height - height))
        scroll.contentView.scroll(to: NSPoint(x: scroll.contentView.bounds.minX, y: target))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    func advance(_ down: Bool) -> Bool {
        guard let page, formatted == nil, job == nil else { return false }
        if down && text.visibleRect.maxY >= text.bounds.maxY-1 && page.end < page.size {
            load(.go(page.end)); return true
        }
        if !down && text.visibleRect.minY <= 1 && page.start > page.first {
            load(.previous(page.start)); return true
        }
        return false
    }

    private func applyWrap() {
        let enabled = wrapping || formatted != nil
        wrap.state = enabled ? .on : .off
        scroll.hasHorizontalScroller = !enabled
        text.isHorizontallyResizable = !enabled
        text.autoresizingMask = enabled ? [.width] : []
        text.setFrameSize(NSSize(width:max(1,scroll.contentSize.width),height:max(1,scroll.contentSize.height)))
        text.textContainer?.containerSize = NSSize(width:enabled ? max(1,scroll.contentSize.width-2*text.textContainerInset.width) : CGFloat.greatestFiniteMagnitude,
                                                    height:CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = enabled
    }
    @objc private func toggleWrap() {
        wrapping = wrap.state == .on
        applyWrap()
        // 原文仅有当前片段。换行改变行数，立即更新文档尺寸，滚动命令才能抵达真正的末行。
        if let container = text.textContainer {
            text.layoutManager?.ensureLayout(for:container)
            text.sizeToFit()
        }
    }
    @objc private func changeCodec() {
        detectedGB = false
        offsets = LineOffsets()
        clearHits()
        load(.go(page?.start ?? 0))
    }
    @objc func toggleLayout() { load(formatted == nil ? .layout : .go(page?.start ?? 0)) }
    /// 原版阅读工具“向上翻页”“向下翻页”：与上下键相同，每次翻九成屏，到片段边缘时接着读取相邻部分。
    @objc func pageButtons(_ sender: NSToolbarItemGroup) { text.page(sender.selectedIndex == 1) }

    @objc func showSearch() { bar.isHidden = false; window?.makeFirstResponder(search) }
    @objc private func cancel() {
        // 原版“停止查找”：查找全部进行中时只停止，保留已找到的结果。
        if let job = findAllJob {
            job.cancel()
            findAllJob = nil
            findAllTicket += 1
            summary.stringValue = "已停止，保留 \(hits.count.formatted()) 处匹配，未遍历完整文档。"
            findAllButton.isEnabled = true
            return
        }
        clearHits()
        revision += 1
        job?.cancel()
        job = nil
        bar.isHidden = true
        if !inspector { window?.makeFirstResponder(text) }
        if formatted != nil { status.stringValue = "Markdown" }
        else if let page { status.stringValue = "\(page.codec.rawValue)   [\(page.start), \(page.end)) / \(page.size) 字节" }
    }
    @objc private func goLine() { load(.line(Int64(number.stringValue) ?? -1)) }
    @objc private func goByte() { load(.go(Int64(number.stringValue) ?? -1)) }
    @objc private func next() { find(false) }
    @objc private func previous() { find(true) }
    func find(_ backward: Bool) {
        guard let page else { return }
        let value = search.stringValue
        let sensitive = exact.state == .on
        let continuing = hitQuery?.term == value && hitQuery?.exact == sensitive && page.hitEnd != nil
        let from: Int64
        if backward {
            from = continuing ? page.start : (page.start == page.first ? page.size : page.end)
        } else {
            from = continuing ? (page.hitEnd ?? page.start) : page.start
        }
        load(.find(value,backward,sensitive,from))
    }
    @objc private func queryChanged() {
        if let hitsQuery, hitsQuery.term == search.stringValue && hitsQuery.exact == (exact.state == .on) { return }
        clearHits()
    }
    func controlTextDidChange(_ notification: Notification) { queryChanged() }

    private func clearHits() {
        findAllJob?.cancel()
        findAllJob = nil
        findAllTicket += 1
        hits = []
        hitsQuery = nil
        hitsTable.reloadData()
        summary.stringValue = ""
        results.isHidden = true
        findAllButton.isEnabled = true
    }

    @objc func findAll() {
        guard let file, page != nil, !search.stringValue.isEmpty else { return }
        clearHits()
        let term = search.stringValue, sensitive = exact.state == .on, mode = effectiveCodec
        findAllTicket += 1
        let ticket = findAllTicket
        hitsQuery = (term,sensitive)
        results.isHidden = false
        findAllButton.isEnabled = false
        summary.stringValue = "正在搜索整个文档…"
        let limit = Self.hitLimit
        findAllJob = Task.detached(priority:.userInitiated) { [weak self] in
            var found = 0, cursor: Int64 = 0, batch: [TextMatch] = [], last = ContinuousClock.now
            do {
                let source = try TextSource(file,mode)
                while true {
                    let (more,next) = try source.matches(term,from:cursor,exact:sensitive,room:limit-found)
                    found += more.count
                    batch += more
                    cursor = next
                    let limited = found >= limit, done = limited || next >= source.size
                    if done || ContinuousClock.now - last >= .milliseconds(100) {
                        let ready = batch, scanned = next
                        batch = []
                        last = .now
                        let end: FindAllEnd? = done ? (limited ? .limited : .complete) : nil
                        await MainActor.run { self?.receive(ready,ticket:ticket,scanned:scanned,end:end) }
                    }
                    if done { return }
                }
            } catch is CancellationError {
            } catch {
                let message = (error as? ReadingError)?.localizedDescription ?? "无法读取文件，请检查位置和权限"
                await MainActor.run { self?.receive([],ticket:ticket,scanned:0,end:.failed(message)) }
            }
        }
    }

    enum FindAllEnd: Sendable { case complete, limited, failed(String) }

    private func receive(_ more: [TextMatch], ticket: Int, scanned: Int64, end: FindAllEnd?) {
        guard ticket == findAllTicket else { return }
        hits += more
        if !more.isEmpty { hitsTable.noteNumberOfRowsChanged() }
        let count = hits.count.formatted()
        switch end {
        case nil: summary.stringValue = "已找到 \(count) 处 · 已扫描 \(ByteCountFormatter.string(fromByteCount:scanned,countStyle:.file))"
        case .complete: summary.stringValue = "全文搜索完成 · \(count) 处匹配。"
        case .limited: summary.stringValue = "已显示 \(count) 处，达到展示上限，尚未遍历完整文档。"
        case .failed(let message): summary.stringValue = "查找失败：" + message
        }
        if end != nil {
            findAllJob = nil
            findAllButton.isEnabled = true
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { hits.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("hitCell")
        let cell = tableView.makeView(withIdentifier:id,owner:self) as? NSTextField ?? {
            let label = NSTextField(labelWithString:"")
            label.identifier = id
            label.lineBreakMode = .byTruncatingTail
            label.font = .monospacedDigitSystemFont(ofSize:12,weight:.regular)
            return label
        }()
        guard hits.indices.contains(row) else { return cell }
        let hit = hits[row]
        let preview = hit.preview.replacingOccurrences(of:"\r",with:" ").replacingOccurrences(of:"\n",with:" ")
        cell.stringValue = "字节 \(hit.offset.formatted()) · \(preview)"
        return cell
    }

    @objc private func openHit() {
        let row = hitsTable.clickedRow >= 0 ? hitsTable.clickedRow : hitsTable.selectedRow
        guard hits.indices.contains(row) else { return }
        openMatch(hits[row])
    }

    func openMatch(_ hit: TextMatch) { load(.match(hit)) }

    /// 原文只有当前片段时才按整个文档复制；片段已是全文或在排版状态时，系统拷贝即可。
    func selectedWholeDocument() {
        guard formatted == nil, let page, page.start > page.first || page.end < page.size else { return }
        wholeSelected = true
        status.stringValue = "已选择整个文档。最多可复制约 800 万个字符；内容过多时请分段复制。"
    }

    func textViewDidChangeSelection(_ notification: Notification) { wholeSelected = false }

    func copyWholeDocument() -> Bool {
        guard wholeSelected, let file else { return false }
        cancelCopy()
        copyTicket += 1
        let ticket = copyTicket, mode = effectiveCodec
        status.stringValue = "正在复制全文…"
        stopCopy.isHidden = false
        copyJob = Task.detached(priority:.userInitiated) { [weak self] in
            let result: Result<String,Error>
            do {
                let source = try TextSource(file,mode)
                var last = ContinuousClock.now
                let text = try source.document { bytes in
                    guard ContinuousClock.now - last >= .milliseconds(150) else { return }
                    last = .now
                    Task { @MainActor in self?.copyProgress(bytes,ticket:ticket) }
                }
                result = .success(text)
            } catch { result = .failure(error) }
            if Task.isCancelled { return }
            await MainActor.run { self?.copied(result,ticket:ticket) }
        }
        return true
    }

    private func copyProgress(_ bytes: Int64, ticket: Int) {
        guard ticket == copyTicket, copyJob != nil else { return }
        status.stringValue = "正在复制 · 已读取 \(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file))"
    }

    private func copied(_ result: Result<String,Error>, ticket: Int) {
        guard ticket == copyTicket else { return }
        copyJob = nil
        copyTicket += 1
        stopCopy.isHidden = true
        switch result {
        case .success(let text) where text.isEmpty: status.stringValue = "请选择要复制的文字。"
        case .success(let text):
            let board = owner?.host?.fileActions.pasteboard ?? .general
            board.clearContents()
            board.setString(text,forType:.string)
            status.stringValue = "已复制 \(text.utf16.count.formatted()) 个字符。"
        case .failure(let error as ReadingError): status.stringValue = "无法复制：" + (error.errorDescription ?? "")
        case .failure(is CancellationError): status.stringValue = "复制已停止，剪贴板未更改。"
        case .failure: status.stringValue = "无法复制：无法读取文件，请检查位置和权限"
        }
    }

    @objc func cancelCopy() {
        guard let job = copyJob else { return }
        job.cancel()
        copyJob = nil
        copyTicket += 1
        stopCopy.isHidden = true
        status.stringValue = "复制已停止，剪贴板未更改。"
    }

    @objc func smaller() { resize(-1) }
    @objc func larger() { resize(1) }
    private func resize(_ delta: CGFloat) {
        points = min(32,max(12,points+delta))
        if formatted != nil {
            if inspector { pendingScroll = text.visibleRect.minY }
            load(.layout)
        }
        else { text.font = .monospacedSystemFont(ofSize:points,weight:.regular) }
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = link as? URL, let safe = MarkdownLayout.external(url.absoluteString) { NSWorkspace.shared.open(safe) }
        return true
    }
}
