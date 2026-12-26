import Foundation
import Testing
@testable import FolderLensCore

@Suite struct FolderBrowsingTests {
    private typealias Tree = DirectoryScannerTests.TempTree

    private func sample(_ t: Tree) throws -> URL {
        try t.directory("Set 2/Empty")
        try t.directory("Set 2/Frame 10")
        try t.directory("Set 2/Private")
        try t.directory("Set 2/Name.app")
        try t.directory("Set 2/.secret")
        try t.directory("Set 3")
        for name in ["Set 1/only.jpg","Set 2/a.jpg","Set 2/b.jpg","Set 2/Frame 2/nested.jpg",
                     "Set 4/notes.txt","Set 5/excluded.jpg","Set 10/00-notes.md","Set 10/01-clip.mp4","Set 10/a.jpg","Set 10/b.jpg"] {
            try t.file(name)
        }
        let root = t.root.resolvingSymlinksInPath()
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Set 2/shortcut"),
                                                  withDestinationURL: root.appendingPathComponent("Set 1"))
        return root
    }
    private var view: FileQuery {
        var q = FileQuery(category: .images)
        q.scope = "Set 2"
        q.maxLevels = 2
        q.filter.skip = ["Set 5"]
        q.filter.rules = [DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "Private")]
        return q
    }
    private func index(_ catalog: Catalog, root: URL) throws {
        let paths = ["Set 1/only.jpg","Set 2/a.jpg","Set 2/b.jpg","Set 2/Frame 2/nested.jpg",
                     "Set 4/notes.txt","Set 5/excluded.jpg","Set 10/00-notes.md","Set 10/01-clip.mp4","Set 10/a.jpg","Set 10/b.jpg"]
        let rows = paths.map { path -> ScannedFile in
            let url = root.appendingPathComponent(path)
            return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent,
                               kind: .of(fileName: path), byteSize: 1, modified: nil)
        }
        try catalog.store(rows, generation: 1)
    }

    @Test func foldersAreSeparateFromTheFileSnapshot() async throws {
        let t = try Tree(), tmp = try Tree()
        let root = try sample(t)
        let catalog = try Catalog(root: root, directory: tmp.root)
        defer { try? catalog.close() }
        try index(catalog, root: root)
        let browse = FolderBrowsing(ordinary: true)
        #expect(browse.crossFolders)
        let q = browse.files(view, root: root)
        #expect(q.scopeDirect == true && q.maxLevels == 1 && q.grouping == nil)
        #expect(FolderBrowsing().files(view, root: root) == view)
        let virtual = URL(string: "folderlens://favorites")!
        #expect(browse.files(view, root: virtual) == view)
        let disabled = try await FolderBrowsing().children(root: root, query: view)
        #expect(disabled.isEmpty)
        let folders = try await browse.children(root: root, query: q)
        #expect(folders.map(\.lastPathComponent) == ["Empty","Frame 2","Frame 10"])
        let files = try catalog.snapshot(query: q)
        #expect(files.count == 2)
        let page = try FolderBrowsing.page(folders: folders, files: files, start: 1, count: 4)
        #expect(page == [.directory(folders[1]),.directory(folders[2]),
                         .file(index: 0, id: files.id(at: 0)!),.file(index: 1, id: files.id(at: 1)!)])
        #expect(try FolderBrowsing.page(folders: folders, files: files, start: 5).isEmpty)
    }

    @Test func neighboringFoldersRespectSortAndCategory() async throws {
        let t = try Tree(), tmp = try Tree()
        let root = try sample(t)
        let catalog = try Catalog(root: root, directory: tmp.root)
        defer { try? catalog.close() }
        try index(catalog, root: root)
        let browse = FolderBrowsing(ordinary: true)
        let base = view
        let resolve: FolderBrowsing.Resolver = { dir, last in
            var query = base
            query.scope = dir.lastPathComponent
            let snapshot = try catalog.snapshot(query: browse.files(query, root: root))
            return try FolderBrowsing.mediaEdge(catalog: catalog, files: snapshot, last: last)
        }
        let next = try await browse.cross(root: root, query: base, fullScreen: true, currentKind: .image, direction: .next, resolve: resolve)
        #expect(next?.path == root.appendingPathComponent("Set 10/a.jpg").path)
        var q = base
        q.scope = "Set 10"
        let previous = try await browse.cross(root: root, query: q, fullScreen: true, currentKind: .image, direction: .previous, resolve: resolve)
        #expect(previous?.path == root.appendingPathComponent("Set 2/b.jpg").path)
        let end = try await browse.cross(root: root, query: q, fullScreen: true, currentKind: .image, direction: .next, resolve: resolve)
        #expect(end == nil)
        q.scope = nil
        let outside = try await browse.cross(root: root.appendingPathComponent("Set 2",isDirectory:true),
                                             query: q, fullScreen: true, currentKind: .image, direction: .previous, resolve: resolve)
        #expect(outside?.path == root.appendingPathComponent("Set 1/only.jpg").path)
    }

    @Test func disabledNeverProbesAndOtherFoldersCannotSupplyTheFile() async throws {
        let t = try Tree(), root = try sample(t)
        let off = FolderBrowsing(ordinary: true, crossFolders: false)
        let value = try await off.cross(root: root, query: view, fullScreen: true, currentKind: .image, direction: .next) { _,_ in
            Issue.record("Unexpected sibling lookup")
            return nil
        }
        #expect(value == nil)
        let browse = FolderBrowsing(ordinary: true)
        await #expect(throws: ReadingError.self) {
            try await browse.cross(root: root, query: view, fullScreen: true, currentKind: .image, direction: .next) { _,_ in root.appendingPathComponent("Set 1/only.jpg") }
        }
        await #expect(throws: CocoaError.self) {
            try await browse.cross(root: root, query: view, fullScreen: true, currentKind: .image, direction: .next) { _,_ in throw CocoaError(.fileReadNoPermission) }
        }
        var escaped = view
        escaped.scope = "../outside"
        let invalid = escaped
        await #expect(throws: ReadingError.self) { try await browse.children(root: root, query: invalid) }
        let flag = CancellationFlag()
        await #expect(throws: CancellationError.self) {
            try await browse.cross(root: root, query: view, fullScreen: true, currentKind: .image, direction: .next, cancellation: flag) { url,_ in
                flag.set()
                return url.appendingPathComponent("late.jpg")
            }
        }
    }

    @Test func hiddenIsOptInButDoesNotEnablePackagesOrLinks() async throws {
        let t = try Tree(), root = try sample(t)
        let browse = FolderBrowsing(ordinary: true)
        var query = view
        query.filter.hidden = true
        let children = try await browse.children(root: root, query: query)
        #expect(Set(children.map(\.lastPathComponent)) == [".secret","Empty","Frame 2","Frame 10"])
        let stop = CancellationFlag()
        stop.set()
        let active = query
        await #expect(throws: CancellationError.self) {
            try await browse.children(root: root, query: active, cancellation: stop)
        }
        query.scope = "deleted"
        let missing = query
        await #expect(throws: ReadingError.self) {
            try await browse.children(root: root, query: missing)
        }
    }

    @Test func directoryPrefixDoesNotAffectReverseOrderOrMediaEdges() throws {
        let t = try Tree(), tmp = try Tree()
        let root = try sample(t)
        let catalog = try Catalog(root: root, directory: tmp.root)
        defer { try? catalog.close() }
        try index(catalog, root: root)
        let browse = FolderBrowsing(ordinary: true)
        var query = browse.files(view, root: root)
        query.category = .all
        query.ascending = false
        let files = try catalog.snapshot(query: query)
        let folders = (0..<130).map { root.appendingPathComponent("Item \($0)", isDirectory: true) }
        let page = try FolderBrowsing.page(folders: folders, files: files, start: 128)
        #expect(page == [.directory(folders[128]),.directory(folders[129]),
                         .file(index: 0, id: files.id(at: 0)!),.file(index: 1, id: files.id(at: 1)!)])
        #expect(try FolderBrowsing.mediaEdge(catalog: catalog, files: files, last: false)?.lastPathComponent == "b.jpg")
        #expect(try FolderBrowsing.mediaEdge(catalog: catalog, files: files, last: true)?.lastPathComponent == "a.jpg")
        query.scope = "Set 4"
        let notes = try catalog.snapshot(query: query)
        #expect(try FolderBrowsing.mediaEdge(catalog: catalog, files: notes, last: false) == nil)
        #expect(try FolderBrowsing.mediaEdge(catalog: catalog, files: notes, last: true) == nil)
        query.scope = "Set 2"
        query.filter.since = Date(timeIntervalSince1970: 12345)
        let pending = try catalog.snapshot(query: query)
        #expect(pending.count == 0 && pending.counts.unknownDate > 0)
        #expect(throws: ReadingError.self) {
            try FolderBrowsing.mediaEdge(catalog: catalog, files: pending, last: false)
        }
    }

    @Test func onlyFullScreenImagesAndVideosCanSearchAdjacentDirectories() async throws {
        let absent = URL(fileURLWithPath: "/not-a-folderlens-test-root")
        let browse = FolderBrowsing(ordinary: true)
        let forbidden: FolderBrowsing.Resolver = { _,_ in
            Issue.record("Unexpected sibling lookup")
            return nil
        }
        for kind in FileKind.allCases {
            let window = try await browse.cross(root: absent, query: view, fullScreen: false, currentKind: kind,
                                                direction: .next, resolve: forbidden)
            #expect(window == nil)
            if ![FileKind.image, .raw, .video].contains(kind) {
                let document = try await browse.cross(root: absent, query: view, fullScreen: true, currentKind: kind,
                                                      direction: .previous, resolve: forbidden)
                #expect(document == nil)
            }
        }
        let t = try Tree(), root = try sample(t)
        await #expect(throws: ReadingError.self) {
            try await browse.cross(root: root, query: view, fullScreen: true, currentKind: .image, direction: .next) { dir,_ in
                dir.appendingPathComponent("notes.md")
            }
        }
    }

    @Test func videoSkipsDocumentsAndTextOnlyFolders() async throws {
        let t = try Tree(), tmp = try Tree()
        let root = try sample(t)
        let catalog = try Catalog(root: root, directory: tmp.root)
        defer { try? catalog.close() }
        try index(catalog, root: root)
        let browse = FolderBrowsing(ordinary: true)
        var mixed = view
        mixed.category = .all
        let base = mixed
        let target = try await browse.cross(root: root, query: base, fullScreen: true, currentKind: .video,
                                            direction: .next) { dir, last in
            var q = base
            q.scope = dir.lastPathComponent
            let files = try catalog.snapshot(query: browse.files(q, root: root))
            return try FolderBrowsing.mediaEdge(catalog: catalog, files: files, last: last)
        }
        #expect(target?.path == root.appendingPathComponent("Set 10/01-clip.mp4").path)
    }
}
