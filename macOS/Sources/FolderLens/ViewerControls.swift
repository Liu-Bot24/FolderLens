import AppKit
import FolderLensCore

/// 高精度鼠标和触控板都上报像素。只有成对的手势阶段才适用“一次滑动一项”。
struct PreciseNavigation {
    private var swipe: (total: CGFloat, done: Bool)?
    private var lastPulse: TimeInterval?
    private var remainder: CGFloat = 0
    private var sign: FloatingPointSign?

    mutating func steps(_ event: NSEvent) -> Int {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let delta = abs(dx) > abs(dy) ? dx : dy
        guard event.momentumPhase.isEmpty else { swipe = nil; lastPulse = nil; return 0 }
        let phase = event.phase
        if phase.contains(.ended) || phase.contains(.cancelled) {
            swipe = nil
            lastPulse = nil
            return 0
        }
        if phase.contains(.began) || phase.contains(.mayBegin) { swipe = (0, false) }
        if phase.isEmpty { swipe = nil }
        guard delta.isFinite, delta != 0 else { return 0 }
        let direction = delta > 0 ? 1 : -1
        if var gesture = swipe {
            guard !gesture.done else { return 0 }
            gesture.total += delta
            gesture.done = abs(gesture.total) >= 40
            swipe = gesture
            return gesture.done ? (gesture.total > 0 ? 1 : -1) : 0
        }

        // 独立滚动或反向立即响应。平滑驱动拆成的高频小段按距离继续翻页，不逐像素翻。
        let gap = event.timestamp - (lastPulse ?? -.infinity)
        let first = gap >= 0.025 || gap < 0 || sign != delta.sign
        lastPulse = event.timestamp
        sign = delta.sign
        if first { remainder = 0 }
        remainder += abs(delta)
        let steps = Int(min(12, remainder / 40))
        remainder.formTruncatingRemainder(dividingBy: 40)
        if first && steps == 0 {
            remainder = 0
            return direction
        }
        return direction * steps
    }
}

struct ViewerSettings: Codable, Equatable, Sendable {
    var percent = 250
    var seconds: Double = 5
    var loop = false
    var internalVideo: Bool?
    var inspectorInfoHeight: Double?
    var inspectorInfoCollapsed: Bool?
    var inspectorWidth: Double?
    var wheel: String?
    var tile: Double?
    var paths: Bool?
    var lockedScale: Double?
    var lockedFit: String?
    /// 原版 PressZoomOptions.LargeViewMode：全屏和窗口查看中按住鼠标时放大整张图片，或只显示局部放大镜。
    var lens: Bool?
    /// 原版 PlayerPreferences：指定的外部播放器应用，以及它是否支持 M3U8 播放列表。
    var player: String?
    var playlists: Bool?
    /// 原版 detail-columns.json 和 detail-column-visibility.json：详情列宽，以及各分类显示的列。
    var columnWidths: [String: Double]?
    var columns: [String: [String]]?

    static func read(_ directory: URL) -> Self {
        guard let data = try? Data(contentsOf:directory.appendingPathComponent("viewer.json")),
              let settings = try? JSONDecoder().decode(Self.self,from:data),
              (25...800).contains(settings.percent), (1...60).contains(settings.seconds) else { return Self() }
        return settings
    }
}

extension MainWindowController {
    @objc func slides() {
        if !viewing {
            guard let id = grid.previewID, let i = browser.results.index(of:id),
                  browser.results.kind(at:i)?.hasImageThumbnail == true else {
                note("请选择一张图片开始幻灯片。")
                return
            }
            enterViewer(i)
        }
        guard viewing, !viewer.reading else { return }
        viewer.toggleSlides()
    }

    /// 原版“工具 › 图片查看设置”：全屏和窗口查看中按住鼠标时的放大方式和倍率。
    /// 数值框与原版一样把超出范围的数夹到范围内。
    @objc func viewerSettings() {
        let alert = NSAlert()
        alert.messageText = "图片查看设置"
        let note = "两种方式共用此倍率。检查器中的小预览始终使用局部放大镜；松开鼠标恢复原来的显示。"
        alert.informativeText = note
        let zoom = NSTextField(string:String(viewer.settings.percent))
        let mode = NSPopUpButton(frame:.zero,pullsDown:false)
        mode.addItems(withTitles:["整张图片放大（默认）","局部放大镜"])
        mode.selectItem(at:viewer.settings.lens == true ? 1 : 0)
        let form = NSGridView(views:[
            [NSTextField(labelWithString:"全屏和窗口查看中按住鼠标"),mode],
            [NSTextField(labelWithString:"放大倍率（%，100% 为原图像素）"),zoom]
        ])
        form.columnSpacing = 12
        form.frame.size = NSSize(width:400,height:58)
        alert.accessoryView = form
        alert.addButton(withTitle:"保存")
        alert.addButton(withTitle:"取消")
        while alert.runModal() == .alertFirstButtonReturn {
            guard let typed = Double(zoom.stringValue.trimmingCharacters(in:.whitespaces)), typed.isFinite else {
                alert.informativeText = note + "\n\n请输入 25 到 800 之间的数字。"
                continue
            }
            var value = viewer.settings
            value.percent = Int(min(800,max(25,typed)).rounded())
            value.lens = mode.indexOfSelectedItem == 1 ? true : nil
            viewer.saveSettings(value)
            break
        }
    }

    /// 原版“查看 › 幻灯片设置”：每张图片停留的秒数，以及最后一张之后是否从头播放。
    @objc func slideshowSettings() {
        let alert = NSAlert()
        alert.messageText = "幻灯片设置"
        let note = "从当前图片开始，沿当前浏览顺序播放图片，跳过视频和其他文件。⇧⌘F 暂停或继续，Esc 返回列表并结束。"
        alert.informativeText = note
        let interval = NSTextField(string:String(format:"%g",viewer.settings.seconds))
        let loop = NSButton(checkboxWithTitle:"最后一张之后从头播放",target:nil,action:nil)
        loop.state = viewer.settings.loop ? .on : .off
        let form = NSGridView(views:[
            [NSTextField(labelWithString:"每张图片停留时间（1–60 秒）"),interval],
            [NSGridCell.emptyContentView,loop]
        ])
        form.columnSpacing = 12
        form.frame.size = NSSize(width:360,height:58)
        alert.accessoryView = form
        alert.addButton(withTitle:"保存")
        alert.addButton(withTitle:"取消")
        while alert.runModal() == .alertFirstButtonReturn {
            guard let typed = Double(interval.stringValue.trimmingCharacters(in:.whitespaces)), typed.isFinite else {
                alert.informativeText = note + "\n\n请输入 1 到 60 之间的秒数。"
                continue
            }
            var value = viewer.settings
            value.seconds = min(60,max(1,typed))
            value.loop = loop.state == .on
            viewer.saveSettings(value)
            break
        }
    }

    /// 原版“查看”菜单的适应屏幕、原图 100% 和旋转，作用于查看器中已显示的图片。
    @objc func imageCommand(_ item: NSMenuItem) {
        guard imageCommandsEnabled, let command = ImageViewer.Command(rawValue:item.tag) else { return }
        viewer.perform(command)
    }

    var imageCommandsEnabled: Bool {
        viewing && !viewer.reading && viewer.isImage && viewer.canvas.image != nil
    }
}

extension ImageViewer {
    func saveSettings(_ value: ViewerSettings) {
        settings = value
        scheduleSlide()
        guard let folder = browser.library?.directory else { host?.libraryUI.report("无法保存查看设置"); return }
        settingsQueue.async { [weak self] in
            do { try JSONEncoder().encode(value).write(to:folder.appendingPathComponent("viewer.json"),options:.atomic) }
            catch { Task { @MainActor in self?.host?.libraryUI.report("无法保存查看设置") } }
        }
    }

    /// 原版 ToggleSlideshow：开始时说明停留时间和暂停键，暂停、到末尾或当前不是图片时给出提示。
    func toggleSlides() {
        guard !reading, browser.results.kind(at:index)?.hasImageThumbnail == true else {
            hud.flash("请选择一张图片开始幻灯片。")
            return
        }
        guard sliding || displayedID != nil || loadingImage else { return }
        sliding.toggle()
        scheduleSlide()
        hud.flash(sliding ? "幻灯片 · 每张图片停留 \(String(format:"%g",settings.seconds)) 秒 · ⇧⌘F 暂停" : "幻灯片已暂停。")
    }

    func scheduleSlide() {
        slideTimer?.cancel()
        slideTimer = nil
        hud.updateSlide()
        guard sliding, displayedID != nil, rawToken == nil else { return }
        slideTimer = Task { [weak self, seconds = settings.seconds] in
            do { try await Task.sleep(for:.seconds(seconds)) } catch { return }
            guard let self, sliding, displayedID == currentID else { return }
            let results = browser.results
            guard results.id(at:index) == currentID else { return }
            if let next = results.adjacent(to:index,direction:.next,category:.images)
                ?? (settings.loop ? results.adjacent(to:-1,direction:.next,category:.images) : nil) {
                show(next)
            } else {
                sliding = false
                scheduleSlide()
                hud.flash("幻灯片已到末尾。")
            }
        }
    }

    @objc func loadOriginal() {
        if let rawToken {
            rawToken.abandon()
            self.rawToken = nil
            hud.updateRaw()
            scheduleSlide()
            return
        }
        guard let current, current.kind == .raw, canvas.image?.origin != .full, displayedID != nil else { return }
        let token = CancellationFlag()
        rawToken = token
        hud.updateRaw()
        scheduleSlide()
        rawQueue.async { [weak self] in
            guard !token.abandoned else { return }
            let result = autoreleasepool { Result { try OriginalWorker.decode(current,cancel:token) } }
            Task { @MainActor [weak self] in
                guard let self, rawToken === token, !token.abandoned else { return }
                rawToken = nil
                switch result {
                case .success(let image):
                    canvas.display(image)
                    requestDetail()
                case .failure(let error):
                    host?.libraryUI.report("载入 RAW 原图失败，保留预览。"+error.localizedDescription)
                }
                hud.updateRaw()
                scheduleSlide()
            }
        }
    }

    func resetExtras() {
        rawToken?.abandon()
        rawToken = nil
        animation.stop()
        slideTimer?.cancel()
        slideTimer = nil
        hud.updateSlide()
        hud.resetFile()
    }
}
