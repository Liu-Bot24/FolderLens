import AppKit

/// 原版“使用帮助与快捷键”（F1）：五段说明和常用快捷键，按 Mac 的按键写。
@MainActor
final class HelpWindowController: NSWindowController {
    static let sections: [(String, String)] = [
        ("浏览目录", """
        从工具栏切换普通浏览和穿透浏览。普通浏览只列当前目录的文件和子目录，单击选中目录，双击或按回车进入。“全屏时跨目录浏览”默认开启，全屏查看图片或视频时可以继续到相邻目录。穿透浏览汇总各层文件，当前目录算第 1 层，默认所有层级。搜索框只搜索文件名。工具栏的文件类型、搜索和筛选共同限定列表内容，排序决定显示顺序；按文件夹分组时，先排文件夹，再排组内文件。

        ⌘O  打开目录
        ⌘L  输入文件夹地址；⇧⌘G  前往文件夹
        ⌘[ / ⌘]  后退 / 前进
        ⌘↑  上一级文件夹
        ⌘R  重新扫描；⌘.  停止扫描
        ⌘F  搜索文件名（阅读文本时查找正文）
        ⌘1 / ⌘2  网格 / 详情
        """),
        ("查看图片", """
        单击文件在右侧预览，点左右箭头切换文件。拖动左边界调整宽度，点双向箭头临时加宽。拖动文件名下的横线改变预览高度，双击还原。点“信息”收起或展开详情。

        图片可点百分比选择适屏、等宽或实际像素，长图默认从顶部等宽阅读。文本和 Markdown 可滚动阅读、调整字号，Markdown 可切换原文。双击图片或在列表中按回车进入全屏，⌃⌘F 在全屏与窗口查看之间切换，Esc 返回列表。

        按住鼠标临时放大，松开恢复；默认 250%，可在“工具 › 图片查看设置…”更改倍率和整张图片 / 局部放大镜。检查器中的预览始终使用局部放大镜。

        滚轮切换图片；⌘ + 滚轮或捏合缩放。放大后拖动平移，也可用方向键移动画面；适屏时 ← / → 切换文件。
        Page Up / Page Down  上一个 / 下一个文件
        Home / End  第一项 / 最后一项
        B 或 *  适屏与等宽切换
        ⌘0  原图 100%；⌘9  适屏
        + / −  放大 / 缩小
        R / ⇧R  顺时针 / 逆时针旋转画面
        空格  下一张
        ⇧⌘F  开始 / 暂停幻灯片（停留时间和从头播放在“显示 › 幻灯片设置…”中设置）
        """),
        ("视频与文件操作", """
        单击视频查看封面，双击使用外部播放器打开。可在“工具 › 播放器设置…”选择播放器或改为内置播放；“工具 › 播放筛选结果…”需要该播放器支持 M3U8。

        ⌘C  拷贝所选文件；⌘X / ⌘V  剪切 / 粘贴；⌥⌘V  移动到这里
        ⇧⌘C  复制所选文件的完整路径
        ⌘I  属性
        空格或 ⌘Y  快速查看
        F2  重命名；⌘⌫  移到废纸篓，⌘Z  撤销
        右键点按  打开文件操作菜单

        图片旋转只影响显示，应用不会修改原文件。
        """),
        ("收藏与标签筛选", """
        收藏只记录文件位置，不会复制或移动原文件。图片、视频和其他文件都能放入收藏夹；可在筛选中包含或排除指定收藏夹的内容。文件在别处改名、移动或删除后，确认旧位置不存在时收藏记录会移除；在收藏夹中重命名，或在同一磁盘内移动，当前收藏夹的记录会跟随。

        缩略图右上角的星标可快速收藏（也可按 S）：第一次使用时选择收藏夹，之后收藏到同样的收藏夹；点按实心星标从全部收藏夹移除。右键菜单可选择收藏夹。
        """),
        ("浏览设置与目录容量", """
        保存视图会记住文件夹、筛选和浏览位置，与收藏文件不同。目录容量统计包含子文件夹；尚未扫描完时显示部分结果，不能据此判断文件夹为空。筛选依赖的尺寸或时长尚未读取时，会单独说明。
        """)
    ]

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 620),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "FolderLens 使用帮助"
        window.minSize = NSSize(width: 380, height: 260)
        window.isReleasedWhenClosed = false
        self.init(window: window)
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (title, body) in Self.sections {
            let heading = NSTextField(labelWithString: title)
            heading.font = .systemFont(ofSize: 15, weight: .semibold)
            let text = NSTextField(wrappingLabelWithString: body)
            text.font = .systemFont(ofSize: 13)
            text.isSelectable = true
            let section = NSStackView(views: [heading, text])
            section.orientation = .vertical
            section.alignment = .leading
            section.spacing = 6
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48).isActive = true
            text.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        }
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = document
        window.contentView = scroll
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])
        window.center()
    }
}

extension MainWindowController {
    @objc func showHelp(_ sender: Any?) {
        let controller = help ?? HelpWindowController()
        help = controller
        guard !browser.verification else { return }
        controller.showWindow(sender)
    }
}
