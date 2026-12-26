import AppKit
import FolderLensCore

/// 画面现在需要的原图块。
struct TileNeed: Equatable {
    /// 看得到的块：都读好之前标签显示“正在读取原图”。
    var visible: Set<TileKey>
    /// 放大画面外面一圈（原版 ImageViewport.VisibleTiles 的 padding 1）：看得到的读完再读，稍微平移时已是原图。
    var around: Set<TileKey> = []
    /// 长按放大或放大镜（原版 lensTiles，padding 0）：松开后保留。
    var hold = false
}

/// 请求原图块时画面的缩放和旋转：变了说明做了缩放或旋转操作。
struct TileView: Equatable {
    var zoom: CGFloat?
    var turns: Int
}

/// 原版的原图细节（LoadVisibleTiles、LoadMagnifierPixels）：放大、长按放大或用局部放大镜时，只读取需要的
/// 1024 像素见方的块，按原始分辨率画在适屏帧上面，不把整张图展开。块属于当前这张图，换图时丢弃。
/// 保留规则同原版：放大画面丢掉新范围（含外面一圈）以外的块，回到适屏时不丢；放大镜和长按移动时丢掉范围以外的块，
/// 松开后保留（keepDetails），缩放或旋转时丢掉（ResetViewerGesture）。
@MainActor
final class DetailTiles {
    /// 原版 TileBitmapLimit：要读的块超过 256 MiB 时不读，画面用适屏帧。
    static let limit = 256 << 20

    enum State: Equatable {
        /// 画面不需要原图细节。
        case idle
        case loading
        /// 看得到的块都已读好。
        case ready
        /// 要读的块超过上限，画面用适屏帧。
        case tooLarge
        /// 这张图读取失败，换图前不再重试。
        case failed(String)
    }

    private(set) var tiles: [TileKey: CGImage] = [:]
    private(set) var state = State.idle
    /// 读取失败的原因，换图时清除。
    private(set) var error: Error?
    /// 完成的读取次数（每次读一行中连续的若干块）。
    private(set) var reads = 0
    private(set) var url: URL?
    private(set) var width = 0
    private(set) var height = 0
    /// 读好一批块或状态变化后调用。
    var onChange: (() -> Void)?
    /// 验证用：最近一次从开始读取到看得到的块全部读好所用的毫秒数。
    private(set) var lastLoadMs: Double?
    private var loadingSince: CFTimeInterval?

    /// 当前要读的块；nil 表示适屏且没有按住，不再读。
    private(set) var need: TileNeed?
    /// 放大画面最近一次要的块（看得到的和外面一圈）。
    private var viewKeys = Set<TileKey>()
    /// 长按或放大镜最近一次要的块。
    private var holdKeys = Set<TileKey>()
    private var token = CancellationFlag()
    private var running = false
    /// 只在读取队列上使用：当前这张图打开后的读取器，每块都从它读，JPG 的扫描只做一次。
    private final class Opener: @unchecked Sendable { var tiles: ImageTiles? }
    private var opener = Opener()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "FolderLens.Tiles"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()

    var bytes: Int { tiles.values.reduce(0) { $0 + $1.bytesPerRow * $1.height } }

    /// 换图时调用，url 为 nil 表示当前画面不能按块读取：放弃进行中的读取，丢掉旧图的块。
    func reset(_ url: URL?, width: Int = 0, height: Int = 0) {
        token.abandon()
        token = CancellationFlag()
        opener = Opener()
        tiles = [:]
        need = nil
        viewKeys = []
        holdKeys = []
        running = false
        error = nil
        self.url = url
        self.width = url == nil ? 0 : width
        self.height = url == nil ? 0 : height
        if state != .idle {
            state = .idle
            onChange?()
        }
    }

    /// 画面现在需要的块；nil 表示适屏且没有按住：不再读，已读的块留着（原版适屏时不丢，松开放大镜时保留）。
    func request(_ need: TileNeed?) {
        let before = state
        defer { if state != before { onChange?() } }
        guard url != nil, let need, !need.visible.isEmpty else {
            self.need = nil
            if case .failed = state { return }
            state = .idle
            return
        }
        if case .failed = state { self.need = nil; return }
        let wanted = need.visible.union(need.around)
        guard ImageTiles.bytes(wanted, width: width, height: height) <= Self.limit else {
            // 原版放大画面超过上限时丢掉已读的块；放大镜超过上限时只报“当前区域过大”。
            self.need = nil
            if !need.hold {
                viewKeys = []
                trim()
            }
            state = .tooLarge
            return
        }
        self.need = need
        if need.hold { holdKeys = wanted } else { viewKeys = wanted }
        trim()
        if need.visible.allSatisfy({ tiles[$0] != nil }) {
            markReady()
        } else if state != .loading {
            loadingSince = CACurrentMediaTime()
            state = .loading
        }
        load()
    }

    /// 原版 RunViewerAction 和滚轮缩放先 ResetViewerGesture()：缩放或旋转后丢掉长按和放大镜读的块。
    func dropHold() {
        guard need?.hold != true, !holdKeys.isEmpty else { return }
        holdKeys = []
        trim()
    }

    /// 原版 OnPrefetchMemoryPressure：内存紧张时只留看得到的块，外面一圈等下次移动再读。
    func release() {
        guard let need else {
            viewKeys = []
            holdKeys = []
            trim()
            return
        }
        self.need?.around = []
        viewKeys = need.hold ? [] : need.visible
        holdKeys = need.hold ? need.visible : []
        trim()
    }

    private func markReady() {
        if state == .loading, let loadingSince { lastLoadMs = (CACurrentMediaTime() - loadingSince) * 1000 }
        state = .ready
    }

    /// 先读看得到的块，读完再读外面一圈；每次读最上面一行里缺的、最左边连续的一段，读完再看还缺什么（期间画面可能已经移动）。
    private func load() {
        guard !running, let url, let need else { return }
        var missing = need.visible.filter { tiles[$0] == nil }
        if missing.isEmpty { missing = need.around.filter { tiles[$0] == nil } }
        guard let row = missing.map(\.row).min() else { return }
        let columns = Set(missing.filter { $0.row == row }.map(\.column))
        guard let first = columns.min() else { return }
        var end = first
        while columns.contains(end + 1) { end += 1 }
        running = true
        let token = token, opener = opener, width = width, height = height, last = end
        queue.addOperation { [weak self] in
            guard !token.abandoned else { return }
            let result = Result { () throws -> TileBatch in
                try autoreleasepool {
                    if opener.tiles == nil { opener.tiles = try ImageTiles(url: url, width: width, height: height) }
                    return try opener.tiles!.row(row, columns: first...last)
                }
            }
            Task { @MainActor in self?.finish(result, token: token) }
        }
    }

    private func finish(_ result: Result<TileBatch, Error>, token: CancellationFlag) {
        guard token === self.token else { return }
        running = false
        reads += 1
        switch result {
        case .success(let batch):
            for (key, tile) in batch.tiles where tiles[key] == nil { tiles[key] = tile }
            trim()
            if let need, state == .loading, need.visible.allSatisfy({ tiles[$0] != nil }) { markReady() }
            load()
        case .failure(let error):
            need = nil
            self.error = error
            state = .failed((error as? LocalizedError)?.errorDescription ?? ImageViewer.failureMessage(error))
        }
        onChange?()
    }

    /// 只留放大画面和长按、放大镜最近一次要的块。
    private func trim() {
        tiles = tiles.filter { viewKeys.contains($0.key) || holdKeys.contains($0.key) }
    }
}

extension CGImage {
    /// 没有透明通道。
    var opaque: Bool {
        switch alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: true
        default: false
        }
    }
}
