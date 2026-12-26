import Foundation

/// 查看器的预读和帧缓存规则（原版 MainWindow.Prefetch）：预读按画布完整适屏尺寸，先顾翻页方向；
/// 看过的帧按最近显示的先后保留在预算内。
public enum ViewerPrefetch {
    /// 原版 FitHistoryEntries：预读范围之外最多保留的已看帧数。
    public static let historyEntries = 14

    /// 原版 PreparedPrefetchLimit：软上限（物理内存的 1/8，最多 6 GiB）的 1/16，夹在 64–384 MiB。
    /// 当前显示的帧不计在内。
    public static func budget(physicalMemory: UInt64) -> Int {
        let soft = min(UInt64(6) << 30, physicalMemory / 8)
        return Int(min(max(soft / 16, UInt64(64) << 20), UInt64(384) << 20))
    }

    /// 翻页方向预读几张：反方向一张之外，预算按画布大小一帧的字节数还能放几张就预读几张，至少一张、至多三张。
    /// 三个解码线程按每张约 0.1 秒计，可以跟上每 50 ms 一次的连续翻页。
    public static func lookahead(frameBytes: Int, budget: Int) -> Int {
        max(1, min(3, budget / max(1, frameBytes) - 1))
    }

    /// 从 index 起按 direction 预读的位置，由近到远。每一步：紧邻的是图片就取它（翻页键先到）；
    /// 否则取滚轮会到的下一张图片或视频，是图片才取。中间隔着视频时停下，不越过去预读。
    public static func neighbors(in results: any Results, from index: Int, direction: Direction, count: Int) -> [Int] {
        var found = [Int](), cursor = index
        while found.count < count, let next = step(results, from: cursor, direction) {
            found.append(next)
            cursor = next
        }
        return found
    }

    static func step(_ results: any Results, from index: Int, _ direction: Direction) -> Int? {
        for category in [Category.all, .media] {
            if let n = results.adjacent(to: index, direction: direction, category: category),
               results.kind(at: n)?.hasImageThumbnail == true { return n }
        }
        return nil
    }

    /// 要保留的帧。预读范围（wanted）内的全部保留；其余只留看过的（recent，新的在前），
    /// 按先后放进预算剩下的部分，最多 historyEntries 张。当前帧不占预算。
    public static func retained(wanted: [Int64], current: Int64?, recent: [Int64], bytes: [Int64: Int], budget: Int) -> Set<Int64> {
        var keep = Set(wanted.filter { bytes[$0] != nil })
        if let current, bytes[current] != nil { keep.insert(current) }
        var used = keep.reduce(0) { $1 == current ? $0 : $0 + bytes[$1]! }
        var history = 0
        for id in recent where history < historyEntries && !keep.contains(id) {
            guard let size = bytes[id], used + size <= budget else { continue }
            keep.insert(id)
            used += size
            history += 1
        }
        return keep
    }
}
