import AppKit

/// 原版浏览区底部的状态栏（BrowserStatusBar 和窗口底部的 Status）：左侧是结果统计、扫描进度和操作提示，
/// 结果不完整时显示“查看详情”；右侧是“相对路径”和缩略图大小（100–300）。
/// 扫描时这些内容不断变化，放在这里而不是工具栏里，工具栏的布局保持不变。
@MainActor
final class StatusBar: NSView {
    let label = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    let warning = NSButton()
    let paths = NSButton(checkboxWithTitle: "相对路径", target: nil, action: nil)
    let slider = NSSlider(value: 132, minValue: 100, maxValue: 300, target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        label.font = small
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.setAccessibilityLabel("正在扫描")
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "结果不完整")?
            .withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
        warning.title = "查看详情"
        warning.imagePosition = .imageLeading
        warning.isBordered = false
        warning.controlSize = .small
        warning.font = small
        warning.isHidden = true
        paths.controlSize = .small
        paths.font = small
        slider.controlSize = .small
        slider.isContinuous = false
        slider.toolTip = "缩略图大小"
        slider.setAccessibilityLabel("缩略图大小")
        slider.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let stack = NSStackView()
        stack.setViews([spinner, label, warning], in: .leading)
        stack.setViews([paths, slider], in: .trailing)
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        // 视图默认不裁剪到边界，脏区可能超出状态栏，只填充状态栏自身。
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        let line = 1 / (window?.backingScaleFactor ?? 2)
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - line, width: bounds.width, height: line).fill()
    }
}

/// 地址栏的文字随打开的文件夹变化。放在这个容器里，容器的宽度只由最小、最大宽度约束决定
/// （工具栏在两者之间按可用空间伸缩），里面的文本框按框架布局，打开文件夹不会让工具栏重新布局。
/// macOS 26 上窗口标题可见且工具栏放不下时，工具栏每次重新布局都会多出一组系统玻璃控件状态且不再释放。
@MainActor
final class ToolbarHost: NSView {
    private let height: CGFloat

    init(_ content: NSView, width: ClosedRange<CGFloat>) {
        let natural = content.intrinsicContentSize.height
        height = ceil(natural > 0 ? natural : content.frame.height)
        super.init(frame: NSRect(x: 0, y: 0, width: width.lowerBound, height: height))
        content.translatesAutoresizingMaskIntoConstraints = true
        content.autoresizingMask = [.width, .height]
        content.frame = bounds
        addSubview(content)
        widthAnchor.constraint(greaterThanOrEqualToConstant: width.lowerBound).isActive = true
        widthAnchor.constraint(lessThanOrEqualToConstant: width.upperBound).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: height) }
}
