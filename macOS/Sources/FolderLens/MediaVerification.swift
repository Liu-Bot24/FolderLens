import AppKit
import AVKit
import CoreAudio
import FolderLensCore
import Quartz

private final class WeakPlayer {
    weak var value: AVPlayer?
    init(_ player: AVPlayer?) { value = player }
}

extension VerificationRunner {
    static func media(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root else { throw VerificationError("缺少媒体夹具") }
        let b = w.browser, g = w.grid
        w.category(.all)
        w.showGrid()
        b.open(root)
        try await waitUntil("媒体目录", timeout: .seconds(30)) { b.hasSummary && g.settled }
        if options.scenario == "media-scroll" { try await scrollMedia(r, w); return }
        let files = try await rows(w)
        try r.check("媒体夹具", files.count == 15 && files[0].name == "01-video.mp4")
        switch options.scenario {
        case "finder": try await finder(r, w, files)
        case "playback": try await playback(r, w, files)
        default: try await matrix(r, w, files)
        }
    }

    private static func inspectMedia(_ index: Int, _ w: MainWindowController, _ file: ScannedFile) async throws -> MediaInfo {
        let pane = w.preview.media
        w.grid.select(index: index)
        try await waitUntil("检查器 \(file.name)", timeout: .seconds(16)) { pane.file == file && pane.info != nil }
        guard let info = pane.info else { throw VerificationError("未加载") }
        return info
    }

    private static func corners(_ image: CGImage) -> String {
        let bitmap = NSBitmapImageRep(cgImage: image)
        var code = ""
        for y in [1,3] {
            for x in [1,3] {
                guard let color = bitmap.colorAt(x: x*image.width/4, y: y*image.height/4)?.usingColorSpace(.sRGB) else { return "?" }
                let red = color.redComponent, green = color.greenComponent, blue = color.blueComponent
                if red > 0.8 && red - max(green, blue) > 0.35 { code += "R" }
                else if green > 0.8 && green - max(red, blue) > 0.35 { code += "G" }
                else if blue > 0.8 && blue - max(red, green) > 0.35 { code += "B" }
                else if min(red, green) > 0.8 && min(red, green) - blue > 0.35 { code += "Y" }
                else { code += "?" }
            }
        }
        return code
    }

    private static func loaderChecks(_ r: Recorder, _ files: [ScannedFile]) async throws {
        let loader = MediaLoader(timeout: .milliseconds(70)) { file, _ in
            if file.name == files[1].name { try? await Task.sleep(for: .milliseconds(300)) }
            return .failure("已执行")
        }
        var results = [String]()
        loader.gridMoved()
        let cancel = loader.request(files[0], large: false) { _ in results.append("取消后回调") }
        _ = loader.request(files[0], large: false) { results.append($0.error ?? "") }
        cancel()
        try await Task.sleep(for: .milliseconds(90))
        try r.check("排队不计入超时", results.isEmpty && loader.starts == 0 && loader.pending == 1)
        try await waitUntil("排队后取帧", timeout: .seconds(2)) { loader.pending == 0 }
        try r.check("排队合并和独立取消", results == ["已执行"] && loader.starts == 1)
        let first = loader.request(files[1], large: true) { _ in results.append("已取消") }
        _ = loader.request(files[1], large: true) { results.append($0.error ?? "") }
        first()
        try r.check("检查器与查看器共享在途任务", loader.pending == 1 && loader.starts == 2)
        try await waitUntil("取帧超时", timeout: .seconds(2)) { loader.pending == 0 }
        try r.check("执行超时只通知有效订阅者", results == ["已执行", "读取媒体超时"])
        let preview = PreviewViewController()
        _ = preview.view
        var cloud = files[5]
        cloud.placeholder = true
        preview.autoplayID = 42
        preview.show(cloud)
        try r.check("云端音频清除待播放标记", preview.autoplayID == nil && preview.media.player == nil)
        let starts = MediaLoader.shared.starts
        preview.show(files[0])
        preview.stopPlayback()
        try r.check("未开始播放时保留检查器任务", MediaLoader.shared.starts == starts + 1)
        preview.show(nil)
    }

    private static func matrix(_ r: Recorder, _ w: MainWindowController, _ files: [ScannedFile]) async throws {
        let pane = w.preview.media
        try await loaderChecks(r, files)
        let expected = ["RGBY", "-", "GYRB", "RGBY", "GRYB", "", "GRYB", "", "", "", "", "", "RGBY", "RGBY", ""]
        let badges = ["0:08", "-", "0:04", "0:04", "0:08", "0:08", "0:08", "0:08", "0:08", "0:08",
                      "未知", "未知", "< 0:01", "10:00", "0:08"]
        let codecs = ["H.264", "-", "HEVC", "H.264", "H.264", "AAC", "MP3", "AAC", "FLAC", "PCM",
                      "-", "-", "H.264", "H.264", "AAC"]
        var videoRows: [ObjectIdentifier] = []
        for (i, file) in files.enumerated() where i != 1 {
            let start = ContinuousClock.now
            let info = try await inspectMedia(i, w, file)
            if info.cover != nil { r.series["coverMs", default: []].append(MediaLoader.shared.lastLargeMilliseconds) }
            let code = info.cover.map(corners) ?? ""
            let fields = Dictionary(uniqueKeysWithValues: info.fields)
            if i == 0 {
                videoRows = w.preview.infoRowIDs
                try r.check("检查器显示视频字段",!videoRows.isEmpty && w.preview.visibleInfoKeys.contains("显示尺寸"))
            }
            if i == 5 {
                let keys = w.preview.visibleInfoKeys
                try r.check("音频复用信息行且移除视频专有字段",w.preview.infoRowIDs == videoRows &&
                            keys.contains("音轨") && !keys.contains("显示尺寸") && !keys.contains("帧率"))
            }
            let elapsed = ms(ContinuousClock.now - start)
            r.series["selectionMs", default: []].append(Double(elapsed))
            r.operations.append(fields.merging(["文件":file.name, "角标":info.badge, "色块":code,
                                                 "状态":info.error ?? "就绪"], uniquingKeysWith: { $1 }))
            try r.check("\(file.name) 不自动播放", pane.player == nil)
            let audio = (5...9).contains(i) || i == 14
            let broken = i == 10 || i == 11
            try r.check("\(file.name) 分类", file.kind == (audio ? .audio : .video))
            try r.check("\(file.name) 封面方向与时长", code == expected[i] && info.badge == badges[i], "\(code) \(info.badge)")
            if audio {
                try await waitUntil("音频网格封面完成", timeout: .seconds(15)) { w.grid.settled && MediaLoader.shared.pending == 0 }
                guard let cell = (w.grid.collectionView.item(at: w.grid.path(i)) as? GridItem)?.cell else {
                    throw VerificationError("音频网格未显示")
                }
                try r.check(file.name + " 音频附图与无附图图标", (cell.thumbnail.map(corners) ?? "") == expected[i]
                            && (i == 6 || cell.icon != nil) && cell.duration == nil)
                if i == 6 { try await r.mediaSnapshot("mp3-grid", w.window!) }
            }
            if !audio {
                let cell = (w.grid.collectionView.item(at: w.grid.path(i)) as? GridItem)?.cell
                try await waitUntil("网格角标", timeout: .seconds(15)) { cell?.duration != nil }
                try r.check("\(file.name) 网格封面与角标", cell?.duration == (broken ? "无法预览" : badges[i])
                            && (cell?.thumbnail.map(corners) ?? "") == expected[i])
            }
            if broken {
                try r.check("\(file.name) 明确失败及外部入口", pane.errorVisible && info.error != nil && info.seconds == nil
                            && pane.failureAction == "外部播放" && !pane.externalShown, pane.failureAction ?? "-")
                w.fileActions.verifiedOpen = nil
                pane.pressExternal()
                try r.check("\(file.name) 无法内置播放时可外部播放", w.fileActions.verifiedOpen == file.url)
                continue
            }
            // 原版“外部播放”（视频封面旁）和音频控制行的“外部播放器打开”。
            w.fileActions.verifiedOpen = nil
            if audio { pane.audioOutside.performClick(nil) } else { pane.pressExternal() }
            try r.check("\(file.name) 外部播放入口", (audio || pane.externalShown) && w.fileActions.verifiedOpen == file.url)
            try r.check("\(file.name) 元数据", info.audio == audio && fields["编码"] == codecs[i]
                        && fields["时长"] == badges[i] && fields["码率"]?.hasSuffix("kb/s") == true
                        && fields["音轨"] == ([2,3,12,13].contains(i) ? "无" : "1 条 · " + (audio ? codecs[i] : "AAC")), "\(fields)")
            if !audio {
                let size = i == 2 ? "180 × 320" : i == 3 ? "480 × 180" : "320 × 180"
                try r.check("\(file.name) 旋转与显示比例", pane.durationLabel == badges[i] && fields["显示尺寸"] == size
                            && fields["帧率"] == (i == 13 ? "8 fps" : "24 fps")
                            && fields["像素比例"] == (i == 3 ? "1.5 : 1" : "1 : 1")
                            && fields["旋转"] == (i == 2 ? "-90°" : "0°"), "\(fields)")
                if i == 3, let cover = info.cover {
                    try r.check("非方形像素封面", abs(Double(cover.width)/Double(cover.height) - 8/3.0) < 0.02)
                }
            }
            pane.playPause()
            try await playing(pane, video: !audio)
            try r.check("\(file.name) 实际播放", (pane.player?.rate ?? 0) > 0)
        }
        pane.reset()
        w.category(.audio)
        try await waitUntil("纯音轨 MP4", timeout: .seconds(5)) { !w.browser.queryChanged }
        try r.check("音频分类含纯音轨 MP4", try await rows(w).map(\.name) == (Array(files[5...9]) + [files[14]]).map(\.name))
        var placeholder = files[0]
        placeholder.placeholder = true
        let count = MediaLoader.shared.starts
        pane.show(placeholder, autoplay: true)
        try r.check("占位文件不启动解码和播放", MediaLoader.shared.starts == count && pane.player == nil && pane.info?.cover == nil)
    }

    static func playing(_ pane: MediaPane, video: Bool) async throws {
        try await waitUntil("播放器开始输出", timeout: .seconds(16)) {
            guard let player = pane.player else { return false }
            return player.rate > 0 && player.currentTime().seconds > 0.05 && (!video || pane.videoReady)
        }
        guard let player = pane.player, player.isMuted || player.currentItem?.audioMix != nil else {
            pane.stopPlayback()
            throw VerificationError("自动检查没有静音")
        }
    }

    private static func processAudio() -> Int? {
        var pid = getpid(), object: AudioObjectID = 0, running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object) == noErr, object != 0 else { return nil }
        address.mSelector = kAudioProcessPropertyIsRunningOutput
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr else { return nil }
        return Int(running)
    }

    private static func playback(_ r: Recorder, _ w: MainWindowController, _ files: [ScannedFile]) async throws {
        let pane = w.preview.media, g = w.grid, v = w.viewer, b = w.browser
        guard let window = w.window, let data = b.dataDir else { throw VerificationError("缺少窗口或隔离目录") }
        func stopped(_ name: String, _ source: MediaPane, _ action: () async throws -> Void) async throws {
            let old = WeakPlayer(source.player)
            try r.check(name + "前确在播放", (old.value?.rate ?? 0) > 0)
            try await waitUntil(name + "进程音频开始", timeout: .seconds(3)) { processAudio() == 1 }
            r.metric(name + "前输出", processAudio() ?? -1)
            try await action()
            if name != "删除播放文件" {
                try r.check(name + "立即解除绑定", source.player == nil && (old.value?.currentItem == nil) && (old.value?.rate ?? 0) == 0)
            }
            try await waitUntil(name + "释放", timeout: .seconds(4)) { source.player == nil && old.value == nil }
            try r.check(name + "停播且无引用", source.stoppedRate == 0 && old.value == nil && source.player == nil)
            try await waitUntil(name + "音频输出停止", timeout: .seconds(5)) { processAudio() != 1 }
            let output = processAudio()
            r.metric(name + "后输出", output ?? -1)
            try r.check(name + "进程无音频输出", output == 0, "Core Audio \(String(describing: output))")
        }
        func key(_ text: String, _ code: UInt16) async throws {
            try await prepareKeyboard(window)
            try shortcut(text, code: code, command: false)
        }
        func playerFocus(_ pane: MediaPane) throws {
            guard let movie = pane.movie else { throw VerificationError("缺少视频控件") }
            let focused = window.makeFirstResponder(movie)
            try r.check("播放器取得键盘焦点", focused && (window.firstResponder as? NSView)?.isDescendant(of: movie) == true)
        }
        let initialWidth = g.view.bounds.width
        r.metric("initialGridWidth", initialWidth)
        func snapshots(_ name: String) async throws {
            for dark in [false, true] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                try await Task.sleep(for: .milliseconds(250))
                let width = g.view.bounds.width
                r.metric(name + "GridWidth", width)
                try r.check(name + "播放保持网格宽度", abs(width - initialWidth) < 1, "\(initialWidth) → \(width)")
                try r.check(name + "信息靠上", abs(w.preview.infoOffset) < 2, "\(w.preview.infoOffset)")
                try r.check(name + "截图时播放", (pane.player?.rate ?? 0) > 0)
                try await r.mediaSnapshot(name + (dark ? "-dark" : "-light"), window)
            }
        }

        _ = try await inspectMedia(0, w, files[0])
        window.contentView?.layoutSubtreeIfNeeded()
        r.metric("posterGridWidth", g.view.bounds.width)
        try r.check("视频封面保持网格宽度", abs(g.view.bounds.width - initialWidth) < 1)
        let cold = SoakTiming()
        SoakTiming.current = cold
        let heartbeat = MainPulse()
        defer { heartbeat.stop(); SoakTiming.current = nil }
        pane.playPause()
        try await playing(pane, video: true)
        heartbeat.stop()
        SoakTiming.current = nil
        r.metric("coldGap",heartbeat.maximum)
        for (name,value) in cold.maxima { r.metric("cold."+name,value) }
        try await snapshots("video")
        pane.playPause()
        try r.check("视频暂停", pane.player?.rate == 0)
        pane.playPause()
        try await playing(pane, video: true)
        try playerFocus(pane)
        try await stopped("切换选择", pane) { g.select(index: 1) }
        try r.check("检查器播放器移除归还焦点", window.firstResponder === g.document)
        g.select(index: 0)
        window.makeFirstResponder(g.document)
        // 双击按类型打开：视频默认交给系统关联的播放器（原版 OpenSelected）。
        g.openImage?(0)
        try await waitUntil("默认外部打开视频",timeout:.seconds(4)) { w.fileActions.verifiedOpen == files[0].url }
        try r.check("默认不启动内置播放器", !w.viewing && v.media.player == nil)
        var preferences = v.settings
        preferences.internalVideo = true
        v.saveSettings(preferences)
        g.openImage?(0)
        try await playing(v.media, video: true)
        try r.check("视频隐藏图片工具", window.toolbar?.items.filter { ["viewerZoom", "viewerScale", "viewerRotate"].contains($0.itemIdentifier.rawValue) }.allSatisfy(\.isHidden) == true)
        try await prepareKeyboard(window)
        try playerFocus(v.media)
        func fullScreenKey() throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3),
                window.performKeyEquivalent(with: event) else { throw VerificationError("播放器焦点下全屏失败") }
        }
        try fullScreenKey()
        try await waitUntil("视频全屏", timeout: .seconds(6)) { v.isImmersive && !w.transitioning }
        // 原版全屏视频同样有四边浮层；Mac 版底边留给播放器控件，指针由播放器管理。
        v.hud.motion(CGPoint(x:v.view.bounds.maxX-1,y:2))
        try r.check("全屏视频底边留给播放控件",v.hud.panels[1].isHidden && !v.hud.panels[3].isHidden && !v.hud.cursorHidden)
        v.hud.motion(CGPoint(x:v.view.bounds.midX,y:v.view.bounds.maxY-2))
        try r.check("全屏视频顶部胶片条",!v.hud.panels[0].isHidden && v.hud.strip.itemCount == b.results.count
                    && v.hud.strip.collection.selectionIndexPaths == [IndexPath(item:0,section:0)])
        v.hud.motion(CGPoint(x:v.view.bounds.midX,y:v.view.bounds.midY))
        try await waitUntil("浮层淡出",timeout:.seconds(2)) { v.hud.panels.allSatisfy { $0.isHidden } }
        try await prepareKeyboard(window)
        try fullScreenKey()
        try await waitUntil("视频退出全屏", timeout: .seconds(6)) { !v.isImmersive && !w.transitioning }
        try playerFocus(v.media)
        try await stopped("查看器下一项", v.media) { try await key("\u{F72D}", 121) }
        try await waitUntil("混排图片", timeout: .seconds(6)) { v.displayedID == b.results.id(at: 1) }
        let tools = window.toolbar?.items.filter { ["viewerZoom","viewerScale","viewerRotate"].contains($0.itemIdentifier.rawValue) } ?? []
        try r.check("图片恢复工具和画布焦点", tools.count == 3 && tools.allSatisfy { !$0.isHidden } && window.firstResponder === v.canvas)
        try await key("\u{F702}", 123)
        try await waitUntil("混排视频", timeout: .seconds(6)) { v.media.info != nil }
        try r.check("切到视频停在封面", v.media.player == nil && v.media.file == files[0])
        // 原版查看器中空格在视频上也翻到下一项，方便连续翻阅。
        try await key(" ",49)
        try await waitUntil("空格翻到图片",timeout:.seconds(6)) { v.displayedID == b.results.id(at:1) }
        try r.check("翻页时列表选中跟随", g.previewID == b.results.id(at:1))
        try await key("\u{7f}",51)
        try await waitUntil("退格回视频",timeout:.seconds(6)) { v.media.file == files[0] && v.media.info != nil }
        v.media.playPause()
        try await playing(v.media, video: true)
        try playerFocus(v.media)
        try await stopped("返回浏览", v.media) { try await key("\u{1b}", 53) }
        try r.check("播放器焦点下 Esc 返回浏览", !w.viewing && window.firstResponder === g.document)
        _ = try await inspectMedia(6, w, files[6])
        pane.playPause()
        try await playing(pane, video: false)
        try r.check("初始音量", pane.player?.volume == 0.5)
        try await snapshots("audio")
        pane.volume.floatValue = 0.3
        pane.changeVolume()
        pane.changeMute()
        try r.check("静音和音量", pane.player?.isMuted == true && pane.player?.volume == 0.3)
        pane.changeMute()
        for (i, rate) in [Float(0.5), 1, 1.25, 1.5, 2].enumerated() {
            pane.speed.selectItem(at: i)
            pane.changeSpeed()
            try r.check("倍速 \(rate)", pane.player?.rate == rate)
        }
        pane.playPause()
        try r.check("暂停及恢复声音", pane.player?.rate == 0 && pane.player?.isMuted == false)
        try await waitUntil("允许定位", timeout: .seconds(4)) { pane.progress.isEnabled }
        pane.progress.doubleValue = 0.5
        pane.seek()
        try await waitUntil("进度定位", timeout: .seconds(5)) { abs((pane.player?.currentTime().seconds ?? 0) - 4) < 0.2 }
        pane.playPause()
        try await playing(pane, video: false)
        try await waitUntil("音频自然结束", timeout: .seconds(8)) { pane.ended && pane.player?.rate == 0 }
        pane.playPause()
        try await playing(pane, video: false)
        try r.check("重播从头开始并清除标记", !pane.ended && (pane.player?.currentTime().seconds ?? 8) < 2)
        try r.check("负时间夹至零，未知仍未知", MediaPane.elapsedText(-0.02) == "0:00" && MediaPane.elapsedText(.nan) == "未知")
        pane.changeMute()
        try await stopped("切换音频", pane) { g.select(index: 0) }
        let copyRoot = data.appendingPathComponent("playback", isDirectory: true)
        let copy = copyRoot.appendingPathComponent("a.mp4", isDirectory: false)
        try await Task.detached {
            try FileManager.default.createDirectory(at: copyRoot, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: files[0].url, to: copy)
            try FileManager.default.copyItem(at: files[0].url, to: copyRoot.appendingPathComponent("b.mp4"))
        }.value
        _ = try await inspectMedia(0, w, files[0])
        pane.playPause()
        try await playing(pane, video: true)
        try r.check("视频不继承音频的静音和音量", pane.player?.isMuted == false && pane.player?.volume == 1)
        try await stopped("切换根目录", pane) { b.open(copyRoot) }
        try await waitUntil("独立副本", timeout: .seconds(10)) { b.hasSummary && b.results.count == 2 }
        g.openImage?(0)
        try await playing(v.media, video: true)
        try playerFocus(v.media)
        try await stopped("删除播放文件", v.media) {
            guard v.media.file?.url == copy else { throw VerificationError("删除路径不匹配") }
            try await Task.detached { try external("/bin/rm", [copy.path]) }.value
        }
        try r.check("删除后画布焦点", window.firstResponder === v.canvas)
        try await key("\u{1b}", 53)
        try await waitUntil("删除同步", timeout: .seconds(8)) { b.results.count == 1 }
        g.select(index: 0)
        g.openImage?(0)
        try await playing(v.media, video: true)
        try await stopped("关闭窗口", v.media) { window.close() }
    }

    private static func scrollMedia(_ r: Recorder, _ w: MainWindowController) async throws {
        let g = w.grid, loader = MediaLoader.shared
        try r.check("500 个视频", w.browser.results.count == 500)
        try await waitUntil("封面首屏", timeout: .seconds(20)) { loader.pending == 0 }
        func checkVisible(_ stage: String) throws {
            let paths = g.collectionView.indexPathsForVisibleItems()
            var patterns = Set<String>()
            for path in paths {
                guard let cell = (g.collectionView.item(at: path) as? GridItem)?.cell,
                      let number = Int(String(cell.title.dropLast(4))), let image = cell.thumbnail else {
                    throw VerificationError("缺少可见封面")
                }
                let pattern = corners(image)
                patterns.insert(pattern)
                let even = number.isMultiple(of: 2)
                try r.check(stage + " " + cell.title, number == g.ordinal(path) + 1 &&
                    cell.duration == (even ? "0:08" : "0:04") && pattern == (even ? "RGBY" : "GRYB"))
            }
            try r.check(stage + " 可拒绝错代封面", patterns == ["RGBY", "GRYB"])
        }
        try checkVisible("首屏")
        let start = try residentMiB()
        var peak = start, gap = 0.0
        var last = CACurrentMediaTime()
        let pulse = Timer(timeInterval: 0.005, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                gap = max(gap, (now-last)*1000)
                last = now
            }
        }
        RunLoop.main.add(pulse, forMode: .common)
        defer { pulse.invalidate() }
        for pass in 0..<3 {
            for i in stride(from: 0, through: 500, by: 5) {
                g.jump(to: min(499, i))
                try await Task.sleep(for: .milliseconds(12))
                peak = max(peak, try residentMiB())
            }
            try await waitUntil("滚动清空待办", timeout: .seconds(20)) { g.settled && loader.pending == 0 }
            try checkVisible("第 \(pass + 1) 轮末屏")
            let settled = try residentMiB()
            peak = max(peak, settled)
            r.series["rssMiB", default: []].append(settled)
        }
        pulse.invalidate()
        r.metric("maxMainGapMs", gap)
        r.metric("peakJobs", loader.peak)
        r.metric("peakWaiting", loader.peakWaiting)
        r.metric("cancelled", loader.cancellations)
        r.metric("started", loader.starts)
        r.metric("startMiB", start)
        r.metric("peakMiB", peak)
        try r.check("并发与取消", loader.peak == 2 && loader.cancellations > 0 && loader.peakWaiting < 100)
        try r.check("主线程间隔不超过 50 ms", gap <= 50, "\(gap)")
        try r.check("内存有界", peak - start < 180 && (r.series["rssMiB"]![2] - r.series["rssMiB"]![1]) < 50)
        try r.check("末屏有效", g.collectionView.indexPathsForVisibleItems().contains(g.path(499)) &&
                    (g.collectionView.item(at: g.path(499)) as? GridItem)?.cell.duration == "0:08")
    }

    private static func finder(_ r: Recorder, _ w: MainWindowController, _ files: [ScannedFile]) async throws {
        let actions = w.fileActions, board = actions.pasteboard, g = w.grid
        defer { board.releaseGlobally() }
        g.updateSelection([0, 1], focus: 1)
        let urls = Array(files.prefix(2)).map(\.url)
        var revealed: [URL] = []
        actions.revealURLs = { revealed = $0 }
        actions.reveal()
        try await waitUntil("Finder 参数", timeout: .seconds(5)) { revealed == urls }
        try r.check("定位原件", revealed == urls)
        let menu = g.fileMenu(at: 0)
        let commands = ["在 Finder 中显示", "打开", "打开方式", "复制路径", "快速查看"]
        let main = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == "文件" }
        for candidate in [menu, main] {
            try r.check("文件命令完整", commands.allSatisfy { candidate?.item(withTitle: $0) != nil })
            guard let sub = candidate?.item(withTitle: "打开方式")?.submenu else { throw VerificationError("缺少子菜单") }
            actions.menuNeedsUpdate(sub)
            try r.check("应用列表和其他入口", sub.items.count > 1 && sub.items.last?.title == "其他…")
        }
        try await prepareKeyboard(w.window)
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.window?.windowNumber ?? 0,
            context: nil, characters: "ç", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8) else {
            throw VerificationError("无法创建快捷键")
        }
        try r.check("复制路径快捷键", NSApp.mainMenu?.performKeyEquivalent(with: event) == true)
        try await waitUntil("路径", timeout: .seconds(5)) { board.string(forType: .string) != nil }
        try r.check("多路径换行", board.string(forType: .string) == urls.map(\.path).joined(separator: "\n"))
        for details in [false, true] {
            if details { w.showDetails() }
            try await waitUntil("拖动行", timeout: .seconds(5)) { g.cachedURL(at: 1) != nil && g.settled }
            let writer = details ? g.tableView(g.table, pasteboardWriterForRow: 1)
                : g.collectionView(g.collectionView, pasteboardWriterForItemAt: g.path(1))
            guard let writer else { throw VerificationError("无文件 URL") }
            board.clearContents()
            try r.check("拖出 URL \(details)", board.writeObjects([writer]) && board.types?.contains(.fileURL) == true &&
                        (board.readObjects(forClasses: [NSURL.self]) as? [URL]) == [urls[1]])
        }
        guard let panel = QLPreviewPanel.shared(), let window = w.window,
              let quick = main?.item(withTitle: "快速查看") else { throw VerificationError("缺少快速查看面板") }
        func commandY(_ target: NSWindow) async throws {
            try await prepareKeyboard(target)
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber, context: nil,
                characters: "y", charactersIgnoringModifiers: "y", isARepeat: false, keyCode: 16) else {
                throw VerificationError("无法创建快速查看快捷键")
            }
            NSApp.sendEvent(event)
        }
        func previewing(_ url: URL) async throws {
            do {
                try await waitUntil("快速查看面板 \(url.lastPathComponent)", timeout: .seconds(6)) {
                    panel.isVisible && panel.dataSource === actions && actions.previews == [url]
                        && panel.currentPreviewItem?.previewItemURL == url
                }
            } catch {
                throw VerificationError("\(error) 可见 \(panel.isVisible) 控制 \(panel.dataSource === actions) 选区 \(g.selected) 路径 \(actions.previews) 当前 \(String(describing: panel.currentPreviewItem?.previewItemURL))")
            }
        }
        func closed(_ label: String) async throws {
            do {
                try await waitUntil(label, timeout: .seconds(5)) { !panel.isVisible && actions.previews.isEmpty && panel.dataSource == nil }
            } catch {
                throw VerificationError("\(error) 可见 \(panel.isVisible) 数据源 \(String(describing: panel.dataSource)) 请求 \(actions.previewRequested) 路径 \(actions.previews) 查看器 \(w.viewing) 同面板 \(panel === QLPreviewPanel.shared())")
            }
            try r.check(label, !w.acceptsPreviewPanelControl(panel))
        }

        g.select(index: 1)
        try await commandY(window)
        try await previewing(urls[1])
        try r.check("快速查看目标", panel.dataSource === actions && actions.previews == [urls[1]])
        try await commandY(panel)
        try await closed("快速查看为键盘目标时关闭")
        g.select(index: 0)
        try await commandY(window)
        try await previewing(urls[0])
        g.select(index: 1)
        try await previewing(urls[1])
        try r.check("选择变化后卸下旧视频", !actions.previews.contains(urls[0]))
        panel.performClose(nil)
        try await closed("关闭按钮解除控制")
        try await commandY(window)
        try await previewing(urls[1])
        g.updateSelection([], focus: nil)
        try await closed("清空选择自动关闭")
        // 模拟选择已清空但系统仍显示面板的过渡状态。
        panel.makeKeyAndOrderFront(nil)
        try r.check("无选择仍可关闭可见面板", g.selected.isEmpty && panel.isVisible && actions.validateMenuItem(quick))
        try await commandY(panel)
        try await closed("空选区快捷键关闭")
        _ = try await inspectMedia(0, w, files[0])
        try await commandY(window)
        try await previewing(urls[0])
        w.preview.media.playPause()
        try await closed("检查器播放关闭快速查看")
        try await playing(w.preview.media, video: true)
        try await commandY(window)
        try await previewing(urls[0])
        try r.check("快速查看释放内置播放", w.preview.media.player == nil)
        w.enterViewer(0)
        try await closed("进入查看器关闭面板")
        try await playing(w.viewer.media, video: true)
        try await commandY(window)
        try await previewing(urls[0])
        try r.check("快速查看释放查看器播放", w.viewer.media.player == nil)
        w.viewer.move(.next)
        try await previewing(urls[1])
        w.exitViewer()
        try await closed("退出查看器关闭面板")
        try await commandY(window)
        actions.dismiss()
        try await Task.sleep(for: .milliseconds(150))
        try r.check("迟到结果不重新打开", !panel.isVisible && actions.previews.isEmpty)
        try await dragSelection(r, w, board)
    }

    private static func dragSelection(_ r: Recorder, _ w: MainWindowController, _ board: NSPasteboard) async throws {
        guard let data = w.browser.dataDir, let window = w.window else { throw VerificationError("缺少临时目录") }
        let root = data.appendingPathComponent("drag", isDirectory: true)
        let g = w.grid, b = w.browser
        let urls = try await Task.detached {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return try (0..<2100).map { i in
                let url = root.appendingPathComponent(String(format: "%04d", i) + (i == 0 ? ".txt" : ".pdf"), isDirectory: false)
                try Data("test".utf8).write(to: url)
                return url
            }
        }.value
        w.showGrid()
        b.open(root)
        try await waitUntil("跨页多选夹具", timeout: .seconds(10)) { b.hasSummary && b.results.count == urls.count && g.settled }
        let selection = IndexSet(integersIn: 0...500)
        g.restore(selection, first: 500, offset: 0)
        try r.check("未加载页准备中整批拒绝", g.cachedURL(at: 256) == nil &&
                    g.collectionView(g.collectionView, pasteboardWriterForItemAt: g.path(0)) == nil)
        try await waitUntil("完整选区", timeout: .seconds(6)) { g.dragReady }
        func verifyWriters(_ label: String) throws {
            let writers = g.selected.compactMap { i in
                g.details ? g.tableView(g.table, pasteboardWriterForRow: i)
                    : g.collectionView(g.collectionView, pasteboardWriterForItemAt: g.path(i))
            }
            board.clearContents()
            try r.check(label, writers.count == selection.count && board.writeObjects(writers)
                        && (board.readObjects(forClasses: [NSURL.self]) as? [URL]) == Array(urls.prefix(501)))
        }
        try verifyWriters("网格跨页 501 项完整且有序")
        w.showDetails()
        try verifyWriters("切换详情后 501 项完整且有序")
        for i in stride(from: 128, to: 2050, by: 128) {
            g.jump(to: i)
            try await waitUntil("滚动触发分页淘汰", timeout: .seconds(3)) { g.cachedURL(at: i) != nil && g.settled }
        }
        try r.check("首项已淘汰仍按首项类型打开", g.cachedURL(at: 0) == nil &&
            w.fileActions.applicationTarget == urls[0] && w.preview.selectedFile?.url == urls[500])
        try verifyWriters("淘汰视口缓存后 501 项完整")
        w.showGrid()
        g.jump(to: 0)
        g.selectAllFiles()
        guard let rect = g.frame(at: 0) else { throw VerificationError("缺少首格") }
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            let point = g.document.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1) else { throw VerificationError("鼠标事件失败") }
            return event
        }
        g.collectionView.mouseDown(with: try mouse(.leftMouseDown))
        try r.check("虚拟选区按下不丢失", g.virtualSelection && g.selected.count == 2100)
        g.collectionView.mouseDragged(with: try mouse(.leftMouseDragged))
        try await waitUntil("超限提示", timeout: .seconds(3)) { w.libraryUI.notice?.contains("2048") == true }
        try r.check("超限拖动不丢选区", g.selected.count == 2100)
        g.collectionView.mouseDown(with: try mouse(.leftMouseDown))
        g.collectionView.mouseUp(with: try mouse(.leftMouseUp))
        try r.check("未拖动时松开单选", g.selected == [0])
    }
}
