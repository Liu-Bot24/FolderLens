import CoreGraphics
import Foundation
import Testing
@testable import FolderLensCore

@Suite struct ThumbnailStoreTests {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensThumbs-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func image(_ width: Int, _ height: Int, alpha: Bool) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: alpha ? 0.5 : 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func file(_ path: String, size: Int64 = 100, modified: Double = 1000) -> ScannedFile {
        ScannedFile(url: URL(fileURLWithPath: path), relativePath: "a.jpg", name: "a.jpg", kind: .image,
                    byteSize: size, modified: Date(timeIntervalSince1970: modified), identity: "1/2")
    }

    @Test func roundTripKeepsImageAndDetails() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThumbnailStore(directory: folder, minimumFree: 0)
        let key = try #require(ThumbnailStore.key("image", file("/x/a.jpg"), edge: 256))
        #expect(store.load(key) == nil)
        var record = ThumbnailStore.Record(image: image(40, 30, alpha: true))
        record.width = 4000
        record.height = 3000
        record.origin = 1
        record.frames = 7
        store.save(key, record)
        let loaded = try #require(store.load(key))
        #expect(loaded.image?.width == 40 && loaded.image?.height == 30)
        #expect(loaded.width == 4000 && loaded.height == 3000 && loaded.origin == 1 && loaded.frames == 7 && loaded.seconds == nil)
        let decoded = try #require(DecodedImage(record: loaded))
        #expect(decoded.badge == "相机预览（40×30）" && decoded.frameCount == 7)

        let cover = try #require(ThumbnailStore.key("cover", file("/x/v.mp4"), edge: 320))
        var audio = ThumbnailStore.Record(image: nil)
        audio.seconds = 61.5
        audio.audio = true
        store.save(cover, audio)
        let media = try #require(store.load(cover))
        #expect(media.image == nil && media.seconds == 61.5 && media.audio)
        let stats = store.statistics()
        #expect(stats.entries == 2 && stats.hits == 2 && stats.misses == 1 && stats.stores == 2)
    }

    @Test func keyChangesWithVersionAndSize() throws {
        let a = ThumbnailStore.key("image", file("/x/a.jpg"), edge: 256)
        #expect(a != nil)
        #expect(a != ThumbnailStore.key("image", file("/x/a.jpg", modified: 1001), edge: 256))
        #expect(a != ThumbnailStore.key("image", file("/x/a.jpg", size: 101), edge: 256))
        #expect(a != ThumbnailStore.key("image", file("/x/a.jpg"), edge: 384))
        #expect(a != ThumbnailStore.key("cover", file("/x/a.jpg"), edge: 256))
        #expect(a != ThumbnailStore.key("image", file("/x/b.jpg"), edge: 256))
        let unknown = ScannedFile(url: URL(fileURLWithPath: "/x/a.jpg"), relativePath: "a.jpg", name: "a.jpg", kind: .image,
                                  byteSize: nil, modified: nil)
        #expect(ThumbnailStore.key("image", unknown, edge: 256) == nil)
    }

    @Test func trimRemovesOldAndLeastRecentAndClearKeepsOtherFiles() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try ThumbnailStore(directory: folder, limitBytes: 1 << 20, limitEntries: 10, minimumFree: 0)
        let picture = image(16, 16, alpha: false)
        var keys: [String] = []
        for i in 0..<14 {
            let key = try #require(ThumbnailStore.key("image", file("/x/\(i).jpg"), edge: 128))
            store.save(key, ThumbnailStore.Record(image: picture))
            // 越早写入越久未用。
            var times = [timeval(tv_sec: 1_000_000 + i * 60, tv_usec: 0), timeval(tv_sec: 1_000_000 + i * 60, tv_usec: 0)]
            utimes(folder.appendingPathComponent(key + ".flt").path, &times)
            keys.append(key)
        }
        let mine = folder.appendingPathComponent("不是缓存.txt")
        try Data("keep".utf8).write(to: mine)
        let now = Date(timeIntervalSince1970: 1_000_000 + 13 * 60 + 10)
        let cleanup = store.trim(now: now)
        #expect(cleanup.entries == 5)
        #expect(store.statistics().entries == 9)
        // 读取会刷新最近使用时间，这一项不会因过期被清理。
        #expect(store.load(keys[0]) == nil && store.load(keys[4]) == nil && store.load(keys[5]) != nil)
        let aged = store.trim(now: now.addingTimeInterval(8 * 86400))
        #expect(aged.entries == 8)
        #expect(store.statistics().entries == 1)
        #expect(store.clear().entries == 1)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(left == [ThumbnailStore.marker, mine.lastPathComponent])
    }
}
