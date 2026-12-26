import Foundation
import Testing
@testable import FolderLensCore

/// 原版 Capacity 与 PhysicalCapacityScanner：汇总、层级排名、分布，以及独立的文件夹统计。
@Suite struct CapacityTests {
    typealias Tree = DirectoryScannerTests.TempTree

    private let rows = Capacity.rollup([
        "": (1, 10), "A": (2, 100), "A/x": (1, 1000), "A/x/deep": (1, 5), "B": (0, 0), "B/y": (3, 30), "C/z": (1, 7),
    ])

    @Test func rollupFillsAncestors() {
        #expect(rows[""]?.files == 9 && rows[""]?.bytes == 1152)
        #expect(rows["A"] == CapacityRow(path: "A", directFiles: 2, files: 4, directBytes: 100, bytes: 1105))
        #expect(rows["C"] == CapacityRow(path: "C", files: 1, bytes: 7))
        #expect(rows["B"]?.files == 3 && rows["B"]?.directFiles == 0)
    }

    @Test func rankAndShares() {
        #expect(Capacity.rank(rows, in: "", depth: 1).map(\.path) == ["A", "B", "C"])
        // 第 2 级：B 和 C 只有一层子文件夹，A/x 列出；没有更深分支的浅层文件夹不重复列出。
        #expect(Capacity.rank(rows, in: "", depth: 2).map(\.path) == ["A/x", "B/y", "C/z"])
        #expect(Capacity.rank(rows, in: "", depth: 3).map(\.path) == ["B/y", "C/z", "A/x/deep"])
        #expect(Capacity.rank(rows, in: "A", depth: 1).map(\.label) == ["x"])
        let first = Capacity.rank(rows, in: "", depth: 1)[0]
        #expect(first.fraction == 1105.0 / 1152.0 && !first.direct)
        let shares = Capacity.shares(rows, in: "", depth: 1, maximum: 2)
        #expect(shares.map(\.label) == ["A", "B", "其他子文件夹（1 项）", "未列入排名的直属文件"])
        #expect(shares[2].bytes == 7 && shares[3].bytes == 10 && shares[3].files == 1 && shares[3].direct)
        #expect(Capacity.depth(rows, in: "") == 3 && Capacity.depth(rows, in: "B/y") == 0)
        #expect(Capacity.rank(rows, in: "missing", depth: 1).isEmpty)
    }

    @Test func scannerCountsAllButSkippedAndOtherTrees() throws {
        let tree = try Tree()
        try tree.file("top.bin", bytes: 3)
        try tree.file("A/a.bin", bytes: 5)
        try tree.file("A/.hidden.bin", bytes: 7)
        try tree.file("A/Skip/s.bin", bytes: 11)
        try tree.file("B/Bundle.app/Contents/x", bytes: 13)
        try tree.file("B/Bundle.app/Contents/y", bytes: 17)
        try tree.file(".Spotlight-V100/store", bytes: 19)
        try tree.directory("Empty")
        try FileManager.default.createSymbolicLink(at: tree.root.appendingPathComponent("link"), withDestinationURL: tree.root.appendingPathComponent("A"))
        var reports = 0
        let report = CapacityScanner.scan(root: tree.root, skip: ["A/Skip"], cancelled: { false }) { _ in reports += 1 }
        #expect(report.state == .ready && report.pending == 0 && report.unresolvable == 0)
        #expect(report.rows["A"]?.files == 2 && report.rows["A"]?.bytes == 12)
        #expect(report.rows["A/Skip"] == nil && report.rows[".Spotlight-V100"] == nil && report.rows["link"] == nil)
        // 软件包按一个文件计入所在文件夹，大小为其内容之和，不展开为文件夹。
        #expect(report.rows["B"]?.directFiles == 1 && report.rows["B"]?.bytes == 30 && report.rows["B/Bundle.app"] == nil)
        #expect(report.rows["Empty"]?.files == 0)
        #expect(report.rows[""]?.files == 4 && report.rows[""]?.bytes == 45)
        let stopped = CapacityScanner.scan(root: tree.root, skip: [], cancelled: { true }) { _ in }
        #expect(stopped.state == .cancelled && !stopped.complete)
    }
}
