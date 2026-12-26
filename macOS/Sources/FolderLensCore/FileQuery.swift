import Foundation
import GRDB
import SQLite3

public struct QueryCounts: Sendable {
    public var total: Int
    public var unknownSize = 0
    package var unknownMetadata = 0
    public var unknownDate = 0
    public init(total: Int) { self.total = total }
}

public struct FormatCount: Sendable, Equatable {
    public let ext: String
    public let count: Int
}

public struct BasicFilter: Sendable, Equatable, Codable {
    /// 原版 FilterSpec.Raw：包含（nil）、仅 RAW、排除 RAW。
    package enum RawMode: String, Codable, Sendable { case only, exclude }
    /// 原版 FilterSpec.Animation：不限（nil）、仅静态图片、仅动图。
    package enum Motion: String, Codable, Sendable { case still, animated }
    package var raw: RawMode?
    package var motion: Motion?
    /// 原版 ShowHidden：扫描并显示以点开头或标记为隐藏的文件和文件夹。
    package var hidden: Bool?
    /// 原版 PendingView：只显示信息尚未读全、暂时无法判断是否符合条件的文件。
    package var pendingOnly: Bool?
    /// 原版文件夹筛选规则：只改变显示，不需要重新扫描。
    package var rules: [DirectoryRule]?
    /// 原版“不扫描的文件夹（高级）”：根目录内的相对路径，改变后重新扫描。
    package var skip: [String]?
    package var scanScope: ScanScope { ScanScope(hidden: hidden == true, skip: Set(skip ?? [])) }
    package var hidePairedRAW: Bool?
    package var advanced: [FilterField:Bounds]?
    public var formats: Set<String> = []
    package var includeGroups: Set<String> = []
    package var excludeGroups: Set<String> = []
    package mutating func restrictGroups(_ items: [LibraryItem]) {
        let ids = Set(items.map(\.id))
        includeGroups.formIntersection(ids)
        excludeGroups.formIntersection(ids)
    }
    package var usesGroups: Bool { !includeGroups.isEmpty || !excludeGroups.isEmpty }
    public var minimum, maximum: Int64?
    public var since, before: Date?
    public init() {}
}

public struct FileQuery: Sendable, Equatable, Codable {
    /// 当前目录为第 1 层。旧会话无此字段时继续显示全部。
    public var maxLevels: Int?
    /// 普通浏览沿用原筛选，并保留返回穿透浏览时的层级和分组。旧会话默认穿透。
    package var ordinary: Bool?
    public static let levelRange = 1...32767
    /// 原版 DirectoryScope：在当前根目录内只浏览某个子文件夹（相对路径），不重新扫描。层级从这里算起。
    public var scope: String?
    /// 原版 ScopeDirectFiles：只看浏览范围文件夹中的直属文件。
    public var scopeDirect: Bool?
    /// 浏览范围文件夹，没有范围时为根目录（空字符串）。
    public var scopeFolder: String { scope ?? "" }
    public var scoped: Bool { !scopeFolder.isEmpty || scopeDirect == true }
    package var grouping: FolderGrouping?
    public var category: Category
    public var search = ""
    public var sort: Catalog.Sort = .path
    public var ascending = true
    public var filter = BasicFilter()
    public init(category: Category = .all) { self.category = category }

    static func terms(_ input: String) -> [String] {
        var quoted = false, token = ""
        var result: [String] = []
        func flush() {
            if !token.isEmpty { result.append(Catalog.searchKey(token)); token = "" }
        }
        var chars = input[...]
        while let c = chars.popFirst() {
            if c == "\\", chars.first == "\"" { token.append(chars.removeFirst()) }
            else if c == "\"" { quoted.toggle() }
            else if !quoted && c.isWhitespace { flush() }
            else { token.append(c) }
        }
        flush()
        return result
    }

    struct Predicate {
        var sql = "files.present=1"
        var args = StatementArguments()
        mutating func add(_ expression: String, _ arguments: StatementArguments = []) {
            sql += " AND " + expression
            args += arguments
        }
    }

    private func scope(_ paths: GroupPaths) -> Predicate {
        var p = Predicate()
        if let folders = paths.folders {
            p.add("files.parent \(paths.hiddenFolders ? "NOT IN" : "IN") (SELECT value FROM json_each(?))", [folders])
        }
        let folder = scopeFolder
        if scopeDirect == true {
            p.add("files.parent = ?", [folder])
        } else if !folder.isEmpty {
            // 二进制比较：folder/ 开头的路径都落在 [folder/, folder0) 之间（'0' 紧跟 '/'）。
            p.add("(files.parent = ? OR (files.parent >= ? AND files.parent < ?))", [folder, folder + "/", folder + "0"])
        }
        if let maxLevels, Self.levelRange.contains(maxLevels) {
            // 相对文件路径中每个分隔符代表下降一级，从浏览范围文件夹算起。使用同一范围统计格式及待判定项。
            if maxLevels == 1 { p.add("files.parent = ?", [folder]) }
            else {
                let base = folder.isEmpty ? 0 : folder.split(separator: "/", omittingEmptySubsequences: false).count
                p.add("length(path) - length(replace(path, '/', '')) < ?", [maxLevels + base])
            }
        }
        if category != .all {
            let kinds = FileKind.allCases.filter(category.includes).map { String($0.rawValue) }
            p.add("kind IN (" + kinds.joined(separator: ",") + ")")
        }
        for term in Self.terms(search) {
            let literal = term.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "_", with: "\\_").replacingOccurrences(of: "%", with: "\\%")
            p.add("search LIKE ? ESCAPE '\\'", ["%\(literal)%"])
        }
        return p
    }

    func formats(_ db: Database, paths: GroupPaths = GroupPaths()) throws -> [FormatCount] {
        let p = scope(paths)
        let candidates = try Row.fetchAll(db, sql: """
            SELECT ext,count(*) FROM files WHERE \(p.sql)
            GROUP BY ext ORDER BY count(*) DESC,ext LIMIT 1024
            """, arguments: p.args).map { FormatCount(ext: $0[0], count: $0[1]) }
        guard !filter.formats.isEmpty else { return candidates }
        // Count selected extensions outside the top 1024 in the same read
        // transaction. A missing GROUP BY row means zero in this scope.
        var counts = Dictionary(candidates.map { ($0.ext, $0.count) }, uniquingKeysWith: +)
        let missing = filter.formats.subtracting(counts.keys)
        if !missing.isEmpty {
            let slots = missing.map { _ in "?" }.joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: """
                SELECT ext,count(*) FROM files WHERE \(p.sql) AND ext IN (\(slots)) GROUP BY ext
                """, arguments: p.args + StatementArguments(missing))
            for row in rows { counts[row[0]] = row[1] }
        }
        var pinned: [FormatCount] = filter.formats.map { FormatCount(ext: $0, count: counts[$0] ?? 0) }
        pinned.sort { a, b in
            if a.count == b.count { return a.ext < b.ext }
            return a.count < b.count
        }
        return pinned + candidates.filter { !filter.formats.contains($0.ext) }
    }

    struct GroupPaths {
        var included: String?
        var excluded: String?
        /// 文件夹规则的结果（所在文件夹的 JSON 数组）：hiddenFolders 为真时列出要隐藏的，否则列出要保留的。
        var folders: String?
        var hiddenFolders = true
    }

    /// 原版 DirectoryRuleSet 按文件夹判断一次；文件按所在文件夹继承结果。取较短的一侧写入查询。
    func folderScope(_ db: Database, root: URL, cancellation: CancellationFlag?) throws -> (folders: String?, hidden: Bool) {
        guard let rules = filter.rules, rules.contains(where: \.enabled) else { return (nil, true) }
        let set = try DirectoryRuleSet(rules)
        let parents = try String.fetchAll(db, sql: "SELECT DISTINCT parent FROM files WHERE present=1")
        var hidden: [String] = [], shown: [String] = []
        let folder = root.isFileURL
        let base = root.path == "/" ? "" : root.path
        for (i, parent) in parents.enumerated() {
            if i % 512 == 0, cancellation?.abandoned == true { throw CancellationError() }
            let source = folder ? (parent.isEmpty ? root.path : base + "/" + parent) : parent
            if set.isVisible(relative: folder ? parent : nil, source: source) { shown.append(parent) } else { hidden.append(parent) }
        }
        if hidden.isEmpty { return (nil, true) }
        let useHidden = hidden.count <= shown.count
        return (String(decoding: try JSONEncoder().encode(useHidden ? hidden : shown), as: UTF8.self), useHidden)
    }

    func run(_ db: Database, _ cancellation: CancellationFlag?, paths: GroupPaths = GroupPaths(),
             firstPage: (@Sendable (Snapshot) -> Void)? = nil) throws -> Snapshot {
        try withInterruption(db, cancellation) { try execute(db, cancellation, paths, firstPage) }
    }

    func withInterruption<T>(_ db: Database, _ cancellation: CancellationFlag?, _ body: () throws -> T) throws -> T {
        guard let cancellation else { return try body() }
        if cancellation.abandoned { throw CancellationError() }
        // ORDER BY and aggregates can spend a long time in the first
        // sqlite3_step. Scope interruption to this borrowed connection.
        return try withExtendedLifetime(cancellation) {
            sqlite3_progress_handler(db.sqliteConnection, 4096, { pointer in
                guard let pointer else { return 0 }
                return Unmanaged<CancellationFlag>.fromOpaque(pointer).takeUnretainedValue().abandoned ? 1 : 0
            }, Unmanaged.passUnretained(cancellation).toOpaque())
            defer { sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            do { return try body() }
            catch let error as DatabaseError where error.resultCode == .SQLITE_INTERRUPT && cancellation.abandoned {
                throw CancellationError()
            }
        }
    }

    // Use exactly the result predicate when selecting metadata candidates.
    // A NULL test may change on read. Only a known false can rule a file out.
    func predicates(_ paths: GroupPaths) throws -> (Predicate, Predicate, [String]) {
        let base = scope(paths)
        var p = base
        guard filter.formats.count <= 64 else { throw CocoaError(.coderInvalidValue) }
        if !filter.formats.isEmpty {
            let slots = filter.formats.map { _ in "?" }.joined(separator: ",")
            p.add("ext IN (\(slots))", StatementArguments(filter.formats))
        }
        switch filter.raw {
        case .only?: p.add("files.kind = \(FileKind.raw.rawValue)")
        case .exclude?: p.add("files.kind != \(FileKind.raw.rawValue)")
        case nil: break
        }
        if filter.hidePairedRAW == true {
            p.add("""
                (files.kind != \(FileKind.raw.rawValue) OR
                 NOT EXISTS (SELECT 1 FROM files j WHERE j.present=1 AND j.ext IN ('jpg','jpeg')
                  AND j.parent=files.parent AND substr(j.search,1,length(j.search)-length(j.ext)-1)
                    =substr(files.search,1,length(files.search)-length(files.ext)-1)))
                """)
        }
        if let included = paths.included {
            p.add("files.matchPath IN (SELECT value FROM json_each(?))", [included])
        }
        if let excluded = paths.excluded {
            p.add("files.matchPath NOT IN (SELECT value FROM json_each(?))", [excluded])
        }
        if let value = filter.minimum { p.add("size>=?", [value]) }
        if let value = filter.maximum { p.add("size<=?", [value]) }
        if let date = filter.since { p.add("modified>=?", [date.timeIntervalSince1970]) }
        if let date = filter.before { p.add("modified<?", [date.timeIntervalSince1970]) }

        var missing: [String] = []
        if let motion = filter.motion {
            let images = FileKind.allCases.filter(Category.images.includes).map { String($0.rawValue) }
            p.add("files.kind IN (" + images.joined(separator: ",") + ")")
            p.add("animated = ?", [motion == .animated ? 1 : 0])
            missing.append("animated IS NULL")
        }
        for (field, range) in filter.advanced ?? [:] {
            try range.validate(field)
            let key = field.sql
            missing.append("\(key) IS NULL")
            if let lo = range.low { p.add("\(key)>=?", [lo]) }
            if let hi = range.high { p.add("\(key)\(field.date ? "<" : "<=")?", [hi]) }
            if field.codec && !range.choices.isEmpty {
                let slots = range.choices.map { _ in "?" }.joined(separator: ",")
                p.add("\(key) COLLATE NOCASE IN (\(slots))",StatementArguments(range.choices))
            }
            if field == .ratio && !range.choices.isEmpty {
                let shapes = ["横向":"\(key)>1.02","竖向":"\(key)<0.98","正方形":"\(key) BETWEEN 0.98 AND 1.02"]
                let tests = range.choices.compactMap { shapes[$0] }
                guard tests.count == range.choices.count else { throw CocoaError(.coderInvalidValue) }
                p.add("(" + tests.joined(separator:" OR ") + ")")
            }
        }
        return (base, p, missing)
    }

    private func execute(_ db: Database, _ cancellation: CancellationFlag?, _ paths: GroupPaths,
                         _ firstPage: (@Sendable (Snapshot) -> Void)?) throws -> Snapshot {
        let (base, p, missing) = try predicates(paths)
        // SQLite AND is three-valued. A definite mismatch takes precedence
        // over a missing attribute. Both counts and IDs use one read transaction.
        var counts: QueryCounts?
        if filter != BasicFilter() {
            let size = filter.minimum != nil || filter.maximum != nil
            let date = filter.since != nil || filter.before != nil
            let row = try Row.fetchOne(db, sql: """
                SELECT count(*),count(*) FILTER (WHERE pending AND size IS NULL),
                       count(*) FILTER (WHERE pending AND modified IS NULL),
                       count(*) FILTER (WHERE pending AND absent)
                FROM (SELECT size,modified,(\(missing.isEmpty ? "0" : missing.joined(separator:" OR "))) AS absent,(\(p.sql)) IS NULL AS pending FROM files WHERE \(base.sql))
                """, arguments: p.args + base.args)!
            var stats = QueryCounts(total: row[0])
            stats.unknownSize = size ? row[1] : 0
            stats.unknownDate = date ? row[2] : 0
            stats.unknownMetadata = row[3]
            counts = stats
        }
        let dir = ascending ? "ASC" : "DESC"
        let pathOrder = "pages.rank,files.slot,files.id"
        let order: String
        var source = "files JOIN pages ON files.page=pages.id"
        switch sort {
        case .path:
            source = "pages CROSS JOIN files ON files.page=pages.id"
            order = "pages.rank \(dir),files.slot \(dir),files.id"
        case .name:
            source += " JOIN names ON names.path=files.name JOIN namePages ON namePages.id=names.page"
            order = "namePages.rank \(dir),names.slot \(dir)," + pathOrder
        case .format: order = "ext \(dir)," + pathOrder
        case .size: order = "size \(dir) NULLS LAST," + pathOrder
        case .allocated: order = "allocated \(dir) NULLS LAST," + pathOrder
        case .modified: order = "modified \(dir) NULLS LAST," + pathOrder
        // 原版 SortSpec.Nulls = last：尚未读到或无法读取的值排在最后。
        case .width: order = "mw \(dir) NULLS LAST," + pathOrder
        case .height: order = "mh \(dir) NULLS LAST," + pathOrder
        case .pixels: order = "mw*mh \(dir) NULLS LAST," + pathOrder
        case .duration: order = "milliseconds \(dir) NULLS LAST," + pathOrder
        }
        // 三值逻辑：确定不符为假，信息缺失为 NULL。待判定视图只取 NULL 的行。
        let predicate = filter.pendingOnly == true ? "(\(p.sql)) IS NULL" : p.sql
        if let grouping {
            return try grouping.run(db, source: source, predicate: predicate, args: p.args, order: order,
                                    counts: counts, cancellation: cancellation, base: scopeDirect == true ? "" : scopeFolder)
        }
        var ids: [Int64] = [], kinds: [UInt8] = []
        let cursor = try Row.fetchCursor(db, sql: """
            SELECT files.id,kind FROM \(source) WHERE \(predicate) ORDER BY \(order)
            """, arguments: p.args)
        while let row = try cursor.next() {
            if ids.count % 512 == 0 && cancellation?.abandoned == true { throw CancellationError() }
            // A 257th row proves this really is a partial page. The prefix
            // and the final snapshot share the same ordered SQL cursor.
            if ids.count == 256, let firstPage {
                if cancellation?.abandoned == true { throw CancellationError() }
                firstPage(Snapshot(ids: ids, kinds: kinds, counts: counts))
                if cancellation?.abandoned == true { throw CancellationError() }
            }
            ids.append(row[0])
            kinds.append(row[1])
        }
        if cancellation?.abandoned == true { throw CancellationError() }
        return Snapshot(ids: ids, kinds: kinds, counts: counts)
    }
}
