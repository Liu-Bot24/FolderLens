import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import FolderLensCore

/// 原版剪切粘贴、移动到…与拖入：不覆盖、保留两者编号、同卷改名、跨卷拷贝后移除原项目。
@Suite struct TransferTests {
    typealias Tree = DirectoryScannerTests.TempTree

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    private func leftovers(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(Transfer.temporaryPrefix) }
    }
    private func run(_ plan: TransferPlan, _ policy: ConflictPolicy = .keepBoth, flag: CancellationFlag = CancellationFlag()) -> TransferResult {
        Transfer.run(plan, policy: policy, flag: flag) { _ in }
    }

    @Test func copyKeepsBothAndNeverOverwrites() throws {
        let tree = try Tree()
        try tree.file("src/a.jpg", bytes: 10)
        try tree.file("dest/a.jpg", bytes: 3)
        let source = tree.root.appendingPathComponent("src/a.jpg"), dest = tree.root.appendingPathComponent("dest")
        let plan = try Transfer.plan([source], into: dest, action: .copy) { false }
        #expect(plan.items.count == 1 && plan.conflicts.count == 1 && plan.bytes == 10)
        let result = run(plan)
        #expect(result.failures.isEmpty && result.completed.count == 1)
        #expect(result.completed.first?.target.lastPathComponent == "a 2.jpg")
        #expect(try Data(contentsOf: dest.appendingPathComponent("a.jpg")).count == 3)
        #expect(try Data(contentsOf: dest.appendingPathComponent("a 2.jpg")).count == 10)
        #expect(exists(source) && leftovers(dest).isEmpty)
        // 跳过：两边都不变。
        let skipped = run(try Transfer.plan([source], into: dest, action: .move) { false }, .skip)
        #expect(skipped.skipped == 1 && skipped.completed.isEmpty && exists(source))
    }

    @Test func moveOnSameVolumeRenamesAndSameFolderRules() throws {
        let tree = try Tree()
        try tree.file("src/b.txt", bytes: 4)
        try tree.file("dest/c.txt", bytes: 2)
        let source = tree.root.appendingPathComponent("src/b.txt"), dest = tree.root.appendingPathComponent("dest")
        let plan = try Transfer.plan([source], into: dest, action: .move) { false }
        #expect(plan.items.first?.sameVolume == true && plan.bytes == 0)
        let moved = run(plan)
        #expect(moved.completed.count == 1 && !exists(source) && exists(dest.appendingPathComponent("b.txt")))
        // 已在目标文件夹中：拷贝自动编号，移动跳过。
        let own = dest.appendingPathComponent("c.txt")
        let copy = run(try Transfer.plan([own], into: dest, action: .copy) { false })
        #expect(copy.completed.first?.target.lastPathComponent == "c 2.txt")
        let same = run(try Transfer.plan([own], into: dest, action: .move) { false })
        #expect(same.skipped == 1 && exists(own))
    }

    @Test func crossVolumeMoveCopiesFolderThenRemovesSource() throws {
        let tree = try Tree()
        try tree.file("src/album/one.jpg", bytes: 100)
        try tree.file("src/album/deep/two.jpg", bytes: 50)
        let source = tree.root.appendingPathComponent("src/album"), dest = tree.root.appendingPathComponent("dest")
        try tree.directory("dest")
        var plan = try Transfer.plan([source], into: dest, action: .move) { false }
        // 模拟跨卷：改走拷贝后移除原项目的路径。
        plan.items[0].sameVolume = false
        plan.items[0].bytes = 150
        let reports = Mutex<[TransferStatus]>([])
        let result = Transfer.run(plan, policy: .keepBoth, flag: CancellationFlag()) { status in
            reports.withLock { $0.append(status) }
        }
        #expect(result.failures.isEmpty && result.retained.isEmpty && result.completed.count == 1)
        #expect(!exists(source))
        #expect(try Data(contentsOf: dest.appendingPathComponent("album/deep/two.jpg")).count == 50)
        let last = reports.withLock { $0.last }
        #expect(last?.done == 1 && last?.totalBytes == 150 && leftovers(dest).isEmpty)
    }

    @Test func rejectsFolderIntoItselfChangedIdentityAndStops() throws {
        let tree = try Tree()
        try tree.file("x/sub/f.txt")
        try tree.file("y.txt")
        let folder = tree.root.appendingPathComponent("x")
        let inside = try Transfer.plan([folder], into: folder.appendingPathComponent("sub"), action: .move) { false }
        #expect(inside.items.isEmpty && inside.problems.first?.contains("不能放进它自身之中") == true)
        let file = tree.root.appendingPathComponent("y.txt")
        let changed = try Transfer.plan([file], identities: [file.path: "0/0"], into: folder, action: .move) { false }
        #expect(changed.items.isEmpty && changed.problems.first?.contains("身份已变化") == true)
        let flag = CancellationFlag()
        flag.set()
        let stopped = run(try Transfer.plan([file], into: folder, action: .copy) { false }, flag: flag)
        #expect(stopped.cancelled && stopped.completed.isEmpty && leftovers(folder).isEmpty)
        #expect(throws: (any Error).self) { try Transfer.plan([file], into: tree.root.appendingPathComponent("none"), action: .copy) { false } }
    }

    /// 目标中的同名文件夹正是源所在的上层文件夹时，替换不会把源一起移走。
    @Test func replaceNeverTrashesTheSourcesOwnFolder() throws {
        let tree = try Tree()
        try tree.file("x/y/y/z.txt")
        let source = tree.root.appendingPathComponent("x/y/y"), dest = tree.root.appendingPathComponent("x")
        let plan = try Transfer.plan([source], into: dest, action: .move) { false }
        #expect(plan.items.first?.conflict == true && plan.items.first?.encloses == true)
        let result = run(plan, .replace)
        #expect(result.completed.first?.target.lastPathComponent == "y 2")
        #expect(exists(dest.appendingPathComponent("y")) && exists(dest.appendingPathComponent("y 2/z.txt")))
    }

    @Test func propertiesReadHeadersWithoutDecoding() async throws {
        let tree = try Tree()
        let url = tree.root.appendingPathComponent("p.png")
        let context = CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
        let file = ScannedFile(url: url, relativePath: "p.png", name: "p.png", kind: .image, byteSize: nil, modified: nil)
        let rows = Dictionary(await FileProperties.read(file, path: ("相对路径", "p.png")), uniquingKeysWith: { a, _ in a })
        #expect(rows["编码尺寸"] == "4 × 3" && rows["显示尺寸"] == "4 × 3" && rows["透明通道"] == "有")
        #expect(rows["大小"]?.contains("字节") == true && rows["相机"] == "未知" && rows["未能读取的信息"] == nil)
        let missing = ScannedFile(url: tree.root.appendingPathComponent("none.png"), relativePath: "none.png", name: "none.png",
                                  kind: .image, byteSize: nil, modified: nil)
        let gone = Dictionary(await FileProperties.read(missing, path: ("相对路径", "none.png")), uniquingKeysWith: { a, _ in a })
        #expect(gone["大小"] == "未知" && gone["未能读取的信息"] != nil)
    }
}
