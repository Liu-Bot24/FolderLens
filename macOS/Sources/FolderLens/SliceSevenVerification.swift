import AppKit
import FolderLensCore
import Synchronization

private final class NetworkTripwire: URLProtocol, @unchecked Sendable {
    static let requests = Atomic<Int>(0)
    override class func canInit(with request: URLRequest) -> Bool {
        guard ["http","https","folderlens-verification"].contains(request.url?.scheme ?? "") else { return false }
        requests.wrappingAdd(1,ordering:.relaxed)
        return true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self,didFailWithError:URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

extension VerificationRunner {
    static func sliceSeven(_ options: Options,_ r: Recorder,_ w: MainWindowController) async throws {
        if options.scenario == "group-million" { try await groupMillion(r,w); return }
        guard let root = options.root, let window = w.window else { throw VerificationError("无窗口或夹具") }
        let b = w.browser, g = w.grid, reader = w.viewer.reader
        if options.scenario == "grouping" { try await grouping(root,r,w); return }
        w.category(options.scenario == "advanced" ? .all : .text)
        b.open(root)
        try await waitUntil("扫描",timeout:.seconds(20)) { b.hasSummary }
        if options.scenario == "advanced" { try await advanced(r,w); return }
        let files = try await rows(w)
        func open(_ name: String) async throws {
            guard let i = files.firstIndex(where:{ $0.name == name }) else { throw VerificationError("缺少 "+name) }
            g.select(index:i)
            try await waitUntil("检查器",timeout:.seconds(5)) { !w.preview.isLoading && !w.preview.reader.isHidden && w.preview.reader.page != nil }
            g.openImage?(i)
            try await waitUntil("阅读器",timeout:.seconds(5)) { reader.page != nil && w.viewing }
            try r.check("工具栏 "+name,window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "编码" } == true)
            try r.check("阅读器显示编码、隐藏网格工具 "+name,
                        window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "编码" && !$0.isHidden } == true &&
                        window.toolbar?.items.contains { $0 === w.modes || $0 === w.filterItem } == false &&
                        window.toolbar?.items.contains { $0.itemIdentifier.rawValue == "viewerBack" && !$0.isHidden } == true)
        }
        if options.scenario == "reading" {
            try await reading(files,r)
            try await open("utf8.txt")
            try r.check("检查器显示开头",w.preview.reader.text.string.hasPrefix("aaa"))
            try r.check("首块",reader.page?.end == 32767 && reader.text.isSelectable)
            try r.check("原文换行开关",reader.wrapItem?.isHidden == false && reader.wrap.state == .on && !reader.jumps.isHidden)
            // 原版阅读工具的“向上翻页”“向下翻页”按钮，与上下键相同。
            let pager = window.toolbar?.items.first { $0.itemIdentifier.rawValue == "翻页" } as? NSToolbarItemGroup
            try r.check("翻页按钮",pager?.subitems.map(\.label) == ["向上翻页","向下翻页"] && pager?.target === reader &&
                        pager?.action == #selector(ReaderPane.pageButtons(_:)))
            let top = reader.text.visibleRect.minY
            reader.text.page(true)
            let paged = reader.text.visibleRect.minY
            reader.text.page(false)
            try r.check("向下再向上翻页",paged > top && abs(reader.text.visibleRect.minY - top) < 1,"\(top) \(paged)")
            reader.wrap.performClick(nil)
            try r.check("关闭自动换行",reader.wrap.state == .off && reader.scroll.hasHorizontalScroller &&
                        reader.text.textContainer?.widthTracksTextView == false)
            try await r.snapshot("wrap-off",window.contentView?.superview)
            reader.wrap.performClick(nil)
            try r.check("恢复自动换行",reader.wrap.state == .on && !reader.scroll.hasHorizontalScroller &&
                        reader.text.textContainer?.widthTracksTextView == true)
            reader.text.scrollToEndOfDocument(nil)
            try r.check("滚动到末尾",reader.advance(true),"可见 \(reader.text.visibleRect) 文档 \(reader.text.bounds)")
            try await waitUntil("下一块",timeout:.seconds(5)) { reader.page?.start == 32767 }
            try r.check("下一块完整",reader.text.string.hasPrefix("😀中"))
            reader.search.stringValue = "第二行"
            reader.find(true)
            try await waitUntil("当前块内反向命中",timeout:.seconds(5)) { reader.page?.hitEnd != nil }
            try r.check("反向查找包含当前块",reader.text.string.hasPrefix("第二行"))
            reader.load(.go(0))
            try await waitUntil("回到文件开头",timeout:.seconds(5)) { reader.page?.start == 0 }
            reader.search.stringValue = "aaa"
            reader.find(false)
            try await waitUntil("命中文件开头",timeout:.seconds(5)) { reader.page?.hitEnd == 3 }
            reader.search.stringValue = "Tail"
            reader.find(true)
            try await waitUntil("换词后反向查找",timeout:.seconds(5)) { reader.text.string == "Tail" }
            try r.check("换词后从末尾查找",reader.page?.hitEnd == reader.page?.size)
            reader.find(true)
            try await waitUntil("同词不重复命中",timeout:.seconds(5)) { reader.status.stringValue.contains("未找到") }
            reader.load(.go(0))
            reader.load(.line(2))
            try await waitUntil("代次",timeout:.seconds(5)) { reader.text.string.hasPrefix("第二行") }
            try await r.snapshot("reading",window.contentView?.superview)
            // 原版“查找全部”：到展示上限即止；列出匹配，点按跳到该处并选中。
            try r.check("默认区分大小写",reader.exact.state == .on)
            reader.search.stringValue = "aaa"
            reader.findAll()
            try await waitUntil("查找全部到上限",timeout:.seconds(10)) { !reader.findingAll }
            try r.check("查找全部到展示上限即止",reader.hits.count == ReaderPane.hitLimit &&
                        reader.summary.stringValue.contains("上限"),reader.summary.stringValue)
            reader.search.stringValue = "第二行"
            reader.findAll()
            try await waitUntil("查找全部完成",timeout:.seconds(10)) { !reader.findingAll }
            try r.check("查找全部列出匹配",reader.hits.map(\.offset) == [32779] &&
                        reader.summary.stringValue.contains("完成"),reader.summary.stringValue)
            if let hit = reader.hits.first {
                reader.openMatch(hit)
                try await waitUntil("跳到搜索结果",timeout:.seconds(5)) { !reader.loading && reader.page?.start == hit.offset }
                try r.check("选中匹配文字",reader.text.selectedRange() == NSRange(location:0,length:3))
            }
            // 原版“查找下一处”到文末后从开头继续。
            reader.load(.go(0))
            try await waitUntil("回到开头",timeout:.seconds(5)) { reader.page?.start == 0 }
            reader.search.stringValue = "End"
            reader.find(false)
            try await waitUntil("查找下一处",timeout:.seconds(5)) { reader.page?.hitEnd == 32777 }
            reader.find(false)
            try await waitUntil("从开头继续",timeout:.seconds(5)) { reader.status.stringValue.contains("已从文档开头继续") }
            try r.check("回到同一处匹配",reader.page?.hitEnd == 32777)
            // 原版全选文档后拷贝：读出整个文档，而不只是当前片段。
            reader.load(.go(0))
            try await waitUntil("首块",timeout:.seconds(5)) { reader.page?.start == 0 && reader.page?.end == 32767 }
            window.makeFirstResponder(reader.text)
            reader.text.selectAll(nil)
            try r.check("全选整个文档",reader.wholeSelected)
            let board = w.fileActions.pasteboard
            board.clearContents()
            reader.text.copy(nil)
            try await waitUntil("复制全文",timeout:.seconds(10)) { !reader.copying }
            let copied = board.string(forType:.string) ?? ""
            try r.check("复制整个文档",copied.hasPrefix("aaa") && copied.hasSuffix("Tail") && copied.utf8.count == 32793 &&
                        reader.status.stringValue.hasPrefix("已复制"),reader.status.stringValue)
            w.exitViewer()
            try await open("gb-cn.txt")
            try r.check("自动回退跨请求保持",reader.codec.indexOfSelectedItem == 0 && reader.effectiveCodec == .gb)
            reader.load(.go(32767))
            try await waitUntil("回退后跳转",timeout:.seconds(5)) { reader.page?.start == 32767 }
            reader.load(.previous(32767))
            try await waitUntil("回退后向上翻页",timeout:.seconds(5)) { reader.page?.start == 0 }
            try r.check("回退后向上没有漏字节",reader.page?.end == 32767 && reader.effectiveCodec == .gb)
            w.exitViewer()
            // 原版阅读书签：保存视图记下位置和手选编码；恢复视图后再读同一文件，从原处继续。
            try await open("gb-cn.txt")
            guard let gbIndex = TextCodec.allCases.firstIndex(of:.gb) else { throw VerificationError("缺少编码") }
            reader.codec.selectItem(at:gbIndex)
            reader.load(.go(32767))
            try await waitUntil("书签位置",timeout:.seconds(5)) { reader.page?.start == 32767 }
            let ui = w.libraryUI
            let before = ui.items.views.count
            try await ui.save("阅读书签")
            try await waitUntil("书签视图",timeout:.seconds(5)) { ui.items.views.count == before + 1 }
            guard let view = ui.items.views.first(where: { $0.name == "阅读书签" }) else { throw VerificationError("缺少书签视图") }
            let saved = try await ui.work { db in try JSONDecoder().decode(SavedBrowser.self, from: db.load(view.id) ?? Data()) }
            try r.check("视图保存阅读位置和编码",saved.reading?.offset == 32767 && saved.reading?.codec == TextCodec.gb.rawValue &&
                        saved.reading?.rendered == false,String(describing:saved.reading))
            w.exitViewer()
            try await open("utf8.txt")
            w.exitViewer()
            try await waitUntil("回到列表",timeout:.seconds(8)) { !w.viewing && !w.exitingViewer && !w.transitioning }
            ui.openView(view.id)
            try await waitUntil("恢复书签视图",timeout:.seconds(10)) { !ui.restoring && w.viewer.pendingReading != nil }
            try await open("gb-cn.txt")
            try await waitUntil("从书签继续",timeout:.seconds(5)) { reader.page?.start == 32767 }
            try r.check("恢复手选编码",reader.codec.indexOfSelectedItem == gbIndex && reader.effectiveCodec == .gb)
            try r.check("书签只用一次",w.viewer.pendingReading == nil)
            w.exitViewer()
            try await open("README")
            try r.check("新文件重新检测",reader.effectiveCodec == .auto && reader.page?.codec == .utf8)
            w.exitViewer()
            // 原版列表中按回车直接全屏查看（ToggleBrowser → EnterFullScreen），Esc 回到列表
            try await waitUntil("回到列表",timeout:.seconds(8)) { !w.viewing && !w.exitingViewer && !w.transitioning }
            guard let enter = files.firstIndex(where:{ $0.name == "utf8.txt" }) else { throw VerificationError("缺少 utf8.txt") }
            g.select(index:enter)
            try await waitUntil("检查器",timeout:.seconds(5)) { !w.preview.isLoading }
            g.enterFullScreen?(enter)
            try await waitUntil("回车全屏阅读",timeout:.seconds(10)) {
                w.viewing && reader.page != nil && !w.transitioning && window.styleMask.contains(.fullScreen)
            }
            try r.check("回车全屏阅读",w.viewing && w.viewer.reading && window.styleMask.contains(.fullScreen))
            w.exitViewer()
            try await waitUntil("Esc 回列表并退出全屏",timeout:.seconds(10)) {
                !w.viewing && !w.exitingViewer && !w.transitioning && !window.styleMask.contains(.fullScreen)
            }
            try r.check("回列表保留选择",g.previewID == b.results.id(at:enter))
            return
        }
        try r.check("网络请求拦截器",URLProtocol.registerClass(NetworkTripwire.self))
        defer { URLProtocol.unregisterClass(NetworkTripwire.self) }
        // 即使注册失效，此私有协议也没有网络传输实现。另直接测试两种网页协议的判定。
        var intercepted = false
        do { _ = try await URLSession.shared.data(from:URL(string:"folderlens-verification://local/probe")!) }
        catch let error as URLError { intercepted = error.code == .notConnectedToInternet }
        try r.check("共享会话反例已截获",intercepted && NetworkTripwire.requests.load(ordering:.relaxed) > 0)
        for scheme in ["http","https"] {
            let probe = URLRequest(url:URL(string:scheme+"://example.invalid/tracker.png")!)
            let before = NetworkTripwire.requests.load(ordering:.relaxed)
            try r.check(scheme+" 拦截计数",NetworkTripwire.canInit(with:probe) &&
                        NetworkTripwire.requests.load(ordering:.relaxed) > before)
        }
        r.metric("tripwireSelfTest",NetworkTripwire.requests.exchange(0,ordering:.relaxed))
        try await open("sample.md")
        try await waitUntil("Markdown 默认排版",timeout:.seconds(10)) { reader.formatted != nil }
        try r.check("Markdown 默认按排版显示",reader.layoutButton.title == "查看原文")
        guard let rendered = reader.formatted else { throw VerificationError("排版缺失") }
        let s = rendered.content.string
        let font = rendered.content.attribute(.font,at:0,effectiveRange:nil) as? NSFont
        let code = (s as NSString).range(of:"let answer")
        try r.check("原生标题、任务、表格", (font?.pointSize ?? 0) > 16 && s.contains("☑") && s.contains("☐") && s.contains("格式\t状态"))
        try r.check("代码等宽",code.location != NSNotFound && (rendered.content.attribute(.font,at:code.location,effectiveRange:nil) as? NSFont)?.isFixedPitch == true)
        try r.check("排版隐藏原文控件",reader.jumps.isHidden && reader.wrapItem?.isHidden == true &&
                    !reader.status.stringValue.contains("字节"))
        try r.check("仅根内本地图",rendered.localImages.count == 1 && rendered.blockedImages == 3)
        try r.check("脚本仅为文字",s.contains("<script>document.title='executed'</script>") && window.title == "sample.md")
        for name in [NSAppearance.Name.aqua,.darkAqua] {
            window.appearance = NSAppearance(named:name)
            try await Task.sleep(for:.milliseconds(180))
            try checkTable(reader,r,name)
            try await r.snapshot(name == .aqua ? "light" : "dark",window.contentView?.superview)
        }
        r.metric("httpRequests",NetworkTripwire.requests.load(ordering:.relaxed))
        try r.check("无 HTTP 请求",NetworkTripwire.requests.load(ordering:.relaxed) == 0)
        reader.toggleLayout()
        try await waitUntil("原文",timeout:.seconds(5)) { reader.text.string.hasPrefix("# 阅读测试") }
        try r.check("原文恢复跳转和开关",!reader.jumps.isHidden && reader.wrapItem?.isHidden == false &&
                    reader.status.stringValue.contains("字节"))
        w.exitViewer()
        // 从已全屏的浏览器进入阅读，再从窗口阅读进入全屏。
        func full(_ value:Bool) async throws {
            window.toggleFullScreen(nil)
            try await waitUntil("阅读全屏切换",timeout:.seconds(9)) {
                !w.transitioning && window.styleMask.contains(.fullScreen) == value
            }
        }
        for already in [true,false] {
            if already { try await full(true) }
            try await open("sample.md")
            if !already { try await full(true) }
            let items = window.toolbar?.items.filter { !$0.isHidden }.map { $0.itemIdentifier.rawValue } ?? []
            try r.check("阅读全屏保留编码和返回入口 \(already)",window.toolbar?.isVisible == true &&
                        items.contains("viewerBack") && items.contains("编码") && w.viewer.operationFile == w.viewer.current)
            try await full(false)
            w.exitViewer()
        }
        for name in ["oversize.md","lines.md"] {
            try await open(name)
            reader.toggleLayout()
            try await waitUntil("超限",timeout:.seconds(5)) { reader.status.stringValue.contains("仅显示原文") }
            try r.check(name+" 降级",reader.formatted == nil && !reader.text.string.isEmpty)
            w.exitViewer()
        }
    }

    private static func checkTable(_ reader: ReaderPane,_ r: Recorder,_ appearance: NSAppearance.Name) throws {
        guard let storage = reader.text.textStorage else { throw VerificationError("富文本缺失") }
        func cell(_ value: String) throws -> (NSTextTableBlock, NSFont) {
            let index = (storage.string as NSString).range(of:value).location
            guard index != NSNotFound,
                  let style = storage.attribute(.paragraphStyle,at:index,effectiveRange:nil) as? NSParagraphStyle,
                  let block = style.textBlocks.first as? NSTextTableBlock,
                  let font = storage.attribute(.font,at:index,effectiveRange:nil) as? NSFont else {
                throw VerificationError("缺少表格单元格 "+value)
            }
            return (block,font)
        }
        let (heading,headFont) = try cell("格式"), (body,font) = try cell("正常")
        let offset = (storage.string as NSString).range(of:"let answer").location
        guard offset != NSNotFound, let paragraph = storage.attribute(.paragraphStyle,at:offset,effectiveRange:nil) as? NSParagraphStyle,
              let code = paragraph.textBlocks.first as? NSTextTableBlock,
              let layout = reader.text.layoutManager, let container = reader.text.textContainer else {
            throw VerificationError("缺少代码块")
        }
        layout.ensureLayout(for:container)
        func glyphs(_ value:String) -> NSRect {
            let range = (storage.string as NSString).range(of:value)
            return layout.boundingRect(forGlyphRange:layout.glyphRange(forCharacterRange:range,actualCharacterRange:nil),in:container)
        }
        let line = glyphs("let answer = 42"), column = glyphs("UTF-8")
        let link = glyphs("示例链接")
        let before = line.minY-column.maxY, after = link.minY-line.maxY
        r.metric("tableToCode."+appearance.rawValue,Double(before))
        r.metric("codeToLink."+appearance.rawValue,Double(after))
        try r.check("表格、代码和后续链接均有外部间距 "+appearance.rawValue,
                    before >= 29 && after >= 20,"\(before) / \(after)")
        try r.check("样例代码横排且与表格实际分离 "+appearance.rawValue,
                    line.width > 90 && line.height < 36 && line.minY-column.maxY > 16 &&
                    abs(line.minX-column.minX) < 5,"代码 \(line)，表格 \(column)")
        try r.check("代码和表格对齐、间距、内边距 "+appearance.rawValue,
                    code.table.width(for:.margin,edge:.minX) == heading.table.width(for:.margin,edge:.minX) &&
                    code.width(for:.padding,edge:.minX) >= 8 && code.width(for:.padding,edge:.minY) >= 8 &&
                    code.table.width(for:.margin,edge:.minY) + heading.table.width(for:.margin,edge:.maxY) >= 12)
        try r.check("表头、列线和留白 \(appearance.rawValue)",heading.table === body.table &&
            heading.startingRow == 0 && heading.startingColumn == 0 && body.startingRow == 1 && body.startingColumn == 1 &&
            NSFontManager.shared.weight(of:headFont) > NSFontManager.shared.weight(of:font) &&
            heading.backgroundColor != nil && body.backgroundColor == nil &&
            body.width(for:.border,edge:.minX) > 0 && body.width(for:.padding,edge:.minY) >= 6 &&
            body.borderColor(for:.minX) != nil)
    }

    private static func reading(_ files: [ScannedFile],_ r: Recorder) async throws {
        let cases: [(String,TextCodec,Int64,String)] = [
            ("utf8",.utf8,32767,"😀中"),("utf8-cn",.utf8,32766,"中😀"),("bom",.utf8,32770,"😀中"),
            ("le",.le,32768,"😀中"),("be",.be,32768,"😀中"),("gb",.gb,32765,"😀中"),("gb-cn",.gb,32767,"中😀")]
        for (name,codec,edge,marker) in cases {
            guard let file = files.first(where:{ $0.name == name+".txt" }) else { throw VerificationError(name) }
            let valid = try await Task.detached {
                for mode in [TextCodec.auto,codec] {
                    let source = try TextSource(file,mode)
                    let a = try source.page(), b = try source.page(at:a.end)
                    let back = try source.previous(before:a.end)
                    let wide = codec == .le || codec == .be
                    let term = "a"+marker+"end"
                    let hit = try source.find(term,from:0,backward:false,exact:false)
                    let prev = try source.find(term,from:source.size,backward:true,exact:false)
                    let miss = try source.find(term,from:0,backward:false,exact:true)
                    let line = try source.line(2)
                    let expected = edge+(wide ? 16 : codec == .gb ? 11 : 12)
                    guard a.codec == codec, a.end == edge, a.text.allSatisfy({ $0 == "a" }),
                          b.text == marker+"End\r\n第二行\nTail", b.end == source.size,
                          back.text == a.text, back.start == source.first,
                          hit?.start == edge-(wide ? 2 : 1),prev?.start == hit?.start,miss == nil,
                          hit?.hitEnd == expected-(wide ? 4 : 2),
                          line.start == expected,line.text.hasPrefix("第二行") else { return false }
                    for j in 0..<(marker.hasPrefix("😀") ? 4 : codec == .gb ? 2 : 3) {
                        if try source.page(at:edge+Int64(j)).start != edge { return false }
                    }
                }
                return true
            }.value
            try r.check(name+" 自动、手动、边界、行号、双向查找",valid)
        }
        guard let large = files.first(where:{ $0.name == "large.txt" }),
              let binary = files.first(where:{ $0.name == "binary.txt" }) else { throw VerificationError("缺少大文件或二进制文件") }
        try r.check("无扩展名",files.contains { $0.name == "README" && $0.kind == .text })
        let negative = await Task.detached { (try? TextSource(binary).page()) == nil }.value
        try r.check("拒绝二进制",negative)
        let start = try residentMiB()
        var peak = start
        let sample = Task {
            while !Task.isCancelled {
                if let rss = try? residentMiB() { peak = max(peak,rss) }
                try? await Task.sleep(for:.milliseconds(10))
            }
        }
        defer { sample.cancel() }
        let tail = try await Task.detached {
            let source = try TextSource(large)
            return try source.find("Tail",from:0,backward:false,exact:true)
        }.value
        peak = max(peak,try residentMiB())
        r.metric("rssBeforeMiB",start)
        r.metric("rssPeakMiB",peak)
        r.metric("rssGrowthMiB",peak-start)
        try r.check("2 GiB 扫至末尾且增长小于 64 MiB",tail?.start == 2147483644 && peak-start < 64)
        let task = Task.detached { try TextSource(large).find("missing",from:0,backward:false,exact:true) }
        try await Task.sleep(for:.milliseconds(10))
        task.cancel()
        do { _ = try await task.value; throw VerificationError("取消失败") }
        catch is CancellationError { try r.check("取消查找",true) }
    }

    private static func advanced(_ r: Recorder,_ w: MainWindowController) async throws {
        let b = w.browser
        func query(_ filters: [FilterField:Bounds]) async throws {
            var q = b.query
            q.filter.advanced = filters
            b.change(q)
            try await waitUntil("元数据",timeout:.seconds(30)) { !b.queryChanged }
        }
        try await query([.width:Bounds(320,320),.height:Bounds(180,180),.long:Bounds(320,320),
                         .short:Bounds(180,180),.pixels:Bounds(57600,57600),.ratio:Bounds(1.7,1.8,choices:["横向"])])
        try r.check("尺寸、比例与未知",try await rows(w).contains { $0.name == "02-image.png" } && b.counts.unknownMetadata > 0)
        try await query([.fps:Bounds(24,24),.duration:Bounds(7990,8100),.video:Bounds(choices:["H.264","HEVC"]),.audio:Bounds(choices:["AAC"])])
        try r.check("媒体",try await rows(w).contains { $0.name == "01-video.mp4" })
        let old = b.query
        w.openFilter()
        guard let panel = w.popover.contentViewController as? FilterPanel else { throw VerificationError("筛选面板") }
        panel.toggleMore(NSButton())
        panel.advanced.fields[.width]?.0.stringValue = "99"
        panel.advanced.fields[.width]?.1.stringValue = "10"
        panel.applyFilter()
        try r.check("拒绝非法范围",b.query == old && !panel.message.stringValue.isEmpty)
        try await r.snapshot("advanced",panel.view)
        w.popover.close()
        try await query([.shot:Bounds(0,nil)])
        try r.check("缺少拍摄时间不代填",b.results.count == 0 && b.counts.unknownMetadata == b.counts.total && w.grid.statusText.contains("缺少所需元数据"))
        try await query([.created:Bounds(0,Date().timeIntervalSince1970+86400)])
        try r.check("创建日期",b.results.count == b.counts.total && b.results.count > 0)

        // 原版筛选面板的 RAW 与动图选择，以及待判定视图。
        try await query([:])
        try await waitUntil("上一个筛选面板已关闭",timeout:.seconds(3)) { !w.popover.isShown }
        w.openFilter()
        guard let quick = w.popover.contentViewController as? FilterPanel else { throw VerificationError("筛选面板") }
        quick.raw.selectItem(at:2)
        quick.motion.selectItem(at:1)
        quick.applyFilter()
        try await waitUntil("RAW 与动图",timeout:.seconds(30)) { !b.queryChanged }
        // 应用后筛选面板随关闭动画收起。
        try await waitUntil("应用后关闭筛选面板",timeout:.seconds(3)) { !w.popover.isShown }
        try r.check("面板写入 RAW 和动图",b.query.filter.raw == .exclude && b.query.filter.motion == .still &&
                    !w.popover.isShown && w.filterItem.label == "已筛选",
                    "raw=\(String(describing:b.query.filter.raw)) motion=\(String(describing:b.query.filter.motion)) " +
                    "shown=\(w.popover.isShown) message=\(quick.message.stringValue) label=\(w.filterItem.label)")
        let stills = try await rows(w)
        try r.check("排除 RAW 和动图",!stills.isEmpty && stills.allSatisfy { $0.kind != .raw && FolderLensCore.Category.images.includes($0.kind) })
        var pending = b.query
        pending.filter = BasicFilter()
        pending.filter.advanced = [.shot:Bounds(0,nil)]
        pending.filter.pendingOnly = true
        b.change(pending)
        try await waitUntil("待判定",timeout:.seconds(30)) { !b.queryChanged }
        try r.check("仅显示尚未判定的文件",b.results.count == b.counts.total && b.results.count > 0 && w.grid.statusText.contains("尚未判定"))

        // 原版详情列：尺寸和时长按需读取。尺寸列在图片、视频和图片 + 视频中默认显示（DetailColumnDefaults）。
        w.category(.images)
        try await waitUntil("图片分类",timeout:.seconds(10)) { !b.queryChanged && b.query.category == .images }
        var plain = b.query
        plain.filter = BasicFilter()
        plain.search = "02-image"
        b.change(plain)
        try await waitUntil("单个图片",timeout:.seconds(10)) { !b.queryChanged && b.results.count == 1 }
        w.showDetails()
        guard let column = w.grid.table.tableColumns.firstIndex(where: { $0.identifier.rawValue == Catalog.Sort.pixels.rawValue }) else {
            throw VerificationError("缺少尺寸列")
        }
        try await waitUntil("尺寸列",timeout:.seconds(10)) {
            (w.grid.table.view(atColumn:column,row:0,makeIfNecessary:false) as? DetailCell)?.textField?.stringValue == "320 × 180"
        }
        try r.check("详情尺寸列",w.grid.table.tableColumns[column].title == "尺寸" && !w.grid.table.tableColumns[column].isHidden)
        plain.search = ""
        b.change(plain)
        w.showGrid()
    }

    private static func grouping(_ root: URL,_ r: Recorder,_ w: MainWindowController) async throws {
        let b = w.browser, g = w.grid
        w.category(.all)
        w.showGrid()
        var q = b.query
        q.grouping = FolderGrouping()
        b.change(q)
        var selected: Int64?
        var anchor: Int64?
        var offset: CGFloat = 0
        var pendingNotice = false
        b.onScanStateChanged { [weak b,weak g] in
            guard let b,let g,b.isScanning,b.results.count > 0,selected == nil else { return }
            let position = min(100,b.results.count-1)
            g.jump(to:position)
            selected = b.results.id(at:position)
            g.select(index:position)
            anchor = g.firstVisible.flatMap(b.results.id)
            offset = g.visibleOffset
            pendingNotice = g.statusText.contains("分组顺序尚未确定")
        }
        b.open(root)
        try await waitUntil("分组完成",timeout:.seconds(30)) { b.hasSummary && g.settled }
        try r.check("扫描中可选，按 ID 保持",selected != nil && selected == g.previewID && g.selected.first.flatMap(b.results.id) == selected)
        try r.check("扫描中提示",pendingNotice)
        guard let anchor, let index = b.results.index(of:anchor), let frame = g.frame(at:index) else {
            throw VerificationError("分组锚点丢失")
        }
        let drift = g.document.visibleRect.minY-frame.minY-offset
        r.metric("anchorDrift",Double(drift))
        try r.check("扫描锚点保持",abs(drift) < 2,
                    "anchor \(anchor) ordinal \(index) selected \(g.selected) y \(g.document.visibleRect.minY) frame \(frame) offset \(offset)")
        try r.check("全部层级",b.results.folders.count > 10 && b.results.folders.contains { $0.path.isEmpty })
        for details in [false,true] {
            g.switchView(details:details)
            g.jump(to:0)
            try await waitUntil("固定首组",timeout:.seconds(3)) { g.pinned.tag == 0 }
            if !details {
                g.collectionView.scroll(NSPoint(x:0,y:-g.scrollView.contentView.contentInsets.top))
                g.collectionView.layoutSubtreeIfNeeded()
                try await Task.sleep(for:.milliseconds(150))
                let headers = g.collectionView.visibleSupplementaryViews(ofKind:FolderHeader.kind).compactMap { $0 as? FolderHeader }
                let first = headers.filter { $0.button.title == g.pinned.title }
                try r.check("顶部同组只显示一次", !g.pinned.isHidden && g.pinned.tag == 0 && !first.isEmpty &&
                    first.allSatisfy { $0.button.isHidden && abs($0.button.convert(.zero,to:g.view).x - g.pinned.frame.minX) < 1 })
                guard let firstFrame = g.frame(at:0) else { throw VerificationError("缺首组第一行") }
                let firstGap = firstFrame.minY - g.unobscuredRect.minY
                try r.check("首组不保留隐藏标题的空白",(-1...6).contains(firstGap),"\(firstGap)")
                try await r.snapshot("top",w.window?.contentView?.superview)
            }
            let start = b.results.folders[3].range.lowerBound
            g.jump(to:start)
            try await waitUntil("固定栏跨组",timeout:.seconds(4)) { g.pinned.tag == 3 }
            g.toggleFolder(g.pinned)
            try r.check("折叠 \(details)",g.frame(at:start) == nil)
            let button = NSButton()
            button.tag = 3
            g.toggleFolder(button)
            try r.check("展开 \(details)",g.frame(at:start) != nil && g.previewID == selected)
            w.window?.contentView?.layoutSubtreeIfNeeded()
            g.document.layoutSubtreeIfNeeded()
            try await waitUntil("分组单元格就绪",timeout:.seconds(10)) { g.settled }
            if details {
                let visible = g.table.rows(in:g.unobscuredRect)
                let rows = (visible.location..<NSMaxRange(visible)).filter { g.folderRows.file($0) != nil }
                try r.check("详情可见文件均有名称",!rows.isEmpty && rows.allSatisfy { row in
                    guard let cell = g.table.view(atColumn:0,row:row,makeIfNecessary:false) as? DetailCell else { return false }
                    return cell.loaded && cell.textField?.stringValue.isEmpty == false
                })
            } else {
                let visible = g.collectionView.visibleItems().compactMap { $0 as? GridItem }
                let images = visible.filter { $0.cell.thumbnail != nil }
                guard let item = visible.first(where:{ $0.ordinal == start }), item.cell.thumbnail != nil else {
                    throw VerificationError("展开组首项未显示")
                }
                let gap = item.cell.convert(item.cell.contentFrame,to:g.document).minY - g.unobscuredRect.minY
                r.metric("groupThumbnailGap",Double(gap))
                try r.check("展开组标题到首张缩略图",gap >= 0 && gap <= 32,"\(gap) pt")
                r.metric("gridCells",visible.count)
                r.metric("gridThumbnails",images.count)
                try r.check("网格逐项有名称、图标或缩略图",!visible.isEmpty && visible.allSatisfy {
                    !$0.cell.title.isEmpty && ($0.cell.thumbnail != nil || $0.cell.icon != nil) &&
                    $0.rowID == b.results.id(at:$0.ordinal)
                })
                try r.check("可见图片缩略图非空",!images.isEmpty && visibleImageCellsMissingThumbnails(w).isEmpty)
            }
            try await r.snapshot(details ? "details" : "grid",w.window?.contentView?.superview)
        }
        try await checkFolderNavigation(w,r)
        q.grouping?.nextOnly = true
        q.filter.formats = ["png"]
        for sort in FolderGrouping.Sort.allCases {
            q.grouping?.sort = sort
            for ascending in [true,false] {
                q.grouping?.ascending = ascending
                var total: Int64 = 0
                for matching in [false,true] {
                    q.grouping?.matchingOnly = matching
                    b.change(q)
                    try await waitUntil("层级与排序",timeout:.seconds(8)) { !b.queryChanged }
                    let groups = b.results.folders
                    let sum = groups.reduce(Int64(0)) { $0+($1.bytes ?? 0) }
                    if !matching { total = sum }
                    let ordered = zip(groups,groups.dropFirst()).allSatisfy { a,b in
                        switch sort {
                        case .name: return a.path.localizedStandardCompare(b.path) == (ascending ? .orderedAscending : .orderedDescending)
                        case .count: return ascending ? a.range.count <= b.range.count : a.range.count >= b.range.count
                        case .size: return ascending ? (a.bytes ?? 0) <= (b.bytes ?? 0) : (a.bytes ?? 0) >= (b.bytes ?? 0)
                        }
                    }
                    try r.check("\(sort) 升序 \(ascending) 匹配 \(matching)",ordered && groups.count == 4 &&
                        groups.allSatisfy { !$0.path.contains("/") } && (!matching || sum < total))
                }
            }
        }
    }

    private static func checkFolderNavigation(_ w: MainWindowController, _ r: Recorder) async throws {
        let g = w.grid, b = w.browser
        let groups = b.results.folders, last = groups.count-1
        func toggle(_ section: Int) {
            let button = NSButton()
            button.tag = section
            g.toggleFolder(button)
        }
        func headerVisible(_ section: Int) -> Bool {
            guard let rect = g.folderHeaderFrame(section) else { return false }
            return rect.minY >= g.unobscuredRect.minY-1 && rect.maxY <= g.unobscuredRect.maxY+1
        }
        for details in [true,false] {
            g.switchView(details:details)
            let section = 3, range = groups[section].range
            guard range.count >= 100 else { throw VerificationError("缺少跨屏大组") }
            let target = range.lowerBound+range.count/2
            g.select(index:target)
            g.jump(to:target)
            try await waitUntil("大组中段",timeout:.seconds(4)) { g.pinned.tag == section && !headerVisible(section) }
            let id = g.previewID
            g.toggleFolder(g.pinned)
            try r.check("深处折叠留在本组 \(details)",g.folderRows.hidden.contains(target) &&
                        g.pinned.tag == section && headerVisible(section))
            g.switchView(details:!details)
            try r.check("折叠组跨视图定位 \(details)",id != nil && g.previewID == id &&
                        g.folderRows.hidden.contains(target) && headerVisible(section))
            g.switchView(details:details)
            if details {
                try r.check("详情只有自定义吸顶栏",!g.table.floatsGroupRows)
                guard let frame = g.folderHeaderFrame(section+1) else { throw VerificationError("无下一组标题") }
                let inset = g.scrollView.contentView.contentInsets.top
                g.table.scroll(NSPoint(x:0,y:frame.minY-inset+1))
                g.table.layoutSubtreeIfNeeded()
                try await waitUntil("详情折叠行跨界",timeout:.seconds(3)) { g.pinned.tag == section+1 }
                try r.check("按表头下的可见首行定位",g.folderRows.section(g.table.rows(in:g.unobscuredRect).location) == section+1)
            }
            toggle(section)
            toggle(0)
            toggle(last)
            g.jump(to:target)
            g.jump(to:0)
            try r.check("折叠首组 Home \(details)",g.pinned.tag == 0 && headerVisible(0))
            g.jumpToEnd()
            try r.check("折叠末组 End \(details)",headerVisible(last))
            toggle(last)
            toggle(0)
        }
        // 确定性制造扫描恢复时的末屏空白，再通过实际查询关闭分组。
        let clip = g.scrollView.contentView
        g.jumpToEnd()
        g.allowRestoration(to:g.document.bounds.height-clip.bounds.height+180)
        try r.check("触发临时末屏补偿",clip.contentInsets.bottom >= 180)
        var plain = b.query
        plain.grouping = nil
        b.change(plain)
        try await waitUntil("取消分组",timeout:.seconds(5)) { !b.queryChanged && g.pinned.isHidden && g.settled }
        g.jump(to:0)
        w.window?.contentView?.layoutSubtreeIfNeeded()
        let top = clip.contentInsets.top
        r.metric("restoredTopInset",Double(top))
        guard let first = g.frame(at:0) else { throw VerificationError("首项缺失") }
        try r.check("自动顶边距恢复且首行无遮挡",clip.automaticallyAdjustsContentInsets && top > 0 &&
                    clip.contentInsets.bottom < 1 && first.minY >= g.unobscuredRect.minY-1)
    }

    private static func groupMillion(_ r: Recorder,_ w: MainWindowController) async throws {
        guard let data = w.browser.dataDir else { throw VerificationError("缺少隔离目录") }
        let db = try await Task.detached {
            let db = try Catalog(root:data,directory:data)
            for section in 0..<1000 {
                try autoreleasepool {
                    let batch = (0..<1000).map { i -> ScannedFile in
                        let name = "文档 \(i).txt", path = "文件夹 \(section)/"+name
                        return ScannedFile(url:data.appendingPathComponent(path,isDirectory:false),relativePath:path,
                            name:name,kind:.text,byteSize:Int64(section+i),modified:nil)
                    }
                    try db.store(batch,generation:1)
                }
            }
            return db
        }.value
        w.category(.all)
        w.showGrid()
        let start = CACurrentMediaTime()
        var last = start, maxGap = 0.0
        func tick() {
            let now = CACurrentMediaTime()
            maxGap = max(maxGap,(now-last)*1000)
            last = now
        }
        let pulse = Task {
            while !Task.isCancelled {
                tick()
                try? await Task.sleep(for:.milliseconds(2))
            }
        }
        defer { pulse.cancel() }
        let snapshot = try await Task.detached {
            var query = FileQuery()
            query.grouping = FolderGrouping()
            return try db.snapshot(query:query)
        }.value
        r.metric("groupMs",(CACurrentMediaTime()-start)*1000)
        let publish = CACurrentMediaTime()
        w.browser.presentForMeasurement(db,snapshot)
        r.metric("publishMs",(CACurrentMediaTime()-publish)*1000)
        w.window?.contentView?.layoutSubtreeIfNeeded()
        w.window?.displayIfNeeded()
        r.metric("firstDrawMs",(CACurrentMediaTime()-publish)*1000)
        tick()
        for details in [true,false] {
            let step = CACurrentMediaTime()
            let prefix = details ? "details" : "grid"
            w.grid.switchView(details:details)
            r.metric(prefix+"SwitchMs",(CACurrentMediaTime()-step)*1000)
            w.grid.jump(to:500000)
            r.metric(prefix+"JumpMs",(CACurrentMediaTime()-step)*1000)
            w.window?.displayIfNeeded()
            r.metric(prefix+"DrawMs",(CACurrentMediaTime()-step)*1000)
            tick()
            try await Task.sleep(for:.milliseconds(100))
        }
        tick()
        pulse.cancel()
        r.metric("maxMainGapMs",maxGap)
        r.metric("files",snapshot.count)
        r.metric("groups",snapshot.folders.count)
        try r.check("百万文件分组",snapshot.count == 1000000 && snapshot.folders.count == 1000 &&
            snapshot.folders.first?.path == "文件夹 999" && w.grid.pinned.tag == 500)
        try r.check("主线程最长间隔 ≤ 50 ms",maxGap <= 50)
        w.browser.abandonScan()
        try await Task.detached { try db.close() }.value
    }
}
