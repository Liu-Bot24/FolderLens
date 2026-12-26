import AppKit
import FolderLensCore

@MainActor
final class BrowserController {
    enum ScanState: Equatable {
        case idle
        case scanning
        case finished(ScanSummary)
        case failed(String)
    }

    let verification: Bool
    private(set) var service: IndexService
    private var retiring = 0
    let dataDir: URL?
    var groups: [FolderLensCore.LibraryItem] = []
    var library: UserLibrary?
    var collection: String? { root?.scheme == "collection" ? root?.lastPathComponent : nil }
    var userAction: (() -> Void)?
    var verified: (() -> Void)?
    private let reader = DispatchQueue(label: "FolderLens.Pages", qos: .userInitiated)
    private var flag = CancellationFlag()
    var historyCount: Int { history.count }
    private struct Visit {
        var url: URL
        var state: SavedBrowser?
        var child: URL?
    }
    private var history: [Visit] = []
    var captureVisit: (() -> SavedBrowser?)?
    var restoreVisit: ((SavedBrowser) -> Void)?
    private func rememberVisit() {
        guard history.indices.contains(cursor), history[cursor].url == root else { return }
        history[cursor].state = captureVisit?()
        history[cursor].child = selectedChild
    }
    private func revisit(_ index: Int) {
        rememberVisit()
        cursor = index
        let visit = history[index]
        if let state = visit.state {
            query = state.query
            query.filter.restrictGroups(groups)
            revision &+= 1
        }
        selectedChild = visit.child
        start(visit.url)
        if let state = visit.state { restoreVisit?(state) }
    }
    private var cursor = -1
    private(set) var root: URL?
    private(set) var catalog: Catalog?
    private(set) var resultsRevision: UInt64 = 0
    private(set) var results: any Results = Snapshot.empty {
        didSet { resultsRevision &+= 1; firstPage = nil; selectAfterSort = false }
    }
    private var firstPage: (revision: UInt64, prior: any Results, counts: QueryCounts)?
    var showingFirstPage: Bool { firstPage?.revision == revision }
    private(set) var extendingFirstPage = false
    private var selectAfterSort = false
    func deferSelectAll() -> Bool {
        guard showingFirstPage else { return false }
        selectAfterSort = true
        return true
    }
    func selectionChanged() { selectAfterSort = false }
    private(set) var scanState: ScanState = .idle
    private(set) var rootEpoch: UInt64 = 0
    private var resetHandlers: [() -> Void] = []
    private var stateHandlers: [() -> Void] = []
    var willReplace: (() -> Void)?
    var selection: (() -> IndexSet)?
    var didReplace: ((IndexSet) -> Void)?
    private var monitor: Task<Void,Never>?
    private var originalVolume: MountedVolume?
    private var originalRelative: String?
    private var remountFrom: URL?
    private var volumeTask: Task<Void,Never>?
    private var volumeFlag = CancellationFlag()
    private var removedPaths = Set<String>()
    private var mountedPaths = Set<String>()
    var volumeRefreshBlocked: (() -> Bool)?
    var rememberPosition: (() -> Void)?
    private(set) var volumeRefreshes = 0
    private(set) var volumeTrace = [String]()
    private func traceVolume(_ message:@autoclosure () -> String) {
        guard verification else { return }
        if volumeTrace.count >= 40 { volumeTrace.removeFirst() }
        volumeTrace.append("\(rootEpoch) \(message())")
    }
    private(set) var scanStarts = 0
    private(set) var automaticRestart = false
    private(set) var disconnected = false
    var probeDelay: (@Sendable () -> Void)?
    var remountDelay: (@Sendable () -> Void)?
    private var watcher: RootWatcher?
    private var dirty = DirectoryChanges()
    private var stopped = false
    private var progress: Task<Void, Never>?
    private var earliest = ContinuousClock.now
    private var started = ContinuousClock.now
    private(set) var recheckMs = 0.0
    private(set) var recheckStarts: [Double] = []
    private(set) var applyingRecheck = false
    private(set) var eventsDuringRecheck = 0
    var collectionProbe: (@Sendable () -> Void)?
    var traversalProbe: (@Sendable () -> Void)?
    var directoriesUpdated: ((ScanSummary) -> Void)?
    private var busy: Bool { isScanning || reconciling }
    private var scheduled: Task<Void, Never>?
    private(set) var watchFailed = false
    private(set) var reconciling = false
    private(set) var reconciliations = 0
    private var scrolling = false
    private var pending: Publication? { didSet { publicationTicket &+= 1 } }
    private var publicationTicket: UInt64 = 0
    private var mapping = false

    private var queries = DispatchQueue(label: "FolderLens.Query", qos: .userInitiated)
    private var scanQuery = ScanQuery()
    private var requestFlag = CancellationFlag()
    private var debounce: Task<Void, Never>?
    private var finalSummary: ScanSummary?
    private var revision: UInt64 = 0
    private var applied: UInt64 = 0
    private(set) var query = FileQuery(category: .images)
    private(set) var counts = QueryCounts(total: 0)
    var queryChanged: Bool { applied != revision }
    var selectedChild: URL?
    var ordinary: Bool { collection == nil && query.ordinary == true }
    var fileQuery: FileQuery {
        guard let root else { return query }
        return FolderBrowsing(ordinary: ordinary).files(query,root:root)
    }

    private func scanScope(_ spec: FileQuery) -> ScanScope {
        guard collection == nil else { return ScanScope() }
        var value = spec.filter.scanScope
        // 容量统计可指定根目录下的相对范围。范围改变时仍由原查询裁剪。
        value.direct = spec.ordinary == true && spec.scopeFolder.isEmpty
        return value
    }

    func change(_ spec: FileQuery, delayed: Bool = false) {
        guard query != spec || (debounce != nil && !delayed) else { return }
        userAction?()
        restoreCompleteResults()
        // 是否显示隐藏文件决定扫描范围：切换后按新范围重新扫描当前文件夹。
        let rescan = collection == nil && root != nil && scanScope(query) != scanScope(spec)
        if query.ordinary != spec.ordinary || query.scopeFolder != spec.scopeFolder { selectedChild = nil }
        query = spec
        revision &+= 1
        if rescan, let root {
            debounce?.cancel()
            debounce = nil
            start(root)
            return
        }
        pending = nil
        requestFlag.abandon()
        debounce?.cancel()
        debounce = nil
        if delayed {
            debounce = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
                self?.debounce = nil
                self?.submit()
            }
        } else { submit() }
    }

    func membershipsChanged() {
        guard query.filter.usesGroups else { return }
        restoreCompleteResults()
        revision &+= 1
        pending = nil
        submit()
    }

    private func submit() {
        let request = QueryRequest(fileQuery, revision: revision)
        scanQuery.set(request)
        guard let catalog else { return }
        requestFlag.abandon()
        let ticket = CancellationFlag()
        requestFlag = ticket
        if let summary = finalSummary {
            runQuery(request, catalog: catalog, summary: summary, ticket: ticket)
        } else if busy {
            // A filesystem call may block the scanner between two pulses.
            // Read the last committed catalog if the writer hasn't picked up
            // this request. Its next publication supersedes this fallback.
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !ticket.abandoned, self.busy, !self.scanQuery.started else { return }
                if self.flag.isSet { ticket.set() }
                self.runQuery(request, catalog: catalog, summary: nil, ticket: ticket)
            }
        }
    }

    private func runQuery(_ request: QueryRequest, catalog: Catalog, summary: ScanSummary?, ticket: CancellationFlag) {
        queries.async { [weak self] in
            guard !ticket.abandoned else { return }
            let page: @Sendable (Snapshot) -> Void = { [weak self] snapshot in
                DispatchQueue.main.async {
                    guard let self, !ticket.abandoned, self.requestFlag === ticket, self.catalog === catalog,
                          self.revision == request.revision else { return }
                    self.presentFirstPage(snapshot)
                }
            }
            let mayStream = summary?.rootFailure == nil && summary != nil && request.spec.sort == .name &&
                request.spec.grouping == nil && catalog.root.isFileURL
            let outcome = Result { try catalog.snapshot(query: request.spec, cancellation: ticket, firstPage: mayStream ? page : nil) }
            DispatchQueue.main.async {
                guard let self, !ticket.abandoned, self.requestFlag === ticket, self.catalog === catalog,
                      self.revision == request.revision else { return }
                switch outcome {
                case .success(let snapshot):
                    self.pending = Publication(catalog: catalog, snapshot: snapshot, summary: summary, revision: request.revision)
                    self.applyPending()
                case .failure(let error):
                    self.restoreCompleteResults()
                    self.scanState = .failed(error.localizedDescription)
                    self.scheduleRecheck()
                    self.stateHandlers.forEach { $0() }
                }
            }
        }
    }

    // Never drop a deep selection to show a prefix. In that case the old
    // viewport stays usable until its selected IDs have their final positions.
    private func presentFirstPage(_ page: Snapshot) {
        guard queryChanged, !busy, !scrolling, !mapping, pending == nil, firstPage == nil,
              volumeRefreshBlocked?() != true else { return }
        let indexes = selection?() ?? []
        guard indexes.count <= 4 else { return }
        let mapped = page.remap(indexes, from: results)
        guard mapped.count == indexes.count else { return }
        let saved = (revision,results,counts)
        willReplace?()
        results = page
        firstPage = saved
        counts = page.counts
        didReplace?(mapped)
        stateHandlers.forEach { $0() }
    }

    private func restoreCompleteResults() {
        guard let saved = firstPage else { return }
        let mapped = saved.prior.remap(selection?() ?? [], from: results)
        willReplace?()
        results = saved.prior
        counts = saved.counts
        didReplace?(mapped)
    }

    @discardableResult
    func presentForMeasurement(_ catalog: Catalog, _ snapshot: Snapshot, prebuild: Bool = false) -> NamePrebuild? {
        precondition(verification)
        if self.catalog !== catalog {
            abandonScan()
            flag = CancellationFlag()
            query = FileQuery()
            revision &+= 1
            applied = revision
            scrolling = false
        }
        root = catalog.root
        var summary = ScanSummary()
        summary.files = snapshot.count
        finalSummary = summary
        let publication = Publication(catalog: catalog, snapshot: snapshot, summary: summary, revision: revision)
        pending = publication
        applyPending()
        return prebuild ? publication.startNamePrebuild(scan: flag) : nil
    }

    init() {
        let args = CommandLine.arguments
        verification = args.contains("--verify")

        do {
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            dataDir = try IndexService.dataDirectory(arguments: args, cwd: cwd)
            if verification {
                let work = Bundle.main.bundleURL.deletingLastPathComponent()
                guard let dataDir, dataDir.deletingLastPathComponent().path == work.path + "/tmp",
                      !args.contains("--open") else { throw CocoaError(.fileReadNoPermission) }
            }
        } catch {
            FileHandle.standardError.write(Data("--data-dir 需要一个有效的目录路径。\n".utf8))
            exit(2)
        }
        service = IndexService(base: dataDir)
    }

    /// Validate without committing history or disturbing an ongoing scan.
    func go(to input: String) async -> String? {
        let epoch = rootEpoch
        let base = root?.isFileURL == true ? root : nil
        let result = await Task.detached { () -> Result<URL, Error>? in
            FileProbe.run { Result {
                let path = (input as NSString).expandingTildeInPath
                guard !path.isEmpty else { throw CocoaError(.fileReadInvalidFileName) }
                let url = URL(fileURLWithPath: path, isDirectory: true, relativeTo: base).absoluteURL
                var info = stat()
                guard stat(url.path, &info) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
                return url
            } }
        }.value
        guard epoch == rootEpoch else { return nil }
        guard let result else { return "文件夹响应超时，请检查网络连接后重试。" }
        switch result {
        case .success(let url):
            if root?.path != url.path || !hasSummary && !isScanning { open(url) }
            return nil
        case .failure(let error):
            if isDenied(error) { return "无权限访问此文件夹。\n" + permissionHint }
            if (error as NSError).code == ENOTDIR { return "该路径指向文件，请选择文件夹。" }
            return "文件夹不存在或路径无效，请检查输入。"
        }
    }

    func onFilesReset(_ handler: @escaping () -> Void) { resetHandlers.append(handler) }
    func onScanStateChanged(_ handler: @escaping () -> Void) { stateHandlers.append(handler) }

    var canBack: Bool { cursor > 0 }
    var canForward: Bool { cursor + 1 < history.count }
    var hasSummary: Bool { if case .finished = scanState { true } else { false } }
    var isScanning: Bool { scanState == .scanning }
    /// 已记下待核对的路径，核对尚未开始。
    var recheckPending: Bool { scheduled != nil || !dirty.empty }
    func back() { if canBack { revisit(cursor - 1) } }
    func forward() { if canForward { revisit(cursor + 1) } }
    /// 有浏览范围时上一级是范围文件夹的上一级：回到根目录时只清除范围，否则打开那个文件夹。
    func up() {
        guard let root, root.isFileURL else { return }
        let folder = query.scopeFolder
        if !folder.isEmpty {
            let parent = Capacity.parent(folder)
            if parent.isEmpty {
                var q = query
                q.scope = nil
                q.scopeDirect = nil
                change(q)
            } else {
                open(root.appendingPathComponent(parent, isDirectory: true))
            }
            return
        }
        if root.path != "/" { open(root.deletingLastPathComponent()) }
    }
    func refresh(automatic:Bool = false) {
        guard let root else { return }
        guard collection != nil, catalog != nil else { start(root); return }
        if !automatic { userAction?() }
        abandonScan(sameCatalog: true)
        flag = CancellationFlag()
        reconciling = true
        started = .now
        scanQuery = ScanQuery(QueryRequest(fileQuery, revision: revision))
        scanState = .scanning
        stateHandlers.forEach { $0() }
        scan(root, epoch: rootEpoch, changes: DirectoryChanges())
    }
    func stopScan() {
        userAction?()
        stopped = true
        if busy { requestFlag.set() }
        scheduled?.cancel()
        scheduled = nil
        dirty = DirectoryChanges()
        watcher?.stop()
        watcher = nil
        flag.set()
    }
    /// 原版“重新读取文件信息”：补读当前分类中图片、视频和音频缺少的信息，并重试读不出的文件；完成后重新查询。
    private(set) var fillingMetadata = false
    private var fillFlag = CancellationFlag()
    func fillMetadata() {
        guard let catalog, !fillingMetadata else { return }
        let spec = fileQuery, epoch = rootEpoch, ticket = CancellationFlag()
        fillFlag = ticket
        fillingMetadata = true
        stateHandlers.forEach { $0() }
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) { Result { try catalog.fillMetadata(spec, ticket) } }.value
            guard let self, fillFlag === ticket else { return }
            fillingMetadata = false
            if rootEpoch == epoch, self.catalog === catalog, !ticket.abandoned {
                if case .failure(let error) = outcome, !(error is CancellationError) {
                    scanState = .failed(error.localizedDescription)
                } else {
                    revision &+= 1
                    pending = nil
                    submit()
                }
            }
            stateHandlers.forEach { $0() }
        }
    }

    func abandonScan(sameCatalog: Bool = false) {
        restoreCompleteResults()
        if !sameCatalog { monitor?.cancel(); monitor = nil; fillFlag.abandon(); fillingMetadata = false }
        watcher?.stop()
        watcher = nil
        watchFailed = false
        scheduled?.cancel()
        scheduled = nil
        dirty = DirectoryChanges()
        progress?.cancel()
        progress = nil
        stopped = false
        earliest = .now
        reconciling = false
        flag.abandon()
        requestFlag.abandon()
        debounce?.cancel()
        debounce = nil
        finalSummary = nil
        pending = nil
        if !sameCatalog { rootEpoch &+= 1 }
    }

    func forgetCollection(_ id: String) {
        let deleted = history.indices.filter { history[$0].url.scheme == "collection" && history[$0].url.lastPathComponent == id }
        for index in deleted.reversed() {
            history.remove(at: index)
            if cursor >= index { cursor -= 1 }
        }
        guard collection == id else { return }
        if cursor >= 0 { revisit(cursor); return }
        abandonScan()
        root = nil
        catalog = nil
        results = Snapshot.empty
        scanState = .idle
        resetHandlers.forEach { $0() }
        stateHandlers.forEach { $0() }
    }

    func openCollection(_ id: String) {
        open(URL(string: "collection://favorites/")!.appendingPathComponent(id, isDirectory: true))
    }

    private var incoming: (media:PreparedMedia, since:UInt64)?
    var advancingMedia: Bool { incoming != nil }

    /// 主线程同一轮更新历史、网格和查看器。监听从预检开始时起算，覆盖装入前的变动。
    func acceptMedia(_ media: PreparedMedia, since: UInt64) {
        service.finishMedia(media,adopt:true)
        incoming = (media,since)
        defer { incoming = nil }
        open(media.publication.catalog.root)
    }

    func open(_ url: URL, initialQuery: FileQuery? = nil) {
        let url = url.absoluteURL
        if root != url {
            rememberVisit()
            selectedChild = ordinary && root?.deletingLastPathComponent() == url ? root : nil
            // 浏览范围相对于原来的根目录，换文件夹时清除。
            if query.scoped {
                query.scope = nil
                query.scopeDirect = nil
                revision &+= 1
            }
            history.removeSubrange((cursor+1)..<history.count)
            history.append(Visit(url: url))
            if history.count > 100 { history.removeFirst() }
            cursor = history.count - 1
        }
        if let initialQuery, initialQuery != query {
            query = initialQuery
            selectedChild = nil
            revision &+= 1
        }
        start(url)
    }

    private func start(_ url: URL, remount:MountedVolume? = nil) {
        automaticRestart = remount != nil
        defer { automaticRestart = false }
        remountFrom = automaticRestart ? root : nil
        abandonScan()
        flag = CancellationFlag()
        let epoch = rootEpoch
        watchFailed = false
        if let remount {
            originalVolume = remount
            if history.indices.contains(cursor) { history[cursor].url = url }
        } else if root != url {
            originalVolume = nil
            originalRelative = nil
        }
        disconnected = false
        root = url
        pending = nil
        scrolling = false
        catalog = nil
        results = Snapshot.empty
        counts = QueryCounts(total: 0)
        applied = revision
        scanQuery = ScanQuery(QueryRequest(fileQuery, revision: revision))
        scanState = .scanning
        resetHandlers.forEach { $0() }
        let since = incoming?.since
        if let prepared = incoming?.media.publication {
            // 预检是独立的一次性查询。主线程已核对原目录、选中项与查询条件，
            // 此处要用切换后的版本号发布，否则新结果会被误认为仍在等待查询。
            let current = Publication(catalog:prepared.catalog,snapshot:prepared.snapshot,
                                      summary:prepared.summary,revision:revision)
            finalSummary = current.summary
            apply(current,selection:[])
        } else { stateHandlers.forEach { $0() } }

        if collection != nil {
            scan(url, epoch: epoch)
            return
        }

        // 不在分页队列上等待远程 stat、卷信息、符号链接解析或 FSEvents 注册。
        monitor = Task { [weak self] in
            var first = true
            while !Task.isCancelled {
                let delay = self?.verification == true ? self?.probeDelay : nil
                let opening = first
                let result = await Task.detached {
                    FileProbe.run(milliseconds:3000,root:true) { () -> (URL,MountedVolume?,Int32) in
                        delay?()
                        var info = stat()
                        guard stat(url.path,&info) == 0 else { return (url,nil,errno) }
                        let real = opening ? url.resolvingSymlinksInPath() : url
                        return (real,try? MountedVolume(real),0)
                    }
                }.value
                guard let self, self.rootEpoch == epoch, !Task.isCancelled else { return }
                guard let (real,volume,error) = result else {
                    self.disconnect(timeout:true)
                    return
                }
                if let original = self.originalVolume,
                   volume?.key != original.key || volume?.root != original.root {
                    if error == EACCES || error == EPERM {
                        if first { self.scan(url,epoch:epoch) }
                        return
                    }
                    // 挂载仍在但子目录消失时，不能把同卷其他目录的收藏一并标离线。
                    let work = self.verification ? self.dataDir?.deletingLastPathComponent().deletingLastPathComponent() : nil
                    let mounted = await Task.detached {
                        VolumeLookup(verificationRoot:work).mountPaths.contains(original.root)
                    }.value
                    guard self.rootEpoch == epoch, !Task.isCancelled else { return }
                    if mounted && error == ENOENT {
                        self.disconnect(timeout:false, markVolume:false, reason:"文件夹已移动或不可用，请重新选择。")
                    } else {
                        self.disconnect(timeout:false, markVolume:!mounted || volume != nil)
                    }
                    return
                }
                if first {
                    first = false
                    if volume == nil && error != ENOENT && error != EACCES && error != EPERM {
                        self.disconnect(timeout:false)
                        return
                    }
                    self.originalVolume = volume
                    self.originalRelative = try? volume?.relative(real)
                    self.listen(real,url:url,epoch:epoch,since:since)
                }
                guard let volume, volume.network || (volume.root.path != "/" && volume.root.path != "/System/Volumes/Data") || delay != nil else { return }
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
            }
        }
    }

    private func listen(_ real: URL, url: URL, epoch: UInt64, since:UInt64?) {
        if stopped {
            if since == nil { scan(url,epoch:epoch) }
            return
        }
        let scope = scanScope(query)
        let listener = RootWatcher(root:real,scope:scope,since:since) { [weak self] path,directory,full in
            guard let self, self.rootEpoch == epoch, !self.stopped else { return }
            self.dirty.include(path,directory:directory,dropped:full,scope:scope)
            if self.reconciling { self.eventsDuringRecheck += 1 }
            self.scheduleRecheck()
        }
        watcher = listener
        let registered = CancellationFlag()
        let fallback = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
            guard let self, self.rootEpoch == epoch else { return }
            guard !registered.isSet else { return }
            registered.set()
            self.watcher = nil
            listener.stop()
            self.watchFailed = true
            if since == nil { self.scan(url,epoch:epoch) }
            else { self.stateHandlers.forEach { $0() } }
        }
        listener.start { [weak self] ok in
            fallback.cancel()
            guard let self, self.rootEpoch == epoch, !registered.isSet else { return }
            registered.set()
            self.watchFailed = !ok
            if since == nil { self.scan(url,epoch:epoch) }
            else if !ok { self.stateHandlers.forEach { $0() } }
        }
    }

    private func disconnect(timeout: Bool, markVolume: Bool = true, reason: String? = nil) {
        let blocked = busy || queryChanged
        rememberPosition?()
        abandonScan()
        if blocked && (originalVolume?.network == true || (verification && probeDelay != nil)) && retiring < 3 {
            // 不能让挂起的 SMB 调用挡住下一次打开。旧写入器只持有自己的临时库，
            // 系统调用归还后按原队列清理。限制未归还的写入器数量。
            retiring += 1
            service.shutdown { [weak self] in
                DispatchQueue.main.async { self?.retiring -= 1 }
            }
            service = IndexService(base:dataDir)
            queries = DispatchQueue(label:"FolderLens.Query",qos:.userInitiated)
        }
        disconnected = true
        scrolling = false
        traceVolume("断开 \(originalVolume?.key ?? "nil")")
        catalog = nil
        results = Snapshot.empty
        scanState = .failed(reason ?? ((timeout ? "卷响应超时，暂时不可用。" : "卷已断开或不可用。") + "重新连接后会自动恢复，也可按 ⌘R 刷新。"))
        resetHandlers.forEach { $0() }
        stateHandlers.forEach { $0() }
        if markVolume, let key = originalVolume?.key, let library {
            let epoch = rootEpoch
            Task { [weak self] in
                do {
                    guard let service = self?.service else { return }
                    try await service.volumeWork {
                        try library.markOffline(key,reason:timeout ? "暂时不可用" : "卷离线")
                    }
                    if self?.rootEpoch == epoch { self?.offlineUpdated?() }
                } catch {
                    guard let self, self.rootEpoch == epoch else { return }
                    self.scanState = .failed("卷不可用，收藏状态更新失败：" + error.localizedDescription)
                    self.stateHandlers.forEach { $0() }
                }
            }
        }
    }
    var offlineUpdated: (() -> Void)?

    // 在上一次完成后至少休息一秒和四倍核对耗时，期间合并事件。
    func filesChanged(_ files: [ScannedFile]) {
        if stopped || collection != nil { refresh(); return }
        for file in files { dirty.include(file.relativePath,directory:false,dropped:false,scope:scanScope(query)) }
        scheduleRecheck()
    }

    /// 拷贝、移动等文件操作后，按相对根目录的路径核对变化的位置。
    func pathsChanged(_ paths: [(path: String, directory: Bool)]) {
        if stopped || collection != nil { refresh(); return }
        for entry in paths { dirty.include(entry.path, directory: entry.directory, dropped: false, scope: scanScope(query)) }
        scheduleRecheck()
    }

    private func scheduleRecheck() {
        guard !stopped, !dirty.empty, !busy, scheduled == nil else { return }
        let deadline = max(earliest, .now + .milliseconds(220))
        scheduled = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let root else { return }
            scheduled = nil
            guard !stopped, !dirty.empty, !busy else { return }
            let batch = dirty
            dirty = DirectoryChanges()
            flag.abandon()
            flag = CancellationFlag()
            requestFlag.abandon()
            finalSummary = nil
            pending = nil
            reconciling = true
            started = .now
            if verification { recheckStarts.append(ProcessInfo.processInfo.systemUptime) }
            reconciliations += 1
            scanQuery = ScanQuery(QueryRequest(fileQuery, revision: revision))
            progress = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.reconciling, self.finalSummary == nil else { return }
                self.scanState = .scanning
                self.stateHandlers.forEach { $0() }
            }
            scan(root, epoch: rootEpoch, changes: batch)
        }
    }

    private func finishRecheck() {
        guard reconciling else { return }
        progress?.cancel()
        progress = nil
        let elapsed = ContinuousClock.now - started
        let parts = elapsed.components
        recheckMs = Double(parts.seconds)*1000 + Double(parts.attoseconds)/1e15
        earliest = .now + max(.seconds(1), elapsed * 4)
        reconciling = false
    }

    private func scan(_ url: URL, epoch: UInt64, changes: DirectoryChanges? = nil) {
        let token = flag
        if verification { scanStarts += 1 }
        let oldRoot = remountFrom
        remountFrom = nil
        service.scan(root: url, cancellation: token, query: scanQuery, changes: changes, library: library, collection: collection,
                     remountFrom:oldRoot, collectionProbe: verification ? collectionProbe : nil, traversing: verification ? traversalProbe : nil,
                     scope: scanScope(query)) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self, self.rootEpoch == epoch, !token.abandoned else { return }
                switch outcome {
                case .success(let publication):
                    self.catalog = publication.catalog
                    self.finalSummary = publication.summary
                    if publication.summary != nil { self.verified?() }
                    guard publication.revision == self.revision else {
                        if publication.summary != nil && self.debounce == nil { self.submit() }
                        return
                    }
                    self.requestFlag.abandon()
                    self.pending = publication
                    self.applyPending()
                case .failure(let error):
                    self.requestFlag.abandon()
                    self.pending = nil
                    self.finishRecheck()
                    self.scanState = .failed(error.localizedDescription)
                    self.scheduleRecheck()
                    self.stateHandlers.forEach { $0() }
                }
            }
        }
    }

    func setScrolling(_ value: Bool) {
        scrolling = value
        applyPending()
    }

    private func applyPending() {
        guard !scrolling, !mapping, let update = pending else { return }
        let indexes = selection?() ?? []
        let old = results
        let next = update.summary?.rootFailure == nil ? update.snapshot : Snapshot.empty
        if showingFirstPage && selectAfterSort && update.revision == revision {
            apply(update, selection: IndexSet(integersIn: 0..<next.count))
            return
        }
        if indexes.count <= 4 {
            apply(update, selection: next.remap(indexes, from: old))
            return
        }
        // A large selection can require scanning a million IDs. Keep the old
        // viewport live and discard the mapping if any of its inputs changed.
        mapping = true
        let ticket = publicationTicket
        Task { [weak self] in
            let mapped = await Task.detached { next.remap(indexes, from: old) }.value
            guard let self else { return }
            self.mapping = false
            guard ticket == self.publicationTicket, !self.scrolling, self.selection?() == indexes else {
                self.applyPending()
                return
            }
            self.apply(update, selection: mapped)
        }
    }

    private func apply(_ update: Publication, selection: IndexSet) {
        pending = nil
        extendingFirstPage = showingFirstPage && update.revision == revision && update.catalog === catalog &&
            update.summary?.rootFailure == nil && update.snapshot.count > results.count &&
            results.ids(in: 0..<results.count) == update.snapshot.ids(in: 0..<results.count)
        willReplace?()
        catalog = update.catalog
        results = update.snapshot
        counts = update.snapshot.counts
        if let summary = update.summary {
            if let reason = summary.rootFailure {
                results = Snapshot.empty
                scanState = .failed(summary.denied.contains("") ? reason + "\n" + permissionHint : reason)
            } else {
                scanState = .finished(summary)
            }
        }
        applied = update.revision
        applyingRecheck = reconciling && update.summary != nil
        didReplace?(selection)
        extendingFirstPage = false
        applyingRecheck = false
        if let summary = update.summary {
            if reconciling { directoriesUpdated?(summary) }
            finishRecheck()
            scheduleRecheck()
        }
        stateHandlers.forEach { $0() }
    }

    func read(_ ids: [Int64], completion: @escaping @MainActor @Sendable ([Int64: ScannedFile]) -> Void) {
        guard let catalog else { return }
        let epoch = rootEpoch
        reader.async { [weak self] in
            let outcome = Result { try catalog.read(ids) }
            DispatchQueue.main.async {
                guard let self, self.rootEpoch == epoch else { return }
                switch outcome {
                case .success(let rows): completion(rows)
                case .failure(let error):
                    self.scanState = .failed(error.localizedDescription)
                    self.scheduleRecheck()
                    self.stateHandlers.forEach { $0() }
                    completion([:])
                }
            }
        }
    }
}

private extension IndexService {
    // 与扫描使用同一串行队列。先完成离线标记，再核验上线文件，避免 SQL 乱序。
    func volumeWork<T:Sendable>(_ body:@escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            whenReady { _ in continuation.resume(with:Result { try body() }) }
        }
    }
}

extension BrowserController {
    func volumesChanged(_ mounts:[String:VolumeEvents.Mount], lost:Set<String>, added:Set<String>) {
        guard !lost.isEmpty || !added.isEmpty else { return }
        traceVolume("移除 \(lost.count) 新增 \(added.count) 离线 \(disconnected)")
        volumeTask?.cancel()
        volumeFlag.abandon()
        if let originalVolume, lost.contains(originalVolume.root.path), !disconnected,
           mounts[originalVolume.root.path] == nil {
            disconnect(timeout:false)
        }
        removedPaths.formUnion(lost)
        mountedPaths.formUnion(added)
        mountedPaths.formIntersection(mounts.keys)
        let paths = mountedPaths, removed = removedPaths
        let token = CancellationFlag(), epoch = rootEpoch, observedRoot = root
        let expected = originalVolume?.key
        volumeFlag = token
        volumeTask = Task { [weak self,service,library,collection] in
            defer {
                // 新批次已接管合并后的路径，只有最后一个任务可以清理。
                if !token.isSet {
                    self?.removedPaths.removeAll()
                    self?.mountedPaths.removeAll()
                }
            }
            do {
                try await Task.sleep(for:.milliseconds(320))
                // 只探测新路径。每次均从字符串构造 URL，避免沿用已卸载卷的资源缓存。
                let delay = self?.verification == true ? self?.remountDelay : nil
                let volumes = await Self.identify(paths,token:token,delay:delay)
                guard !token.isSet else { return }
                let current = self?.catalog
                let (groups,affected) = try await service.volumeWork {
                    guard !token.isSet else { throw CancellationError() }
                    var lostMember = false
                    if collection != nil && !removed.isEmpty {
                        lostMember = try current?.containsFiles(under:removed) == true
                    }
                    let groups = try library?.recover(on:volumes,flag:token) ?? []
                    return (groups,lostMember)
                }
                guard let self, !token.isSet else { return }
                traceVolume("核验 \(epoch) 键 \(volumes.map(\.key)) 原键 \(originalVolume?.key ?? "nil") 忙 \(busy) 滚动 \(scrolling)")
                if !groups.isEmpty { offlineUpdated?() }
                let justDisconnected = disconnected && root == observedRoot && rootEpoch == epoch &+ 1
                guard rootEpoch == epoch || justDisconnected, !stopped, let root else { return }
                let refreshEpoch = rootEpoch
                let match = volumes.first { $0.key == expected && $0.key == originalVolume?.key }
                let refreshGroup = collection.map { affected || groups.contains($0) } ?? false
                guard refreshGroup || match != nil else { return }
                // 任务不持有编辑器，不夺取焦点。用户切换根、手动停止或新事件到达即作废。
                while busy || scrolling || (queryChanged && !disconnected) || volumeRefreshBlocked?() == true {
                    try await Task.sleep(for:.milliseconds(120))
                    guard !token.isSet, rootEpoch == refreshEpoch, !stopped else { return }
                }
                guard !token.isSet, rootEpoch == refreshEpoch, !stopped else { return }
                if refreshGroup {
                    if affected { rememberPosition?() }
                    volumeRefreshes += 1
                    refresh(automatic:true)
                } else if let match, let old = originalVolume {
                    let destination: URL
                    if old.root.path == match.root.path { destination = root }
                    else if removed.contains(old.root.path) || disconnected, let relative = originalRelative {
                        destination = relative.isEmpty ? match.root : match.root.appendingPathComponent(relative,isDirectory:true)
                    } else { return }
                    rememberPosition?()
                    volumeRefreshes += 1
                    traceVolume("重新打开")
                    start(destination,remount:match)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !token.isSet, rootEpoch == epoch else { return }
                self.scanState = .failed("重新核验卷失败：" + error.localizedDescription)
                self.stateHandlers.forEach { $0() }
            }
        }
    }

    nonisolated private static func identify(_ paths:Set<String>,token:CancellationFlag,
                                             delay:(@Sendable () -> Void)?) async -> [MountedVolume] {
        await withTaskGroup(of:MountedVolume?.self) { workers in
            for path in paths {
                workers.addTask {
                    for attempt in 0..<3 {
                        if token.isSet { return nil }
                        let found: MountedVolume? = await withCheckedContinuation { continuation in
                            DispatchQueue.global(qos:.utility).async {
                                let volume = FileProbe.run(token,milliseconds:3000,attachment:true) {
                                    delay?()
                                    return try? MountedVolume(URL(fileURLWithPath:path,isDirectory:true))
                                }
                                continuation.resume(returning:volume ?? nil)
                            }
                        }
                        if let found, found.root.path == path { return found }
                        if attempt < 2 { try? await Task.sleep(for:.milliseconds(400)) }
                    }
                    return nil
                }
            }
            var result = [MountedVolume]()
            for await value in workers { if let value { result.append(value) } }
            return result
        }
    }
}
