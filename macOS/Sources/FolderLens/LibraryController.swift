import AppKit
import FolderLensCore

struct SavedBrowser: Codable, Sendable {
    var directory: URL?
    var collection: String?
    var query: FileQuery
    let details: Bool
    var selection = [Bookmark]()
    var anchor: Bookmark?
    var offset: Double = 0
    var reading: Reading?

    /// 原版 PreviewBookmark：文本和 Markdown 的阅读位置。文件大小、修改时间或类型变了就不恢复。
    struct Reading: Codable, Sendable {
        let file: Bookmark
        let offset: Int64
        let codec: String?
        let scroll: Double
        let rendered: Bool

        init(_ item: ScannedFile, _ state: ReaderPane.Resume) throws {
            file = try Bookmark(item)
            offset = state.offset
            codec = state.codec?.rawValue
            scroll = state.scroll
            rendered = state.rendered
        }

        var resume: ReaderPane.Resume {
            let choice = codec.flatMap(TextCodec.init(rawValue:))
            return ReaderPane.Resume(offset: max(0, offset), codec: choice == .auto ? nil : choice,
                                     scroll: scroll.isFinite ? max(0, scroll) : 0, rendered: rendered)
        }
    }

    struct Bookmark: Codable, Sendable {
        let volume: String?
        let path: String
        let size: Int64?
        let modified: Date?
        let kind: FileKind

        init(_ file: ScannedFile) throws {
            let location = file.relativePath.hasPrefix("/") ? try FavoriteLocation(url: file.url) : nil
            volume = location?.volume
            path = location?.path ?? file.relativePath
            size = file.byteSize
            modified = file.modified
            kind = file.kind
        }

        func matches(_ item: ScannedFile) -> Bool {
            guard let size, let modified, let current = item.modified else { return false }
            return item.byteSize == size && abs(current.timeIntervalSince(modified)) < 0.000001 && kind == item.kind
        }
    }
}

struct FileSelection: Sendable {
    let catalog: Catalog
    let results: any Results
    let indexes: IndexSet

    func files() throws -> [ScannedFile] {
        var output = [ScannedFile]()
        for range in indexes.rangeView {
            for start in stride(from: range.lowerBound, to: range.upperBound, by: 512) {
                let ids = Array(results.ids(in: start..<min(start + 512, range.upperBound)))
                let page = try catalog.read(ids)
                guard page.count == ids.count else { throw LibraryError("文件已变化，请重新选择。") }
                output += ids.compactMap { page[$0] }
            }
        }
        return output
    }
}

@MainActor
final class LibraryController: NSObject {
    unowned let host: MainWindowController
    var browser: BrowserController { host.browser }
    var grid: GridViewController { host.grid }
    let menu = NSMenu(title: "收藏")
    private let queue = DispatchQueue(label: "FolderLens.Library", qos: .userInitiated)
    private(set) var items = LibraryContents()
    private(set) var notice: String?
    /// 原版 lastCollectionTargets 与 quickCollectionUsed：最近一次在“收藏所选文件”中加入的收藏夹，
    /// 以及星标是否已经用过。星标第一次使用时打开对话框，之后直接收藏到这些收藏夹。
    var quickTargets: [String] = []
    var quickUsed = false
    /// 验证时代替模态对话框：返回勾选的收藏夹、新收藏夹名称和是否移除。
    var collectChoice: (([String]) -> (groups: Set<String>, name: String?, remove: Bool)?)?
    var deletedCurrent = false
    // Finder borrows this window. On a cold start leave the previous session in the database.
    struct ExternalImageSession {
        let previous: SavedBrowser?
    }
    var externalImageSession: ExternalImageSession?
    private var stars: [String: Set<String>] = [:]
    private var starFlag = CancellationFlag()
    private var starRevision = 0
    private(set) var starLoads = 0
    private(set) var starReady = false
    var restoreProbe: (() async throws -> Void)?
    private var ticket = 0
    private var pending: (Int, SavedBrowser)?
    private var inventoryRevision = 0
    private(set) var restoring = false

    init(_ host: MainWindowController) {
        self.host = host
        super.init()
        browser.captureVisit = { [weak self] in
            guard let self, var state = session else { return nil }
            // 只存已加载的路径，不持有旧结果或运行库。收藏卷身份解析不能在主线程执行。
            if browser.collection == nil && !browser.queryChanged {
                if let file = grid.historyFile(grid.previewID), let mark = try? SavedBrowser.Bookmark(file) {
                    state.selection = [mark]
                    if let resume = host.viewer.reader.state(for: file) {
                        state.reading = try? SavedBrowser.Reading(file, resume)
                    }
                }
                if let first = grid.firstVisible, let file = grid.historyFile(browser.results.id(at:first)) {
                    state.anchor = try? SavedBrowser.Bookmark(file)
                    state.offset = grid.visibleOffset
                }
            }
            return state
        }
        browser.restoreVisit = { [weak self] state in self?.restoreControls(state) }
        browser.userAction = { [weak self] in
            self?.grid.forgetVolumePosition()
            self?.cancel()
        }
        browser.onFilesReset { [weak self] in
            self?.cancel()
            self?.starFlag.abandon()
            self?.stars.removeAll()
            self?.starReady = false
        }
        browser.volumeRefreshBlocked = { [weak host] in
            guard let host else { return true }
            return host.viewing || host.exitingViewer || host.transitioning || host.edits.busy || host.edits.field != nil
        }
        browser.offlineUpdated = { [weak self] in self?.refresh() }
        browser.verified = { [weak self] in
            self?.refresh()
            self?.loadStars()
        }
        browser.onScanStateChanged { [weak self] in self?.resume() }
        grid.libraryUI = self
    }

    func loadStars() {
        starFlag.abandon()
        guard let root = browser.root, root.isFileURL, let db = browser.library else { return }
        let flag = CancellationFlag()
        starFlag = flag
        let revision = starRevision
        starLoads += 1
        Task {
            let result = await Task.detached { Result { try db.starMap(root, flag: flag) } }.value
            guard !flag.abandoned else { return }
            guard revision == starRevision else { loadStars(); return }
            switch result {
            case .success(let map):
                stars = map
                starReady = true
                grid.refreshStars()
            case .failure(let error): report(error.localizedDescription)
            }
        }
    }

    func memberships(_ path: String) -> Set<String> { stars[path] ?? [] }

    func updateStars(_ paths: [String], groups: Set<String>, remove: Bool) {
        starRevision += 1
        for path in paths {
            if remove {
                stars[path]?.subtract(groups)
                if stars[path]?.isEmpty == true { stars[path] = nil }
            } else { stars[path, default: []].formUnion(groups) }
        }
        grid.refreshStars()
    }

    func cancel() {
        ticket &+= 1
        pending = nil
        restoring = false
    }

    func report(_ text: String) {
        notice = text
        if browser.verification { return }
        let alert = NSAlert()
        alert.messageText = "FolderLens"
        alert.informativeText = text
        if let window = host.window, window.isVisible { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    func run(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await operation() }
            catch { report(error.localizedDescription) }
        }
    }

    func work<T: Sendable>(_ operation: @escaping @Sendable (UserLibrary) throws -> T) async throws -> T {
        guard let db = browser.library else { throw LibraryError("用户数据库不可用。") }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try operation(db) }) }
        }
    }

    func start(_ contents: LibraryContents, session: SavedBrowser?) {
        update(contents)
        if let backup = browser.library?.recovered {
            report("用户数据库损坏，原文件已保留在 \(backup.path)。已创建新的数据库。")
        }
        if let session {
            if let id = session.collection, !contents.groups.contains(where: { $0.id == id }) {
                deletedCurrent = true
                run { [self] in try await work { try $0.clearSession() } }
            }
            apply(session)
        }
    }

    func refresh() {
        inventoryRevision += 1
        let revision = inventoryRevision
        run { [self] in
            let contents = try await work { try $0.contents() }
            if revision == inventoryRevision { update(contents) }
        }
    }

    private func update(_ contents: LibraryContents) {
        let deleted = Set(items.groups.map(\.id)).subtracting(contents.groups.map(\.id))
        if !deleted.isEmpty {
            updateStars(Array(stars.keys), groups: deleted, remove: true)
        }
        let menuChanged = menu.items.isEmpty || items.groups != contents.groups || items.views != contents.views
        items = contents
        browser.groups = contents.groups
        if !deleted.isEmpty {
            var query = browser.query
            query.filter.restrictGroups(contents.groups)
            browser.change(query)
            host.popover.close()
            host.syncControls()
        }
        if menuChanged { rebuildMenu() }
        host.tree.libraryChanged(self)
        host.updateTitle()
        grid.refreshStars()
    }

    var session: SavedBrowser? {
        guard let root = browser.root else { return nil }
        return SavedBrowser(directory: root.isFileURL ? root : nil, collection: browser.collection,
                            query: browser.query, details: grid.details)
    }

    func finish(_ done: @escaping @MainActor @Sendable () -> Void) {
        let state = externalImageSession.map { $0.previous } ?? session
        let clear = externalImageSession == nil && deletedCurrent
        let db = browser.library
        queue.async { [weak self] in
            let result = Result {
                if let state, let db { try db.save(JSONEncoder().encode(state)) }
                else if let db, clear { try db.clearSession() }
            }
            DispatchQueue.main.async { [weak self] in
                if case .failure(let error) = result, let self, !self.browser.verification {
                    let alert = NSAlert()
                    alert.messageText = "未能保存上次会话"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
                done()
            }
        }
    }

    func selection(_ indexes: IndexSet) throws -> FileSelection {
        guard let catalog = browser.catalog else { throw LibraryError("请等待文件列表加载。") }
        return FileSelection(catalog: catalog, results: browser.results, indexes: indexes)
    }

    func save(_ name: String, replacing: String? = nil) async throws {
        guard var state = session, !browser.queryChanged else { throw LibraryError("请先打开文件夹或等待搜索完成。") }
        let selected = try selection(IndexSet(grid.selected.prefix(UserLibrary.bookmarkLimit)))
        let anchor = try selection(grid.firstVisible.map { IndexSet(integer: $0) } ?? [])
        state.offset = grid.visibleOffset
        let reading = grid.historyFile(grid.previewID).flatMap { file in
            host.viewer.reader.state(for: file).map { (file, $0) }
        }
        try await work { [state] db in
            var copy = state
            copy.selection = try selected.files().map(SavedBrowser.Bookmark.init)
            copy.anchor = try anchor.files().first.map(SavedBrowser.Bookmark.init)
            copy.reading = try reading.map { try SavedBrowser.Reading($0.0, $0.1) }
            try db.save(JSONEncoder().encode(copy), name: name, replacing: replacing)
        }
        refresh()
    }

    func openView(_ id: String) {
        cancel()
        let generation = ticket
        restoring = true
        restoreTask(generation) { [self] in
            let state = try await work { db in
                guard let data = try db.load(id) else { throw LibraryError("视图已删除。") }
                return try JSONDecoder().decode(SavedBrowser.self, from: data)
            }
            if generation == ticket { restoring = false; apply(state) }
        }
    }

    func apply(_ saved: SavedBrowser) {
        host.viewer.pendingReading = nil
        var state = saved
        state.query.filter.restrictGroups(items.groups)
        if let id = state.collection, !items.groups.contains(where: { $0.id == id }) {
            report("原收藏夹已删除，请选择其他位置。")
            return
        }
        if let url = state.directory {
            guard url.isFileURL else { report("保存的位置无效。"); return }
            if let base = browser.library?.verificationRoot, !url.path.hasPrefix(base.path + "/") {
                report("超出验证范围。")
                return
            }
            browser.open(url,initialQuery:state.query)
        } else if let id = state.collection { browser.openCollection(id) }
        else { report("无法恢复位置。"); return }
        browser.change(state.query)
        restoreControls(state)
    }

    private func restoreControls(_ state: SavedBrowser) {
        host.searchItem.searchField.stringValue = browser.query.search
        host.viewChoices[state.query.category] = state.details
        grid.switchView(details: state.details)
        host.syncControls()
        if !state.selection.isEmpty || state.anchor != nil || state.reading != nil {
            pending = (ticket, state)
            restoring = true
        }
    }

    private func restoreTask(_ generation: Int, _ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            guard generation == ticket else { return }
            do { try await operation() }
            catch {
                guard generation == ticket else { return }
                restoring = false
                report(error.localizedDescription)
            }
        }
    }

    private func resume() {
        guard let (generation, state) = pending, !browser.isScanning, !browser.queryChanged else { return }
        pending = nil
        guard case .finished(let summary) = browser.scanState, !summary.cancelled,
              let catalog = browser.catalog else { restoring = false; return }
        let results = browser.results
        let version = browser.resultsRevision
        restoreTask(generation) { [self] in
            if browser.verification { try await restoreProbe?() }
            let restored = try await work { db -> (IndexSet, Int?, Int64?) in
                var lookup = VolumeLookup(verificationRoot: db.verificationRoot)
                var matches = Set<Int64>()
                var anchor: Int64?
                var reading: Int64?
                var marks = state.selection
                let anchorIndex = state.anchor.map { _ in marks.count }
                if let first = state.anchor { marks.append(first) }
                let readingIndex = state.reading.map { _ in marks.count }
                if let mark = state.reading { marks.append(mark.file) }
                for offset in stride(from: 0, to: marks.count, by: 512) {
                    let batch = marks[offset..<min(offset + 512, marks.count)]
                    var paths: [Int: String] = [:]
                    for i in batch.indices {
                        let mark = batch[i]
                        if let uuid = mark.volume {
                            paths[i] = lookup.resolve(uuid, relative: mark.path)?.appendingPathComponent(mark.path, isDirectory: false).path
                        } else { paths[i] = mark.path }
                    }
                    let ids = try catalog.matchingPaths(Array(paths.values))
                    let files = try catalog.read(Array(ids.values))
                    for (index, path) in paths {
                        guard let id = ids[path], let item = files[id], marks[index].matches(item) else { continue }
                        if index == anchorIndex { anchor = id }
                        else if index == readingIndex { reading = id }
                        else { matches.insert(id) }
                    }
                }
                var indexes = IndexSet()
                for (index, id) in results.ids(in: 0..<results.count).enumerated() where matches.contains(id) {
                    indexes.insert(index)
                }
                return (indexes, anchor.flatMap(results.index), reading)
            }
            guard ticket == generation else { return }
            guard browser.resultsRevision == version else {
                pending = (generation, state)
                resume()
                return
            }
            restoring = false
            grid.restore(restored.0, first: restored.1, offset: state.offset)
            if let id = restored.2, let mark = state.reading {
                host.viewer.pendingReading = (ObjectIdentifier(catalog), id, mark)
            }
        }
    }
}
