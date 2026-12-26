import AppKit
import FolderLensCore

/// 坐标为窗口点，缩放值为设备像素 / 源图像像素。旋转仅改变绘制变换。
@MainActor
final class ViewerCanvas: NSView {
    weak var owner: ImageViewer?
    private(set) var image: DecodedImage?
    private(set) var turns = 0
    private(set) var zoom: CGFloat?
    private var fitAxis: String?
    private var pendingTap: Task<Void,Never>?
    private(set) var offset = CGPoint.zero
    var backing: CGFloat { window?.backingScaleFactor ?? 1 }
    var viewport: CGSize {
        let size = CGSize(width: bounds.width * backing, height: bounds.height * backing)
        return turns.isMultiple(of: 2) ? size : CGSize(width: size.height, height: size.width)
    }
    private var source: CGSize {
        guard let image else { return .zero }
        return CGSize(width: image.sourcePixelWidth, height: image.sourcePixelHeight)
    }
    var scale: CGFloat {
        guard source.width > 0, source.height > 0 else { return 1 }
        return zoom ?? min(viewport.width / source.width, viewport.height / source.height)
    }
    private var limit: CGPoint {
        let x = max(0, source.width * scale - viewport.width) / (2 * backing)
        let y = max(0, source.height * scale - viewport.height) / (2 * backing)
        return turns.isMultiple(of: 2) ? CGPoint(x: x, y: y) : CGPoint(x: y, y: x)
    }
    var overflowing: Bool { limit.x > 0.0001 || limit.y > 0.0001 }
    var center: CGPoint { CGPoint(x: bounds.midX + offset.x, y: bounds.midY + offset.y) }
    override var acceptsFirstResponder: Bool { true }

    /// 原版 PreparePreview：翻到还没读好的图片时，上一帧连同它的缩放和旋转留在画面上，直到新的一帧可以显示。
    /// 只用于绘制：image 仍为空，缩放、旋转、放大镜和细节读取照常按“读取中”处理；画布尺寸变化时不再保留。
    private struct Placement {
        let rect: CGRect
        let size: CGSize
        let quality: CGInterpolationQuality
    }
    private var held: (cgImage: CGImage, placement: Placement, turns: Int)?
    var holdingFrame: Bool { held != nil }

    /// holding 为 true 时保留当前画面（或已保留的那一帧）直到下一次 display 新图。
    func reset(holding: Bool = false) {
        var keep = holding ? held : nil
        if holding, keep == nil, let image, let placement { keep = (image.cgImage, placement, turns) }
        pendingTap?.cancel()
        fitAxis = nil
        hold?.cancel()
        down = nil
        saved = nil
        // 原版换图时 ResetViewerGesture 一并收起放大镜，否则它会带着放大倍率留在下一张上。
        lens = nil
        turns = 0
        zoom = nil
        offset = .zero
        display(nil)
        held = keep
    }

    func display(_ decoded: DecodedImage?) {
        let first = image == nil
        image = decoded
        if decoded != nil { held = nil }
        if first, decoded != nil, let settings = owner?.settings {
            if let locked = settings.lockedScale { zoom = CGFloat(locked) }
            fitAxis = settings.lockedFit
            alignAxis()
        }
        clamp()
    }

    func pan(_ x: CGFloat, _ y: CGFloat) {
        offset.x += x
        offset.y += y
        clamp()
    }

    private func clamp() {
        let maxOffset = limit
        offset.x = min(maxOffset.x, max(-maxOffset.x, offset.x))
        offset.y = min(maxOffset.y, max(-maxOffset.y, offset.y))
        needsDisplay = true
        // 移动或缩放后看得到的范围变了，按需要读取原图块。
        owner?.updateTiles()
    }

    func rotate(_ direction: Int) {
        endPress()
        turns = (turns + direction + 4) % 4
        offset = CGPoint(x: CGFloat(direction) * offset.y, y: -CGFloat(direction) * offset.x)
        geometryChanged()
    }

    func setZoom(_ value: CGFloat?) {
        endPress()
        fitAxis = nil
        zoom = value
        rememberSizing()
        offset = .zero
        geometryChanged()
    }

    func magnify(by factor: CGFloat, at anchor: CGPoint) {
        endPress()
        guard image != nil, scale > 0 else { return }
        let old = scale
        let target = min(16, max(0.01, old * factor))
        let p = center
        fitAxis = nil
        zoom = target
        rememberSizing()
        pan((p.x - anchor.x) * (target / old - 1), (p.y - anchor.y) * (target / old - 1))
        owner?.requestDetail()
    }

    func stepZoom(_ factor: CGFloat) {
        let pointer = convert(window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        magnify(by: factor, at: bounds.contains(pointer) ? pointer : CGPoint(x: bounds.midX, y: bounds.midY))
    }

    private func alignAxis() {
        guard !holding, let axis = fitAxis, axis != "screen", image != nil, viewport.width > 0, viewport.height > 0 else { return }
        let width = axis == "width"
        let useX = width == turns.isMultiple(of:2)
        zoom = useX ? viewport.width/source.width : viewport.height/source.height
        offset = width ? CGPoint(x:0,y:-limit.y) : CGPoint(x:limit.x,y:0)
    }

    func fit(_ axis: String) {
        guard image != nil else { return }
        endPress()
        fitAxis = axis
        geometryChanged()
        rememberSizing()
    }

    /// 原版 B 键和“适应屏幕”：适屏时改为适合宽度并回到开头，否则回到适屏。
    func toggleFit() {
        if zoom == nil { fit("width") } else { setZoom(nil) }
    }

    private var locked: Bool {
        owner?.settings.lockedScale != nil || owner?.settings.lockedFit != nil
    }
    var isLocked: Bool { locked }
    /// 原版“锁定缩放比例”：切换文件时沿用当前的适屏方式或缩放比例。
    func toggleLock() { rememberSizing(toggle:true) }

    private func rememberSizing(toggle:Bool = false) {
        guard let owner, toggle || locked else { return }
        var settings = owner.settings
        let enable = !toggle || !locked
        settings.lockedFit = enable ? (fitAxis ?? (zoom == nil ? "screen" : nil)) : nil
        settings.lockedScale = enable && fitAxis == nil ? zoom.map { Double($0) } : nil
        owner.saveSettings(settings)
    }

    private func geometryChanged() {
        alignAxis()
        clamp()
        owner?.requestDetail()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed {
            held = nil
            geometryChanged()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        held = nil
        geometryChanged()
    }

    /// 当前图片在画布中的位置（窗口点）、未旋转时的绘制尺寸和插值方式。
    private var placement: Placement? {
        guard image != nil else { return nil }
        let w = source.width * scale / backing, h = source.height * scale / backing
        let rotated = !turns.isMultiple(of: 2)
        let halfW = (rotated ? h : w)/2, halfH = (rotated ? w : h)/2
        // 先对齐左下边界，奇数宽高时中心可能落在半像素上。
        let corner = convertToBacking(CGPoint(x: center.x - halfW, y: center.y - halfH))
        let aligned = convertFromBacking(CGPoint(x: corner.x.rounded(), y: corner.y.rounded()))
        return Placement(rect: CGRect(x: aligned.x, y: aligned.y, width: 2*halfW, height: 2*halfH),
                         size: CGSize(width: w, height: h), quality: zoom != nil && scale >= 1 ? .none : .high)
    }

    private(set) var drawnRect = CGRect.zero
    override func draw(_ dirtyRect: NSRect) {
        (owner?.isImmersive == true ? NSColor.black : NSColor.textBackgroundColor).setFill()
        dirtyRect.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        guard let image, let place = placement else {
            if let held { paint(held.cgImage, held.placement, turns: held.turns, ctx) }
            return
        }
        drawnRect = place.rect
        let start = CACurrentMediaTime()
        paint(image.cgImage, place, turns: turns, ctx)
        paintTiles(image, place, ctx)
        owner?.didDraw(image, ms: (CACurrentMediaTime() - start) * 1000)
        if let lens { drawLens(lens, image, ctx, center: CGPoint(x: place.rect.midX, y: place.rect.midY), w: place.size.width, h: place.size.height) }
        else if saved != nil { drawPressLabel(image) }
    }

    private func paint(_ cgImage: CGImage, _ place: Placement, turns: Int, _ ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: place.rect.midX, y: place.rect.midY)
        ctx.rotate(by: -CGFloat(turns) * .pi/2)
        ctx.interpolationQuality = place.quality
        ctx.draw(cgImage, in: CGRect(x: -place.size.width/2, y: -place.size.height/2, width: place.size.width, height: place.size.height))
        ctx.restoreGState()
    }

    /// 适屏帧每个像素对应的原图像素数（1 表示已是原图分辨率）。
    private func baseFactor(_ image: DecodedImage) -> CGFloat {
        CGFloat(image.cgImage.width) / CGFloat(max(1, image.sourcePixelWidth))
    }
    /// 按 value（设备像素 / 原图像素）显示时适屏帧不够清晰，需要原图块；适屏帧已是原图分辨率时不读（原版 FitContainsOriginalPixels）。
    private func needsOriginal(_ value: CGFloat, _ image: DecodedImage) -> Bool {
        let base = baseFactor(image)
        return base < 0.999 && value > base * 1.001
    }
    /// 放大后的画面需要原图块；适屏（未放大）时不读。
    private var wantsTiles: Bool {
        guard let image, zoom != nil else { return false }
        return needsOriginal(scale, image)
    }
    private var background: NSColor { owner?.isImmersive == true ? .black : .textBackgroundColor }

    /// 画布上一点在原画面（未旋转、以图像中心为原点、y 向上）中的位置。
    private func local(_ point: CGPoint, _ place: Placement) -> CGPoint {
        let angle = CGFloat(turns) * .pi / 2
        let dx = point.x - place.rect.midX, dy = point.y - place.rect.midY
        return CGPoint(x: dx * cos(angle) - dy * sin(angle), y: dx * sin(angle) + dy * cos(angle))
    }
    /// 画布在原画面中看得到的范围。
    private func visibleLocal(_ place: Placement) -> CGRect {
        let corners = [CGPoint(x: bounds.minX, y: bounds.minY), CGPoint(x: bounds.maxX, y: bounds.minY),
                       CGPoint(x: bounds.minX, y: bounds.maxY), CGPoint(x: bounds.maxX, y: bounds.maxY)].map { local($0, place) }
        let xs = corners.map(\.x), ys = corners.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }
    /// 原画面中的矩形对应的原图像素（左上角为原点）。
    private func sourceRect(_ r: CGRect, _ image: DecodedImage, _ place: Placement) -> CGRect {
        let fx = CGFloat(image.sourcePixelWidth) / place.size.width, fy = CGFloat(image.sourcePixelHeight) / place.size.height
        return CGRect(x: (r.minX + place.size.width/2) * fx, y: (place.size.height/2 - r.maxY) * fy, width: r.width * fx, height: r.height * fy)
    }
    /// 原图块在原画面中的位置。
    private func tileRect(_ key: TileKey, _ image: DecodedImage, _ place: Placement) -> CGRect {
        let r = ImageTiles.rect(of: key, width: image.sourcePixelWidth, height: image.sourcePixelHeight)
        let fx = place.size.width / CGFloat(image.sourcePixelWidth), fy = place.size.height / CGFloat(image.sourcePixelHeight)
        return CGRect(x: -place.size.width/2 + r.minX * fx, y: place.size.height/2 - r.maxY * fy, width: r.width * fx, height: r.height * fy)
    }

    /// 当前画面需要的原图块（原版 VisibleTiles）：放大镜看得到的区域，或放大后画布上看得到的区域；
    /// 普通放大时再加外面一圈（原版 padding 1），长按放大和放大镜不加（原版 MagnifierTileKeys 的 padding 0）。
    /// 适屏帧已够清晰，或不是单帧的普通图片时为 nil。
    func neededTiles() -> TileNeed? {
        guard let image, image.origin == .standard, image.frameCount == 1, let place = placement,
              place.size.width > 0, place.size.height > 0 else { return nil }
        let width = image.sourcePixelWidth, height = image.sourcePixelHeight
        if let lens {
            guard needsOriginal(lensZoom, image) else { return nil }
            let half = lensSide / 2 / (lensZoom / scale)
            let p = local(lens, place)
            let area = CGRect(x: p.x - half, y: p.y - half, width: 2 * half, height: 2 * half)
            return TileNeed(visible: ImageTiles.keys(covering: sourceRect(area, image, place), width: width, height: height), hold: true)
        }
        guard wantsTiles else { return nil }
        let seen = sourceRect(visibleLocal(place), image, place)
        let visible = ImageTiles.keys(covering: seen, width: width, height: height)
        if saved != nil { return TileNeed(visible: visible, hold: true) }
        return TileNeed(visible: visible, around: ImageTiles.keys(covering: seen, width: width, height: height, padding: 1).subtracting(visible))
    }

    /// 原图块画在适屏帧上面。有透明通道的图先在块的位置铺底色，免得半透明像素叠两次。
    private func paintTiles(_ image: DecodedImage, _ place: Placement, _ ctx: CGContext) {
        drawnTiles = [:]
        guard wantsTiles, let tiles = owner?.tiles.tiles, !tiles.isEmpty else { return }
        let angle = -CGFloat(turns) * .pi/2
        let visible = visibleLocal(place), opaque = image.cgImage.opaque
        ctx.saveGState()
        ctx.translateBy(x: place.rect.midX, y: place.rect.midY)
        ctx.rotate(by: -CGFloat(turns) * .pi/2)
        ctx.interpolationQuality = scale >= 1 ? .none : .high
        // 相邻块的边恰好落在同一条像素边界上，不留缝。
        ctx.setShouldAntialias(false)
        ctx.setFillColor(background.cgColor)
        for (key, tile) in tiles {
            let rect = tileRect(key, image, place)
            guard rect.intersects(visible) else { continue }
            if !opaque { ctx.fill(rect) }
            ctx.draw(tile, in: rect)
            let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY)].map {
                CGPoint(x: place.rect.midX + $0.x * cos(angle) - $0.y * sin(angle), y: place.rect.midY + $0.x * sin(angle) + $0.y * cos(angle))
            }
            drawnTiles[key] = CGRect(x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y),
                                     width: abs(corners[1].x - corners[0].x), height: abs(corners[1].y - corners[0].y))
        }
        ctx.restoreGState()
    }
    /// 验证用：上一次绘制画出的原图块及其在画布上的位置；放大镜里画出的块数。
    private(set) var drawnTiles: [TileKey: CGRect] = [:]
    private(set) var drawnLensTiles = 0

    /// 原版放大镜的画质标签：读取中“正在读取原图 · N%”，读好或适屏帧已够清晰时“N% · 原图细节”。
    private func quality(_ image: DecodedImage, zoom value: CGFloat) -> String {
        let percent = Int((value * 100).rounded())
        if image.origin == .camera { return "相机预览 · \(percent)%" }
        let base = baseFactor(image)
        if image.origin != .standard || image.frameCount > 1 {
            return base >= 1 ? "\(percent)% · 原图细节" : "\(percent)% · 降采样"
        }
        if base >= 1 || value <= base * 1.001 { return "\(percent)% · 原图细节" }
        switch owner?.tiles.state {
        case .loading?: return "正在读取原图 · \(percent)%"
        case .ready?: return "\(percent)% · 原图细节"
        case .tooLarge?: return "当前区域过大，无法一次读取全部原图细节，请继续放大后查看。"
        case .failed(let message)?: return "无法读取原像素：\(message)"
        case .idle?, nil: return "\(percent)% · 降采样"
        }
    }

    private func drawPill(_ text: String, at point: CGPoint, centered: Bool) {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                                                                   .foregroundColor: NSColor.white])
        let size = string.size()
        let pill = CGRect(x: centered ? point.x - size.width/2 - 8 : point.x, y: point.y, width: size.width + 16, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height/2, yRadius: pill.height/2).fill()
        string.draw(at: CGPoint(x: pill.minX + 8, y: pill.minY + 2))
    }

    /// 整图长按放大时，原版在画面左下角显示同样的画质标签。
    private func drawPressLabel(_ image: DecodedImage) {
        let text = quality(image, zoom: scale)
        drawPill(text, at: CGPoint(x: bounds.minX + 12, y: bounds.minY + 12), centered: false)
        lensLabel = text
    }

    /// 原版“局部放大镜”：按住时在指针处显示一块按长按倍率放大的区域，画面其余部分不动。
    private(set) var lens: CGPoint?
    private var lensZoom: CGFloat = 2.5
    private var lensSide: CGFloat { min(280, 1024 / backing) }
    /// 显示细节时的缩放：放大镜按它的倍率显示原图像素。
    var detailZoom: CGFloat? { lens != nil ? max(zoom ?? scale, lensZoom) : zoom }

    private func drawLens(_ point: CGPoint, _ image: DecodedImage, _ ctx: CGContext, center c: CGPoint, w: CGFloat, h: CGFloat) {
        let side = lensSide
        let rect = CGRect(x: point.x - side/2, y: point.y - side/2, width: side, height: side)
        let k = lensZoom / scale
        let angle = CGFloat(turns) * .pi / 2
        let dx = point.x - c.x, dy = point.y - c.y
        // 指针在原画面（未旋转、以图像中心为原点）中的位置。
        let lx = dx * cos(angle) - dy * sin(angle), ly = dx * sin(angle) + dy * cos(angle)
        let path = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        background.setFill()
        rect.fill()
        ctx.translateBy(x: point.x, y: point.y)
        ctx.rotate(by: -angle)
        // 只裁出放大镜覆盖的像素，大图也不必每帧缩放整张位图。
        let r = side / 2 / k * 1.5
        let left = max(-w/2, lx - r), right = min(w/2, lx + r), bottom = max(-h/2, ly - r), top = min(h/2, ly + r)
        let cg = image.cgImage, sx = CGFloat(cg.width) / w, sy = CGFloat(cg.height) / h
        if right > left, top > bottom {
            let pixels = CGRect(x: (left + w/2) * sx, y: (h/2 - top) * sy, width: (right - left) * sx, height: (top - bottom) * sy)
                .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            if !pixels.isEmpty, let crop = cg.cropping(to: pixels) {
                let localLeft = pixels.minX / sx - w/2, localTop = h/2 - pixels.minY / sy
                let localW = pixels.width / sx, localH = pixels.height / sy
                ctx.interpolationQuality = lensZoom * CGFloat(cg.width) / CGFloat(max(1, image.sourcePixelWidth)) >= 1 ? .none : .high
                ctx.draw(crop, in: CGRect(x: (localLeft - lx) * k, y: (localTop - localH - ly) * k, width: localW * k, height: localH * k))
            }
        }
        // 放大镜里的原图块（原版 lensTiles）。
        drawnLensTiles = 0
        if image.origin == .standard, image.frameCount == 1, needsOriginal(lensZoom, image),
           let tiles = owner?.tiles.tiles, !tiles.isEmpty, let place = placement {
            let shown = CGRect(x: lx - side / 2 / k, y: ly - side / 2 / k, width: side / k, height: side / k)
            ctx.interpolationQuality = lensZoom >= 1 ? .none : .high
            ctx.setShouldAntialias(false)
            ctx.setFillColor(background.cgColor)
            for (key, tile) in tiles {
                let r = tileRect(key, image, place)
                guard r.intersects(shown) else { continue }
                let target = CGRect(x: (r.minX - lx) * k, y: (r.minY - ly) * k, width: r.width * k, height: r.height * k)
                if !image.cgImage.opaque { ctx.fill(target) }
                ctx.draw(tile, in: target)
                drawnLensTiles += 1
            }
        }
        ctx.restoreGState()
        let border = NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12)
        border.lineWidth = 2
        NSColor.white.withAlphaComponent(0.9).setStroke()
        border.stroke()
        NSColor.black.withAlphaComponent(0.35).setStroke()
        border.lineWidth = 0.5
        NSBezierPath(roundedRect: rect.insetBy(dx: -1.25, dy: -1.25), xRadius: 13, yRadius: 13).stroke()
        let label = quality(image, zoom: lensZoom)
        drawPill(label, at: CGPoint(x: rect.midX, y: rect.minY + 8), centered: true)
        lensLabel = label
    }
    private(set) var lensLabel = ""

    private var hold: Task<Void,Never>?
    private var latest = CGPoint.zero
    private var down: CGPoint?
    private var saved: (zoom: CGFloat?, offset: CGPoint, scale: CGFloat)?
    var holding: Bool { saved != nil || lens != nil }

    func beginPress(_ point: CGPoint) {
        endPress()
        guard image != nil else { return }
        down = point
        latest = point
        hold = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
            guard let self, down != nil else { return }
            let percent = CGFloat(owner?.settings.percent ?? 250)/100
            if owner?.settings.lens == true {
                lensZoom = percent
                lens = latest
                needsDisplay = true
                owner?.requestDetail()
                return
            }
            saved = (zoom,offset,scale)
            zoom = percent
            follow(latest)
            owner?.requestDetail()
        }
    }

    private func follow(_ point: CGPoint) {
        guard let saved, saved.scale > 0 else { return }
        let ratio = scale/saved.scale
        let dx = point.x - bounds.midX, dy = point.y - bounds.midY
        offset = CGPoint(x:dx + (saved.offset.x-dx)*ratio, y:dy + (saved.offset.y-dy)*ratio)
        clamp()
    }

    func dragPress(_ point: CGPoint, delta: CGPoint) {
        latest = point
        if lens != nil {
            // 原版：放大后的画面在放大镜里拖动超出阈值时改为平移，未溢出时放大镜跟随指针。
            if overflowing, let down, hypot(point.x-down.x,point.y-down.y) > 4 {
                lens = nil
                self.down = nil
                pan(point.x-down.x,point.y-down.y)
            } else {
                lens = point
                owner?.updateTiles()
            }
            needsDisplay = true
            return
        }
        if holding { follow(point); return }
        if let down {
            guard hypot(point.x-down.x,point.y-down.y) > 4 else { return }
            hold?.cancel()
            self.down = nil
            pan(point.x-down.x,point.y-down.y)
        } else { pan(delta.x,delta.y) }
    }

    func endPress() {
        hold?.cancel()
        down = nil
        if lens != nil {
            lens = nil
            needsDisplay = true
            owner?.requestDetail()
        }
        guard let saved else { return }
        self.saved = nil
        zoom = saved.zoom
        offset = saved.offset
        geometryChanged()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pendingTap?.cancel()
        if event.clickCount == 2 {
            if owner?.isVideo == true { owner?.media.playPause() }
            else { owner?.closeViewer() }
            return
        }
        beginPress(convert(event.locationInWindow,from:nil))
    }
    override func mouseDragged(with event: NSEvent) {
        dragPress(convert(event.locationInWindow,from:nil),delta:CGPoint(x:event.deltaX,y:-event.deltaY))
    }
    override func mouseUp(with event: NSEvent) {
        let tap = down != nil && !holding
        endPress()
        guard tap else { return }
        let point = convert(event.locationInWindow,from:nil)
        pendingTap = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(NSEvent.doubleClickInterval)) } catch { return }
            guard let self, image != nil else { return }
            if zoom == nil { magnify(by:1/scale,at:point) } else { setZoom(nil) }
        }
    }
    private var navigation = PreciseNavigation()

    /// 原版滚轮：⌘（原 Ctrl）+ 滚轮以指针为中心缩放，⌥（原 Alt）+ 滚轮上下平移。
    /// 鼠标滚轮按设置切换图片和视频、平移或缩放；等宽、等高阅读长图且有溢出时转为平移。
    /// 触控板手指滑动是连续的：放大或长图溢出时平移，否则每次手势翻一项，惯性不再翻页。
    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let point = convert(event.locationInWindow, from: nil)
        let precise = event.hasPreciseScrollingDeltas
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let image = owner?.isImage == true && self.image != nil
        if flags.contains(.command) {
            guard image, dy != 0 else { return }
            magnify(by: precise ? pow(1.2, dy/30) : (dy > 0 ? 1.2 : 1/1.2), at: point)
            return
        }
        if flags.contains(.option) {
            guard image else { return }
            pan(precise ? dx : 0, -(precise ? dy : dy*16))
            return
        }
        guard image else {
            // 视频、音频和其他类型：滚轮在图片和视频之间换项。
            if precise { swipeStep(event) } else if dy != 0 || dx != 0 { wheelStep(dy != 0 ? dy : dx) }
            return
        }
        let mode = owner?.settings.wheel ?? "next"
        if precise {
            if overflowing || mode != "next" { pan(dx, -dy) } else { swipeStep(event) }
            return
        }
        guard dy != 0 || dx != 0 else { return }
        switch mode {
        case "zoom": magnify(by: (dy != 0 ? dy : dx) > 0 ? 1.2 : 1/1.2, at: point)
        case "next" where !(overflowing && (fitAxis == "width" || fitAxis == "height")): wheelStep(dy != 0 ? dy : dx)
        default:
            // 等高阅读横向长图时滚轮左右平移（原版 FitHeight）。
            if dx != 0 || (mode == "next" && fitAxis == "height") { pan((dx != 0 ? dx : dy)*16, 0) } else { pan(0, -dy*16) }
        }
    }

    private func wheelStep(_ delta: CGFloat) {
        owner?.move(delta > 0 ? .previous : .next, among: .media)
    }

    private func swipeStep(_ event: NSEvent) {
        let steps = navigation.steps(event)
        for _ in 0..<abs(steps) { wheelStep(CGFloat(steps)) }
    }

    /// 触控板双指轻点两下：与单击图片相同，在适屏和指针处 100% 之间切换。
    override func smartMagnify(with event: NSEvent) {
        guard owner?.isImage == true, image != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        if zoom == nil { magnify(by: 1/scale, at: point) } else { setZoom(nil) }
    }

    /// 原版中键在查看和列表之间切换。
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { owner?.closeViewer() } else { super.otherMouseDown(with: event) }
    }
    override func magnify(with event: NSEvent) {
        magnify(by: 1 + event.magnification, at: convert(event.locationInWindow, from: nil))
    }
    override func cancelOperation(_ sender: Any?) { owner?.closeViewer() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let focus = window?.firstResponder as? NSView, focus === self || focus.isDescendant(of: self) else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == [.control, .command], key == "f" { owner?.fullscreen(); return true }
        guard flags == .command || flags == [.command, .shift] else { return false }
        switch key {
        case "+", "=": stepZoom(1.2)
        case "-": stepZoom(1/1.2)
        case "0", ")": setZoom(1)
        case "9" where flags == .command: setZoom(nil)   // 与“预览”一致：⌘9 适屏
        case "l" where flags.contains(.shift): rememberSizing(toggle:true)
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        // 原版查看器按键：回车、Esc 返回列表；左右键在图片放大后平移，否则换项；
        // Page Up、退格到上一项，Page Down、空格到下一项，视频也一样，方便连续翻阅；Home、End 到首尾。
        switch event.keyCode {
        case 36,53,76: owner?.closeViewer()
        case 123, 124:
            let left = event.keyCode == 123
            if owner?.isImage == true && overflowing { pan(left ? 64 : -64, 0) }
            else { owner?.move(left ? .previous : .next) }
        case 125, 126: if owner?.isImage == true { pan(0, event.keyCode == 125 ? 64 : -64) }
        case 51,116: owner?.move(.previous)
        case 49,121: owner?.move(.next)
        case 115,119: owner?.jump(last: event.keyCode == 119)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r": rotate(event.modifierFlags.contains(.shift) ? -1 : 1)
            case "b","*": toggleFit()
            case "w" where event.modifierFlags.contains(.shift): fit("width")
            case "h" where event.modifierFlags.contains(.shift): fit("height")
            case "+","=": stepZoom(1.2)
            case "-": stepZoom(1/1.2)
            default: super.keyDown(with:event)
            }
        }
    }
}

extension ViewerCanvas {
    override func menu(for event:NSEvent) -> NSMenu? {
        guard let owner, let host = owner.host else { return nil }
        let menu = NSMenu()
        func add(_ title:String, _ command:ImageViewer.Command) {
            let item = menu.addItem(withTitle:title,action:#selector(runCommand),keyEquivalent:"")
            item.target = self
            item.tag = command.rawValue
        }
        add("上一个文件",.previous)
        add("下一个文件",.next)
        if owner.fullScreenMedia {
            let cross = menu.addItem(withTitle:"全屏时跨目录浏览",action:#selector(MainWindowController.toggleCrossDirectory),keyEquivalent:"")
            cross.target = host
            cross.state = host.crossEnabled ? .on : .off
        }
        if image != nil {
            add("适应屏幕",.toggleFit)
            add("实际像素 100%",.actual)
            for (i,title) in ["适合宽度","适合高度","锁定缩放"].enumerated() {
                let item = menu.addItem(withTitle:title,action:#selector(sizing),keyEquivalent:"")
                item.tag = i
                item.target = self
                if i == 2 { item.state = locked ? .on : .off }
            }
            add("顺时针旋转",.rotateRight)
            let wheel = NSMenu()
            menu.addItem(withTitle:"滚轮操作",action:nil,keyEquivalent:"").submenu = wheel
            for (key,title) in [("next","切换文件"),("pan","平移"),("zoom","缩放")] {
                let item = wheel.addItem(withTitle:title,action:#selector(changeWheel),keyEquivalent:"")
                item.target = self
                item.representedObject = key
                item.state = (owner.settings.wheel ?? "next") == key ? .on : .off
            }
            menu.addItem(withTitle:"图片查看设置…",action:#selector(MainWindowController.viewerSettings),keyEquivalent:"").target = host
        }
        add("全屏 / 窗口查看",.fullScreen)
        add("返回文件列表",.close)
        menu.addItem(.separator())
        host.fileActions.append(to:menu)
        owner.hud.contextMenu = menu
        return menu
    }

    @objc private func runCommand(_ item:NSMenuItem) {
        if let command = ImageViewer.Command(rawValue:item.tag) { owner?.perform(command) }
    }

    @objc private func sizing(_ item:NSMenuItem) {
        if item.tag == 2 { rememberSizing(toggle:true) }
        else { fit(item.tag == 0 ? "width" : "height") }
    }

    @objc private func changeWheel(_ item:NSMenuItem) {
        guard let owner, let value = item.representedObject as? String else { return }
        var settings = owner.settings
        settings.wheel = value
        owner.saveSettings(settings)
    }
}
