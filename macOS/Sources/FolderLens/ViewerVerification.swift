import AppKit
import FolderLensCore

extension VerificationRunner {
    static func choosePreviewZoom(_ p:PreviewViewController, _ tag:Int) throws {
        guard let item = p.actions.zoomMenu().items.first(where:{ !$0.isSeparatorItem && $0.tag == tag }),
              let action = item.action, NSApp.sendAction(action,to:item.target,from:item) else {
            throw VerificationError("预览比例菜单未连接")
        }
    }

    private static func pixels(_ view: NSView) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw VerificationError("无法渲染") }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    // 顺序为左上、右上、左下、右下；夹具未经变换的四角为红绿蓝黄。
    private static func quadrants(_ view: NSView, center: CGPoint? = nil) throws -> String {
        guard let frame = view.window?.contentView?.superview else { throw VerificationError("视图未挂载") }
        let bitmap = try pixels(frame)
        let point = view.convert(center ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: frame)
        let cx = Int(point.x * CGFloat(bitmap.pixelsWide) / frame.bounds.width)
        let y = frame.isFlipped ? point.y : frame.bounds.height - point.y
        let cy = Int(y * CGFloat(bitmap.pixelsHigh) / frame.bounds.height)
        var code = ""
        for y in [-20, 20] {
            for x in [-20, 20] {
                guard let color = bitmap.colorAt(x: cx+x, y: cy+y)?.usingColorSpace(.sRGB) else {
                    throw VerificationError("色块读取失败")
                }
                let red = color.redComponent, green = color.greenComponent, blue = color.blueComponent
                if red > 0.8 && red - max(green, blue) > 0.35 { code += "R" }
                else if green > 0.8 && green - max(red, blue) > 0.35 { code += "G" }
                else if blue > 0.8 && blue - max(red, green) > 0.35 { code += "B" }
                else if min(red, green) > 0.8 && min(red, green) - blue > 0.35 { code += "Y" }
                else { code += " (\(red),\(green),\(blue))@\(cx),\(cy)" }
            }
        }
        return code
    }

    private static func checker(_ w: MainWindowController, _ r: Recorder) async throws {
        guard let window = w.window, let frame = window.contentView?.superview else { throw VerificationError("无窗口") }
        let canvas = w.viewer.canvas
        let scale = window.backingScaleFactor
        let rep = try pixels(frame)
        r.metric("backingScale", scale)
        try r.check("Retina 窗口按实际倍率渲染", scale > 1 && abs(CGFloat(rep.pixelsWide) - frame.bounds.width * scale) < 1)
        let point = canvas.convert(canvas.center, to: frame)
        let x0 = Int(point.x * scale), y0 = Int((frame.isFlipped ? point.y : frame.bounds.height - point.y) * scale)
        var errors = 0
        let first = (rep.colorAt(x: x0, y: y0)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.5
        for y in -64..<64 {
            for x in -64..<64 {
                guard let c = rep.colorAt(x: x0+x, y: y0+y)?.usingColorSpace(.sRGB) else { throw VerificationError("缺少像素") }
                let white = first == ((x ^ y) & 1 == 0)
                if white ? min(c.redComponent, c.greenComponent, c.blueComponent) < 0.95
                         : max(c.redComponent, c.greenComponent, c.blueComponent) > 0.05 { errors += 1 }
            }
        }
        r.metric("pixelErrors", errors)
        try r.check("128×128 每个设备像素交替", errors == 0, "\(errors)")
        try await r.snapshot("checker", frame)
    }

    static func viewer(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root, let window = w.window else { throw VerificationError("缺少窗口或目录") }
        let g = w.grid, v = w.viewer, c = v.canvas, b = w.browser
        let before = try await Task.detached { try hashTree(root) }.value
        w.category(.all)
        w.showGrid()
        b.open(root)
        try await waitUntil("查看器夹具", timeout: .seconds(20)) { b.hasSummary && g.settled }
        let files = try await rows(w)
        try r.check("图片和混合夹具", files.count == 24 && files[8].name == "09.heic" && files[9].name == "10.png")
        func ready(_ index: Int) async throws {
            try await waitUntil("查看图片 \(index)", timeout: .seconds(8)) {
                w.viewing && v.displayedID == b.results.id(at: index) && c.image != nil
            }
        }
        func key(_ value: String, _ code: UInt16) throws { try shortcut(value, code: code, command: false) }
        func command(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = .command) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code),
                window.performKeyEquivalent(with: event) else { throw VerificationError("快捷键未处理 \(key)") }
        }
        g.select(index: 0)
        w.focusSearch()
        try await waitUntil("搜索框焦点", timeout: .seconds(3)) { window.firstResponder is NSTextView }
        try key(" ", 49)
        try key("\r", 36)
        try r.check("输入框空格回车不打开查看器", !w.viewing)
        w.searchItem.searchField.stringValue = ""
        w.searchNow()
        window.makeFirstResponder(g.document)
        try await waitUntil("恢复全部", timeout: .seconds(5)) { !b.queryChanged && g.settled }
        // 原版小预览与查看器是同一个画面：单击在适屏与 100% 之间切换，滚轮在图片和视频之间切换并联动列表。
        g.select(index: 9)
        try await waitUntil("检查器大图", timeout: .seconds(8)) { w.preview.shown?.path == files[9].url.path && !w.preview.isLoading }
        let small = w.preview.imageView, spot = CGPoint(x: small.bounds.midX + 20, y: small.bounds.midY - 10)
        small.toggleActual(at: spot)
        try await waitUntil("小预览 100% 读取原图", timeout: .seconds(8)) { small.zoom == 1 && w.preview.tiles.state == .ready }
        try r.check("小预览 100% 保持指针下的像素", small.overflowing)
        small.toggleActual(at: spot)
        try r.check("小预览回到适屏", small.zoom == nil && small.offset == .zero)
        w.stepPreview(.next)
        try r.check("小预览滚轮切换并联动列表", g.previewID == b.results.id(at: 10) && g.selected == IndexSet(integer: 10))
        let generation = w.preview.selectionGeneration
        w.stepPreview(.previous)
        try await waitUntil("小预览回到上一项", timeout: .seconds(8)) {
            w.preview.selectionGeneration != generation && w.preview.shown?.generation == w.preview.selectionGeneration
        }
        try r.check("小预览滚轮回到上一项", g.previewID == b.results.id(at: 9) && small.zoom == nil && w.preview.tiles.tiles.isEmpty)
        // 原版预览区按钮：100% 居中、适应屏幕（等宽从顶部开始）、旋转只对图片；上一个、下一个按列表顺序；窗口预览不进全屏。
        let p = w.preview
        try await waitUntil("检查器重新显示大图", timeout: .seconds(8)) {
            p.shown?.path == files[9].url.path && !p.isLoading && small.interactive && p.actions.zoom.isEnabled
        }
        try r.check("预览按钮", !p.actions.isHidden && !p.actions.decrease.isHidden && !p.actions.zoom.isHidden && p.actions.zoom.isEnabled &&
                    p.rotateButton.isEnabled && p.previousButton.isEnabled && p.nextButton.isEnabled &&
                    p.windowButton.action == #selector(MainWindowController.windowPreview) &&
                    p.fullButton.action == #selector(MainWindowController.fullPreview))
        try choosePreviewZoom(p,100)
        try await waitUntil("100% 居中读取原图", timeout: .seconds(8)) { small.zoom == 1 && p.tiles.state == .ready }
        try r.check("100% 定位到图片中心", small.offset == .zero && small.overflowing)
        try choosePreviewZoom(p,0)
        try r.check("适应屏幕回到完整图片", small.zoom == nil && small.offset == .zero)
        g.select(index: 0)
        try await waitUntil("检查器 01", timeout: .seconds(8)) {
            p.shown?.path == files[0].url.path && !p.isLoading && small.interactive && p.rotateButton.isEnabled
        }
        try r.check("第一项时上一个不可用", !p.previousButton.isEnabled && p.nextButton.isEnabled)
        p.rotateButton.performClick(nil)
        let turned = try quadrants(small)
        try r.check("小预览顺时针旋转", small.quarter == 1 && turned == "BRYG", turned)
        for _ in 0..<3 { p.rotateButton.performClick(nil) }
        let upright = try quadrants(small)
        try r.check("转满一圈复原", small.quarter == 0 && upright == "RGBY", upright)
        p.rotateButton.performClick(nil)
        p.nextButton.performClick(nil)
        try await waitUntil("下一个文件", timeout: .seconds(8)) {
            g.previewID == b.results.id(at: 1) && p.shown?.path == files[1].url.path && !p.isLoading
        }
        try r.check("换文件后旋转复原", small.quarter == 0 && p.previousButton.isEnabled)
        p.previousButton.performClick(nil)
        try await waitUntil("上一个文件", timeout: .seconds(8)) {
            g.previewID == b.results.id(at: 0) && p.shown?.path == files[0].url.path && !p.isLoading
        }
        g.select(index: 12)
        try await waitUntil("检查器横图", timeout: .seconds(8)) {
            p.shown?.path == files[12].url.path && !p.isLoading && small.interactive
        }
        p.rotateButton.performClick(nil)
        let tall = small.imageRect
        try r.check("横图旋转后变竖", small.quarter == 1 && tall.height > tall.width * 1.4, "\(tall)")
        try choosePreviewZoom(p,-1)
        try r.check("等宽阅读从顶部开始", small.zoom != nil && small.overflowing &&
                    abs(small.imageRect.minY - (small.bounds.minY + 4)) < 1 && abs(small.imageRect.width - (small.bounds.width - 8)) < 1,
                    "\(small.imageRect) \(small.bounds)")
        p.rotateButton.performClick(nil)
        try r.check("等宽时旋转按新宽度等宽", small.quarter == 2 && small.zoom == nil, "\(String(describing: small.zoom))")
        p.windowButton.performClick(nil)
        try await ready(12)
        try r.check("窗口预览不进入全屏", !window.styleMask.contains(.fullScreen))
        w.exitViewer()
        try await waitUntil("窗口预览返回列表", timeout: .seconds(5)) { !w.viewing && p.shown?.path == files[12].url.path }
        let expected = ["RGBY","GRYB","YBGR","BYRG","RBGY","BRYG","YGBR","GYRB","RGBY"]
        for i in expected.indices {
            let file = files[i]
            g.select(index: i)
            window.makeFirstResponder(g.document)
            try await waitUntil("网格和检查器 \(file.name)", timeout: .seconds(8)) {
                w.preview.shown?.path == file.url.path && g.settled &&
                (g.collectionView.item(at: g.path(i))?.view as? GridCellView)?.thumbnail != nil
            }
            guard let cell = g.collectionView.item(at: g.path(i))?.view as? GridCellView,
                  let thumb = cell.thumbnail else { throw VerificationError("缺少缩略图") }
            let side = cell.bounds.width - 22
            let height = side * min(1, CGFloat(thumb.height) / CGFloat(thumb.width))
            let code = try quadrants(cell, center: CGPoint(x: cell.bounds.midX, y: cell.bounds.width - 11 - height/2))
            try r.check("网格 \(file.name)", code == expected[i], code)
            let inspector = try quadrants(w.preview.imageView)
            try r.check("检查器 \(file.name)", inspector == expected[i], inspector)
            if i == 8 { try await r.snapshot("heic-grid", window.contentView?.superview) }
            let y = g.document.visibleRect.minY
            if i == 8 {
                let point = cell.convert(CGPoint(x: cell.bounds.midX, y: cell.bounds.midY), to: nil)
                guard let click = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 2, pressure: 1) else { throw VerificationError("双击事件失败") }
                g.collectionView.mouseDown(with: click)
                try await waitUntil("网格双击直接全屏", timeout:.seconds(8)) {
                    !w.transitioning && window.styleMask.contains(.fullScreen) && v.isImmersive
                }
                try await r.mediaSnapshot("double-click-fullscreen", window)
            } else {
                if i == 0 {
                    // Mac 文件列表中空格是快速查看：打开系统预览面板，不进入查看器。
                    try key(" ", 49)
                    try await waitUntil("空格快速查看", timeout: .seconds(6)) { w.fileActions.panelVisible }
                    try r.check("列表空格不启动查看器", !w.viewing)
                    w.fileActions.quickLook()
                    try await waitUntil("关闭快速查看", timeout: .seconds(6)) {
                        !w.fileActions.panelVisible && !w.fileActions.previewRequested
                    }
                    window.makeKeyAndOrderFront(nil)
                    window.makeFirstResponder(g.document)
                }
                w.windowPreview()
            }
            try await ready(i)
            let viewer = try quadrants(c)
            try r.check("查看器 \(file.name)", viewer == expected[i], viewer)
            if i == 0 {
                try key("r", 15)
                try r.check("顺时针旋转像素", try quadrants(c) == "BRYG")
                try key("\u{F703}", 124)
                try await ready(1)
                try key("\u{F702}", 123)
                try await ready(0)
                try r.check("切回恢复方向", c.turns == 0 && (try quadrants(c)) == "RGBY")
                // 原版“查看”菜单的图片命令：适应屏幕（同 B 键）、原图 100%、顺时针和逆时针旋转。
                let display = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "显示" }
                guard let fitItem = display?.item(withTitle: "适应屏幕"), let actual = display?.item(withTitle: "原图 100%"),
                      let right = display?.item(withTitle: "顺时针旋转"), let left = display?.item(withTitle: "逆时针旋转"),
                      display?.item(withTitle: "幻灯片设置…") != nil else { throw VerificationError("显示菜单缺少图片命令") }
                try r.check("图片命令可用", [fitItem, actual, right, left].allSatisfy { w.validateMenuItem($0) })
                w.imageCommand(left)
                try r.check("菜单逆时针旋转", c.turns == 3)
                w.imageCommand(right)
                try r.check("菜单顺时针旋转", c.turns == 0 && (try quadrants(c)) == "RGBY")
                w.imageCommand(actual)
                try r.check("菜单原图 100%", c.zoom == 1)
                w.imageCommand(fitItem)
                try r.check("菜单适应屏幕", c.zoom == nil)
                w.imageCommand(fitItem)
                try r.check("适屏时改为适合宽度", c.zoom != nil)
                w.imageCommand(fitItem)
                try r.check("再按回到适屏", c.zoom == nil)
            }
            try key("\u{1B}", 53)
            if i == 8 {
                try await waitUntil("双击后 Esc 回到列表",timeout:.seconds(8)) {
                    !w.exitingViewer && !w.transitioning && !window.styleMask.contains(.fullScreen)
                }
                try await r.mediaSnapshot("escape-grid",window)
            }
            try r.check("返回后保留选择和位置 \(i)", !w.viewing && g.selected == IndexSet(integer: i) &&
                        g.collectionView.selectionIndexPaths == [g.path(i)] && abs(g.document.visibleRect.minY - y) <= 1)
        }
        w.showDetails()
        g.select(index: 9)
        try key("\r", 36)
        try await ready(9)
        try await waitUntil("详情回车直接全屏",timeout:.seconds(8)) { !w.transitioning && v.isImmersive }
        try command("f",3,[.command,.control])
        try await waitUntil("切回窗口预览",timeout:.seconds(8)) { !w.transitioning && !v.isImmersive }
        try r.check("适屏降采样", c.zoom == nil && c.scale < 1 && !c.overflowing && (c.image?.width ?? 4096) < 4096)
        try command(")", 29, [.command, .shift])
        try r.check("实际像素快捷键", c.zoom == 1)
        try await waitUntil("全分辨率棋盘格", timeout: .seconds(6)) { v.tiles.state == .ready && (c.image?.width ?? 4096) < 4096 }
        try await checker(w, r)
        try key("\u{F703}", 124)
        try r.check("溢出后右键平移", c.offset.x < 0 && v.currentID == b.results.id(at: 9))
        let a = CGPoint(x: c.bounds.midX + 100, y: c.bounds.midY - 80), old = c.center
        c.magnify(by: 1.4, at: a)
        let drift = hypot((a.x-c.center.x)/1.4 - (a.x-old.x), (a.y-c.center.y)/1.4 - (a.y-old.y))
        r.metric("anchorDriftPoints", drift)
        try r.check("捏合锚点", drift < 0.01 && abs(c.scale - 1.4) < 0.001)
        c.pan(1e6, -1e6)
        let limit = 4096 * c.scale / c.backing / 2
        try r.check("边界约束", abs(c.center.x-limit) < 0.01 && abs(c.center.y+limit-c.bounds.height) < 0.01)
        try command("0", 29)
        try r.check("⌘0 实际像素",c.zoom == 1)
        try key("b",11)
        let fitted = c.scale
        try command("=", 24)
        try r.check("放大快捷键", abs(c.scale - fitted*1.2) < 0.001)
        try command("-", 27)
        try r.check("缩小快捷键", abs(c.scale - fitted) < 0.001)
        try key("b",11)
        try key("\u{F703}", 124)
        try r.check("视频不沿用上一张画面", c.image == nil && !c.holdingFrame)
        try await waitUntil("残片停留", timeout: .seconds(6)) { v.media.errorVisible }
        try r.check("一字节视频有错误和外部入口", v.currentID == b.results.id(at: 10) && v.media.info?.error != nil)
        try key("\u{F702}", 123)
        try await ready(9)
        try r.check("不跨视频预取远端图片", !v.cachedIDs.contains(b.results.id(at: 12)!))
        try key("\u{F703}", 124)
        try await waitUntil("再次停留在视频", timeout: .seconds(6)) { v.media.errorVisible }
        // 原版翻页键经过全部结果：视频之后是文本，在阅读器中显示，列表选中跟随。
        try key("\u{F703}", 124)
        try await waitUntil("翻页键经过文本", timeout: .seconds(6)) {
            v.reading && v.currentID == b.results.id(at: 11) && window.toolbar?.identifier == "ReaderToolbar"
                && window.firstResponder === v.reader.text
        }
        try r.check("列表跟随到文本", g.previewID == b.results.id(at: 11))
        try key("\u{F703}", 124)
        try await ready(12)
        try r.check("从文本前进回到图片", v.currentID == b.results.id(at: 12) && !v.reading && window.firstResponder === c)
        let tools = window.toolbar?.items.filter { ["viewerZoom","viewerScale","viewerRotate"].contains($0.itemIdentifier.rawValue) } ?? []
        try r.check("预取图显示时已恢复图片工具",tools.count == 3 && tools.allSatisfy { !$0.isHidden })
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        window.appearance = NSAppearance(named: .aqua)
        try await r.snapshot("viewer-light", window.contentView?.superview)
        window.appearance = NSAppearance(named: .darkAqua)
        try await r.snapshot("viewer-dark", window.contentView?.superview)
        try command("f", 3, [.command, .control])
        try await waitUntil("系统全屏", timeout: .seconds(8)) { window.styleMask.contains(.fullScreen) && v.isImmersive }
        try await Task.sleep(for: .seconds(1))
        try r.check("全屏隐藏常规控件", window.toolbar?.isVisible == false && window.contentViewController === v)
        try r.check("全屏覆盖上下边缘", c.frame == v.view.bounds)
        try await r.snapshot("fullscreen", window.contentView?.superview)
        v.show(0)
        try await ready(0)
        try checkFit(c,r,"小图 JPG")
        let middle = NSPoint(x: c.bounds.midX, y: c.bounds.midY)
        try r.check("全屏中央命中画布", v.view.hitTest(c.convert(middle, to: v.view.superview)) === c)
        var tick = DispatchTime.now().uptimeNanoseconds
        func roll(_ unit: CGScrollEventUnit, _ delta: Int32, gap: UInt64 = 50, phase: Int64 = 0, inertia: Int64 = 0) throws {
            guard let raw = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 1,
                                    wheel1: delta, wheel2: 0, wheel3: 0) else { throw VerificationError("滚轮输入") }
            tick += gap * 1_000_000
            raw.timestamp = tick
            raw.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            raw.setIntegerValueField(.scrollWheelEventMomentumPhase, value: inertia)
            guard let event = NSEvent(cgEvent: raw) else { throw VerificationError("无法构造滚轮事件") }
            c.scrollWheel(with: event)
        }
        for _ in 0..<3 { try roll(.line, -1) }
        try r.check("普通滚轮连翻三张", v.index == 3, "\(v.index)")
        for _ in 0..<3 { try roll(.pixel, -8) }
        try r.check("精细滚轮连续三次都切图", v.index == 6, "\(v.index)")
        for _ in 0..<4 { try roll(.pixel, -2, gap: 5) }
        try r.check("高频碎片不多翻", v.index == 6)
        try roll(.pixel, -32, gap: 5)
        try r.check("连续滚动满一格继续翻页", v.index == 7)
        try roll(.pixel, 2, gap: 5)
        try r.check("反向立即响应", v.index == 6)
        try await ready(6)
        try roll(.pixel, 1)
        try await ready(5)
        try roll(.pixel, -20, phase: 1)
        try r.check("触控板小幅移动不翻页", v.index == 5)
        try roll(.pixel, -30, phase: 2)
        try roll(.pixel, -60, phase: 2)
        try roll(.pixel, 0, phase: 4)
        try roll(.pixel, -80, inertia: 1)
        try r.check("触控板一次手势仅切一张且忽略惯性", v.index == 6, "\(v.index)")
        try await ready(6)
        v.show(0)
        try await ready(0)
        c.setZoom(1)
        c.display()
        try r.check("小图 100% 按实际像素",abs(c.drawnRect.width*c.backing-640) <= 1)
        v.show(12)
        try await ready(12)
        try command("f", 3, [.command, .control])
        try await waitUntil("返回窗口", timeout: .seconds(8)) { !window.styleMask.contains(.fullScreen) }
        try await Task.sleep(for: .seconds(1))
        try r.check("窗口仍在查看", w.viewing && v.currentID == b.results.id(at: 12))
        try command("f", 3, [.command, .control])
        try await waitUntil("全屏返回测试", timeout: .seconds(8)) { window.styleMask.contains(.fullScreen) && v.isImmersive }
        try await Task.sleep(for: .seconds(1))
        try key("\u{1B}", 53)
        let restored = c.isHidden && !g.view.isHiddenOrHasHiddenAncestor && window.titleVisibility == .hidden
            && window.toolbar?.identifier == "MainToolbar"
        try r.check("退出动画开始时已恢复列表和标题栏", restored)
        try await waitUntil("Esc 退出全屏并恢复浏览", timeout: .seconds(8)) {
            !window.styleMask.contains(.fullScreen) && !w.viewing && !w.transitioning && !w.exitingViewer
        }
        // 翻过页再返回：选中并显示最后查看的文件（原版 RestoreBrowserPosition）。
        try r.check("返回详情并选中最后查看的文件", !w.viewing && g.details && g.selected == IndexSet(integer: 12)
                    && g.table.selectedRowIndexes == g.folderRows.convert(IndexSet(integer: 12), toTable: true, results: b.results)
                    && g.frame(at: 12).map { g.document.visibleRect.intersects($0) } == true,
                    "details=\(g.details) selected=\(Array(g.selected)) frame=\(String(describing: g.frame(at: 12))) visible=\(g.document.visibleRect)")
        try r.check("仅无修饰键双击打开", GridViewController.plainClick([]) && !GridViewController.plainClick(.command)
                    && !GridViewController.plainClick(.shift) && !GridViewController.plainClick([.control, .option]))
        try r.check("底栏按钮拒绝键盘焦点", v.buttonsSkipFocus)
        try r.check("未下载与读取失败区分", ImageViewer.failureMessage(ImageDecodeError.notDownloaded) == "云端文件未下载"
                    && ImageViewer.failureMessage(ImageDecodeError.cannotDecode) != "云端文件未下载")
        func reopen() async throws {
            try await waitUntil("恢复浏览布局", timeout: .seconds(8)) { !w.transitioning && !w.exitingViewer && !w.viewing && b.hasSummary }
            g.select(index: 0)
            window.makeFirstResponder(g.document)
            w.windowPreview()
            try await ready(0)
            try command("f", 3, [.control,.command])
        }
        try await reopen()
        try r.check("已进入全屏过渡", w.transitioning)
        try key("\u{1B}", 53)
        try r.check("过渡中立即释放图片", !w.viewing && v.currentID == nil && c.image == nil)
        try await waitUntil("过渡退出", timeout: .seconds(8)) { !w.exitingViewer && !w.transitioning && !window.styleMask.contains(.fullScreen) }
        for reload in [true, false] {
            try await reopen()
            try await waitUntil("稳定全屏", timeout: .seconds(8)) { !w.transitioning && window.styleMask.contains(.fullScreen) }
            let epoch = b.rootEpoch
            if reload { try shortcut("r", code: 15) }
            else { b.open(root.deletingLastPathComponent().appendingPathComponent("colors", isDirectory: true)) }
            try r.check(reload ? "全屏刷新立即清空" : "全屏换根立即清空", b.rootEpoch > epoch && !w.viewing &&
                        v.currentID == nil && v.displayedID == nil && v.cachedIDs.isEmpty && c.image == nil)
            try await waitUntil("返回新浏览结果", timeout: .seconds(10)) {
                b.hasSummary && !w.transitioning && !w.exitingViewer && !window.styleMask.contains(.fullScreen)
            }
            try r.check("新索引不会复用旧图", v.currentID == nil && c.image == nil && b.results.count == (reload ? 24 : 5))
        }
        try r.check("旋转后 SHA-256 未变", try await Task.detached { try hashTree(root) }.value == before)
    }
}

extension VerificationRunner {
    /// 与 FolderLensFixtures 的 viewer-large 夹具一致：每 256 像素见方的色块颜色由它的列和行决定。
    static func largeBlock(_ x: Int, _ y: Int) -> (CGFloat, CGFloat, CGFloat) {
        let bx = x / 256, by = y / 256
        return (CGFloat(24 + bx * 6) / 255, CGFloat(24 + by * 9) / 255, (bx + by) % 2 == 0 ? 60 / 255 : 190 / 255)
    }

    /// 在 area（view 的坐标）里每隔几个设备像素取一点，用 map 独立换算出它对应的原图位置，与夹具色块比较。
    /// 离色块边界不到 margin 个原图像素的点跳过：那里允许插值和压缩带来的过渡。
    /// 截图的 colorAt 会把窗口截图标成 Generic RGB，所以读原始样本值，期望颜色按截图自身的颜色空间换算。
    private static func blockColors(_ name: String, _ r: Recorder, _ view: NSView, in area: CGRect, margin: CGFloat,
                                    map: (CGPoint) -> CGPoint) throws {
        guard let window = view.window, let frame = window.contentView?.superview else { throw VerificationError("视图未挂载") }
        let rep = try pixels(frame)
        guard !rep.bitmapFormat.contains(.floatingPointSamples), rep.bitsPerSample == 8 || rep.bitsPerSample == 16,
              rep.samplesPerPixel >= 3 else { throw VerificationError("截图格式不支持：\(rep.bitsPerSample) 位") }
        let space = rep.colorSpace, top = CGFloat((1 << rep.bitsPerSample) - 1)
        let first = rep.hasAlpha && rep.bitmapFormat.contains(.alphaFirst) ? 1 : 0
        var converted: [Int: (CGFloat, CGFloat, CGFloat)] = [:]
        func expected(_ x: Int, _ y: Int) -> (CGFloat, CGFloat, CGFloat) {
            let key = (y / 256) * 1000 + x / 256
            if let value = converted[key] { return value }
            let e = largeBlock(x, y)
            let c = NSColor(srgbRed: e.0, green: e.1, blue: e.2, alpha: 1).usingColorSpace(space)
            let value = c.map { ($0.redComponent, $0.greenComponent, $0.blueComponent) } ?? e
            converted[key] = value
            return value
        }
        let k = CGFloat(rep.pixelsWide) / frame.bounds.width
        // 只取工具栏以下、视图看得到的部分。
        let box = view.convert(area.intersection(view.visibleRect).intersection(view.convert(window.contentLayoutRect, from: nil)), to: frame)
        guard !box.isNull, !box.isEmpty else { throw VerificationError("取样区域不可见") }
        let top0 = frame.isFlipped ? box.minY : frame.bounds.height - box.maxY
        var sampled = 0, wrong = 0, detail = ""
        var raw = [Int](repeating: 0, count: max(4, rep.samplesPerPixel))
        for py in stride(from: Int((top0 * k).rounded(.up)), to: Int(((top0 + box.height) * k).rounded(.down)), by: 7) {
            for px in stride(from: Int((box.minX * k).rounded(.up)), to: Int((box.maxX * k).rounded(.down)), by: 7) {
                let y = (CGFloat(py) + 0.5) / k
                let point = view.convert(CGPoint(x: (CGFloat(px) + 0.5) / k, y: frame.isFlipped ? y : frame.bounds.height - y), from: frame)
                let s = map(point)
                let ex = s.x.truncatingRemainder(dividingBy: 256), ey = s.y.truncatingRemainder(dividingBy: 256)
                guard s.x >= margin, s.y >= margin, s.x < 9000 - margin, s.y < 6000 - margin,
                      min(ex, 256 - ex) >= margin, min(ey, 256 - ey) >= margin else { continue }
                rep.getPixel(&raw, atX: px, y: py)
                let o = (CGFloat(raw[first]) / top, CGFloat(raw[first + 1]) / top, CGFloat(raw[first + 2]) / top)
                let e = expected(Int(s.x), Int(s.y))
                sampled += 1
                if abs(o.0 - e.0) > 0.04 || abs(o.1 - e.1) > 0.04 || abs(o.2 - e.2) > 0.04 {
                    wrong += 1
                    if detail.isEmpty {
                        detail = String(format: "设备像素 (%d,%d) 原图 (%.0f,%.0f) 应为 %.0f %.0f %.0f，实为 %.0f %.0f %.0f（%@）", px, py, s.x, s.y,
                                        e.0 * 255, e.1 * 255, e.2 * 255, o.0 * 255, o.1 * 255, o.2 * 255, space.localizedName ?? "?")
                    }
                }
            }
        }
        r.metric(name + ".sampled", sampled)
        try r.check("\(name)：色块位置", sampled >= 200 && wrong == 0, "\(wrong)/\(sampled) \(detail)")
    }

    static func viewerLarge(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("缺少夹具") }
        w.browser.open(root)
        try await waitUntil("超大图扫描", timeout: .seconds(8)) { w.browser.hasSummary && w.browser.results.count == 1 }
        w.grid.select(index: 0)
        w.window?.makeFirstResponder(w.grid.document)

        // 右侧预览：100% 和旋转后按块读取看得到的原图像素，块画在正确的位置。
        let p = w.preview, small = p.imageView
        try await waitUntil("检查器超大图", timeout: .seconds(8)) {
            p.shown?.pixelWidth == 9000 && !p.isLoading && small.interactive && small.window != nil
        }
        let preview = small.image?.width ?? 0
        func inspector(_ name: String) async throws {
            try await waitUntil(name, timeout: .seconds(12)) { small.zoom == 1 && p.tiles.state == .ready }
            guard let need = small.neededTiles(), !need.hold else { throw VerificationError("\(name)：画面不需要原图块") }
            let needed = need.visible
            try r.check("\(name)：看得到的块都已读好", needed.isSubset(of: Set(p.tiles.tiles.keys)))
            // 原版 VisibleTiles 的 padding 1：看得到的读完后接着读外面一圈，读完后只留这一范围的块。
            try r.check("\(name)：外面多读一圈", !need.around.isEmpty && need.around.isDisjoint(with: needed), "\(need.around.count)")
            try await waitUntil("\(name)：外面一圈读完", timeout: .seconds(12)) { need.around.isSubset(of: Set(p.tiles.tiles.keys)) }
            try r.check("\(name)：只留这一范围的块", Set(p.tiles.tiles.keys).isSubset(of: needed.union(need.around)),
                        "\(p.tiles.tiles.count)/\(needed.count + need.around.count)")
            try r.check("\(name)：预览图不换", small.image?.width == preview && preview < 9000)
            small.display()
            try r.check("\(name)：块已画出", small.drawnTiles >= needed.count, "\(small.drawnTiles)/\(needed.count)")
            // 独立换算：按预览区原有的图片位置（imageRect）和旋转，把画面上的点换回原图像素。
            let rect = small.imageRect, center = CGPoint(x: rect.midX, y: rect.midY)
            let angle = -CGFloat(small.quarter) * .pi / 2
            let upright = small.quarter % 2 == 0 ? rect
                : CGRect(x: center.x - rect.height/2, y: center.y - rect.width/2, width: rect.height, height: rect.width)
            try blockColors(name, r, small, in: rect.intersection(small.bounds.insetBy(dx: 12, dy: 12)), margin: 3) { v in
                let dx = v.x - center.x, dy = v.y - center.y
                let u = CGPoint(x: center.x + dx * cos(angle) - dy * sin(angle), y: center.y + dx * sin(angle) + dy * cos(angle))
                return CGPoint(x: (u.x - upright.minX) * 9000 / upright.width, y: (u.y - upright.minY) * 6000 / upright.height)
            }
        }
        try choosePreviewZoom(p,100)
        try await inspector("预览区 100%")
        p.rotateButton.performClick(nil)
        try await inspector("预览区旋转后")
        p.rotateButton.performClick(nil)
        p.rotateButton.performClick(nil)
        p.rotateButton.performClick(nil)
        try choosePreviewZoom(p,0)
        try await waitUntil("预览区回到适屏", timeout: .seconds(4)) { small.zoom == nil && small.quarter == 0 }

        w.windowPreview()
        let v = w.viewer, c = v.canvas
        try await waitUntil("超大图适屏", timeout: .seconds(8)) { c.image?.sourcePixelWidth == 9000 }
        // 原版 EnsureFitResolution：窗口变大后适屏帧按新尺寸重新解码，只往更清晰的方向换。
        guard let window = w.window, let content = window.contentView else { throw VerificationError("无窗口") }
        let narrow = c.image?.width ?? 0, refreshes = v.fitRefreshes
        window.setContentSize(NSSize(width: content.bounds.width + 200, height: content.bounds.height + 120))
        try await waitUntil("窗口变大后重新解码适屏帧", timeout: .seconds(6)) { (c.image?.width ?? 0) > narrow }
        try r.check("适屏帧只重新解码一次", v.fitRefreshes == refreshes + 1 && c.zoom == nil, "\(v.fitRefreshes - refreshes)")
        let initial = v.tiles.reads
        let fit = c.image?.width ?? 0
        // 独立换算：按画布实际绘制的位置（drawnRect）、比例和旋转，把画布上的点换回原图像素。
        func source(_ q: CGPoint) -> CGPoint {
            let center = CGPoint(x: c.drawnRect.midX, y: c.drawnRect.midY), a = CGFloat(c.turns) * .pi / 2
            let dx = q.x - center.x, dy = q.y - center.y, k = c.backing / c.scale
            return CGPoint(x: 4500 + (dx * cos(a) - dy * sin(a)) * k, y: 3000 - (dx * sin(a) + dy * cos(a)) * k)
        }
        func canvasRect(_ key: TileKey) -> CGRect {
            let t = ImageTiles.rect(of: key, width: 9000, height: 6000)
            let center = CGPoint(x: c.drawnRect.midX, y: c.drawnRect.midY), a = -CGFloat(c.turns) * .pi / 2, k = c.scale / c.backing
            let corners = [CGPoint(x: t.minX, y: t.minY), CGPoint(x: t.maxX, y: t.maxY)].map {
                let lx = ($0.x - 4500) * k, ly = (3000 - $0.y) * k
                return CGPoint(x: center.x + lx * cos(a) - ly * sin(a), y: center.y + lx * sin(a) + ly * cos(a))
            }
            return CGRect(x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y),
                          width: abs(corners[1].x - corners[0].x), height: abs(corners[1].y - corners[0].y))
        }
        // 原版 LoadVisibleTiles：放大后只按块读取看得到的原图像素，适屏帧不换、整张图不展开。
        func covered(_ name: String) async throws {
            try await waitUntil(name, timeout: .seconds(12)) { v.tiles.state == .ready }
            // 下面的换算用画布实际绘制的位置：块已在内存里时画面没有重画过，先按当前位置画一次。
            c.display()
            guard let need = c.neededTiles(), !need.hold else { throw VerificationError("\(name)：画面不需要原图块") }
            let needed = need.visible
            let corners = [CGPoint(x: c.bounds.minX, y: c.bounds.minY), CGPoint(x: c.bounds.maxX, y: c.bounds.minY),
                           CGPoint(x: c.bounds.minX, y: c.bounds.maxY), CGPoint(x: c.bounds.maxX, y: c.bounds.maxY)].map(source)
            let xs = corners.map(\.x), ys = corners.map(\.y)
            let seen = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let inner = ImageTiles.keys(covering: seen.insetBy(dx: 1, dy: 1), width: 9000, height: 6000)
            let outer = ImageTiles.keys(covering: seen.insetBy(dx: -1, dy: -1), width: 9000, height: 6000)
            try r.check("\(name)：需要的块就是看得到的块", inner.isSubset(of: needed) && needed.isSubset(of: outer),
                        "\(needed.count) 块，应在 \(inner.count)…\(outer.count) 之间")
            // 原版 VisibleTiles 的 padding 1：外面再加一圈，到图片边上为止。
            let range = needed.union(need.around)
            let ringInner = ImageTiles.keys(covering: seen.insetBy(dx: 1, dy: 1), width: 9000, height: 6000, padding: 1)
            let ringOuter = ImageTiles.keys(covering: seen.insetBy(dx: -1, dy: -1), width: 9000, height: 6000, padding: 1)
            try r.check("\(name)：外面多读一圈", need.around.isDisjoint(with: needed) && ringInner.isSubset(of: range) && range.isSubset(of: ringOuter),
                        "\(range.count) 块，应在 \(ringInner.count)…\(ringOuter.count) 之间")
            try r.check("\(name)：看得到的块都已读好", needed.isSubset(of: Set(v.tiles.tiles.keys)))
            try r.check("\(name)：标签", !v.scaleText.contains("降采样") && !v.scaleText.contains("正在读取"), v.scaleText)
            try r.check("\(name)：适屏帧不换", c.image?.width == fit && fit < 9000)
            // 外面一圈在看得到的读完后接着读；读完后内存里只有这一范围的块（原版丢掉范围以外的块）。
            try await waitUntil("\(name)：外面一圈读完", timeout: .seconds(12)) { need.around.isSubset(of: Set(v.tiles.tiles.keys)) }
            try r.check("\(name)：只留这一范围的块", Set(v.tiles.tiles.keys).isSubset(of: range),
                        "\(v.tiles.tiles.count)/\(range.count) 块，\(v.tiles.bytes >> 20) MiB")
            c.display()
            let misplaced = needed.filter { key in
                guard let drawn = c.drawnTiles[key] else { return true }
                let e = canvasRect(key)
                return abs(drawn.minX - e.minX) > 0.01 || abs(drawn.minY - e.minY) > 0.01
                    || abs(drawn.width - e.width) > 0.01 || abs(drawn.height - e.height) > 0.01
            }
            try r.check("\(name)：每块都画在换算出的位置", misplaced.isEmpty, "\(misplaced.count)/\(needed.count)")
            try blockColors(name, r, c, in: c.bounds.insetBy(dx: 12, dy: 12), margin: max(3, 2.5 * c.backing / c.scale), map: source)
        }
        // 原版长按放大和局部放大镜：按住后读取放大处的原图块，标签从“正在读取原图”变为“原图细节”。
        // 刚打开的图第一次按住（读取器还没打开这个文件）；放大镜换一处，读的是另一批块。
        let mid = CGPoint(x: c.bounds.midX + 37, y: c.bounds.midY - 23)
        let whole = v.settings
        c.beginPress(mid)
        try await waitUntil("长按放大", timeout: .seconds(1)) { c.holding && c.zoom != nil }
        try await waitUntil("长按读好原图块", timeout: .seconds(8)) { v.tiles.state == .ready }
        r.metric("pressToSharpMs", v.tiles.lastLoadMs ?? -1)
        c.display()
        try r.check("长按标签", c.lensLabel.hasSuffix("· 原图细节") && !c.drawnTiles.isEmpty, c.lensLabel)
        try blockColors("长按放大", r, c, in: c.bounds.insetBy(dx: 12, dy: 40), margin: max(3, 2.5 * c.backing / c.scale), map: source)
        try await r.snapshot("press", w.window?.contentView?.superview)
        c.endPress()
        try await waitUntil("松开回到适屏", timeout: .seconds(2)) { c.zoom == nil && v.tiles.state == .idle }
        var lensSettings = whole
        lensSettings.lens = true
        v.saveSettings(lensSettings)
        let spot = CGPoint(x: c.bounds.midX - 260, y: c.bounds.midY + 140)
        let before = v.tiles.reads
        c.beginPress(spot)
        try await waitUntil("放大镜出现", timeout: .seconds(1)) { c.lens == spot }
        try await waitUntil("放大镜读好原图块", timeout: .seconds(8)) { v.tiles.state == .ready }
        r.metric("lensToSharpMs", v.tiles.lastLoadMs ?? -1)
        c.display()
        try r.check("放大镜标签", c.lensLabel.hasSuffix("· 原图细节") && c.drawnLensTiles > 0 && v.tiles.reads > before, c.lensLabel)
        let zoom = c.detailZoom ?? 0, side = min(280, 1024 / c.backing)
        let anchor = source(spot)
        try blockColors("放大镜", r, c, in: CGRect(x: spot.x - side/2 + 16, y: spot.y - side/2 + 34, width: side - 32, height: side - 50),
                        margin: max(3, 2.5 * c.backing / zoom)) { q in
            let a = CGFloat(c.turns) * .pi / 2, dx = q.x - spot.x, dy = q.y - spot.y, k = c.backing / zoom
            return CGPoint(x: anchor.x + (dx * cos(a) - dy * sin(a)) * k, y: anchor.y - (dx * sin(a) + dy * cos(a)) * k)
        }
        try await r.snapshot("lens", w.window?.contentView?.superview)
        let lensReads = v.tiles.reads
        c.endPress()
        c.beginPress(spot)
        try await waitUntil("再次按住", timeout: .seconds(1)) { c.lens == spot }
        try r.check("再次按住同一处不重读", v.tiles.state == .ready && v.tiles.reads == lensReads)
        c.endPress()
        v.saveSettings(whole)
        try await waitUntil("松开收起放大镜", timeout: .seconds(2)) { c.lens == nil && v.tiles.state == .idle }
        c.setZoom(1)
        try await covered("100% 原图块")
        r.metric("tileMiB", Double(v.tiles.bytes) / 1_048_576)
        r.metric("zoomToSharpMs", v.tiles.lastLoadMs ?? -1)
        for i in 0..<4 {
            c.setZoom(CGFloat(i+1))
            c.rotate(1)
            w.window?.setContentSize(NSSize(width: 1160 + 10*i, height: 740))
            v.reconcile()
            try await covered("缩放旋转后 \(i)")
        }
        c.setZoom(1)
        try await covered("回到 100%")
        // 多读的一圈让小幅平移（不到一块）后的画面立即是原图，不用等读取。
        func moved(_ name: String) throws {
            let visible = c.neededTiles()?.visible ?? []
            try r.check("\(name)：立即是原图", v.tiles.state == .ready && !visible.isEmpty && visible.isSubset(of: Set(v.tiles.tiles.keys)),
                        "\(visible.subtracting(v.tiles.tiles.keys).count) 块还没读")
        }
        c.pan(-400, 300)
        try moved("平移后")
        try await covered("平移后")
        c.pan(400, -300)
        try moved("平移回来")
        try await covered("平移回来")
        r.metric("detailDecodes", v.tiles.reads-initial)
        try await r.snapshot("tiles", w.window?.contentView?.superview)
    }

    static func residentMiB() throws -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw VerificationError("驻留内存采样失败") }
        return Double(info.resident_size) / 1048576
    }

    static func viewerMemory(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("缺少夹具") }
        let b = w.browser, g = w.grid, v = w.viewer
        b.open(root)
        try await waitUntil("大图夹具", timeout: .seconds(10)) { b.hasSummary && g.settled }
        let results = b.results
        try r.check("12 张大图", results.count == 22)
        g.select(index: 11)
        w.window?.makeFirstResponder(g.document)
        w.windowPreview()
        // 预读按完整适屏尺寸：两侧各一张之外，翻页方向按预算再多读几张。
        try await waitUntil("相邻预取", timeout: .seconds(8)) {
            v.cachedIDs.isSuperset(of: Set(results.ids(in: 10..<13))) && v.displayedID == results.id(at: 11) && v.pendingDecodes == 0
        }
        try r.check("预取范围", v.prefetchIDs == Array(results.ids(in: 11..<15)) + [results.id(at: 10)!], "\(v.prefetchIDs)")
        v.canvas.displayIfNeeded()
        let initial = v.presentations
        for _ in 0..<9 { try shortcut("\u{F703}", code: 124, command: false) }
        try await waitUntil("快速切换", timeout: .seconds(8)) { v.displayedID == results.id(at: 20) }
        try await Task.sleep(for: .milliseconds(400))
        try r.check("九次连切只呈现最后一张", v.presentations == initial + 1 && v.displayedID == results.id(at: 20))
        v.move(.previous)
        try r.check("预取命中同步显示", v.displayedID == results.id(at: 19) && v.message.isHidden && v.canvas.image != nil)
        v.canvas.displayIfNeeded()
        let shown = v.presentations, starts = v.decodeStarts, discarded = v.discardedDecodes
        var drawn = [(shown: Int64?, current: Int64?)]()
        v.drawObserver = { id, _, _ in drawn.append((id, v.currentID)) }
        for i in 0..<9 {
            try shortcut("\u{F702}", code: 123, command: false)
            if i < 8 { try await Task.sleep(for: .milliseconds(5)) }
        }
        try await waitUntil("在途连切", timeout: .seconds(8)) { v.displayedID == results.id(at: 10) }
        try await Task.sleep(for: .milliseconds(450))
        v.canvas.displayIfNeeded()
        v.drawObserver = nil
        r.metric("rapidStarts", v.decodeStarts-starts)
        r.metric("rapidDiscarded", v.discardedDecodes-discarded)
        r.metric("rapidDrawn", v.presentations-shown)
        // 连按时已读好的图（预读或刚看过的）立即显示；在途解码仍在预读范围内就继续，翻过去的取消。
        // 每次绘制都是当时的当前文件，迟到的解码不会画出翻过去的图；最后停在第 10 张，解码不堆积。
        try r.check("连切只绘制当前文件且不堆积解码", !drawn.isEmpty && drawn.allSatisfy { $0.shown == $0.current }
                    && drawn.last?.shown == results.id(at: 10) && v.displayedID == results.id(at: 10)
                    && v.pendingDecodes <= v.prefetchIDs.count,
                    "draws=\(drawn.count) stale=\(drawn.filter { $0.shown != $0.current }.count) pending=\(v.pendingDecodes)")
        // 原版 OnPrefetchMemoryPressure：内存紧张时丢掉预读缓存，画面上这一张不动；下一次翻页照常预读。
        try await waitUntil("预读完成", timeout: .seconds(8)) { v.pendingDecodes == 0 }
        v.releaseCache()
        try r.check("内存紧张时清空预读", v.cachedIDs.subtracting([v.currentID].compactMap { $0 }).isEmpty
                    && v.pendingDecodes == 0 && v.displayedID == results.id(at: 10) && v.canvas.image != nil,
                    "cached=\(v.cachedIDs.count) pending=\(v.pendingDecodes)")
        v.move(.next)
        try await waitUntil("清空后照常预读", timeout: .seconds(8)) {
            v.displayedID == results.id(at: 11) && v.cachedIDs.isSuperset(of: Set(results.ids(in: 12..<14)))
        }
        // 原版 PreparePreview：翻到还没读好的图片时上一帧留在画面上，顶部提示“正在打开”，图片命令暂不可用。
        v.show(0)
        try r.check("未读好时保留上一帧", v.canvas.image == nil && v.canvas.holdingFrame && !v.loadingBadge.isHidden
                    && v.message.isHidden && !w.imageCommandsEnabled,
                    "holding=\(v.canvas.holdingFrame) badge=\(!v.loadingBadge.isHidden) message=\(!v.message.isHidden)")
        try await waitUntil("远跳读好", timeout: .seconds(8)) { v.displayedID == results.id(at: 0) }
        try r.check("新图显示后收起提示", !v.canvas.holdingFrame && v.loadingBadge.isHidden && w.imageCommandsEnabled
                    && v.loadingText.stringValue == "正在打开 " + (v.current?.name ?? "?"), v.loadingText.stringValue)
        v.show(20)
        try await waitUntil("切回测量起点", timeout: .seconds(8)) { v.displayedID == results.id(at: 20) }
        var target = 20, delta = 1
        var memory = [Double](), latency = [Double]()
        for _ in 0..<220 {
            if target == 21 { delta = -1 }
            if target == 10 { delta = 1 }
            target += delta
            let start = CACurrentMediaTime()
            v.move(delta == 1 ? .next : .previous)
            while v.displayedID != results.id(at: target) {
                guard CACurrentMediaTime() - start < 5 else { throw VerificationError("切图超时") }
                try await Task.sleep(for: .milliseconds(2))
            }
            v.canvas.displayIfNeeded()
            latency.append((CACurrentMediaTime() - start) * 1000)
            guard v.canvas.image?.sourcePixelWidth == 6000, v.cachedBytes <= ImageViewer.frameBudget,
                  v.cachedIDs.count <= v.prefetchIDs.count + ViewerPrefetch.historyEntries else {
                throw VerificationError("大图或预取缓存异常 \(v.cachedIDs.count) \(v.cachedBytes)")
            }
            memory.append(try residentMiB())
            try await Task.sleep(for: .milliseconds(18))
        }
        r.series["rssMiB"] = memory
        r.series["switchMs"] = latency
        let tail = Array(memory.suffix(80))
        let mid = Double(tail.count-1)/2
        var xy = 0.0, xx = 0.0
        for (i,y) in tail.enumerated() {
            let dx = Double(i)-mid
            xy += dx*y
            xx += dx*dx
        }
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw VerificationError("读取峰值失败") }
        let peak = Double(usage.ru_maxrss)/1048576
        r.metric("peakMiB", peak)
        r.metric("samplePeakMiB", memory.max()!)
        r.metric("tail80MiBPerSwitch", xy/xx)
        r.metric("medianMs", latency.sorted()[110])
        r.metric("p95Ms", latency.sorted()[208])
        r.metric("maxMs", latency.max()!)
        r.metric("prefetchHits", v.prefetchHits)
        try r.check("实际使用预取", v.prefetchHits > 0)
        try r.check("220 次切换峰值低于 768 MiB，末段每次增长低于 0.1 MiB", peak < 768 && xy/xx < 0.1)
        let expected = ImageDecoding.viewerTarget(width:6000,height:v.canvas.image!.sourcePixelHeight,
                                                  viewport:v.canvas.viewport,zoom:nil)
        try await waitUntil("连切结束后恢复 Retina 适屏清晰度",timeout:.seconds(5)) {
            guard let image = v.canvas.image else { return false }
            return max(image.width,image.height) >= expected-1
        }
        try r.check("停留后使用完整适屏分辨率",v.displayedID == results.id(at:target))
        try await r.snapshot("last", w.window?.contentView?.superview)
    }
}
