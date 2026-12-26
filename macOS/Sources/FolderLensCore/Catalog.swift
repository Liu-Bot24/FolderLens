import Foundation
import GRDB
import Synchronization

public final class Catalog: Sendable {
    private let base: Mutex<URL>
    public var root: URL { base.withLock { $0 } }
    // 同一卷键、同一卷内目录，仅挂载路径变化。写入队列切换后相对路径和 ID 保持不变。
    func remount(at url: URL) { base.withLock { $0 = url } }
    public let url: URL
    let pool: DatabasePool
    let library = Mutex<UserLibrary?>(nil)
    private let order = Mutex(NaturalOrder())

    /// Each catalog belongs to one root and starts at a fresh, unique path.
    public init(root: URL, directory: URL) throws {
        base = Mutex(root)
        url = directory.appendingPathComponent(UUID().uuidString + ".sqlite", isDirectory: false)
        var config = Configuration()
        config.maximumReaderCount = 3
        pool = try DatabasePool(path: url.path, configuration: config)
        try pool.write { db in
            try db.execute(sql: """
                CREATE TABLE pages(id INTEGER PRIMARY KEY, rank INTEGER NOT NULL);
                CREATE INDEX pageOrder ON pages(rank);
                INSERT INTO pages(rank) VALUES (0);
                CREATE TABLE files(
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    path TEXT NOT NULL, matchPath TEXT NOT NULL, parent TEXT NOT NULL, name TEXT NOT NULL,
                    search TEXT NOT NULL, ext TEXT NOT NULL, kind INTEGER NOT NULL,
                    mw REAL,mh REAL,shot REAL,created REAL,milliseconds REAL,rate REAL,vcodec TEXT,acodec TEXT,animated INTEGER,
                    probed INTEGER NOT NULL DEFAULT 0, ready INTEGER NOT NULL DEFAULT 0, size INTEGER, allocated INTEGER, modified REAL, placeholder INTEGER NOT NULL, fingerprint TEXT,
                    present INTEGER NOT NULL DEFAULT 1, seen INTEGER NOT NULL,
                    page INTEGER NOT NULL, slot INTEGER NOT NULL
                );
                \(root.isFileURL ? "CREATE UNIQUE INDEX active ON files(path) WHERE present=1;" :
                    "ALTER TABLE files ADD COLUMN member INTEGER; CREATE UNIQUE INDEX active ON files(member);")
                CREATE INDEX normalizedPath ON files(matchPath) WHERE present=1;
                CREATE INDEX directory ON files(parent,seen) WHERE present=1;
                CREATE INDEX naturalOrder ON files(page,slot,id,kind) WHERE present=1;
                CREATE INDEX extension ON files(ext) WHERE present=1;
                CREATE TABLE nameLayout(distinctNames INTEGER PRIMARY KEY);
                """)
        }
    }

    public static func searchKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    func knownTracks(_ candidates: [ScannedFile]) throws -> [String: FileKind] {
        try pool.read { db in
            let query = try db.cachedStatement(sql: """
                SELECT kind FROM files WHERE path=? AND present=1 AND probed=1 AND placeholder=0
                    AND size=? AND modified=?
                """)
            var known = [String: FileKind]()
            for file in candidates {
                guard let bytes = file.byteSize, let modified = file.modified,
                      let raw = try UInt8.fetchOne(query, arguments: [file.relativePath, bytes, modified.timeIntervalSince1970])
                else { continue }
                known[file.relativePath] = FileKind(rawValue: raw)
            }
            return known
        }
    }

    package func store(_ files: [ScannedFile], generation: Int64, profile: ScanProfile? = nil,
                       probed: Set<String> = []) throws {
        try order.withLock { order in
            var next = order
            try pool.write { db in
                let start = profile?.tick()
                let positions = try next.plan(files, in: db)
                profile?.add("naturalOrder", since: start)
                let collection = !root.isFileURL
                // Path order is already a complete Finder name order until
                // the first different byte sequence. Persist this conservative
                // flag in the same transaction, including during reconciliation.
                if collection || files.contains(where: { !$0.relativePath.utf8.elementsEqual($0.name.utf8) }) {
                    try db.execute(sql: "INSERT OR IGNORE INTO nameLayout VALUES (1)")
                }
                let conflict = collection
                    ? "(member) DO UPDATE SET present=1,path=excluded.path,matchPath=excluded.matchPath,parent=excluded.parent,"
                    : "(path) WHERE present=1 DO UPDATE SET"
                let statement = try db.cachedStatement(sql: """
                    INSERT INTO files(path,matchPath,parent,name,search,ext,kind,size,modified,placeholder,seen,page,slot,probed,fingerprint,allocated\(collection ? ",member" : ""))
                    VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?\(collection ? ",?" : ""))
                    ON CONFLICT\(conflict)
                        fingerprint=excluded.fingerprint,probed=excluded.probed,ready=0,mw=NULL,mh=NULL,created=NULL,shot=NULL,milliseconds=NULL,rate=NULL,vcodec=NULL,acodec=NULL,animated=NULL,
                        kind=excluded.kind,size=excluded.size,allocated=excluded.allocated,modified=excluded.modified,
                        placeholder=excluded.placeholder,seen=excluded.seen,page=excluded.page,slot=excluded.slot
                    """)
                for (file, position) in zip(files, positions) {
                    var args: StatementArguments = [
                        file.relativePath, file.relativePath.precomposedStringWithCanonicalMapping, file.relativeDirectory, file.name, Self.searchKey(file.name),
                        file.url.pathExtension.lowercased(), Int(file.kind.rawValue), file.byteSize,
                        file.modified?.timeIntervalSince1970, file.placeholder, generation, position.page, position.slot, probed.contains(file.relativePath), file.identity,
                        file.allocatedSize
                    ]
                    if collection {
                        guard let id = file.favoriteID else { throw LibraryError("收藏记录缺少成员标识。") }
                        args += [id]
                    }
                    try statement.execute(arguments:args)
                }
            }
            order = next
        }
    }

    package func reconcile(_ directory: String, generation: Int64) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE files SET present=0 WHERE present=1 AND parent=? AND seen<>?",
                           arguments: [directory, generation])
        }
    }

    /// 已消失的子目录没有 completed 回调。完整遍历后，仅保留无法确认的子树。
    func reconcileMissingDirectories(generation: Int64, summary: ScanSummary) throws {
        let failed = summary.denied.union(summary.errors)
        guard !summary.cancelled, summary.rootFailure == nil, !failed.contains("") else { return }
        try pool.write { db in
            if failed.isEmpty {
                try db.execute(sql: "UPDATE files SET present=0 WHERE present=1 AND seen<>?", arguments: [generation])
                return
            }
            let parents = try String.fetchAll(db, sql: "SELECT DISTINCT parent FROM files WHERE present=1 AND seen<>?",
                                              arguments: [generation])
            for parent in parents {
                var path = parent[...]
                while !path.isEmpty && !failed.contains(String(path)) {
                    path = path.lastIndex(of: "/").map { path[..<$0] } ?? ""
                }
                if path.isEmpty {
                    try db.execute(sql: "UPDATE files SET present=0 WHERE present=1 AND parent=? AND seen<>?",
                                   arguments: [parent, generation])
                }
            }
        }
    }

    public enum Sort: String, Sendable, CaseIterable, Codable {
        case name = "名称", path = "文件路径", format = "格式", size = "大小", modified = "修改时间"
        case width = "宽度", height = "高度", pixels = "像素数", duration = "时长"
        /// 原版只能在详情的“占用空间”列标题上按它排序，工具栏排序菜单不列出。
        case allocated = "占用空间"
        public var toolbar: Bool { self != .allocated }
        /// 原版 BrowserSortOptions：尺寸只用于图片和视频，时长只用于视频和音频。
        public func applies(to category: Category) -> Bool {
            switch self {
            case .width, .height, .pixels: [.all, .media, .images, .videos].contains(category)
            case .duration: [.all, .media, .videos, .audio].contains(category)
            default: true
            }
        }
        /// 需要读取文件内容才能排序。
        package var content: Bool { [.width, .height, .pixels, .duration].contains(self) }
    }

    public func snapshot(sort: Sort = .path, cancellation: CancellationFlag? = nil) throws -> Snapshot {
        var query = FileQuery()
        query.sort = sort
        return try snapshot(query: query, cancellation: cancellation)
    }

    private let names = Mutex(NameKeys())
    private let jpegIndexReady = Atomic(false)
    // Queries use WAL readers independently. Yield idle CPU and disk bandwidth
    // as well as the writer while a foreground query is outstanding.
    private let queries = Atomic<Int>(0)
    var queryActive: Bool { queries.load(ordering: .relaxed) > 0 }

    struct NameBatch {
        let through: Int64
        let complete: Bool
    }

    /// Never publish a fence or high-water mark until GRDB has committed.
    /// Name queries and the idle writer share this lock and the same keys.
    func prebuildNameBatch(_ cancellation: CancellationFlag, limit: Int64) throws -> NameBatch {
        precondition(limit > 0)
        return try names.withLock { keys in
            guard !cancellation.abandoned else { throw CancellationError() }
            var next = keys
            let complete = try pool.write { db in
                guard !cancellation.abandoned else { throw CancellationError() }
                let complete = try next.extend(db, cancellation, limit: limit)
                guard !cancellation.abandoned else { throw CancellationError() }
                return complete
            }
            keys = next
            return NameBatch(through: keys.through, complete: complete)
        }
    }

    public func snapshot(query: FileQuery, cancellation: CancellationFlag? = nil,
                         firstPage: (@Sendable (Snapshot) -> Void)? = nil) throws -> Snapshot {
        queries.wrappingAdd(1, ordering: .relaxed)
        defer { queries.wrappingSubtract(1, ordering: .relaxed) }
        var query = query
        if !root.isFileURL { query.grouping = nil; query.maxLevels = nil; query.scope = nil; query.scopeDirect = nil }
        var paths = FileQuery.GroupPaths()
        if query.filter.usesGroups {
            guard let db = library.withLock({ $0 }) else { throw LibraryError("无法读取收藏条件。") }
            paths = try db.paths(for: root, filter: query.filter, cancellation: cancellation)
        }
        if query.filter.hidePairedRAW == true && !jpegIndexReady.load(ordering:.acquiring) {
            // The catalog is ephemeral. Pay for this partial index only for
            // paired shooting, once across all 128-entry metadata requests.
            try pool.write { db in
                try query.withInterruption(db,cancellation) {
                    try db.execute(sql:"""
                        CREATE INDEX IF NOT EXISTS jpegPair
                        ON files(parent,substr(search,1,length(search)-length(ext)-1))
                        WHERE present=1 AND ext IN ('jpg','jpeg')
                        """)
                }
            }
            jpegIndexReady.store(true,ordering:.releasing)
        }
        try populate(query, cancellation, paths: paths)
        if query.sort == .name {
            // A separate rank for each filename in a flat directory merely
            // duplicates the path ranks. Pin layout, predicates and rows to
            // one read transaction. Collections still need per-location ties.
            if root.isFileURL, let flat = try pool.read({ db -> Snapshot? in
                guard try Self.sharesNameOrder(db) else { return nil }
                var order = query, scope = paths
                order.sort = .path
                (scope.folders,scope.hiddenFolders) = try order.folderScope(db, root: root, cancellation: cancellation)
                var result = try order.run(db, cancellation, paths: scope, firstPage: firstPage)
                result.nameTimings["sharedPathOrder"] = 1
                return result
            }) { return flat }
            // Finish any uncommitted suffix and read the snapshot in the same
            // transaction, so concurrently arriving files cannot lack keys.
            return try names.withLock { keys in
                var next = keys
                let result = try pool.write { db in
                    let profile = ScanProfile()
                    let through = next.through
                    let start = profile.tick()
                    try next.extend(db, cancellation, profile: profile, includeInactive: !root.isFileURL)
                    profile.add("extendMs", since: start)
                    let run = profile.tick()
                    var paths = paths
                    (paths.folders, paths.hiddenFolders) = try query.folderScope(db, root: root, cancellation: cancellation)
                    var result = try query.run(db, cancellation, paths: paths, firstPage: firstPage)
                    profile.add("queryRunMs", since: run)
                    result.nameTimings = profile.times.filter { $0.key.hasSuffix("Ms") }
                    result.nameTimings["startThrough"] = Double(through)
                    result.nameTimings["endThrough"] = Double(next.through)
                    return result
                }
                keys = next
                return result
            }
        }
        return try pool.read { db in
            var paths = paths
            (paths.folders, paths.hiddenFolders) = try query.folderScope(db, root: root, cancellation: cancellation)
            return try query.run(db, cancellation, paths: paths, firstPage: firstPage)
        }
    }

    private static func sharesNameOrder(_ db: Database) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT distinctNames FROM nameLayout") == nil
    }

    func needsNameBuild() throws -> Bool {
        if !root.isFileURL { return true }
        return try pool.read { try !Self.sharesNameOrder($0) }
    }

    public func formats(for query: FileQuery) throws -> [FormatCount] {
        queries.wrappingAdd(1, ordering: .relaxed)
        defer { queries.wrappingSubtract(1, ordering: .relaxed) }
        var scope = query
        if !root.isFileURL { scope.maxLevels = nil; scope.scope = nil; scope.scopeDirect = nil }
        let effective = scope
        return try pool.read { db in
            var paths = FileQuery.GroupPaths()
            (paths.folders, paths.hiddenFolders) = try effective.folderScope(db, root: root, cancellation: nil)
            return try effective.formats(db, paths: paths)
        }
    }

    package func containsFiles(under mounts:Set<String>) throws -> Bool {
        try pool.read { db in
            for path in mounts {
                let prefix = path + "/"
                if try Bool.fetchOne(db,sql:"SELECT EXISTS(SELECT 1 FROM files WHERE present=1 AND substr(path,1,length(?))=?)",
                                     arguments:[prefix,prefix]) == true { return true }
            }
            return false
        }
    }

    public func count(ext: String? = nil) throws -> Int {
        try pool.read { db in
            if let ext {
                return try Int.fetchOne(db, sql: "SELECT count(*) FROM files WHERE present=1 AND ext=?", arguments: [ext])!
            }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM files WHERE present=1")!
        }
    }

    public func read(_ ids: [Int64]) throws -> [Int64: ScannedFile] {
        guard !ids.isEmpty else { return [:] }
        return try pool.read { db in
            var result: [Int64: ScannedFile] = [:]
            let params = Array(repeating: "?", count: ids.count).joined(separator: ",")
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT id,path,name,kind,size,modified,placeholder,fingerprint,allocated FROM files WHERE present=1 AND id IN (\(params))
                """, arguments: StatementArguments(ids))
            while let row = try cursor.next() {
                let path: String = row[1]
                result[row[0]] = ScannedFile(
                    url: path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: false) : root.appendingPathComponent(path, isDirectory: false), relativePath: path, name: row[2],
                    kind: FileKind(rawValue: row[3]) ?? .other, byteSize: row[4],
                    modified: (row[5] as Double?).map(Date.init(timeIntervalSince1970:)), placeholder: row[6], identity: row[7], allocated: row[8])
            }
            return result
        }
    }

    package func matchingPaths(_ paths: [String]) throws -> [String: Int64] {
        try pool.read { db in
            var result = [String: Int64]()
            let statement = try db.makeStatement(sql: "SELECT id FROM files WHERE present=1 AND matchPath=?")
            for path in paths {
                result[path] = try Int64.fetchOne(statement, arguments: [path.precomposedStringWithCanonicalMapping])
            }
            return result
        }
    }

    public var diskBytes: Int {
        ["", "-wal", "-shm"].reduce(0) {
            $0 + ((try? FileManager.default.attributesOfItem(atPath: url.path + $1)[.size] as? Int) ?? 0)
        }
    }

    public func close() throws {
        try pool.close()
        try FileManager.default.removeItem(at: url)
    }
}
