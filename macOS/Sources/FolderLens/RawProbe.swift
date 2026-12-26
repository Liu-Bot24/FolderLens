import AppKit
import FolderLensCore
import ImageIO

// 每次用新进程，避免上一张的峰值、缓存和延迟解码干扰下一次测量。
func measureRaw(_ args: [String]) throws {
    guard args.count == 5, let size = Int(args[4]) else { throw VerificationError("参数错误") }
    let url = URL(fileURLWithPath: args[2])
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          !CloudFile.placeholder(flags: info.st_flags, status: nil),
          try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus != .notDownloaded
    else { throw VerificationError("需要本地样本") }
    let start = CACurrentMediaTime()
    let image: CGImage
    if args[3].hasSuffix("Always") {
        image = try ImageDecoding.baseline(url: url, size: size).cgImage
    } else {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw VerificationError("无法打开样本") }
        var options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: args[3] == "ifAbsent" || size > 0]
        if size > 0 {
            options[kCGImageSourceThumbnailMaxPixelSize] = size
            options[kCGImageSourceCreateThumbnailWithTransform] = true
        }
        let result = args[3] == "full" ? CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
            : CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        guard let result else { throw VerificationError("解码失败") }
        image = result
    }
    // 强制消费全部像素，单独记录 API 返回时间和含绘制的总耗时。
    let api = CACurrentMediaTime()
    guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw VerificationError("位图分配失败") }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    ctx.flush()
    let end = CACurrentMediaTime()
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw VerificationError("无法读取峰值") }
    let values = ["width": Double(image.width), "height": Double(image.height),
                  "apiMs": (api-start)*1000, "drawnMs": (end-start)*1000,
                  "peakMiB": Double(usage.ru_maxrss)/1048576]
    FileHandle.standardOutput.write(try JSONEncoder().encode(values))
}

extension VerificationRunner {
    static func rawProbe(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let root = options.root, let executable = Bundle.main.executableURL,
              let scale = w.window?.backingScaleFactor else { throw VerificationError("缺少样本或窗口") }
        let samples = try await Task.detached {
            try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.lowercased() == "arw" }.sorted { $0.path < $1.path }
        }.value
        try r.check("四张 ARW", samples.count == 4)
        let grid = Int(GridViewController.thumbnailSide * scale), preview = w.preview.targetPixels
        r.metric("gridTarget", grid)
        r.metric("inspectorTarget", preview)
        for url in samples {
            var embedded: [String: Double] = [:]
            for (mode, size) in [("embeddedOnly",0), ("ifAbsent",0), ("full",0), ("gridAlways",grid),
                                 ("inspectorAlways",preview), ("gridIfAbsent",grid), ("inspectorIfAbsent",preview)] {
                let values = try await Task.detached {
                    let process = Process(), pipe = Pipe()
                    process.executableURL = executable
                    process.arguments = ["--measure-raw", url.path, mode, String(size)]
                    process.standardOutput = pipe
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else { throw VerificationError("样本失败 \(url.lastPathComponent) \(mode)") }
                    return try JSONDecoder().decode([String: Double].self, from: pipe.fileHandleForReading.readDataToEndOfFile())
                }.value
                let key = url.lastPathComponent + "." + mode
                for (field, value) in values { r.metric(key + "." + field, value) }
                if size > 0 {
                    let longest = max(values["width"] ?? 0, values["height"] ?? 0)
                    try r.check(key, longest > 0 && longest <= Double(size),
                                mode.hasSuffix("Always") ? "切片四，FromImageAlways + WithTransform" :
                                    "对照 FromImageIfAbsent + WithTransform")
                }
                if mode == "embeddedOnly" { embedded = values }
                if mode == "ifAbsent" {
                    try r.check(key, values["width"] == embedded["width"] && values["height"] == embedded["height"])
                }
                if mode == "full" {
                    let fullEdge = max(values["width"] ?? 0, values["height"] ?? 0)
                    let previewEdge = max(embedded["width"] ?? 0, embedded["height"] ?? 0)
                    try r.check(key, previewEdge > 0 && fullEdge >= previewEdge)
                    r.metric(key + ".longEdgeRatio", fullEdge/previewEdge)
                }
            }
        }
    }
}
