import CoreGraphics
import Foundation
import GRDB
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FolderLensCore

/// 原版筛选面板的 RAW、动图、待判定视图，尺寸和时长排序，以及显示隐藏文件。
@Suite struct FilterModesTests {
    typealias Tree = DirectoryScannerTests.TempTree

    private func image(_ tree: Tree, _ name: String, _ width: Int, _ height: Int, frames: Int = 1, type: UTType = .png) throws {
        let url = tree.root.appendingPathComponent(name)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let picture = context.makeImage()!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, frames, nil)!
        for _ in 0..<frames {
            let delay = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
            CGImageDestinationAddImage(destination, picture, frames > 1 ? delay : nil)
        }
        #expect(CGImageDestinationFinalize(destination))
    }

    private func scanned(_ tree: Tree, _ path: String, placeholder: Bool = false) -> ScannedFile {
        let url = tree.root.appendingPathComponent(path, isDirectory: false)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent, kind: .of(fileName: path),
                           byteSize: size, modified: Date(timeIntervalSince1970: 0), placeholder: placeholder)
    }

    private func names(_ db: Catalog, _ q: FileQuery) throws -> [String] {
        let s = try db.snapshot(query: q)
        let ids = Array(s.ids(in: 0..<s.count))
        let rows = try db.read(ids)
        return ids.compactMap { rows[$0]?.name }
    }

    /// 原版“占用空间”：扫描时读取实际分配的字节数，详情列可按它排序（未知在后），高级筛选可按范围筛选且不读取文件内容。
    @Test func allocatedSizeIsScannedSortedAndFiltered() async throws {
        let tree = try Tree()
        try tree.file("small.txt", bytes: 10)
        try tree.file("large.txt", bytes: 300_000)
        let scan = await DirectoryScannerTests().collect(tree.root)
        let large = try #require(scan.files.first { $0.name == "large.txt" }?.allocatedSize)
        let small = try #require(scan.files.first { $0.name == "small.txt" }?.allocatedSize)
        #expect(large >= 300_000 && small > 0 && small < large)

        let db = try Catalog(root: tree.root, directory: tree.root)
        func file(_ name: String, _ allocated: Int64?) -> ScannedFile {
            ScannedFile(url: tree.root.appendingPathComponent(name), relativePath: name, name: name, kind: .image,
                        byteSize: 1, modified: Date(timeIntervalSince1970: 0), allocated: allocated)
        }
        try db.store([file("a.png", 8192), file("b.png", nil), file("c.png", 65536), file("d.png", 4096)], generation: 1)
        var q = FileQuery(category: .all)
        q.sort = .allocated
        q.ascending = false
        #expect(try names(db, q) == ["c.png", "a.png", "d.png", "b.png"])
        q.ascending = true
        #expect(try names(db, q) == ["d.png", "a.png", "c.png", "b.png"])
        let ids = try db.snapshot(query: q)
        #expect(try db.read(Array(ids.ids(in: 0..<ids.count))).values.map(\.allocatedSize).compactMap { $0 }.sorted() == [4096, 8192, 65536])
        q.sort = .name
        q.filter.advanced = [.allocated: Bounds(5000, 70000)]
        let filtered = try db.snapshot(query: q)
        #expect(try names(db, q) == ["a.png", "c.png"])
        #expect(filtered.counts.unknownMetadata == 1)
        let ready = try await db.pool.read { try Int.fetchAll($0, sql: "SELECT ready FROM files") }
        #expect(ready.allSatisfy { $0 == 0 })
        #expect(!Catalog.Sort.allocated.toolbar && Catalog.Sort.allCases.filter(\.toolbar).count == 9)
    }

    /// 原版“重新读取文件信息”：补读全部未读信息，并重试已读却读不出尺寸的文件；云端占位文件不读。
    @Test func fillMetadataReadsMissingAndRetriesUnknown() throws {
        let tree = try Tree()
        try image(tree, "a.png", 12, 8)
        try tree.file("broken.png")
        try tree.file("cloud.png")
        try tree.file("notes.txt")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store([scanned(tree, "a.png"), scanned(tree, "broken.png"), scanned(tree, "cloud.png", placeholder: true),
                      scanned(tree, "notes.txt")], generation: 1)
        let q = FileQuery(category: .all)
        func state(_ name: String) throws -> (ready: Int, width: Int?) {
            try db.pool.read { db in
                let row = try Row.fetchOne(db, sql: "SELECT ready,mw FROM files WHERE name=?", arguments: [name])!
                return (row[0], row[1])
            }
        }
        try db.fillMetadata(q, nil)
        #expect(try state("a.png") == (2, 12))
        #expect(try state("broken.png") == (2, nil))
        #expect(try state("cloud.png").ready == 0)
        #expect(try state("notes.txt").ready == 0)
        // 文件修好后再次“重新读取”会读到尺寸；普通查询不会反复重读读不出的文件。
        try image(tree, "broken.png", 7, 3)
        var sorted = q
        sorted.sort = .width
        _ = try db.snapshot(query: sorted)
        #expect(try state("broken.png").width == nil)
        try db.fillMetadata(q, nil)
        #expect(try state("broken.png") == (2, 7))
    }

    @Test func rawModes() throws {
        let tree = try Tree()
        for name in ["a.jpg", "b.arw", "c.txt"] { try tree.file(name) }
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store(["a.jpg", "b.arw", "c.txt"].map { scanned(tree, $0) }, generation: 1)
        var q = FileQuery(category: .all)
        q.filter.raw = .only
        #expect(try names(db, q) == ["b.arw"])
        q.filter.raw = .exclude
        #expect(Set(try names(db, q)) == ["a.jpg", "c.txt"])
        q.filter.raw = nil
        #expect(try names(db, q).count == 3)
    }

    @Test func metadataReadIsRestrictedBeforeDecoding() throws {
        let tree = try Tree()
        try image(tree, "keep-1.png", 40, 30)
        try image(tree, "keep-2.png", 50, 40)
        try image(tree, "reject.png", 60, 30)
        let db = try Catalog(root: tree.root, directory: tree.root)
        var rows = ["keep-1.png", "keep-2.png", "reject.png"].map { scanned(tree, $0) }
        rows += ["nested/keep-3.png", "keep-4.jpg", "keep-5.arw"].map { scanned(tree, $0) }
        rows += [scanned(tree,"keep-cloud.png",placeholder: true)]
        let date = Date(timeIntervalSince1970: 0)
        for i in 0..<300 {
            let name = "keep-small-\(i).png"
            rows.append(ScannedFile(url:tree.root.appendingPathComponent(name), relativePath:name, name:name,
                                    kind:.image, byteSize:1, modified:date))
        }
        try db.store(rows, generation:1)
        var q = FileQuery(category: .images)
        q.maxLevels = 1
        q.search = "keep"
        q.filter.formats = ["png"]
        q.filter.minimum = 2
        q.filter.advanced = [.width: Bounds(45)]
        q.sort = .width
        #expect(try names(db, q) == ["keep-2.png"])
        let touched = try db.pool.read { try String.fetchAll($0, sql:"SELECT name FROM files WHERE ready>0 ORDER BY name") }
        #expect(touched == ["keep-1.png", "keep-2.png"])
        q.filter.minimum = nil
        q.search = "reject"
        #expect(try names(db,q) == ["reject.png"])
        q.filter.pendingOnly = true
        q.search = "cloud"
        #expect(try names(db,q) == ["keep-cloud.png"])
    }

    @Test func unknownSizeCanStillBeRejectedByKnownGeometry() throws {
        let tree = try Tree()
        try image(tree, "small.png", 4, 3)
        try image(tree, "large.png", 14, 13)
        let db = try Catalog(root:tree.root, directory:tree.root)
        let rows = ["small.png","large.png"].map {
            ScannedFile(url:tree.root.appendingPathComponent($0),relativePath:$0,name:$0,
                        kind:.image,byteSize:nil,modified:nil)
        }
        try db.store(rows,generation:1)
        var q = FileQuery(category:.images)
        q.filter.minimum = 1
        q.filter.pendingOnly = true
        q.filter.advanced = [.width: Bounds(10)]
        #expect(try names(db,q) == ["large.png"])
        #expect(try db.snapshot(query:q).counts.unknownSize == 1)
    }

    @Test func animationAndContentSorts() throws {
        let tree = try Tree()
        try image(tree, "big.png", 40, 10)
        try image(tree, "small.png", 10, 30)
        try image(tree, "still.gif", 21, 20, type: .gif)
        try image(tree, "anim.gif", 5, 5, frames: 2, type: .gif)
        try tree.file("notes.txt")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store(["big.png", "small.png", "still.gif", "anim.gif", "notes.txt"].map { scanned(tree, $0) }, generation: 1)
        var q = FileQuery(category: .images)
        q.filter.motion = .animated
        #expect(try names(db, q) == ["anim.gif"])
        q.filter.motion = .still
        #expect(Set(try names(db, q)) == ["big.png", "small.png", "still.gif"])
        q.filter.motion = nil
        q.sort = .width
        #expect(try names(db, q) == ["anim.gif", "small.png", "still.gif", "big.png"])
        q.sort = .height
        q.ascending = false
        #expect(try names(db, q) == ["small.png", "still.gif", "big.png", "anim.gif"])
        q.sort = .pixels
        q.ascending = true
        #expect(try names(db, q) == ["anim.gif", "small.png", "big.png", "still.gif"])
        // 全部类型按宽度排序时，没有尺寸的文件排在最后。
        q.category = .all
        #expect(try names(db, q).last == "notes.txt")
        #expect(Catalog.Sort.width.applies(to: .images) && !Catalog.Sort.width.applies(to: .audio))
        #expect(Catalog.Sort.duration.applies(to: .audio) && !Catalog.Sort.duration.applies(to: .images))
    }

    @Test func pendingViewShowsOnlyUndeterminedFiles() throws {
        let tree = try Tree()
        try image(tree, "wide.png", 40, 10)
        try image(tree, "narrow.png", 5, 10)
        try tree.file("cloud.png")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store([scanned(tree, "wide.png"), scanned(tree, "narrow.png"), scanned(tree, "cloud.png", placeholder: true)], generation: 1)
        var q = FileQuery(category: .images)
        q.filter.advanced = [.width: Bounds(20, nil)]
        let decided = try db.snapshot(query: q)
        #expect(try names(db, q) == ["wide.png"])
        #expect(decided.counts.unknownMetadata == 1)
        q.filter.pendingOnly = true
        #expect(try names(db, q) == ["cloud.png"])
    }

    @Test func detailMetricsReadOnceAndSkipCloudFiles() throws {
        let tree = try Tree()
        try image(tree, "photo.png", 12, 7)
        try tree.file("cloud.png")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store([scanned(tree, "photo.png"), scanned(tree, "cloud.png", placeholder: true)], generation: 1)
        #expect(try db.metrics([1, 2], probe: false, cancelled: { false }) == [2: Metrics(state: .cloud)])
        let read = try db.metrics([1, 2], probe: true, cancelled: { false })
        #expect(read[1] == Metrics(width: 12, height: 7, state: .ready))
        #expect(try db.metrics([1], probe: false, cancelled: { false })[1] == Metrics(width: 12, height: 7, state: .ready))
    }

    /// 原版 RecordMetadata：网格缩略图解码时读到的尺寸写进目录，列表不必再打开文件；文件已变、云端文件和已读过的行不写。
    @Test func thumbnailInfoFillsListMetricsWithoutProbing() throws {
        let tree = try Tree()
        try image(tree, "photo.png", 12, 7)
        try image(tree, "anim.gif", 6, 4, frames: 3, type: .gif)
        try image(tree, "changed.png", 9, 9)
        try tree.file("cloud.png")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store([scanned(tree, "photo.png"), scanned(tree, "anim.gif"), scanned(tree, "changed.png"),
                      scanned(tree, "cloud.png", placeholder: true)], generation: 1)
        func decoded(_ name: String) throws -> Attributes {
            let (thumbnail, info) = try ImageDecoding.thumbnailAndInfo(url: tree.root.appendingPathComponent(name), maxPixelSize: 4)
            #expect(max(thumbnail.width, thumbnail.height) <= 4)
            return try #require(info)
        }
        let photo = try decoded("photo.png"), anim = try decoded("anim.gif")
        #expect(photo.pixels?.width == 12 && photo.pixels?.height == 7 && !photo.isAnimated)
        #expect(anim.pixels?.width == 6 && anim.pixels?.height == 4 && anim.isAnimated)
        func record(_ id: Int64, _ name: String, size: Int64? = nil, _ attributes: Attributes) -> MetadataRecord {
            MetadataRecord(id: id, url: tree.root.appendingPathComponent(name), size: size ?? scanned(tree, name).byteSize ?? -1,
                           modified: 0, attributes: attributes)
        }
        try db.record([
            record(1, "photo.png", photo),
            record(2, "anim.gif", anim),
            // 解码时文件已和目录里的不同：不写。
            record(3, "changed.png", size: (scanned(tree, "changed.png").byteSize ?? 0) + 1, try decoded("changed.png")),
            record(4, "cloud.png", size: 0, photo),
        ])
        let known = try db.metrics([1, 2, 3, 4], probe: false, cancelled: { false })
        #expect(known[1] == Metrics(width: 12, height: 7, state: .ready))
        #expect(known[2] == Metrics(width: 6, height: 4, state: .ready))
        #expect(known[3] == nil && known[4] == Metrics(state: .cloud))
        // 已读过的行不再被覆盖；写入的信息与补读相同，可供筛选；创建日期和补读一样从文件属性读。
        try db.record([record(1, "photo.png", anim)])
        #expect(try db.metrics([1], probe: false, cancelled: { false })[1] == Metrics(width: 12, height: 7, state: .ready))
        #expect(try db.metrics([3], probe: true, cancelled: { false })[3] == Metrics(width: 9, height: 9, state: .ready))
        var q = FileQuery(category: .images)
        q.filter.motion = .animated
        #expect(try names(db, q) == ["anim.gif"])
        let created = try db.pool.read { db in try Double.fetchAll(db, sql: "SELECT created FROM files WHERE id IN (1,3) ORDER BY id") }
        #expect(created.count == 2)
    }

    /// 原版 ApplyMediaMetadata：读封面时读到的时长和编码写进目录，与补读写入的相同。
    @Test func coverInfoFillsDurationsLikeTheProbe() throws {
        let tree = try Tree()
        try tree.file("clip.mov")
        try tree.file("other.mov")
        let db = try Catalog(root: tree.root, directory: tree.root)
        try db.store([scanned(tree, "clip.mov"), scanned(tree, "other.mov")], generation: 1)
        var media = Attributes()
        media.width = 1920; media.height = 1080; media.milliseconds = 8000; media.fps = 30; media.video = "HEVC"; media.audio = "AAC"
        let size = scanned(tree, "clip.mov").byteSize ?? -1
        try db.record([MetadataRecord(id: 1, url: tree.root.appendingPathComponent("clip.mov"), size: size, modified: 0, attributes: media)])
        let known = try db.metrics([1, 2], probe: false, cancelled: { false })
        #expect(known[1] == Metrics(width: 1920, height: 1080, milliseconds: 8000, state: .ready))
        #expect(known[2] == nil)
        let row = try db.pool.read { db in try Row.fetchOne(db, sql: "SELECT rate, vcodec, acodec FROM files WHERE id=1") }
        #expect(row?["rate"] == 30.0 && row?["vcodec"] == "HEVC" && row?["acodec"] == "AAC")
    }

    @Test func hiddenFilesFollowTheShowHiddenChoice() throws {
        let tree = try Tree()
        for name in ["visible.jpg", ".dot.jpg", ".cache/inner.jpg", ".Spotlight-V100/store.jpg", "A/.x/deep.jpg"] {
            try tree.file(name)
        }
        func listed(hidden: Bool) -> Set<String> {
            var files = Set<String>()
            DirectoryScanner.run(root: tree.root, batchSize: 64, flushInterval: .seconds(60), isCancelled: { false },
                                 emit: { if case .files(let batch) = $0 { files.formUnion(batch.map(\.relativePath)) } },
                                 scope: ScanScope(hidden: hidden))
            return files
        }
        #expect(listed(hidden: false) == ["visible.jpg"])
        #expect(listed(hidden: true) == ["visible.jpg", ".dot.jpg", ".cache/inner.jpg", "A/.x/deep.jpg"])
        var changes = DirectoryChanges()
        changes.include(".cache/new.jpg", directory: false, dropped: false)
        #expect(changes.empty)
        changes.include(".cache/new.jpg", directory: false, dropped: false, scope: ScanScope(hidden: true))
        changes.include(".Spotlight-V100/a", directory: false, dropped: false, scope: ScanScope(hidden: true))
        #expect(changes.parents == [".cache"])
        #expect(try DirectoryScanner.checkedDirectory(root: tree.root, relative: ".cache") == nil)
        #expect(try DirectoryScanner.checkedDirectory(root: tree.root, relative: ".cache", scope: ScanScope(hidden: true)) != nil)
        #expect(try DirectoryScanner.checkedDirectory(root: tree.root, relative: ".Spotlight-V100", scope: ScanScope(hidden: true)) == nil)
    }
}
