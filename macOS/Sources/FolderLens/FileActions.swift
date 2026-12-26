import AppKit
import Quartz
import UniformTypeIdentifiers
import FolderLensCore

@MainActor
final class FileActions: NSObject, NSMenuItemValidation, NSMenuDelegate, @MainActor QLPreviewPanelDataSource {
    unowned let host: MainWindowController
    var pasteboard: NSPasteboard
    var revealURLs: ([URL]) -> Void
    var verifiedOpen: URL?
    var verifiedApp: URL?
    private(set) var previews: [URL] = []
    private var revision = 0
    private var previewRevision = 0
    private(set) var previewRequested = false
    var panelVisible: Bool { visiblePanel != nil }
    private var visiblePanel: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return nil }
        return panel
    }

    init(_ host: MainWindowController) {
        self.host = host
        pasteboard = host.browser.verification ? NSPasteboard.withUniqueName() : .general
        revealURLs = host.browser.verification ? { _ in } : { NSWorkspace.shared.activateFileViewerSelecting($0) }
    }

    /// 文件菜单和右键菜单共用。右键菜单另有原版的剪切、拷贝、粘贴（菜单栏的在“编辑”中）。
    func append(to menu: NSMenu, context: Bool = false) {
        if context {
            for (name, action, key) in [("剪切", #selector(MainWindowController.cut(_:)), "x"),
                                        ("拷贝", #selector(MainWindowController.copy(_:)), "c"),
                                        ("粘贴", #selector(MainWindowController.paste(_:)), "v")] {
                menu.addItem(withTitle: name, action: action, keyEquivalent: key).target = host
            }
            menu.addItem(.separator())
        }
        for (name, action, key) in [
            ("在 Finder 中显示", #selector(reveal), ""), ("打开", #selector(openDefault), ""),
            ("打开方式", #selector(openWith(_:)), ""), ("复制路径", #selector(copyPaths), "c"),
            ("复制文件", #selector(copyFiles), ""), ("快速查看", #selector(quickLook), "y"),
            ("属性", #selector(showProperties), "i")
        ] {
            let item = menu.addItem(withTitle: name, action: action, keyEquivalent: key)
            item.target = self
            if key == "c" { item.keyEquivalentModifierMask = [.command, .option] }
            if name == "打开方式" {
                let submenu = NSMenu(title: name)
                submenu.delegate = self
                item.submenu = submenu
            }
        }
        host.edits.append(to:menu)
    }

    /// 剪切、移动等按所选文件操作，与拷贝的数量上限相同。
    func withSelection(limit verb: String, _ action: @escaping ([ScannedFile]) -> Void) {
        guard indexes.count <= GridViewController.dragLimit else {
            host.libraryUI.report("一次最多\(verb) \(GridViewController.dragLimit) 个文件。")
            return
        }
        resolve(action)
    }

    /// 原版“属性”：显示所选（或查看器中当前）文件的详细信息。
    @objc func showProperties() {
        guard let first = indexes.first else { return }
        let collection = host.browser.collection != nil
        resolve(only: first) { [weak self] files in
            guard let self, let file = files.first else { return }
            let path = collection ? ("完整路径", file.url.path) : ("相对路径", file.relativePath)
            host.properties.show(file, path: path)
        }
    }

    private var indexes: IndexSet {
        guard host.viewing else { return host.grid.selected }
        guard let id = host.viewer.currentID, let index = host.browser.results.index(of: id) else { return [] }
        return IndexSet(integer: index)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(quickLook), visiblePanel != nil { return true }
        return !indexes.isEmpty
    }

    var applicationTarget: URL? {
        guard let index = indexes.first else { return nil }
        if host.viewing { return host.viewer.current?.url ?? host.grid.cachedURL(at: index) }
        return host.grid.selectionURL(at: index)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard !indexes.isEmpty else { return }
        if let url = applicationTarget,
           let type = UTType(filenameExtension: url.pathExtension) {
            let apps = NSWorkspace.shared.urlsForApplications(toOpen: type)
            for app in apps.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
                let item = menu.addItem(withTitle: app.deletingPathExtension().lastPathComponent,
                                        action: #selector(openWith(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = app
            }
            if !apps.isEmpty { menu.addItem(.separator()) }
        }
        menu.addItem(withTitle: "其他…", action: #selector(openWith(_:)), keyEquivalent: "").target = self
    }

    private func resolve(only: Int? = nil, checkDownload: Bool = false, _ action: @escaping ([ScannedFile]) -> Void) {
        let targets = only.map { IndexSet(integer:$0) } ?? indexes
        guard !targets.isEmpty, let selection = try? host.libraryUI.selection(targets) else { return }
        let epoch = host.browser.rootEpoch
        if checkDownload { previewRevision += 1 } else { revision += 1 }
        let current = checkDownload ? previewRevision : revision
        Task {
            do {
                let files = try await Task.detached {
                    let files = try selection.files()
                    if checkDownload {
                        for file in files {
                            var info = stat()
                            guard !file.placeholder, lstat(file.url.path, &info) == 0,
                                  !CloudFile.check(file.url, flags: info.st_flags) else {
                                throw LibraryError("无法快速查看，请检查文件位置或用“打开”下载云端文件。")
                            }
                        }
                    }
                    return files
                }.value
                guard current == (checkDownload ? previewRevision : revision), epoch == host.browser.rootEpoch, !files.isEmpty else { return }
                action(files)
            } catch {
                guard current == (checkDownload ? previewRevision : revision), epoch == host.browser.rootEpoch else { return }
                if checkDownload { dismiss() }
                host.libraryUI.report(error.localizedDescription)
            }
        }
    }

    @objc func reveal() { resolve { self.revealURLs($0.map(\.url)) } }
    @objc func copyPaths() {
        resolve { files in
            self.pasteboard.clearContents()
            self.pasteboard.setString(files.map { $0.url.path }.joined(separator: "\n"), forType: .string)
        }
    }

    @objc func copyFiles() {
        guard indexes.count <= GridViewController.dragLimit else {
            host.libraryUI.report("一次最多复制 \(GridViewController.dragLimit) 个文件。")
            return
        }
        resolve { files in
            self.pasteboard.clearContents()
            self.pasteboard.writeObjects(files.map { $0.url as NSURL })
            self.host.note("已拷贝 \(files.count.formatted()) 项，可到目标文件夹粘贴。")
        }
    }

    @objc func openDefault() { openIndex(nil) }

    func openIndex(_ index: Int?) {
        resolve(only:index) { [weak self] files in self?.external(files) }
    }

    /// 原版 ExternalOpen：视频和音频用播放器设置中指定的播放器，其余用系统默认应用。
    func external(_ files: [ScannedFile]) {
        let player = host.player
        if host.browser.verification {
            verifiedOpen = files.first?.url
            verifiedApp = files.first.flatMap { $0.kind == .video || $0.kind == .audio ? player : nil }
            return
        }
        for file in files {
            let done: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { [weak self] _,error in
                guard error != nil else { return }
                Task { @MainActor in
                    self?.host.libraryUI.report("无法打开“\(file.name)”，请尝试其他应用。")
                }
            }
            if let player, file.kind == .video || file.kind == .audio {
                NSWorkspace.shared.open([file.url],withApplicationAt:player,configuration:.init(),completionHandler:done)
            } else {
                NSWorkspace.shared.open(file.url,configuration:.init(),completionHandler:done)
            }
        }
    }

    @objc private func openWith(_ sender: NSMenuItem) {
        let app = sender.representedObject as? URL
        resolve { files in
            let urls = files.map(\.url)
            if let app { self.launch(app, urls) } else { self.other(urls) }
        }
    }

    func other(_ urls: [URL]) {
        guard !host.browser.verification, let window = host.window else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.prompt = "打开"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.beginSheetModal(for: window) { [weak self] response in
            if response == .OK, let app = panel.url { self?.launch(app, urls) }
        }
    }

    private func launch(_ app: URL, _ urls: [URL]) {
        guard !host.browser.verification else { return }
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: .init()) { [weak self] _, error in
            if let error { Task { @MainActor in self?.host.libraryUI.report(error.localizedDescription) } }
        }
    }

    func endControl() {
        previewRevision &+= 1
        previewRequested = false
        previews = []
    }

    @objc private func panelClosed(_ note: Notification) {
        endControl()
        (note.object as? QLPreviewPanel)?.dataSource = nil
    }

    func stopForPlayback() {
        if previewRequested { dismiss() }
    }

    func dismiss() {
        endControl()
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
              panel.isVisible || panel.dataSource === self else { return }
        panel.reloadData()
        panel.updateController()
        panel.orderOut(nil)
        if panel.dataSource === self { panel.dataSource = nil }
    }

    func gridChanged() {
        host.edits.cancelEdit()
        if !host.viewing { selectionChanged() }
    }

    func selectionChanged() {
        // orderOut 的关闭动画尚未结束时 isVisible 仍为真，不能据此重启一次预览。
        guard previewRequested else { return }
        // 先卸下旧媒体，再等待新选区的路径和下载状态，期间允许取消。
        guard !indexes.isEmpty else { dismiss(); return }
        previews = []
        visiblePanel?.reloadData()
        presentPreview()
    }

    @objc func quickLook() {
        if visiblePanel != nil || previewRequested { dismiss(); return }
        presentPreview()
    }

    private func presentPreview() {
        guard !indexes.isEmpty, host.browser.catalog != nil else { return }
        previewRequested = true
        resolve(checkDownload: true) { files in
            guard let panel = QLPreviewPanel.shared() else { self.endControl(); return }
            self.host.preview.stopPlayback()
            if self.host.viewing { self.host.viewer.stopPlayback() }
            self.previews = files.map(\.url)
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: panel)
            center.addObserver(self, selector: #selector(self.panelClosed(_:)), name: NSWindow.willCloseNotification, object: panel)
            panel.updateController()
            if panel.currentController as? MainWindowController === self.host { panel.dataSource = self }
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
            if !panel.isVisible { panel.makeKeyAndOrderFront(nil) }
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previews.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previews.indices.contains(index) ? previews[index] as NSURL : nil
    }
}
