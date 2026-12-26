import Foundation
import GRDB

package struct LibraryItem: Sendable, Equatable {
    package let id, name: String
}

package struct FavoriteLink: Sendable, Equatable {
    package let id: Int64
    package let group: String
    package let location: FavoriteLocation
    package let issue: String?
}

package struct LibraryContents: Sendable {
    package var groups: [LibraryItem] = []
    package var views: [LibraryItem] = []
    package var unresolved: [FavoriteLink] = []
    package init() {}
}

/// 由后台队列调用。磁盘枚举和文件核验不占用数据库连接。
package final class UserLibrary: Sendable {
    private let db: DatabaseQueue
    package let directory: URL
    package let recovered: URL?
    package let verificationRoot: URL?
    package static let batchSize = 64
    package static let fileLimit = 4096
    package static let bookmarkLimit = 256

    package init(base: URL?, verificationRoot: URL? = nil) throws {
        let fm = FileManager.default
        let folder = base ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.liu-bot24.folderlens", isDirectory: true)
        directory = folder
        self.verificationRoot = verificationRoot
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        guard try folder.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw LibraryError("请使用本机磁盘保存用户数据。")
        }
        let file = folder.appendingPathComponent("user.sqlite", isDirectory: false)
        do {
            db = try Self.connect(file)
            recovered = nil
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB {
            let backup = folder.appendingPathComponent("损坏的用户数据-\(UUID())", isDirectory: true)
            try fm.createDirectory(at: backup, withIntermediateDirectories: false)
            for suffix in ["-wal", "-shm", "-journal", ""] {
                let part = URL(fileURLWithPath: file.path + suffix, isDirectory: false)
                if suffix.isEmpty || fm.fileExists(atPath: part.path) {
                    try fm.moveItem(at: part, to: backup.appendingPathComponent(part.lastPathComponent))
                }
            }
            recovered = backup
            db = try Self.connect(file)
        }
    }

    private static func connect(_ file: URL) throws -> DatabaseQueue {
        var config = Configuration()
        config.busyMode = .timeout(3)
        config.prepareDatabase { try $0.execute(sql: "PRAGMA synchronous=FULL") }
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        try queue.read { db in
            guard try String.fetchOne(db, sql: "PRAGMA integrity_check") == "ok" else {
                throw DatabaseError(resultCode: .SQLITE_CORRUPT)
            }
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            guard version <= 2 else {
                throw LibraryError("用户数据库来自更新的版本，请升级 FolderLens。")
            }
            if version > 0 { try validate(db, version: version) }
        }
        var migrations = DatabaseMigrator()
        migrations.registerMigration("1") { db in
            try db.execute(sql: """
                CREATE TABLE folders(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                CREATE TABLE links(id INTEGER PRIMARY KEY AUTOINCREMENT,
                    folder TEXT NOT NULL REFERENCES folders(id) ON DELETE CASCADE,
                    volume TEXT NOT NULL, path TEXT NOT NULL, identity BLOB, issue TEXT,
                    UNIQUE(volume,path,folder));
                CREATE INDEX members ON links(folder,id);
                CREATE TABLE views(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE, state BLOB NOT NULL);
                CREATE TABLE session(id INTEGER PRIMARY KEY CHECK(id=1), state BLOB NOT NULL);
                PRAGMA user_version=1;
                """)
        }
        migrations.registerMigration("2") { db in
            try db.execute(sql: """
                ALTER TABLE links ADD COLUMN pathKey TEXT;
                ALTER TABLE links ADD COLUMN folded TEXT;
                CREATE UNIQUE INDEX normalizedLink ON links(volume,pathKey,folder);
                CREATE INDEX foldedLink ON links(volume,folded,folder);
                """)
            // 旧记录可能离线，迁移时仅合并 Unicode 等价项，不能猜测卷是否区分大小写。
            var cursor: Int64 = 0
            while true {
                let rows = try Row.fetchAll(db, sql: "SELECT id,volume,path FROM links WHERE id>? ORDER BY id LIMIT 256",
                                            arguments: [cursor])
                if rows.isEmpty { break }
                for row in rows {
                    cursor = row[0]
                    let path: String = row[2]
                    try db.execute(sql: "UPDATE OR REPLACE links SET volume=?,pathKey=?,folded=? WHERE id=?",
                                   arguments: [VolumeKey.canonical(row[1]), FavoriteLocation.key(path, sensitive: true),
                                               FavoriteLocation.key(path, sensitive: false), cursor])
                }
            }
            try db.execute(sql: "PRAGMA user_version=2")
        }
        try migrations.migrate(queue)
        try queue.read { try validate($0, version: 2) }
        return queue
    }

    private static func validate(_ db: Database, version: Int) throws {
        do {
            let extra = version >= 2 ? ",pathKey,folded" : ""
            for fields in ["id,name FROM folders", "id,folder,volume,path,identity,issue" + extra + " FROM links",
                           "id,name,state FROM views", "id,state FROM session", "identifier FROM grdb_migrations"] {
                _ = try Row.fetchOne(db, sql: "SELECT " + fields + " LIMIT 1")
            }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_ERROR {
            throw DatabaseError(resultCode: .SQLITE_CORRUPT)
        }
    }

    private static func link(_ row: Row) throws -> FavoriteLink {
        let blob = Data.fromDatabaseValue(row["identity"] as DatabaseValue)
        let identity = blob.flatMap { try? JSONDecoder().decode(FileIdentity.self, from: $0) }
        return FavoriteLink(id: row["id"], group: row["folder"],
            location: FavoriteLocation(volume: row["volume"], path: row["path"], identity: identity), issue: row["issue"])
    }

    package func contents() throws -> LibraryContents {
        try db.read { db in
            func list(_ table: String) throws -> [LibraryItem] {
                try Row.fetchAll(db, sql: "SELECT id,name FROM \(table) ORDER BY name")
                    .map { LibraryItem(id: $0[0], name: $0[1]) }
            }
            var result = LibraryContents()
            result.groups = try list("folders")
            result.views = try list("views")
            result.unresolved = try Row.fetchAll(db, sql: "SELECT * FROM links WHERE issue IS NOT NULL").map(Self.link)
            return result
        }
    }

    @discardableResult
    package func create(_ name: String) throws -> String {
        try db.write { db in
            guard try Int.fetchOne(db, sql: "SELECT count(*) FROM folders")! < 512 else {
                throw LibraryError("最多创建 512 个收藏夹。")
            }
            let id = UUID().uuidString
            try db.execute(sql: "INSERT INTO folders VALUES (?,?)", arguments: [id, name])
            return id
        }
    }

    package func edit(_ id: String, view: Bool, rename: String?) throws {
        let table = view ? "views" : "folders"
        try db.write { db in
            if let rename {
                try db.execute(sql: "UPDATE \(table) SET name=? WHERE id=?", arguments: [rename, id])
            } else {
                try db.execute(sql: "DELETE FROM \(table) WHERE id=?", arguments: [id])
                if !view {
                    for source in ["views", "session"] {
                        let rows = try Row.fetchAll(db, sql: "SELECT rowid,state FROM \(source)")
                        for row in rows {
                            let data: Data = row[1]
                            guard var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                                  var query = object["query"] as? [String: Any],
                                  var filter = query["filter"] as? [String: Any] else { continue }
                            var changed = false
                            for key in ["includeGroups", "excludeGroups"] {
                                if let ids = filter[key] as? [String], ids.contains(id) {
                                    filter[key] = ids.filter { $0 != id }
                                    changed = true
                                }
                            }
                            guard changed else { continue }
                            query["filter"] = filter
                            object["query"] = query
                            let encoded = try JSONSerialization.data(withJSONObject: object)
                            let index: Int64 = row[0]
                            try db.execute(sql: "UPDATE \(source) SET state=? WHERE rowid=?", arguments: [encoded, index])
                        }
                    }
                }
            }
        }
    }

    package func save(_ state: Data, name: String? = nil, replacing: String? = nil) throws {
        try db.write { db in
            if let name {
                if let replacing {
                    try db.execute(sql: "UPDATE views SET state=? WHERE id=? AND name=?", arguments: [state, replacing, name])
                    guard db.changesCount == 1 else { throw LibraryError("视图已更改，请重试。") }
                } else {
                    try db.execute(sql: "INSERT INTO views VALUES (?,?,?)", arguments: [UUID().uuidString, name, state])
                }
            } else {
                try db.execute(sql: "INSERT OR REPLACE INTO session VALUES (1,?)", arguments: [state])
            }
        }
    }

    package func clearSession() throws {
        try db.write { db in try db.execute(sql: "DELETE FROM session") }
    }

    package func load(_ id: String? = nil) throws -> Data? {
        try db.read { db in
            if let id { return try Data.fetchOne(db, sql: "SELECT state FROM views WHERE id=?", arguments: [id]) }
            return try Data.fetchOne(db, sql: "SELECT state FROM session")
        }
    }

    package func memberships(_ url: URL) throws -> Set<String> {
        let file = try FavoriteLocation(url: url)
        let field = file.sensitive ? "pathKey" : "folded"
        return try db.read { db in
            Set(try String.fetchAll(db, sql: "SELECT folder FROM links WHERE volume=? AND \(field)=?",
                                    arguments: [file.volume, file.pathKey]))
        }
    }

    package func starMap(_ root: URL, flag: CancellationFlag) throws -> [String: Set<String>] {
        guard root.isFileURL, let scope = RootScope.read(root, flag: flag) else { return [:] }
        return try db.read { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT volume,path,folder FROM links WHERE volume=?",
                                           arguments: [scope.volume.key])
            var result = [String: Set<String>]()
            while !flag.isSet, let row = try rows.next() {
                let location = FavoriteLocation(volume: row[0], path: row[1], identity: nil)
                if let local = scope.local(location) { result[local, default: []].insert(row[2]) }
            }
            return result
        }
    }

    // 只在显式使用收藏条件时读取关系。用两个 JSON 参数避免 SQLite 占位符上限。
    func paths(for root: URL, filter: BasicFilter, cancellation: CancellationFlag?) throws -> FileQuery.GroupPaths {
        let scope = root.isFileURL ? RootScope.read(root, flag: cancellation) : nil
        if root.isFileURL && scope == nil {
            return FileQuery.GroupPaths(included: filter.includeGroups.isEmpty ? nil : "[]", excluded: nil)
        }
        var lookup = VolumeLookup(verificationRoot: verificationRoot)
        var included = Set<String>(), excluded = Set<String>()
        for id in filter.includeGroups.union(filter.excludeGroups) {
            var after: Int64 = 0
            while true {
                if cancellation?.abandoned == true { throw CancellationError() }
                let links = try members(id, after: after)
                guard let last = links.last else { break }
                after = last.id
                for link in links {
                    let location = link.location
                    let path: String
                    if let scope {
                        guard let local = scope.local(location) else { continue }
                        path = local.precomposedStringWithCanonicalMapping
                    } else {
                        guard let mount = lookup.resolve(location.volume, relative: location.path, flag: cancellation) else { continue }
                        path = mount.appendingPathComponent(location.path, isDirectory: false).path.precomposedStringWithCanonicalMapping
                    }
                    if filter.includeGroups.contains(id) { included.insert(path) }
                    if filter.excludeGroups.contains(id) { excluded.insert(path) }
                }
            }
        }
        func json(_ paths: Set<String>) throws -> String {
            String(decoding: try JSONEncoder().encode(paths), as: UTF8.self)
        }
        return try FileQuery.GroupPaths(included: filter.includeGroups.isEmpty ? nil : json(included),
                                        excluded: filter.excludeGroups.isEmpty ? nil : json(excluded))
    }

    private static func add(_ file: FavoriteLocation, group: String, db: Database) throws {
        if !file.sensitive {
            try db.execute(sql: "DELETE FROM links WHERE volume=? AND folded=? AND folder=?",
                           arguments: [file.volume, file.pathKey, group])
        }
        let identity = try file.identity.map { try JSONEncoder().encode($0) }
        try db.execute(sql: """
            INSERT OR REPLACE INTO links(folder,volume,path,identity,pathKey,folded) VALUES (?,?,?,?,?,?)
            """, arguments: [group, file.volume, file.path, identity, file.pathKey, FavoriteLocation.key(file.path, sensitive: false)])
    }

    /// 返回实际加入或移除的收藏记录数；已在收藏夹中的不计入。
    @discardableResult
    package func change(_ urls: [URL], groups: Set<String>, removing: Bool) throws -> Int {
        // 星标取消收藏时从文件所在的全部收藏夹移除，不受 64 个目标的限制。
        guard removing ? !groups.isEmpty : (1...64).contains(groups.count) else { throw LibraryError("请选取 1 至 64 个目标收藏夹。") }
        guard urls.count <= Self.fileLimit else { throw LibraryError("一次最多操作 \(Self.fileLimit) 个文件。") }
        let locations = try urls.map { try FavoriteLocation(url: $0) }
        return try db.write { db in
            var changed = 0
            for file in locations {
                let field = file.sensitive ? "pathKey" : "folded"
                for group in groups {
                    if removing {
                        try db.execute(sql: "DELETE FROM links WHERE volume=? AND \(field)=? AND folder=?",
                                       arguments: [file.volume, file.pathKey, group])
                        changed += db.changesCount
                    } else {
                        let present = try Bool.fetchOne(db, sql: """
                            SELECT EXISTS(SELECT 1 FROM links WHERE volume=? AND \(field)=? AND folder=? AND issue IS NULL)
                            """, arguments: [file.volume, file.pathKey, group]) ?? false
                        try Self.add(file, group: group, db: db)
                        if !present { changed += 1 }
                    }
                }
            }
            return changed
        }
    }

    // 只更新用户在当前收藏夹中主动改名的记录。其它收藏夹仍按原位置核验。
    package func renamed(in group:String, from old:FavoriteLocation, to url:URL) throws {
        let new = try FavoriteLocation(url:url)
        guard old.volume == new.volume else { throw LibraryError("改名后所在卷已变化") }
        let key = old.sensitive ? "pathKey" : "folded"
        try db.write { db in
            try db.execute(sql:"DELETE FROM links WHERE folder=? AND volume=? AND \(key)=?",
                           arguments:[group,old.volume,old.pathKey])
            guard db.changesCount == 1 else { throw LibraryError("原收藏记录已改变") }
            try Self.add(new,group:group,db:db)
        }
    }

    package func repair(_ link: FavoriteLink, to url: URL?) throws {
        let location = try url.map { try FavoriteLocation(url: $0) }
        try db.write { db in
            guard link.issue != nil, let row = try Row.fetchOne(db,sql:"SELECT * FROM links WHERE id=?",arguments:[link.id]),
                  try Self.link(row) == link else { throw LibraryError("记录已更改，请重新核验。") }
            try db.execute(sql: "DELETE FROM links WHERE id=? AND issue IS NOT NULL", arguments: [link.id])
            guard db.changesCount == 1 else { throw LibraryError("记录已更改，请重新核验。") }
            if let location { try Self.add(location, group: link.group, db: db) }
        }
    }

    /// 只复核刚上线卷的异常记录，不打开其他共享。没有确认恢复时留给显式核验处理。
    package func recover(on volumes:[MountedVolume], flag:CancellationFlag) throws -> Set<String> {
        var groups = Set<String>()
        var lookup = VolumeLookup(verificationRoot:verificationRoot)
        for volume in volumes {
            if flag.isSet { break }
            lookup.remember(volume)
            let affected = try db.read { db in
                try String.fetchAll(db,sql:"SELECT DISTINCT folder FROM links WHERE volume=?",arguments:[volume.key])
            }
            groups.formUnion(affected)
            var cursor: Int64 = 0
            while !affected.isEmpty && !flag.isSet {
                let batch = try db.read { db in
                    try Row.fetchAll(db,sql:"""
                        SELECT * FROM links WHERE volume=? AND issue IN ('卷离线','暂时不可用') AND id>?
                        ORDER BY id LIMIT \(Self.batchSize)
                        """,arguments:[volume.key,cursor]).map(Self.link)
                }
                guard let last = batch.last else { break }
                cursor = last.id
                var recovered = [(FavoriteLink,Data?)]()
                for link in batch {
                    if flag.isSet { return [] }
                    if case .available(_,let identity) = link.location.observe(&lookup,policy:.current,flag:flag) {
                        recovered.append((link,try identity.map { try JSONEncoder().encode($0) }))
                    }
                }
                if !recovered.isEmpty {
                    try db.write { db in
                        for (link,identity) in recovered {
                            if flag.isSet { throw CancellationError() }
                            try db.execute(sql:"""
                                UPDATE links SET issue=NULL,identity=COALESCE(?,identity) WHERE id=? AND volume=? AND path=? AND issue=?
                                """,arguments:[identity,link.id,volume.key,link.location.path,link.issue])
                        }
                    }
                }
            }
        }
        return groups
    }

    package func markOffline(_ volume: String, reason: String) throws {
        try db.write { db in
            try db.execute(sql:"UPDATE links SET issue=? WHERE volume=?",arguments:[reason,volume])
        }
    }

    package func members(_ group: String?, after: Int64 = 0) throws -> [FavoriteLink] {
        try db.read { db in
            let condition = group == nil ? "" : " AND folder=?"
            var args: StatementArguments = [after]
            if let group { args += [group] }
            return try Row.fetchAll(db, sql: "SELECT * FROM links WHERE id>?\(condition) ORDER BY id LIMIT \(Self.batchSize)",
                                   arguments: args).map(Self.link)
        }
    }

    // A disk probe can outlive an eject, repair or explicit recheck. Verify the
    // batch again inside one transaction before publishing or changing links.
    func applyObservations(_ batch: [(FavoriteLink, FavoriteLocation.Observation)], flag: CancellationFlag) throws
        -> (files: [ScannedFile], issues: [String: Int]) {
        guard !batch.isEmpty else { return ([],[:]) }
        let needsWrite = batch.contains { link, value in
            switch value {
            case .missing: return true
            case .unavailable(let reason): return reason != link.issue
            case .available(_,let identity):
                return link.issue != nil || (identity != nil && identity != link.location.identity)
            }
        }
        func apply(_ db: Database) throws -> ([ScannedFile],[String:Int]) {
            let ids = batch.map { $0.0.id }
            let params = Array(repeating:"?",count:ids.count).joined(separator:",")
            let rows = try Row.fetchAll(db,sql:"SELECT * FROM links WHERE id IN (\(params))",arguments:StatementArguments(ids))
            let current = Dictionary(uniqueKeysWithValues:try rows.map { row in
                let link = try Self.link(row)
                return (link.id,link)
            })
            var files: [ScannedFile] = []
            var issues: [String:Int] = [:]
            for (link,observation) in batch {
                if flag.isSet { throw CancellationError() }
                guard let latest = current[link.id] else { continue }
                guard latest == link else {
                    if let issue = latest.issue { issues[issue,default:0] += 1 }
                    continue
                }
                switch observation {
                case .available(var item, let identity):
                    item.favoriteID = link.id
                    files.append(item)
                    if link.issue == nil && (identity == nil || identity == link.location.identity) { continue }
                    let blob = try identity.map { try JSONEncoder().encode($0) }
                    try db.execute(sql:"UPDATE links SET issue=NULL,identity=COALESCE(?,identity) WHERE id=?",arguments:[blob,link.id])
                case .missing:
                    try db.execute(sql:"DELETE FROM links WHERE id=?",arguments:[link.id])
                case .unavailable(let reason):
                    issues[reason,default:0] += 1
                    if link.issue == reason { continue }
                    try db.execute(sql:"UPDATE links SET issue=? WHERE id=?",arguments:[reason,link.id])
                }
            }
            if flag.isSet { throw CancellationError() }
            return (files,issues)
        }
        return needsWrite ? try db.write(apply) : try db.read(apply)
    }

    /// 打开收藏只检查成员。普通扫描只处理成功覆盖的根，局部核对仅检查涉及的目录。
    package func verify(group: String?, root: URL? = nil, changes: DirectoryChanges? = nil,
                failed: Set<String> = [], flag: CancellationFlag, emit: ([ScannedFile], [String: Int]) throws -> Void) throws {
        var lookup = VolumeLookup(verificationRoot: verificationRoot)
        var after: Int64 = 0
        var scope: RootScope?
        var failedPaths = Set<String>()
        if let root {
            guard !failed.contains(""),
                  try db.read({ try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM links)") == true }),
                  let resolved = RootScope.read(root, flag: flag) else { return }
            scope = resolved
            failedPaths = Set(failed.map { FavoriteLocation.key($0, sensitive: resolved.volume.sensitive) })
            lookup.remember(resolved.volume)
        }
        while !flag.isSet {
            let batch = try members(group, after: after)
            guard let last = batch.last else { break }
            after = last.id
            var observations: [(FavoriteLink, FavoriteLocation.Observation)] = []
            for link in batch {
                if flag.isSet { return }
                let file = link.location
                if let scope {
                    guard let local = scope.local(file) else { continue }
                    if !failedPaths.isEmpty {
                        var path = FavoriteLocation.key(local, sensitive: scope.volume.sensitive)[...]
                        while let slash = path.lastIndex(of: "/"), !failedPaths.contains(String(path)) {
                            path = path[..<slash]
                        }
                        if failedPaths.contains(String(path)) { continue }
                    }
                    if let changes, !changes.full {
                        let parent = local.lastIndex(of: "/").map { String(local[..<$0]) } ?? ""
                        if !changes.parents.contains(parent) && !changes.subtrees.contains(where: { local.hasPrefix($0 + "/") }) { continue }
                    }
                }
                observations.append((link,file.observe(&lookup, policy: .current, flag: flag)))
            }
            if flag.isSet { return }
            do {
                let batch = try applyObservations(observations,flag:flag)
                if flag.isSet { return }
                try emit(batch.files,batch.issues)
            } catch is CancellationError where flag.isSet && !flag.abandoned { return }
        }
    }
}
