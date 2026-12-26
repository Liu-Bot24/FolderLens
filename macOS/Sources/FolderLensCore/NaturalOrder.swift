import Foundation
import GRDB

/// Finder does not expose a portable byte key. Assign a composite numeric
/// key (page rank, slot) at ingestion using the actual system comparator.
/// Keep just one fence per page in memory. Only affected leaves are merged.
/// The page directory is small, so inserting a page can renumber later
/// pages without rewriting any of their files.
struct NaturalOrder {
    private let entries: String
    private let pages: String

    init(names: Bool = false) {
        entries = names ? "names" : "files"
        pages = names ? "namePages" : "pages"
    }

    private struct Fence {
        let path: String
        let page: Int64
    }
    private var fences = [Fence(path: "", page: 1)]
    private static let capacity = 512

    static func before(_ a: String, _ b: String) -> Bool {
        let order = a.localizedStandardCompare(b)
        return order == .orderedSame ? a.utf8.lexicographicallyPrecedes(b.utf8) : order == .orderedAscending
    }

    private func bucket(_ path: String) -> Int {
        var lo = 0, hi = fences.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if Self.before(path, fences[mid].path) { hi = mid } else { lo = mid }
        }
        return lo
    }

    struct Position {
        let page: Int64
        let slot: Int64
    }

    private struct Entry {
        let path: String
        let input: Int?
        let id: Int64
        let slot: Int64
    }

    /// Sort only new input. Produce positions in input order, so row IDs
    /// still reflect discovery order, even for a completely reversed batch.
    mutating func plan(_ files: [ScannedFile], in db: Database) throws -> [Position] {
        try plan(files.map(\.relativePath), in: db)
    }

    mutating func plan(_ files: [String], in db: Database, cancellation: CancellationFlag? = nil) throws -> [Position] {
        let incoming = files.indices.map { Entry(path: files[$0], input: $0, id: 0, slot: 0) }
            .sorted { Self.before($0.path, $1.path) }
        var positions = Array(repeating: Position(page: 0, slot: 0), count: files.count)
        let update = try db.cachedStatement(sql: "UPDATE \(entries) SET page=?, slot=? WHERE id=?")
        // Right to left: splitting a page never shifts an unprocessed fence.
        var end = incoming.endIndex
        while end > 0 {
            // A scattered batch can touch a different leaf for every name.
            if cancellation?.abandoned == true { throw CancellationError() }
            let index = bucket(incoming[end - 1].path)
            var start = end - 1
            while start > 0 && (index == 0 || !Self.before(incoming[start - 1].path, fences[index].path)) {
                start -= 1
            }
            let page = fences[index].page
            let additions = incoming[start..<end]
            end = start
            var existing: [Entry] = []
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT path,id,slot FROM \(entries) WHERE present=1 AND page=? ORDER BY slot
                """, arguments: [page])
            while let row = try cursor.next() {
                existing.append(Entry(path: row[0], input: nil, id: row[1], slot: row[2]))
            }

            var merged: [Entry] = []
            merged.reserveCapacity(existing.count + additions.count)
            var old = 0
            for entry in additions {
                while old < existing.count && Self.before(existing[old].path, entry.path) {
                    merged.append(existing[old])
                    old += 1
                }
                if old < existing.count && existing[old].path.utf8.elementsEqual(entry.path.utf8) {
                    // The UPSERT below also places a refreshed row if its leaf splits.
                    old += 1
                }
                merged.append(entry)
            }
            merged.append(contentsOf: existing[old...])
            let count = (merged.count + Self.capacity - 1) / Self.capacity
            let width = (merged.count + count - 1) / count
            for offset in 0..<count {
                let lower = offset * width
                let leaf = merged[lower..<min(merged.count, lower + width)]
                var target = page
                if offset > 0 {
                    let rank = index + offset
                    try db.execute(sql: "UPDATE \(pages) SET rank=rank+1 WHERE rank>=?", arguments: [rank])
                    try db.execute(sql: "INSERT INTO \(pages)(rank) VALUES (?)", arguments: [rank])
                    target = db.lastInsertedRowID
                    fences.insert(Fence(path: leaf.first!.path, page: target), at: rank)
                }
                let slots = Self.slots(for: leaf, preserve: offset == 0)
                for (row, slot) in zip(leaf, slots) {
                    if let input = row.input {
                        positions[input] = Position(page: target, slot: slot)
                    } else if target != page || row.slot != slot {
                        try update.execute(arguments: [target, slot, row.id])
                    }
                }
            }
        }
        return positions
    }

    // Keep existing slots and spread each new run through the gap before
    // the next survivor. Rebalance only on a split or an exhausted gap.
    private static func slots(for leaf: ArraySlice<Entry>, preserve: Bool) -> [Int64] {
        let step: Int64 = 1 << 24
        func dense() -> [Int64] { (1...leaf.count).map { Int64($0) * step } }
        guard preserve else { return dense() }
        var result: [Int64] = []
        result.reserveCapacity(leaf.count)
        var previous: Int64 = 0
        var pending: Int64 = 0
        for row in leaf {
            if row.input != nil { pending += 1; continue }
            let stride = (row.slot - previous) / (pending + 1)
            if stride < 1 { return dense() }
            while pending > 0 {
                previous += stride
                result.append(previous)
                pending -= 1
            }
            result.append(row.slot)
            previous = row.slot
        }
        while pending > 0 {
            previous += step
            result.append(previous)
            pending -= 1
        }
        return result
    }
}

/// One shared page/slot per distinct basename. File IDs never change names.
struct NameKeys {
    private var order = NaturalOrder(names: true)
    private(set) var through: Int64 = 0

    /// Advance to the end for a foreground snapshot, or at most one
    /// bounded batch for the idle writer. Returns true when caught up.
    @discardableResult
    mutating func extend(_ db: Database, _ cancellation: CancellationFlag?, limit: Int64? = nil,
                         profile: ScanProfile? = nil, includeInactive:Bool = false) throws -> Bool {
        if through == 0 {
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS namePages(id INTEGER PRIMARY KEY, rank INTEGER NOT NULL);
                INSERT OR IGNORE INTO namePages(id,rank) VALUES (1,0);
                CREATE TABLE IF NOT EXISTS names(
                    id INTEGER PRIMARY KEY, path TEXT UNIQUE, page INTEGER, slot INTEGER,
                    present INTEGER NOT NULL DEFAULT 1);
                CREATE INDEX IF NOT EXISTS nameOrder ON names(page,slot);
                """)
        }
        let last = try Int64.fetchOne(db, sql: "SELECT max(id) FROM files") ?? 0
        guard through < last else { return true }
        let insert = try db.cachedStatement(sql: "INSERT INTO names(path,page,slot) VALUES (?,?,?)")
        let block = 64
        let values = Array(repeating:"(?,?,?)",count:block).joined(separator:",")
        let many = try db.cachedStatement(sql:"INSERT INTO names(path,page,slot) VALUES " + values)
        while through < last {
            if cancellation?.abandoned == true { throw CancellationError() }
            let upper = min(last, through + (limit ?? 4096))
            let fetch = profile?.tick()
            let batch = try String.fetchAll(db, sql: """
                SELECT DISTINCT name FROM files WHERE id>? AND id<=? \(includeInactive ? "" : "AND present=1")
                  AND NOT EXISTS (SELECT 1 FROM names WHERE names.path=files.name)
                """, arguments: [through, upper])
            if cancellation?.abandoned == true { throw CancellationError() }
            profile?.add("fetchNamesMs", since: fetch)
            let plan = profile?.tick()
            let positions = try order.plan(batch, in: db, cancellation: limit == nil ? nil : cancellation)
            profile?.add("planMs", since: plan)
            let insertStart = profile?.tick()
            var base = 0
            while base+block <= batch.count {
                var args = [DatabaseValue]()
                args.reserveCapacity(block*3)
                for i in base..<(base+block) {
                    if cancellation?.abandoned == true { throw CancellationError() }
                    args.append(batch[i].databaseValue)
                    args.append(positions[i].page.databaseValue)
                    args.append(positions[i].slot.databaseValue)
                }
                try many.execute(arguments:StatementArguments(args))
                base += block
            }
            for i in base..<batch.count {
                if cancellation?.abandoned == true { throw CancellationError() }
                try insert.execute(arguments: [batch[i], positions[i].page, positions[i].slot])
            }
            profile?.add("insertMs", since: insertStart)
            through = upper
            if limit != nil { break }
        }
        return through == last
    }
}
