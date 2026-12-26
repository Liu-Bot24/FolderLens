import Foundation
import Testing
@testable import FolderLensCore

@Suite struct DirectoryScannerTests {
    /// Creates a unique temporary tree and removes it afterwards.
    final class TempTree {
        let root: URL
        init() throws {
            let base = ProcessInfo.processInfo.environment["FOLDERLENS_TEST_TMP"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            root = (base ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("FolderLensTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func file(_ relative: String, bytes: Int = 1) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: bytes).write(to: url)
        }
        func directory(_ relative: String) throws {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(relative), withIntermediateDirectories: true)
        }
        deinit {
            // Restore permissions changed by a test so cleanup can succeed.
            if let items = FileManager.default.enumerator(atPath: root.path) {
                for case let item as String in items {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(item).path)
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    func collect(_ root: URL, batchSize: Int = 256) async -> (files: [ScannedFile], failures: [String], summary: ScanSummary?) {
        var files: [ScannedFile] = []
        var failures: [String] = []
        var summary: ScanSummary?
        for await event in DirectoryScanner.scan(root: root, batchSize: batchSize) {
            switch event {
            case .files(let batch): files += batch
            case .directoryFailed(let path, _): failures.append(path)
            case .finished(let s): summary = s
            }
        }
        return (files, failures, summary)
    }

    @Test func listsNestedFilesBreadthFirstInNaturalOrder() async throws {
        let tree = try TempTree()
        try tree.file("b10.jpg")
        try tree.file("b2.jpg")
        try tree.file("A/x.png")
        try tree.file("A/Deep/y.png")
        try tree.file("C/z.txt", bytes: 42)
        try tree.directory("Empty")

        let result = await collect(tree.root, batchSize: 2)
        #expect(result.files.map(\.relativePath) == ["b2.jpg", "b10.jpg", "A/x.png", "C/z.txt", "A/Deep/y.png"])
        #expect(result.files.first { $0.name == "z.txt" }?.byteSize == 42)
        #expect(result.files.first { $0.name == "y.png" }?.relativeDirectory == "A/Deep")
        #expect(result.summary?.files == 5)
        #expect(result.summary?.directories == 5)
        #expect(result.summary?.cancelled == false)
        #expect(result.failures.isEmpty)
    }

    @Test func skipsHiddenFilesAndDoesNotFollowLinks() async throws {
        let tree = try TempTree()
        try tree.file("visible.jpg")
        try tree.file(".hidden.jpg")
        try tree.file(".git/config")
        try tree.file("Real/inside.jpg")
        // A link back to the root would loop forever if followed.
        try FileManager.default.createSymbolicLink(at: tree.root.appendingPathComponent("Loop"), withDestinationURL: tree.root)
        try FileManager.default.createSymbolicLink(at: tree.root.appendingPathComponent("alias.jpg"), withDestinationURL: tree.root.appendingPathComponent("visible.jpg"))

        let result = await collect(tree.root)
        #expect(result.files.map(\.relativePath) == ["visible.jpg", "Real/inside.jpg"])
        #expect(result.summary?.skippedLinks == 2)
    }

    @Test func packagesAreListedAsSingleFiles() async throws {
        let tree = try TempTree()
        try tree.file("Tool.app/Contents/Info.plist")
        let result = await collect(tree.root)
        #expect(result.files.map(\.relativePath) == ["Tool.app"])
        #expect(result.files.first?.kind == .other)
    }

    @Test func unreadableSubdirectoryIsReportedAndScanContinues() async throws {
        let tree = try TempTree()
        try tree.file("Locked/secret.jpg")
        try tree.file("Open/fine.jpg")
        let locked = tree.root.appendingPathComponent("Locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked)

        let result = await collect(tree.root)
        #expect(result.failures == ["Locked"])
        #expect(result.files.map(\.relativePath) == ["Open/fine.jpg"])
        #expect(result.summary?.failedDirectories == 1)
    }

    @Test func cancellationStopsBeforeVisitingRemainingDirectories() throws {
        let tree = try TempTree()
        for i in 0..<20 { try tree.file("D\(i)/f.jpg") }
        var directoriesSeen = 0
        var summary: ScanSummary?
        DirectoryScanner.run(
            root: tree.root, batchSize: 1, flushInterval: .seconds(60),
            isCancelled: { directoriesSeen >= 3 },
            emit: { event in
                switch event {
                case .files: directoriesSeen += 1
                case .finished(let s): summary = s
                default: break
                }
            })
        #expect(summary?.cancelled == true)
        #expect((summary?.files ?? 0) < 20)
    }

    @Test func doesNotEnterDirectoriesOnAnotherVolume() throws {
        let tree = try TempTree()
        try tree.file("local.jpg")
        try tree.file("Mounted/remote.jpg")
        try tree.file("Local/inner.jpg")
        var files: [String] = []
        var summary: ScanSummary?
        // Pretend "Mounted" is a mount point of another volume.
        DirectoryScanner.run(
            root: tree.root, batchSize: 256, flushInterval: .seconds(60),
            isCancelled: { false },
            emit: { event in
                if case .files(let batch) = event { files += batch.map(\.relativePath) }
                if case .finished(let s) = event { summary = s }
            },
            volumeOf: { url in AnyHashable(url.lastPathComponent == "Mounted" ? "other" : "root") })
        #expect(files == ["local.jpg", "Local/inner.jpg"])
        #expect(summary?.skippedMountPoints == 1)
    }

    /// A real disk image mounted inside the scanned tree must not be entered.
    @Test func doesNotEnterARealMountedDiskImage() async throws {
        let tree = try TempTree()
        try tree.file("outside.jpg")
        try tree.directory("Mounted")
        let image = tree.root.appendingPathComponent("vol.dmg")
        let mountPoint = tree.root.appendingPathComponent("Mounted")
        func hdiutil(_ args: [String]) throws -> Int32 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        }
        #expect(try hdiutil(["create", "-quiet", "-size", "4m", "-fs", "APFS", "-volname", "FLTest", image.path]) == 0)
        try #require(try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mountPoint.path, image.path]) == 0)
        defer { _ = try? hdiutil(["detach", "-quiet", "-force", mountPoint.path]) }
        try Data([1]).write(to: mountPoint.appendingPathComponent("inside.jpg"))

        let result = await collect(tree.root)
        #expect(result.files.map(\.relativePath).sorted() == ["outside.jpg", "vol.dmg"])
        #expect(result.summary?.skippedMountPoints == 1)
    }

    @Test func realVolumeIdentifiersMatchWithinOneVolume() throws {
        let tree = try TempTree()
        try tree.directory("Sub")
        let root = DirectoryScanner.volumeIdentifier(tree.root)
        #expect(root != nil)
        #expect(root == DirectoryScanner.volumeIdentifier(tree.root.appendingPathComponent("Sub")))
    }

    @Test func missingRootReportsFailure() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensMissing-\(UUID().uuidString)")
        let result = await collect(root)
        #expect(result.failures == [""])
        #expect(result.files.isEmpty)
    }
}
