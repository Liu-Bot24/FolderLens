import AppKit
import FolderLensCore
import ImageIO

/// 全屏查看时的四边浮层（原版 FullScreen）：指针移到屏幕边缘时出现，离开后淡出，空闲约 1.6 秒隐藏指针。
/// 顶部是位置、文件名、详情、所在文件夹和胶片条；底部是翻页、幻灯片、缩放、等宽等高、旋转、
/// 滚轮方式和长按倍率；左侧是锁定缩放和文件操作；右侧是文件信息、拍摄参数和操作提示。
/// 视频和音频的底边留给播放控件，指针也交给播放器。
@MainActor
final class ViewerHUD: NSObject {
    unowned let owner: ImageViewer
    let slide = NSButton()
    let raw = NSButton()
    private let spinner = NSProgressIndicator()
    private let status = NSTextField(labelWithString:"")
    let title = NSTextField(labelWithString:"")
    let info = NSTextField(wrappingLabelWithString:"")
    let infoName = NSTextField(labelWithString:"")
    let position = NSTextField(labelWithString:"")
    let wheel = NSPopUpButton(frame:.zero,pullsDown:false)
    let press = NSPopUpButton(frame:.zero,pullsDown:false)
    let lock = NSButton()
    private(set) lazy var strip = Filmstrip(owner)
    private let controls = NSStackView()
    private var previous = NSButton(), next = NSButton()
    /// 适屏、实际像素、等宽等高、旋转、幻灯片、长按倍率和锁定只对图片有效。
    private var imageOnly = [NSView]()
    /// 原版全屏“使用本地播放器打开”：视频和音频用播放器设置中的播放器，其他文件用默认应用。
    let openButton = NSButton()
    private var trackingDepth = 0
    private var hasBadge = false
    private(set) var panels = [NSVisualEffectView]()
    private var idle: Task<Void,Never>?
    private var metadata: Task<Void,Never>?
    private var exif = ""
    private(set) var cursorHidden = false
    private var enabled = false
    /// 视频和音频：底边是播放控件，指针由播放器显示和隐藏。
    private var playback = false
    private var root: NSView { owner.view }
    /// 每个按钮最近一次设置的图标和文字。翻页时它们多半不变，重新生成符号图片和标题会让整个窗口重新排版。
    private var applied: [ObjectIdentifier: String] = [:]

    static let wheelModes = [("next","滚轮：切换文件 / 长图平移"),("pan","滚轮：平移"),("zoom","滚轮：缩放")]
    static let pressPercents = [50,100,150,200,250,300,400,800]

    init(_ viewer: ImageViewer) {
        owner = viewer
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self,selector:#selector(beginMenu),name:NSMenu.didBeginTrackingNotification,object:nil)
        center.addObserver(self,selector:#selector(endMenu),name:NSMenu.didEndTrackingNotification,object:nil)
    }

    @objc private func beginMenu(_ note: Notification) {
        trackingDepth += 1
        revealCursor()
        if let menu = note.object as? NSMenu, menu === contextMenu { showGroup(menu: true) }
    }

    @objc private func endMenu(_ note: Notification) {
        trackingDepth = max(0,trackingDepth-1)
        if enabled && trackingDepth == 0 { scheduleCursor() }
        if let menu = note.object as? NSMenu, menu === contextMenu, noteIsGroup {
            groupTimer?.cancel()
            groupNote.isHidden = true
        }
    }

    // MARK: 跨文件夹提示

    /// 原版 UpdateGroupNotice：全屏查看图片或视频、按文件夹分组时，进入另一个文件夹即在底部居中
    /// 显示“文件夹：…”约 2.5 秒；打开查看器右键菜单时显示当前文件所在文件夹，菜单关闭即隐藏。
    private final class PassThrough: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let groupNote: NSView = PassThrough()
    let groupLabel = NSTextField(wrappingLabelWithString: "")
    weak var contextMenu: NSMenu?
    private var lastGroup: String?
    private var groupTimer: Task<Void, Never>?
    /// 当前提示是文件夹提示（而不是幻灯片等其他提示）。
    private var noteIsGroup = false

    private var groupActive: Bool {
        guard enabled, let kind = owner.browser.results.kind(at: owner.index) else { return false }
        return kind.hasImageThumbnail || kind == .video
    }

    /// 当前项所在的分组文件夹；未分组时为 nil。
    private var groupPath: String? {
        guard let groups = owner.host?.grid.folderRows.groups, !groups.isEmpty,
              owner.index < owner.browser.results.count else { return nil }
        let section = owner.browser.results.sectionIndex(owner.index)
        return groups.indices.contains(section) ? groups[section].path : nil
    }

    func updateGroup() {
        guard groupActive, let path = groupPath else {
            lastGroup = nil
            if noteIsGroup && (contextMenu == nil || trackingDepth == 0) {
                groupTimer?.cancel()
                groupNote.isHidden = true
            }
            return
        }
        guard path != lastGroup else { return }
        lastGroup = path
        showGroup(menu: false)
    }

    private func showGroup(menu: Bool) {
        guard groupActive else { return }
        let path = groupPath ?? owner.current.map { $0.relativeDirectory } ?? ""
        let directory = owner.browser.ordinary ? owner.browser.root?.lastPathComponent : nil
        flash("目录：" + (path.isEmpty ? directory ?? "本目录文件" : path), sticky: menu)
        noteIsGroup = true
    }

    /// 底部居中的短暂提示，约 2.5 秒后隐藏；窗口查看和全屏查看都可见。
    /// 原版这类提示写在状态栏，Mac 查看器没有状态栏，改在画面上显示。
    func flash(_ text: String, sticky: Bool = false) {
        noteIsGroup = false
        groupLabel.stringValue = text
        groupNote.isHidden = false
        groupTimer?.cancel()
        guard !sticky else { return }
        groupTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            groupNote.isHidden = true
        }
    }

    private func unchanged(_ button:NSButton, _ icon:String, _ text:String) -> Bool {
        let key = ObjectIdentifier(button), value = icon + "\n" + text
        if applied[key] == value { return true }
        applied[key] = value
        return false
    }

    private func symbol(_ button:NSButton, _ icon:String, _ text:String) {
        if unchanged(button,icon,text) { return }
        button.title = ""
        button.image = NSImage(systemSymbolName:icon,accessibilityDescription:text)?
            .withSymbolConfiguration(.init(pointSize:17,weight:.medium))
        button.imagePosition = .imageOnly
        button.toolTip = text
        button.setAccessibilityLabel(text)
        button.contentTintColor = .white
        button.isBordered = false
        button.refusesFirstResponder = true
    }

    private func labeled(_ button:NSButton, _ icon:String, _ text:String) {
        if unchanged(button,icon,text) { return }
        button.image = NSImage(systemSymbolName:icon,accessibilityDescription:text)?
            .withSymbolConfiguration(.init(pointSize:14,weight:.medium))
        button.attributedTitle = NSAttributedString(string:" "+text,attributes:[
            .foregroundColor:NSColor.white,.font:NSFont.systemFont(ofSize:13,weight:.medium)])
        button.imagePosition = .imageLeading
        button.alignment = .left
        button.contentTintColor = .white
        button.isBordered = false
        button.refusesFirstResponder = true
        button.toolTip = text
        button.setAccessibilityLabel(text)
    }

    func updateSlide() {
        symbol(slide,owner.sliding ? "pause.fill" : "play.fill",owner.sliding ? "暂停幻灯片" : "播放幻灯片（⇧⌘F）")
    }

    func attach(to root:NSView) {
        func panel(_ stack:NSStackView, _ box:NSVisualEffectView = NSVisualEffectView()) -> NSVisualEffectView {
            stack.translatesAutoresizingMaskIntoConstraints = false
            box.translatesAutoresizingMaskIntoConstraints = false
            box.material = .hudWindow
            box.appearance = NSAppearance(named:.darkAqua)
            box.blendingMode = .withinWindow
            box.state = .active
            box.wantsLayer = true
            box.layer?.cornerRadius = 19
            box.layer?.borderWidth = 0.5
            box.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
            box.layer?.masksToBounds = true
            root.addSubview(box)
            // 在高亮画面上也要保持白色图标的对比度，同时保留材质的背景模糊。
            let tint = NSView(frame:box.bounds)
            tint.autoresizingMask = [.width,.height]
            tint.wantsLayer = true
            tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
            box.addSubview(tint)
            box.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo:box.leadingAnchor,constant:14),
                stack.trailingAnchor.constraint(equalTo:box.trailingAnchor,constant:-14),
                stack.topAnchor.constraint(equalTo:box.topAnchor,constant:10),
                stack.bottomAnchor.constraint(equalTo:box.bottomAnchor,constant:-10)
            ])
            return box
        }
        func button(_ text:String,_ icon:String,_ command:ImageViewer.Command) -> NSButton {
            let b = NSButton()
            symbol(b,icon,text)
            b.tag = command.rawValue
            b.target = self
            b.action = #selector(runCommand(_:))
            return b
        }
        func action(_ text:String,_ icon:String,_ selector:Selector) -> NSButton {
            let b = NSButton()
            labeled(b,icon,text)
            b.target = self
            b.action = selector
            return b
        }

        // 顶部：位置、文件名、详情、所在文件夹，下面是胶片条。
        title.lineBreakMode = .byTruncatingMiddle
        title.font = .systemFont(ofSize:14,weight:.semibold)
        title.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
        let row = NSStackView(views:[strip.back, strip.scroll, strip.forward])
        row.spacing = 6
        let heading = NSStackView(views:[title,row])
        heading.orientation = .vertical
        heading.alignment = .leading
        heading.spacing = 6
        let top = panel(heading)
        row.leadingAnchor.constraint(equalTo:heading.leadingAnchor).isActive = true
        row.trailingAnchor.constraint(equalTo:heading.trailingAnchor).isActive = true
        title.widthAnchor.constraint(lessThanOrEqualTo:heading.widthAnchor).isActive = true

        // 底部：原版的翻页、幻灯片、位置、缩放方式、旋转、滚轮、长按倍率和返回。
        updateSlide()
        slide.target = owner.host
        slide.action = #selector(MainWindowController.slides)
        previous = button("上一项（←、Page Up、退格）","chevron.left",.previous)
        next = button("下一项（→、Page Down、空格）","chevron.right",.next)
        position.font = .monospacedDigitSystemFont(ofSize:13,weight:.medium)
        position.setContentHuggingPriority(.required,for:.horizontal)
        for (popup,selector) in [(wheel,#selector(changeWheel(_:))),(press,#selector(changePress(_:)))] {
            popup.controlSize = .small
            popup.font = .systemFont(ofSize:12)
            popup.refusesFirstResponder = true
            popup.target = self
            popup.action = selector
        }
        wheel.toolTip = "鼠标滚轮在查看器中的作用"
        for (key,text) in Self.wheelModes { wheel.addItem(withTitle:text); wheel.lastItem?.representedObject = key }
        press.toolTip = "按住鼠标时临时放大的倍率"
        let fit = button("适应屏幕（⌘9）","viewfinder",.fit)
        let actual = button("实际像素 100%（⌘0）","1.magnifyingglass",.actual)
        let width = button("适合宽度（⇧W）","arrow.left.and.right.square",.fitWidth)
        let height = button("适合高度（⇧H）","arrow.up.and.down.square",.fitHeight)
        let left = button("向左旋转（⇧R）","rotate.left",.rotateLeft)
        let right = button("向右旋转（R）","rotate.right",.rotateRight)
        let back = button("返回列表（Esc）","square.grid.2x2",.close)
        for b in [previous,slide,next,fit,actual,width,height,left,right,back] {
            b.widthAnchor.constraint(equalToConstant:34).isActive = true
            b.heightAnchor.constraint(equalToConstant:32).isActive = true
        }
        controls.spacing = 6
        for view in [previous,slide,next,position,fit,actual,width,height,left,right,wheel,press,back] as [NSView] {
            controls.addArrangedSubview(view)
        }
        controls.setCustomSpacing(12,after:position)
        controls.setCustomSpacing(12,after:right)
        controls.isHidden = true
        status.font = .systemFont(ofSize:13,weight:.medium)
        let bottomRow = NSStackView(views:[controls,status,spinner,raw,owner.animation.bar])
        bottomRow.spacing = 8
        let bottom = panel(bottomRow)

        // 左侧：锁定缩放和对当前文件的操作。
        openButton.target = self
        openButton.action = #selector(openDefault)
        lock.target = self
        lock.action = #selector(toggleLock)
        let commands = NSStackView(views:[lock,
            action("复制路径","doc.on.clipboard",#selector(copyPath)),
            action("复制文件","doc.on.doc",#selector(copyFile)),
            action("在访达中显示","folder",#selector(reveal)),
            openButton,
            action("窗口查看（⌃⌘F）","macwindow",#selector(windowView)),
            action("返回列表（Esc）","chevron.backward",#selector(returnToList))])
        commands.orientation = .vertical
        commands.alignment = .leading
        commands.spacing = 10
        let leftPanel = panel(commands)

        // 右侧：文件信息、拍摄参数和当前文件可用的操作。
        infoName.font = .systemFont(ofSize:16,weight:.semibold)
        infoName.lineBreakMode = .byTruncatingMiddle
        info.font = .systemFont(ofSize:13)
        info.preferredMaxLayoutWidth = 250
        info.maximumNumberOfLines = 0
        let fields = NSStackView(views:[infoName,info])
        fields.orientation = .vertical
        fields.alignment = .leading
        infoName.widthAnchor.constraint(equalToConstant:250).isActive = true
        let rightPanel = panel(fields)

        imageOnly = [slide,fit,actual,width,height,left,right,press,lock]
        panels = [top,bottom,leftPanel,rightPanel]
        for p in panels { p.isHidden = true; p.alphaValue = 0 }
        raw.refusesFirstResponder = true
        raw.bezelStyle = .rounded
        raw.target = owner
        raw.action = #selector(ImageViewer.loadOriginal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        status.isHidden = true
        raw.isHidden = true
        NSLayoutConstraint.activate([
            top.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:28),
            top.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-28),
            top.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor,constant:18),
            bottom.centerXAnchor.constraint(equalTo:root.centerXAnchor),
            bottom.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-20),
            bottom.widthAnchor.constraint(lessThanOrEqualTo:root.widthAnchor,constant:-56),
            leftPanel.centerYAnchor.constraint(equalTo:root.centerYAnchor),
            leftPanel.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:18),
            rightPanel.centerYAnchor.constraint(equalTo:root.centerYAnchor),
            rightPanel.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-18),
            rightPanel.heightAnchor.constraint(lessThanOrEqualTo:root.heightAnchor,constant:-120),
            info.widthAnchor.constraint(equalToConstant:250)
        ])
        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.isSelectable = false
        groupLabel.textColor = .white
        groupLabel.font = .systemFont(ofSize:14)
        groupLabel.maximumNumberOfLines = 2
        groupLabel.preferredMaxLayoutWidth = 692
        groupLabel.cell?.truncatesLastVisibleLine = true
        groupNote.translatesAutoresizingMaskIntoConstraints = false
        groupNote.wantsLayer = true
        groupNote.layer?.backgroundColor = NSColor(white:0.11,alpha:0.82).cgColor
        groupNote.layer?.cornerRadius = 6
        groupNote.isHidden = true
        groupNote.addSubview(groupLabel)
        root.addSubview(groupNote)
        NSLayoutConstraint.activate([
            groupLabel.leadingAnchor.constraint(equalTo:groupNote.leadingAnchor,constant:14),
            groupLabel.trailingAnchor.constraint(equalTo:groupNote.trailingAnchor,constant:-14),
            groupLabel.topAnchor.constraint(equalTo:groupNote.topAnchor,constant:8),
            groupLabel.bottomAnchor.constraint(equalTo:groupNote.bottomAnchor,constant:-8),
            groupNote.centerXAnchor.constraint(equalTo:root.centerXAnchor),
            groupNote.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-80),
            groupNote.widthAnchor.constraint(lessThanOrEqualTo:root.widthAnchor,constant:-48)
        ])
        refresh()
    }

    @objc private func runCommand(_ sender:NSButton) {
        if let command = ImageViewer.Command(rawValue:sender.tag) { owner.perform(command) }
    }

    @objc private func toggleLock() { owner.perform(.lock) }
    @objc private func copyPath() { owner.host?.fileActions.copyPaths() }
    @objc private func copyFile() { owner.host?.fileActions.copyFiles() }
    @objc private func reveal() { owner.host?.fileActions.reveal() }
    @objc private func openDefault() { owner.host?.fileActions.openDefault() }
    @objc private func windowView() { owner.perform(.fullScreen) }
    @objc private func returnToList() { owner.perform(.close) }

    @objc private func changeWheel(_ sender:NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? String else { return }
        var settings = owner.settings
        settings.wheel = value
        owner.saveSettings(settings)
        refresh()
    }

    @objc private func changePress(_ sender:NSPopUpButton) {
        guard let value = sender.selectedItem?.representedObject as? Int else { return }
        var settings = owner.settings
        settings.percent = value
        owner.saveSettings(settings)
        refresh()
    }

    /// 按当前文件类型和设置同步按钮、选择器、标题和提示。
    /// 窗口查看时这些控件都在隐藏的浮层里，不必逐张刷新：进入全屏（activate）和浮层出现（appear）时会刷新。
    func refresh() {
        guard enabled else { return }
        let image = owner.isImage
        for view in imageOnly { view.isHidden = !image }
        labeled(openButton,"arrow.up.forward.app",owner.isVideo || owner.isAudio ? "使用本地播放器打开" : "用默认应用打开")
        wheel.isHidden = owner.isVideo
        let unit = image ? "张" : "项"
        previous.toolTip = "上一\(unit)（←、Page Up、退格）"
        next.toolTip = "下一\(unit)（→、Page Down、空格）"
        let mode = owner.settings.wheel ?? "next"
        if let item = wheel.itemArray.first(where:{ ($0.representedObject as? String) == mode }) { wheel.select(item) }
        let percent = owner.settings.percent
        let choices = Set(Self.pressPercents).union([percent]).sorted()
        if press.itemArray.compactMap({ $0.representedObject as? Int }) != choices {
            press.removeAllItems()
            for value in choices { press.addItem(withTitle:"长按放大：\(value)%"); press.lastItem?.representedObject = value }
        }
        if let item = press.itemArray.first(where:{ ($0.representedObject as? Int) == percent }) { press.select(item) }
        let locked = owner.canvas.isLocked
        labeled(lock,locked ? "lock.fill" : "lock.open",locked ? "已锁定缩放比例（⇧⌘L）" : "锁定缩放比例（⇧⌘L）")
        lock.isEnabled = owner.canvas.image != nil
        updateTitle()
        if !panels.isEmpty, !panels[3].isHidden { composeInfo() }
    }

    func updateRaw() {
        let image = owner.canvas.image
        let loading = owner.rawToken != nil
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let badge = image?.badge ?? ""
        if status.stringValue != badge { status.stringValue = badge }
        status.isHidden = badge.isEmpty
        raw.isHidden = status.isHidden || image?.origin == .full
        let action = loading ? "正在解码 · 取消" : "载入 RAW 原图"
        if raw.title != action { raw.title = action }
        hasBadge = !status.isHidden || !owner.animation.bar.isHidden
        if !owner.isImmersive { showWindowBadge() }
        if enabled { refresh() }
    }

    private func showWindowBadge() {
        guard !panels.isEmpty else { return }
        panels[1].isHidden = !hasBadge
        panels[1].alphaValue = hasBadge ? 1 : 0
    }

    func resetFile() {
        metadata?.cancel()
        exif = ""
        for label in [info,title,infoName] where !label.stringValue.isEmpty { label.stringValue = "" }
        spinner.stopAnimation(nil)
        status.isHidden = true
        raw.isHidden = true
        hasBadge = false
        if !owner.isImmersive { showWindowBadge() }
    }

    func activate(_ full:Bool) {
        let continuing = enabled && full && !owner.reading
        enabled = full && !owner.reading
        playback = owner.isVideo || owner.shownKind == .audio
        controls.isHidden = !enabled
        refresh()
        if continuing {
            // 翻到其他类型时保留已显示的浮层，只收起播放控件所在的底边。
            if playback, panels.count > 1, !panels[1].isHidden { fade(panels[1]) }
            if playback { revealCursor() } else { scheduleCursor() }
            return
        }
        revealCursor()
        for p in panels {
            p.layer?.removeAllAnimations()
            p.isHidden = true
            p.alphaValue = 0
        }
        if enabled { scheduleCursor() }
        else if !full { showWindowBadge() }
        if !full { strip.unload() }
    }

    func revealCursor() {
        idle?.cancel()
        if cursorHidden { NSCursor.unhide(); cursorHidden = false }
    }

    func motion(_ point:CGPoint) {
        guard enabled else { return }
        revealCursor()
        let bounds = root.bounds
        let near = [bounds.maxY-point.y < 52, point.y < 52, point.x < 40, bounds.maxX-point.x < 40]
        for (i,p) in panels.enumerated() {
            let allowed = !(i == 1 && playback)
            let show = allowed && (near[i] || (!p.isHidden && p.frame.insetBy(dx:-22,dy:-26).contains(point)))
            if show {
                if p.isHidden || p.alphaValue < 1 { appear(i) }
                p.layer?.removeAnimation(forKey:"opacity")
                p.isHidden = false
                p.alphaValue = 1
            } else if !p.isHidden { fade(p) }
        }
        scheduleCursor()
    }

    private func appear(_ i:Int) {
        refresh()
        if i == 0 { strip.reveal(owner.index) }
        if i == 3 { composeInfo() }
    }

    private func fade(_ p:NSVisualEffectView) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            p.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in if p.alphaValue == 0 { p.isHidden = true } }
        }
    }

    /// 查看的文件变化：胶片条和标题跟随。
    func followed(_ index:Int) {
        updateTitle()
        if !panels.isEmpty, !panels[0].isHidden { strip.reveal(index) }
    }

    private var trackingEvents: Bool { RunLoop.current.currentMode == .eventTracking }

    var cursorState: String {
        let point = root.convert(root.window?.mouseLocationOutsideOfEventStream ?? .zero,from:nil)
        return "enabled=\(enabled) playback=\(playback) menuDepth=\(trackingDepth) tracking=\(trackingEvents) key=\(root.window?.isKeyWindow == true) inside=\(root.bounds.contains(point)) cancelled=\(idle?.isCancelled == true)"
    }

    private func scheduleCursor() {
        idle?.cancel()
        guard enabled, !playback, trackingDepth == 0 else { return }
        idle = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(1600)) } catch { return }
            guard let self, enabled, !playback, !cursorHidden, trackingDepth == 0,
                  !trackingEvents, root.window?.isKeyWindow == true,
                  root.bounds.contains(root.convert(root.window?.mouseLocationOutsideOfEventStream ?? .zero,from:nil))
            else { return }
            NSCursor.hide()
            cursorHidden = true
        }
    }

    /// 原版顶部标题：位置、文件名、详情，按文件夹分组时加上所在文件夹和它的容量。
    /// 标题和位置只在全屏浮层里显示，窗口查看时只跟随文件夹提示；进入全屏时 refresh 会补上。
    func updateTitle() {
        guard enabled else { updateGroup(); return }
        let results = owner.browser.results
        let place = "\(owner.index+1) / \(results.count)"
        if position.stringValue != place { position.stringValue = place }
        var parts = [place]
        if let file = owner.current {
            parts.append(file.name)
            parts.append(detail(file))
        } else if !owner.titleText.isEmpty { parts.append(owner.titleText) }
        if owner.isImage, !owner.scaleText.isEmpty { parts.append(owner.scaleText) }
        if let groups = owner.host?.grid.folderRows.groups, !groups.isEmpty, owner.index < results.count {
            let section = results.sectionIndex(owner.index)
            if groups.indices.contains(section) {
                let group = groups[section]
                let size = group.bytes.map { ByteCountFormatter.string(fromByteCount:$0,countStyle:.file) } ?? "容量未知"
                parts.append("文件夹：\(group.path.isEmpty ? "本目录文件" : group.path)　\(size)"
                             + (owner.browser.isScanning ? " · 部分统计" : ""))
            }
        }
        let text = parts.joined(separator:"　　")
        if title.stringValue != text { title.stringValue = text }
        updateGroup()
    }

    /// 原版 Detail：图片为“宽 × 高 格式 · 大小”，视频和音频带时长，其他为“格式 · 大小”。
    private func detail(_ file:ScannedFile) -> String {
        let format = file.url.pathExtension.uppercased()
        let size = file.byteSize.map { ByteCountFormatter.string(fromByteCount:$0,countStyle:.file) } ?? "大小未知"
        // 相机内嵌预览不是原片尺寸，原片尺寸见右侧拍摄信息。
        if file.kind.hasImageThumbnail, let image = owner.canvas.image, image.origin != .camera,
           owner.displayedID == owner.currentID {
            let upright = owner.canvas.turns.isMultiple(of:2)
            let w = upright ? image.sourcePixelWidth : image.sourcePixelHeight
            let h = upright ? image.sourcePixelHeight : image.sourcePixelWidth
            return "\(w) × \(h)  \(format) · \(size)"
        }
        if file.kind == .video || file.kind == .audio, let media = owner.media.info, media.error == nil, media.seconds != nil {
            return "\(format) · \(media.badge) · \(size)"
        }
        return format.isEmpty ? size : "\(format) · \(size)"
    }

    func refreshInfo() {
        if !panels.isEmpty, !panels[3].isHidden { composeInfo() }
    }

    /// 右侧信息：名称、详情、位置和日期，图片加显示比例和拍摄参数，最后是当前类型可用的操作。
    private func composeInfo() {
        guard let file = owner.current else {
            infoName.stringValue = owner.titleText
            info.stringValue = help()
            return
        }
        if infoName.stringValue != file.name {
            infoName.stringValue = file.name
            infoName.toolTip = file.name
            exif = ""
            readMetadata(file)
        }
        let date = file.modified?.formatted(date:.abbreviated,time:.shortened) ?? "未知"
        var head = [detail(file),"位置　\(file.relativePath)","修改　\(date)"]
        if owner.isImage, !owner.scaleText.isEmpty { head.append("显示　\(owner.scaleText)") }
        if file.placeholder { head.append("云端文件未下载") }
        info.stringValue = [head.joined(separator:"\n"),exif,help()].filter { !$0.isEmpty }.joined(separator:"\n\n")
    }

    private func readMetadata(_ file:ScannedFile) {
        metadata?.cancel()
        guard !file.placeholder, file.kind.hasImageThumbnail else { return }
        metadata = Task { [weak self] in
            let fields = await Task.detached { Self.fields(file.url) }.value
            guard !Task.isCancelled, let self, owner.current == file else { return }
            exif = fields
            composeInfo()
        }
    }

    /// 原版右侧的操作提示，按当前文件类型和设置给出。
    private func help() -> String {
        if owner.isImage {
            let wheel = switch owner.settings.wheel ?? "next" {
            case "pan": "平移"
            case "zoom": "缩放"
            default: "切换图片和视频，等宽或等高查看长图时平移"
            }
            return ["滚轮　\(wheel)","⌘ + 滚轮　以指针为中心缩放","⌥ + 滚轮　平移",
                    "单击　适屏 / 100%",
                    owner.settings.lens == true ? "按住　局部放大镜 \(owner.settings.percent)%" : "按住　整张图片临时放大到 \(owner.settings.percent)%",
                    "放大后拖动　平移",
                    "双击、Esc　返回列表","⌃⌘F　全屏 / 窗口查看",
                    "锁定缩放　\(owner.canvas.isLocked ? "已开启" : "已关闭")（⇧⌘L）"].joined(separator:"\n")
        }
        var lines = ["空格、退格、← →、Page Up / Page Down　切换文件"]
        if playback { lines.append("播放控件　播放、暂停、进度和音量") }
        lines += ["Esc　返回列表","⌃⌘F　全屏 / 窗口查看"]
        return lines.joined(separator:"\n")
    }

    /// 原版 FormatViewerExif：只列出图片中有的拍摄信息，一项都没有时说明未检测到；
    /// 读不出时说明无法读取。尺寸是原片尺寸，相机内嵌预览时也以它为准。
    nonisolated private static func fields(_ url:URL) -> String {
        var s = stat()
        guard lstat(url.path,&s) == 0, s.st_mode & S_IFMT == S_IFREG, !CloudFile.check(url,flags:s.st_flags),
              let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any] else {
            return "尺寸未知\n\nEXIF\n部分 EXIF 信息无法读取"
        }
        let size = ImageDecoding.orientedPixelSize(source)
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString:Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString:Any]
        func number(_ value: Any?) -> Double? {
            let n = (value as? NSNumber)?.doubleValue ?? (value as? [NSNumber])?.first?.doubleValue
            return n.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        func short(_ value: Double) -> String {
            let text = String(format:"%.1f",value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
        var lines: [String] = []
        func add(_ label: String, _ value: String?) {
            guard let value = value?.trimmingCharacters(in:.whitespacesAndNewlines), !value.isEmpty else { return }
            lines.append(label+"　"+value)
        }
        var camera: [String] = []
        for part in [tiff?[kCGImagePropertyTIFFMake],tiff?[kCGImagePropertyTIFFModel]].compactMap({ $0 as? String }) {
            let value = part.trimmingCharacters(in:.whitespacesAndNewlines)
            if !value.isEmpty && !camera.contains(value) { camera.append(value) }
        }
        add("相机",camera.joined(separator:" "))
        add("镜头",exif?[kCGImagePropertyExifLensModel] as? String)
        add("拍摄时间",(exif?[kCGImagePropertyExifDateTimeOriginal] as? String).map {
            $0.count >= 10 ? $0.prefix(10).replacingOccurrences(of:":",with:"-") + $0.dropFirst(10) : $0
        })
        add("ISO",number(exif?[kCGImagePropertyExifISOSpeedRatings]).map { String(Int($0.rounded())) })
        add("快门",number(exif?[kCGImagePropertyExifExposureTime]).map {
            $0 < 1 ? String(format:"1/%.0f s",1/$0) : String(format:"%g s",$0)
        })
        add("光圈",number(exif?[kCGImagePropertyExifFNumber]).map { "f/" + short($0) })
        add("焦距",number(exif?[kCGImagePropertyExifFocalLength]).map { short($0) + " mm" })
        let dimensions = size.0 > 0 && size.1 > 0 ? "尺寸　\(size.0) × \(size.1)" : "尺寸未知"
        return dimensions + "\n\n" + (lines.isEmpty ? "未检测到拍摄 EXIF 信息" : (["EXIF"] + lines).joined(separator:"\n"))
    }
}
