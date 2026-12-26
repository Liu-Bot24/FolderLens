import AppKit
import FolderLensCore
import UniformTypeIdentifiers

/// 在后台执行可能被网络卷卡住的检查，超时后不再等待。
enum Briefly {
    private final class Once: @unchecked Sendable {
        let lock = NSLock()
        var done = false
        func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
    }

    static func run<T: Sendable>(_ timeout: Duration, _ work: @escaping @Sendable () -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = Once()
            Task.detached(priority: .userInitiated) {
                let value = work()
                if once.claim() { continuation.resume(returning: value) }
            }
            Task.detached {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }
}

/// 表单式工作表的公共部分：标题、说明、错误提示和底部按钮。
@MainActor
class SheetForm: NSObject {
    let window: NSWindow
    let stack = NSStackView()
    let message = NSTextField(wrappingLabelWithString: "")
    let primary: NSButton
    let secondary: NSButton
    static let width: CGFloat = 440

    init(title: String, primary: String, secondary: String) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.width + 40, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        self.primary = NSButton(title: primary, target: nil, action: nil)
        self.secondary = NSButton(title: secondary, target: nil, action: nil)
        super.init()
        window.title = title
        let heading = NSTextField(labelWithString: title)
        heading.font = .boldSystemFont(ofSize: NSFont.systemFontSize + 2)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.addArrangedSubview(heading)
        message.textColor = .systemRed
        message.isHidden = true
        message.preferredMaxLayoutWidth = Self.width
        self.primary.keyEquivalent = "\r"
        self.secondary.keyEquivalent = "\u{1b}"
        self.primary.target = self
        self.secondary.target = self
        self.primary.action = #selector(primaryClicked)
        self.secondary.action = #selector(secondaryClicked)
        window.contentView = stack
    }

    /// 内容加完后调用：加入提示和按钮，按内容定高。
    func finishLayout() {
        stack.addArrangedSubview(message)
        let buttons = NSStackView(views: [NSView(), secondary, primary])
        buttons.spacing = 12
        stack.addArrangedSubview(buttons)
        buttons.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        for view in stack.arrangedSubviews where view !== buttons {
            view.widthAnchor.constraint(lessThanOrEqualToConstant: Self.width).isActive = true
        }
        window.setContentSize(stack.fittingSize)
    }

    func label(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.preferredMaxLayoutWidth = Self.width
        field.textColor = .secondaryLabelColor
        return field
    }

    func show(_ text: String?, error: Bool = true) {
        message.stringValue = text ?? ""
        message.textColor = error ? .systemRed : .secondaryLabelColor
        message.isHidden = text == nil
        window.setContentSize(stack.fittingSize)
    }

    func present(on parent: NSWindow?, verification: Bool) {
        guard !verification, let parent else { return }
        parent.beginSheet(window)
    }

    func end() {
        window.sheetParent?.endSheet(window)
        window.orderOut(nil)
    }

    @objc func primaryClicked() {}
    @objc func secondaryClicked() { end() }
}

/// 原版 PlayerSettingsDialog（工具 → 播放器设置…）：双击视频时内置或外部播放；外部播放用系统默认或指定播放器；
/// 指定的播放器支持 M3U8 时可按筛选顺序播放多个视频。
@MainActor
final class PlayerSettingsSheet: SheetForm {
    unowned let host: MainWindowController
    let internalVideo = NSButton(checkboxWithTitle: "双击视频时使用内置播放", target: nil, action: nil)
    let mode = NSPopUpButton(frame: .zero, pullsDown: false)
    let players = NSPopUpButton(frame: .zero, pullsDown: false)
    let playlists = NSButton(checkboxWithTitle: "此播放器支持 M3U8 播放列表", target: nil, action: nil)
    private let custom = NSStackView()
    private var previous: NSMenuItem?
    private(set) var saving = false

    init(host: MainWindowController) {
        self.host = host
        super.init(title: "视频播放器", primary: "保存", secondary: "取消")
        let settings = host.viewer.settings
        stack.addArrangedSubview(label("检查器和查看器中的播放按钮始终使用内置播放。双击视频默认使用外部播放器，也可在下方改为内置播放。"))
        internalVideo.state = settings.internalVideo == true ? .on : .off
        stack.addArrangedSubview(internalVideo)
        mode.addItems(withTitles: ["系统默认播放器", "指定播放器"])
        mode.target = self
        mode.action = #selector(modeChanged)
        stack.addArrangedSubview(row("打开视频的方式", mode))
        fillPlayers(current: settings.player.map { URL(fileURLWithPath: $0) })
        players.target = self
        players.action = #selector(playerChanged)
        playlists.state = settings.playlists == true ? .on : .off
        custom.orientation = .vertical
        custom.alignment = .leading
        custom.spacing = 10
        custom.addArrangedSubview(row("播放器", players))
        custom.addArrangedSubview(playlists)
        stack.addArrangedSubview(custom)
        stack.addArrangedSubview(label("系统默认播放器用于打开单个视频和音频。指定支持播放列表的播放器（例如 IINA 或 VLC）后，可以用“工具 → 播放筛选结果…”按当前筛选顺序播放多个视频。"))
        mode.selectItem(at: settings.player == nil ? 0 : 1)
        custom.isHidden = settings.player == nil
        finishLayout()
    }

    private func row(_ title: String, _ control: NSView) -> NSStackView {
        let row = NSStackView(views: [NSTextField(labelWithString: title), control])
        row.spacing = 8
        return row
    }

    /// 列出系统中能打开视频的应用，当前设置的播放器即使不在其中也保留。
    private func fillPlayers(current: URL?) {
        players.removeAllItems()
        var apps = NSWorkspace.shared.urlsForApplications(toOpen: .movie)
        if let current, !apps.contains(where: { $0.standardizedFileURL == current.standardizedFileURL }) { apps.insert(current, at: 0) }
        let sorted = apps.sorted { $0.deletingPathExtension().lastPathComponent.localizedStandardCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending }
        for app in sorted {
            players.addItem(withTitle: app.deletingPathExtension().lastPathComponent)
            players.lastItem?.representedObject = app
            players.lastItem?.toolTip = app.path
        }
        if !sorted.isEmpty { players.menu?.addItem(.separator()) }
        players.addItem(withTitle: "选择其他应用…")
        if let current, let item = players.itemArray.first(where: { ($0.representedObject as? URL)?.standardizedFileURL == current.standardizedFileURL }) {
            players.select(item)
        } else {
            players.selectItem(at: 0)
            if players.selectedItem?.representedObject == nil { players.select(nil) }
        }
        previous = players.selectedItem
    }

    @objc private func modeChanged() {
        custom.isHidden = mode.indexOfSelectedItem == 0
        show(nil)
    }

    @objc private func playerChanged() {
        show(nil)
        guard players.selectedItem?.representedObject == nil else {
            if previous?.representedObject as? URL != players.selectedItem?.representedObject as? URL { playlists.state = .off }
            previous = players.selectedItem
            return
        }
        players.select(previous)
        guard !host.browser.verification else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "选择"
        panel.message = "选择用来播放视频的应用"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.choose(url)
        }
    }

    func choose(_ url: URL) {
        if let item = players.itemArray.first(where: { ($0.representedObject as? URL)?.standardizedFileURL == url.standardizedFileURL }) {
            players.select(item)
        } else {
            players.insertItem(withTitle: url.deletingPathExtension().lastPathComponent, at: 0)
            players.item(at: 0)?.representedObject = url
            players.item(at: 0)?.toolTip = url.path
            players.selectItem(at: 0)
        }
        if previous?.representedObject as? URL != url { playlists.state = .off }
        previous = players.selectedItem
    }

    override func primaryClicked() {
        guard !saving else { return }
        let chosen = mode.indexOfSelectedItem == 1 ? players.selectedItem?.representedObject as? URL : nil
        if mode.indexOfSelectedItem == 1 && chosen == nil {
            show("请选择播放器应用，或切换为系统默认播放器。")
            return
        }
        saving = true
        for control in [primary, mode, players, playlists, internalVideo] as [NSControl] { control.isEnabled = false }
        let internalVideo = internalVideo.state == .on, playlists = playlists.state == .on
        Task {
            var problem: String?
            if let chosen {
                switch await Briefly.run(.seconds(5), { Self.isApplication(chosen) }) {
                case nil: problem = "检查播放器位置超时，请确认该位置可访问。"
                case false?: problem = "请选择存在的播放器应用，或切换为系统默认播放器。"
                case true?: break
                }
            }
            saving = false
            for control in [primary, mode, players, self.playlists, self.internalVideo] as [NSControl] { control.isEnabled = true }
            if let problem { show("设置未保存：" + problem); return }
            host.savePlayer(internalVideo: internalVideo, player: chosen, playlists: chosen != nil && playlists)
            end()
        }
    }

    nonisolated static func isApplication(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return url.isFileURL && url.pathExtension.lowercased() == "app"
            && FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
            && Bundle(url: url)?.executableURL != nil
    }
}

/// 原版 PlayResultVideos（工具 → 播放筛选结果…）：按当前列表顺序把视频写成 M3U8，交给指定播放器。
@MainActor
final class PlaylistSheet: SheetForm {
    unowned let host: MainWindowController
    let scope = NSPopUpButton(frame: .zero, pullsDown: false)
    private let flag = CancellationFlag()
    private let results: any Results
    private let catalog: Catalog
    private let current: Int
    private let chosen: IndexSet
    private let directory: URL
    private let player: URL
    private(set) var busy = false
    private(set) var lastBatch: Playlist.Batch?

    init?(host: MainWindowController) {
        let b = host.browser
        guard let player = host.player, host.viewer.settings.playlists == true, let catalog = b.catalog,
              b.results.count > 0, let data = b.library?.directory else { return nil }
        self.host = host
        self.player = player
        self.catalog = catalog
        results = b.results
        directory = data.appendingPathComponent("playlists", isDirectory: true)
        let id = host.viewing ? host.viewer.currentID : host.grid.previewID
        current = id.flatMap(b.results.index) ?? 0
        chosen = host.viewing ? [] : host.grid.selected
        super.init(title: "播放筛选结果", primary: "开始播放", secondary: "关闭")
        var titles = ["当前结果的全部视频", "从当前项开始的后续视频"]
        if !chosen.isEmpty { titles.append("仅选中项目中的视频（已选 \(chosen.count.formatted()) 项）") }
        scope.addItems(withTitles: titles)
        scope.selectItem(at: chosen.count > 1 ? 2 : 0)
        let row = NSStackView(views: [NSTextField(labelWithString: "播放范围"), scope])
        row.spacing = 8
        stack.addArrangedSubview(row)
        stack.addArrangedSubview(label("按当前列表顺序播放，一次最多 10,000 个视频。超过上限请缩小筛选或选择范围。播放器：\(player.deletingPathExtension().lastPathComponent)"))
        finishLayout()
    }

    override func primaryClicked() {
        guard !busy else { return }
        let indexes: IndexSet = switch scope.indexOfSelectedItem {
        case 1: IndexSet(integersIn: current..<results.count)
        case 2: chosen
        default: IndexSet(integersIn: 0..<results.count)
        }
        busy = true
        primary.isEnabled = false
        scope.isEnabled = false
        show("正在生成播放列表…", error: false)
        let results = results, catalog = catalog, flag = flag, directory = directory
        let epoch = host.browser.rootEpoch
        Task {
            do {
                let batch = try await Task.detached(priority: .userInitiated) { () throws -> Playlist.Batch in
                    var videos = IndexSet()
                    for index in indexes where results.kind(at: index) == .video {
                        if flag.isSet { throw CancellationError() }
                        videos.insert(index)
                        if videos.count > Playlist.limit { throw PlaylistError("一次最多播放 10,000 个视频，请缩小筛选或选择范围。") }
                    }
                    guard !videos.isEmpty else { throw PlaylistError("该范围没有可播放的视频。") }
                    let files = try FileSelection(catalog: catalog, results: results, indexes: videos).files()
                    guard files.count == videos.count else { throw PlaylistError("播放结果已失效，请重新应用筛选。") }
                    if flag.isSet { throw CancellationError() }
                    return try Playlist.write(zip(videos, files).map { (index: $0, url: $1.url) }, into: directory)
                }.value
                busy = false
                guard !flag.isSet else { return }
                guard epoch == host.browser.rootEpoch else { throw PlaylistError("文件夹已变化，请重新选择播放范围。") }
                lastBatch = batch
                host.openPlaylist(batch.url, with: player)
                host.note("已打开 \(batch.count.formatted()) 个视频（结果位置 \((batch.first + 1).formatted())–\((batch.last + 1).formatted())）。")
                end()
            } catch is CancellationError {
                busy = false
            } catch {
                busy = false
                guard !flag.isSet else { return }
                show("无法播放：" + error.localizedDescription)
                primary.isEnabled = true
                scope.isEnabled = true
            }
        }
    }

    override func secondaryClicked() {
        flag.set()
        end()
    }
}

extension MainWindowController {
    /// 指定的外部播放器；未指定时用系统默认应用。
    var player: URL? { viewer.settings.player.map { URL(fileURLWithPath: $0) } }

    @objc func playerSettings() {
        let sheet = PlayerSettingsSheet(host: self)
        playerSheet = sheet
        sheet.present(on: window, verification: browser.verification)
    }

    func savePlayer(internalVideo: Bool, player: URL?, playlists: Bool) {
        var value = viewer.settings
        value.internalVideo = internalVideo
        value.player = player?.path
        value.playlists = player != nil && playlists ? true : nil
        viewer.saveSettings(value)
        note("播放器设置已保存。")
    }

    @objc func playResults(_ sender: Any?) {
        guard let sheet = PlaylistSheet(host: self) else { return }
        playlistSheet = sheet
        sheet.present(on: window, verification: browser.verification)
    }

    func openPlaylist(_ url: URL, with app: URL) {
        if browser.verification { fileActions.verifiedApp = app; fileActions.verifiedOpen = url; return }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { [weak self] _, error in
            guard let error else { return }
            Task { @MainActor in self?.libraryUI.report("无法打开播放器：" + error.localizedDescription) }
        }
    }
}
