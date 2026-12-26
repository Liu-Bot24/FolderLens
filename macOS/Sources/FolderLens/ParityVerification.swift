import AppKit
import FolderLensCore

extension VerificationRunner {
    static func parity(_ options:Options, _ r:Recorder, _ w:MainWindowController) async throws {
        let b = w.browser, g = w.grid, ui = w.libraryUI
        guard let window = w.window, let screen = window.screen, let data = b.dataDir,
              let fixture = options.root else { throw VerificationError("缺少窗口或临时目录") }
        try r.check("普通窗口填满可用屏幕", !window.styleMask.contains(.fullScreen) &&
                    window.frame.equalTo(screen.visibleFrame), "\(window.frame) / \(screen.visibleFrame)")
        r.metric("width",window.frame.width)
        r.metric("height",window.frame.height)
        try await r.mediaSnapshot("startup",window)
        let root = data.appendingPathComponent("层级",isDirectory:true)
        let files = try await Task.detached {
            var dir = root, urls = [URL]()
            for level in 1...8 {
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                let url = dir.appendingPathComponent("\(level).jpg",isDirectory:false)
                let sample = try FileManager.default.contentsOfDirectory(at:fixture,includingPropertiesForKeys:nil)
                    .first { $0.pathExtension.lowercased() == "jpg" }
                guard let sample else { throw VerificationError("缺少 JPG") }
                try FileManager.default.copyItem(at:sample,to:url)
                urls.append(url)
                dir = dir.appendingPathComponent("下一级",isDirectory:true)
            }
            return urls
        }.value
        func ready() async throws {
            try await waitUntil("层级结果",timeout:.seconds(10)) {
                b.hasSummary && !b.queryChanged && g.settled && !ui.restoring
            }
        }
        func check(_ start:Int, _ end:Int, _ label:String) async throws {
            try await ready()
            let names = try await rows(w).map(\.name).sorted()
            try r.check(label,names == (start...end).map { "\($0).jpg" },names.description)
        }
        func choose(_ level:Int) throws {
            guard let item = w.depthButton.itemArray.dropFirst().first(where: { $0.tag == level }),
                  let action = item.action, item.isEnabled,
                  NSApp.sendAction(action,to:item.target,from:item) else { throw VerificationError("层级菜单未连接") }
        }
        b.open(root)
        try await check(1,8,"默认所有层级")
        let starts = b.scanStarts
        try r.check("工具栏可见",w.browseButton.window === window && w.browseButton.isEnabled && w.depthButton.isEnabled &&
                    w.browseButton.visibleRect.width > 0 && w.address.stringValue == root.path)
        try await prepareKeyboard(window)
        try shortcut("l",code:37)
        try r.check("⌘L 选中当前地址",w.address.currentEditor()?.selectedRange.length == (root.path as NSString).length)
        window.makeFirstResponder(g.document)
        for n in 1...5 {
            try choose(n)
            try await check(1,n,"显示第 1 至 \(n) 层")
            try r.check("菜单回显 \(n)",w.depthButton.item(at:0)?.title == "\(n) 层")
            if n == 2 { try await r.mediaSnapshot("depth-2",window) }
        }
        for value in ["0","32768","3.5","","三"] {
            try r.check("拒绝无效层级 \(value)", !w.applyCustomDepth(value) && b.query.maxLevels == 5)
        }
        try r.check("自定义上界",w.applyCustomDepth("32767"))
        try await check(1,8,"最大层级")
        try r.check("自定义 7 层",w.applyCustomDepth("7"))
        try await check(1,7,"超过预设的自定义范围")
        try await r.mediaSnapshot("custom-7",window)
        try choose(0)
        try await check(1,8,"取消层级限制")
        try r.check("层级不重扫",b.scanStarts == starts)
        try choose(2)
        try await ready()
        g.select(index:0)
        try await waitUntil("选择可恢复",timeout:.seconds(4)) { g.historyFile(g.previewID) != nil }
        let child = files[1].deletingLastPathComponent()
        try r.check("目录树单击切根",w.tree.selectFolder(child))
        try await check(2,3,"新根重新从第 1 层计算")
        w.showDetails()
        try choose(1)
        try await check(2,2,"子目录只看直属")
        w.back(nil)
        try await check(1,2,"后退恢复两层")
        try r.check("后退恢复网格和选中",!g.details && g.selected == [0] && b.query.maxLevels == 2)
        w.forward(nil)
        try await check(2,2,"前进恢复一层")
        try r.check("前进恢复详情",g.details && b.query.maxLevels == 1)
        let id = try await ui.work { db in
            let id = try db.create("跨层收藏")
            try db.change(files,groups:[id],removing:false)
            return id
        }
        ui.refresh()
        try await waitUntil("收藏载入",timeout:.seconds(5)) { b.groups.contains { $0.id == id } }
        b.openCollection(id)
        try await check(1,8,"收藏夹不按目录深度过滤")
        try r.check("收藏禁用层级和地址编辑",!w.depthButton.isEnabled && !w.address.isEditable &&
                    !w.applyCustomDepth("4") && b.query.maxLevels == 1)
        try await r.mediaSnapshot("favorites",window)
        w.back(nil)
        try await check(2,2,"离开收藏恢复目录范围")
        try r.check("恢复层级菜单",w.depthButton.isEnabled && w.address.isEditable)

        // 显式打开媒体使用普通浏览，保留此前穿透层级，不带入搜索条件。
        let target = files[2]
        w.opener.open(target)
        try await waitUntil("打开单个文件",timeout:.seconds(10)) { !w.opener.waiting && g.previewID != nil && !b.queryChanged }
        let ordered = try await rows(w)
        let picked = g.previewID.flatMap { b.results.index(of:$0) }.flatMap { ordered.indices.contains($0) ? ordered[$0] : nil }
        try r.check("打开文件所在文件夹并选中",b.root?.path == target.deletingLastPathComponent().path &&
                    picked?.url.path == target.path && g.selected.count == 1 &&
                    b.query.category == .all && b.ordinary && b.results.count == 1 && b.query.maxLevels == 1 && b.query.search.isEmpty,
                    "\(b.root?.path ?? "-") \(picked?.url.path ?? "-")")
        w.opener.open(root.appendingPathComponent("不存在.jpg",isDirectory:false))
        try await waitUntil("缺失文件提示",timeout:.seconds(5)) { w.opener.notice != nil }
        try r.check("缺失文件说明原因",w.opener.notice?.contains("不存在") == true)
        w.opener.open(root)
        try await waitUntil("打开文件夹",timeout:.seconds(10)) { b.root?.path == root.path && b.hasSummary && !b.queryChanged }
        try r.check("打开文件夹直接浏览",b.root?.path == root.path)

        try choose(0)
        try await check(1,8,"重新切换穿透浏览")

        // 原版“显示隐藏文件”：默认不扫描隐藏项，打开后重新扫描并列出，关闭后不再出现。
        let secret = root.appendingPathComponent(".隐藏.jpg",isDirectory:false)
        try await Task.detached { try FileManager.default.copyItem(at:files[0],to:secret) }.value
        b.refresh()
        try await ready()
        try r.check("默认不显示隐藏文件",try await rows(w).allSatisfy { !$0.name.hasPrefix(".") })
        var shown = b.query
        shown.filter.hidden = true
        b.change(shown)
        try await ready()
        try r.check("显示隐藏文件",try await rows(w).contains { $0.name == ".隐藏.jpg" })
        shown.filter.hidden = nil
        b.change(shown)
        try await ready()
        try r.check("关闭后隐藏",try await rows(w).allSatisfy { !$0.name.hasPrefix(".") })
        try await Task.detached { try FileManager.default.removeItem(at:secret) }.value

        // 原版文件夹筛选：分组标题“隐藏此文件夹及子文件夹”只改变显示。
        func shows(_ levels:[Int], _ label:String) async throws {
            try await ready()
            let names = try await rows(w).map(\.name).sorted()
            try r.check(label,names == levels.map { "\($0).jpg" },names.description)
        }
        var grouped = b.query
        grouped.grouping = FolderGrouping()
        b.change(grouped)
        try await shows(Array(1...8),"按文件夹分组")
        // 原版全屏跨文件夹提示：进入全屏和换到另一个文件夹时在底部显示“文件夹：…”，约 2.5 秒后隐藏。
        do {
            let v = w.viewer, hud = v.hud
            w.enterViewer(0)
            try await waitUntil("查看首项",timeout:.seconds(5)) { w.viewing && v.displayedID == b.results.id(at:0) }
            w.toggleViewerFullScreen()
            try await waitUntil("系统全屏",timeout:.seconds(8)) {
                window.styleMask.contains(.fullScreen) && v.isImmersive && !w.transitioning
            }
            try r.check("进入全屏提示所在文件夹",!hud.groupNote.isHidden && hud.groupLabel.stringValue.hasPrefix("目录："),
                        hud.groupLabel.stringValue)
            try await waitUntil("提示约 2.5 秒后隐藏",timeout:.seconds(5)) { hud.groupNote.isHidden }
            let start = b.results.sectionIndex(0)
            if let other = (1..<b.results.count).first(where: { b.results.sectionIndex($0) != start }) {
                v.show(other)
                try await waitUntil("换到另一文件夹",timeout:.seconds(5)) { v.index == other }
                try r.check("换文件夹再次提示",!hud.groupNote.isHidden,hud.groupLabel.stringValue)
            }
            w.exitViewer()
            try await waitUntil("退出全屏查看",timeout:.seconds(10)) {
                !w.viewing && !w.transitioning && !window.styleMask.contains(.fullScreen)
            }
        }
        let scans = b.scanStarts
        let deep = "下一级/下一级"
        let header = NSButton()
        guard let section = g.folderRows.groups.firstIndex(where: { $0.path == deep }),
              let direct = g.folderRows.groups.firstIndex(where: { $0.path.isEmpty }) else { throw VerificationError("缺少分组") }
        g.configure(header,section:direct)
        try r.check("直属文件组不能隐藏",header.menu?.items.first?.isEnabled == false)
        g.configure(header,section:section)
        guard let hide = header.menu?.items.first, hide.isEnabled, let action = hide.action,
              NSApp.sendAction(action,to:hide.target,from:hide) else { throw VerificationError("分组标题菜单未连接") }
        try await shows([1,2],"隐藏此文件夹及子文件夹")
        try r.check("隐藏规则不重新扫描",b.scanStarts == scans &&
                    b.query.filter.rules == [DirectoryRule(action:.exclude,target:.path,match:.equals,pattern:deep)])

        // 规则表单：例外保留优先于排除，预览只计算文件夹规则。
        w.openFolderRules(nil)
        try await waitUntil("文件夹筛选表单",timeout:.seconds(5)) { w.folderRules?.view.window?.isVisible == true }
        guard let sheet = w.folderRules else { throw VerificationError("缺少文件夹筛选表单") }
        try r.check("表单列出现有规则",sheet.rules.count == 1 && sheet.list.numberOfRows == 1)
        sheet.target.selectItem(at:1)
        sheet.pattern.stringValue = "下一级/../x"
        sheet.addRule()
        try r.check("拒绝无效相对路径",sheet.message.stringValue.contains("相对文件夹路径") && sheet.rules.count == 1)
        sheet.pattern.stringValue = "下一级/下一级/下一级/下一级"
        sheet.applyRules()
        try r.check("未添加的输入不能应用",sheet.message.stringValue.contains("还有未添加的文件夹规则") && window.attachedSheet != nil)
        sheet.action.selectItem(at:2)
        sheet.addRule()
        try r.check("添加例外保留",sheet.rules.count == 2 && sheet.rules[1].action == .keep && sheet.pattern.stringValue.isEmpty)
        sheet.previewRules()
        try await waitUntil("规则预览",timeout:.seconds(10)) { !sheet.feedback.stringValue.isEmpty }
        try r.check("预览保留与隐藏数",sheet.feedback.stringValue.contains("保留 6 个文件") &&
                    sheet.feedback.stringValue.contains("隐藏 2 个文件、2 个含文件的文件夹"),sheet.feedback.stringValue)
        try await r.mediaSnapshot("folder-rules",window)
        sheet.applyRules()
        try await waitUntil("关闭表单",timeout:.seconds(5)) { window.attachedSheet == nil }
        try await shows([1,2,5,6,7,8],"例外保留优先于排除")
        try r.check("筛选摘要列出规则",w.activeFilterSummary?.contains("文件夹筛选：2 条规则") == true,w.activeFilterSummary ?? "-")

        // 不扫描的文件夹：只能选根目录内的子文件夹，应用后重新扫描且不再读取。
        w.openFolderRules(nil)
        try await waitUntil("再次打开表单",timeout:.seconds(5)) { w.folderRules !== sheet && w.folderRules?.view.window?.isVisible == true }
        guard let again = w.folderRules else { throw VerificationError("缺少文件夹筛选表单") }
        again.choosing = { _ in }
        again.pickSkippedFolder()
        again.chose(data)
        try r.check("拒绝根目录以外的文件夹",again.message.stringValue == "请选择当前根目录内的子文件夹。" && again.skip.isEmpty)
        let seventh = files[6].deletingLastPathComponent()
        again.pickSkippedFolder()
        again.chose(seventh)
        try r.check("添加不扫描的文件夹",again.skip == [Array(repeating:"下一级",count:6).joined(separator:"/")],again.skip.description)
        let before = b.scanStarts
        again.applyRules()
        try await waitUntil("关闭表单",timeout:.seconds(5)) { window.attachedSheet == nil }
        try await shows([1,2,5,6],"不扫描的文件夹及子文件夹")
        try r.check("不扫描的文件夹重新扫描",b.scanStarts > before && w.activeFilterSummary?.contains("不扫描 1 个文件夹") == true)

        // 重新读取文件信息后结果不变；清除筛选移除规则与不扫描的文件夹并补扫。
        w.fillMetadata(nil)
        try await waitUntil("重新读取文件信息",timeout:.seconds(30)) { !b.fillingMetadata && !b.queryChanged }
        try await shows([1,2,5,6],"重新读取文件信息")
        w.clearFilters(nil)
        try await shows(Array(1...8),"清除筛选恢复全部")
        try r.check("清除文件夹条件",b.query.filter.rules == nil && b.query.filter.skip == nil && w.activeFilterSummary == nil)
        var flat = b.query
        flat.grouping = nil
        b.change(flat)
        try await ready()

        // 原版目录容量：独立统计、层级排名、进入子目录，并在主窗口只浏览选中的目录。
        w.showCapacity(nil)
        guard let capacity = w.capacity else { throw VerificationError("目录容量窗口未打开") }
        try await waitUntil("目录容量统计",timeout:.seconds(20)) { capacity.completed }
        try r.check("容量统计完成",capacity.report?.complete == true && capacity.count.stringValue == "8" &&
                    capacity.items.map(\.path) == ["下一级"] && capacity.items.first?.files == 7,
                    "\(capacity.count.stringValue) \(capacity.items.map(\.path))")
        try await r.mediaSnapshot("capacity",capacity.window!)
        capacity.navigate("下一级")
        try await waitUntil("进入子目录",timeout:.seconds(5)) { capacity.completed }
        try r.check("容量进入子目录",capacity.items.map(\.label) == ["下一级"] && capacity.up.isEnabled && capacity.count.stringValue == "7")
        capacity.table.selectRowIndexes([0],byExtendingSelection:false)
        let rescans = b.scanStarts
        capacity.browseSelection()
        try await shows(Array(3...8),"在主窗口浏览选中目录")
        try r.check("浏览范围不重新扫描",b.scanStarts == rescans && b.query.scope == "下一级/下一级" &&
                    !w.scopeBar.isHidden && w.scopeBar.label.stringValue == "浏览范围：下一级/下一级")
        w.clearScope(nil)
        try await shows(Array(1...8),"显示整个根目录")
        try r.check("清除浏览范围",b.query.scope == nil && w.scopeBar.isHidden && b.scanStarts == rescans)
        capacity.table.deselectAll(nil)
        capacity.browseSelection()
        try await shows(Array(2...8),"浏览当前统计目录")
        w.up(nil)
        try await shows(Array(1...8),"上一级回到整个根目录")
        try r.check("上一级不重新扫描",b.scanStarts == rescans && !b.query.scoped)
        b.open(files[1].deletingLastPathComponent())
        try await ready()
        try r.check("换文件夹关闭容量窗口",w.capacity == nil && capacity.window?.isVisible != true)
        b.open(root)
        try await ready()
        try await transfers(r,w,data:data,root:root,first:files[0])
    }

    /// 原版剪切、粘贴、移动到…、拖入与属性。只在本次夹具中操作，同名时保留两者，不覆盖。
    private static func transfers(_ r:Recorder, _ w:MainWindowController, data:URL, root:URL, first:URL) async throws {
        let b = w.browser, g = w.grid, t = w.transfer
        let outside = data.appendingPathComponent("传输",isDirectory:true)
        let external = outside.appendingPathComponent("外部.jpg")
        let sub = root.appendingPathComponent("下一级",isDirectory:true)
        try await Task.detached {
            try FileManager.default.createDirectory(at:outside,withIntermediateDirectories:true)
            try FileManager.default.copyItem(at:first,to:external)
        }.value
        func exists(_ url:URL) -> Bool { FileManager.default.fileExists(atPath:url.path) }
        func expect(_ label:String, _ expected:[String]) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            var last:[String] = []
            while ContinuousClock.now < deadline {
                if !t.busy, b.hasSummary, !b.queryChanged, !b.reconciling, !b.isScanning, !b.recheckPending {
                    last = try await rows(w).map(\.name).sorted()
                    if last == expected.sorted() { try r.check(label,true); return }
                }
                try await Task.sleep(for:.milliseconds(100))
            }
            try r.check(label,false,last.description)
        }
        func select(_ name:String) async throws -> ScannedFile {
            let list = try await rows(w)
            guard let i = list.firstIndex(where: { $0.name == name }) else { throw VerificationError("缺少 \(name)") }
            g.select(index:i)
            try await waitUntil("选中 \(name)",timeout:.seconds(4)) { g.dragReady && g.selected == [i] }
            return list[i]
        }
        let base = (1...8).map { "\($0).jpg" }
        try await expect("传输前",base)
        if let menu = g.fileMenu(at:0) {
            let titles = menu.items.map(\.title)
            try r.check("右键菜单含剪切、拷贝、粘贴、属性和移动到",
                        ["剪切","拷贝","粘贴","属性","移动到…"].allSatisfy(titles.contains),titles.description)
        }

        // 粘贴：拷贝到当前文件夹；再次粘贴时同名保留两者。
        let board = w.fileActions.pasteboard
        board.clearContents()
        board.writeObjects([external as NSURL])
        try r.check("剪贴板有文件可粘贴",t.canPaste && !t.pastesMove)
        w.paste(nil)
        try await expect("粘贴拷贝到当前文件夹",base+["外部.jpg"])
        try r.check("拷贝后原文件保留",exists(external))
        w.paste(nil)
        try await expect("同名时保留两者",base+["外部.jpg","外部 2.jpg"])

        // 剪切后粘贴到浏览范围：移动并清空剪贴板。
        _ = try await select("外部 2.jpg")
        w.cut(nil)
        try await waitUntil("剪切写入剪贴板",timeout:.seconds(5)) { t.pastesMove }
        var scoped = b.query
        scoped.scope = "下一级"
        b.change(scoped)
        try await expect("进入浏览范围",(2...8).map { "\($0).jpg" })
        try r.check("粘贴目标为浏览范围",t.browsedDirectory?.standardizedFileURL == sub.standardizedFileURL)
        w.paste(nil)
        try await expect("剪切的文件移到浏览范围",(2...8).map { "\($0).jpg" }+["外部 2.jpg"])
        try r.check("移动后原位置为空并清空剪贴板",!t.canPaste && exists(sub.appendingPathComponent("外部 2.jpg")) &&
                    !exists(root.appendingPathComponent("外部 2.jpg")))
        w.clearScope(nil)
        try await expect("清除范围",base+["外部.jpg","外部 2.jpg"])

        // 移动到…：移出根目录，同名保留两者。
        let strays = try await rows(w).filter { $0.name.hasPrefix("外部") }
        t.move(strays,to:outside)
        try await expect("移动到其他文件夹",base)
        var left = try FileManager.default.contentsOfDirectory(atPath:outside.path).sorted()
        try r.check("移出的文件保留两者",left.count == 3 && left.contains("外部.jpg") && left.contains("外部 2.jpg") &&
                    left.allSatisfy { $0.hasPrefix("外部") && $0.hasSuffix(".jpg") },left.description)

        // 拖入：与访达相同，同一卷默认移动，⌥ 拷贝，⌘ 移动，不支持替身；列表拖回列表不接受。
        let drag = NSPasteboard.withUniqueName()
        drag.writeObjects([external as NSURL])
        let here = t.browsedDirectory
        try r.check("拖入同一卷默认移动",t.dropOperation(FakeDrag(drag,[.copy,.move,.generic,.link]),into:here,fromList:false) == .move)
        try r.check("按住 ⌥ 拷贝",t.dropOperation(FakeDrag(drag,.copy),into:here,fromList:false) == .copy)
        try r.check("按住 ⌘ 移动",t.dropOperation(FakeDrag(drag,.generic),into:here,fromList:false) == .move)
        try r.check("不支持替身",t.dropOperation(FakeDrag(drag,.link),into:here,fromList:false).isEmpty)
        try r.check("列表拖回列表不接受",
                    t.dropOperation(FakeDrag(drag,[.copy,.move,.generic],source:g.collectionView),into:here,fromList:false).isEmpty)
        let folder = NSPasteboard.withUniqueName()
        folder.writeObjects([sub as NSURL])
        try r.check("文件夹不能放进自身",t.dropOperation(FakeDrag(folder,.copy),into:sub.appendingPathComponent("下一级"),fromList:true).isEmpty)
        try r.check("拖入列表拷贝",g.performDrop(FakeDrag(drag,.copy)))
        try await expect("拖入的文件出现",base+["外部.jpg"])
        let dropped = try await select("外部.jpg")
        let own = NSPasteboard.withUniqueName()
        own.writeObjects([dropped.url as NSURL])
        try r.check("从列表拖到侧边栏文件夹",t.drop(FakeDrag(own,[.copy,.move,.generic],source:g.collectionView),into:sub,fromList:true))
        try await expect("拖到子文件夹后仍在结果中",base+["外部.jpg"])
        try r.check("拖到子文件夹即移动",exists(sub.appendingPathComponent("外部.jpg")) && !exists(root.appendingPathComponent("外部.jpg")))
        t.move(try await rows(w).filter { $0.name.hasPrefix("外部") },to:outside)
        try await expect("清理传输文件",base)
        left = try FileManager.default.contentsOfDirectory(atPath:outside.path).sorted()
        try r.check("传输文件全部移出",left.count == 4,left.description)

        // 原版预览标题和路径点按复制：文件名、完整路径，并显示提示。
        let picked = try await select("1.jpg")
        try await waitUntil("检查器显示所选",timeout:.seconds(5)) { w.preview.selectedFile?.url == picked.url }
        w.preview.copy(path:false)
        try r.check("点按标题复制文件名",board.string(forType:.string) == "1.jpg" &&
                    !w.preview.copyNotice.isHidden && w.preview.copyNotice.stringValue == "已复制文件名")
        w.preview.copy(path:true)
        try r.check("点按路径复制完整路径",board.string(forType:.string) == picked.url.path &&
                    w.preview.copyNotice.stringValue == "已复制完整路径")
        try await waitUntil("提示两秒后隐藏",timeout:.seconds(4)) { w.preview.copyNotice.isHidden }

        // 原版“读取此在线文件…”：云端未下载的文件只显示按钮，确认后才读取这一个文件并预览。
        // 验证不访问云盘，用本地文件模拟占位状态，走同一条确认、协调读取和重新预览的路径。
        var online = picked
        online.placeholder = true
        w.preview.show(online)
        try r.check("占位文件显示读取按钮且不预览",!w.preview.cloudButton.isHidden && w.preview.shown == nil)
        var asked = 0
        w.preview.cloud.confirm = { _, answer in asked += 1; answer(false) }
        w.preview.readCloud()
        try r.check("取消确认不读取",asked == 1 && w.preview.cloud.reading == nil && !w.preview.cloudButton.isHidden)
        w.preview.cloud.confirm = { _, answer in asked += 1; answer(true) }
        w.preview.readCloud()
        try await waitUntil("确认后读取并预览",timeout:.seconds(10)) {
            w.preview.selectedFile?.placeholder == false && w.preview.shown?.path == picked.url.path
        }
        try r.check("读取后隐藏按钮和状态",asked == 2 && w.preview.cloudButton.isHidden && w.preview.cloudStatus.isHidden)
        w.preview.cloud.confirm = nil

        // 属性：原版各项，读不到写“未知”。
        _ = try await select("1.jpg")
        w.fileActions.showProperties()
        try await waitUntil("属性读取完成",timeout:.seconds(10)) { w.properties.window?.isVisible == true && !w.properties.reading }
        let props = Dictionary(w.properties.rows,uniquingKeysWith:{ a,_ in a })
        try r.check("属性显示名称、路径、大小、尺寸和时间",props["名称"] == "1.jpg" && props["相对路径"] == "1.jpg" &&
                    props["大小"]?.contains("字节") == true && props["编码尺寸"].map { $0 != "未知" } == true &&
                    props["修改时间"].map { $0 != "未知" } == true && props["拍摄时间"] != nil,props.description)
        try await r.mediaSnapshot("properties",w.properties.window!)
        w.properties.close()
        try await players(r,w)
        try await multipage(r,w,data:data)
    }

    /// 原版多页 TIFF：全部文件里保留、为普通文件，图片筛选排除，查看器只显示文件信息和打开按钮。
    private static func multipage(_ r:Recorder, _ w:MainWindowController, data:URL) async throws {
        let b = w.browser, g = w.grid, ui = w.libraryUI
        let folder = data.appendingPathComponent("多页",isDirectory:true)
        try await Task.detached {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            for (name,pages) in [("scan.tiff",2),("photo.tif",1)] {
                let url = folder.appendingPathComponent(name,isDirectory:false)
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL,"public.tiff" as CFString,pages,nil),
                      let space = CGColorSpace(name:CGColorSpace.sRGB) else { throw VerificationError("无法生成 TIFF") }
                for page in 0..<pages {
                    guard let ctx = CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:0,space:space,
                                              bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw VerificationError("无法生成 TIFF") }
                    ctx.setFillColor(page == 0 ? CGColor(srgbRed:0.8,green:0.1,blue:0.1,alpha:1) : CGColor(srgbRed:0.1,green:0.8,blue:0.1,alpha:1))
                    ctx.fill(CGRect(x:0,y:0,width:64,height:48))
                    guard let image = ctx.makeImage() else { throw VerificationError("无法生成 TIFF") }
                    CGImageDestinationAddImage(dest,image,nil)
                }
                guard CGImageDestinationFinalize(dest) else { throw VerificationError("无法生成 TIFF") }
            }
        }.value
        func ready() async throws {
            try await waitUntil("多页结果",timeout:.seconds(10)) {
                b.hasSummary && !b.queryChanged && !b.isScanning && g.settled && !ui.restoring
            }
        }
        var query = b.query
        query.category = .all
        b.open(folder)
        b.change(query)
        try await ready()
        let all = try await rows(w)
        try r.check("全部文件保留多页 TIFF",all.map(\.name).sorted() == ["photo.tif","scan.tiff"],all.map(\.name).description)
        try r.check("多页 TIFF 为普通文件",all.first { $0.name == "scan.tiff" }?.kind == .other
                    && all.first { $0.name == "photo.tif" }?.kind == .image,all.map { "\($0.name)=\($0.kind)" }.description)
        if let index = all.firstIndex(where: { $0.name == "scan.tiff" }) {
            w.enterViewer(index)
            try await waitUntil("查看多页 TIFF",timeout:.seconds(5)) { !w.viewer.otherKind.isHidden }
            try r.check("查看器按普通文件显示，不显示图片",w.viewer.canvas.image == nil && !w.viewer.isImage)
            w.exitViewer()
        }
        query.category = .images
        b.change(query)
        try await ready()
        let images = try await rows(w).map(\.name)
        try r.check("图片筛选不含多页 TIFF",images == ["photo.tif"],images.description)
    }

    /// 原版播放器设置与“播放筛选结果…”：指定播放器后才可用，范围内没有视频时说明原因，不打开播放器。
    private static func players(_ r:Recorder, _ w:MainWindowController) async throws {
        let original = w.viewer.settings
        let app = URL(fileURLWithPath:"/System/Applications/QuickTime Player.app")
        let menu = NSMenuItem(title:"播放筛选结果…",action:#selector(MainWindowController.playResults(_:)),keyEquivalent:"")
        w.savePlayer(internalVideo:false,player:nil,playlists:true)
        try r.check("未指定播放器时不能播放结果",!w.validateMenuItem(menu) && w.viewer.settings.playlists == nil)
        let sheet = PlayerSettingsSheet(host:w)
        try r.check("播放器设置默认系统播放器",sheet.mode.indexOfSelectedItem == 0 && sheet.internalVideo.state == .off,
                    "\(sheet.mode.indexOfSelectedItem)")
        sheet.mode.selectItem(at:1)
        sheet.choose(app)
        sheet.playlists.state = .on
        sheet.primaryClicked()
        try await waitUntil("保存播放器",timeout:.seconds(6)) { !sheet.saving && w.viewer.settings.player != nil }
        try r.check("保存指定播放器和播放列表支持",w.viewer.settings.player == app.path && w.viewer.settings.playlists == true &&
                    w.validateMenuItem(menu))
        guard let playlist = PlaylistSheet(host:w) else { throw VerificationError("无法打开播放筛选结果") }
        try r.check("播放范围默认全部结果",playlist.scope.indexOfSelectedItem == 0 && playlist.scope.numberOfItems >= 2)
        w.fileActions.verifiedOpen = nil
        playlist.primaryClicked()
        try await waitUntil("生成播放列表",timeout:.seconds(10)) { !playlist.busy }
        try r.check("范围内没有视频时说明原因",playlist.message.stringValue == "无法播放：该范围没有可播放的视频。" &&
                    playlist.lastBatch == nil && w.fileActions.verifiedOpen == nil,playlist.message.stringValue)
        playlist.secondaryClicked()
        w.savePlayer(internalVideo:original.internalVideo == true,player:original.player.map { URL(fileURLWithPath:$0) },
                     playlists:original.playlists == true)

        // 缓存与诊断：显示数据位置和缓存用量；清理只删除缓存项。
        w.showDiagnostics(nil)
        guard let sheet = w.diagnostics else { throw VerificationError("无法打开缓存与诊断") }
        try await waitUntil("统计缓存",timeout:.seconds(10)) {
            sheet.summary.stringValue.contains("缩略图缓存：") && !sheet.summary.stringValue.contains("正在统计") &&
                !sheet.capabilities.stringValue.hasPrefix("正在")
        }
        let data = w.browser.library?.directory.path ?? "?"
        try r.check("诊断显示数据位置、当前结果和缓存用量",sheet.summary.stringValue.contains("数据位置：\(data)") &&
                    sheet.summary.stringValue.contains("当前结果：") && sheet.capabilities.stringValue.contains("ImageIO"),
                    sheet.summary.stringValue)
        let cached = try FileManager.default.contentsOfDirectory(atPath:data + "/thumbnails").filter { $0.hasSuffix(".flt") }.count
        try r.check("浏览后写入磁盘缩略图缓存",cached > 0,"\(cached)")
        sheet.primaryClicked()
        try await waitUntil("清理缓存",timeout:.seconds(10)) { !sheet.busy && sheet.lastCleanup != nil }
        let after = try FileManager.default.contentsOfDirectory(atPath:data + "/thumbnails")
        // 列表仍在显示时可能又写入新项，只核对清理数量和标记文件。
        try r.check("清理删除缓存项并保留标记",(sheet.lastCleanup?.entries ?? 0) >= cached && after.contains(ThumbnailStore.marker),
                    after.description)
        sheet.end()
        w.showHelp(nil)
        try r.check("帮助包含原版五个部分",w.help != nil && HelpWindowController.sections.map(\.0) ==
                    ["浏览目录","查看图片","视频与文件操作","收藏与标签筛选","浏览设置与目录容量"])
    }
}

/// 验证拖入用的拖动信息：指定剪贴板、可用操作和来源。
@MainActor
final class FakeDrag: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSourceOperationMask: NSDragOperation
    let draggingSource: Any?
    let draggingSequenceNumber: Int
    private static var sequence = 9_000
    init(_ board: NSPasteboard, _ mask: NSDragOperation, source: Any? = nil) {
        draggingPasteboard = board
        draggingSourceOperationMask = mask
        draggingSource = source
        Self.sequence += 1
        draggingSequenceNumber = Self.sequence
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
