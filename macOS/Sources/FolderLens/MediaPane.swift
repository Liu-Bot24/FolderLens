import AppKit
import AVKit
import FolderLensCore

@MainActor
final class MediaPane: NSView {
    // Verification drives real players, sometimes hundreds of times. Never
    // change the Mac's output device, system volume or the user's preferences.
    private static let verification = VerificationRunner.parse(CommandLine.arguments)?.scenario
    private let poster = PreviewImageView()
    private(set) var movie: AVPlayerView?
    private(set) var ended = false
    var willPlay: (() -> Void)?
    var restoreFocus: (() -> Void)?
    private let play = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    /// 原版“外部播放”（视频）和“外部播放器打开”（音频）：用播放器设置中指定的播放器，未指定时用系统默认应用。
    /// external 在无法内置播放时显示在原因下方；outside 是检查器中视频封面上的常驻按钮；
    /// audioOutside 在音频控制行，与原版音频工具一致。
    private let external = NSButton(title: "外部播放", target: nil, action: nil)
    private let outside = NSButton(title: "外部播放", target: nil, action: nil)
    let audioOutside = NSButton()
    private(set) var failed = false
    private let audioBar = NSStackView()
    let toggle = NSButton(), mute = NSButton(), speed = NSPopUpButton()
    let progress = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    let volume = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    let elapsed = NSTextField(labelWithString: "0:00"), total = NSTextField(labelWithString: "未知")
    private let rates: [Float] = [0.5, 1, 1.25, 1.5, 2]
    private var generation = 0
    private var cancelCover: (() -> Void)?
    private var opening: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var fileWatch: DispatchSourceFileSystemObject?
    private var wantsPlay = false
    private(set) var player: AVPlayer?
    private(set) var file: ScannedFile?
    private(set) var info: MediaInfo?
    private(set) var stoppedRate: Float?
    var inspector = false {
        didSet {
            guard inspector else { return }
            play.title = ""
            play.bezelStyle = .regularSquare
            play.imagePosition = .imageOnly
            play.image = NSImage(systemSymbolName:"play.fill",accessibilityDescription:"播放")?
                .withSymbolConfiguration(.init(pointSize:19,weight:.medium))
            play.layer?.cornerRadius = 26
        }
    }
    var onInfo: ((ScannedFile, MediaInfo) -> Void)?
    var openExternal: ((ScannedFile) -> Void)?
    var errorVisible: Bool { failed && !status.stringValue.isEmpty }
    var externalShown: Bool { !outside.isHidden }
    var failureAction: String? { external.isHidden ? nil : external.title }
    /// 验证用：按下当前可见的外部播放按钮。
    func pressExternal() { choose() }
    var durationLabel: String? { poster.duration }
    var videoReady: Bool { movie?.isReadyForDisplay == true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        for child in [poster, play, status, external, outside, audioBar] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        play.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "播放")?
            .withSymbolConfiguration(.init(pointSize: 42, weight: .regular))
        play.isBordered = false
        play.contentTintColor = .white
        play.wantsLayer = true
        play.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        play.layer?.cornerRadius = 26
        play.target = self
        play.action = #selector(playPause)
        status.alignment = .center
        status.maximumNumberOfLines = 2
        for button in [external, outside, audioOutside] {
            button.target = self
            button.action = #selector(choose)
        }
        outside.title = ""
        outside.bezelStyle = .regularSquare
        outside.isBordered = false
        outside.imagePosition = .imageOnly
        outside.image = NSImage(systemSymbolName:"arrow.up.forward.app",accessibilityDescription:"外部播放")?
            .withSymbolConfiguration(.init(pointSize:15,weight:.medium))
        outside.contentTintColor = .white
        outside.wantsLayer = true
        outside.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
        outside.layer?.cornerRadius = 13
        outside.toolTip = "使用设置中的外部播放器打开视频"
        audioOutside.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: "外部播放器打开")
        audioOutside.toolTip = "外部播放器打开：使用指定播放器或系统关联打开当前音频"
        for control in [toggle, mute, speed, progress, volume] { control.target = self }
        toggle.action = #selector(playPause)
        mute.action = #selector(changeMute)
        volume.action = #selector(changeVolume)
        speed.action = #selector(changeSpeed)
        progress.action = #selector(seek)
        progress.isContinuous = false
        progress.setAccessibilityLabel("播放进度")
        volume.setAccessibilityLabel("音量")
        speed.addItems(withTitles: ["0.5×", "1×", "1.25×", "1.5×", "2×"])
        speed.selectItem(at: 1)
        speed.controlSize = .small
        for label in [elapsed, total] { label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular) }
        for button in [toggle, mute, audioOutside] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        let timeline = NSStackView(views: [elapsed, progress, total])
        let actions = NSStackView(views: [toggle, mute, volume, speed, audioOutside])
        audioBar.orientation = .vertical
        audioBar.addArrangedSubview(timeline)
        audioBar.addArrangedSubview(actions)
        NSLayoutConstraint.activate([
            poster.leadingAnchor.constraint(equalTo: leadingAnchor), poster.trailingAnchor.constraint(equalTo: trailingAnchor),
            poster.topAnchor.constraint(equalTo: topAnchor),
            play.centerXAnchor.constraint(equalTo: centerXAnchor), play.centerYAnchor.constraint(equalTo: centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 52), play.heightAnchor.constraint(equalToConstant: 52),
            status.centerXAnchor.constraint(equalTo: centerXAnchor), status.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -15),
            status.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -8),
            external.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 10),
            external.centerXAnchor.constraint(equalTo: centerXAnchor),
            outside.topAnchor.constraint(equalTo:topAnchor,constant:12),
            outside.trailingAnchor.constraint(equalTo:trailingAnchor,constant:-12),
            outside.widthAnchor.constraint(equalToConstant:26),
            outside.heightAnchor.constraint(equalToConstant:26),
            audioBar.leadingAnchor.constraint(equalTo: leadingAnchor), audioBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            audioBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            timeline.widthAnchor.constraint(equalTo: audioBar.widthAnchor), actions.widthAnchor.constraint(equalTo: audioBar.widthAnchor)
        ])
        posterBottom = poster.bottomAnchor.constraint(equalTo: bottomAnchor)
        posterBottom.isActive = true
    }

    private var posterBottom: NSLayoutConstraint!
    required init?(coder: NSCoder) { fatalError() }

    func attach(to parent: NSView) {
        translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(self)
        NSLayoutConstraint.activate([leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            trailingAnchor.constraint(equalTo: parent.trailingAnchor), topAnchor.constraint(equalTo: parent.topAnchor),
            bottomAnchor.constraint(equalTo: parent.bottomAnchor)])
    }

    func reset() {
        generation &+= 1
        cancelCover?()
        cancelCover = nil
        releasePlayer()
        info = nil
        file = nil
        isHidden = true
        wantsPlay = false
        poster.image = nil
        poster.icon = nil
        poster.duration = nil
        posterBottom.constant = 0
        play.isHidden = true
        audioBar.isHidden = true
        external.isHidden = true
        outside.isHidden = true
        failed = false
        status.stringValue = ""
    }

    func stopPlayback() {
        wantsPlay = false
        if let file, player != nil || opening != nil { show(file, autoplay: false) }
    }

    private var endObserver: NSObjectProtocol?

    private func releasePlayer() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        ended = false
        if let focus = window?.firstResponder as? NSView, focus === self || focus.isDescendant(of: self) {
            restoreFocus?()
        }
        opening?.cancel()
        opening = nil
        monitor?.cancel()
        monitor = nil
        fileWatch?.cancel()
        fileWatch = nil
        if let player {
            player.isMuted = true
            player.pause()
            stoppedRate = player.rate
            player.currentItem?.cancelPendingSeeks()
            player.replaceCurrentItem(with: nil)
        }
        movie?.controlsStyle = .none
        movie?.player = nil
        movie?.removeFromSuperview()
        movie = nil
        player = nil
    }

    func show(_ file: ScannedFile, autoplay: Bool) {
        reset()
        self.file = file
        isHidden = false
        status.stringValue = "正在读取媒体…"
        wantsPlay = autoplay
        let ticket = generation
        cancelCover = MediaLoader.shared.request(file, large: true) { [weak self] result in
            guard let self, generation == ticket else { return }
            info = result
            onInfo?(file, result)
            if let error = result.error { fail(error); return }
            status.stringValue = ""
            poster.image = result.cover
            if result.cover == nil { poster.icon = GridItem.icon(for: file) }
            if result.audio {
                audioBar.isHidden = false
                posterBottom.constant = -68
                elapsed.stringValue = "0:00"
                total.stringValue = result.badge
                progress.doubleValue = 0
                progress.isEnabled = false
                updateButtons()
            } else {
                poster.duration = result.badge
                play.isHidden = false
                outside.isHidden = !inspector
            }
            if wantsPlay { playPause() }
        }
    }

    private func fail(_ reason: String) {
        releasePlayer()
        failed = true
        status.stringValue = reason
        let audio = info?.audio ?? (file?.kind == .audio)
        external.title = audio ? "外部播放器打开" : "外部播放"
        external.toolTip = audio ? "使用指定播放器或系统关联打开当前音频" : "使用设置中的外部播放器打开视频"
        external.isHidden = false
        outside.isHidden = true
        play.isHidden = true
        audioBar.isHidden = true
        poster.image = nil
        poster.icon = nil
        poster.duration = nil
    }

    @objc private func choose() { if let file { openExternal?(file) } }

    @objc func playPause() {
        guard let file else { return }
        willPlay?()
        guard let info else { wantsPlay = true; return }
        if let player {
            if player.rate != 0 { player.pause() }
            else {
                let rate: Float = info.audio ? rates[speed.indexOfSelectedItem] : 1
                if ended {
                    ended = false
                    let ticket = generation
                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                        Task { @MainActor in
                            guard finished, let self, self.generation == ticket else { return }
                            self.player?.playImmediately(atRate: rate)
                        }
                    }
                } else { player.playImmediately(atRate: rate) }
            }
            updateButtons()
            return
        }
        guard opening == nil, info.error == nil, !failed else { return }
        play.isHidden = true
        outside.isHidden = true
        let ticket = generation
        let deadline = ContinuousClock.now + .seconds(15)
        opening = Task { [weak self] in
            let (descriptor,asset) = await Task.detached { () -> (Int32, AVURLAsset?) in
                guard (try? MediaInfo.checkLocal(file)) != nil else { return (-1,nil) }
                return (open(file.url.path, O_EVTONLY | O_NOFOLLOW),AVURLAsset(url:file.url))
            }.value
            guard let self, generation == ticket, !Task.isCancelled else {
                if descriptor >= 0 { DispatchQueue.global().async { close(descriptor) } }
                return
            }
            guard descriptor >= 0, let asset else { fail("文件不可用或尚未下载"); return }
            var testMix: AVMutableAudioMix?
            if Self.verification == "playback" {
                // This scenario explicitly exercises volume and unmute controls.
                // Keep those controls live and silence the source tracks instead.
                do {
                    let tracks = try await asset.loadTracks(withMediaType:.audio)
                    guard generation == ticket, !Task.isCancelled else { close(descriptor); return }
                    let mix = AVMutableAudioMix()
                    mix.inputParameters = tracks.map { track in
                        let input = AVMutableAudioMixInputParameters(track:track)
                        input.setVolume(0,at:.zero)
                        return input
                    }
                    testMix = mix
                } catch {
                    close(descriptor)
                    if generation == ticket && !Task.isCancelled { fail("无法准备静音播放验证。") }
                    return
                }
            }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.delete, .rename, .revoke], queue: .main)
            source.setCancelHandler { DispatchQueue.global().async { close(descriptor) } }
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation == ticket else { return }
                    self.fail("文件已移除或改名")
                }
            }
            fileWatch = source
            source.resume()
            let item = SoakTiming.measure("playerItem") { AVPlayerItem(asset:asset) }
            if let testMix { item.audioMix = testMix }
            let instance = SoakTiming.measure("player") { AVPlayer(playerItem:item) }
            player = instance
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.generation == ticket, self.player != nil else { return }
                    self.ended = true
                    self.updateButtons()
                }
            }
            if info.audio {
                instance.volume = volume.floatValue
                instance.isMuted = muted
            }
            if Self.verification != nil && testMix == nil { instance.isMuted = true }
            if Self.verification != nil && !instance.isMuted && item.audioMix == nil {
                fail("未建立静音测试环境。")
                return
            }
            instance.allowsExternalPlayback = false
            if !info.audio {
                let rect = inspector ? bounds.insetBy(dx:4,dy:4) : bounds
                let view = SoakTiming.measure("playerView") { AVPlayerView(frame:rect) }
                if inspector {
                    view.wantsLayer = true
                    view.layer?.masksToBounds = true
                    view.layer?.cornerRadius = 6
                }
                SoakTiming.measure("playerControls") {
                    view.autoresizingMask = [.width, .height]
                    view.controlsStyle = inspector ? .inline : .floating
                    view.showsFullScreenToggleButton = true
                    view.allowsPictureInPicturePlayback = false
                }
                SoakTiming.measure("playerAttach") { addSubview(view) }
                movie = view
                SoakTiming.measure("playerBind") { view.player = instance }
            }
            SoakTiming.measure("playerStart") {
                instance.playImmediately(atRate: info.audio ? rates[speed.indexOfSelectedItem] : 1)
            }
        }
        monitor = Task { [weak self] in
            var started = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, generation == ticket else { return }
                if let player, let item = player.currentItem {
                    if player.status == .failed || item.status == .failed || item.error != nil {
                        fail("无法播放此媒体，格式不受支持或文件已损坏")
                        return
                    }
                    if item.status == .readyToPlay && (info.audio || movie?.isReadyForDisplay == true) { started = true }
                    if info.audio {
                        let now = player.currentTime().seconds
                        elapsed.stringValue = Self.elapsedText(now)
                        let duration = item.duration.seconds
                        progress.isEnabled = duration.isFinite && duration > 0 && !item.seekableTimeRanges.isEmpty
                        let tip = progress.isEnabled ? "拖动跳转播放位置" : "此音频当前无法拖动定位"
                        if progress.toolTip != tip { progress.toolTip = tip }
                        if progress.isEnabled && now.isFinite && progress.cell?.isHighlighted != true {
                            progress.doubleValue = now / duration
                        }
                        updateButtons()
                    }
                }
                if !started && ContinuousClock.now >= deadline { fail("打开媒体超时"); return }
            }
        }
    }

    static func elapsedText(_ now: Double) -> String {
        MediaInfo.clock(now.isFinite ? max(0, now) : now)
    }

    private var muted = false
    private func updateButtons() {
        let playing = (player?.rate ?? 0) != 0
        toggle.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: playing ? "暂停" : "播放")
        mute.image = NSImage(systemSymbolName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", accessibilityDescription: muted ? "取消静音" : "静音")
    }

    @objc func changeMute() {
        muted.toggle()
        player?.isMuted = Self.verification != nil && Self.verification != "playback" || muted
        updateButtons()
    }
    @objc func changeVolume() { player?.volume = volume.floatValue }
    @objc func changeSpeed() {
        if let player, player.rate != 0 { player.rate = rates[speed.indexOfSelectedItem] }
    }
    @objc func seek() {
        guard progress.isEnabled, let player, let item = player.currentItem,
              !item.seekableTimeRanges.isEmpty, item.duration.seconds.isFinite else { return }
        ended = false
        player.seek(to: CMTimeMultiplyByFloat64(item.duration, multiplier: progress.doubleValue),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }
}
