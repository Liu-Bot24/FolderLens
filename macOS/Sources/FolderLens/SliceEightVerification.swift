import AppKit
import ImageIO
import FolderLensCore

extension VerificationRunner {
    static func checkFit(_ c:ViewerCanvas,_ r:Recorder,_ label:String) throws {
        c.display()
        let image = c.drawnRect, bounds = c.bounds
        let dw = bounds.width-image.width, dh = bounds.height-image.height
        r.metric("fitWidth."+label,Double(image.width))
        r.metric("fitHeight."+label,Double(image.height))
        try r.check(label+" 全屏适屏等比贴边",c.zoom == nil && c.scale > 1 && min(abs(dw),abs(dh)) <= 2 &&
                    dw >= -2 && dh >= -2 && abs(image.midX-bounds.midX) <= 1 && abs(image.midY-bounds.midY) <= 1,
                    "\(image) / \(bounds)")
    }

    static func rawView(_ o:Options,_ r:Recorder,_ w:MainWindowController) async throws {
        guard let root = o.root, let window = w.window else { throw VerificationError("需要 RAW 目录") }
        let b = w.browser, v = w.viewer, c = v.canvas
        b.open(root)
        try await waitUntil("样本",timeout:.seconds(15)) { b.hasSummary && w.grid.settled }
        let files = try await rows(w)
        try r.check("四对文件",files.count == 8)
        for i in files.indices where files[i].kind == .raw {
            let landscape = files[i].name == "DSC07042.ARW"
            w.grid.select(index:i)
            try await waitUntil("检查器",timeout:.seconds(6)) { w.preview.shown?.path == files[i].url.path }
            let p = w.preview.imageView.image
            try r.check("检查器内嵌方向 \(i)", w.preview.origin == .camera && p != nil &&
                        ((p?.width ?? 0) > (p?.height ?? 0)) == landscape)
            w.enterViewer(i)
            try await waitUntil("查看器",timeout:.seconds(6)) { v.displayedID == b.results.id(at:i) }
            c.setZoom(1)
            let expected = landscape ? "1616×1080" : "1080×1616"
            try r.check("相机预览 \(i)",c.image?.origin == .camera && c.scale == 1 &&
                        v.scaleText.contains("相机预览（"+expected+"）"),v.scaleText)
            if landscape {
                let subject = files[i]
                let stopped = try await Task.detached {
                    do {
                        _ = try OriginalWorker.decode(subject,cancel:CancellationFlag()) { child in child.terminate() }
                        return false
                    } catch is LibraryError { return true }
                }.value
                try r.check("完整解码进程退出不影响预览",stopped && c.image?.origin == .camera)
                let deadline = await Task.detached {
                    do {
                        _ = try OriginalWorker.decode(subject,cancel:CancellationFlag(),timeout:0)
                        return false
                    } catch { return error.localizedDescription.contains("超时") }
                }.value
                try r.check("完整解码达到时限后回收子进程",deadline && c.image?.origin == .camera)
                v.loadOriginal()
                try await Task.sleep(for:.milliseconds(50))
                let token = v.rawToken
                v.loadOriginal()
                try r.check("取消后台解码",token?.abandoned == true && v.rawToken == nil && c.image?.origin == .camera)
                let decodeStart = CACurrentMediaTime()
                var last = decodeStart, gap = 0.0
                let pulse = Timer(timeInterval:0.005,repeats:true) { _ in
                    MainActor.assumeIsolated {
                        let now = CACurrentMediaTime()
                        gap = max(gap,(now-last)*1000)
                        last = now
                    }
                }
                RunLoop.main.add(pulse,forMode:.common)
                defer { pulse.invalidate() }
                v.loadOriginal()
                try await waitUntil("完整解码",timeout:.seconds(20)) { v.rawToken == nil }
                r.metric("originalWaitMs",(CACurrentMediaTime()-decodeStart)*1000)
                let draw = CACurrentMediaTime()
                c.display()
                r.metric("redrawMs",(CACurrentMediaTime()-draw)*1000)
                try await Task.sleep(for:.milliseconds(50))
                pulse.invalidate()
                r.metric("originalMainGapMs",gap)
                try r.check("载入到首次绘制期间主线程响应",gap < 150,"\(gap) ms")
                try r.check("完整解码像素",v.scaleText.contains("RAW 完整解码（7008×4672）") &&
                            c.image?.width == 7008 && c.image?.height == 4672 && c.scale == 1,v.scaleText)
                if let shown = c.image {
                    let comparison = try await Task.detached {
                        let start = CACurrentMediaTime()
                        let direct = try ImageDecoding.original(subject.url,cancel:CancellationFlag()).cgImage
                        let cost = (CACurrentMediaTime()-start)*1000
                        guard let a = direct.dataProvider?.data, let b = shown.cgImage.dataProvider?.data,
                              let first = CFDataGetBytePtr(a), let second = CFDataGetBytePtr(b),
                              direct.width == shown.width, direct.height == shown.height,
                              direct.colorSpace?.model == shown.cgImage.colorSpace?.model else { return (false,cost) }
                        return withExtendedLifetime((a,b)) {
                            for y in 0..<direct.height {
                                if memcmp(first+y*direct.bytesPerRow,second+y*shown.cgImage.bytesPerRow,direct.width*4) != 0 {
                                    return (false,cost)
                                }
                            }
                            return (true,cost)
                        }
                    }.value
                    r.metric("directReferenceMs",comparison.1)
                    try r.check("独立完整解码与参考像素逐行一致",comparison.0)
                }
            } else if i == 2 {
                v.loadOriginal()
                try await waitUntil("竖拍完整解码",timeout:.seconds(20)) { v.rawToken == nil }
                try r.check("竖拍方向",v.scaleText.contains("RAW 完整解码（4672×7008）"),v.scaleText)
            }
            w.exitViewer()
        }
        var q = b.query
        q.filter.hidePairedRAW = true
        b.change(q)
        try await waitUntil("配对筛选",timeout:.seconds(5)) { !b.queryChanged }
        let filtered = try await rows(w)
        try r.check("只留 JPG",filtered.count == 4 && filtered.allSatisfy { $0.kind == .image })
        q.filter = BasicFilter()
        b.change(q)
        try await waitUntil("解除筛选",timeout:.seconds(5)) { b.results.count == 8 }
        w.enterViewer(0)
        try await waitUntil("适屏",timeout:.seconds(6)) { v.displayedID != nil }
        let mid = CGPoint(x:c.bounds.midX,y:c.bounds.midY)
        c.beginPress(mid)
        try await Task.sleep(for:.milliseconds(130))
        try r.check("未到阈值",!c.holding && c.zoom == nil)
        try await Task.sleep(for:.milliseconds(130))
        try r.check("默认长按",c.holding && c.zoom == 2.5 && v.scaleText.contains("相机预览"))
        c.dragPress(CGPoint(x:mid.x+100,y:mid.y),delta:.zero)
        try r.check("跟随指针",c.offset.x < 0)
        c.endPress()
        try r.check("松开恢复",c.zoom == nil && c.offset == .zero)
        // 原版“局部放大镜”：画面比例不变，只在指针处显示放大区域，跟随指针，松开消失。
        let whole = v.settings
        var lensSettings = whole
        lensSettings.lens = true
        v.saveSettings(lensSettings)
        c.beginPress(mid)
        try await Task.sleep(for:.milliseconds(260))
        try r.check("局部放大镜",c.holding && c.lens == mid && c.zoom == nil && c.detailZoom == 2.5)
        c.dragPress(CGPoint(x:mid.x+40,y:mid.y),delta:.zero)
        c.display()
        try r.check("放大镜跟随指针",c.lens == CGPoint(x:mid.x+40,y:mid.y) && c.offset == .zero && c.lensLabel.contains("250%"))
        try await r.mediaSnapshot("lens",window)
        c.endPress()
        try r.check("松开收起放大镜",c.lens == nil && !c.holding && c.zoom == nil)
        // 翻页会重置画布：放大镜和它的细节倍率不能留到下一张。
        let shown = c.image
        c.beginPress(mid)
        try await Task.sleep(for:.milliseconds(260))
        try r.check("放大镜已出现",c.lens == mid)
        c.reset()
        try r.check("换图收起放大镜",c.lens == nil && !c.holding && c.detailZoom == nil)
        c.display(shown)
        c.endPress()
        v.saveSettings(whole)
        c.beginPress(mid)
        c.dragPress(CGPoint(x:mid.x+12,y:mid.y),delta:.zero)
        try await Task.sleep(for:.milliseconds(280))
        try r.check("拖动不触发",!c.holding && c.zoom == nil)
        c.endPress()
        let anchor = CGPoint(x:mid.x+102,y:mid.y-60)
        func hold() async throws {
            c.beginPress(CGPoint(x:anchor.x-2,y:anchor.y))
            c.dragPress(anchor,delta:CGPoint(x:2,y:0))
            try await waitUntil("临时放大",timeout:.seconds(1)) { c.holding }
        }
        let old = c.scale
        try await hold()
        try r.check("非中心锚点含阈值内微移",
            abs((anchor.x-c.center.x)/c.scale - 102/old) < 0.01 &&
            abs((anchor.y-c.center.y)/c.scale + 60/old) < 0.01)
        c.setZoom(2.5)
        c.endPress()
        try r.check("手动倍率保留",c.zoom == 2.5 && c.offset == .zero)
        c.pan(38,25)
        try await hold()
        try r.check("倍率相等长按不移动",c.offset == CGPoint(x:38,y:25))
        // 旋转后相机预览短边需要比视口宽，才能保留平移量。
        // 同时验证宽屏在 250% 下的实际边界，再以有溢出的倍率验证完整偏移。
        guard let preview = c.image else { throw VerificationError("缺少相机预览") }
        let margin = (CGFloat(preview.sourcePixelHeight)*2.5-c.viewport.width)/(2*c.backing)
        if margin < 25 {
            c.rotate(1)
            try r.check("宽屏旋转不超出图像边界",abs(c.offset.x-max(0,margin)) < 0.01)
            c.rotate(-1)
            c.setZoom((max(c.viewport.width,c.viewport.height)+100*c.backing)/CGFloat(min(preview.sourcePixelWidth,preview.sourcePixelHeight)))
            c.pan(38,25)
            try await hold()
        }
        c.rotate(1)
        c.endPress()
        try r.check("长按中旋转保留偏移",c.turns == 1 && c.offset == CGPoint(x:25,y:-38))
        c.rotate(-1)
        c.setZoom(2)
        try await hold()
        c.magnify(by:1.2,at:anchor)
        c.endPress()
        try r.check("捏合基于长按前状态",abs(c.scale-2.4) < 0.001 && !c.holding)
        c.setZoom(nil)
        v.fullscreen()
        try await waitUntil("全屏",timeout:.seconds(10)) { v.isImmersive && !w.transitioning }
        try checkFit(c,r,"RAW")
        r.metric("screenWidthPixels",Double(c.bounds.width*c.backing))
        r.metric("screenHeightPixels",Double(c.bounds.height*c.backing))
        let hud = v.hud, rect = v.view.bounds
        let center = CGPoint(x:rect.midX,y:rect.midY)
        for (i,point) in [CGPoint(x:rect.midX,y:rect.maxY-3),CGPoint(x:rect.midX,y:3),
                          CGPoint(x:3,y:rect.midY),CGPoint(x:rect.maxX-3,y:rect.midY)].enumerated() {
            hud.motion(point)
            try r.check("边缘唤出 \(i)",!hud.panels[i].isHidden && hud.panels[i].alphaValue == 1)
            if i == 3 {
                try await waitUntil("EXIF",timeout:.seconds(6)) { hud.info.stringValue.contains("ISO") }
                try r.check("信息面板标题",!hud.infoName.stringValue.isEmpty && hud.infoName.stringValue == v.titleText)
                try r.check("相机信息",!hud.info.stringValue.contains("相机　未知") && hud.info.stringValue.contains("7008"))
            }
            if i == 1 || i == 3 {
                for dark in [false,true] {
                    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
                    try await Task.sleep(for:.milliseconds(300))
                    let darkPanels = hud.panels.allSatisfy { $0.effectiveAppearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua }
                    try r.check("强制深色 HUD \(i) \(dark)",darkPanels)
                    if i == 1 {
                        let views = hud.slide.superview?.subviews ?? []
                        let buttons = views.compactMap { $0 as? NSButton }.filter { !($0 is NSPopUpButton) }
                        try r.check("单行图标、提示及 RAW 操作 \(dark)",buttons.count == 10 &&
                            views.contains(hud.wheel) && views.contains(hud.press) && hud.position.stringValue.contains(" / ") &&
                            buttons.allSatisfy { $0.image != nil && !$0.isBordered && $0.toolTip != nil } &&
                            hud.raw.isDescendant(of:hud.panels[1]) && !hud.raw.isHidden &&
                            hud.panels.filter { !$0.isHidden }.count == 1 && hud.panels[1].frame.height < 70)
                    }
                    try await r.mediaSnapshot("edge-\(i)-\(dark ? "dark":"light")",window)
                }
            }
            hud.motion(center)
            try await waitUntil("移开淡出",timeout:.seconds(2)) { hud.panels[i].isHidden }
        }
        // motion() 只注入应用内事件，系统指针可能留在另一块显示器上。
        // 保留实际窗口命中检查；只在必要时临时定位，用户已移走时不覆盖新位置。
        var restore: (CGPoint,CGPoint)?
        if !rect.contains(v.view.convert(window.mouseLocationOutsideOfEventStream,from:nil)),
           let saved = CGEvent(source:nil)?.location, let primary = NSScreen.screens.first {
            let point = window.convertPoint(toScreen:v.view.convert(center,to:nil))
            let destination = CGPoint(x:point.x,y:primary.frame.maxY-point.y)
            guard CGWarpMouseCursorPosition(destination) == .success else { throw VerificationError("无法定位测试指针") }
            restore = (saved,destination)
        }
        defer {
            if let (saved,target) = restore, let point = CGEvent(source:nil)?.location,
               hypot(point.x-target.x,point.y-target.y) < 2 { CGWarpMouseCursorPosition(saved) }
        }
        hud.motion(center)
        do { try await waitUntil("空闲指针",timeout:.seconds(4)) { hud.cursorHidden } }
        catch { throw VerificationError("空闲指针超时 "+hud.cursorState) }
        guard let secondary = NSEvent.mouseEvent(with:.rightMouseDown,location:c.convert(center,to:nil),
            modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
            context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw VerificationError("无法生成右键事件") }
        // 右键如今会进入 AppKit 的同步菜单跟踪循环。只关闭这次测试弹出的菜单。
        @MainActor final class Tracker: NSObject {
            var opened = false
            @objc func closeMenu(_ timer: Timer) { (timer.userInfo as? NSMenu)?.cancelTracking() }
            @objc func started(_ note: Notification) {
                MainActor.assumeIsolated {
                    guard let menu = note.object as? NSMenu, menu.item(withTitle:"锁定缩放") != nil else { return }
                    opened = true
                    let timer = Timer(timeInterval:0.15,target:self,selector:#selector(closeMenu),userInfo:menu,repeats:false)
                    RunLoop.main.add(timer,forMode:.eventTracking)
                }
            }
        }
        let tracker = Tracker()
        NotificationCenter.default.addObserver(tracker,selector:#selector(Tracker.started),name:NSMenu.didBeginTrackingNotification,object:nil)
        window.sendEvent(secondary)
        NotificationCenter.default.removeObserver(tracker)
        try r.check("静止右键弹出图片菜单并恢复指针",tracker.opened && !hud.cursorHidden)
        try await waitUntil("重新空闲",timeout:.seconds(4)) { hud.cursorHidden }
        let menu = NSMenu()
        NotificationCenter.default.post(name:NSMenu.didBeginTrackingNotification,object:menu)
        try r.check("菜单开始恢复指针",!hud.cursorHidden)
        hud.motion(center)
        try await Task.sleep(for:.milliseconds(1800))
        try r.check("菜单内不隐藏指针",!hud.cursorHidden)
        NotificationCenter.default.post(name:NSMenu.didEndTrackingNotification,object:menu)
        try await waitUntil("菜单结束后恢复计时",timeout:.seconds(4)) { hud.cursorHidden }
        hud.motion(center)
        try r.check("活动恢复指针",!hud.cursorHidden)
        // 原版胶片条：顶部浮层列出全部结果并选中当前项，点选即切换文件，列表跟随。
        hud.motion(CGPoint(x:rect.midX,y:rect.maxY-3))
        let here = v.index, other = here == 0 ? 1 : 0
        try r.check("胶片条选中当前项",hud.strip.itemCount == b.results.count &&
                    hud.strip.collection.selectionIndexPaths == [IndexPath(item:here,section:0)])
        hud.strip.collectionView(hud.strip.collection,didSelectItemsAt:[IndexPath(item:other,section:0)])
        try await waitUntil("胶片条切换",timeout:.seconds(6)) { v.currentID == b.results.id(at:other) }
        try r.check("胶片条切换后列表跟随且焦点回画布",w.grid.previewID == b.results.id(at:other) &&
                    window.firstResponder === c && hud.title.stringValue.hasPrefix("\(other+1) / "),
                    "grid=\(String(describing:w.grid.previewID)) want=\(String(describing:b.results.id(at:other))) " +
                    "responder=\(String(describing:window.firstResponder)) title=\(hud.title.stringValue)")
        hud.motion(center)
        w.exitViewer()
        try await waitUntil("离开全屏",timeout:.seconds(9)) { !w.exitingViewer }
    }

    nonisolated static func motionFixtures(_ dir:URL) throws {
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        for gif in [true,false] {
            let url = dir.appendingPathComponent(gif ? "1.gif" : "3.png")
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL,gif ? "com.compuserve.gif" as CFString : "public.png" as CFString,3,nil)
            else { throw VerificationError("无法生成动图") }
            let dictionary = gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyPNGDictionary
            let loop = gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyAPNGLoopCount
            let delay = gif ? kCGImagePropertyGIFDelayTime : kCGImagePropertyAPNGDelayTime
            CGImageDestinationSetProperties(dest,[dictionary:[loop:0]] as CFDictionary)
            for i in 0..<3 {
                guard let ctx = CGContext(data:nil,width:128,height:128,bitsPerComponent:8,bytesPerRow:512,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
                else { throw VerificationError("位图创建失败") }
                ctx.setFillColor(red:i == 0 ? 1:0,green:i == 1 ? 1:0,blue:i == 2 ? 1:0,alpha:1)
                ctx.fill(CGRect(x:0,y:0,width:128,height:128))
                CGImageDestinationAddImage(dest,ctx.makeImage()!,[dictionary:[delay:0.3]] as CFDictionary)
            }
            guard CGImageDestinationFinalize(dest) else { throw VerificationError("生成动图失败") }
        }
        try Data("text".utf8).write(to:dir.appendingPathComponent("2.txt"))
    }

    static func motion(_ r:Recorder,_ w:MainWindowController) async throws {
        guard let data = w.browser.dataDir else { throw VerificationError("缺少独立目录") }
        let dir = data.appendingPathComponent("motion",isDirectory:true)
        try await Task.detached { try motionFixtures(dir) }.value
        let b = w.browser, v = w.viewer
        w.category(.all)
        w.showGrid()
        b.open(dir)
        try await waitUntil("动图夹具",timeout:.seconds(10)) { b.hasSummary && w.grid.settled }
        try r.check("图片间含文本",b.results.count == 3 && b.results.kind(at:1) == .text)
        func check(_ player:AnimationPlayer, _ view:NSView) async throws {
            try await waitUntil("三帧",timeout:.seconds(4)) { player.count == 3 && player.playing }
            player.restart()
            for (i,name) in ["red","green","blue"].enumerated() {
                try await waitUntil("帧 \(i)",timeout:.seconds(3)) { player.label.stringValue == "\(i+1) / 3" }
                let pair = try sampleCenter(view,expecting:fixtureColor(name)!)
                try r.check("帧颜色 \(i)",pair.sampled.close(to:pair.expected,tolerance:0.32),"\(pair.sampled)")
            }
            player.toggle()
            try await Task.sleep(for:.milliseconds(420))
            try r.check("暂停",player.index == 2 && !player.playing)
            player.restart()
            try await waitUntil("重播",timeout:.seconds(1)) { player.index == 0 && player.playing }
            player.toggle()
            player.toggle()
            try await waitUntil("继续",timeout:.seconds(2)) { player.index == 1 }
        }
        for i in [0,2] {
            w.grid.select(index:i)
            try await check(w.preview.animation,w.preview.imageView)
            w.enterViewer(i)
            try await check(v.animation,v.canvas)
            v.canvas.setZoom(2)
            try r.check("缩放暂停",!v.animation.playing && !w.preview.animation.playing)
            v.canvas.setZoom(nil)
            try r.check("适屏继续",v.animation.playing)
            w.exitViewer()
            w.grid.select(index:1)
            try r.check("切换停止",v.animation.count == 0 && w.preview.animation.count == 0)
        }
        let settings = ViewerSettings(percent:375,seconds:1,loop:false)
        try r.check("默认设置",v.settings == ViewerSettings())
        v.saveSettings(settings)
        await withCheckedContinuation { continuation in v.settingsQueue.async { continuation.resume() } }
        let read = await Task.detached { ViewerSettings.read(data) }.value
        try r.check("隔离持久化",read == settings)
        w.grid.select(index:0)
        try await waitUntil("选中第一张",timeout:.seconds(3)) { w.grid.previewID == b.results.id(at:0) }
        v.suspendVerificationDecodes(true)
        defer { v.suspendVerificationDecodes(false) }
        func slideState() -> String {
            func find(_ menu: NSMenu?) -> NSMenuItem? {
                for item in menu?.items ?? [] {
                    if item.action == #selector(MainWindowController.slides) { return item }
                    if let found = find(item.submenu) { return found }
                }
                return nil
            }
            let item = find(NSApp.mainMenu)
            return "viewing=\(w.viewing) preview=\(String(describing:w.grid.previewID)) first=\(String(describing:b.results.id(at:0))) " +
                "kind=\(String(describing:b.results.kind(at:0))) item=\(item?.title ?? "nil") " +
                "valid=\(item.map { w.validateMenuItem($0) } ?? false) target=\(item?.target === w) active=\(NSApp.isActive)"
        }
        // 与键盘按下 ⇧⌘F 相同的事件：由系统按当前键盘布局给出字符。手工填写字符的事件缺少布局信息，
        // 菜单不会按 ⇧ 匹配。
        guard let key = CGEvent(keyboardEventSource:CGEventSource(stateID:.privateState),virtualKey:3,keyDown:true) else {
            throw VerificationError("无法创建快捷键")
        }
        key.flags = [.maskCommand,.maskShift]
        guard let event = NSEvent(cgEvent:key),
              NSApp.mainMenu?.performKeyEquivalent(with:event) == true else { throw VerificationError("幻灯片快捷键：\(slideState())") }
        try await Task.sleep(for:.milliseconds(1250))
        try r.check("加载超过间隔仍停在原图",v.sliding && v.currentID == b.results.id(at:0) && v.displayedID == nil)
        v.suspendVerificationDecodes(false)
        try await waitUntil("第一张",timeout:.seconds(3)) { v.displayedID == b.results.id(at:0) }
        v.canvas.beginPress(.zero)
        try await Task.sleep(for:.milliseconds(260))
        try r.check("设置长按倍率",v.canvas.zoom == 3.75)
        v.canvas.endPress()
        w.slides()
        try r.check("暂停提示",!v.hud.groupNote.isHidden && v.hud.groupLabel.stringValue == "幻灯片已暂停。",v.hud.groupLabel.stringValue)
        try await Task.sleep(for:.milliseconds(1100))
        try r.check("暂停不翻页",!v.sliding && v.currentID == b.results.id(at:0))
        w.slides()
        try r.check("开始提示停留时间",v.hud.groupLabel.stringValue == "幻灯片 · 每张图片停留 1 秒 · ⇧⌘F 暂停",v.hud.groupLabel.stringValue)
        let start = ContinuousClock.now
        try await waitUntil("跳过文本",timeout:.seconds(3)) { v.displayedID == b.results.id(at:2) }
        r.metric("slideMs",ms(.now-start))
        try r.check("间隔",ms(.now-start) >= 990)
        try await waitUntil("末尾停止",timeout:.seconds(3)) { !v.sliding }
        try r.check("末尾提示",!v.hud.groupNote.isHidden && v.hud.groupLabel.stringValue == "幻灯片已到末尾。",v.hud.groupLabel.stringValue)
        v.saveSettings(ViewerSettings(percent:375,seconds:1,loop:true))
        await withCheckedContinuation { continuation in v.settingsQueue.async { continuation.resume() } }
        let looped = await Task.detached { ViewerSettings.read(data) }.value
        try r.check("循环设置持久化",looped.loop)
        w.slides()
        try await waitUntil("循环",timeout:.seconds(3)) { v.displayedID == b.results.id(at:0) }
        try shortcut("\u{1b}",code:53,command:false)
        try r.check("Esc 结束",!w.viewing && !v.sliding)

        guard let catalog = b.catalog else { throw VerificationError("缺少临时索引") }
        let image = try await rows(w)[2]
        for placeholder in [true,false] {
            try await Task.detached {
                var file = image
                file.placeholder = placeholder
                if !placeholder { try Data("damaged".utf8).write(to:file.url,options:.atomic) }
                try catalog.store([file],generation:1)
            }.value
            w.grid.select(index:0)
            w.slides()
            try await waitUntil("自动翻至异常图",timeout:.seconds(6)) {
                v.currentID == b.results.id(at:2) && !v.message.isHidden &&
                v.message.stringValue.contains(placeholder ? "未下载" : "无法读取")
            }
            let menu = NSMenuItem(title:"",action:#selector(MainWindowController.slides),keyEquivalent:" ")
            _ = w.validateMenuItem(menu)
            try r.check("异常终止并同步命令 \(placeholder)",!v.sliding && v.slideTimer == nil &&
                        menu.title == "播放幻灯片" && v.hud.slide.toolTip == "播放幻灯片（⇧⌘F）",
                        "sliding=\(v.sliding) timer=\(v.slideTimer != nil) menu=\(menu.title) tip=\(v.hud.slide.toolTip ?? "")")
            v.show(0)
            try await waitUntil("回到正常图",timeout:.seconds(3)) { v.displayedID == b.results.id(at:0) }
            try r.check("手动回退不恢复播放",!v.sliding && v.slideTimer == nil)
            w.exitViewer()
        }
    }
}
