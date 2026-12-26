import AppKit
import FolderLensCore

/// 全屏顶部浮层里的胶片条（原版 FullScreen.viewerStrip）：横向列出当前全部结果，
/// 单击某项即在查看器中显示它。只在顶部浮层出现时载入，复用网格的行缓存和缩略图缓存。
@MainActor
final class Filmstrip: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
    static let itemSize = NSSize(width: 92, height: 122)
    unowned let owner: ImageViewer
    let scroll = StripScrollView()
    let back = NSButton()
    let forward = NSButton()
    let collection = StripCollectionView()
    private var revision: UInt64?
    private var count = 0
    private var syncing = false
    var itemCount: Int { count }

    init(_ owner: ImageViewer) {
        self.owner = owner
        super.init()
        collection.collectionViewLayout = StripLayout()
        collection.register(GridItem.self, forItemWithIdentifier: GridItem.identifier)
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.allowsMultipleSelection = false
        collection.allowsEmptySelection = true
        collection.backgroundColors = [.clear]
        scroll.documentView = collection
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.horizontalScrollElasticity = .none
        scroll.verticalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(equalToConstant: Self.itemSize.height).isActive = true
        for (button, icon, label) in [(back, "chevron.left.circle.fill", "上一页缩略图"),
                                      (forward, "chevron.right.circle.fill", "下一页缩略图")] {
            button.image = NSImage(systemSymbolName: icon, accessibilityDescription: label)?
                .withSymbolConfiguration(.init(pointSize: 23, weight: .medium))
            button.imagePosition = .imageOnly
            button.contentTintColor = .white
            button.isBordered = false
            button.refusesFirstResponder = true
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.widthAnchor.constraint(equalToConstant: 36).isActive = true
            button.heightAnchor.constraint(equalToConstant: Self.itemSize.height).isActive = true
            button.target = self
            button.action = #selector(page(_:))
        }
        scroll.onPosition = { [weak self] x, limit in
            self?.back.isEnabled = x > 0.5
            self?.forward.isEnabled = x < limit - 0.5
        }
    }

    @objc private func page(_ sender: NSButton) {
        // 留一张重叠，便于连续翻页时定位。
        let width = Self.itemSize.width
        let distance = max(1, floor(scroll.contentView.bounds.width / width) - 1) * width
        scroll.advance(sender === forward ? distance : -distance)
    }

    /// 只在首次定位或从画布切到可见区域外时移动。点击缩略图、重新展开浮层都保留浏览位置。
    func reveal(_ index: Int) {
        let reloaded = revision != owner.browser.resultsRevision
        if reloaded {
            revision = owner.browser.resultsRevision
            count = owner.browser.results.count
            collection.reloadData()
            collection.stripWidth = StripLayout.width(count)
        }
        guard (0..<count).contains(index) else {
            collection.selectionIndexPaths = []
            return
        }
        let path = IndexPath(item: index, section: 0)
        // 点击时 AppKit 已经选中该项，owner.show 回传的同一选择不应触发二次定位。
        if !reloaded && collection.selectionIndexPaths == [path] { return }
        syncing = true
        collection.selectionIndexPaths = [path]
        syncing = false
        scroll.layoutSubtreeIfNeeded()
        if let frame = collection.collectionViewLayout?.layoutAttributesForItem(at: path)?.frame {
            let viewport = scroll.contentView.bounds
            if reloaded {
                scroll.advance(frame.midX - viewport.midX)
            } else if frame.minX < viewport.minX {
                scroll.advance(frame.minX - viewport.minX)
            } else if frame.maxX > viewport.maxX {
                scroll.advance(frame.maxX - viewport.maxX)
            }
        }
    }

    /// 离开查看器时释放单元格和订阅。
    func unload() {
        guard count > 0 else { return }
        count = 0
        collection.stripWidth = 0
        revision = nil
        collection.reloadData()
    }

    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: GridItem.identifier, for: indexPath) as! GridItem
        let i = indexPath.item
        guard let grid = owner.host?.grid, let id = owner.browser.results.id(at: i) else { return item }
        item.rowID = id
        item.ordinal = i
        item.cell.grouped = false
        item.cell.showsInfo = false
        let pixels = grid.thumbnailPixels, catalog = owner.browser.catalog
        grid.fetch(i, id: id) { [weak item] file in
            guard let item, item.rowID == id else { return }
            item.configure(file: file, loader: grid.thumbnails, pixelSize: pixels, record: catalog.map { ($0, id) })
            item.loadCover {}
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard !syncing, let i = indexPaths.first?.item else { return }
        owner.show(i)
        owner.view.window?.makeFirstResponder(owner.reading ? owner.reader.text : owner.canvas)
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? GridItem)?.cancelMedia()
    }
}

/// 胶片条不抢查看器的键盘焦点，方向键仍然翻页。
final class StripCollectionView: NSCollectionView {
    override var acceptsFirstResponder: Bool { false }
    // AppKit 会在布局时把自定义布局的文档宽度重新设为视口宽度。
    // 在这里维持整行宽度，避免重排后丢失滚动范围。短列表至少占满视口。
    var stripWidth: CGFloat = 0 {
        didSet { setFrameSize(frame.size) }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(NSSize(width: max(stripWidth, enclosingScrollView?.contentSize.width ?? newSize.width), height: newSize.height))
    }
}

/// 胶片条只横向浏览。主滚轮和拇指轮取位移较大的轴，避免斜向手势重复滚动。
final class StripScrollView: NSScrollView {
    var onPosition: ((CGFloat, CGFloat) -> Void)?

    private var limit: CGFloat { max(0, (documentView?.frame.width ?? 0) - contentView.bounds.width) }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        onPosition?(clip.bounds.minX, limit)
    }

    func advance(_ distance: CGFloat) {
        let clip = contentView
        let x = min(limit, max(0, clip.bounds.minX + distance))
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        reflectScrolledClipView(clip)
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let delta = abs(dx) >= abs(dy) ? dx : dy
        guard delta != 0 else { return }
        // 平滑鼠标按像素上报，适当加速；带手势阶段的触控板保持原始位移。
        let scale: CGFloat = event.hasPreciseScrollingDeltas
            ? (event.phase.isEmpty && event.momentumPhase.isEmpty ? 3 : 1)
            : Filmstrip.itemSize.width
        advance(-delta * scale)
    }
}

/// 等宽单行布局，只计算可见范围，百万项结果也不需要预先排版。
final class StripLayout: NSCollectionViewLayout {
    private let size = Filmstrip.itemSize
    private static let inset: CGFloat = 4

    static func width(_ count: Int) -> CGFloat {
        CGFloat(count) * Filmstrip.itemSize.width + inset * 2
    }

    private var items: Int {
        guard let view = collectionView, view.numberOfSections > 0 else { return 0 }
        return view.numberOfItems(inSection: 0)
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: Self.width(items), height: size.height)
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        let n = items
        guard n > 0 else { return [] }
        let first = max(0, Int(floor((rect.minX - Self.inset) / size.width)))
        let last = min(n - 1, Int(floor((rect.maxX - Self.inset) / size.width)))
        guard first <= last else { return [] }
        return (first...last).map(attributes)
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        (0..<items).contains(indexPath.item) ? attributes(indexPath.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool { false }

    private func attributes(_ i: Int) -> NSCollectionViewLayoutAttributes {
        let a = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: i, section: 0))
        a.frame = NSRect(x: Self.inset + CGFloat(i) * size.width, y: 0, width: size.width, height: size.height)
        return a
    }
}
