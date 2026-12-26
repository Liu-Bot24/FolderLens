import AppKit
import FolderLensCore

extension VerificationRunner {
    private static func makeDirectoryFixture(in dir:URL) async throws -> URL {
        let root = dir.appendingPathComponent("目录浏览",isDirectory:true)
        try await Task.detached {
            let fm = FileManager.default
            for sub in ["Set 2/Empty","Set 2/Album/Nested","Set 3","Set 4","Set 10"] {
                try fm.createDirectory(at:root.appendingPathComponent(sub),withIntermediateDirectories:true)
            }
            let png = Data(base64Encoded:"iVBORw0KGgoAAAANSUhEUgAAACgAAAAYCAIAAAAH5iiXAAAAaUlEQVR4nMXNUQaAQABAwT3JnnOPExERERERsUREREREdI/eLR7zPyGmQhFiKhXElYK4VhA3CuJWQdwpiHsF8aAgHhXEk4J4VhBnBfGiIF4VxJuCeFcQHwriU0F8KYhvBfGjIH4VxJ/iB9C5DCy9SgWVAAAAAElFTkSuQmCC")!
            for name in ["Set 2/01.png","Set 2/03.png","Set 2/Album/inside.png","Set 2/Album/Nested/deep.png","Set 10/01.png","Set 10/03.png"] {
                try png.write(to:root.appendingPathComponent(name))
            }
            for name in ["Set 2/02.txt","Set 2/04.md","Set 4/notes.txt","Set 10/00.txt"] {
                try Data("text".utf8).write(to:root.appendingPathComponent(name))
            }
        }.value
        return root
    }

    static func verifyFullScreenFolders(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        let b = w.browser, g = w.grid, v = w.viewer
        guard let dir = b.dataDir, let window = w.window, let fixtures = options.root else { throw VerificationError("缺少验证数据") }
        let root = try await makeDirectoryFixture(in:dir)
        let first = root.appendingPathComponent("Set 2",isDirectory:true)
        let last = root.appendingPathComponent("Set 10",isDirectory:true)
        try await Task.detached {
            try FileManager.default.copyItem(at:fixtures.appendingPathComponent("04-wide.mp4"),to:last.appendingPathComponent("02.mp4"))
        }.value
        func ready() async throws {
            try await waitUntil("等待目录",timeout:.seconds(8)) { b.hasSummary && !b.queryChanged && !b.isScanning && g.settled && !w.libraryUI.restoring }
        }
        func displayed(_ parent:URL, _ name:String) async throws {
            try await waitUntil("全屏显示 \(parent.lastPathComponent)/\(name)",timeout:.seconds(8)) {
                w.viewing && !w.transitioning && v.isImmersive && window.styleMask.contains(.fullScreen) &&
                b.root == parent && v.current?.name == name && v.current?.url.deletingLastPathComponent() == parent &&
                (v.isVideo ? v.media.file?.name == name : v.displayedID == v.currentID)
            }
            try r.check("选择跟随 \(name)",g.previewID == v.currentID && g.selected == IndexSet(integer:v.index))
        }
        func wheel(_ delta:Int32) throws {
            guard let raw = CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:delta,wheel2:0,wheel3:0),
                  let event = NSEvent(cgEvent:raw) else { throw VerificationError("无法构造滚轮事件") }
            v.canvas.scrollWheel(with:event)
        }
        func leave() async throws {
            w.exitViewer()
            try await waitUntil("返回列表",timeout:.seconds(7)) {
                !w.viewing && !w.transitioning && !w.exitingViewer && !window.styleMask.contains(.fullScreen)
            }
        }
        try r.check("访达排序脚本可编译",FinderAccess.validScript())
        let old = try JSONDecoder().decode(ViewerSettings.self,from:Data(#"{"percent":250,"seconds":5,"loop":false,"crossDirectories":false}"#.utf8))
        w.applyPreferences(old)
        try r.check("启动不沿用旧版保存的关闭状态",w.crossEnabled)
        var transferred = [Bool]()
        b.onScanStateChanged { [weak b] in
            if let b, b.advancingMedia { transferred.append(!b.queryChanged && b.hasSummary) }
        }
        var query = FileQuery(category:.all)
        query.ordinary = true
        b.open(first,initialQuery:query)
        try await ready()
        try r.check("图片、文本混排",try await rows(w).map(\.name) == ["01.png","02.txt","03.png","04.md"])
        w.fullScreenResult(0)
        try await displayed(first,"01.png")
        v.perform(.next)
        try r.check("全屏图片键跳过文本",v.index == 2,"\(v.index)")
        try await displayed(first,"03.png")
        guard let menuEvent = NSEvent.mouseEvent(with:.rightMouseDown,location:.zero,modifierFlags:[],
                  timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                  context:nil,eventNumber:2,clickCount:1,pressure:1),
              let cross = v.canvas.menu(for:menuEvent)?.item(withTitle:"全屏时跨目录浏览"),
              let action = cross.action else { throw VerificationError("缺少全屏开关") }
        try r.check("菜单开关已选中",cross.state == .on && NSApp.sendAction(action,to:cross.target,from:cross))
        try wheel(-1)
        try await Task.sleep(for:.milliseconds(180))
        try r.check("关闭开关停在本目录",!w.crossEnabled && b.root == first && v.index == 2)
        w.toggleCrossDirectory()
        v.perform(.next)
        v.perform(.previous)
        try await displayed(first,"01.png")
        try await Task.sleep(for:.milliseconds(120))
        try r.check("立即反向取消未完成的跨目录请求",b.root == first && v.index == 0 && b.historyCount == 1)
        v.perform(.next)
        try await displayed(first,"03.png")
        try wheel(-1)
        try await displayed(last,"01.png")
        try r.check("预检结果与当前查询版本一致",transferred == [true],"\(transferred)")
        try r.check("跳过空目录和无媒体目录",v.index == 1 && b.historyCount == 2 && b.query == query)
        try await r.mediaSnapshot("next-directory",window)
        v.perform(.next)
        try await displayed(last,"02.mp4")
        try r.check("视频不自动播放",v.media.player?.rate ?? 0 == 0)
        try wheel(-1)
        try await displayed(last,"03.png")
        v.perform(.next)
        try await Task.sleep(for:.milliseconds(180))
        try r.check("不循环到开头",b.root == last && v.index == 3)
        v.perform(.previous)
        v.perform(.previous)
        try await displayed(last,"01.png")
        // 后台正在核对当前目录时，保留一次有效的边界输入。
        let gate = DispatchSemaphore(value:0), entered = CancellationFlag()
        b.traversalProbe = {
            entered.set()
            _ = gate.wait(timeout:.now()+4)
        }
        defer { gate.signal(); b.traversalProbe = nil }
        b.pathsChanged([(path:"01.png",directory:false)])
        try await waitUntil("进入后台核对",timeout:.seconds(6)) { entered.isSet }
        b.traversalProbe = nil
        v.perform(.previous)
        gate.signal()
        try await displayed(first,"03.png")
        for _ in 0..<3 {
            try wheel(-1)
            try await displayed(last,"01.png")
            try wheel(1)
            try await displayed(first,"03.png")
        }
        try r.check("后台核对与多次往返",transferred.count == 8 && transferred.allSatisfy { $0 })
        try await leave()
        try r.check("返回列表保留当前图片",b.root == first && g.selected == [2] && g.previewID == b.results.id(at:2))
        b.back()
        try await ready()
        try r.check("历史位置正确",b.root == last && b.ordinary)
        w.enterViewer(1,autoplay:false)
        try wheel(1)
        try await Task.sleep(for:.milliseconds(120))
        try r.check("窗口模式不跨目录",b.root == last && v.index == 1 && v.canvas.menu(for:menuEvent)?.item(withTitle:"全屏时跨目录浏览") == nil)
        v.perform(.previous)
        try r.check("窗口查看保留所有文件顺序",v.index == 0)
        try await leave()
        b.open(first)
        try await ready()
        w.fullScreenResult(3)
        try await waitUntil("全屏文本",timeout:.seconds(6)) { v.reading && v.isImmersive && !w.transitioning }
        v.perform(.next)
        try await Task.sleep(for:.milliseconds(150))
        try r.check("全屏文本不跨目录",b.root == first && v.index == 3)
        try await leave()
        var filtered = query
        filtered.filter.formats = ["png"]
        filtered.ascending = false
        b.change(filtered)
        try await ready()
        w.fullScreenResult(1)
        try await displayed(first,"01.png")
        v.perform(.next)
        try await displayed(last,"03.png")
        try r.check("原格式筛选和倒序",b.results.count == 2 && v.index == 0 && b.query == filtered)
        try await leave()
        filtered.ordinary = nil
        filtered.maxLevels = 1
        b.open(first,initialQuery:filtered)
        try await ready()
        w.fullScreenResult(1)
        try await displayed(first,"01.png")
        try wheel(-1)
        try await Task.sleep(for:.milliseconds(150))
        try r.check("穿透模式不跨目录且不显示开关",b.root == first && v.index == 1 && v.canvas.menu(for:menuEvent)?.item(withTitle:"全屏时跨目录浏览") == nil)
        try await leave()
        guard let app = NSApp.delegate as? AppDelegate else { throw VerificationError("缺少应用入口") }
        app.application(NSApp,open:[last.appendingPathComponent("03.png")])
        try await displayed(last,"03.png")
        try r.check("访达首次打开默认普通浏览并跨目录",b.ordinary && w.crossEnabled)
        w.toggleCrossDirectory()
        try await leave()
        try r.check("退出全屏不重置开关",b.ordinary && !w.crossEnabled && w.crossSwitch.state == .off)
        app.application(NSApp,open:[first.appendingPathComponent("03.png")])
        try await displayed(first,"03.png")
        try wheel(-1)
        try await Task.sleep(for:.milliseconds(250))
        try r.check("再次打开不重置开关，停在目录末尾",b.ordinary && !w.crossEnabled && b.root == first && v.index == 2)
        try await leave()
        await withCheckedContinuation { continuation in w.libraryUI.finish { continuation.resume() } }
        guard let db = b.library, let data = try await Task.detached(operation:{try db.load()}).value else {
            throw VerificationError("未保存原主窗口")
        }
        let saved = try JSONDecoder().decode(SavedBrowser.self,from:data)
        try r.check("保留原主窗口目录、筛选与穿透模式",saved.directory == first && saved.query == filtered)

        let direct = root.appendingPathComponent("Direct",isDirectory:true)
        let ordered = ["30.png","10.png","2.png","1.png"]
        try await Task.detached {
            try FileManager.default.createDirectory(at:direct,withIntermediateDirectories:true)
            for name in ordered {
                try FileManager.default.copyItem(at:first.appendingPathComponent("01.png"),to:direct.appendingPathComponent(name))
            }
        }.value
        let picture = direct.appendingPathComponent("10.png",isDirectory:false)
        let descending = FinderOrder.match(picture,parent:direct.path,selected:picture.path,field:"name",ascending:false)
        try r.check("访达倒序与不匹配时回退",!descending.ascending &&
            FinderOrder.match(picture,parent:last.path,selected:picture.path,field:"size",ascending:false) == FinderOrder())
        let paused = CancellationFlag(), release = DispatchSemaphore(value:0)
        b.traversalProbe = { paused.set(); _ = release.wait(timeout:.now()+12) }
        defer { release.signal(); b.traversalProbe = nil; app.verificationOrder = nil }
        app.verificationOrder = descending
        window.orderOut(nil)
        app.application(NSApp,open:[picture])
        guard let opening = app.opening else { throw VerificationError("缺少访达看图窗口") }
        try await waitUntil("暂停扫描时已显示第一张",timeout:.seconds(8)) {
            paused.isSet && opening.visible && opening.displayed == picture && opening.frames.count >= 3
        }
        try r.check("先全屏显示原图，主窗口仍不可见",!window.isVisible && b.isScanning && opening.visible)
        for (delta,name) in [(-1,"2.png"),(-1,"1.png"),(1,"2.png")] {
            guard let raw = CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:Int32(delta),wheel2:0,wheel3:0),
                  let event = NSEvent(cgEvent:raw) else { throw VerificationError("滚轮事件失败") }
            opening.sendWheel(event)
            try await waitUntil("扫描期间切换到 \(name)",timeout:.seconds(2)) { opening.displayed?.lastPathComponent == name }
        }
        try r.check("目录扫描尚未完成即可往返切图",b.isScanning && !window.isVisible)
        b.traversalProbe = nil
        release.signal()
        try await displayed(direct,"2.png")
        try await waitUntil("完成查看器交接",timeout:.seconds(4)) { !opening.visible }
        try await leave()
        try r.check("退出全屏保留访达顺序及当前图片",try await rows(w).map(\.name) == ordered && g.selected == [2])
        app.verificationOrder = nil
        app.application(NSApp,open:[first.appendingPathComponent("01.png")])
        guard let again = app.opening else { throw VerificationError("没有进入看图") }
        again.escape()
        try await waitUntil("提前取消全屏后恢复普通目录",timeout:.seconds(8)) {
            b.hasSummary && !b.queryChanged && b.root == first && !w.opener.waiting && !w.viewing && window.isVisible
        }
        try r.check("提前 Esc 不回全屏，名称自然升序",!again.visible && !w.transitioning && b.query.sort == .name && b.query.ascending)
    }

    static func verifyDirectoryMode(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        let b = w.browser, g = w.grid
        guard let dir = b.dataDir, let window = w.window else { throw VerificationError("没有独立测试目录或窗口") }
        let root = try await makeDirectoryFixture(in:dir)
        let first = root.appendingPathComponent("Set 2",isDirectory:true)
        w.category(.images)
        w.showGrid()
        b.open(first)
        func ready() async throws {
            try await waitUntil("等待查询完成",timeout:.seconds(10)) {
                b.hasSummary && !b.queryChanged && !b.isScanning && g.settled && !w.libraryUI.restoring
            }
        }
        try await ready()
        try r.check("原穿透结果",b.results.count == 4)
        try r.check("模式入口",w.depthItem?.label == "浏览模式")
        try await prepareKeyboard(window)
        func pick(_ ordinary: Bool) throws {
            w.browseSegments.selectedSegment = ordinary ? 0 : 1
            guard let action = w.browseSegments.action,
                  NSApp.sendAction(action,to:w.browseSegments.target,from:w.browseSegments) else { throw VerificationError("模式分段未连接") }
        }
        w.browseButton.performClick(nil)
        try await waitUntil("模式面板显示",timeout:.seconds(4)) { w.browsePopover.isShown }
        try r.check("穿透浏览只显示层级",w.browseSegments.selectedSegment == 1 && w.crossSwitch.isHidden && !w.depthButton.isHidden)
        try pick(true)
        try await ready()
        guard let cv = g.collectionView else { throw VerificationError("缺少网格") }
        let path = IndexPath(item:0,section:0)
        func childNames() -> [String] { g.directories.urls.map(\.lastPathComponent) }
        func clickChild(_ i:Int) {
            let index = IndexPath(item:i,section:0)
            cv.selectionIndexPaths = [index]
            g.collectionView(cv,didSelectItemsAt:[index])
        }
        try r.check("默认开启且普通浏览只显示开关",w.crossEnabled && !w.crossSwitch.isHidden && w.depthButton.isHidden && w.browseOption.stringValue == "全屏时跨目录浏览")
        try r.check("直属文件和目录",b.ordinary && b.results.count == 2 && childNames() == ["Album","Empty"] && cv.numberOfItems(inSection:0) == 4,"\(childNames()) / \(b.results.count)")
        if case .finished(let s) = b.scanState { try r.check("不扫描子树",s.files == 4 && s.directories == 1,"\(s.files), \(s.directories)") }
        try r.check("目录不占预览序号",g.path(0).item == 2 && g.ordinal(g.path(1)) == 1)
        try await r.mediaSnapshot("directory-mode",window)
        w.browsePopover.close()
        guard let album = g.directories[0] else { throw VerificationError("缺少目录") }
        clickChild(0)
        try r.check("网格单击只选中",b.root == first && b.selectedChild == album && g.previewID == nil && g.selected.isEmpty)
        try await r.mediaSnapshot("grid",window)
        guard let cell = cv.item(at:path)?.view,
              let click = NSEvent.mouseEvent(with:.leftMouseDown,location:cell.convert(NSPoint(x:cell.bounds.midX,y:cell.bounds.midY),to:nil),
                  modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                  context:nil,eventNumber:1,clickCount:2,pressure:1) else { throw VerificationError("缺少网格单元格") }
        cv.mouseDown(with:click)
        try await ready()
        try r.check("双击实际网格单元格进入目录",b.root == album && childNames() == ["Nested"] && b.results.count == 1)
        b.back()
        try await ready()
        try r.check("返回恢复目录",b.root == first && b.selectedChild == album && cv.selectionIndexPaths == [path])
        g.switchView(details:true)
        try r.check("详情视图保留目录",g.table.numberOfRows == 4 && g.table.selectedRow == 0 && g.folderRows.file(2) == 0)
        g.table.selectRowIndexes([3],byExtendingSelection:false)
        try r.check("详情选择图片",g.selected == [1] && g.previewID == b.results.id(at:1) && b.selectedChild == nil)
        g.table.selectRowIndexes([1],byExtendingSelection:false)
        try r.check("详情单击只选中",b.root == first && b.selectedChild == g.directories[1] && g.previewID == nil)
        try await r.mediaSnapshot("details",window)
        g.openTableItem(1)
        try await ready()
        try r.check("进入空目录",b.root?.lastPathComponent == "Empty" && g.table.numberOfRows == 0 && g.emptyMessage != nil)
        b.up()
        try await ready()
        try r.check("上一级定位",b.root == first && g.table.selectedRow == 1)
        window.makeFirstResponder(g.table)
        guard let enter = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
            windowNumber:window.windowNumber,context:nil,characters:"\r",charactersIgnoringModifiers:"\r",
            isARepeat:false,keyCode:36) else { throw VerificationError("回车事件") }
        try r.check("回车进入选中目录",g.activate(enter))
        try await ready()
        try r.check("回车没有误开图片",!w.viewing && b.root?.lastPathComponent == "Empty")
        b.back()
        try await ready()
        g.table.selectRowIndexes([2],byExtendingSelection:false)
        let chosen = g.previewID
        let added = first.appendingPathComponent("A",isDirectory:true)
        let prior = b.reconciliations
        try await Task.detached { try FileManager.default.createDirectory(at:added,withIntermediateDirectories:false) }.value
        b.pathsChanged([(path:"A",directory:true)])
        try await waitUntil("增量目录",timeout:.seconds(8)) {
            b.reconciliations > prior && !b.reconciling && g.settled && g.directories.count == 3
        }
        try r.check("插入目录后保持文件选中",g.table.selectedRow == 3 && g.previewID == chosen && chosen != nil)
        var rules = b.query
        rules.filter.rules = [DirectoryRule(action:.exclude,target:.path,match:.equals,pattern:"A")]
        b.change(rules)
        try await ready()
        try r.check("目录规则排除目录后保留文件",g.table.selectedRow == 2 && g.previewID == chosen && childNames() == ["Album","Empty"])
        w.category(.all)
        try await ready()
        try r.check("全部文件仍走原查询",b.results.count == 4 && g.table.numberOfRows == 6)
        var q = b.query
        q.search = "inside"
        q.maxLevels = 2
        q.filter.formats = ["png"]
        b.change(q)
        try await ready()
        try r.check("搜索无文件仍能选择目录",b.results.count == 0 && g.table.numberOfRows == 2 && g.emptyMessage == nil)
        try pick(false)
        try await ready()
        try r.check("原筛选和层级仍然生效",b.query.filter == q.filter && b.query.search == q.search && b.query.maxLevels == 2 && b.results.count == 1 && g.directories.count == 0,"\(b.results.count)")
        q = b.query
        q.maxLevels = 1
        q.search = ""
        q.filter = BasicFilter()
        b.change(q)
        try await ready()
        try r.check("穿透一层无目录",b.results.count == 4 && g.table.numberOfRows == 4 && g.directories.count == 0)
        try await r.mediaSnapshot("direct-files",window)
    }
}
