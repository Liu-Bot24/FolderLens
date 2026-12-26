import Foundation
import Synchronization

public struct QueryRequest: Sendable {
    public let spec: FileQuery
    public let revision: UInt64
    public init(_ spec: FileQuery = FileQuery(), revision: UInt64 = 0) {
        self.spec = spec
        self.revision = revision
    }
}

public final class ScanQuery: Sendable {
    private struct Work: Sendable {
        let request: QueryRequest
        let token = CancellationFlag()
        var started = false
    }
    private let work: Mutex<Work>
    public init(_ value: QueryRequest = QueryRequest()) { work = Mutex(Work(request: value)) }

    public func set(_ value: QueryRequest) {
        work.withLock {
            $0.token.abandon()
            $0 = Work(request: value)
        }
    }

    var revision: UInt64 { work.withLock { $0.request.revision } }
    package var started: Bool { work.withLock { $0.started } }

    /// Retry superseded queries even in the final flush. Only abandoning
    /// the root retires this scan, and a stop still publishes its summary.
    func build(scan: CancellationFlag, snapshot: (FileQuery, CancellationFlag) throws -> Snapshot)
        throws -> (Snapshot, UInt64)? {
        while !scan.abandoned {
            let current = work.withLock { $0.started = true; return $0 }
            let flag = CancellationFlag(scan: scan) { scan.abandoned || current.token.abandoned }
            do {
                let result = try snapshot(current.request.spec, flag)
                if !flag.abandoned { return (result, current.request.revision) }
            } catch is CancellationError where flag.abandoned {
                continue
            }
        }
        return nil
    }
}

public struct Publication: Sendable {
    public let catalog: Catalog
    public let snapshot: Snapshot
    public let summary: ScanSummary?
    public let revision: UInt64

    /// Only called by the scan publisher, never by a search or sort.
    package func startNamePrebuild(scan: CancellationFlag) -> NamePrebuild? {
        guard let summary, summary.rootFailure == nil, !scan.abandoned else { return nil }
        return NamePrebuild(catalog: catalog, scan: scan)
    }

    package init(catalog: Catalog, snapshot: Snapshot, summary: ScanSummary?, revision: UInt64) {
        self.catalog = catalog
        self.snapshot = snapshot
        self.summary = summary
        self.revision = revision
    }
}

/// 尚未切换到的相邻目录。索引和最终查询结果一起移交，文件 ID 不跨目录复用。
package struct PreparedMedia: Sendable {
    package let publication: Publication
    package let target: URL
    package let index: Int
    let scope: ScanScope
}

/// One serial writer lane for the single browser. A cancelled job (including
/// its last transaction) retires before even a rapid A → B → A can start.
public final class IndexService: Sendable {
    private let lane = DispatchQueue(label: "FolderLens.Scan", qos: .userInitiated)
    private let runtime: Runtime

    public static func dataDirectory(arguments: [String], cwd: URL) throws -> URL? {
        let options = arguments.indices.filter { arguments[$0] == "--data-dir" }
        guard let i = options.first else {
            if arguments.contains("--verify") { throw CocoaError(.fileNoSuchFile) }
            return nil
        }
        guard options.count == 1, i + 1 < arguments.count, !arguments[i+1].isEmpty,
              !arguments[i+1].hasPrefix("--") else { throw CocoaError(.fileReadInvalidFileName) }
        return URL(fileURLWithPath: arguments[i+1], isDirectory: true, relativeTo: cwd).absoluteURL.standardizedFileURL
    }

    public init(base: URL?) {
        let runtime = Runtime()
        self.runtime = runtime
        lane.async { runtime.start(base: base) }
    }

    public func whenReady(_ completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        lane.async { [runtime] in completion(runtime.directory.map { _ in () }) }
    }

    public func scan(root: URL, cancellation: CancellationFlag, query: ScanQuery = ScanQuery(),
                     deliver: @escaping @Sendable (Result<Publication, Error>) -> Void) {
        scan(root: root, cancellation: cancellation, query: query, changes: nil, deliver: deliver)
    }

    package func scan(root: URL, cancellation: CancellationFlag, query: ScanQuery,
                     changes: DirectoryChanges?, library: UserLibrary? = nil, collection: String? = nil,
                     remountFrom: URL? = nil, collectionProbe: (@Sendable () -> Void)? = nil, traversing: (@Sendable () -> Void)? = nil,
                     scope: ScanScope = ScanScope(),
                     deliver: @escaping @Sendable (Result<Publication, Error>) -> Void) {
        lane.async { [runtime] in
            guard !cancellation.abandoned else { return }
            do {
                // 换了是否扫描隐藏文件时从空目录开始，旧条目不会在核对前短暂出现。
                let catalog = try runtime.catalog(for: root, fresh: (collection != nil && changes == nil) || runtime.scope != scope,
                                                  remountFrom:remountFrom)
                runtime.scope = scope
                catalog.library.withLock { $0 = library }
                if let collection, let library {
                    runtime.generation += 1
                    try Self.browse(collection, library, catalog, cancellation, query, generation: runtime.generation,
                                    refresh: changes != nil, probe: collectionProbe, deliver)
                    return
                }
                runtime.generation += 1
                if changes == nil || changes?.full == true { runtime.inventory = DirectoryInventory() }
                try Self.run(catalog: catalog, generation: runtime.generation, flag: cancellation, query: query,
                             changes: changes, inventory: runtime.inventory, library: library, traversing: traversing, scope: scope) {
                    deliver(.success($0))
                    if $0.summary != nil {
                        runtime.prebuild = $0.startNamePrebuild(scan: cancellation)
                    }
                }
            } catch { if !cancellation.abandoned { deliver(.failure(error)) } }
        }
    }

    /// 只在同一个写队列上检查一层。候选目录的空结果和错误不会替换当前目录。
    package func prepareMedia(root: URL, query: FileQuery, library: UserLibrary?, last: Bool,
                              cancellation: CancellationFlag) async throws -> PreparedMedia? {
        try await withCheckedThrowingContinuation { continuation in
            lane.async { [runtime] in
                continuation.resume(with: Result {
                    guard !cancellation.isSet else { throw CancellationError() }
                    var scope = query.filter.scanScope
                    scope.direct = true
                    let catalog = try Catalog(root:root,directory:runtime.directory.get())
                    var retained = false
                    defer { if !retained { try? catalog.close() } }
                    catalog.library.withLock { $0 = library }
                    var final: Publication?
                    // 候选读取筛选中的收藏关系，但在确认切换前不修改用户收藏。
                    try Self.run(catalog:catalog,generation:1,flag:cancellation,query:ScanQuery(QueryRequest(query)),
                                 scope:scope) { if $0.summary != nil { final = $0 } }
                    guard !cancellation.isSet, let final, let summary = final.summary, !summary.cancelled else {
                        throw CancellationError()
                    }
                    if let failure = summary.rootFailure { throw ReadingError(failure) }
                    guard let url = try FolderBrowsing.mediaEdge(catalog:catalog,files:final.snapshot,last:last),
                          let index = final.snapshot.adjacent(to:last ? final.snapshot.count : -1,
                              direction:last ? .previous : .next,category:.media) else { return nil }
                    retained = true
                    return PreparedMedia(publication:final,target:url,index:index,scope:scope)
                })
            }
        }
    }

    package func finishMedia(_ media: PreparedMedia, adopt: Bool) {
        lane.async { [runtime] in
            if adopt { runtime.accept(media) }
            else { try? media.publication.catalog.close() }
        }
    }

    private static func browse(_ group: String, _ library: UserLibrary, _ catalog: Catalog,
                               _ flag: CancellationFlag, _ query: ScanQuery, generation: Int64, refresh: Bool,
                               probe: (@Sendable () -> Void)?, _ deliver: @Sendable (Result<Publication, Error>) -> Void) throws {
        var summary = ScanSummary()
        var next = ContinuousClock.now
        var revision: UInt64?
        func publish(_ end: Bool) throws {
            let start = ContinuousClock.now
            guard let (snapshot, built) = try query.build(scan: flag, snapshot: {
                try catalog.snapshot(query: $0, cancellation: $1)
            }) else { return }
            if end && flag.isSet { summary.cancelled = true }
            revision = built
            next = .now + max(.milliseconds(250), (ContinuousClock.now - start) * 4)
            deliver(.success(Publication(catalog: catalog, snapshot: snapshot, summary: end ? summary : nil, revision: built)))
            if !end { probe?() }
        }
        try library.verify(group: group, flag: flag) { files, issues in
            summary.unavailable.merge(issues, uniquingKeysWith: +)
            if !files.isEmpty {
                try catalog.storeClassified(files, generation: generation, cancelled: { flag.isSet }) { changed in
                    if !refresh && ((changed && ContinuousClock.now >= next) || revision != query.revision) {
                        try publish(false)
                    }
                }
                summary.files += files.count
            }
        }
        summary.cancelled = flag.isSet
        if refresh && !flag.isSet {
            try catalog.reconcileMissingDirectories(generation: generation, summary: summary)
        }
        try publish(true)
    }

    public func shutdown(_ done: @escaping @Sendable () -> Void) {
        lane.async { [runtime] in
            runtime.stop()
            done()
        }
    }

    static func run(catalog: Catalog, generation: Int64, flag: CancellationFlag, query: ScanQuery = ScanQuery(),
                    changes: DirectoryChanges? = nil, inventory: DirectoryInventory? = nil, library: UserLibrary? = nil,
                    traversing: (@Sendable () -> Void)? = nil, scope: ScanScope = ScanScope(), publish: (Publication) -> Void) throws {
        var failure: Error?
        var revision = query.revision
        var next = ContinuousClock.now
        func rebuild(_ summary: ScanSummary?) throws {
            guard !flag.abandoned else { return }
            let start = ContinuousClock.now
            guard let (snapshot, built) = try query.build(scan: flag, snapshot: {
                try catalog.snapshot(query: $0, cancellation: $1)
            }), !flag.abandoned else { return }
            revision = built
            let cost = ContinuousClock.now - start
            // At most four periodic builds per second. Rest four build times
            // between them to spend at most ~20% of the lane rebuilding.
            next = .now + max(.milliseconds(250), cost * 4)
            var final = summary
            if flag.isSet { final?.cancelled = true }
            publish(Publication(catalog: catalog, snapshot: snapshot, summary: final, revision: built))
        }
        func checkQuery() {
            guard failure == nil, !flag.isSet, query.revision != revision else { return }
            do { try rebuild(nil) } catch { failure = error }
        }
        DirectoryScanner.run(root: catalog.root, batchSize: 512, flushInterval: .milliseconds(100),
            isCancelled: { flag.isSet || failure != nil },
            emit: { event in
                guard failure == nil, !flag.abandoned else { return }
                do {
                    switch event {
                    case .files(let files):
                        try catalog.storeClassified(files, generation: generation, cancelled: { flag.isSet }) { changed in
                            if !flag.isSet && ((changed && changes == nil && ContinuousClock.now >= next) || query.revision != revision) {
                                try rebuild(nil)
                            }
                        }
                    case .directoryFailed: checkQuery()
                    case .finished(var summary):
                        if generation > 1 && !flag.isSet && (changes == nil || changes?.full == true) {
                            try catalog.reconcileMissingDirectories(generation: generation, summary: summary)
                        }
                        if changes != nil { summary.files = try catalog.count() }
                        if !flag.isSet, !summary.cancelled, summary.rootFailure == nil {
                            do {
                                var checked = changes
                                if scope.direct {
                                    checked = DirectoryChanges()
                                    checked?.include("",directory:false,dropped:false,scope:scope)
                                }
                                try library?.verify(group: nil, root: catalog.root, changes: checked,
                                                    failed: summary.denied.union(summary.errors), flag: flag) { _, _ in }
                            } catch {
                                summary.unavailable["收藏核验失败：" + error.localizedDescription] = 1
                            }
                        }
                        try rebuild(summary)
                    }
                } catch { failure = error }
            }, completed: { directory in
                guard failure == nil && !flag.isSet else { return }
                do { try catalog.reconcile(directory, generation: generation); checkQuery() }
                catch { failure = error }
            }, sortEntries: false, excluding: catalog.url.deletingLastPathComponent(),
            abandoned: { flag.abandoned }, pulse: checkQuery, changes: changes, inventory: inventory, traversing: traversing,
            scope: scope)
        if let failure { throw failure }
    }

    /// All mutable state is confined to lane. A per-process directory avoids
    /// touching a second running instance's WAL during crash recovery.
    private final class Runtime: @unchecked Sendable {
        var generation: Int64 = 0
        var scope = ScanScope()
        var inventory = DirectoryInventory()
        private var current: Catalog?
        var prebuild: NamePrebuild?
        var directory: Result<URL, Error>!

        func start(base: URL?) {
            directory = Result {
                let fm = FileManager.default
                let base = base ?? fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.liu-bot24.folderlens", isDirectory: true)
                var ancestor = base
                while !fm.fileExists(atPath: ancestor.path), ancestor.path != "/" {
                    ancestor = ancestor.deletingLastPathComponent()
                }
                guard try ancestor.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try fm.createDirectory(at: base, withIntermediateDirectories: true)
                for item in try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) {
                    let parts = item.lastPathComponent.split(separator: "-")
                    guard parts.count == 7, parts[0] == "FolderLensRuntime",
                          let pid = Int32(parts[1]), pid > 0,
                          UUID(uuidString: parts.dropFirst(2).joined(separator: "-")) != nil else { continue }
                    if kill(pid, 0) == -1 && errno == ESRCH {
                        try? fm.removeItem(at: item)
                    }
                }
                let folder = base.appendingPathComponent("FolderLensRuntime-\(getpid())-\(UUID())", isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            }
        }

        func catalog(for root: URL, fresh: Bool, remountFrom:URL?) throws -> Catalog {
            // Also retire a stopped scan's job when reusing the same catalog.
            prebuild?.abandon()
            prebuild = nil
            if !fresh, let current, current.root == remountFrom { current.remount(at:root) }
            if !fresh, let current, current.root == root { return current }
            let old = current
            current = nil
            try old?.close()
            let catalog = try Catalog(root: root, directory: directory.get())
            current = catalog
            return catalog
        }

        func accept(_ media: PreparedMedia) {
            prebuild?.abandon()
            prebuild = nil
            let previous = current
            current = media.publication.catalog
            generation = 1
            inventory = DirectoryInventory()
            scope = media.scope
            try? previous?.close()
        }

        func stop() {
            prebuild?.abandon()
            prebuild = nil
            try? current?.close()
            if let folder = try? directory.get() { try? FileManager.default.removeItem(at: folder) }
        }
    }
}
