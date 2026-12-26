import AppKit
import FolderLensCore

/// 原版剪切、粘贴、移动到…与拖入文件。在后台拷贝或移动，不覆盖已有项目；
/// 拖入时与访达相同：同一卷默认移动、不同卷默认拷贝，按住 ⌥ 拷贝，按住 ⌘ 移动。
@MainActor
final class TransferController: NSObject {
    unowned let host: MainWindowController
    private(set) var busy = false
    private(set) var status: TransferStatus?
    private(set) var action: TransferAction = .copy
    private(set) var lastResult: TransferResult?
    private(set) var lastProblems: [String] = []
    private var flag = CancellationFlag()
    private var finished: [() -> Void] = []
    private var conflictAlert: NSAlert?
    private var panel: TransferPanel?
    private var panelDelay: Task<Void, Never>?
    private var destinationName = ""
    /// 剪切后的剪贴板：粘贴时移动。剪贴板被其他内容替换后失效。
    private var cutBoard: (change: Int, identities: [String: String])?
    private var dropCache: (sequence: Int, destination: String, same: Bool)?
    /// 拖动经过时每次移动都会询问，同一次拖动只读一次剪贴板。
    private var dragURLs: (sequence: Int, urls: [URL])?
    /// 验证用：遇到同名项目时的选择，以及跳过停止前的等待。
    var verificationPolicy: ConflictPolicy = .keepBoth

    init(_ host: MainWindowController) { self.host = host }

    private var pasteboard: NSPasteboard { host.fileActions.pasteboard }
    private static let urlOptions: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    private func fileURLs(_ board: NSPasteboard) -> [URL] {
        (board.readObjects(forClasses: [NSURL.self], options: Self.urlOptions) as? [URL]) ?? []
    }

    /// 原版 FileTransferDirectory：浏览文件夹（非收藏夹、非查看器）时的当前位置，含浏览范围。
    var browsedDirectory: URL? {
        let b = host.browser
        guard !host.viewing, b.collection == nil, let root = b.root, root.isFileURL else { return nil }
        let folder = b.query.scopeFolder
        return folder.isEmpty ? root : root.appendingPathComponent(folder, isDirectory: true)
    }

    var canPaste: Bool {
        !busy && browsedDirectory != nil && pasteboard.canReadObject(forClasses: [NSURL.self], options: Self.urlOptions)
    }

    var pastesMove: Bool { cutBoard?.change == pasteboard.changeCount }

    var statusSuffix: String {
        guard busy else { return "" }
        guard let status, status.total > 0 else { return "，正在准备\(action.verb)…" }
        var text = "，正在\(action.verb) \(min(status.done + 1, status.total).formatted())/\(status.total.formatted()) 项"
        if status.totalBytes > 0 {
            text += "（\(Self.size(status.bytes)) / \(Self.size(status.totalBytes))）"
        }
        return text + "…"
    }

    static func size(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }

    // MARK: 剪切与粘贴

    /// 原版 Ctrl+X：剪贴板写入文件，粘贴到 FolderLens 时移动。访达中请用 ⌥⌘V 移动。
    func cut() {
        guard !busy else { return }
        host.fileActions.withSelection(limit: "剪切") { [weak self] files in
            guard let self else { return }
            pasteboard.clearContents()
            pasteboard.writeObjects(files.map { $0.url as NSURL })
            var identities: [String: String] = [:]
            for file in files { identities[file.url.standardizedFileURL.path] = file.identity }
            cutBoard = (pasteboard.changeCount, identities)
            host.note("已剪切 \(files.count.formatted()) 项，请到目标文件夹粘贴（在访达中按 ⌥⌘V 移动）。")
        }
    }

    /// 原版 Ctrl+V：拷贝到当前文件夹；剪切来的文件移动到这里。
    func paste(forceMove: Bool) {
        guard !busy, let destination = browsedDirectory else { return }
        let urls = fileURLs(pasteboard)
        guard !urls.isEmpty else { return }
        let change = pasteboard.changeCount
        let cut = cutBoard?.change == change ? cutBoard : nil
        start(urls, identities: cut?.identities ?? [:], into: destination, action: forceMove || cut != nil ? .move : .copy) { [weak self] result in
            // 与资源管理器相同，剪切的文件全部移走后清空剪贴板。
            guard let self, cut != nil, result.failures.isEmpty, result.retained.isEmpty, !result.cancelled,
                  pasteboard.changeCount == change else { return }
            pasteboard.clearContents()
            cutBoard = nil
        }
    }

    /// 原版“移动到…”：选择文件夹后移动所选文件。
    func moveTo() {
        guard !busy else { return }
        host.fileActions.withSelection(limit: "移动") { [weak self] files in
            guard let self, let window = host.window, !host.browser.verification else { return }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "移动"
            panel.message = "将所选的 \(files.count.formatted()) 个项目移到："
            panel.directoryURL = browsedDirectory ?? files.first?.url.deletingLastPathComponent()
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                self?.move(files, to: url)
            }
        }
    }

    func move(_ files: [ScannedFile], to destination: URL) {
        var identities: [String: String] = [:]
        for file in files { identities[file.url.standardizedFileURL.path] = file.identity }
        start(files.map(\.url), identities: identities, into: destination, action: .move)
    }

    // MARK: 拖入

    /// 拖到列表或侧边栏文件夹时的操作。列表内部拖回列表本身不接受。
    func dropOperation(_ info: any NSDraggingInfo, into destination: URL?, fromList: Bool) -> NSDragOperation {
        guard !busy, let destination, destination.isFileURL else { return [] }
        if !fromList, isListDrag(info) { return [] }
        let urls = urls(of: info)
        guard !urls.isEmpty, urls.count <= Transfer.maximumItems else { return [] }
        let target = destination.standardizedFileURL.path
        if urls.contains(where: { let path = $0.standardizedFileURL.path; return path == target || target.hasPrefix(path + "/") }) {
            return []
        }
        let mask = info.draggingSourceOperationMask
        let move = !mask.intersection([.move, .generic]).isEmpty
        let copy = mask.contains(.copy)
        if mask == .copy { return .copy }
        if mask == .generic || mask == .move { return .move }
        if !move && !copy { return [] }
        if !move { return .copy }
        if !copy { return .move }
        return sameVolume(urls, destination, sequence: info.draggingSequenceNumber) ? .move : .copy
    }

    func drop(_ info: any NSDraggingInfo, into destination: URL?, fromList: Bool) -> Bool {
        let operation = dropOperation(info, into: destination, fromList: fromList)
        guard let destination, !operation.isEmpty else { return false }
        let urls = urls(of: info)
        var identities: [String: String] = [:]
        if isListDrag(info) {
            for file in host.grid.selectionFiles.values { identities[file.url.standardizedFileURL.path] = file.identity }
        }
        start(urls, identities: identities, into: destination, action: operation == .move ? .move : .copy)
        return true
    }

    private func urls(of info: any NSDraggingInfo) -> [URL] {
        if let cached = dragURLs, cached.sequence == info.draggingSequenceNumber { return cached.urls }
        let urls = fileURLs(info.draggingPasteboard)
        dragURLs = (info.draggingSequenceNumber, urls)
        return urls
    }

    private func isListDrag(_ info: any NSDraggingInfo) -> Bool {
        guard let view = info.draggingSource as? NSView else { return false }
        return view === host.grid.collectionView || view === host.grid.table
    }

    private func sameVolume(_ urls: [URL], _ destination: URL, sequence: Int) -> Bool {
        if let cache = dropCache, cache.sequence == sequence, cache.destination == destination.path { return cache.same }
        var target = stat()
        var same = stat(destination.path, &target) == 0
        // 多于 512 项时按所在文件夹判断。
        let paths = urls.count <= 512 ? urls.map(\.path) : Array(Set(urls.map { $0.deletingLastPathComponent().path }))
        if same {
            for (i, path) in paths.enumerated() {
                var info = stat()
                if i >= 512 || lstat(path, &info) != 0 || info.st_dev != target.st_dev { same = false; break }
            }
        }
        dropCache = (sequence, destination.path, same)
        return same
    }

    // MARK: 执行

    func start(_ sources: [URL], identities: [String: String] = [:], into destination: URL, action: TransferAction,
               completion: ((TransferResult) -> Void)? = nil) {
        guard !busy, !sources.isEmpty else { return }
        let b = host.browser
        if b.verification {
            guard let data = b.dataDir?.standardizedFileURL.path,
                  ([destination] + sources).allSatisfy({ $0.standardizedFileURL.path.hasPrefix(data + "/") }) else {
                host.libraryUI.report("验证仅允许操作本次夹具")
                return
            }
        }
        busy = true
        self.action = action
        status = nil
        lastProblems = []
        destinationName = destination.lastPathComponent
        let flag = CancellationFlag()
        self.flag = flag
        host.note(nil)
        host.updateTitle()
        let epoch = b.rootEpoch
        let group = b.collection, library = b.library
        Task {
            let planned: TransferPlan
            do {
                planned = try await Task.detached(priority: .userInitiated) {
                    try Transfer.plan(sources, identities: identities, into: destination, action: action) { flag.isSet }
                }.value
            } catch {
                end(TransferResult(), plan: nil, epoch: epoch, error: error is CancellationError ? nil : error.localizedDescription,
                    completion: completion)
                return
            }
            lastProblems = planned.problems
            guard !planned.items.isEmpty, !flag.isSet else {
                var result = TransferResult()
                result.cancelled = flag.isSet
                end(result, plan: planned, epoch: epoch, error: nil, completion: completion)
                return
            }
            var policy = ConflictPolicy.keepBoth
            if !planned.conflicts.isEmpty {
                guard let chosen = await choosePolicy(planned), !flag.isSet else {
                    var result = TransferResult()
                    result.cancelled = true
                    end(result, plan: planned, epoch: epoch, error: nil, completion: completion)
                    return
                }
                policy = chosen
            }
            showPanelSoon(flag)
            let result = await Task.detached(priority: .userInitiated) {
                // 收藏夹中的文件在同一卷内移动后，收藏随文件改到新位置。
                var locations: [URL: FavoriteLocation] = [:]
                if group != nil, action == .move {
                    for item in planned.items where item.sameVolume { locations[item.source] = try? FavoriteLocation(url: item.source) }
                }
                let result = Transfer.run(planned, policy: policy, flag: flag) { status in
                    Task { @MainActor in self.progressed(status, flag) }
                }
                if let group, let library {
                    for done in result.completed {
                        if let old = locations[done.source] { try? library.renamed(in: group, from: old, to: done.target) }
                    }
                }
                return result
            }.value
            end(result, plan: planned, epoch: epoch, error: nil, completion: completion)
        }
    }

    private func progressed(_ next: TransferStatus, _ owner: CancellationFlag) {
        guard busy, owner === flag else { return }
        status = next
        panel?.update(action, next, destination: destinationName)
        host.refreshStatus()
    }

    private func choosePolicy(_ plan: TransferPlan) async -> ConflictPolicy? {
        if host.browser.verification { return verificationPolicy }
        guard let window = host.window else { return nil }
        let alert = NSAlert()
        let conflicts = plan.conflicts
        alert.messageText = conflicts.count == 1
            ? "“\(plan.destination.lastPathComponent)”中已有名为“\(conflicts[0].name)”的项目。"
            : "“\(plan.destination.lastPathComponent)”中已有 \(conflicts.count.formatted()) 个同名项目。"
        alert.informativeText = "保留两者会给\(plan.action.verb)来的项目加上编号；替换会把原有项目移到废纸篓。"
        for title in ["保留两者", "跳过", "替换", "停止"] { alert.addButton(withTitle: title) }
        conflictAlert = alert
        let response = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        conflictAlert = nil
        switch response {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .skip
        case .alertThirdButtonReturn: return .replace
        default: return nil
        }
    }

    private func showPanelSoon(_ owner: CancellationFlag) {
        panelDelay?.cancel()
        guard !host.browser.verification else { return }
        panelDelay = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, busy, owner === flag else { return }
            let panel = self.panel ?? TransferPanel(stop: self)
            self.panel = panel
            panel.update(action, status, destination: destinationName)
            panel.showWindow(nil)
        }
    }

    /// 停止当前操作。已完成的项目保留；正在拷贝的项目移除临时副本。
    @objc func stop(_ sender: Any?) {
        flag.set()
        if let alert = conflictAlert, let window = host.window, alert.window.sheetParent === window {
            window.endSheet(alert.window, returnCode: .abort)
        }
    }

    /// 退出前停止并等待当前操作结束，避免在目标文件夹留下临时项目。
    func finish(_ then: @escaping () -> Void) {
        guard busy else { then(); return }
        finished.append(then)
        stop(nil)
    }

    private func end(_ result: TransferResult, plan: TransferPlan?, epoch: UInt64, error: String?,
                     completion: ((TransferResult) -> Void)?) {
        busy = false
        status = nil
        panelDelay?.cancel()
        panel?.close()
        lastResult = result
        let b = host.browser
        if !result.completed.isEmpty {
            if host.viewing, let current = host.viewer.current?.url.standardizedFileURL,
               plan?.action == .move, result.completed.contains(where: { $0.source.standardizedFileURL == current }) {
                host.exitViewer()
            }
            if epoch == b.rootEpoch, let root = b.root {
                if b.collection != nil { b.refresh() }
                else if root.isFileURL {
                    var paths: [(path: String, directory: Bool)] = []
                    for done in result.completed {
                        if plan?.action == .move, let path = Self.relative(done.source, to: root) { paths.append((path, done.directory)) }
                        if let path = Self.relative(done.target, to: root) { paths.append((path, done.directory)) }
                    }
                    if !paths.isEmpty { b.pathsChanged(paths) }
                }
            }
        }
        let verb = plan?.action.verb ?? action.verb
        var problems = (plan?.problems ?? []) + result.failures
        if !result.retained.isEmpty {
            problems.insert("目标已生成，但原项目仍在，移动未完成：" + result.retained.prefix(5).joined(separator: "、"), at: 0)
        }
        if let error {
            host.libraryUI.report(error)
        } else if !problems.isEmpty {
            let done = result.completed.count
            let total = (plan?.items.count ?? 0) + (plan?.problems.count ?? 0)
            var text = "已\(verb) \(done.formatted())/\(total.formatted()) 项。" + problems.prefix(4).joined(separator: "\n")
            if problems.count > 4 { text += "\n……另有 \(problems.count - 4) 项未完成" }
            host.libraryUI.report(text)
        } else if result.cancelled {
            host.note("操作已停止；已完成的 \(result.completed.count.formatted()) 项保留。")
        } else if !result.completed.isEmpty || result.skipped > 0 {
            host.note("已\(verb) \(result.completed.count.formatted()) 项" + (result.skipped > 0 ? "，跳过 \(result.skipped.formatted()) 项。" : "。"))
        }
        host.updateTitle()
        completion?(result)
        let waiting = finished
        finished = []
        waiting.forEach { $0() }
    }

    static func relative(_ url: URL, to root: URL) -> String? {
        let path = url.standardizedFileURL.path, base = root.standardizedFileURL.path
        if base == "/" { return path.count > 1 ? String(path.dropFirst()) : nil }
        guard path.hasPrefix(base + "/") else { return nil }
        return String(path.dropFirst(base.count + 1))
    }
}

/// 拷贝或移动进度，与访达的拷贝窗口相同可随时停止。
@MainActor
final class TransferPanel: NSWindowController {
    let message = NSTextField(labelWithString: "")
    let bar = NSProgressIndicator()
    let detail = NSTextField(labelWithString: "")
    let stopButton = NSButton(title: "停止", target: nil, action: nil)

    init(stop target: TransferController) {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        super.init(window: window)
        message.lineBreakMode = .byTruncatingMiddle
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        stopButton.target = target
        stopButton.action = #selector(TransferController.stop(_:))
        let row = NSStackView(views: [bar, stopButton])
        row.spacing = 10
        let stack = NSStackView(views: [message, row, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView?.addSubview(stack)
        if let content = window.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: content.topAnchor),
                stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
                row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
                message.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -36),
            ])
        }
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ action: TransferAction, _ status: TransferStatus?, destination: String) {
        window?.title = action.verb
        guard let status, status.total > 0 else {
            message.stringValue = "正在准备\(action.verb)到“\(destination)”…"
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            detail.stringValue = ""
            return
        }
        message.stringValue = "正在将“\(status.name)”\(action.verb)到“\(destination)”"
        if status.totalBytes > 0 {
            bar.isIndeterminate = false
            bar.doubleValue = Double(status.bytes) / Double(status.totalBytes)
        } else {
            bar.isIndeterminate = false
            bar.doubleValue = Double(status.done) / Double(status.total)
        }
        detail.stringValue = "\(min(status.done + 1, status.total).formatted())/\(status.total.formatted()) 项"
            + (status.totalBytes > 0 ? " · \(TransferController.size(status.bytes)) / \(TransferController.size(status.totalBytes))" : "")
    }
}

/// 原版“属性”：所选文件的名称、位置、格式、大小、时间、尺寸、色彩、拍摄参数和音视频信息。
@MainActor
final class PropertiesWindowController: NSWindowController {
    private let grid = NSGridView()
    private var ticket = 0
    private(set) var rows: [(String, String)] = []
    private(set) var reading = false

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 380, height: 260)
        super.init(window: window)
        grid.columnSpacing = 14
        grid.rowSpacing = 8
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(grid)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        window.contentView = scroll
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: document.topAnchor, constant: 18),
            grid.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -20),
            grid.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -18),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        window.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ file: ScannedFile, path: (String, String)) {
        ticket += 1
        let current = ticket
        window?.title = "“\(file.name)”的属性"
        reading = true
        fill([("名称", file.name), path, ("格式", FileProperties.format(file)), ("状态", "正在读取…")])
        showWindow(nil)
        Task { [weak self] in
            let rows = await FileProperties.read(file, path: path)
            guard let self, current == ticket else { return }
            reading = false
            fill(rows)
        }
    }

    private func fill(_ next: [(String, String)]) {
        rows = next
        while grid.numberOfRows > 0 { grid.removeRow(at: 0) }
        for (key, value) in next {
            let name = NSTextField(labelWithString: key)
            name.textColor = .secondaryLabelColor
            name.alignment = .right
            let text = NSTextField(wrappingLabelWithString: value)
            text.isSelectable = true
            text.preferredMaxLayoutWidth = 340
            grid.addRow(with: [name, text])
        }
        if grid.numberOfColumns > 0 {
            grid.column(at: 0).xPlacement = .trailing
            grid.column(at: 0).width = 96
        }
    }
}

/// 拖入时覆盖在列表上的提示框，不接收鼠标和拖放。
@MainActor
final class DropHighlight: NSView {
    override var isHidden: Bool {
        didSet {
            guard !isHidden else { return }
            wantsLayer = true
            layer?.borderWidth = 3
            layer?.cornerRadius = 10
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension MainWindowController {
    /// 在状态栏短暂显示操作结果，数秒后恢复为文件统计。
    func note(_ text: String?) {
        setNote(text)
        refreshStatus()
    }

    /// 原版底部状态栏：文件统计或扫描进度，后接拷贝、移动的进度；“相对路径”和缩略图大小只对网格有效。
    func refreshStatus() {
        guard !viewing else { return }
        let bar = grid.statusBar
        let base = browser.root == nil ? "" : grid.statusText
        var suffix = transfer.statusSuffix
        if base.isEmpty, suffix.hasPrefix("，") { suffix.removeFirst() }
        var text = transientNote ?? (base + suffix)
        if text.isEmpty && browser.root == nil { text = "尚未打开文件夹" }
        if bar.label.stringValue != text {
            bar.label.stringValue = text
            bar.label.toolTip = text
        }
        // 原版收藏夹中显示的是文件所在的完整路径，标签随之改为“文件路径”。
        let collection = browser.collection != nil
        let title = collection ? "文件路径" : "相对路径"
        if bar.paths.title != title {
            bar.paths.title = title
            bar.paths.toolTip = collection ? "在文件名下显示文件所在的文件夹" : "在文件名下显示文件所在的子文件夹"
        }
        let state: NSControl.StateValue = grid.showPaths ? .on : .off
        if bar.paths.state != state { bar.paths.state = state }
        let grids = !grid.details
        if bar.paths.isEnabled != grids { bar.paths.isEnabled = grids }
        if bar.slider.isEnabled != grids { bar.slider.isEnabled = grids }
    }

    @objc func cut(_ sender: Any?) { transfer.cut() }
    @objc func copy(_ sender: Any?) { fileActions.copyFiles() }
    @objc func paste(_ sender: Any?) { transfer.paste(forceMove: false) }
    /// 访达的“将项目移到这里”（⌥⌘V）。
    @objc func moveItemsHere(_ sender: Any?) { transfer.paste(forceMove: true) }
    @objc func moveTo(_ sender: Any?) { transfer.moveTo() }
}
