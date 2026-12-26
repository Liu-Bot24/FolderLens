import AppKit
import FolderLensCore

/// 检查器内只排一行控件。预览很窄时隐藏计数，旋转仍可在百分比菜单中执行。
@MainActor
final class InspectorControls: NSView {
    weak var owner: PreviewViewController?
    let previous = NSButton(), next = NSButton()
    let position = NSTextField(labelWithString:"")
    let decrease = NSButton(), increase = NSButton(), zoom = NSButton(), rotate = NSButton()
    let source = NSButton(), smaller = NSButton(), larger = NSButton()
    let wide = NSButton(), windowed = NSButton(), full = NSButton()
    private var picture = false
    private var document = false
    private var markdown = false

    private func configure(_ button:NSButton, _ title:String, _ symbol:String?, _ action:Selector?, size:CGFloat = 14) {
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.setButtonType(.momentaryChange)
        button.contentTintColor = .labelColor
        button.toolTip = title
        button.setAccessibilityLabel(title)
        if let symbol {
            button.image = NSImage(systemSymbolName:symbol,accessibilityDescription:title)?
                .withSymbolConfiguration(.init(pointSize:size,weight:.regular))
            button.imagePosition = .imageOnly
        }
        if let action { button.target = self; button.action = action }
        addSubview(button)
    }

    override init(frame:NSRect) {
        super.init(frame:frame)
        configure(previous,"上一个文件","chevron.left",#selector(previousFile))
        configure(next,"下一个文件","chevron.right",#selector(nextFile))
        configure(decrease,"缩小","minus.magnifyingglass",#selector(zoomOut))
        configure(zoom,"缩放比例","chevron.down",#selector(zoomOptions),size:9)
        zoom.imagePosition = .imageTrailing
        zoom.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        configure(increase,"放大","plus.magnifyingglass",#selector(zoomIn))
        configure(rotate,"顺时针旋转画面","rotate.right",#selector(rotateImage))
        configure(source,"查看原文","chevron.left.forwardslash.chevron.right",#selector(toggleLayout))
        for (button,title,points,action) in [(smaller,"缩小字号",CGFloat(11),#selector(smallerText)),(larger,"增大字号",CGFloat(16),#selector(largerText))] {
            configure(button,title,nil,action)
            button.title = "A"
            button.font = .systemFont(ofSize:points,weight:.medium)
        }
        configure(wide,"加宽预览","arrow.left.and.right",nil)
        configure(windowed,"窗口预览","macwindow",nil)
        configure(full,"全屏预览（⌃⌘F）","arrow.up.left.and.arrow.down.right",nil)
        position.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        position.alignment = .center
        position.textColor = .secondaryLabelColor
        addSubview(position)
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder:NSCoder) { fatalError() }

    func show(_ file:ScannedFile?, counter:String, neighbors:(previous:Bool,next:Bool)) {
        isHidden = file == nil
        guard let file else { return }
        picture = !file.placeholder && file.kind.hasImageThumbnail
        document = !file.placeholder && Category.text.includes(file.kind)
        markdown = document && file.kind == .markdown
        previous.isEnabled = neighbors.previous
        next.isEnabled = neighbors.next
        position.stringValue = counter
        position.toolTip = counter
        for button in [decrease,zoom,increase,rotate] {
            button.isHidden = !picture
            button.isEnabled = picture && owner?.imageView.interactive == true
        }
        for button in [smaller,larger] { button.isHidden = !document }
        source.isHidden = !markdown
        if markdown {
            source.isEnabled = owner?.reader.loading == false
            let rendered = owner?.reader.formatted != nil
            source.toolTip = rendered ? "查看原文" : "阅读排版"
            source.setAccessibilityLabel(source.toolTip)
            source.contentTintColor = rendered ? .labelColor : .controlAccentColor
        }
        updateZoom()
        needsLayout = true
    }

    func updateZoom() {
        guard picture, let image = owner?.imageView else { return }
        let label = image.interactive ? "\(Int((image.effectiveZoom * 100).rounded()))%" : "—"
        if zoom.title != label {
            zoom.title = label
            zoom.setAccessibilityValue(label)
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        let button:CGFloat = width > 367 ? 30 : width > 285 ? 25 : 22
        let leftGap:CGFloat = width > 367 ? 4 : 0
        let rightEdge = width-3*button-2*leftGap
        let labelWidth = max(40,ceil(position.intrinsicContentSize.width)+6)
        let percent:CGFloat = width > 345 ? 66 : 57
        let showRotation = picture && width >= 270
        let mid:CGFloat = picture ? button*(showRotation ? 3 : 2)+percent :
            document ? (markdown ? 3 : 2)*button : 0
        let showPosition = !position.stringValue.isEmpty && rightEdge-2*button-mid-10 >= labelWidth
        let leftEdge = button*2+(showPosition ? labelWidth : 0)
        func place(_ v:NSView, _ x:CGFloat, _ w:CGFloat) {
            let h = v === position ? CGFloat(16) : 26
            v.frame = NSRect(x:x.rounded(),y:round((bounds.height-h)/2),width:w,height:h)
        }
        position.isHidden = !showPosition
        place(previous,0,button)
        place(position,button,labelWidth)
        place(next,leftEdge-button,button)
        place(wide,rightEdge,button)
        place(windowed,rightEdge+button+leftGap,button)
        place(full,width-button,button)
        let middle = leftEdge + (rightEdge-leftEdge-mid)/2
        if picture {
            place(decrease,middle,button)
            place(zoom,middle+button,percent)
            place(increase,middle+button+percent,button)
            rotate.isHidden = !showRotation
            if showRotation { place(rotate,middle+2*button+percent,button) }
        }
        if document {
            if markdown { place(source,middle,button) }
            place(smaller,middle+(markdown ? button : 0),button)
            place(larger,middle+(markdown ? button*2 : button),button)
        }
    }

    @objc private func previousFile() { owner?.onNavigate?(.previous) }
    @objc private func nextFile() { owner?.onNavigate?(.next) }
    @objc private func zoomOut() { owner?.imageView.stepZoom(1/1.2) }
    @objc private func zoomIn() { owner?.imageView.stepZoom(1.2) }
    @objc private func rotateImage() { owner?.imageView.rotate() }
    @objc private func toggleLayout() { owner?.reader.toggleLayout() }
    @objc private func smallerText() { owner?.reader.smaller() }
    @objc private func largerText() { owner?.reader.larger() }

    func zoomMenu() -> NSMenu {
        let menu = NSMenu()
        guard let image = owner?.imageView else { return menu }
        func add(_ label:String, _ tag:Int, _ selected:Bool) {
            let item = menu.addItem(withTitle:label,action:#selector(chooseZoom(_:)),keyEquivalent:"")
            item.target = self
            item.tag = tag
            item.state = selected ? .on : .off
        }
        add("适应屏幕",0,image.zoom == nil)
        add("适合宽度",-1,image.widthIntent)
        menu.addItem(.separator())
        for n in [50,75,100,125,150,200,300] {
            add("\(n)%",n,!image.widthIntent && image.zoom.map { abs($0*100-CGFloat(n)) < 0.01 } == true)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle:"顺时针旋转",action:#selector(rotateImage),keyEquivalent:"").target = self
        return menu
    }

    @objc private func zoomOptions() {
        zoomMenu().popUp(positioning:nil,at:NSPoint(x:0,y:-3),in:zoom)
    }
    @objc private func chooseZoom(_ sender:NSMenuItem) {
        guard let image = owner?.imageView else { return }
        if sender.tag == 0 { image.setZoom(nil,at:.zero) }
        else if sender.tag == -1 { image.fitWidth() }
        else if sender.tag == 100 { image.actual() }
        else { image.centeredZoom(CGFloat(sender.tag)/100) }
    }
}

/// 外观保持系统细分隔线，实际命中范围加宽。拖动只调整预览和信息的比例。
@MainActor
final class InspectorDivider: NSView {
    var resize: ((CGFloat?,Bool) -> Void)?
    private var origin: CGFloat?
    override var acceptsFirstResponder: Bool { true }
    override func draw(_ dirtyRect:NSRect) {
        let scale = window?.backingScaleFactor ?? 2
        NSColor.separatorColor.setFill()
        NSRect(x:0,y:floor(bounds.midY*scale)/scale,width:bounds.width,height:1/scale).fill()
    }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.resizeUpDown) }
    override func mouseDown(with event:NSEvent) {
        if event.clickCount == 2 { origin = nil; resize?(nil,true); return }
        origin = event.locationInWindow.y
        window?.makeFirstResponder(self)
    }
    override func mouseDragged(with event:NSEvent) {
        guard let start = origin else { return }
        resize?(start-event.locationInWindow.y,false)
    }
    override func mouseUp(with event:NSEvent) {
        guard let start = origin else { return }
        origin = nil
        resize?(start-event.locationInWindow.y,true)
    }
    override func keyDown(with event:NSEvent) {
        let step:CGFloat = event.modifierFlags.contains(.shift) ? 40 : 12
        switch event.keyCode {
        case 125: resize?(step,true)
        case 126: resize?(-step,true)
        case 115: resize?(-10000,true)
        case 119: resize?(10000,true)
        case 36,49,76: resize?(nil,true)
        default: super.keyDown(with:event)
        }
    }
}
