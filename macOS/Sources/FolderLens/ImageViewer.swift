import AppKit
import Synchronization
import FolderLensCore

@MainActor
final class ImageViewer: NSViewController {
    weak var host: MainWindowController?
    let browser: BrowserController
    let animation = AnimationPlayer()
    lazy var hud = ViewerHUD(self)
    let settingsQueue = DispatchQueue(label:"FolderLens.Settings")
    let rawQueue = DispatchQueue(label:"FolderLens.Original",qos:.userInitiated)
    var rawToken: CancellationFlag?
    var settings = ViewerSettings()
    private(set) var loadingImage = false { didSet { if loadingImage != oldValue { updateLoadingBadge() } } }
    /// 原版 PreparePreview 的读取提示：画面顶部居中“正在打开 文件名”，深色底白字，不拦截指针。
    private final class Badge: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    let loadingBadge: NSView = Badge()
    let loadingText = NSTextField(labelWithString: "")
    var sliding = false
    var directoryRequest: (direction:Direction, token:CancellationFlag)?
    var slideTimer: Task<Void,Never>?
    let reader = ReaderPane(frame:.zero)
    var reading = false
    /// 恢复保存的视图后，第一次阅读的文件若仍是书签所指且未改动，从书签处继续；读其他文件即作废。
    var pendingReading: (catalog: ObjectIdentifier, id: Int64, mark: SavedBrowser.Reading)?
    let canvas = ViewerCanvas()
    let media = MediaPane()
    private var autoplayID: Int64?
    /// 当前显示的文件类型。缩放、旋转等图片工具和全屏浮层控件随类型显隐。
    private(set) var shownKind: FileKind? {
        didSet {
            guard shownKind != oldValue else { return }
            host?.imageTools(isImage, video: isVideo)
            if isImmersive { hud.activate(true) }
        }
    }
    var isVideo: Bool { shownKind == .video }
    var isAudio: Bool { shownKind == .audio }
    var isImage: Bool { shownKind?.hasImageThumbnail ?? false }
    /// 标题和缩放比例显示在窗口标题栏（文件名 / 缩放），由宿主同步到窗口。
    private(set) var titleText = "" { didSet { if titleText != oldValue { host?.viewerStatusChanged() } } }
    private(set) var scaleLabel = "" { didSet { if scaleLabel != oldValue { host?.viewerStatusChanged() } } }
    let message = NSTextField(labelWithString: "")
    let cloud = CloudReader()
    let cloudButton = NSButton(title: "读取此在线文件…", target: nil, action: nil)
    /// 查看器不能显示的类型只给出文件信息和打开按钮，对应原版预览区只显示详情和路径。
    let otherKind = NSStackView()
    private let otherIcon = NSImageView()
    let otherName = NSTextField(labelWithString: "")
    let otherDetail = NSTextField(labelWithString: "")
    let otherOpen = NSButton(title: "用默认应用打开", target: nil, action: nil)
    private var canvasTop: NSLayoutConstraint!
    private var canvasBottom: NSLayoutConstraint!
    private(set) var currentID: Int64?
    private(set) var displayedID: Int64?
    private(set) var presentations = 0
    private(set) var prefetchHits = 0
    private(set) var index = 0
    private var lastResults: any Results = Snapshot.empty
    private var drawnID: Int64?
    private final class Counters: Sendable {
        let starts = Atomic<Int>(0)
        let obsolete = Atomic<Int>(0)
    }
    private let counters = Counters()
    var decodeStarts: Int { counters.starts.load(ordering: .relaxed) }
    var discardedDecodes: Int { counters.obsolete.load(ordering: .relaxed) }
    /// 适屏帧之外的读取次数：原图块的读取（每次读一行中的若干块）和适屏帧按更大的画布重新解码。
    var detailDecodes: Int { tiles.reads + fitRefreshes }
    private(set) var fitRefreshes = 0
    private var fitToken = CancellationFlag()
    private var fitDelay: Task<Void, Never>?
    private var fitTarget: Int?
    private var fitFailed = false
    /// 放大和放大镜要用的原图块，以及它们属于哪个文件。
    let tiles = DetailTiles()
    /// 上次请求原图块时画布的缩放和旋转。
    private var tileView: TileView?
    private var tilesFile: ScannedFile?
    var scaleText: String { scaleLabel }
    /// 控制都在窗口工具栏里，查看区只有画布能成为第一响应者，键盘导航按 Tab 不会把焦点带走。
    var buttonsSkipFocus: Bool { view.subviews.allSatisfy { $0 === canvas || !$0.acceptsFirstResponder } }

    /// 验证用：每次画面绘制后回报当前文件、所画位图和绘制耗时。
    var drawObserver: ((Int64?, DecodedImage, Double) -> Void)?

    func didDraw(_ image: DecodedImage, ms: Double) {
        drawObserver?(displayedID, image, ms)
        guard let displayedID, drawnID != displayedID else { return }
        drawnID = displayedID
        presentations += 1
    }

    private(set) var operationFile: ScannedFile?
    private(set) var current: ScannedFile? {
        didSet {
            if current != oldValue { operationFile = nil }
        }
    }
    private var ticket = CancellationFlag()
    /// 每张图一个解码任务，按文件 ID 保留：翻页后仍在预读范围内的任务继续，读完就能用。
    private struct Job {
        let flag: CancellationFlag
        let file: ScannedFile
        let viewport: CGSize
        let operation: Operation
    }
    private var jobs: [Int64: Job] = [:]
    /// 最近一次翻页的方向，预读先顾这个方向（原版 prefetchDirection）。
    private var heading: Direction = .next
    func suspendVerificationDecodes(_ value:Bool) {
        if browser.verification { queue.isSuspended = value }
    }

    var operations: Int { queue.operationCount }
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FolderLens.Viewer"
        // 3300 万像素 JPEG 读到适屏约 0.1 秒；三个线程可以跟上每 50 ms 一次的连续翻页。
        q.maxConcurrentOperationCount = 3
        q.qualityOfService = .userInitiated
        return q
    }()
    private struct Frame {
        let file: ScannedFile
        let image: DecodedImage
        let viewport: CGSize
        var bytes: Int { image.cgImage.bytesPerRow * image.cgImage.height }
    }
    // 适屏帧：预读范围内的（当前、翻页方向几张、反方向一张），加上预算内最近看过的。放大的帧由画布独占。
    private var frames: [Int64: Frame] = [:]
    /// 最近显示过的文件，新的在前（原版 RetainDisplayedFit 的历史顺序）。
    private var recent: [Int64] = []
    /// 最近一次计算的预读范围（当前张在前）。
    private(set) var prefetchIDs: [Int64] = []
    var cachedIDs: Set<Int64> { Set(frames.keys) }
    /// 当前帧以外的缓存字节数，不超过 frameBudget（预读范围本身按预算选定张数）。
    var cachedBytes: Int { frames.reduce(0) { $1.key == currentID ? $0 : $0 + $1.value.bytes } }
    var pendingDecodes: Int { jobs.count }

    init(host: MainWindowController) {
        self.host = host
        browser = host.browser
        super.init(nibName: nil, bundle: nil)
        canvas.owner = self
        tiles.onChange = { [weak self] in
            guard let self else { return }
            // 云端文件已被移除本地副本时与整图读取失败相同：不显示旧画面，提示未下载。
            if let error = tiles.error as? ImageDecodeError, error == .notDownloaded {
                clearImage(Self.failureMessage(error))
                return
            }
            canvas.needsDisplay = true
            updateScaleLabel()
        }
        reader.owner = self
    }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1240, height: 800))
        for child in [canvas, message, cloudButton] {
            child.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(child)
        }
        cloudButton.target = self
        cloudButton.action = #selector(readCloud)
        cloudButton.toolTip = "下载并查看当前这个文件"
        cloudButton.isHidden = true
        loadingBadge.translatesAutoresizingMaskIntoConstraints = false
        loadingBadge.wantsLayer = true
        loadingBadge.layer?.backgroundColor = NSColor(white: 35/255, alpha: 210/255).cgColor
        loadingBadge.layer?.cornerRadius = 4
        loadingBadge.isHidden = true
        loadingText.translatesAutoresizingMaskIntoConstraints = false
        loadingText.font = .systemFont(ofSize: 13)
        loadingText.textColor = .white
        loadingText.lineBreakMode = .byTruncatingTail
        loadingText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        loadingBadge.addSubview(loadingText)
        root.addSubview(loadingBadge)
        // 与查看器其他按钮一样不接收键盘焦点，翻页和缩放键始终由画面处理。
        cloudButton.refusesFirstResponder = true
        media.attach(to: canvas)
        media.willPlay = { [weak self] in self?.host?.fileActions.stopForPlayback() }
        media.restoreFocus = { [weak self] in
            guard let self else { return }
            view.window?.makeFirstResponder(canvas)
        }
        media.openExternal = { [weak self] file in self?.host?.fileActions.external([file]) }
        message.font = .systemFont(ofSize: 15)
        canvasTop = canvas.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)
        canvasBottom = canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            canvasTop, canvasBottom,
            message.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            cloudButton.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            cloudButton.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 14),
            loadingBadge.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            loadingBadge.topAnchor.constraint(equalTo: canvas.topAnchor, constant: 12),
            loadingBadge.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -24),
            loadingText.leadingAnchor.constraint(equalTo: loadingBadge.leadingAnchor, constant: 12),
            loadingText.trailingAnchor.constraint(equalTo: loadingBadge.trailingAnchor, constant: -12),
            loadingText.topAnchor.constraint(equalTo: loadingBadge.topAnchor, constant: 7),
            loadingText.bottomAnchor.constraint(equalTo: loadingBadge.bottomAnchor, constant: -7)
        ])
        otherIcon.imageScaling = .scaleProportionallyUpOrDown
        otherName.font = .systemFont(ofSize: 17, weight: .semibold)
        otherName.lineBreakMode = .byTruncatingMiddle
        otherDetail.font = .systemFont(ofSize: 13)
        otherDetail.lineBreakMode = .byTruncatingMiddle
        otherOpen.bezelStyle = .push
        otherOpen.target = self
        otherOpen.action = #selector(openOther)
        otherOpen.refusesFirstResponder = true
        otherKind.orientation = .vertical
        otherKind.alignment = .centerX
        otherKind.spacing = 10
        for child in [otherIcon, otherName, otherDetail, otherOpen] { otherKind.addArrangedSubview(child) }
        otherKind.setCustomSpacing(20, after: otherDetail)
        otherKind.isHidden = true
        otherKind.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(otherKind)
        NSLayoutConstraint.activate([
            otherIcon.widthAnchor.constraint(equalToConstant: 128),
            otherIcon.heightAnchor.constraint(equalToConstant: 128),
            otherKind.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            otherKind.centerYAnchor.constraint(equalTo: canvas.centerYAnchor),
            otherKind.widthAnchor.constraint(lessThanOrEqualTo: canvas.widthAnchor, constant: -80)
        ])
        otherName.textColor = .labelColor
        otherDetail.textColor = .secondaryLabelColor
        root.addSubview(reader)
        reader.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([reader.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor),
            reader.leadingAnchor.constraint(equalTo:root.leadingAnchor),reader.trailingAnchor.constraint(equalTo:root.trailingAnchor),
            reader.bottomAnchor.constraint(equalTo:root.bottomAnchor)])
        hud.attach(to:root)
        view = root
    }

    enum Command: Int {
        case close, previous, next, zoomOut, zoomIn, fit, actual, rotateLeft, rotateRight, fullScreen
        case fitWidth, fitHeight, lock, toggleFit
    }

    func perform(_ command: Command) {
        view.window?.makeFirstResponder(reading ? reader.text : canvas)
        switch command {
        case .close: closeViewer()
        case .previous: move(.previous)
        case .next: move(.next)
        case .zoomOut: canvas.stepZoom(1/1.2)
        case .zoomIn: canvas.stepZoom(1.2)
        case .fit: canvas.setZoom(nil)
        case .actual: canvas.setZoom(1)
        case .rotateLeft: canvas.rotate(-1)
        case .rotateRight: canvas.rotate(1)
        case .fullScreen: fullscreen()
        case .fitWidth: canvas.fit("width")
        case .fitHeight: canvas.fit("height")
        case .lock: canvas.toggleLock()
        case .toggleFit: canvas.toggleFit()
        }
        hud.refresh()
    }

    override func cancelOperation(_ sender: Any?) { closeViewer() }
    func fullscreen() { host?.toggleViewerFullScreen() }
    func closeViewer() { host?.exitViewer() }

    private(set) var isImmersive = false

    func immersive(_ full: Bool) {
        guard isImmersive != full else { return }
        isImmersive = full
        hud.activate(full)
        message.textColor = full ? .white : .labelColor
        // 全屏画布是黑底，音频控件和文件信息改用深色外观。
        for child in [media, otherKind] as [NSView] { child.appearance = full ? NSAppearance(named: .darkAqua) : nil }
        canvasTop.isActive = false
        canvasTop = canvas.topAnchor.constraint(equalTo: full ? view.topAnchor : view.safeAreaLayoutGuide.topAnchor)
        canvasTop.isActive = true
        canvas.needsDisplay = true
    }

    @objc func openOther() { host?.fileActions.openIndex(index) }

    private func showOther(_ file: ScannedFile) {
        message.isHidden = true
        loadingImage = false
        operationFile = file
        otherIcon.image = GridItem.icon(for: file)
        otherName.stringValue = file.name
        let folder = (file.relativePath as NSString).deletingLastPathComponent
        var parts = [String]()
        if !file.url.pathExtension.isEmpty { parts.append(file.url.pathExtension.uppercased()) }
        if let size = file.byteSize { parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
        parts.append(folder.isEmpty ? "根目录" : folder)
        otherDetail.stringValue = parts.joined(separator: " · ")
        otherKind.isHidden = false
    }

    /// 文本在阅读器中显示，其余类型在画布上显示。翻到另一类文件时切换，并让窗口换上对应的工具栏。
    private func setReading(_ value: Bool) {
        guard reading != value else { return }
        reading = value
        if value {
            sliding = false
            scheduleSlide()
            canvas.reset()
            resetTiles()
            displayedID = nil
            drawnID = nil
            scaleLabel = ""
        } else {
            reader.stop()
        }
        host?.viewerModeChanged()
    }

    /// Home、End 到当前结果的首尾（原版 First、Last）。
    func jump(last: Bool) {
        let count = browser.results.count
        guard count > 0 else { return }
        show(last ? count - 1 : 0)
    }

    func stopPlayback() {
        autoplayID = nil
        media.stopPlayback()
    }

    func stop() {
        cancelDirectoryMove()
        sliding = false
        loadingImage = false
        resetExtras()
        hud.activate(false)
        reader.stop()
        reading = false
        autoplayID = nil
        media.reset()
        shownKind = nil
        otherKind.isHidden = true
        ticket.abandon()
        resetTiles()
        dropJobs(keeping: [])
        queue.cancelAllOperations()
        frames.removeAll()
        recent.removeAll()
        prefetchIDs = []
        currentID = nil
        lastResults = Snapshot.empty
        index = 0
        drawnID = nil
        scaleLabel = ""
        message.isHidden = true
        titleText = ""
        current = nil
        displayedID = nil
        canvas.reset()
    }

    /// 切根后即使 SQLite 行号相同也不能使用旧帧。保留画布，直到 show 装入新图。
    func displayDirectory(_ media: PreparedMedia, since:UInt64, direction:Direction) {
        ticket.abandon()
        cancelFitRefresh()
        resetTiles()
        dropJobs(keeping:[])
        queue.cancelAllOperations()
        frames.removeAll()
        recent.removeAll()
        prefetchIDs = []
        currentID = nil
        displayedID = nil
        drawnID = nil
        current = nil
        lastResults = Snapshot.empty
        heading = direction
        browser.acceptMedia(media,since:since)
        show(media.index)
        hud.flash("目录：" + media.publication.catalog.root.lastPathComponent)
    }

    /// 普通浏览的全屏媒体按图片和视频顺序前后切换，其他场景沿用原序列。
    func move(_ direction: Direction, among category: FolderLensCore.Category = .all) {
        guard let currentID else { return }
        let results = browser.results
        guard results.count > 0 else { return }
        if directoryRequest?.direction != direction { cancelDirectoryMove() }
        let media = fullScreenMedia && (category == .all || category == .media)
        let category: FolderLensCore.Category = media ? .media : category
        if results.id(at: index) == currentID {
            if let i = results.adjacent(to: index, direction: direction, category: category) { show(i) }
            else if media { moveToDirectory(direction) }
            return
        }
        // 消失后从原顺序寻找两侧最近仍在的图片，避免删除整个尾段时越界。
        for step in [direction, direction == .previous ? .next : .previous] {
            var cursor = index
            while let i = lastResults.adjacent(to: cursor, direction: step, category: category) {
                if let id = lastResults.id(at: i), let target = results.index(of: id) {
                    show(target)
                    return
                }
                cursor = i
            }
        }
        let pivot = min(index, results.count-1)
        if let target = results.adjacent(to: pivot-1, direction: .next, category: category)
            ?? results.adjacent(to: pivot+1, direction: .previous, category: category) { show(target) }
    }

    func reconcile() {
        guard let currentID else { return }
        if case .failed = browser.scanState { unavailable(); return }
        guard let i = browser.results.index(of: currentID) else {
            unavailable()
            return
        }
        index = i
        lastResults = browser.results
        if !browser.isScanning {
            show(i, refreshing: true)
        }
    }

    private func unavailable() {
        sliding = false
        loadingImage = false
        resetExtras()
        host?.fileActions.dismiss()
        if !reading { view.window?.makeFirstResponder(canvas) }
        reader.stop()
        media.reset()
        shownKind = nil
        otherKind.isHidden = true
        ticket.abandon()
        dropJobs(keeping: [])
        queue.cancelAllOperations()
        frames.removeAll()
        recent.removeAll()
        prefetchIDs = []
        canvas.reset()
        resetTiles()
        current = nil
        displayedID = nil
        message.stringValue = browser.hasSummary ? "文件已删除、改名或移出当前结果" : "无法读取当前文件"
        message.isHidden = false
        scaleLabel = ""
    }

    func seedOpeningFrames(_ ready:[Int64:(ScannedFile,DecodedImage)]) {
        for (key,pair) in ready { frames[key] = Frame(file:pair.0,image:pair.1,viewport:fitViewport) }
    }

    func show(_ i: Int, refreshing: Bool = false, autoplay: Bool = false) {
        let results = browser.results
        guard let id = results.id(at: i) else { return }
        let kind = results.kind(at: i)
        if !refreshing {
            cancelDirectoryMove()
            cancelFitRefresh()
            resetExtras()
            operationFile = nil
            otherKind.isHidden = true
            media.reset()
            autoplayID = autoplay ? id : nil
            setReading(kind.map(FolderLensCore.Category.text.includes) ?? false)
            if !reading { view.window?.makeFirstResponder(canvas) }
        }
        ticket.abandon()
        let token = CancellationFlag()
        ticket = token
        let changed = currentID != id
        // 原版按新旧位置定预读方向：往后翻先读后面，往前翻先读前面。
        if changed, currentID != nil { heading = i < index ? .previous : .next }
        currentID = id
        // 预取命中可在后台读页前同步呈现，工具栏须跟随这一帧更新。
        if !reading { shownKind = kind }
        if changed { host?.fileActions.selectionChanged() }
        index = i
        lastResults = results
        // 原版翻到哪一项，列表就选中哪一项，返回列表时停在最后查看的文件。
        if changed { host?.viewerFollowed(i) }
        if changed && isImmersive { hud.followed(i) }
        if !refreshing {
            if let hit = frames[id], hit.viewport == fitViewport {
                current = hit.file
                titleText = hit.file.name
                prefetchHits += 1
                present(hit.image, id: id, reset: true)
            } else {
                current = nil
                titleText = ""
                // 原版 PreparePreview：翻到图片时上一帧留在画面上直到新图读好，其他类型不沿用。
                clearImage("正在读取…", loading:true, hold: !reading && kind?.hasImageThumbnail == true)
            }
        }
        if reading {
            dropJobs(keeping: [])
            if !refreshing { reader.stop() }
            browser.read([id]) { [weak self] rows in
                guard let self, !token.abandoned else { return }
                guard let file = rows[id], let root = browser.root else { unavailable(); return }
                if refreshing && current == file { return }
                current = file
                titleText = file.name
                if isImmersive { hud.updateTitle() }
                reader.stop()
                if file.placeholder { cloudPending(file); return }
                message.isHidden = true
                var resume: ReaderPane.Resume?
                if let pending = pendingReading {
                    pendingReading = nil
                    if let catalog = browser.catalog, pending.catalog == ObjectIdentifier(catalog),
                       pending.id == id, pending.mark.file.matches(file) { resume = pending.mark.resume }
                }
                reader.show(file,root:root,resume:resume)
                operationFile = file
                loadingImage = false
            }
            return
        }
        // 预读翻页方向上的几张和反方向一张（ViewerPrefetch 说明取法）。张数按画布大小一帧的字节数和预算换算。
        let size = fitViewport
        let ahead = ViewerPrefetch.neighbors(in: results, from: i, direction: heading,
            count: ViewerPrefetch.lookahead(frameBytes: Int(size.width * size.height * 4), budget: Self.frameBudget))
        let behind = ViewerPrefetch.neighbors(in: results, from: i, direction: heading == .next ? .previous : .next, count: 1)
        let ids = [id] + (ahead + behind).compactMap { results.id(at: $0) }
        var priorities = [Int64: Operation.QueuePriority]()
        for (rank, key) in ids.enumerated() where priorities[key] == nil {
            priorities[key] = rank == 0 ? .veryHigh : rank == 1 ? .high : rank > ahead.count ? .low : .normal
        }
        prefetchIDs = ids
        trimFrames()
        dropJobs(keeping: Set(ids))
        // 已在读取的立即按新位置排先后，翻到的那张不必等读页。
        for (key, job) in jobs { job.operation.queuePriority = priorities[key] ?? .normal }
        browser.read(ids) { [weak self] rows in
            guard let self, !token.abandoned else { return }
            guard let file = rows[id] else { unavailable(); return }
            shownKind = file.kind
            if !isImage { sliding = false; scheduleSlide() }
            if current != file {
                media.reset()
                clearImage("正在读取…", loading:true, hold: file.kind.hasImageThumbnail && !file.placeholder)
                frames[id] = nil
            }
            titleText = file.name
            current = file
            updateLoadingBadge()
            if isImmersive { hud.updateTitle() }
            if file.placeholder { cloudPending(file) }
            else if file.kind == .video || file.kind == .audio {
                message.isHidden = true
                if media.file != file {
                    media.show(file, autoplay: autoplayID == id)
                    operationFile = file
                    loadingImage = false
                    autoplayID = nil
                }
            } else if !file.kind.hasImageThumbnail { showOther(file) }
            let viewport = fitViewport
            for key in ids {
                guard let row = rows[key], row.kind.hasImageThumbnail, !row.placeholder else { continue }
                if key == id && displayedID == id { continue }
                if let hit = frames[key], hit.file == row, hit.viewport == viewport {
                    if key == id && displayedID == nil {
                        prefetchHits += 1
                        present(hit.image, id: key)
                    }
                    continue
                }
                frames[key] = nil
                let priority = priorities[key] ?? .normal
                // 已在读取同一文件同一尺寸：保留这个任务，只调整先后；读完由它呈现。
                if let job = jobs[key], job.file == row, job.viewport == viewport {
                    job.operation.queuePriority = priority
                    continue
                }
                startJob(row, key: key, viewport: viewport, priority: priority)
            }
        }
    }

    /// 当前帧以外的缓存上限（原版 PreparedPrefetchLimit，16 GB 内存时为 128 MiB）。
    static let frameBudget = ViewerPrefetch.budget(physicalMemory: ProcessInfo.processInfo.physicalMemory)

    /// 去掉尺寸已不合画布的帧，预读范围外的只按最近看过的先后留在预算内。
    private func trimFrames() {
        let viewport = fitViewport
        let usable = frames.filter { $0.value.viewport == viewport }
        let keep = ViewerPrefetch.retained(wanted: prefetchIDs, current: currentID, recent: recent,
                                           bytes: usable.mapValues(\.bytes), budget: Self.frameBudget)
        frames = usable.filter { keep.contains($0.key) }
        recent.removeAll { frames[$0] == nil && $0 != currentID }
    }

    /// 原版 OnPrefetchMemoryPressure：内存紧张时停止预读、丢掉缓存的适屏帧，画面上这一张和它的读取不动；下次翻页照常预读。
    func releaseCache() {
        tiles.release()
        let keep = currentID.map { Set([$0]) } ?? []
        dropJobs(keeping: keep)
        frames = frames.filter { keep.contains($0.key) }
        recent.removeAll { !keep.contains($0) }
        prefetchIDs = Array(keep)
    }

    private func dropJobs(keeping wanted: Set<Int64>) {
        for (key, job) in jobs where !wanted.contains(key) {
            job.flag.abandon()
            job.operation.cancel()
            jobs[key] = nil
        }
    }

    private func startJob(_ row: ScannedFile, key: Int64, viewport: CGSize, priority: Operation.QueuePriority) {
        jobs[key]?.flag.abandon()
        let flag = CancellationFlag()
        let operation = decode(row, viewport: viewport, zoom: nil, token: flag, priority: priority,
                               counted: key == currentID) { [weak self] result in
            guard let self else { return }
            if jobs[key]?.flag === flag { jobs[key] = nil }
            // 读完时已翻到这张：接着呈现，不再等这一页自己的读取。
            let now = key == currentID && displayedID == nil && !reading
            switch result {
            case .success(let image):
                frames[key] = Frame(file: row, image: image, viewport: viewport)
                trimFrames()
                guard now else { break }
                if current != row {
                    current = row
                    titleText = row.name
                    if isImmersive { hud.updateTitle() }
                }
                present(image, id: key)
            case .failure(let error):
                guard now, current == nil || current == row else { break }
                if (error as? ImageDecodeError) == .multipage {
                    clearImage("")
                    shownKind = .other
                    showOther(row)
                } else { clearImage(Self.failureMessage(error)) }
            }
        }
        jobs[key] = Job(flag: flag, file: row, viewport: viewport, operation: operation)
    }

    /// 每张图只按画布的完整适屏尺寸读一次：命中预读就是最终清晰度，不再补读。
    private var fitViewport: CGSize {
        CGSize(width: max(1, canvas.bounds.width * canvas.backing), height: max(1, canvas.bounds.height * canvas.backing))
    }

    static func failureMessage(_ error: Error) -> String {
        (error as? ImageDecodeError) == .notDownloaded ? "云端文件未下载" : "无法读取或解码此图片"
    }

    /// loading 时不在画面中央写字，改由顶部的“正在打开”提示表示；hold 时上一帧留在画面上。
    private func clearImage(_ text: String, loading: Bool = false, hold: Bool = false) {
        operationFile = nil
        loadingImage = loading
        if !loading { sliding = false }
        resetExtras()
        resetTiles()
        displayedID = nil
        canvas.reset(holding: hold)
        scaleLabel = ""
        // 读取中顶部标题照常显示位置和文件名，不留空白。
        if isImmersive { hud.updateTitle() }
        otherKind.isHidden = true
        message.stringValue = text
        message.isHidden = loading
        cloudButton.isHidden = true
        updateLoadingBadge()
    }

    private func updateLoadingBadge() {
        loadingBadge.isHidden = !loadingImage
        guard loadingImage else { return }
        // 读页前文件名可能还不知道；在途的预读任务已经带着它。
        let name = current?.name ?? currentID.flatMap { jobs[$0]?.file.name }
        let text = name.map { "正在打开 " + $0 } ?? "正在打开…"
        if loadingText.stringValue != text { loadingText.stringValue = text }
    }

    // MARK: 在线文件

    /// 原版查看云端未下载的文件时先征得同意：显示原因和“读取此在线文件…”，确认后只下载这一个文件。
    private func cloudPending(_ file: ScannedFile) {
        let busy = cloud.reading == file.url
        if !busy { cloud.cancel() }
        clearImage(busy ? "正在读取在线文件…" : "云端文件未下载")
        cloudButton.isHidden = busy
    }

    @objc func readCloud() {
        guard let file = current, file.placeholder, cloud.reading == nil else { return }
        cloud.read(file, in: view.window, started: { [weak self] in
            guard let self else { return }
            message.stringValue = "正在读取在线文件…"
            cloudButton.isHidden = true
        }, done: { [weak self] result in
            guard let self, current?.url == file.url else { return }
            switch result {
            case .success(true):
                // 核对完成后列表更新为已下载，查看器随之重新显示。
                message.stringValue = "正在更新…"
                host?.browser.filesChanged([file])
            case .success(false):
                message.stringValue = "文件仍未下载完成，请稍后重试。"
                cloudButton.isHidden = false
            case .failure(let error):
                message.stringValue = "无法读取在线文件：" + error.localizedDescription
                cloudButton.isHidden = false
            }
        })
    }

    @discardableResult
    private func decode(_ file: ScannedFile, viewport: CGSize, zoom: CGFloat?, token: CancellationFlag,
                        priority: Operation.QueuePriority, counted: Bool,
                        done: @escaping @MainActor @Sendable (Result<DecodedImage, Error>) -> Void) -> Operation {
        let job = BlockOperation { [counters] in
            guard !token.abandoned else { return }
            if counted { counters.starts.wrappingAdd(1, ordering: .relaxed) }
            let result = autoreleasepool { Result { try ImageDecoding.viewer(url: file.url, viewport: viewport, zoom: zoom) } }
            Task { @MainActor in
                guard !token.abandoned else {
                    if counted { counters.obsolete.wrappingAdd(1, ordering: .relaxed) }
                    return
                }
                done(result)
            }
        }
        job.queuePriority = priority
        queue.addOperation(job)
        return job
    }

    private func present(_ image: DecodedImage, id: Int64, reset: Bool = false) {
        cancelFitRefresh()
        if reset { canvas.reset() }
        displayedID = id
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        loadingImage = false
        message.isHidden = true
        // 只有单帧的普通图片按块读取原图细节；RAW 的相机预览、动图不读。
        // 同一文件只是适屏帧重新解码（例如窗口大小变了）时，已读的块照常可用；文件变了（大小、时间不同）时重读。
        let source = image.origin == .standard && image.frameCount == 1 ? current : nil
        if source != tilesFile || tiles.width != image.sourcePixelWidth || tiles.height != image.sourcePixelHeight {
            tiles.reset(source?.url, width: image.sourcePixelWidth, height: image.sourcePixelHeight)
            tilesFile = source
            fitFailed = false
        }
        canvas.display(image)
        operationFile = current
        if isImmersive { hud.refreshInfo() }
        if let current, image.frameCount > 1 {
            animation.start(current.url,count:image.frameCount,edge:2048) { [weak self] in
                self?.canvas.display($0)
            }
        }
        hud.updateRaw()
        requestDetail()
        scheduleSlide()
    }

    /// 缩放、旋转、长按或放大镜变化后：更新比例标签，按画面需要读取原图块。
    func requestDetail() {
        guard current != nil, let image = canvas.image else { return }
        if image.frameCount > 1 { animation.enlarged = canvas.zoom != nil }
        updateTiles()
        ensureFitResolution()
        updateScaleLabel()
    }

    private func resetTiles() {
        cancelFitRefresh()
        tiles.reset(nil)
        tilesFile = nil
        fitFailed = false
    }

    private func cancelFitRefresh() {
        fitToken.abandon()
        fitDelay?.cancel()
        fitTarget = nil
    }

    /// 原版 EnsureFitResolution：适屏时画布比适屏帧需要的更大（窗口变大、进入全屏），按新尺寸重新解码适屏帧；
    /// 只往更清晰的方向换，原图本身更小时不换。拖动改变窗口大小时等停下 90 毫秒再读。
    private func ensureFitResolution() {
        guard let file = current, let image = canvas.image, image.origin == .standard, image.frameCount == 1,
              canvas.zoom == nil, !canvas.holding else { cancelFitRefresh(); return }
        let target = ImageDecoding.viewerTarget(width: image.sourcePixelWidth, height: image.sourcePixelHeight,
                                                viewport: canvas.viewport, zoom: nil)
        guard target > max(image.width, image.height) + 1 else { cancelFitRefresh(); return }
        if fitTarget == target { return }
        cancelFitRefresh()
        let token = CancellationFlag(), viewport = canvas.viewport
        fitToken = token
        fitTarget = target
        fitDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard let self, !token.abandoned else { return }
            fitRefreshes += 1
            decode(file, viewport: viewport, zoom: nil, token: token, priority: .veryHigh, counted: true) { [weak self] result in
                guard let self else { return }
                fitTarget = nil
                switch result {
                case .success(let image): canvas.display(image)
                case .failure(let error):
                    if error as? ImageDecodeError == .notDownloaded { clearImage(Self.failureMessage(error)); return }
                    fitFailed = true
                    updateScaleLabel()
                }
            }
        }
    }

    /// 画面移动后：只按需要读取原图块（原版 LoadVisibleTiles）。
    func updateTiles() {
        guard let image = canvas.image, image.origin == .standard, image.frameCount == 1, tiles.url != nil else { return }
        // 原版 RunViewerAction 和滚轮缩放先 ResetViewerGesture()：缩放或旋转后丢掉长按和放大镜读的块；平移不丢。
        if !canvas.holding {
            let view = TileView(zoom: canvas.zoom, turns: canvas.turns)
            if let last = tileView, last != view { tiles.dropHold() }
            tileView = view
        }
        tiles.request(canvas.neededTiles())
    }

    private func updateScaleLabel() {
        guard let image = canvas.image else { return }
        var label = (canvas.zoom == nil ? "适屏  " : "") + String(format: "%.0f%%", canvas.scale * 100)
        if image.origin != .standard {
            label += "  " + image.badge
        } else {
            switch tiles.state {
            case .loading: label += "（正在读取原图）"
            case .tooLarge: label += "（适屏预览）"
            case .failed: label += "（细节读取失败）"
            case .idle, .ready: if fitFailed { label += "（细节读取失败）" }
            }
        }
        guard label != scaleLabel else { return }
        scaleLabel = label
        if isImmersive { hud.updateTitle() }
    }
}
