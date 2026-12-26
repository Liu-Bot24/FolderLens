import Foundation
import Testing
@testable import FolderLensCore

@Suite struct PlaylistTests {
    private func temporary() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensPlaylist-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func writesOrderedPathsWithOwnershipHeader() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries = [(index: 3, url: URL(fileURLWithPath: "/a/第一 段.mp4")), (index: 9, url: URL(fileURLWithPath: "/b/2.mov"))]
        let batch = try Playlist.write(entries, into: folder, now: Date(timeIntervalSince1970: 1000))
        #expect(batch.count == 2 && batch.first == 3 && batch.last == 9)
        let text = try String(contentsOf: batch.url, encoding: .utf8)
        #expect(text == "#EXTM3U\n#FolderLens-Playlist-v1:1000\n/a/第一 段.mp4\n/b/2.mov\n")
        #expect(batch.url.lastPathComponent.count == 37)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [batch.url.lastPathComponent])
    }

    @Test func rejectsEmptyOversizedAndControlCharacters() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: PlaylistError.self) { try Playlist.write([], into: folder) }
        let many = (0...Playlist.limit).map { (index: $0, url: URL(fileURLWithPath: "/v/\($0).mp4")) }
        #expect(throws: PlaylistError.self) { try Playlist.write(many, into: folder) }
        #expect(throws: PlaylistError.self) { try Playlist.write([(index: 0, url: URL(fileURLWithPath: "/v/a\nb.mp4"))], into: folder) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func cleanupRemovesOnlyOwnOldPlaylists() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date(timeIntervalSince1970: 200_000)
        let old = try Playlist.write([(index: 0, url: URL(fileURLWithPath: "/v/1.mp4"))], into: folder, now: now.addingTimeInterval(-25 * 3600))
        let fresh = try Playlist.write([(index: 0, url: URL(fileURLWithPath: "/v/1.mp4"))], into: folder, now: now.addingTimeInterval(-3600))
        let user = folder.appendingPathComponent("我的列表.m3u8")
        try Data("#EXTM3U\n/v/1.mp4\n".utf8).write(to: user)
        let unmarked = folder.appendingPathComponent(String(repeating: "a", count: 32) + ".m3u8")
        try Data("#EXTM3U\n/v/1.mp4\n/v/2.mp4\n".utf8).write(to: unmarked)
        #expect(Playlist.cleanup(folder, now: now) == 1)
        let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(!left.contains(old.url.lastPathComponent))
        #expect(left == [fresh.url.lastPathComponent, user.lastPathComponent, unmarked.lastPathComponent])
    }
}
