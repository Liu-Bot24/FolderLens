import AppKit
import AVKit
import FolderLensCore
import ImageIO

extension VerificationRunner {
    private nonisolated static func makeInspectorFiles(_ root:URL, fixtures:URL, artwork:URL?) throws {
        let fm = FileManager.default
        for name in ["精选","原片"] {
            try fm.createDirectory(at:root.appendingPathComponent(name),withIntermediateDirectories:true)
        }
        let pic = artwork?.appendingPathComponent("s29.webp") ?? fixtures.appendingPathComponent("02-image.png")
        let other = artwork?.appendingPathComponent("s28.webp") ?? pic
        let video = artwork?.appendingPathComponent("lake.mp4") ?? fixtures.appendingPathComponent("04-wide.mp4")
        try fm.copyItem(at:other,to:root.appendingPathComponent("01 清晨." + other.pathExtension))
        try fm.copyItem(at:pic,to:root.appendingPathComponent("02 松林湖畔." + pic.pathExtension))
        try fm.copyItem(at:video,to:root.appendingPathComponent("04 日落延时.mp4"))
        let file = root.appendingPathComponent("03 长图.png")
        guard let context = CGContext(data:nil,width:700,height:2800,bitsPerComponent:8,bytesPerRow:0,
                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw VerificationError("长图画布")
        }
        for i in 0..<28 {
            context.setFillColor(red:0.12,green:0.24+CGFloat(i)/50,blue:0.6,alpha:1)
            context.fill(CGRect(x:0,y:100*i,width:700,height:100))
        }
        guard let png = CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil),
              let image = context.makeImage() else { throw VerificationError("长图编码") }
        CGImageDestinationAddImage(png,image,nil)
        if !CGImageDestinationFinalize(png) { throw VerificationError("长图写入") }
        let note = "# 风从湖面来\n\n清晨走到木栈道尽头，湖面平静，远处的山还带着薄雾。\n\n## 湖畔拍摄清单\n\n"
        let list = "- 检查相机电池与存储卡\n- 带上广角镜头和偏振镜\n- 等日落后再拍一次倒影\n\n"
        try Data((note+String(repeating:list,count:20)).utf8).write(to:root.appendingPathComponent("05 湖畔手记.md"))
        try Data(String(repeating:"湖畔拍摄清单\n电池、存储卡、广角镜头、偏振镜\n\n",count:2000).utf8)
            .write(to:root.appendingPathComponent("06 拍摄清单.txt"))
    }

    static func verifyInspector(_ options:Options, _ r:Recorder, _ w:MainWindowController) async throws {
        let b = w.browser, g = w.grid, p = w.preview, bar = p.actions
        guard let directory = b.dataDir, let fixtures = options.root, let window = w.window,
              let split = w.tree.parent as? NSSplitViewController else { throw VerificationError("没有检查器测试数据") }
        let root = directory.appendingPathComponent("秋日旅拍/02 湖畔",isDirectory:true)
        let art = options.values["art"].map { URL(fileURLWithPath:$0,isDirectory:true) }
        try await Task.detached { try makeInspectorFiles(root,fixtures:fixtures,artwork:art) }.value
        var q = FileQuery(category:.all)
        q.ordinary = true
        w.showGrid()
        b.open(root,initialQuery:q)
        w.syncControls()
        try await waitUntil("全部首层文件",timeout:.seconds(10)) { b.hasSummary && !b.queryChanged && g.settled }
        try r.check("六个直属文件",b.results.count == 6 && g.directories.count == 2)
        try await prepareKeyboard(window)
        window.makeFirstResponder(g.document)
        let items = try await rows(w)
        let image = p.imageView
        func ready(_ i:Int) async throws {
            try await waitUntil("检查器 \(i)",timeout:.seconds(8)) {
                !p.isLoading && p.selectedFile?.url == items[i].url && b.results.id(at:i) == g.previewID
            }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func snapshot(_ key:String) async throws {
            try await Task.sleep(for:.milliseconds(160))
            try await r.mediaSnapshot(key,window)
        }
        func wheel(_ view:NSView, _ amount:Int32) throws {
            guard let raw = CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:amount,wheel2:0,wheel3:0),
                  let event = NSEvent(cgEvent:raw) else { throw VerificationError("滚轮事件") }
            view.scrollWheel(with:event)
        }
        func drag(_ dy:CGFloat, double:Bool = false) throws {
            let d = p.divider
            let start = d.convert(NSPoint(x:d.bounds.midX,y:d.bounds.midY),to:nil)
            func event(_ type:NSEvent.EventType,_ offset:CGFloat) throws -> NSEvent {
                guard let e = NSEvent.mouseEvent(with:type,location:NSPoint(x:start.x,y:start.y-offset),
                      modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                      context:nil,eventNumber:1,clickCount:double ? 2 : 1,pressure:1) else {
                    throw VerificationError("分隔线事件")
                }
                return e
            }
            d.mouseDown(with:try event(.leftMouseDown,0))
            if !double { d.mouseDragged(with:try event(.leftMouseDragged,dy)) }
            d.mouseUp(with:try event(.leftMouseUp,dy))
            p.view.layoutSubtreeIfNeeded()
        }
        func checkBar(_ name:String) throws {
            window.contentView?.layoutSubtreeIfNeeded()
            p.view.layoutSubtreeIfNeeded()
            let pane = p.view.convert(p.view.bounds,to:nil)
            let tools = bar.convert(bar.bounds,to:nil)
            let right = bar.full.convert(bar.full.bounds,to:nil)
            r.metric(name+"Width",pane.width)
            r.metric(name+"RightInset",window.frame.width-right.maxX)
            try r.check(name+"完整位于窗口内",tools.minX >= pane.minX && tools.maxX <= pane.maxX+0.5 &&
                        right.maxX <= window.frame.width-6 && pane.maxX <= window.frame.width+0.5,
                        "pane=\(pane) bar=\(tools) right=\(right) window=\(window.frame)")
            let visible = bar.subviews.filter { !$0.isHidden }.sorted { $0.frame.minX < $1.frame.minX }
            try r.check(name+"单行工具",!bar.isHidden && !bar.full.isHidden && !bar.windowed.isHidden &&
                visible.allSatisfy { bar.bounds.contains($0.frame) && $0.frame.width > 1 } &&
                zip(visible,visible.dropFirst()).allSatisfy { $0.frame.maxX <= $1.frame.minX },
                "\(bar.bounds) \(visible.map(\.frame))")
        }

        g.select(index:1)
        try await ready(1)
        try checkBar("横图")
        let width = p.view.frame.width, originalFrame = window.frame
        let fit = image.effectiveZoom
        r.metric("initialWidth",width)
        try r.check("横图充分利用窗格宽度",image.imageRect.width >= width-34 && width >= 350 && bar.position.stringValue == "2 / 6",
                    "\(image.imageRect) \(width) \(bar.position.stringValue)")
        try await snapshot("photo")
        bar.increase.performClick(nil)
        try r.check("放大",image.effectiveZoom > fit)
        bar.decrease.performClick(nil)
        try r.check("缩小",abs(image.effectiveZoom-fit) < 0.01)
        try choosePreviewZoom(p,100)
        try r.check("实际像素",image.zoom == 1 && bar.zoom.title == "100%")
        try choosePreviewZoom(p,0)
        bar.wide.performClick(nil)
        try await Task.sleep(for:.milliseconds(380))
        try await waitUntil("加宽和临时收起左栏",timeout:.seconds(3)) {
            p.view.frame.width > width+120 && split.splitViewItems[0].isCollapsed
        }
        r.metric("wideWidth",p.view.frame.width)
        try checkBar("加宽")
        try await snapshot("wide")
        bar.wide.performClick(nil)
        try await waitUntil("还原原窗格",timeout:.seconds(3)) {
            abs(p.view.frame.width-width)<0.75 && !split.splitViewItems[0].isCollapsed
        }
        try r.check("加宽可逆且主窗口不动",abs(window.frame.width-originalFrame.width)<2,"\(originalFrame.width) / \(window.frame.width)")
        try wheel(image,-1)
        try await ready(2)
        try r.check("长图自动等宽并从顶部开始",image.widthIntent && image.overflowing && abs(image.imageRect.minY-4)<1)
        try wheel(image,-1)
        let before = image.imageRect
        try r.check("滚轮阅读长图，不跳文件",before.minY < 0 && g.selected == [2])
        let initial = image.frame.height
        try drag(75)
        try r.check("拖动横线保留长图位置",abs(image.frame.height-initial-75)<3 && abs(before.minY-image.imageRect.minY)<2,
                    "\(initial) → \(image.frame.height), \(before.minY) → \(image.imageRect.minY)")
        let expanded = image.frame.height
        try await snapshot("drag")
        p.infoHeader.performClick(nil)
        p.view.layoutSubtreeIfNeeded()
        try r.check("折叠信息",p.collapsed && image.frame.height > expanded)
        p.infoHeader.performClick(nil)
        p.view.layoutSubtreeIfNeeded()
        try r.check("还原手调高度",abs(image.frame.height-expanded)<2 && !p.collapsed)
        bar.next.performClick(nil)
        try await ready(3)
        try r.check("切换媒体保留手调高度",abs(image.frame.height-expanded)<3 && !bar.previous.isHidden && bar.zoom.isHidden)
        try drag(0,double:true)
        try r.check("双击恢复自动",p.preferredInfoHeight == nil && w.viewer.settings.inspectorInfoHeight == nil)
        try checkBar("视频")
        try await snapshot("video")
        p.media.playPause()
        try await waitUntil("静音视频播放",timeout:.seconds(8)) { p.media.videoReady && p.media.player?.isMuted == true }
        try await snapshot("playing")
        let center = p.media.convert(NSPoint(x:p.media.bounds.midX,y:p.media.bounds.midY),to:nil)
        guard let raw = CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:1,wheel2:0,wheel3:0),
              let roll = NSEvent(cgEvent:raw) else { throw VerificationError("视频滚轮") }
        try r.check("播放区滚轮命中",w.browseVideo(with:roll,at:center))
        try await ready(2)
        try r.check("视频滚轮切回图片并停止播放",g.selected == [2] && p.media.player == nil)
        bar.next.performClick(nil)
        try await ready(3)
        bar.next.performClick(nil)
        try await ready(4)
        let reader = p.reader
        try r.check("Markdown 排版并退出视频",reader.formatted != nil && !bar.source.isHidden && p.media.player == nil)
        try checkBar("Markdown")
        try await snapshot("markdown")
        bar.source.performClick(nil)
        try await waitUntil("查看原文",timeout:.seconds(5)) { !reader.loading && reader.formatted == nil && reader.text.string.hasPrefix("# 风") }
        let oldFont = reader.text.font?.pointSize ?? 0
        bar.larger.performClick(nil)
        try r.check("原文增大字号",(reader.text.font?.pointSize ?? 0) > oldFont && !bar.smaller.isHidden)
        bar.smaller.performClick(nil)
        bar.next.performClick(nil)
        try await ready(5)
        try r.check("文本可选中且读取超过 4 KiB",reader.text.isSelectable && reader.text.string.utf8.count > 4096 && !bar.previous.isHidden)
        try wheel(reader.text,-1)
        try r.check("滚轮滚正文",reader.text.visibleRect.minY > 0 && g.selected == [5])
        reader.text.scrollToEndOfDocument(nil)
        try wheel(reader.text,-1)
        try await waitUntil("读入下一段",timeout:.seconds(4)) { !reader.loading && (reader.page?.start ?? 0) > 0 }
        try r.check("分段加载不抢焦点",window.firstResponder !== reader.text)
        try await snapshot("text")
        bar.previous.performClick(nil)
        try await ready(4)
        try r.check("切回 Markdown 排版",reader.formatted != nil && b.query == q)
        g.select(index:1)
        try await ready(1)
        window.appearance = NSAppearance(named:.darkAqua)
        try await snapshot("dark")
        w.positionInspector(width:274)
        try await Task.sleep(for:.milliseconds(280))
        window.contentView?.layoutSubtreeIfNeeded()
        try checkBar("窄栏")
        try r.check("实际宽度小于 280 点",p.view.frame.width <= 280 && p.view.frame.width >= 260,"\(p.view.frame.width)")
        try r.check("窄栏保留缩放和打开方式",!bar.zoom.isHidden && !bar.decrease.isHidden && !bar.increase.isHidden && !bar.wide.isHidden)
        try await snapshot("narrow")
        for testWidth in [440,530,350] {
            w.positionInspector(width:CGFloat(testWidth))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(80))
            let actual = g.frame(at:0)?.size
            let intended = (g.collectionView.collectionViewLayout as? AdaptiveGridLayout)?.itemSize
            try r.check("拖动后卡片按当前列宽排版",actual != nil && actual == intended,
                        "width=\(g.view.frame.width) frame=\(String(describing:actual)) expected=\(String(describing:intended))")
        }
    }
}
