import AppKit
import FolderLensCore

/// 访达请求先显示原图。主窗口完成目录查询后按当前路径接手，期间可以继续滚动。
@MainActor
final class FinderOpening {
    private final class Cover: NSWindow {
        weak var opening: FinderOpening?
        override var canBecomeKey: Bool { true }
        private var navigation = PreciseNavigation()
        override func sendEvent(_ event: NSEvent) {
            if event.type == .scrollWheel {
                guard event.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty else { return }
                let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
                let steps = event.hasPreciseScrollingDeltas ? navigation.steps(event) : (delta > 0 ? 1 : delta < 0 ? -1 : 0)
                if steps != 0 { opening?.move(-steps) }
                return
            }
            if event.type == .keyDown && !event.modifierFlags.contains(.command) {
                switch event.keyCode {
                case 53: opening?.escape()
                case 123,116: opening?.move(-1)
                case 124,121,49: opening?.move(1)
                default: break
                }
                return
            }
            if event.type == .leftMouseDown && event.clickCount == 2 { opening?.escape(); return }
            super.sendEvent(event)
        }
        override func performClose(_ sender: Any?) { opening?.escape() }
    }

    struct Frame: Sendable {
        let file: URL
        let stamp: ImageTiles.FileStamp
        let image: DecodedImage
        var bytes: Int { image.cgImage.bytesPerRow * image.height }
        nonisolated static func read(_ file: URL, viewport: CGSize) -> Self? {
            var info = stat()
            guard lstat(file.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            let stamp = ImageTiles.stamp(info)
            guard let image = try? ImageDecoding.viewer(url:file,viewport:viewport,zoom:nil),
                  lstat(file.path,&info) == 0, ImageTiles.stamp(info) == stamp else { return nil }
            return Self(file:file,stamp:stamp,image:image)
        }
    }

    private let cover: Cover
    private let view = NSImageView()
    private let viewport: CGSize
    private let queue = OperationQueue()
    private let cancellation = CancellationFlag()
    private static let finder = DispatchQueue(label:"FolderLens.FinderOrder",qos:.userInitiated)
    private let original: URL
    private(set) var current: URL
    private(set) var displayed: URL?
    private(set) var order: FinderOrder?
    private(set) var escaped = false
    private(set) var frames: [URL:Frame] = [:]
    private var jobs: [URL:BlockOperation] = [:]
    private var failed = Set<URL>()
    private var names: [URL] = []
    private var direction = 1
    private var pending = 0
    private var accepted = false
    private weak var host: MainWindowController?
    private var whenReady: ((FinderOrder) -> Void)?
    private var began = false
    private var stopped = false
    var visible: Bool { cover.isVisible }
    func sendWheel(_ event:NSEvent) { cover.sendEvent(event) }
    private let hidden: Bool

    init(file: URL, hidden: Bool, verification: Bool, forcedOrder: FinderOrder? = nil) {
        self.hidden = hidden
        original = file.standardizedFileURL
        current = original
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let rect = screen?.frame ?? NSRect(x:0,y:0,width:1280,height:800)
        let scale = screen?.backingScaleFactor ?? 1
        viewport = CGSize(width:rect.width*scale,height:rect.height*scale)
        cover = Cover(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:true)
        cover.isReleasedWhenClosed = false
        cover.isOpaque = true
        cover.backgroundColor = .black
        cover.hasShadow = false
        cover.hidesOnDeactivate = true
        cover.animationBehavior = .none
        cover.level = .init(rawValue:NSWindow.Level.mainMenu.rawValue+1)
        cover.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        view.imageScaling = .scaleProportionallyUpOrDown
        cover.contentView = view
        cover.opening = self
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        load(original,.veryHigh)
        if verification || forcedOrder != nil {
            setOrder(forcedOrder ?? FinderOrder())
        } else {
            Self.finder.async { [weak self] in
                let order = FinderAccess.order(for:file)
                DispatchQueue.main.async { self?.setOrder(order) }
            }
            DispatchQueue.main.asyncAfter(deadline:.now()+0.35) { [weak self] in self?.setOrder(FinderOrder()) }
        }
    }

    func ready(in controller:MainWindowController, _ handler: @escaping (FinderOrder) -> Void) {
        host = controller
        whenReady = handler
        notify()
    }
    private func notify() {
        guard !stopped, let order, displayed != nil || failed.contains(original) || escaped else { return }
        let handler = whenReady
        whenReady = nil
        handler?(order)
    }
    private func setOrder(_ value: FinderOrder) {
        guard order == nil, !stopped else { return }
        order = value
        notify()
        let file = original, flag = cancellation, includeHidden = hidden
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            let list = value.neighbors(of:file,hidden:includeHidden,cancel:flag)
            DispatchQueue.main.async { [weak self] in
                guard let self, !stopped, !accepted else { return }
                names = list
                prefetch()
                drain()
            }
        }
    }

    private func load(_ file: URL, _ priority: Operation.QueuePriority) {
        guard !stopped, !escaped, !failed.contains(file), fileKind(file).hasImageThumbnail else { return }
        if let frame = frames[file] {
            if current == file { present(frame) }
            return
        }
        if let job = jobs[file] { job.queuePriority = priority; return }
        let size = viewport
        let op = BlockOperation()
        op.queuePriority = priority
        op.addExecutionBlock { [weak self, weak op] in
            guard op?.isCancelled == false else { return }
            let frame = autoreleasepool { Frame.read(file,viewport:size) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !stopped, !escaped, let op, jobs[file] === op else { return }
                jobs[file] = nil
                if let frame {
                    frames[file] = frame
                    if current == file { present(frame) }
                    trim()
                } else {
                    failed.insert(file)
                    notify()
                }
            }
        }
        jobs[file] = op
        queue.addOperation(op)
    }
    private func fileKind(_ url: URL) -> FileKind { FileKind.of(fileName:url.lastPathComponent) }
    private func present(_ frame: Frame) {
        guard !stopped, !escaped, displayed != frame.file else { return }
        view.image = NSImage(cgImage:frame.image.cgImage,size:NSSize(width:frame.image.sourcePixelWidth,height:frame.image.sourcePixelHeight))
        displayed = frame.file
        if !began {
            began = true
            NSApp.activate()
            cover.makeKeyAndOrderFront(nil)
        }
        cover.displayIfNeeded()
        notify()
        drain()
    }
    private func trim() {
        var cost = frames.values.reduce(0) { $0 + $1.bytes }
        for (key,frame) in frames where key != current && key != displayed && cost > ImageViewer.frameBudget {
            frames[key] = nil
            cost -= frame.bytes
        }
    }
    private func prefetch() {
        guard let i = names.firstIndex(of:current) else { return }
        let keep = [0,direction,2*direction,-direction].compactMap { step in
            names.indices.contains(i+step) ? names[i+step] : nil
        }
        for (url,job) in jobs where !keep.contains(url) { job.cancel(); jobs[url] = nil }
        frames = frames.filter { keep.contains($0.key) }
        for (rank,url) in keep.enumerated() where rank > 0 { load(url,rank == 1 ? .high : .normal) }
    }
    func move(_ steps: Int) {
        guard !stopped,!escaped else { return }
        pending = min(256,max(-256,pending+steps))
        drain()
    }
    private func drain() {
        guard !escaped, pending != 0, displayed != nil, let i = names.firstIndex(of:current) else { return }
        let dest = i+pending
        guard names.indices.contains(dest), fileKind(names[dest]).hasImageThumbnail else { return }
        // AppKit may still be transitioning between Spaces. Move the underlying
        // viewer too so the last visible frame wins when the transition ends.
        if accepted {
            guard let host, host.viewing else { return }
            let step: Direction = pending > 0 ? .next : .previous
            var index = host.viewer.index
            for _ in 0..<abs(pending) {
                guard let next = host.browser.results.adjacent(to:index,direction:step,category:.media) else { return }
                index = next
            }
            host.viewer.show(index)
        }
        direction = pending > 0 ? 1 : -1
        pending = 0
        current = names[dest]
        load(current,.veryHigh)
        prefetch()
    }
    func escape() {
        escaped = true
        pending = 0
        cover.orderOut(nil)
        notify()
        if let host {
            if host.viewing { host.exitViewer() }
            if NSApp.isActive { host.window?.makeKeyAndOrderFront(nil) }
        }
    }
    func stop() {
        stopped = true
        whenReady = nil
        cancellation.abandon()
        queue.cancelAllOperations()
        jobs.removeAll()
        frames.removeAll()
        cover.orderOut(nil)
        view.image = nil
    }
    func reveal(_ window: NSWindow?) {
        if let window, visible { window.order(.below,relativeTo:cover.windowNumber) }
        else { window?.makeKeyAndOrderFront(nil) }
    }
    func handoff(_ controller: MainWindowController, at index: Int) {
        host = controller
        accepted = true
        reveal(controller.window)
        guard !escaped else { stop(); return }
        controller.fullScreenResult(index)
        Task { [weak self,weak controller] in
            for _ in 0..<400 {
                guard let self, let controller, !stopped else { return }
                let viewer = controller.viewer
                if escaped || !controller.viewing || (!controller.transitioning &&
                    (viewer.displayedID == viewer.currentID || !viewer.loadingImage)) { break }
                try? await Task.sleep(for:.milliseconds(15))
            }
            guard let self, let controller, !stopped else { return }
            let steps = pending
            stop()
            if NSApp.isActive { controller.window?.makeKeyAndOrderFront(nil) }
            guard !escaped,controller.viewing else { return }
            for _ in 0..<abs(steps) { controller.viewer.move(steps > 0 ? .next : .previous,among:.media) }
        }
    }
}
