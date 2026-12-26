import Foundation
import Testing
@testable import FolderLensCore

@Suite struct DirectoryChangesTests {
    @Test func batchBudgetAndDroppedEvents() {
        var batch = DirectoryChanges()
        batch.include("A/.cache/a.jpg", directory: false, dropped: false)
        batch.include(".DS_Store", directory: false, dropped: false)
        #expect(batch.empty)
        for i in 0..<500 { batch.include("A/\(i).txt", directory: false, dropped: false) }
        #expect(batch.parents == ["A"] && !batch.full)
        for i in 0..<64 { batch.include("B\(i)/photo", directory: false, dropped: false) }
        #expect(batch.full && batch.parents.isEmpty && !batch.empty)
        var dropped = DirectoryChanges()
        dropped.include("", directory: true, dropped: true)
        #expect(dropped.full && !dropped.empty)
    }

    @Test func scopedUpdatesDoNotVisitSiblings() throws {
        let tree = try DirectoryScannerTests.TempTree(), cache = try DirectoryScannerTests.TempTree()
        try tree.file("A/deep/old.jpg")
        try tree.file("A/photo.jpg")
        try tree.file("Other/keep.jpg")
        let db = try Catalog(root: tree.root, directory: cache.root)
        let inventory = DirectoryInventory()
        func run(_ generation: Int64, _ changes: DirectoryChanges?) throws -> ScanSummary {
            var report: ScanSummary?
            try IndexService.run(catalog: db, generation: generation, flag: CancellationFlag(), changes: changes,
                                 inventory: inventory) { report = $0.summary }
            return try #require(report)
        }
        let initial = try run(1, nil)
        #expect(initial.directories == 4)
        let prior = try db.snapshot()
        try tree.file("A/photo.jpg", bytes: 123)
        try tree.file("Other/unannounced.txt")
        var batch = DirectoryChanges()
        batch.include("A/photo.jpg", directory: false, dropped: false)
        let updated = try run(2, batch)
        #expect(updated.inspected == ["A"] && updated.files == 3 && updated.directories == 4)
        #expect(try db.snapshot().ids(in: 0..<3) == prior.ids(in: 0..<3))
        try tree.file("A/new/nested/image.jpg")
        let inserted = try run(3, batch)
        #expect(inserted.files == 4 && inserted.inspected == ["A","A/new","A/new/nested"])
        try FileManager.default.moveItem(at: tree.root.appendingPathComponent("A/new"),
                                         to: tree.root.appendingPathComponent("A/renamed"))
        batch.include("A/renamed", directory: true, dropped: false)
        let moved = try run(4, batch)
        #expect(moved.files == 4 && moved.inspected == ["A","A/renamed","A/renamed/nested"])
        let files = try db.read(Array(db.snapshot().ids(in: 0..<4)))
        #expect(files.values.contains { $0.relativePath == "A/renamed/nested/image.jpg" })
        #expect(files.values.contains { $0.relativePath == "A/photo.jpg" && $0.byteSize == 123 })
        try FileManager.default.createSymbolicLink(at: tree.root.appendingPathComponent("A/link"),
                                                  withDestinationURL: tree.root.appendingPathComponent("Other"))
        batch.include("A/link/unannounced.txt", directory: false, dropped: false)
        let linked = try run(5, batch)
        #expect(linked.skippedLinks == 1 && linked.files == 4 && !linked.inspected.contains("A/link"))
        batch.include("", directory: true, dropped: true)
        let full = try run(6, batch)
        #expect(full.fullRecheck && full.files == 5)
    }

    @Test func pixelLimits() {
        #expect(ImageDecoding.viewerTarget(width: 50000, height: 200, viewport: .zero, zoom: 4) == 32768)
        #expect(ImageDecoding.viewerTarget(width: 6000, height: 4000, viewport: .zero, zoom: 1) == 6000)
        #expect(ImageDecoding.viewerTarget(width: 6000, height: 9000, viewport: .zero, zoom: 2) == 8485)
    }
}
