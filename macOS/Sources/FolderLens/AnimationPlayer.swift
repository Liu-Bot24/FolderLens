import AppKit
import FolderLensCore
import ImageIO

// 每次只请求下一帧。后台对象独占 ImageIO 源，切换时不保留帧数组。
private actor AnimationSource {
    let url: URL
    let edge: Int
    private var source: CGImageSource?

    init(_ url: URL, edge: Int) {
        self.url = url
        self.edge = edge
    }

    func frame(_ index: Int) throws -> (DecodedImage, Double) {
        try Task.checkCancellation()
        var info = stat()
        guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !CloudFile.check(url,flags:info.st_flags) else { throw ImageDecodeError.cannotOpen }
        if source == nil {
            source = CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary)
        }
        guard let source, index < CGImageSourceGetCount(source) else { throw ImageDecodeError.cannotDecode }
        let options: [CFString:Any] = [kCGImageSourceShouldCache:false, kCGImageSourceShouldCacheImmediately:true,
            kCGImageSourceThumbnailMaxPixelSize:edge, kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true]
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source,index,options as CFDictionary) else {
            throw ImageDecodeError.cannotDecode
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source,index,nil) as? [String:Any]
        let timing = ["{GIF}","{PNG}","{WebP}"].compactMap { props?[$0] as? [String:Any] }.first
        let delay = timing?["UnclampedDelayTime"] as? Double ?? timing?["DelayTime"] as? Double ?? 0.1
        let size = ImageDecoding.orientedPixelSize(source)
        return (DecodedImage(cgImage:frame,sourcePixelWidth:size.0,sourcePixelHeight:size.1,
            frameCount:CGImageSourceGetCount(source)), delay >= 0.011 && delay.isFinite ? min(delay,3600) : 0.1)
    }
}

@MainActor
final class AnimationPlayer: NSObject {
    let bar = NSStackView()
    let label = NSTextField(labelWithString:"")
    private let toggleButton = NSButton()
    private var source: AnimationSource?
    private var deliver: ((DecodedImage) -> Void)?
    private var task: Task<Void,Never>?
    private(set) var index = 0
    private(set) var count = 0
    var playing: Bool { task != nil }
    var enlarged = false {
        didSet {
            guard enlarged != oldValue else { return }
            if enlarged { pause() }
            else if !manual { play(from:index) }
            toggleButton.isEnabled = !enlarged
            replay.isEnabled = !enlarged
        }
    }
    private var manual = false
    private let replay = NSButton()

    override init() {
        super.init()
        label.font = .monospacedDigitSystemFont(ofSize:12,weight:.medium)
        for b in [toggleButton,replay] {
            b.refusesFirstResponder = true
            b.target = self
            b.bezelStyle = .rounded
            bar.addArrangedSubview(b)
        }
        toggleButton.action = #selector(toggle)
        replay.title = "重播"
        replay.action = #selector(restart)
        bar.addArrangedSubview(label)
        bar.isHidden = true
    }

    func start(_ url: URL, count: Int, edge: Int, deliver: @escaping (DecodedImage) -> Void) {
        stop()
        guard count > 1 else { return }
        self.count = count
        self.deliver = deliver
        label.stringValue = "1 / \(count)"
        source = AnimationSource(url,edge:edge)
        bar.isHidden = false
        play(from:0)
    }

    func stop() {
        pause()
        source = nil
        deliver = nil
        bar.isHidden = true
        index = 0
        count = 0
        manual = false
        enlarged = false
    }

    private func pause() {
        task?.cancel()
        task = nil
        toggleButton.title = "继续"
    }

    @objc func toggle() {
        manual = playing
        if playing { pause() } else { play(from:index) }
    }

    @objc func restart() {
        manual = false
        play(from:0)
    }

    private func play(from first: Int) {
        guard let source, !enlarged else { return }
        pause()
        toggleButton.title = "暂停"
        task = Task { [weak self] in
            var next = first
            var due = ContinuousClock.now
            do {
                while !Task.isCancelled {
                    let (image,delay) = try await source.frame(next)
                    try await Task.sleep(until:due,clock:.continuous)
                    guard let self, !Task.isCancelled, self.source === source else { return }
                    index = next
                    label.stringValue = "\(next+1) / \(count)"
                    deliver?(image)
                    next = (next+1) % count
                    due = .now + .seconds(delay)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.pause()
                self?.label.stringValue = "帧读取失败"
            }
        }
    }
}
