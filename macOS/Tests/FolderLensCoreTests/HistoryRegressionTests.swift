import Foundation
import GRDB
import Testing
@testable import FolderLensCore

/// 固定种子的 SplitMix64，生成可复现的随机样例。
struct RegressionSeed: RandomNumberGenerator {
    var state: UInt64 = 0x1218_0000_0000_1001
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func pick(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

/// 修过的缺陷（bc4b2d7）各写成一类输入的检查：修复前的代码在这些输入上失败。
struct HistoryRegressionTests {
    typealias Tree = DirectoryScannerTests.TempTree

    /// 文件开头一大段是 ASCII、很靠后才出现 GB18030 字节：自动改用 GB 编码后，往回翻页和往回查找不能丢掉末尾的字节。
    private func lateGB(search: Bool) throws {
        var seed = RegressionSeed()
        let tree = try Tree()
        let file = ScannedFile(url: tree.root.appendingPathComponent("page.txt"), relativePath: "page.txt",
                               name: "page.txt", kind: .text, byteSize: nil, modified: nil)
        for i in 0..<48 {
            let prefix = 65536 + seed.pick(8192)
            let glyph: [UInt8] = i.isMultiple(of: 2) ? [0xd6,0xd0] : [0x94,0x39,0xfc,0x36]
            let term = String(repeating: "!", count: 1 + seed.pick(16))
            let end = prefix + glyph.count - 1 + 32768 + (search ? 8 + term.count * 4 : 0)
            var bytes = Data(repeating: 65, count: prefix)
            bytes.append(contentsOf: glyph + [0xd6,0xd0])
            bytes.append(Data(repeating: UInt8(65 + seed.pick(26)), count: end - term.count - bytes.count))
            bytes.append(contentsOf: term.utf8)
            bytes.append(66)
            try bytes.write(to: file.url)
            let source = try TextSource(file)
            try #require(source.codec == .utf8)
            if search {
                let hit = try source.find(term, from: Int64(end), backward: true, exact: true)
                try #require(hit?.start == Int64(end - term.count) && hit?.hitEnd == Int64(end))
            } else {
                let page = try source.previous(before: Int64(end))
                try #require(page.start == Int64(prefix) && page.end == Int64(end) && page.text.hasSuffix(term))
            }
            try #require(source.codec == .gb)
        }
    }

    @Test func reversePageKeepsEnd() throws { try lateGB(search: false) }
    @Test func reverseSearchIncludesSuffix() throws { try lateGB(search: true) }

    /// 扫描中途按“停止”：正在进行的筛选构建要立即看到停止（而不是被当作放弃）。
    @Test func stopPropagatesWithinBuild() throws {
        var seed = RegressionSeed()
        for revision in 0..<64 {
            let flag = CancellationFlag()
            let query = ScanQuery(QueryRequest(revision: UInt64(revision)))
            let result = try query.build(scan: flag) { _, child in
                try #require(!child.isSet)
                for _ in 0...seed.pick(9) { flag.set() }
                try #require(child.isSet && !child.abandoned)
                return .empty
            }
            try #require(result?.1 == UInt64(revision))
        }
    }

    /// 停止后高级筛选的补读也停下：未读的行保持“未知”，下次筛选时再读，不能被当成不符合。
    @Test func stoppedProbeLeavesUnknownRowsRetryable() throws {
        var seed = RegressionSeed()
        for run in 0..<8 {
            let tree = try Tree()
            let db = try Catalog(root: tree.root, directory: tree.root)
            defer { try? db.close() }
            let count = 2 + seed.pick(420)
            let known = 1 + seed.pick(count - 1)
            let files = (0..<count).map { i in
                let name = "\(i).mov"
                return ScannedFile(url: tree.root.appendingPathComponent(name), relativePath: name,
                                   name: name, kind: .video, byteSize: 1, modified: nil)
            }
            try db.store(files, generation: 1)
            try db.pool.write { try $0.execute(sql: "UPDATE files SET rate=24,ready=2 WHERE id<=?", arguments: [known]) }
            var q = FileQuery(category: .videos)
            q.filter.advanced = [.fps: Bounds(24,24)]
            let stop = CancellationFlag()
            stop.set()
            let s = try db.snapshot(query: q, cancellation: stop)
            try #require(s.count == known)
            func pending() throws -> Int? {
                try db.pool.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM files WHERE ready=0 AND rate IS NULL") }
            }
            try #require(try pending() == count - known, "批次 \(run)")
            _ = try db.snapshot(query: q)
            try #require(try pending() == 0)
        }
    }
}
