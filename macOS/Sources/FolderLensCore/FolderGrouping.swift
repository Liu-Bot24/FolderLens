import Foundation
import GRDB

public struct FolderSection: Sendable {
    public let path: String
    public let range: Range<Int>
    public let bytes: Int64?
}

package struct FolderGrouping: Sendable, Codable, Equatable {
    package enum Sort: String, Sendable, Codable, CaseIterable {
        case size = "容量", name = "名称", count = "匹配文件数"
    }
    package var nextOnly = false
    package var sort = Sort.size
    package var ascending = false
    package var matchingOnly = false
    package init() {}

    private final class Bucket {
        let path: String
        var ids = [Int64]()
        var kinds = [UInt8]()
        var bytes: Int64? = 0
        init(_ path: String) { self.path = path }
        func add(_ n: Int64?) {
            guard let n, let bytes else { bytes = nil; return }
            let sum = bytes.addingReportingOverflow(n)
            self.bytes = sum.overflow ? nil : sum.partialValue
        }
    }

    func run(_ db: Database, source: String, predicate: String, args: StatementArguments, order: String,
             counts: QueryCounts?, cancellation: CancellationFlag?, base: String = "") throws -> Snapshot {
        // 文件游标已经按用户指定的顺序排列。只对非空文件夹排序。
        // “仅下一级”从浏览范围文件夹算起：范围内的直属文件归入范围本身，其余归入范围下的第一级文件夹。
        let key: String
        if !nextOnly {
            key = "parent"
        } else if base.isEmpty {
            key = "CASE WHEN instr(parent,'/')>0 THEN substr(parent,1,instr(parent,'/')-1) ELSE parent END"
        } else {
            let literal = "'" + base.replacingOccurrences(of: "'", with: "''") + "'"
            let rest = "substr(parent,\(base.unicodeScalars.count + 2))"
            key = "CASE WHEN parent=\(literal) THEN parent ELSE \(literal)||'/'||"
                + "CASE WHEN instr(\(rest),'/')>0 THEN substr(\(rest),1,instr(\(rest),'/')-1) ELSE \(rest) END END"
        }
        var groups = [Data:Bucket]()
        let rows = try Row.fetchCursor(db, sql: """
            SELECT files.id,kind,\(key),size FROM \(source) WHERE \(predicate) ORDER BY \(order)
            """, arguments: args)
        var count = 0
        while let row = try rows.next() {
            if count % 512 == 0 && cancellation?.abandoned == true { throw CancellationError() }
            let path: String = row[2]
            let bucket = groups[Data(path.utf8), default: Bucket(path)]
            if bucket.ids.isEmpty { groups[Data(path.utf8)] = bucket }
            bucket.ids.append(row[0])
            bucket.kinds.append(row[1])
            if matchingOnly { bucket.add(row[3]) }
            count += 1
        }
        if !matchingOnly {
            let totals = try Row.fetchCursor(db, sql: """
                SELECT parent,CASE WHEN count(*)=count(size) THEN total(size) END
                FROM files WHERE present=1 GROUP BY parent
                """)
            while let row = try totals.next() {
                let parent: String = row[0]
                let bytes = (row[1] as Double?).flatMap(Int64.init(exactly:))
                var path = parent[...]
                repeat {
                    groups[Data(path.utf8)]?.add(bytes)
                    guard let slash = path.lastIndex(of: "/") else { break }
                    path = path[..<slash]
                } while !path.isEmpty
            }
        }
        let ordered = try groups.values.sorted { a,b in
            if cancellation?.abandoned == true { throw CancellationError() }
            switch sort {
            case .size where a.bytes != b.bytes:
                guard let x = a.bytes, let y = b.bytes else { return a.bytes != nil }
                return ascending ? x < y : x > y
            case .count where a.ids.count != b.ids.count:
                return ascending ? a.ids.count < b.ids.count : a.ids.count > b.ids.count
            default:
                let cmp = a.path.localizedStandardCompare(b.path)
                if cmp == .orderedSame { return a.path.utf8.lexicographicallyPrecedes(b.path.utf8) }
                return cmp == (sort == .name && !ascending ? .orderedDescending : .orderedAscending)
            }
        }
        var ids = [Int64](), kinds = [UInt8](), folders = [FolderSection]()
        ids.reserveCapacity(count)
        kinds.reserveCapacity(count)
        for group in ordered {
            let start = ids.count
            ids += group.ids
            kinds += group.kinds
            folders.append(FolderSection(path: group.path, range: start..<ids.count, bytes: group.bytes))
        }
        return Snapshot(ids: ids,kinds: kinds,counts: counts,folders: folders)
    }
}
