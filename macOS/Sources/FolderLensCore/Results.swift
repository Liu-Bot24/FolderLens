import Foundation

public protocol Results: Sendable {
    var count: Int { get }
    var folders: [FolderSection] { get }
    var sections: [Range<Int>] { get }
    func ids(in range: Range<Int>) -> ArraySlice<Int64>
    func index(of id: Int64) -> Int?
    func kind(at index: Int) -> FileKind?
    func adjacent(to index: Int, direction: Direction, category: Category) -> Int?
}

public enum Direction: Int, Sendable { case previous = -1, next = 1 }

public struct Snapshot: Results {
    public let counts: QueryCounts
    package internal(set) var nameTimings: [String: Double] = [:]
    // Store ordinals, not copies of the 64-bit IDs. Use a relative offset so a
    // late slice of a long-lived catalog doesn't allocate up to the largest ID.
    private enum Positions: Sendable {
        case small
        case dense(Int64, [Int32])
        case sparse([Int32])

        init(_ ids: [Int64]) {
            guard ids.count >= 128, ids.count < Int(Int32.max),
                  let low = ids.min(), let high = ids.max() else {
                self = .small
                return
            }
            let span = UInt64(bitPattern: high &- low)
            if span < UInt64(ids.count * 2) {
                var table = [Int32](repeating: -1, count: Int(span) + 1)
                for (i, id) in ids.enumerated() { table[Int(id - low)] = Int32(i) }
                self = .dense(low, table)
            } else {
                // Open addressing, at most half full, bounded by 8 bytes per
                // result regardless of gaps in file numbers.
                var table = [Int32](repeating: -1, count: 2 * ids.count)
                for (i, id) in ids.enumerated() {
                    var slot = Self.slot(id, table.count)
                    while table[slot] >= 0 { slot = (slot + 1) % table.count }
                    table[slot] = Int32(i)
                }
                self = .sparse(table)
            }
        }

        private static func slot(_ id: Int64, _ count: Int) -> Int {
            Int(UInt(bitPattern: id.hashValue) % UInt(count))
        }

        func index(of id: Int64, in ids: [Int64]) -> Int? {
            switch self {
            case .small: return ids.firstIndex(of: id)
            case .dense(let low, let table):
                let offset = UInt64(bitPattern: id &- low)
                guard offset < UInt64(table.count) else { return nil }
                let i = table[Int(offset)]
                return i < 0 ? nil : Int(i)
            case .sparse(let table):
                var slot = Self.slot(id, table.count)
                while table[slot] >= 0 {
                    let i = Int(table[slot])
                    if ids[i] == id { return i }
                    slot = (slot + 1) % table.count
                }
                return nil
            }
        }
    }

    private let positions: Positions
    private let ids: [Int64]
    private let kinds: [UInt8]
    public let folders: [FolderSection]
    private let groups: [Range<Int>]?
    public static let empty = Snapshot(ids: [], kinds: [])

    init(ids: [Int64], kinds: [UInt8], groups: [Range<Int>]? = nil, counts: QueryCounts? = nil, folders: [FolderSection] = []) {
        precondition(ids.count == kinds.count)
        self.counts = counts ?? QueryCounts(total: ids.count)
        positions = Positions(ids)
        self.ids = ids
        self.kinds = kinds
        self.folders = folders
        self.groups = folders.isEmpty ? groups : folders.map(\.range)
    }

    public var count: Int { ids.count }
    public var sections: [Range<Int>] { groups ?? [0..<count] }
    public func ids(in range: Range<Int>) -> ArraySlice<Int64> { ids[range.clamped(to: ids.indices)] }
    public func index(of id: Int64) -> Int? {
        positions.index(of: id, in: ids)
    }

    public func kind(at index: Int) -> FileKind? {
        kinds.indices.contains(index) ? FileKind(rawValue: kinds[index]) : nil
    }

    public func adjacent(to index: Int, direction: Direction, category: Category) -> Int? {
        var i = index + direction.rawValue
        while kinds.indices.contains(i) {
            if let kind = FileKind(rawValue: kinds[i]), category.includes(kind) { return i }
            i += direction.rawValue
        }
        return nil
    }
}

public extension Results {
    var folders: [FolderSection] { [] }
    func sectionIndex(_ index: Int) -> Int {
        let groups = sections
        var l = 0, r = groups.count
        while l+1 < r {
            let m = (l+r)/2
            if groups[m].lowerBound <= index { l = m } else { r = m }
        }
        return l
    }
    func id(at index: Int) -> Int64? { ids(in: index..<(index + 1)).first }

    /// Ordinals are valid only in their original snapshot. Build ranges in
    /// the new order, leaving insertions out even when the old set was full.
    func remap(_ selection: IndexSet, from old: any Results) -> IndexSet {
        if selection.count <= 4096 {
            return IndexSet(selection.compactMap { old.id(at: $0).flatMap(index) })
        }
        // Scan the new ordering once for large selections. Avoid duplicating
        // every selected ID in a second full-size hash table.
        var chosen = [Bool](repeating: false, count: old.count)
        for range in selection.rangeView {
            for i in range.clamped(to: chosen.indices) { chosen[i] = true }
        }
        var mapped = IndexSet()
        var start: Int?
        for (i, id) in ids(in: 0..<count).enumerated() {
            if let previous = old.index(of: id), chosen[previous] {
                if start == nil { start = i }
            } else if let lower = start {
                mapped.insert(integersIn: lower..<i)
                start = nil
            }
        }
        if let start { mapped.insert(integersIn: start..<count) }
        return mapped
    }

    /// Prefer the next surviving neighbor in the old browsing order.
    func restoredIndex(from old: any Results, oldIndex: Int) -> Int? {
        guard count > 0 else { return nil }
        guard let anchor = old.id(at: oldIndex) else { return 0 }
        if let direct = index(of: anchor) { return direct }
        for id in old.ids(in: (oldIndex + 1)..<old.count) {
            if let found = index(of: id) { return found }
        }
        for id in old.ids(in: 0..<oldIndex).reversed() {
            if let found = index(of: id) { return found }
        }
        return 0
    }
}
