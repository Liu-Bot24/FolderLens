import Foundation
import GRDB
import Synchronization
import Testing
@testable import FolderLensCore

@Suite struct CatalogTests {
    @Test func reversePositionsCoverDenseSparseAndShiftedIDs() {
        let high = (0..<257).map { Int64.max - Int64($0) }
        let low = (0..<257).map { Int64.min + Int64($0 * 2) }
        let strideIDs: [Int64] = (1...255).map { Int64($0 * 1_000_003) }
        let sparse: [Int64] = [Int64.min, Int64.max] + strideIDs
        for ids in [high, low, sparse] {
            let snapshot = Snapshot(ids: ids, kinds: Array(repeating: 0, count: ids.count))
            for (i, id) in ids.enumerated() { #expect(snapshot.index(of: id) == i) }
            for missing in [Int64.min, Int64.min + 1, 0, 5, -1, Int64.max] {
                #expect(snapshot.index(of: missing) == ids.firstIndex(of: missing))
            }
        }
    }

    @Test func massiveSelectionKeepsOnlySurvivingIDs() {
        let ids = Array(Int64(0)..<20_000)
        let old = Snapshot(ids: ids, kinds: .init(repeating: 0, count: ids.count))
        let retained = [Int64(53_000)] + ids.reversed().filter { $0 % 3 != 0 }
        let new = Snapshot(ids: retained, kinds: .init(repeating: 0, count: retained.count))
        for count in [1, 128, 4096, 4097, ids.count] {
            let mapped = new.remap(IndexSet(integersIn: 0..<count), from: old)
            #expect(mapped == IndexSet(retained.indices.filter { retained[$0] < Int64(count) }))
        }
        #expect(new.restoredIndex(from: old, oldIndex: 9_000) == retained.firstIndex(of: 9_001))
    }

    typealias Tree = DirectoryScannerTests.TempTree

    func row(_ path: String, root: URL) -> ScannedFile {
        let url = root.appendingPathComponent(path, isDirectory: false)
        return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent,
                           kind: .of(fileName: path), byteSize: 42, modified: Date(timeIntervalSince1970: 12))
    }

    @Test func pairedRawOnlyInSameFolder() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        let paths = ["A/DSC.1.ARW","A/dsc.1.JPEG","B/DSC.1.arw","B/2.JPG","B/2.dng","B/3.nef"]
        try db.store(paths.map { row($0, root: tree.root) }, generation: 1)
        var query = FileQuery(category:.images)
        query.filter.hidePairedRAW = true
        let snapshot = try db.snapshot(query:query)
        let kept = try db.read(Array(snapshot.ids(in:0..<snapshot.count)))
        #expect(Set(kept.values.map(\.relativePath)) == [paths[1],paths[2],paths[3],paths[5]])
        query.filter.formats = ["arw"]
        #expect(try db.snapshot(query:query).count == 1)
        query.filter.hidePairedRAW = nil
        #expect(try db.snapshot(query:query).count == 2)
    }

    @Test func jpegIndexIsLazyAndTracksNewAndRemovedPairs() throws {
        let tree = try Tree()
        let db = try Catalog(root:tree.root,directory:tree.root)
        let a = row("a/été.9.ARW",root:tree.root)
        let b = row("a/ÉTÉ.9.jpeg",root:tree.root)
        try db.store([a,row("b/été.9.jpg",root:tree.root)],generation:1)
        var query = FileQuery(category:.images)
        _ = try db.snapshot(query:query)
        func indexed() throws -> Bool {
            // GRDB's indexes(on:) omits expression indexes.
            try db.pool.read { try Bool.fetchOne($0,sql:"SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='index' AND name='jpegPair')") == true }
        }
        #expect(try !indexed())
        query.filter.hidePairedRAW = true
        let cancelled = CancellationFlag()
        cancelled.abandon()
        #expect(throws:CancellationError.self) { try db.snapshot(query:query,cancellation:cancelled) }
        #expect(try !indexed())
        #expect(try db.snapshot(query:query).count == 2)
        #expect(try indexed())
        let p = try query.predicates(.init()).1
        let plan = try db.pool.read { db in
            try Row.fetchAll(db,sql:"EXPLAIN QUERY PLAN SELECT id FROM files WHERE \(p.sql)",arguments:p.args)
                .map { $0["detail"] as String }
        }
        #expect(plan.contains { $0.contains("jpegPair") })
        try db.store([a,b],generation:2)
        query.filter.raw = .only
        #expect(try db.snapshot(query:query).count == 0)
        try db.store([a],generation:3)
        try db.reconcile("a",generation:3)
        #expect(try db.snapshot(query:query).count == 1)
    }

    @Test func collectionIDsSurviveOfflineAndNameSort() throws {
        let tree = try Tree()
        let db = try Catalog(root:URL(string:"collection://favorites/demo/")!,directory:tree.root)
        func member(_ path:String, _ id:Int64) -> ScannedFile {
            var file = row(path,root:tree.root)
            file.favoriteID = id
            return file
        }
        let local = member("local/b.txt",2)
        try db.store([member("old/a.txt",1),local],generation:1)
        let first = try #require(db.snapshot().id(at:1))
        try db.store([local],generation:2)
        try db.reconcileMissingDirectories(generation:2,summary:ScanSummary())
        #expect(try db.snapshot(sort:.name).count == 1)
        try db.store([member("new/a.txt",1)],generation:3)
        let sorted = try db.snapshot(sort:.name)
        #expect(sorted.count == 2)
        #expect(sorted.id(at:0) == first)
        #expect(try db.read([first])[first]?.relativePath == "new/a.txt")
    }

    @Test func roundTripAndTombstone() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        var file = row("A/图 42.JPG", root: tree.root)
        file.placeholder = true
        try db.store([file], generation: 1)
        let first = try #require(db.snapshot().id(at: 0))
        #expect(try db.read([first])[first] == file)
        try db.store([file], generation: 2)
        #expect(try db.snapshot().id(at: 0) == first)
        try db.reconcile("A", generation: 3)
        #expect(try db.count() == 0)
        try db.store([file], generation: 4)
        let last = try #require(db.snapshot().id(at: 0))
        #expect(last > first)
        #expect(try db.read([first, last]) == [last: file])
    }

    @Test func incompleteAndCancelledDirectoriesSurvive() throws {
        let tree = try Tree(), cache = try Tree()
        try tree.directory("Locked")
        try tree.directory("Open")
        try tree.file("new.txt")
        let db = try Catalog(root: tree.root, directory: cache.root)
        try db.store(["Locked/old", "Open/old", "old"].map { row($0, root: tree.root) }, generation: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: tree.root.path + "/Locked")
        let stop = CancellationFlag()
        try IndexService.run(catalog: db, generation: 2, flag: stop) { _ in stop.set() }
        #expect(try db.count() == 4)
        var summary: ScanSummary?
        try IndexService.run(catalog: db, generation: 3, flag: CancellationFlag()) { summary = $0.summary }
        #expect(summary?.denied == ["Locked"])
        #expect(try db.count() == 2)
        #expect(try db.read([1, 2, 3])[1]?.relativePath == "Locked/old")
    }

    @Test func vanishedSubtreeAndUncertainSiblings() throws {
        let tree = try Tree(), cache = try Tree()
        let db = try Catalog(root: tree.root, directory: cache.root)
        let paths = ["Gone/Sub/a.jpg", "Read/old.jpg", "Read/Sub/b.jpg", "Reader/c.jpg", "Denied/d.jpg", "fresh.jpg"]
        try db.store(paths.map { row($0, root: tree.root) }, generation: 1)
        try db.store([row("fresh.jpg", root: tree.root)], generation: 2)
        var summary = ScanSummary()
        summary.errors = ["Read"]
        summary.denied = ["Denied"]
        summary.cancelled = true
        try db.reconcileMissingDirectories(generation: 2, summary: summary)
        #expect(try db.count() == 6)
        summary.cancelled = false
        try db.reconcileMissingDirectories(generation: 2, summary: summary)
        let rows = try db.read([1,2,3,4,5,6])
        #expect(Set(rows.values.map(\.relativePath)) == ["Read/old.jpg", "Read/Sub/b.jpg", "Denied/d.jpg", "fresh.jpg"])
    }

    @Test func rangesAndNavigation() {
        let result: any Results = Snapshot(ids: [20, 2, 5, 9], kinds: [FileKind.image, .pdf, .raw, .video].map(\.rawValue))
        #expect(result.ids(in: 1..<7) == [2, 5, 9])
        #expect(result.index(of: 5) == 2)
        #expect(result.index(of: 4) == nil)
        #expect(result.adjacent(to: 0, direction: .next, category: .images) == 2)
        #expect(result.adjacent(to: 2, direction: .previous, category: .images) == 0)
        #expect(result.adjacent(to: 2, direction: .next, category: .images) == nil)
        #expect(Category.allCases.count == 11)
        #expect(Category.text.includes(.csv) && Category.sheets.includes(.csv))
    }

    @Test func restoresAnchorAndClampsWhenMissing() {
        let old = Snapshot(ids: [3,4,5], kinds: [0,0,0])
        let new = Snapshot(ids: [1,2,3,4], kinds: [0,0,0,0])
        #expect(new.restoredIndex(from: old, oldIndex: 1) == 3)
        #expect(new.restoredIndex(from: old, oldIndex: 2) == 3)
        #expect(old.restoredIndex(from: new, oldIndex: 0) == 0)
        #expect(Snapshot.empty.restoredIndex(from: old, oldIndex: 2) == nil)
    }

    @Test func deletedAnchorAfterLargeInsertionPrefersSuccessor() {
        let old = Snapshot(ids: [1, 2, 3, 4, 5], kinds: [0,0,0,0,0])
        let ids = Array(Int64(10)..<10010) + [1, 4, 5]
        let new = Snapshot(ids: ids, kinds: Array(repeating: 0, count: ids.count))
        #expect(new.restoredIndex(from: old, oldIndex: 1) == 10001)
    }

    @Test func naturalOrderAcrossLeafSplits() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        var names = ["a01", "A2", "a10", "a2", "图11", "图2", "阿", "国", "Z", "cafe\u{301}", "café", "A/B"]
        names += (0..<1600).map { "图 \($0 * 937 % 1601).JPG" }
        for start in stride(from: 0, to: names.count, by: 200) {
            try db.store(names[start..<min(start+200, names.count)].map { row($0, root: tree.root) }, generation: 1)
        }
        let result = try db.snapshot()
        let ordered = result.ids(in: 0..<result.count).map { names[Int($0)-1] }
        #expect(ordered.count == names.count)
        #expect(ordered == names.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(Catalog.searchKey("CAFE\u{301}.jpg").contains(Catalog.searchKey("café")))
        #expect(Array(Catalog.searchKey("CAFE\u{301}").utf8) == Array("café".utf8))
    }

    @Test func refreshAcrossSplitAndExhaustedSlotGap() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        let initial = (1...512).map { row("a\($0 * 100).jpg", root: tree.root) }
        try db.store(initial, generation: 1)
        let old = try db.snapshot()
        var all = initial
        let added = [row("a151.jpg", root: tree.root), row("a40101.jpg", root: tree.root)]
        try db.store([initial[511], added[0], initial[0], added[1]], generation: 2)
        all += added
        // Keep halving the same gap until the leaf has to be renumbered.
        for i in (101...140).reversed() {
            let file = row("a\(i).jpg", root: tree.root)
            try db.store([file], generation: 2)
            all.append(file)
        }
        let new = try db.snapshot()
        // UPSERT can consume AUTOINCREMENT values even on conflict.
        let ids = Array(new.ids(in: 0..<new.count))
        let rows = try db.read(ids)
        #expect(rows.count == all.count)
        #expect(ids.max() ?? 0 > Int64(all.count))
        let names = ids.compactMap { rows[$0]?.name }
        #expect(names == all.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(new.id(at: 0) == old.id(at: 0))
        #expect(new.id(at: new.count - 1) == old.id(at: old.count - 1))
    }

    @Test func cloudAndThreadPolicy() throws {
        #expect(CloudFile.placeholder(flags: UInt32(SF_DATALESS), status: nil))
        #expect(CloudFile.placeholder(flags: 0, status: .notDownloaded))
        #expect(!CloudFile.placeholder(flags: 0, status: .current))
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, scope = IOPOL_SCOPE_THREAD
        let old = getiopolicy_np(type, scope)
        try #require(old >= 0)
        defer { _ = setiopolicy_np(type, scope, old) }
        try #require(setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0)
        let observed = getiopolicy_np(type, scope)
        print("dataless policy old=\(old) observed=\(observed) restore=\(setiopolicy_np(type, scope, old))")
        #expect(observed & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        #expect(getiopolicy_np(type, scope) == old)
    }

    @Test func startupReclaimsOnlyAbandonedCatalogs() async throws {
        let cache = try Tree()
        let stale = "FolderLensRuntime-2147483647-\(UUID())"
        let active = "FolderLensRuntime-\(getppid())-\(UUID())"
        try cache.file(stale + "/old.sqlite")
        try cache.file(active + "/live.sqlite")
        try cache.file("keep.txt")
        let service = IndexService(base: cache.root)
        await withCheckedContinuation { c in service.shutdown { c.resume() } }
        let remaining = try FileManager.default.contentsOfDirectory(atPath: cache.root.path)
        #expect(Set(remaining) == [active, "keep.txt"])
    }

    @Test func abandonSuppressesResidualWritesAndFinalPublication() throws {
        let tree = try Tree(), cache = try Tree()
        try tree.file("one.jpg")
        try tree.file("sub/two.jpg")
        let db = try Catalog(root: tree.root, directory: cache.root)
        let flag = CancellationFlag()
        var publications: [Int] = []
        try IndexService.run(catalog: db, generation: 1, flag: flag) { update in
            publications.append(update.snapshot.count)
            #expect(update.summary == nil)
            flag.abandon()
            flag.set()
        }
        #expect(flag.abandoned)
        #expect(publications == [1])
        #expect(try db.count() == 1)
        let stopped = CancellationFlag()
        var partial: ScanSummary?
        try IndexService.run(catalog: db, generation: 2, flag: stopped) { update in
            stopped.set()
            partial = update.summary
        }
        #expect(partial?.cancelled == true)
        #expect(partial?.files == 1)
    }

    @Test func dataDirectoryArguments() throws {
        let cwd = try Tree()
        for args in [["--data-dir"], ["--data-dir", "--root"], ["--data-dir", ""], ["--verify", "launch"]] {
            #expect(throws: Error.self) { try IndexService.dataDirectory(arguments: args, cwd: cwd.root) }
        }
        let url = try IndexService.dataDirectory(arguments: ["--data-dir", "relative"], cwd: cwd.root)
        #expect(url?.path == cwd.root.standardizedFileURL.path + "/relative")
        #expect(try IndexService.dataDirectory(arguments: [], cwd: cwd.root) == nil)
    }

    @Test func bulkFlagsMatchStat() throws {
        let tree = try Tree()
        try tree.file("图 2.jpg")
        try tree.file("other")
        let url = tree.root.appendingPathComponent("图 2.jpg")
        try #require(chflags(url.path, UInt32(UF_NODUMP)) == 0)
        let bulk = try #require(BulkFlags(tree.root))
        for name in ["other", "图 2.jpg"] {
            var info = stat()
            try #require(lstat(tree.root.appendingPathComponent(name).path, &info) == 0)
            #expect(bulk.take(name) == info.st_flags)
        }
        #expect(bulk.take("missing") == nil)
    }

    @Test func sameRootScansNeverInterleave() async throws {
        let tree = try Tree(), cache = try Tree()
        try tree.file("test.jpg")
        let service = IndexService(base: cache.root)
        let events = Mutex<[String]>([])
        for n in 1...2 {
            service.scan(root: tree.root, cancellation: CancellationFlag()) { result in
                if case .success(let p) = result {
                    events.withLock { $0.append("\(n):\(p.summary == nil ? "partial" : "done")") }
                    if n == 1 { Thread.sleep(forTimeInterval: 0.05) }
                }
            }
        }
        await withCheckedContinuation { c in service.shutdown { c.resume() } }
        #expect(events.withLock { $0 } == ["1:partial", "1:done", "2:partial", "2:done"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: cache.root.path).isEmpty)
    }
}
