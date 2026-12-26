import Testing
@testable import FolderLensCore

/// 固定种子的 SplitMix64，性质测试每次生成同一批输入。
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

@Suite struct ViewerPrefetchTests {
    private static let kinds: [FileKind] = [.image, .image, .image, .raw, .video, .text, .pdf, .audio, .other]

    private static func randomResults(_ rng: inout SplitMix64) -> (Snapshot, [FileKind]) {
        let count = Int.random(in: 0...40, using: &rng)
        let kinds = (0..<count).map { _ in Self.kinds.randomElement(using: &rng)! }
        let ids = (0..<count).map { Int64($0 * 7 + 3) }
        return (Snapshot(ids: ids, kinds: kinds.map(\.rawValue)), kinds)
    }

    /// 预读只取图片，按方向由近到远；相邻两张之间（含起点到第一张）只隔非图片非视频的文件；
    /// 张数不够时，下一步确实没有可取的图片（到头，或先遇到视频）。
    @Test func neighborsFollowPagingOrderAndStopAtVideos() {
        var rng = SplitMix64(state: 0x5EED_0001)
        for _ in 0..<3000 {
            let (results, kinds) = Self.randomResults(&rng)
            guard !kinds.isEmpty else { continue }
            let start = Int.random(in: 0..<kinds.count, using: &rng)
            let direction: Direction = Bool.random(using: &rng) ? .next : .previous
            let count = Int.random(in: 0...4, using: &rng)
            let found = ViewerPrefetch.neighbors(in: results, from: start, direction: direction, count: count)
            #expect(found.count <= count)
            var cursor = start
            for index in found {
                #expect(kinds[index].hasImageThumbnail)
                #expect((index - cursor) * direction.rawValue > 0)
                for skipped in stride(from: cursor + direction.rawValue, to: index, by: direction.rawValue) {
                    #expect(!kinds[skipped].hasImageThumbnail && kinds[skipped] != .video)
                }
                cursor = index
            }
            if found.count < count {
                // 从最后一张往前找：遇到图片之前必须先遇到视频或到头。
                var i = cursor + direction.rawValue
                while kinds.indices.contains(i), !kinds[i].hasImageThumbnail, kinds[i] != .video { i += direction.rawValue }
                #expect(!kinds.indices.contains(i) || kinds[i] == .video)
            }
        }
    }

    /// 预读范围内有帧的全部保留，当前帧总保留；范围外只留看过的，且不超过 14 张；
    /// 当前帧以外的字节数不超过预算（范围本身已超出时，不再加入历史）；
    /// 历史按最近看过的先后取：没留下的较新的一张，必然是加上它就超出预算。
    @Test func retainedFramesStayInsideBudget() {
        var rng = SplitMix64(state: 0x5EED_0002)
        for _ in 0..<3000 {
            let pool = (0..<Int.random(in: 0...30, using: &rng)).map { Int64($0) }
            var bytes = [Int64: Int]()
            for id in pool where Int.random(in: 0..<4, using: &rng) > 0 { bytes[id] = Int.random(in: 1...40, using: &rng) }
            let shuffled = pool.shuffled(using: &rng)
            let wanted = Array(shuffled.prefix(Int.random(in: 0...min(5, shuffled.count), using: &rng)))
            let current = wanted.first ?? pool.randomElement(using: &rng)
            let recent = Array(pool.shuffled(using: &rng).prefix(Int.random(in: 0...pool.count, using: &rng)))
            let budget = Int.random(in: 0...200, using: &rng)
            let keep = ViewerPrefetch.retained(wanted: wanted, current: current, recent: recent, bytes: bytes, budget: budget)

            #expect(keep.allSatisfy { bytes[$0] != nil })
            for id in wanted where bytes[id] != nil { #expect(keep.contains(id)) }
            if let current, bytes[current] != nil { #expect(keep.contains(current)) }
            let fixed = Set(wanted).union(current.map { [$0] } ?? []).filter { bytes[$0] != nil }
            let history = keep.subtracting(fixed)
            #expect(history.isSubset(of: Set(recent)))
            #expect(history.count <= ViewerPrefetch.historyEntries)
            let base = fixed.reduce(0) { $1 == current ? $0 : $0 + bytes[$1]! }
            let used = keep.reduce(0) { $1 == current ? $0 : $0 + bytes[$1]! }
            #expect(used <= max(budget, base))
            if history.count < ViewerPrefetch.historyEntries {
                // 按先后逐张核对：被跳过的较新一张，加上它当时已用的字节就超出预算。
                var running = base
                for id in recent where !fixed.contains(id) {
                    guard let size = bytes[id] else { continue }
                    if history.contains(id) { running += size } else { #expect(running + size > budget) }
                }
            }
        }
    }

    @Test func budgetFollowsTheOriginalLimits() {
        #expect(ViewerPrefetch.budget(physicalMemory: 16 << 30) == 128 << 20)
        #expect(ViewerPrefetch.budget(physicalMemory: 8 << 30) == 64 << 20)
        #expect(ViewerPrefetch.budget(physicalMemory: 4 << 30) == 64 << 20)
        #expect(ViewerPrefetch.budget(physicalMemory: 64 << 30) == 384 << 20)
        #expect(ViewerPrefetch.budget(physicalMemory: 1 << 40) == 384 << 20)
        // 4K 全屏一帧约 33 MB：128 MiB 预算翻页方向读三张，64 MiB 读一张；最少一张。
        #expect(ViewerPrefetch.lookahead(frameBytes: 3840 * 2160 * 4, budget: 128 << 20) == 3)
        #expect(ViewerPrefetch.lookahead(frameBytes: 3840 * 2160 * 4, budget: 64 << 20) == 1)
        #expect(ViewerPrefetch.lookahead(frameBytes: 1 << 30, budget: 64 << 20) == 1)
        #expect(ViewerPrefetch.lookahead(frameBytes: 1, budget: 384 << 20) == 3)
    }
}
