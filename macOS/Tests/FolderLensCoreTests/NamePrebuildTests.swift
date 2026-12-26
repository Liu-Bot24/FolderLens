import Foundation
import Synchronization
import Testing
@testable import FolderLensCore

@Suite struct NamePrebuildTests {
    typealias Tree = DirectoryScannerTests.TempTree

    @Test func exactPrefixAndNameLayoutSurviveReconciliation() throws {
        let tree = try Tree()
        let catalog = try Catalog(root: tree.root, directory: tree.root)
        let batch = (0..<1200).reversed().map { i -> ScannedFile in
            let name = "照片 \(i).jpg"
            return ScannedFile(url: tree.root.appendingPathComponent(name), relativePath: name,
                               name: name, kind: .image, byteSize: Int64(i), modified: nil)
        }
        try catalog.store(batch,generation: 1)
        #expect(try !catalog.needsNameBuild())
        var query = FileQuery(category: .images)
        query.sort = .name
        query.filter.minimum = 50
        for ascending in [true,false] {
            query.ascending = ascending
            let pages = Mutex<[Snapshot]>([])
            let full = try catalog.snapshot(query: query, firstPage: { page in pages.withLock { $0.append(page) } })
            let preview = pages.withLock { $0 }
            #expect(preview.count == 1)
            #expect(preview.first?.count == 256)
            #expect(preview.first?.ids(in: 0..<256) == full.ids(in: 0..<256))
            #expect(full.count == 1150)
            #expect(full.nameTimings["sharedPathOrder"] == 1)
            #expect(full.id(at: 0) == (ascending ? 1150 : 1))
        }
        let cancel = CancellationFlag()
        #expect(throws: CancellationError.self) {
            try catalog.snapshot(query: query,cancellation: cancel,firstPage: { _ in cancel.abandon() })
        }
        let nested = "0/照片 800.jpg"
        try catalog.store([ScannedFile(url: tree.root.appendingPathComponent(nested),relativePath: nested,
            name: "照片 800.jpg",kind: .image,byteSize: 800,modified: nil)],generation: 2)
        #expect(try catalog.needsNameBuild())
        let pages = Mutex<[Snapshot]>([])
        let full = try catalog.snapshot(query: query,firstPage: { page in pages.withLock { $0.append(page) } })
        #expect(full.nameTimings["sharedPathOrder"] == nil)
        #expect(full.id(at: 399) == 1201 && full.id(at: 400) == 400)
        #expect(pages.withLock { $0.first?.ids(in: 0..<256) } == full.ids(in: 0..<256))
        query.filter.minimum = 944
        #expect(try catalog.snapshot(query: query,firstPage: { _ in Issue.record("unexpected partial result") }).count == 256)
        query.filter.minimum = nil
        query.grouping = FolderGrouping()
        _ = try catalog.snapshot(query: query,firstPage: { _ in Issue.record("split folder membership") })
    }

    private func makeCatalog(_ tree: Tree) throws -> Catalog {
        let db = try Catalog(root: tree.root, directory: tree.root)
        // Several leaves, non-monotone names and duplicate basenames across batches.
        let files = (0..<2400).map { i -> ScannedFile in
            let name = "file\((i * 317) % 1703).jpg"
            let path = "d\(i / 300)/" + name
            return ScannedFile(url: tree.root.appendingPathComponent(path, isDirectory: false),
                relativePath: path, name: name, kind: .image, byteSize: Int64(i), modified: nil)
        }
        try db.store(files, generation: 1)
        return db
    }

    private func checkOrder(_ result: Snapshot, reference: Snapshot) {
        #expect(result.count == 2400)
        let ids = result.ids(in: 0..<result.count)
        #expect(Set(ids).count == 2400)
        #expect(ids == reference.ids(in: 0..<reference.count))
    }

    @Test func foregroundTakesOverBetweenCommits() throws {
        let tree = try Tree()
        let db = try makeCatalog(tree), baseline = try makeCatalog(tree)
        let reference = try baseline.snapshot(sort: .name)
        let flag = CancellationFlag()
        let first = try db.prebuildNameBatch(flag, limit: 400)
        #expect(!first.complete && first.through == 400)
        var other = FileQuery(category: .images)
        other.search = "file"
        other.filter.minimum = 2000
        other.sort = .size
        #expect(try db.snapshot(query: other).count == 400)
        #expect(try db.formats(for: other).first?.count == 2400)
        let next = try db.prebuildNameBatch(flag, limit: 400)
        #expect(next.through == 800)
        let result = try db.snapshot(sort: .name)
        #expect(result.nameTimings["startThrough"] == 800)
        checkOrder(result, reference: reference)
        let resumed = try db.prebuildNameBatch(flag, limit: 400)
        #expect(resumed.complete && resumed.through == 2400)
    }

    @Test func abandonmentRollsBackOnlyInFlightBatch() throws {
        let tree = try Tree()
        let db = try makeCatalog(tree), baseline = try makeCatalog(tree)
        let committed = try db.prebuildNameBatch(CancellationFlag(), limit: 512)
        let scan = CancellationFlag()
        let polls = Mutex(0)
        let cancellation = CancellationFlag {
            if polls.withLock({ $0 += 1; return $0 }) == 100 { scan.abandon() }
            return scan.abandoned
        }
        #expect(throws: CancellationError.self) {
            try db.prebuildNameBatch(cancellation, limit: 512)
        }
        #expect(scan.abandoned)
        let result = try db.snapshot(sort: .name)
        #expect(result.nameTimings["startThrough"] == Double(committed.through))
        checkOrder(result, reference: try baseline.snapshot(sort: .name))
    }

    @Test func completedPrebuildIsNoOpUntilMoreFilesArrive() throws {
        let tree = try Tree()
        let db = try makeCatalog(tree)
        let flag = CancellationFlag()
        for i in 1...5 {
            let step = try db.prebuildNameBatch(flag, limit: 500)
            #expect(step.through == min(Int64(i * 500), 2400))
            #expect(step.complete == (i == 5))
        }
        let result = try db.snapshot(sort: .name)
        #expect(result.nameTimings["startThrough"] == 2400)
        #expect(result.nameTimings["endThrough"] == 2400)
        #expect(result.nameTimings["fetchNamesMs"] == nil && result.nameTimings["insertMs"] == nil)
        let extra = ScannedFile(url: tree.root.appendingPathComponent("aaa.jpg", isDirectory: false),
            relativePath: "aaa.jpg", name: "aaa.jpg", kind: .image, byteSize: 1, modified: nil)
        try db.store([extra], generation: 2)
        let extended = try db.snapshot(sort: .name)
        #expect(extended.nameTimings["startThrough"] == 2400)
        #expect(extended.count == 2401 && extended.id(at: 0) == 2401)
    }

    @Test func onlySuccessfulAndStoppedPublicationsScheduleWork() async throws {
        let tree = try Tree()
        let db = try makeCatalog(tree)
        func start(_ summary: ScanSummary?, _ scan: CancellationFlag) -> NamePrebuild? {
            Publication(catalog: db, snapshot: .empty, summary: summary, revision: 0).startNamePrebuild(scan: scan)
        }
        let scan = CancellationFlag()
        #expect(start(nil, scan) == nil)
        var failed = ScanSummary()
        failed.rootFailure = "失败"
        #expect(start(failed, scan) == nil)
        let cancelled = try #require(start(ScanSummary(), scan))
        scan.abandon()
        #expect(start(ScanSummary(), scan) == nil)
        let stop = CancellationFlag()
        stop.set()
        var partial = ScanSummary()
        partial.cancelled = true
        let stopped = try #require(start(partial, stop))
        let deadline = ContinuousClock.now + .seconds(5)
        while (stopped.elapsedMs == 0 || cancelled.elapsedMs == 0) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cancelled.through == 0 && cancelled.elapsedMs < 0)
        #expect(stopped.elapsedMs > 0 && stopped.through == 2400)
        #expect(try db.snapshot(sort: .name).nameTimings["startThrough"] == 2400)
    }

    @Test func utilityWriterDoesNotInheritInteractivePriority() async throws {
        let tree = try Tree()
        let db = try makeCatalog(tree)
        let inside = Mutex<UInt32?>(nil)
        let calls = Mutex(0)
        let probe = CancellationFlag {
            // The first check is outside GRDB. Sample a later check inside
            // the transaction that actually plans and inserts name keys.
            if calls.withLock({ $0 += 1; return $0 }) == 10 {
                inside.withLock { $0 = qos_class_self().rawValue }
            }
            return false
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue(label: "NamePrebuildTests", qos: .utility).asyncAfter(deadline: .now() + .milliseconds(10)) {
                continuation.resume(with: Result { _ = try db.prebuildNameBatch(probe, limit: 256) })
            }
        }
        let qos = try #require(inside.withLock { $0 })
        #expect(qos == QOS_CLASS_UTILITY.rawValue || qos == QOS_CLASS_BACKGROUND.rawValue, "writer QoS \(qos)")
    }
}
