import AppKit
import AVFoundation
import FolderLensCore
import ImageIO
import UniformTypeIdentifiers

/// 原版“工具 → 缓存与诊断…”：数据位置、运行环境、当前目录和结果数、缩略图缓存用量，
/// 媒体解码能力，以及清理缩略图缓存。
@MainActor
final class DiagnosticsSheet: SheetForm {
    unowned let host: MainWindowController
    let summary = NSTextField(wrappingLabelWithString: "")
    let capabilities = NSTextField(wrappingLabelWithString: "正在检测媒体组件…")
    private let recheck = NSButton(title: "重新检测媒体组件", target: nil, action: nil)
    private let reveal = NSButton(title: "打开数据文件夹", target: nil, action: nil)
    private(set) var busy = false
    private(set) var lastCleanup: ThumbnailStore.Cleanup?

    init(host: MainWindowController) {
        self.host = host
        super.init(title: "缓存与诊断", primary: "清理缩略图缓存", secondary: "关闭")
        summary.preferredMaxLayoutWidth = Self.width
        summary.isSelectable = true
        stack.addArrangedSubview(summary)
        reveal.target = self
        reveal.action = #selector(openData)
        stack.addArrangedSubview(reveal)
        capabilities.preferredMaxLayoutWidth = Self.width
        capabilities.isSelectable = true
        capabilities.textColor = .secondaryLabelColor
        stack.addArrangedSubview(capabilities)
        recheck.target = self
        recheck.action = #selector(detect)
        stack.addArrangedSubview(recheck)
        primary.keyEquivalent = ""
        secondary.keyEquivalent = "\r"
        primary.isEnabled = host.grid.thumbnails.store != nil
        finishLayout()
        refresh()
        detect()
    }

    private var store: ThumbnailStore? { host.grid.thumbnails.store }

    func refresh() {
        let b = host.browser
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版本"
        let system = ProcessInfo.processInfo.operatingSystemVersion
        var machine = utsname()
        uname(&machine)
        let arch = withUnsafeBytes(of: machine.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        let place = b.collection.map { "收藏夹“\($0)”" } ?? b.root?.path ?? "未打开"
        let base = [
            "数据位置：\(b.library?.directory.path ?? "不可用")",
            "FolderLens \(version) · macOS \(system.majorVersion).\(system.minorVersion).\(system.patchVersion) · \(arch == "arm64" ? "Apple 芯片" : arch)",
            "当前目录：\(place)",
            "当前结果：\(b.results.count.formatted())"
        ]
        let tail = [
            "缓存上限：256 MiB；超过 7 天未使用的缩略图会自动清理。",
            "文件列表每次打开重新扫描；缓存只用于加快缩略图和视频封面的显示。",
            "清理缓存不会更改原文件。"
        ]
        guard let store else {
            summary.stringValue = (base + ["缩略图缓存：不可用（数据目录无法写入）"] + tail).joined(separator: "\n")
            window.setContentSize(stack.fittingSize)
            return
        }
        summary.stringValue = (base + ["缩略图缓存：正在统计…"] + tail).joined(separator: "\n")
        Task {
            let stats = await Task.detached(priority: .userInitiated) { store.statistics() }.value
            let line = "缩略图缓存：\(ByteCountFormatter.string(fromByteCount: stats.bytes, countStyle: .file)) · \(stats.entries.formatted()) 项" +
                "（本次运行命中 \(stats.hits.formatted()) 次）"
            summary.stringValue = (base + [line] + tail).joined(separator: "\n")
            window.setContentSize(stack.fittingSize)
        }
    }

    @objc func detect() {
        recheck.isEnabled = false
        Task {
            let text = await Task.detached(priority: .userInitiated) { Self.capabilityText() }.value
            capabilities.stringValue = text
            recheck.isEnabled = true
            window.setContentSize(stack.fittingSize)
        }
    }

    /// 实际读取系统可解码的类型，而不是写死列表。
    nonisolated static func capabilityText() -> String {
        let images = (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).compactMap { UTType($0) }
        func has(_ identifier: String) -> String { images.contains { $0.identifier == identifier } ? "可用" : "不可用" }
        let raw = images.filter { $0.conforms(to: .rawImage) }.count
        let media = AVURLAsset.audiovisualTypes().count
        return [
            "图片：系统 ImageIO 可读 \(images.count) 种格式。HEIC \(has("public.heic"))，AVIF \(has("public.avif"))，WebP \(has("org.webmproject.webp"))，JPEG XL \(has("public.jpeg-xl"))。",
            "RAW：系统可解码 \(raw) 种相机 RAW 格式，支持的机型随 macOS 更新；不能解码时使用相机内嵌预览。",
            "视频与音频：系统 AVFoundation 可读 \(media) 种类型。MKV、部分 AVI 和 WMV 不能内置播放，可用外部播放器打开。"
        ].joined(separator: "\n")
    }

    @objc private func openData() {
        guard let folder = host.browser.library?.directory, !host.browser.verification else { return }
        NSWorkspace.shared.open(folder)
    }

    override func primaryClicked() {
        guard !busy, let store else { return }
        busy = true
        primary.isEnabled = false
        Task {
            let cleanup = await Task.detached(priority: .userInitiated) { store.clear() }.value
            busy = false
            primary.isEnabled = true
            lastCleanup = cleanup
            host.note("已清理 \(cleanup.entries.formatted()) 项缓存（\(ByteCountFormatter.string(fromByteCount: cleanup.bytes, countStyle: .file))）；正在显示的缩略图保留。")
            refresh()
        }
    }
}

extension MainWindowController {
    @objc func showDiagnostics(_ sender: Any?) {
        let sheet = DiagnosticsSheet(host: self)
        diagnostics = sheet
        sheet.present(on: window, verification: browser.verification)
    }
}
