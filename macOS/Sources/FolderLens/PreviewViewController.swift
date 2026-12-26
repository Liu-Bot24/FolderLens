import AppKit
import FolderLensCore
import UniformTypeIdentifiers

/// Right-hand preview of the selected file. Each selection gets a new generation;
/// a decode that finishes for an older generation is discarded.
@MainActor
final class PreviewViewController: NSViewController {
    struct Shown: Equatable {
        let path: String
        let generation: UInt64
        let pixelWidth: Int
        let pixelHeight: Int
    }

    let animation = AnimationPlayer()
    private var wasAnimated = false
    private(set) var origin: DecodedImage.Origin?
    let reader = ReaderPane(frame:.zero,inspector:true)
    var rootDirectory: () -> URL? = { nil }
    var counter: () -> String = { "" }
    let imageView = PreviewImageView()
    let media = MediaPane()
    var autoplayID: Int64?
    func stopPlayback() {
        autoplayID = nil
        media.stopPlayback()
    }
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")
    /// 原版预览标题和路径可点按复制：标题复制文件名，路径复制完整路径，下方提示两秒。
    private lazy var copyLocation = NSClickGestureRecognizer(target:self,action:#selector(copyLabel(_:)))
    let copyNotice = NSTextField(labelWithString: "")
    private var copyRevision = 0
    var pasteboard: () -> NSPasteboard = { .general }
    /// 原版“读取此在线文件…”：只对云端未下载的文件显示。
    let cloud = CloudReader()
    let cloudButton = NSButton(title: "读取此在线文件…", target: nil, action: nil)
    let cloudStatus = NSTextField(wrappingLabelWithString: "")
    /// 下载完成后通知宿主核对该文件，让列表和详情同步更新。
    var cloudFinished: ((ScannedFile) -> Void)?
    let actions = InspectorControls()
    var previousButton: NSButton { actions.previous }
    var nextButton: NSButton { actions.next }
    var rotateButton: NSButton { actions.rotate }
    var windowButton: NSButton { actions.windowed }
    var fullButton: NSButton { actions.full }
    let divider = InspectorDivider()
    let infoHeader = NSButton()
    private let caption = NSStackView()
    private var displayHeight: NSLayoutConstraint!
    private var infoHeight: NSLayoutConstraint!
    private var dragOrigin: CGFloat?
    private(set) var preferredInfoHeight: CGFloat?
    private(set) var collapsed = false
    var saveInfo: ((CGFloat?,Bool) -> Void)?
    private var sharpen: Task<Void,Never>?
    private var lastDecodeEdge = 0
    var onNavigate: ((Direction) -> Void)?
    /// 当前文件前后是否还有文件，由宿主按列表计算。
    var neighbors: () -> (previous: Bool, next: Bool) = { (false, false) }
    private let infoGrid = NSGridView()
    private let emptyView = NSStackView()
    private var details: NSStackView!
    private final class TopClip: NSClipView {
        override var isFlipped: Bool { true }
    }
    private let infoScroll = NSScrollView()
    var infoOffset: CGFloat { details.convert(details.bounds, to: infoScroll.contentView).minY - infoScroll.contentView.bounds.minY }
    var operations: Int { decodeQueue.operationCount }
    private let decodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "FolderLens.Preview"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        return queue
    }()

    private(set) var selectionGeneration: UInt64 = 0
    /// What the image view currently displays, for verification.
    private(set) var shown: Shown?
    /// True while the latest selection's preview is still being prepared.
    private(set) var isLoading = false
    private var currentRequest: CancellationFlag?
    /// 放大和放大镜要用的原图块（原版预览区与查看器共用同一套按块读取）。
    let tiles = DetailTiles()
    /// 上次请求原图块时预览区的缩放和旋转。
    private var tileView: TileView?

    override func loadView() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.isSelectable = false
        nameLabel.toolTip = "点击复制文件名"
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        copyNotice.font = .systemFont(ofSize: 11)
        copyNotice.textColor = .controlAccentColor
        copyNotice.isHidden = true
        nameLabel.addGestureRecognizer(NSClickGestureRecognizer(target:self,action:#selector(copyLabel(_:))))
        kindLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        kindLabel.textColor = .secondaryLabelColor
        kindLabel.lineBreakMode = .byTruncatingTail
        kindLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        infoHeader.title = "  信息"
        infoHeader.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        infoHeader.isBordered = false
        infoHeader.alignment = .left
        infoHeader.imagePosition = .imageLeading
        infoHeader.target = self
        infoHeader.action = #selector(toggleInfo)
        infoHeader.setAccessibilityLabel("信息")
        infoHeader.translatesAutoresizingMaskIntoConstraints = false
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.setAccessibilityLabel("调整预览高度")
        divider.toolTip = "拖动调整预览高度，双击恢复自动高度"
        divider.resize = { [weak self] delta,final in self?.resizePreview(delta,final:final) }
        actions.owner = self
        infoGrid.rowSpacing = 6
        infoGrid.columnSpacing = 12
        infoGrid.setContentHuggingPriority(.defaultHigh, for: .vertical)

        cloudButton.controlSize = .small
        cloudButton.target = self
        cloudButton.action = #selector(readCloud)
        cloudButton.toolTip = "下载并预览当前选中的这个文件"
        cloudButton.isHidden = true
        cloudStatus.font = .systemFont(ofSize: 11)
        cloudStatus.textColor = .secondaryLabelColor
        cloudStatus.isSelectable = false
        cloudStatus.isHidden = true
        caption.orientation = .vertical
        caption.alignment = .leading
        caption.spacing = 3
        caption.setHuggingPriority(.required,for:.vertical)
        caption.translatesAutoresizingMaskIntoConstraints = false
        for child in [animation.bar,nameLabel,kindLabel,copyNotice,cloudButton,cloudStatus] as [NSView] {
            caption.addArrangedSubview(child)
        }
        nameLabel.setContentHuggingPriority(.required,for:.vertical)
        kindLabel.setContentHuggingPriority(.required,for:.vertical)
        details = NSStackView(views:[infoGrid])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8
        details.translatesAutoresizingMaskIntoConstraints = false

        let emptyIcon = NSImageView(image: NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 36, weight: .light))!)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        let emptyLabel = NSTextField(labelWithString: "未选择文件")
        emptyLabel.textColor = .secondaryLabelColor
        emptyView.setViews([emptyIcon, emptyLabel], in: .center)
        emptyView.orientation = .vertical
        emptyView.spacing = 10
        emptyView.translatesAutoresizingMaskIntoConstraints = false

        let root = NSView()
        root.addSubview(imageView)
        reader.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(reader)
        reader.onStep = { [weak self] direction in self?.onNavigate?(direction) }
        reader.onPresentation = { [weak self] in
            guard let self, let file = selectedFile, Category.text.includes(file.kind), !reader.isHidden else { return }
            isLoading = false
            if reader.page == nil || reader.page?.text.isEmpty == true {
                kindLabel.stringValue = reader.page == nil ? reader.status.stringValue : "空文件"
            } else { kindLabel.stringValue = Self.kindDescription(file) }
            updateActions()
        }
        imageView.onScale = { [weak self] in self?.actions.updateZoom() }
        imageView.onResize = { [weak self] in self?.ensureResolution() }
        NSLayoutConstraint.activate([reader.topAnchor.constraint(equalTo:imageView.topAnchor,constant:4),
            reader.leadingAnchor.constraint(equalTo:imageView.leadingAnchor,constant:4),
            reader.trailingAnchor.constraint(equalTo:imageView.trailingAnchor,constant:-4),
            reader.bottomAnchor.constraint(equalTo:imageView.bottomAnchor,constant:-4)])
        media.inspector = true
        media.attach(to: imageView)
        imageView.tiles = tiles
        tiles.onChange = { [weak self] in self?.imageView.needsDisplay = true }
        imageView.onDetail = { [weak self] in
            guard let self else { return }
            // 原版缩放、旋转先 ResetViewerGesture()：丢掉放大镜读的块；平移不丢。
            if imageView.lens == nil {
                let view = TileView(zoom: imageView.zoom, turns: imageView.quarter)
                if let last = tileView, last != view { tiles.dropHold() }
                tileView = view
            }
            tiles.request(imageView.neededTiles())
        }
        imageView.onEnlarged = { [weak self] in self?.animation.enlarged = $0 }
        media.onInfo = { [weak self] file, info in
            guard let self, selectedFile == file else { return }
            isLoading = false
            display(file, pixelSize:nil,media:info)
            updateLayoutHeight()
        }
        infoScroll.translatesAutoresizingMaskIntoConstraints = false
        infoScroll.contentView = TopClip()
        infoScroll.drawsBackground = false
        infoScroll.hasVerticalScroller = true
        infoScroll.autohidesScrollers = true
        infoScroll.documentView = details
        root.addSubview(infoScroll)
        root.addSubview(actions)
        root.addSubview(emptyView)
        root.addSubview(caption)
        root.addSubview(divider)
        root.addSubview(infoHeader)
        let margin:CGFloat = 14
        displayHeight = imageView.heightAnchor.constraint(equalToConstant:320)
        displayHeight.priority = .init(730)
        infoHeight = infoScroll.heightAnchor.constraint(equalToConstant:150)
        infoHeight.priority = .init(750)
        let minimum = imageView.heightAnchor.constraint(greaterThanOrEqualToConstant:120)
        minimum.priority = .init(900)
        NSLayoutConstraint.activate([
            actions.topAnchor.constraint(equalTo:root.safeAreaLayoutGuide.topAnchor,constant:6),
            actions.heightAnchor.constraint(equalToConstant:32),
            actions.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:9),
            actions.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-9),
            imageView.topAnchor.constraint(equalTo:actions.bottomAnchor,constant:3),
            imageView.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:margin-4),
            imageView.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:4-margin),
            displayHeight,minimum,
            caption.topAnchor.constraint(equalTo:imageView.bottomAnchor,constant:8),
            caption.leadingAnchor.constraint(equalTo:root.leadingAnchor,constant:margin),
            caption.trailingAnchor.constraint(equalTo:root.trailingAnchor,constant:-margin),
            nameLabel.widthAnchor.constraint(equalTo:caption.widthAnchor),
            kindLabel.widthAnchor.constraint(lessThanOrEqualTo:caption.widthAnchor),
            cloudStatus.widthAnchor.constraint(lessThanOrEqualTo:caption.widthAnchor),
            divider.topAnchor.constraint(equalTo:caption.bottomAnchor,constant:4),
            divider.heightAnchor.constraint(equalToConstant:18),
            divider.leadingAnchor.constraint(equalTo:caption.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo:caption.trailingAnchor),
            infoHeader.topAnchor.constraint(equalTo:divider.bottomAnchor),
            infoHeader.heightAnchor.constraint(equalToConstant:23),
            infoHeader.leadingAnchor.constraint(equalTo:caption.leadingAnchor),
            infoHeader.trailingAnchor.constraint(lessThanOrEqualTo:caption.trailingAnchor),
            infoScroll.topAnchor.constraint(equalTo:infoHeader.bottomAnchor,constant:8),
            infoScroll.leadingAnchor.constraint(equalTo:caption.leadingAnchor),
            infoScroll.trailingAnchor.constraint(equalTo:caption.trailingAnchor),
            infoScroll.bottomAnchor.constraint(equalTo:root.bottomAnchor,constant:-10),
            infoScroll.heightAnchor.constraint(greaterThanOrEqualToConstant:0),
            details.topAnchor.constraint(equalTo:infoScroll.contentView.topAnchor),
            details.leadingAnchor.constraint(equalTo:infoScroll.contentView.leadingAnchor),
            details.widthAnchor.constraint(equalTo:infoScroll.contentView.widthAnchor),
            infoGrid.widthAnchor.constraint(equalTo:details.widthAnchor),
            emptyView.centerXAnchor.constraint(equalTo:root.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo:root.safeAreaLayoutGuide.centerYAnchor)
        ])
        view = root
        show(nil)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateLayoutHeight()
    }

    func restoreInfo(height:Double?,collapsed:Bool) {
        preferredInfoHeight = height.flatMap { $0.isFinite && $0 >= 24 ? CGFloat($0) : nil }
        self.collapsed = collapsed
        if isViewLoaded { updateInfo() }
    }

    private func updateLayoutHeight() {
        guard selectedFile != nil, displayHeight != nil else { return }
        let available = view.bounds.height-view.safeAreaInsets.top-view.safeAreaInsets.bottom
        let width = max(1,view.bounds.width-28)
        let maximum = max(120,available-292)
        var target = maximum
        if let art = media.info?.cover {
            target = min(maximum,width*CGFloat(art.height)/CGFloat(art.width)+8)
        } else if imageView.interactive {
            let size = imageView.source
            target = min(maximum,width*size.height/size.width+8)
        } else if reader.isHidden {
            target = min(width+8,maximum)
        }
        let h = round(max(140,target))
        let manual = collapsed || preferredInfoHeight != nil
        if displayHeight.constant != h { displayHeight.constant = h }
        if displayHeight.isActive == manual { displayHeight.isActive = !manual }
        let info = collapsed ? CGFloat(0) : preferredInfoHeight ?? 150
        if infoHeight.constant != info { infoHeight.constant = info }
        if infoHeight.isActive != manual { infoHeight.isActive = manual }
    }

    private func updateInfo() {
        let empty = selectedFile == nil
        infoScroll.isHidden = empty || collapsed
        caption.isHidden = empty
        divider.isHidden = empty
        infoHeader.isHidden = empty
        infoHeader.image = NSImage(systemSymbolName:collapsed ? "chevron.right" : "chevron.down",accessibilityDescription:nil)?
            .withSymbolConfiguration(.init(pointSize:10,weight:.medium))
        infoHeader.toolTip = collapsed ? "展开信息" : "收起信息"
        updateLayoutHeight()
    }

    @objc private func toggleInfo() {
        collapsed.toggle()
        updateInfo()
        saveInfo?(preferredInfoHeight,collapsed)
    }

    private func resizePreview(_ delta:CGFloat?,final:Bool) {
        guard selectedFile != nil else { return }
        if let delta {
            if delta == 0 && dragOrigin == nil { return }
            if dragOrigin == nil { dragOrigin = infoScroll.frame.height }
            let space = infoScroll.frame.height + imageView.frame.height
            let height = max(0,min((dragOrigin ?? 0)-delta,space-120))
            collapsed = height < 20
            if !collapsed { preferredInfoHeight = max(24,height.rounded()) }
        } else {
            preferredInfoHeight = nil
            collapsed = false
        }
        updateInfo()
        view.layoutSubtreeIfNeeded()
        if final {
            dragOrigin = nil
            saveInfo?(preferredInfoHeight,collapsed)
        }
    }

    // 元数据从文件基本信息逐步补齐。复用标签和布局约束，行数只增长到
    // 单个文件的最大字段数，收起多余行时也清除文本、选区和提示。
    private var infoLabels: [(key:NSTextField,value:NSTextField)] = []
    var infoRowIDs: [ObjectIdentifier] { infoLabels.map { ObjectIdentifier($0.value) } }
    var visibleInfoKeys: [String] {
        infoLabels.indices.compactMap { infoGrid.row(at:$0).isHidden ? nil : infoLabels[$0].key.stringValue }
    }

    private func setInfo(_ rows: [(String, String)]) {
        while infoLabels.count < rows.count {
            let key = NSTextField(labelWithString:"")
            key.textColor = .secondaryLabelColor
            key.alignment = .right
            let value = NSTextField(labelWithString:"")
            value.isSelectable = true
            value.lineBreakMode = .byTruncatingMiddle
            value.setContentCompressionResistancePriority(.defaultLow,for:.horizontal)
            infoGrid.addRow(with:[key,value])
            infoLabels.append((key,value))
            if infoLabels.count == 1 {
                infoGrid.column(at:0).xPlacement = .trailing
                infoGrid.column(at:0).width = 56
                infoGrid.column(at:1).xPlacement = .leading
                infoGrid.rowAlignment = .firstBaseline
            }
        }
        for (i,labels) in infoLabels.enumerated() {
            let hide = i >= rows.count
            let (key,value) = hide ? ("","") : rows[i]
            if labels.key.stringValue != key { labels.key.stringValue = key }
            if labels.value.stringValue != value {
                if labels.value.currentEditor() != nil { labels.value.abortEditing() }
                labels.value.stringValue = value
                labels.value.toolTip = hide ? nil : value
            }
            if key == "位置" {
                if copyLocation.view !== labels.value {
                    copyLocation.view?.removeGestureRecognizer(copyLocation)
                    labels.value.addGestureRecognizer(copyLocation)
                }
                labels.value.toolTip = "点击复制完整文件路径"
            } else if copyLocation.view === labels.value {
                labels.value.removeGestureRecognizer(copyLocation)
                labels.value.toolTip = hide ? nil : value
            }
            let row = infoGrid.row(at:i)
            if row.isHidden != hide { row.isHidden = hide }
        }
    }

    private func display(_ file: ScannedFile, pixelSize: (Int, Int)?, media: MediaInfo? = nil) {
        nameLabel.stringValue = file.name
        kindLabel.stringValue = Self.kindDescription(file)
        if let media, !media.audio, media.seconds != nil { kindLabel.stringValue += " · " + media.badge }
        var rows = media?.fields ?? []
        if media?.audio == true { kindLabel.stringValue = file.url.pathExtension.uppercased() + " 音频" }
        if let pixelSize { rows.append(("尺寸", "\(pixelSize.0) × \(pixelSize.1)")) }
        rows.append(("大小", file.byteSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知"))
        if let modified = file.modified {
            rows.append(("修改日期", modified.formatted(date: .abbreviated, time: .shortened)))
        }
        let folder = file.relativeDirectory
        let parent = file.url.deletingLastPathComponent()
        let location = parent.pathComponents.suffix(2).filter { $0 != "/" }.joined(separator:" / ")
        rows.append(("位置", folder.isEmpty ? (location.isEmpty ? "当前目录" : location) : folder))
        if file.placeholder { rows.append(("状态", "云端，未下载")) }
        setInfo(rows)
    }

    @objc private func copyLabel(_ gesture: NSClickGestureRecognizer) {
        copy(path: gesture.view !== nameLabel)
    }

    func copy(path: Bool) {
        guard let file = selectedFile else { return }
        let board = pasteboard()
        board.clearContents()
        board.setString(path ? file.url.path : file.name, forType: .string)
        copyNotice.stringValue = path ? "已复制完整路径" : "已复制文件名"
        copyNotice.isHidden = false
        copyRevision &+= 1
        let revision = copyRevision
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, copyRevision == revision else { return }
            copyNotice.isHidden = true
        }
    }

    static func kindDescription(_ file: ScannedFile) -> String {
        let ext = file.url.pathExtension
        if let type = UTType(filenameExtension: ext), let description = type.localizedDescription { return description }
        return ext.isEmpty ? "文件" : ext.uppercased() + " 文件"
    }

    var targetPixels: Int {
        min(4096,Int(max(imageView.bounds.width, imageView.bounds.height, 400) * (view.window?.backingScaleFactor ?? 2)))
    }

    /// 加宽或拉高窗格后按新尺寸补一帧。拖动只更新布局，结束后才进入原来的串行解码队列。
    private func ensureResolution() {
        sharpen?.cancel()
        guard let file = selectedFile, let token = currentRequest, !isLoading, !wasAnimated,
              origin == .standard, imageView.interactive else { return }
        let generation = selectionGeneration
        let edge = min(targetPixels,Int(max(imageView.source.width,imageView.source.height)))
        guard edge > lastDecodeEdge + 32 else { return }
        sharpen = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(180)) } catch { return }
            guard let self, generation == selectionGeneration, !token.isSet else { return }
            lastDecodeEdge = edge
            decodeQueue.addOperation { [weak self] in
                guard !token.isSet, let image = try? ImageDecoding.decode(url:file.url,maxPixelSize:edge), !token.isSet else { return }
                Task { @MainActor in
                    guard let self, !token.isSet, generation == self.selectionGeneration, file == self.selectedFile,
                          let previous = self.imageView.image, image.cgImage.width > previous.width,
                          image.sourcePixelWidth == Int(self.imageView.source.width), image.sourcePixelHeight == Int(self.imageView.source.height) else { return }
                    self.imageView.image = image.cgImage
                    self.imageView.onDetail?()
                }
            }
        }
    }

    private(set) var selectedFile: ScannedFile?
    /// 列表选择换过文件：之后即使回到同一文件也重新显示，不沿用之前的缩放和原图细节。
    private var resetPending = false
    func selectionWillChange() { resetPending = true }

    func updateActions() {
        actions.show(selectedFile,counter:counter(),neighbors:neighbors())
    }

    @objc func readCloud() {
        guard let file = selectedFile, file.placeholder, cloud.reading == nil else { return }
        cloud.read(file, in: view.window, started: { [weak self] in
            guard let self else { return }
            cloudButton.isHidden = true
            cloudStatus.stringValue = "正在读取在线文件…"
            cloudStatus.isHidden = false
        }, done: { [weak self] result in
            guard let self, selectedFile?.url == file.url else { return }
            switch result {
            case .success(true):
                cloudStatus.isHidden = true
                cloudFinished?(file)
                var fresh = file
                fresh.placeholder = false
                show(fresh)
            case .success(false):
                cloudStatus.stringValue = "文件仍未下载完成，请稍后重试。"
                cloudButton.isHidden = false
            case .failure(let error):
                cloudStatus.stringValue = "无法读取在线文件：" + error.localizedDescription
                cloudButton.isHidden = false
            }
        })
    }

    func show(_ file: ScannedFile?) {
        let autoplay = autoplayID != nil
        autoplayID = nil
        if let file, media.file == file { return }
        media.reset()
        if let file, selectedFile == file, shown?.path == file.url.path, !isLoading,
           !wasAnimated || animation.count > 1, !resetPending { return }
        resetPending = false
        defer { updateActions() }
        if let file, selectedFile?.url == file.url && selectedFile != file {
            shown = nil
            imageView.image = nil
        }
        animation.stop()
        origin = nil
        if !reader.isHidden { reader.stop() }
        sharpen?.cancel()
        lastDecodeEdge = 0
        tiles.reset(nil)
        imageView.resetInteraction()
        selectedFile = file
        if cloud.reading != file?.url {
            cloud.cancel()
            cloudStatus.isHidden = true
        }
        cloudButton.isHidden = file?.placeholder != true || cloud.reading != nil
        selectionGeneration &+= 1
        let generation = selectionGeneration
        currentRequest?.set()
        currentRequest = nil

        emptyView.isHidden = file != nil
        imageView.isHidden = file == nil
        dragOrigin = nil
        updateInfo()
        infoScroll.contentView.scroll(to: .zero)
        guard let file else {
            imageView.image = nil
            imageView.icon = nil
            imageView.placeholder = nil
            shown = nil
            isLoading = false
            return
        }

        display(file, pixelSize: nil)
        if !file.placeholder && Category.text.includes(file.kind) {
            imageView.isHidden = true
            shown = nil
            isLoading = true
            imageView.image = nil
            reader.show(file,root:rootDirectory() ?? file.url.deletingLastPathComponent())
            updateLayoutHeight()
            return
        }
        if !file.placeholder && (file.kind == .video || file.kind == .audio) {
            imageView.image = nil
            imageView.icon = nil
            imageView.placeholder = nil
            shown = nil
            isLoading = true
            media.show(file, autoplay: autoplay)
            return
        }
        guard !file.placeholder, file.kind.hasImageThumbnail else {
            imageView.image = nil
            imageView.icon = GridItem.icon(for: file)
            imageView.placeholder = file.placeholder ? "云端文件未下载，暂不预览" : nil
            shown = nil
            isLoading = false
            return
        }

        // Keep the previous image until the new one is ready, so the pane does not flash.
        isLoading = true
        let target = targetPixels
        let flag = CancellationFlag()
        currentRequest = flag
        let url = file.url
        decodeQueue.addOperation { [weak self] in
            // A newer selection may already have superseded this one.
            let result: Result<DecodedImage, Error>? = flag.isSet ? nil : Result { try ImageDecoding.decode(url: url, maxPixelSize: target) }
            Task { @MainActor in
                guard let self, self.selectionGeneration == generation, let result else { return }
                self.isLoading = false
                switch result {
                case .success(let image):
                    self.lastDecodeEdge = target
                    self.wasAnimated = image.frameCount > 1
                    self.origin = image.origin
                    self.imageView.image = image.cgImage
                    if self.view.window != nil {
                        self.animation.start(url,count:image.frameCount,edge:target) { [weak self] in
                            self?.imageView.image = $0.cgImage
                        }
                    }
                    self.imageView.icon = nil
                    self.imageView.placeholder = nil
                    self.imageView.source = CGSize(width: image.sourcePixelWidth, height: image.sourcePixelHeight)
                    self.imageView.origin = image.origin
                    // 只有单帧的普通图片按块读取原图细节；RAW 的相机预览、动图不读。
                    self.tiles.reset(image.origin == .standard && image.frameCount == 1 ? url : nil,
                                     width: image.sourcePixelWidth, height: image.sourcePixelHeight)
                    self.shown = Shown(path: url.path, generation: generation, pixelWidth: image.sourcePixelWidth, pixelHeight: image.sourcePixelHeight)
                    self.display(file, pixelSize: (image.sourcePixelWidth, image.sourcePixelHeight))
                    if !image.badge.isEmpty { self.kindLabel.stringValue = image.badge }
                    self.updateLayoutHeight()
                    if image.sourcePixelHeight > image.sourcePixelWidth * 2 {
                        self.view.layoutSubtreeIfNeeded()
                        self.imageView.fitWidth()
                    }
                    self.ensureResolution()
                case .failure(let error):
                    self.tiles.reset(nil)
                    self.imageView.image = nil
                    self.imageView.icon = GridItem.icon(for: file)
                    self.imageView.placeholder = switch error as? ImageDecodeError {
                    case .notDownloaded: "云端文件未下载"
                    case .multipage: "多页文件，请用其他应用打开。"
                    default: "无法解码此图片"
                    }
                    self.shown = nil
                }
                self.updateActions()
            }
        }
    }
}

/// Draws the preview image aspect-fit with rounded corners and a soft shadow, or
/// the file's icon when there is no picture to show.
///
/// 原版小预览和查看器是同一个画面：单击在适屏与指针处 100% 之间切换，按住显示局部放大镜，
/// 放大后拖动平移，⌘ + 滚轮以指针为中心缩放，⌥ + 滚轮平移，滚轮切换图片和视频。
@MainActor
final class PreviewImageView: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var icon: NSImage? { didSet { needsDisplay = true } }
    var duration: String? { didSet { needsDisplay = true } }
    var placeholder: String? { didSet { needsDisplay = true } }
    /// 当前图片的原始像素尺寸；为零时不响应缩放和放大镜。
    var source = CGSize.zero
    /// 100% 和放大镜使用的原图块，按需读取。
    weak var tiles: DetailTiles?
    var origin: DecodedImage.Origin = .standard
    private(set) var zoom: CGFloat?
    private(set) var offset = CGPoint.zero
    /// 原版预览区“旋转画面”：显示按四分之一圈顺时针旋转，不修改原文件；换文件时复原。
    private(set) var quarter = 0
    /// 原版“适应屏幕”的等宽状态：旋转后按新的宽度重新等宽。
    private(set) var widthIntent = false
    var onScale: (() -> Void)?
    var onResize: (() -> Void)?
    var effectiveZoom: CGFloat {
        guard interactive else { return 1 }
        return zoom ?? min(area.width/shownSource.width,area.height/shownSource.height)*backing
    }
    func centeredZoom(_ scale:CGFloat) {
        setZoom(scale,at:CGPoint(x:area.midX,y:area.midY),explicit:true)
    }
    func stepZoom(_ factor:CGFloat) { centeredZoom(effectiveZoom*factor) }
    /// 旋转后的显示尺寸（原图像素）。
    private var shownSource: CGSize { quarter % 2 == 0 ? source : CGSize(width: source.height, height: source.width) }
    private(set) var lens: CGPoint?
    var lensPercent: () -> Int = { 250 }
    var onStep: ((Direction) -> Void)?
    var onDetail: (() -> Void)?
    var onEnlarged: ((Bool) -> Void)?
    private var down: CGPoint?
    private var moved = false
    private var hold: Task<Void,Never>?
    private var pendingTap: Task<Void,Never>?
    private var navigation = PreciseNavigation()

    override var isFlipped: Bool { true }
    private var backing: CGFloat { window?.backingScaleFactor ?? 2 }
    private var area: CGRect { bounds.insetBy(dx: 4, dy: 4) }
    var interactive: Bool { image != nil && source.width > 0 && source.height > 0 && duration == nil }

    /// 选中项变化时回到适屏。
    func resetInteraction() {
        let enlarged = zoom != nil || lens != nil
        hold?.cancel()
        pendingTap?.cancel()
        down = nil
        lens = nil
        zoom = nil
        offset = .zero
        quarter = 0
        widthIntent = false
        source = .zero
        if enlarged { onEnlarged?(false) }
        needsDisplay = true
    }

    /// 图片在视图中的位置（翻转坐标）。
    var imageRect: CGRect {
        guard let image else { return .zero }
        guard let zoom, source.width > 0 else {
            let size = CGSize(width: image.width, height: image.height)
            return aspectFit(quarter % 2 == 0 ? size : CGSize(width: size.height, height: size.width), in: area).integral
        }
        let s = zoom / backing
        let w = shownSource.width * s, h = shownSource.height * s
        return CGRect(x: area.midX + offset.x - w/2, y: area.midY + offset.y - h/2, width: w, height: h)
    }

    private var limit: CGPoint {
        guard let zoom else { return .zero }
        let s = zoom / backing
        let shown = shownSource
        return CGPoint(x: max(0, (shown.width * s - area.width) / 2), y: max(0, (shown.height * s - area.height) / 2))
    }
    var overflowing: Bool { limit.x > 0.5 || limit.y > 0.5 }

    override func setFrameSize(_ newSize: NSSize) {
        let oldRect = widthIntent ? imageRect : .zero
        let previousTop = (area.minY-oldRect.minY)/max(1,oldRect.height)
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        guard changed, newSize.width > 8, newSize.height > 8 else { return }
        // 等宽阅读时保留视口顶端的源图位置；调整高度不能把长图带回开头。
        if widthIntent, interactive {
            zoom = area.width/shownSource.width*backing
            offset = CGPoint(x:0,y:limit.y-previousTop*area.width*shownSource.height/shownSource.width)
        }
        if zoom != nil { clamp() }
        onScale?()
        onResize?()
    }

    private func clamp() {
        let l = limit
        offset = CGPoint(x: min(l.x, max(-l.x, offset.x)), y: min(l.y, max(-l.y, offset.y)))
        needsDisplay = true
        // 移动或缩放后看得到的范围变了，按需要读取原图块。
        onDetail?()
    }

    /// 以指针为中心缩放到 value（设备像素 / 源像素），nil 为适屏。
    func setZoom(_ value: CGFloat?, at point: CGPoint, explicit:Bool = false) {
        guard interactive else { return }
        defer { onScale?() }
        widthIntent = false
        let before = imageRect
        guard let value else {
            zoom = nil
            offset = .zero
            onEnlarged?(false)
            needsDisplay = true
            onDetail?()
            return
        }
        let shown = shownSource
        let fit = min(area.width / shown.width, area.height / shown.height) * backing
        guard explicit || value > fit * 1.001 else { setZoom(nil, at: point); return }
        let u = (point.x - before.minX) / max(1, before.width), v = (point.y - before.minY) / max(1, before.height)
        zoom = min(max(value,0.001),max(32,fit))
        let s = zoom! / backing
        // 指针下的像素保持不动。
        offset = CGPoint(x: point.x - u * shown.width * s - (area.midX - shown.width * s / 2),
                         y: point.y - v * shown.height * s - (area.midY - shown.height * s / 2))
        clamp()
        onEnlarged?(true)
        onDetail?()
    }

    private func drawUpright(_ cg: CGImage, in rect: CGRect, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.maxY + rect.minY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(cg, in: rect)
        ctx.restoreGState()
    }

    /// 在 rect（旋转后的显示位置）中按 quarter 顺时针旋转绘制；翻转坐标中正角度为顺时针。
    private func drawRotated(_ cg: CGImage, in rect: CGRect, _ ctx: CGContext) {
        guard quarter != 0 else { drawUpright(cg, in: rect, ctx); return }
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.rotate(by: CGFloat(quarter) * .pi / 2)
        let size = quarter % 2 == 0 ? rect.size : CGSize(width: rect.height, height: rect.width)
        drawUpright(cg, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height), ctx)
        ctx.restoreGState()
    }

    private func turn(_ point: CGPoint, around center: CGPoint, by angle: CGFloat) -> CGPoint {
        let dx = point.x - center.x, dy = point.y - center.y
        return CGPoint(x: center.x + dx * cos(angle) - dy * sin(angle), y: center.y + dx * sin(angle) + dy * cos(angle))
    }

    override func draw(_ dirtyRect: NSRect) {
        if let image, let context = NSGraphicsContext.current?.cgContext {
            let rect = imageRect
            let frame = zoom == nil ? rect : rect.intersection(area)
            let path = CGPath(roundedRect: frame, cornerWidth: 6, cornerHeight: 6, transform: nil)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -1), blur: 6, color: NSColor.black.withAlphaComponent(0.18).cgColor)
            context.addPath(path)
            context.setFillColor(NSColor.textBackgroundColor.cgColor)
            context.fillPath()
            context.restoreGState()
            context.saveGState()
            context.addPath(path)
            context.clip()
            context.interpolationQuality = zoom.map { $0 >= 1 } == true ? .none : .high
            drawRotated(image, in: rect, context)
            drawTiles(in: rect, context)
            context.restoreGState()
            if let duration { drawDuration(duration, in: rect) }
            if let lens { drawLens(lens, context) }
            return
        }
        var textTop = bounds.midY
        if let icon {
            let side = min(128, bounds.width * 0.5, bounds.height * 0.6)
            let rect = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2 - (placeholder == nil ? 0 : 10), width: side, height: side)
            icon.draw(in: rect)
            textTop = rect.maxY + 8
        }
        if let placeholder {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
            (placeholder as NSString).draw(in: NSRect(x: 0, y: icon == nil ? textTop - 8 : textTop, width: bounds.width, height: 18), withAttributes: attributes)
        }
    }

    private(set) var lensLabel = ""
    private var lensSide: CGFloat { min(280, 1024 / backing, min(bounds.width, bounds.height) * 0.7) }
    /// 预览图每个像素对应的原图像素数（1 表示已是原图分辨率）。
    private var baseFactor: CGFloat {
        guard let image, source.width > 0 else { return 1 }
        return CGFloat(image.width) / source.width
    }
    /// 按 value（设备像素 / 原图像素）显示时预览图不够清晰，需要原图块。
    private func wantsTiles(_ value: CGFloat) -> Bool {
        tiles?.url != nil && source.width > 0 && source.height > 0 && baseFactor < 0.999 && value > baseFactor * 1.001
    }
    /// 未旋转时图片的位置，以及把画面上的点换算到未旋转位置的角度和中心。
    private var uprightFrame: (rect: CGRect, center: CGPoint, angle: CGFloat) {
        let r = imageRect
        let center = CGPoint(x: r.midX, y: r.midY)
        let upright = quarter % 2 == 0 ? r : CGRect(x: center.x - r.height/2, y: center.y - r.width/2, width: r.height, height: r.width)
        return (upright, center, CGFloat(quarter) * .pi / 2)
    }

    /// 当前需要的原图块：放大镜看得到的区域，或放大后预览区看得到的区域加外面一圈（同查看器）。预览图已够清晰时为 nil。
    func neededTiles() -> TileNeed? {
        guard image != nil else { return nil }
        let (upright, center, angle) = uprightFrame
        guard upright.width > 0, upright.height > 0 else { return nil }
        let fx = source.width / upright.width, fy = source.height / upright.height
        let region: CGRect
        if let lens {
            let percent = CGFloat(lensPercent()) / 100
            guard wantsTiles(percent) else { return nil }
            let p = turn(lens, around: center, by: -angle)
            let half = lensSide / 2 / (percent / backing)
            region = CGRect(x: (p.x - upright.minX) * fx - half, y: (p.y - upright.minY) * fy - half, width: 2 * half, height: 2 * half)
            return TileNeed(visible: ImageTiles.keys(covering: region, width: Int(source.width), height: Int(source.height)), hold: true)
        } else {
            guard let zoom, wantsTiles(zoom) else { return nil }
            let visible = imageRect.intersection(area)
            guard !visible.isNull, !visible.isEmpty else { return nil }
            let corners = [CGPoint(x: visible.minX, y: visible.minY), CGPoint(x: visible.maxX, y: visible.minY),
                           CGPoint(x: visible.minX, y: visible.maxY), CGPoint(x: visible.maxX, y: visible.maxY)]
                .map { turn($0, around: center, by: -angle) }
            let xs = corners.map(\.x), ys = corners.map(\.y)
            region = CGRect(x: (xs.min()! - upright.minX) * fx, y: (ys.min()! - upright.minY) * fy,
                            width: (xs.max()! - xs.min()!) * fx, height: (ys.max()! - ys.min()!) * fy)
        }
        let width = Int(source.width), height = Int(source.height)
        let visible = ImageTiles.keys(covering: region, width: width, height: height)
        return TileNeed(visible: visible, around: ImageTiles.keys(covering: region, width: width, height: height, padding: 1).subtracting(visible))
    }

    /// 验证用：上一次绘制画出的原图块数（放大后的画面和放大镜各自计数）。
    private(set) var drawnTiles = 0
    private(set) var drawnLensTiles = 0
    /// 放大时把原图块画在预览图上面，旋转与 drawRotated 相同；只画裁剪范围内的块。
    private func drawTiles(in rect: CGRect, _ ctx: CGContext) {
        drawnTiles = 0
        guard let image, let zoom, wantsTiles(zoom), let tiles = tiles?.tiles, !tiles.isEmpty else { return }
        let size = quarter % 2 == 0 ? rect.size : CGSize(width: rect.height, height: rect.width)
        ctx.saveGState()
        ctx.translateBy(x: rect.midX, y: rect.midY)
        ctx.rotate(by: CGFloat(quarter) * .pi / 2)
        let upright = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        let fx = upright.width / source.width, fy = upright.height / source.height
        let clip = ctx.boundingBoxOfClipPath
        ctx.setShouldAntialias(false)
        ctx.setFillColor(NSColor.textBackgroundColor.cgColor)
        for (key, tile) in tiles {
            let t = ImageTiles.rect(of: key, width: Int(source.width), height: Int(source.height))
            let target = CGRect(x: upright.minX + t.minX * fx, y: upright.minY + t.minY * fy, width: t.width * fx, height: t.height * fy)
            guard target.intersects(clip) else { continue }
            if !image.opaque { ctx.fill(target) }
            drawUpright(tile, in: target, ctx)
            drawnTiles += 1
        }
        ctx.restoreGState()
    }

    /// 原版放大镜的画质标签：读取中“正在读取原图 · N%”，读好或预览图已够清晰时“N% · 原图细节”。
    private func quality(_ percent: Int) -> String {
        if origin == .camera { return "相机预览 · \(percent)%" }
        let value = CGFloat(percent) / 100
        if tiles?.url == nil { return baseFactor >= 1 ? "\(percent)% · 原图细节" : "\(percent)% · 降采样" }
        if baseFactor >= 1 || value <= baseFactor * 1.001 { return "\(percent)% · 原图细节" }
        switch tiles?.state {
        case .loading?: return "正在读取原图 · \(percent)%"
        case .ready?: return "\(percent)% · 原图细节"
        case .tooLarge?: return "当前区域过大，无法一次读取全部原图细节，请继续放大后查看。"
        case .failed(let message)?: return "无法读取原像素：\(message)"
        case .idle?, nil: return "\(percent)% · 降采样"
        }
    }

    private func drawLens(_ point: CGPoint, _ ctx: CGContext) {
        guard let image else { return }
        let picture = image
        let r = imageRect
        let side = lensSide
        let rect = CGRect(x: point.x - side/2, y: point.y - side/2, width: side, height: side)
        let percent = CGFloat(lensPercent()) / 100
        let scale = percent / backing
        // 旋转时换算到未旋转的图片位置取像素，放大镜内容随画面一起旋转。
        let angle = CGFloat(quarter) * .pi / 2
        let center = CGPoint(x: r.midX, y: r.midY)
        let p = turn(point, around: center, by: -angle)
        let upright = quarter % 2 == 0 ? r : CGRect(x: center.x - r.height/2, y: center.y - r.width/2, width: r.height, height: r.width)
        // 指针下的源像素，以及放大镜覆盖的源像素范围。
        let u = (p.x - upright.minX) / max(1, upright.width) * source.width
        let v = (p.y - upright.minY) / max(1, upright.height) * source.height
        let half = side / 2 / scale
        let region = CGRect(x: u - half, y: v - half, width: 2 * half, height: 2 * half)
            .intersection(CGRect(origin: .zero, size: source))
        let inner = CGRect(x: p.x - side/2, y: p.y - side/2, width: side, height: side)
        let path = CGPath(roundedRect: inner, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.saveGState()
        if quarter != 0 {
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: angle)
            ctx.translateBy(x: -center.x, y: -center.y)
        }
        ctx.addPath(path)
        ctx.clip()
        NSColor.textBackgroundColor.setFill()
        inner.fill()
        if !region.isEmpty {
            let fx = CGFloat(picture.width) / source.width, fy = CGFloat(picture.height) / source.height
            let pixels = CGRect(x: region.minX * fx, y: region.minY * fy, width: region.width * fx, height: region.height * fy).integral
                .intersection(CGRect(x: 0, y: 0, width: picture.width, height: picture.height))
            if !pixels.isEmpty, let crop = picture.cropping(to: pixels) {
                let target = CGRect(x: p.x + (pixels.minX / fx - u) * scale, y: p.y + (pixels.minY / fy - v) * scale,
                                    width: pixels.width / fx * scale, height: pixels.height / fy * scale)
                ctx.interpolationQuality = percent * fx >= 1 ? .none : .high
                drawUpright(crop, in: target, ctx)
            }
        }
        // 放大镜里的原图块（原版 lensTiles）。
        drawnLensTiles = 0
        if wantsTiles(percent), let tiles = tiles?.tiles, !region.isEmpty {
            ctx.interpolationQuality = percent >= 1 ? .none : .high
            ctx.setShouldAntialias(false)
            ctx.setFillColor(NSColor.textBackgroundColor.cgColor)
            for (key, tile) in tiles {
                let t = ImageTiles.rect(of: key, width: Int(source.width), height: Int(source.height))
                guard t.intersects(region) else { continue }
                let target = CGRect(x: p.x + (t.minX - u) * scale, y: p.y + (t.minY - v) * scale,
                                    width: t.width * scale, height: t.height * scale)
                if !image.opaque { ctx.fill(target) }
                drawUpright(tile, in: target, ctx)
                drawnLensTiles += 1
            }
        }
        ctx.restoreGState()
        let border = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
        border.lineWidth = 2
        NSColor.white.withAlphaComponent(0.9).setStroke()
        border.stroke()
        lensLabel = quality(lensPercent())
        let text = NSAttributedString(string: lensLabel, attributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
                                                                     .foregroundColor: NSColor.white])
        let size = text.size()
        let pill = CGRect(x: rect.midX - size.width/2 - 7, y: rect.maxY - size.height - 10, width: size.width + 14, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height/2, yRadius: pill.height/2).fill()
        text.draw(at: CGPoint(x: pill.minX + 7, y: pill.minY + 2))
    }

    override func mouseDown(with event: NSEvent) {
        pendingTap?.cancel()
        guard interactive, event.clickCount == 1 else { super.mouseDown(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        down = point
        moved = false
        hold?.cancel()
        hold = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, down != nil, !moved else { return }
            lens = convert(window?.mouseLocationOutsideOfEventStream ?? point, from: nil)
            onEnlarged?(true)
            onDetail?()
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard interactive, let down else { super.mouseDragged(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        if lens != nil {
            if overflowing, hypot(point.x - down.x, point.y - down.y) > 4 {
                lens = nil
                moved = true
            } else {
                lens = point
                needsDisplay = true
                onDetail?()
                return
            }
        }
        if !moved, hypot(point.x - down.x, point.y - down.y) > 4 {
            moved = true
            hold?.cancel()
        }
        if moved, zoom != nil {
            offset.x += event.deltaX
            offset.y += event.deltaY
            clamp()
        }
    }

    override func mouseUp(with event: NSEvent) {
        hold?.cancel()
        defer { down = nil }
        guard interactive, down != nil else { super.mouseUp(with: event); return }
        if lens != nil {
            lens = nil
            if zoom == nil { onEnlarged?(false) }
            needsDisplay = true
            onDetail?()
            return
        }
        guard !moved else { return }
        let point = convert(event.locationInWindow, from: nil)
        pendingTap = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            guard let self else { return }
            toggleActual(at: point)
        }
    }

    /// 原版预览区“适应屏幕”：适屏时改为等宽并从顶部开始；已放大或等宽时回到完整图片。
    func toggleFit() {
        guard interactive else { return }
        if zoom == nil { fitWidth() } else { setZoom(nil, at: .zero) }
    }

    func fitWidth() {
        setZoom(area.width / shownSource.width * backing, at: CGPoint(x: area.midX, y: area.midY))
        guard zoom != nil else { return }
        widthIntent = true
        offset = CGPoint(x: 0, y: limit.y)
        clamp()
    }

    /// 原版预览区“100%”：按原图实际像素显示，并定位到图片中心。
    func actual() {
        guard interactive else { return }
        zoom = nil
        offset = .zero
        setZoom(1, at: CGPoint(x: area.midX, y: area.midY),explicit:true)
        if zoom != nil { offset = .zero; clamp() }
    }

    /// 原版预览区“旋转画面”：顺时针转四分之一圈；等宽时按新的宽度重新等宽，放大后不再超出时回到适屏。
    func rotate() {
        guard interactive else { return }
        defer { onScale?() }
        quarter = (quarter + 1) % 4
        if widthIntent { fitWidth() }
        else if let zoom {
            let fit = min(area.width / shownSource.width, area.height / shownSource.height) * backing
            if zoom > fit * 1.001 { clamp() } else { setZoom(nil, at: .zero) }
        }
        needsDisplay = true
    }

    /// 单击：适屏时放大到指针处的 100%，放大时回到适屏。
    func toggleActual(at point: CGPoint) {
        guard interactive else { return }
        setZoom(zoom == nil ? 1 : nil, at: point,explicit:true)
    }

    override func scrollWheel(with event: NSEvent) {
        guard interactive else { super.scrollWheel(with: event); return }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let point = convert(event.locationInWindow, from: nil)
        let precise = event.hasPreciseScrollingDeltas
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        if flags == .command {
            let factor = precise ? pow(1.2, dy / 30) : (dy > 0 ? 1.2 : dy < 0 ? 1 / 1.2 : 1)
            let current = zoom ?? min(area.width / shownSource.width, area.height / shownSource.height) * backing
            setZoom(current * factor, at:point,explicit:true)
            return
        }
        if flags == .option || (zoom != nil && overflowing && (precise || widthIntent)) {
            guard zoom != nil else { return }
            offset.x += precise ? dx : 0
            offset.y += precise ? dy : dy * (widthIntent ? max(24,area.height/7) : 16)
            clamp()
            return
        }
        guard flags.isEmpty else { super.scrollWheel(with: event); return }
        browseWheel(with:event)
    }

    func browseWheel(with event:NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let precise = event.hasPreciseScrollingDeltas
        let delta = abs(dy) >= abs(dx) ? dy : dx
        if !precise {
            if delta != 0 { onStep?(delta > 0 ? .previous : .next) }
            return
        }
        let steps = navigation.steps(event)
        for _ in 0..<abs(steps) { onStep?(steps > 0 ? .previous : .next) }
    }

    /// 触控板双指轻点两下：与单击相同。
    override func smartMagnify(with event: NSEvent) {
        guard interactive else { super.smartMagnify(with: event); return }
        toggleActual(at: convert(event.locationInWindow, from: nil))
    }
}
