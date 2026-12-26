import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import FolderLensCore

@Suite(.serialized) struct MediaReviewTests {
    @Test func perFileTimeoutAndReuse() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let catalog = try Catalog(root: tree.root, directory: tree.root)
        let batch = (0..<512).map { CatalogTests().row("\($0).mp4", root: tree.root) }
        let calls = Mutex(0)
        let probe: @Sendable (ScannedFile) async -> FileKind? = { file in
            calls.withLock { $0 += 1 }
            do { try await Task.sleep(for: ["0.mp4", "1.mp4", "2.mp4"].contains(file.name) ? .seconds(2) : .milliseconds(3)) }
            catch { return nil }
            return file.name == "511.mp4" ? .audio : .video
        }
        var pulses = 0, intermediate = false
        try catalog.storeClassified(batch, generation: 1, cancelled: { false }, timeout: .milliseconds(250), probe: probe) { changed in
            pulses += 1
            let count = try catalog.count()
            if changed && count > 0 && count < batch.count { intermediate = true }
        }
        #expect(pulses > 1 && intermediate)
        #expect(calls.withLock { $0 } == 512)
        let known = try catalog.knownTracks(batch)
        #expect(known["511.mp4"] == .audio && known["0.mp4"] == nil)
        #expect(try catalog.count() == 512)
        try catalog.storeClassified(batch, generation: 2, cancelled: { false }, timeout: .milliseconds(80), probe: probe) { _ in }
        #expect(calls.withLock { $0 } == 515)
        #expect(try catalog.knownTracks(batch)["511.mp4"] == .audio)
        var changed = batch[511]
        changed = ScannedFile(url: changed.url, relativePath: changed.relativePath, name: changed.name,
                              kind: .video, byteSize: 43, modified: changed.modified)
        #expect(try catalog.knownTracks([changed]).isEmpty)
    }

    /// 原版：多页 TIFF 是普通文件，不进图片筛选，也不作为图片显示；单页 TIFF 仍是图片。
    @Test func multipageTIFFIsAnOrdinaryFile() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let catalog = try Catalog(root: tree.root, directory: tree.root)
        func tiff(_ name: String, pages: Int) throws -> ScannedFile {
            let url = tree.root.appendingPathComponent(name)
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, pages, nil))
            for _ in 0..<pages {
                let ctx = try #require(CGContext(data: nil, width: 8, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                CGImageDestinationAddImage(dest, try #require(ctx.makeImage()), nil)
            }
            #expect(CGImageDestinationFinalize(dest))
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ScannedFile(url: url, relativePath: name, name: name, kind: .of(fileName: name),
                               byteSize: Int64(values.fileSize ?? 0), modified: values.contentModificationDate)
        }
        let files = [try tiff("scan.tiff", pages: 2), try tiff("photo.tif", pages: 1)]
        #expect(files.allSatisfy { $0.kind == .image })
        try catalog.storeClassified(files, generation: 1, cancelled: { false }) { _ in }
        let known = try catalog.knownTracks(files)
        #expect(known["scan.tiff"] == .other && known["photo.tif"] == .image)
        #expect(throws: ImageDecodeError.multipage) { try ImageDecoding.decode(url: files[0].url, maxPixelSize: 64) }
        #expect(throws: ImageDecodeError.multipage) {
            try ImageDecoding.viewer(url: files[0].url, viewport: CGSize(width: 400, height: 300), zoom: nil)
        }
        #expect(try ImageDecoding.decode(url: files[1].url, maxPixelSize: 64).sourcePixelWidth == 8)
        // 未改动的文件重新扫描时沿用已确认的类型，不再打开。
        try catalog.storeClassified(files, generation: 2, cancelled: { false }, probe: { _ in .image }) { _ in }
        #expect(try catalog.knownTracks(files)["scan.tiff"] == .other)
    }

    @Test func cancellationDuringProbe() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let catalog = try Catalog(root: tree.root, directory: tree.root)
        let flag = CancellationFlag()
        let start = ContinuousClock.now
        try catalog.storeClassified([CatalogTests().row("slow.mov", root: tree.root)], generation: 1,
            cancelled: { flag.isSet }, probe: { _ in
                try? await Task.sleep(for: .seconds(3))
                return .video
            }) { changed in
                #expect(!changed)
                flag.set()
            }
        #expect(flag.isSet && ContinuousClock.now - start < .seconds(1))
        #expect(try catalog.count() == 0)
    }

    @Test func frameWindow() {
        let long = MediaInfo.frameWindow(600)
        #expect(long.target == 30 && long.before == 2 && long.after == 2)
        let short = MediaInfo.frameWindow(0.5)
        #expect(short.target == 0.05 && short.before == 0.025)
    }
}
