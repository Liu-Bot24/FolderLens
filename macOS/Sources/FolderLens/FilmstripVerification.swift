import AppKit
import FolderLensCore

extension VerificationRunner {
    static func filmstrip(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        let b = w.browser, v = w.viewer, g = w.grid
        guard let window = w.window, let data = b.dataDir, let source = options.root else {
            throw VerificationError("缺少窗口或夹具")
        }
        let root = data.appendingPathComponent("胶片条", isDirectory: true)
        try await Task.detached {
            let fm = FileManager.default
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            guard let sample = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension.lowercased() == "jpg" }) else { throw VerificationError("缺少图片") }
            for i in 1...477 {
                try fm.copyItem(at: sample, to: root.appendingPathComponent(String(format: "%03d.jpg", i)))
            }
        }.value
        b.open(root)
        try await waitUntil("477 张图片", timeout: .seconds(20)) { b.hasSummary && b.results.count == 477 && g.settled }
        g.select(index: 26)
        w.fullPreview()
        try await waitUntil("第 27 张全屏", timeout: .seconds(10)) {
            !w.transitioning && v.isImmersive && v.displayedID == b.results.id(at: 26)
        }
        let hud = v.hud, bar = hud.strip, list = bar.collection, clip = bar.scroll.contentView
        let top = NSPoint(x: v.view.bounds.midX, y: v.view.bounds.maxY - 3)
        hud.motion(top)
        try await Task.sleep(for: .milliseconds(350))
        func visible(_ index: Int) -> Bool {
            guard let item = list.item(at: IndexPath(item: index, section: 0)) else { return false }
            return clip.bounds.contains(item.view.frame)
        }
        func wheel(_ unit: CGScrollEventUnit, _ x: Int32, _ y: Int32) throws {
            hud.motion(top)
            let point = NSPoint(x: clip.bounds.midX, y: clip.bounds.midY)
            guard let raw = CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2,
                                    wheel1: y, wheel2: x, wheel3: 0),
                  let event = NSEvent(cgEvent: raw),
                  let hit = v.view.hitTest(clip.convert(point, to: v.view.superview)),
                  hit.isDescendant(of: bar.scroll) else { throw VerificationError("滚轮没有命中胶片条") }
            hit.scrollWheel(with: event)
        }
        func select(_ index: Int) async throws {
            let path = IndexPath(item: index, section: 0)
            guard let cell = list.item(at: path)?.view else { throw VerificationError("缩略图未加载") }
            let portion = cell.frame.intersection(clip.bounds)
            guard !portion.isEmpty else { throw VerificationError("缩略图不在屏幕内") }
            let location = list.convert(NSPoint(x: portion.midX, y: portion.midY), to: nil)
            func click(_ type: NSEvent.EventType) throws -> NSEvent {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw VerificationError("点击事件") }
                return event
            }
            let before = clip.bounds.minX
            NSApp.postEvent(try click(.leftMouseUp), atStart: true)
            window.sendEvent(try click(.leftMouseDown))
            let immediate = clip.bounds.minX
            try await waitUntil("选择第 \(index + 1) 张", timeout: .seconds(6)) {
                v.displayedID == b.results.id(at: index) && g.previewID == v.displayedID
            }
            try await Task.sleep(for: .milliseconds(250))
            try r.check("点击第 \(index + 1) 张后位置保持不变", before == immediate && clip.bounds.minX == before
                        && list.indexPathForItem(at: list.convert(location, from: nil)) == path
                        && list.selectionIndexPaths == [path], "x=\([before, immediate, clip.bounds.minX])")
        }
        try await r.snapshot("current", window.contentView?.superview)
        let start = clip.bounds.minX
        let current = visible(26)
        for _ in 0..<4 { try wheel(.line, 0, -1) }
        try await Task.sleep(for: .milliseconds(250))
        let line = clip.bounds.minX
        for _ in 0..<4 { try wheel(.pixel, 0, -16) }
        try await Task.sleep(for: .milliseconds(250))
        let vertical = clip.bounds.minX
        for _ in 0..<4 { try wheel(.pixel, -40, 0) }
        try await Task.sleep(for: .milliseconds(350))
        let horizontal = clip.bounds.minX
        let detail = "current=\(current) doc=\(list.frame.width) layout=\(list.collectionViewLayout?.collectionViewContentSize.width ?? 0) viewport=\(clip.bounds.width) x=\([start,line,vertical,horizontal])"
        try r.check("当前缩略图可见", current, detail)
        try r.check("普通滚轮、精细竖轮和横轮依次前进", line > start && vertical > line && horizontal > vertical, detail)
        try r.check("滚动不切换大图", v.index == 26 && g.previewID == b.results.id(at: 26))
        try wheel(.line, 1, 0)
        try r.check("拇指轮反向滚动", clip.bounds.minX < horizontal)
        let beforePage = clip.bounds.minX
        bar.forward.performClick(nil)
        try r.check("右箭头翻一页", clip.bounds.minX > beforePage + clip.bounds.width * 0.5)
        bar.back.performClick(nil)
        try r.check("左箭头翻回", abs(clip.bounds.minX - beforePage) < 1)
        try await Task.sleep(for: .milliseconds(180))
        let batch = list.indexPathsForVisibleItems().map(\.item).filter(visible).sorted()
        guard batch.count >= 4 else { throw VerificationError("可见项不足") }
        for i in [batch[0], batch[batch.count - 1], batch[1], batch[batch.count / 2]] {
            try await select(i)
        }
        v.move(.next)
        try await waitUntil("方向键切换可见项", timeout: .seconds(6)) {
            v.displayedID == b.results.id(at: batch[batch.count / 2] + 1)
        }
        try r.check("可见项间切图不移动胶片条", clip.bounds.minX == beforePage)
        for path in list.indexPathsForVisibleItems() where !visible(path.item) {
            guard let cell = list.item(at: path)?.view, cell.frame.intersection(clip.bounds).width >= 20 else { continue }
            try await select(path.item)
        }
        hud.motion(NSPoint(x: v.view.bounds.midX, y: v.view.bounds.midY))
        try await waitUntil("收起胶片条", timeout: .seconds(4)) { hud.panels[0].isHidden }
        hud.motion(top)
        try await Task.sleep(for: .milliseconds(250))
        try r.check("收起再展开仍保留浏览位置", !hud.panels[0].isHidden && clip.bounds.minX == beforePage)
        let selected = v.index
        for _ in 0..<80 {
            if !bar.forward.isEnabled { break }
            bar.forward.performClick(nil)
        }
        try await Task.sleep(for: .milliseconds(350))
        try r.check("可翻到第 477 张，末端只允许后退", !bar.forward.isEnabled && bar.back.isEnabled &&
                    visible(476) && v.index == selected && window.firstResponder === v.canvas, "\(clip.bounds)")
        try await r.snapshot("end", window.contentView?.superview)
        try await select(476)
        try r.check("选中末张并联动列表", visible(476))
        for _ in 0..<80 {
            if !bar.back.isEnabled { break }
            bar.back.performClick(nil)
        }
        try await Task.sleep(for: .milliseconds(250))
        try r.check("返回开头不改变大图", visible(0) && !bar.back.isEnabled && bar.forward.isEnabled && v.index == 476)
        v.move(.previous)
        try await waitUntil("切图时缩略图跟随", timeout: .seconds(6)) { visible(475) }
        w.exitViewer()
        try await waitUntil("返回列表", timeout: .seconds(10)) { !w.exitingViewer && !w.transitioning }
    }
}
