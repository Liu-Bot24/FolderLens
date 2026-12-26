import Foundation
import Synchronization
import Testing
@testable import FolderLensCore

@Suite struct QueryTests {
    typealias Tree = DirectoryScannerTests.TempTree
    private func file(_ root: URL, _ path: String, _ size: Int64? = 0, _ time: Double? = 0) -> ScannedFile {
        let url = root.appendingPathComponent(path, isDirectory: false)
        return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent,
                           kind: .of(fileName: url.lastPathComponent), byteSize: size,
                           modified: time.map(Date.init(timeIntervalSince1970:)))
    }

    @Test func depthIncludesAncestorsAndScopesFormats() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        let names = (1...8).map { String(repeating:"中 %_/",count:$0-1) + "\($0).jpg" }
        try db.store(names.map { file(tree.root,$0) } + [file(tree.root,"a/b/c/deep.png")],generation:1)
        var q = FileQuery(category:.images)
        let legacy = try JSONEncoder().encode(q)
        #expect(try JSONDecoder().decode(FileQuery.self,from:legacy).maxLevels == nil)
        for depth in [1,2,3,4,5,7,32767] {
            q.maxLevels = depth
            let subset = try db.snapshot(query:q)
            var expected = Set((1...min(depth,8)).map { Int64($0) })
            if depth >= 4 { expected.insert(9) }
            #expect(Set(subset.ids(in:0..<10)) == expected)
            #expect(try db.formats(for:q).reduce(0) { $0 + $1.count } == expected.count)
        }
        q.maxLevels = nil
        #expect(try db.snapshot(query:q).count == 9)
        q.search = "deep"
        q.maxLevels = 3
        #expect(try db.snapshot(query:q).count == 0)
    }

    @Test func termsAndLiteralLike() throws {
        #expect(FileQuery.terms("  a\t\"Blue Sky\"   café\n\"\"") == ["a", "blue sky", "café"])
        #expect(FileQuery.terms("\"Unfinished phrase") == ["unfinished phrase"])
        #expect(FileQuery.terms("say \\\"ABC\\\"") == ["say", "\"abc\""])
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        let names = ["Blue Sky Café.md", "Blue dark Sky cafe\u{301}.txt", "blue sky/café.txt",
                     "a%_\\b.txt", "aX_\\b.txt", "a%Z\\b.txt", "a%_b.txt", "Café.csv"]
        try db.store(names.map { file(tree.root, $0) }, generation: 1)
        var q = FileQuery(category: .text)
        func matches(_ term: String) throws -> Set<Int64> {
            q.search = term
            return Set(try db.snapshot(query: q).ids(in: 0..<100))
        }
        #expect(try matches("SKY blue CAFE\u{301}") == [1,2])
        #expect(try matches("\"blue sky\" café") == [1])
        #expect(try matches("%_\\") == [4])
        #expect(try matches("café") == [1,2,3,8])
        q.category = .sheets
        #expect(try matches("café") == [8])
        #expect(try matches("' OR 1=1 --") == [])
    }

    @Test func unknownIsNeitherZeroNorKnownMismatch() throws {
        let tree = try Tree(), root = tree.root
        let db = try Catalog(root: root, directory: root)
        try db.store([file(root, "a", nil, 10), file(root, "b", 0, nil), file(root, "c", 0, 10),
                      file(root, "d", nil, 20), file(root, "e", nil, nil), file(root, "f.csv", nil, 10),
                      file(root, "g", 1, nil)], generation: 1)
        var q = FileQuery()
        #expect(try db.snapshot(query: q).counts.unknownDate == 0)
        q.filter.formats = [""]
        q.filter.maximum = 0
        q.filter.minimum = 0
        q.filter.since = Date(timeIntervalSince1970: 10)
        q.filter.before = Date(timeIntervalSince1970: 20)
        let s = try db.snapshot(query: q)
        #expect(s.ids(in: 0..<10) == [3])
        #expect(s.counts.total == 7)
        #expect(s.counts.unknownSize == 2)
        #expect(s.counts.unknownDate == 2)
        q.filter.maximum = nil
        q.filter.minimum = nil
        let dates = try db.snapshot(query: q)
        #expect(dates.counts.unknownSize == 0 && dates.counts.unknownDate == 3)
        #expect(dates.ids(in: 0..<10) == [1,3])
    }

    @Test func ordersAndTies() throws {
        let tree = try Tree(), root = tree.root
        let db = try Catalog(root: root, directory: root)
        try db.store([file(root, "z10/file2.txt", 1, 10), file(root, "z2/file2.txt", 1, 10),
                      file(root, "a/file10.csv", 2, 5), file(root, "b/file3.md", nil, nil)], generation: 1)
        var q = FileQuery()
        for (sort, up, down) in [
            (Catalog.Sort.name, [2,1,4,3], [3,4,2,1]), (.path, [3,4,2,1], [1,2,4,3]),
            (.format, [3,4,2,1], [2,1,4,3]), (.size, [2,1,3,4], [3,2,1,4]),
            (.modified, [3,2,1,4], [2,1,3,4])
        ] {
            q.sort = sort
            q.ascending = true
            #expect(try db.snapshot(query: q).ids(in: 0..<4).map(Int.init) == up)
            q.ascending = false
            #expect(try db.snapshot(query: q).ids(in: 0..<4).map(Int.init) == down)
        }
        try db.store([file(root, "b/file1.csv"), file(root, "a/file2.txt")], generation: 2)
        q.sort = .name
        q.ascending = true
        #expect(try db.snapshot(query: q).ids(in: 0..<6) == [5,6,2,1,4,3])
    }

    @Test func formatBoundsAndScope() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store((0..<1030).map { file(tree.root, "x.\($0)") } + [
            file(tree.root, "Blue.txt"), file(tree.root, "blue2.TXT"), file(tree.root, "BLUE"),
            file(tree.root, "other.csv"), file(tree.root, "blue.csv")], generation: 1)
        var q = FileQuery()
        #expect(try db.formats(for: q).count == 1024)
        q.filter.formats = ["999", "missing"]
        let pinned = try db.formats(for: q)
        #expect(pinned.count == 1026)
        #expect(pinned.prefix(2).map(\.ext) == ["missing", "999"])
        #expect(pinned.prefix(2).map(\.count) == [0, 1])
        q.search = "blue"
        q.filter.formats = ["txt"]
        let choices = try db.formats(for: q)
        #expect(choices.map(\.ext) == ["txt", "", "csv"])
        #expect(choices.map(\.count) == [2,1,1])
        q.category = .sheets
        let scoped = try db.formats(for: q)
        #expect(scoped.map(\.ext) == ["txt", "csv"])
        #expect(scoped.map(\.count) == [0, 1])
        q = FileQuery()
        q.filter.formats = Set((0..<64).map(String.init))
        #expect(try db.snapshot(query: q).count == 64)
        q.filter.formats.insert("64")
        #expect(throws: (any Error).self) { try db.snapshot(query: q) }
    }

    @Test func reordersSelectionWithoutIncludingInsertions() {
        let old = Snapshot(ids: [1,2,3,4,5,6,7], kinds: Array(repeating: 0, count: 7))
        let new = Snapshot(ids: [7,9,6,3,10,1,2], kinds: Array(repeating: 0, count: 7))
        #expect(new.remap(IndexSet(integersIn: 0..<7), from: old) == IndexSet([0,2,3,5,6]))
        #expect(new.remap(IndexSet([0,1,2,3,4]), from: old) == IndexSet([3,5,6]))
        #expect(new.remap(IndexSet([0,4,6]), from: old) == IndexSet([0,5]))
    }

    @Test func nameKeysSplitAndExtend() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        var q = FileQuery()
        q.sort = .name
        var paths: [String] = []
        for batch in 0..<3 {
            let additions = (0..<750).map { i in "folder\(batch)/file\((i * 379 + batch * 500) % 1901).txt" }
            try db.store(additions.map { file(tree.root, $0) }, generation: 1)
            paths += additions
            let snapshot = try db.snapshot(query: q)
            let actual = snapshot.ids(in: 0..<snapshot.count).map { paths[Int($0) - 1] }
            let expected = paths.sorted {
                let a = ($0 as NSString).lastPathComponent, b = ($1 as NSString).lastPathComponent
                return a == b ? NaturalOrder.before($0, $1) : NaturalOrder.before(a, b)
            }
            #expect(actual == expected)
        }
    }

    @Test func supersededBuildRetriesWithoutStoppingScan() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        // A flat root shares its path ranks and never inserts name keys.
        try db.store([file(tree.root, "a/1.jpg"), file(tree.root, "b/2.txt")], generation: 1)
        #expect(try db.needsNameBuild())
        var old = FileQuery()
        old.sort = .name
        let query = ScanQuery(QueryRequest(old, revision: 1))
        let scan = CancellationFlag()
        var attempts: [FileQuery] = []
        let result = try query.build(scan: scan) { spec, token in
            attempts.append(spec)
            if attempts.count == 1 {
                #expect(!token.abandoned)
                // Supersede from inside name-key generation, after the
                // first insert, so cancellation has to roll back partial keys.
                let polls = Mutex(0)
                let duringBuild = CancellationFlag {
                    let poll = polls.withLock { $0 += 1; return $0 }
                    if poll == 4 { query.set(QueryRequest(FileQuery(category: .text), revision: 2)) }
                    return token.abandoned
                }
                do {
                    let stale = try db.snapshot(query: spec, cancellation: duringBuild)
                    Issue.record("superseded name sort completed")
                    return stale
                } catch is CancellationError {
                    #expect(token.abandoned)
                    throw CancellationError()
                }
            }
            return try db.snapshot(query: spec, cancellation: token)
        }
        #expect(attempts == [old, FileQuery(category: .text)])
        #expect(!scan.isSet && result?.1 == 2 && result?.0.count == 1 && result?.0.id(at: 0) == 2)
        #expect(try db.snapshot(query: old).count == 2)
    }

    @Test func queryChangePublishesWithoutAnotherFileBatch() throws {
        let tree = try Tree(), cache = try Tree()
        try tree.file("one.jpg")
        try tree.directory("empty")
        let db = try Catalog(root: tree.root, directory: cache.root)
        let query = ScanQuery()
        var revisions: [UInt64] = []
        var final: ScanSummary?
        try IndexService.run(catalog: db, generation: 1, flag: CancellationFlag(), query: query) { update in
            if let summary = update.summary { final = summary; return }
            revisions.append(update.revision)
            if revisions.count == 1 { query.set(QueryRequest(FileQuery(category: .text), revision: 1)) }
            else { #expect(update.snapshot.count == 0) }
        }
        #expect(revisions == [0, 1])
        #expect(final?.directories == 2 && final?.cancelled == false)
    }
}
