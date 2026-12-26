import CoreGraphics
import Foundation
import ImageIO
import CoreImage

/// A decoded image that can cross concurrency domains. CGImage is immutable.
public struct DecodedImage: @unchecked Sendable {
    public let cgImage: CGImage
    /// Pixel size of the source image after applying its EXIF orientation.
    public let sourcePixelWidth: Int
    public let sourcePixelHeight: Int

    package init(cgImage:CGImage,sourcePixelWidth:Int,sourcePixelHeight:Int,origin:Origin = .standard,frameCount:Int = 1) {
        self.cgImage = cgImage
        self.sourcePixelWidth = sourcePixelWidth
        self.sourcePixelHeight = sourcePixelHeight
        self.origin = origin
        self.frameCount = frameCount
    }
    package enum Origin: Sendable { case standard, camera, full, sampledRAW }
    package var origin: Origin = .standard
    package var frameCount = 1
    package var badge: String {
        let label: String
        switch origin {
        case .standard: return ""
        case .camera: label = "相机预览"
        case .full: label = "RAW 完整解码"
        case .sampledRAW: label = "RAW 降采样"
        }
        return "\(label)（\(width)×\(height)）"
    }

    public var width: Int { cgImage.width }
    public var height: Int { cgImage.height }
}

public enum ImageDecodeError: Error, Equatable {
    case notDownloaded
    case cannotOpen
    case cannotDecode
    /// 原版：多页 TIFF 按普通文件浏览、显示信息并外部打开，不作为图片逐页查看。
    case multipage
}

/// Downsampled decoding through ImageIO. The result is fully decoded off the calling
/// thread's later draw path, oriented upright, and no larger than `maxPixelSize`.
public enum ImageDecoding {
    /// 可能含动画的格式；是否真的是动图还要看帧数。
    package static func animatable(_ url: URL) -> Bool {
        ["gif","png","apng","webp"].contains(url.pathExtension.lowercased())
    }

    /// 原版只把多页 TIFF 归为普通文件；图标的多种尺寸、HEIF 和动图不算多页。
    package static func multipage(_ source: CGImageSource) -> Bool {
        CGImageSourceGetCount(source) > 1 && (CGImageSourceGetType(source) as String?) == "public.tiff"
    }

    /// 扫描时确认 TIFF 的类型：多页为普通文件，否则为图片。不读取云端未下载的文件，打不开时不作结论。
    package static func contentKind(_ file: ScannedFile) -> FileKind? {
        withoutMaterializing {
            var info = stat()
            guard lstat(file.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  !CloudFile.check(file.url, flags: info.st_flags),
                  let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            return multipage(source) ? .other : .image
        }
    }

    /// 在本线程上读文件时不让系统自动下载云端未下载的文件：读到这类文件直接失败。
    static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        let changed = previous >= 0 && setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        defer { if changed { _ = setiopolicy_np(type, scope, previous) } }
        return try body()
    }

    public static func decode(url: URL, maxPixelSize: Int) throws -> DecodedImage {
        try decode(url: url, mode: .thumbnail) { _, _ in maxPixelSize }
    }

    /// 网格和胶片条的缩略图。相机 JPG 带的大缩略图（见 largeThumbnail）够用时直接用它，不解码整张原图。
    public static func thumbnail(url: URL, maxPixelSize: Int) throws -> DecodedImage {
        try decode(url: url, mode: .thumbnail, embedded: true) { _, _ in maxPixelSize }
    }

    /// 网格缩略图，同时从同一个图片源读出内容信息；相机预览（RAW）没有，原版也不记（rawEmbedded）。
    package static func thumbnailAndInfo(url: URL, maxPixelSize: Int) throws -> (DecodedImage, Attributes?) {
        let sink = InfoSink()
        let image = try decode(url: url, mode: .thumbnail, embedded: true, info: sink) { _, _ in maxPixelSize }
        return (image, sink.value)
    }

    /// 解码时顺带读到的内容信息，只在调用线程内使用。
    private final class InfoSink { var value: Attributes? }

    package static func baseline(url: URL, size: Int) throws -> DecodedImage {
        try decode(url: url, mode: .baseline) { _, _ in size }
    }

    private static let rawLock = NSLock()
    package static func original(_ url: URL, cancel: CancellationFlag) throws -> DecodedImage {
        try rawLock.withLock {
            if cancel.abandoned { throw CancellationError() }
            return try decode(url: url, mode: .original, cancel:cancel) { w,h in
                guard w > 0, h > 0, max(w,h) <= 32768, w*h <= 48_000_000 else {
                    throw LibraryError("超出完整解码上限")
                }
                return max(w,h)
            }
        }
    }

    /// 查看器用原图方向和实际窗口计算采样尺寸。限制单张展开面积，避免畸形大图耗尽内存。
    public static func viewer(url: URL, viewport: CGSize, zoom: CGFloat?) throws -> DecodedImage {
        try decode(url: url, mode: .viewer) { width, height in
            guard width > 0, height > 0 else { throw ImageDecodeError.cannotDecode }
            return viewerTarget(width: width, height: height, viewport: viewport, zoom: zoom)
        }
    }

    package static func viewerTarget(width: Int, height: Int, viewport: CGSize, zoom: CGFloat?) -> Int {
        let w = CGFloat(width), h = CGFloat(height)
        let requested = zoom ?? min(viewport.width / w, viewport.height / h)
        let budget: CGFloat = zoom == nil ? 16_000_000 : 48_000_000
        let edge = max(w,h)
        return max(1, Int(min(ceil(requested * edge), edge, floor(sqrt(budget / (w*h)) * edge), 32768)))
    }

    enum Mode { case thumbnail, viewer, baseline, original }
    private static func decode(url: URL, mode: Mode, cancel: CancellationFlag? = nil, embedded: Bool = false,
                               info sink: InfoSink? = nil, target: (Int, Int) throws -> Int) throws -> DecodedImage {
        try withoutMaterializing {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ImageDecodeError.cannotOpen
            }
            guard !CloudFile.check(url, flags: info.st_flags) else { throw ImageDecodeError.notDownloaded }
            let raw = FileKind.of(fileName: url.lastPathComponent) == .raw
            let preview = raw && (mode == .viewer || mode == .thumbnail)
            let limit = mode == .thumbnail ? max(1,try target(1,1)) : 4096
            if preview, url.pathExtension.lowercased() == "arw",
               let camera = try? sonyPreview(url, edge: limit) { return camera }
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
                throw ImageDecodeError.cannotOpen
            }
            // 1 MiB 以下的 JPG 整张解码也只要几毫秒，不另读文件头找大缩略图。
            let image = try render(source, mode:mode, raw:raw, limit:limit, url:url, cancel:cancel,
                                   embedded: embedded && info.st_size >= 1 << 20, target:target)
            if let sink, !raw, image.origin == .standard { sink.value = Attributes.image(source, url: url) }
            return image
        }
    }

    // 主图尺寸可能无法读取。只在没有可用内嵌图或明确要求渲染时查询。
    static func render(_ source:CGImageSource, mode:Mode, raw:Bool, limit:Int, url:URL,
                               cancel:CancellationFlag?, dimensions:(CGImageSource) -> (Int,Int) = orientedPixelSize,
                               embedded:Bool = false, target:(Int,Int) throws -> Int) throws -> DecodedImage {
        if !raw && multipage(source) { throw ImageDecodeError.multipage }
        if raw && (mode == .viewer || mode == .thumbnail) {
            // 不指定自动生成，避免把缺少内嵌图时的 RAW 渲染标为相机预览。
            let embedded: [CFString: Any] = [kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: limit]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, embedded as CFDictionary) {
                return DecodedImage(cgImage: image, sourcePixelWidth: image.width,
                                    sourcePixelHeight: image.height, origin: .camera)
            }
        }
        let (sourceWidth, sourceHeight) = dimensions(source)
        let maxPixelSize = try target(sourceWidth, sourceHeight)
        if embedded, mode == .thumbnail, !raw,
           let image = largeThumbnail(url, source: source, edge: maxPixelSize, width: sourceWidth, height: sourceHeight) {
            return image
        }
        if mode == .original {
            let fullOptions = [kCGImageSourceShouldCache:true,kCGImageSourceShouldCacheImmediately:true] as CFDictionary
            let properties = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
            let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
            guard let decoded = CGImageSourceCreateImageAtIndex(source,0,fullOptions),
                  (orientation >= 5 ? decoded.height : decoded.width) == sourceWidth,
                  (orientation >= 5 ? decoded.width : decoded.height) == sourceHeight else {
                throw LibraryError("未能获得完整尺寸")
            }
            // 方向校正和延迟解码一次绘制完成，避免竖幅 RAW 同时持有两张完整位图。
            if cancel?.abandoned == true { throw CancellationError() }
            guard let ready = upright(decoded,orientation,forceBitmap:true) else { throw ImageDecodeError.cannotDecode }
            return DecodedImage(cgImage:ready,sourcePixelWidth:sourceWidth,sourcePixelHeight:sourceHeight,origin:.full)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImageDecodeError.cannotDecode
        }
        let full = image.width == sourceWidth && image.height == sourceHeight
        let animated = animatable(url)
        return DecodedImage(cgImage: image, sourcePixelWidth: raw ? image.width : sourceWidth,
            sourcePixelHeight: raw ? image.height : sourceHeight, origin: raw ? (full ? .full : .sampledRAW) : .standard,
            frameCount: animated ? CGImageSourceGetCount(source) : 1)
    }

    static func upright(_ image:CGImage,_ orientation:Int,forceBitmap:Bool = false) -> CGImage? {
        guard (1...8).contains(orientation) else { return nil }
        if orientation == 1 && !forceBitmap { return image }
        // 仅借用 EXIF 方向矩阵。按原色域直接写入位图，不让共享 CIContext
        // 长期保留每个相机预览的 IOSurface。
        let transform = CIImage(cgImage:image).orientationTransform(forExifOrientation:Int32(orientation))
        let rgb = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        guard let bitmap = CGContext(data:nil,width:orientation >= 5 ? image.height : image.width,
            height:orientation >= 5 ? image.width : image.height,bitsPerComponent:8,bytesPerRow:0,
            space:rgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.concatenate(transform)
        bitmap.interpolationQuality = .none
        bitmap.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        return bitmap.makeImage()
    }

    // Sony 小端 TIFF 的首个 IFD 指向相机预览。只读取目录与有界 JPEG，其他布局交给 ImageIO。
    private static func sonyPreview(_ url: URL, edge: Int) throws -> DecodedImage? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let header = try file.read(upToCount: 65536), header.count >= 8,
              header.prefix(4).elementsEqual([73,73,42,0]) else { return nil }
        func word(_ i: Int) -> Int { Int(header[i]) | Int(header[i+1]) << 8 }
        func long(_ i: Int) -> Int { word(i) | word(i+2) << 16 }
        let base = long(4)
        guard base >= 8, base+2 <= header.count else { return nil }
        let n = word(base)
        guard base+2+12*n <= header.count else { return nil }
        var start = 0, length = 0, orientation = 1
        for i in 0..<n {
            let p = base+2+12*i
            guard long(p+4) == 1 else { continue }
            switch word(p) {
            case 274: orientation = word(p+8)
            case 513: start = long(p+8)
            case 514: length = long(p+8)
            default: break
            }
        }
        guard start > 0, (4...16_777_216).contains(length), (1...8).contains(orientation) else { return nil }
        try file.seek(toOffset: UInt64(start))
        guard let data = try file.read(upToCount: length), data.count == length,
              data.starts(with: [255,216]), let jpeg = CGImageSourceCreateWithData(data as CFData,nil) else { return nil }
        let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceShouldCacheImmediately:true, kCGImageSourceThumbnailMaxPixelSize:edge]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(jpeg,0,options as CFDictionary),
              CGImageSourceGetStatusAtIndex(jpeg,0) == .statusComplete,
              let image = upright(decoded,orientation) else { return nil }
        return DecodedImage(cgImage:image,sourcePixelWidth:image.width,sourcePixelHeight:image.height,origin:.camera)
    }

    /// 相机 JPG 的大缩略图（MPF 的 Large Thumbnail；Sony 是 1616×1080，放在文件末尾）。只读文件头和这一张图，
    /// 比解码整张原图快约 25 倍、读的数据少约 40 倍。它至少要有所需尺寸的两倍大、长宽比和原图相差不到 1%、
    /// 色彩空间和原图相同；方向按原图的 EXIF 方向转正。不符合时返回 nil，照常解码原图。
    static func largeThumbnail(_ url: URL, source: CGImageSource, edge: Int, width: Int, height: Int) -> DecodedImage? {
        guard edge > 0, width > 0, height > 0, CGImageSourceGetType(source) as String? == "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let space = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)?.colorSpace
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        // 方形照片转过方向时，长宽比分不出预览图是否已经转正。
        guard (1...8).contains(orientation), orientation == 1 || abs(width - height) * 100 > max(width, height),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 256 << 10) else { return nil }
        for (offset, length) in largeThumbnails(in: [UInt8](head)).prefix(2) {
            guard (try? file.seek(toOffset: UInt64(offset))) != nil,
                  let data = try? file.read(upToCount: length), data.count == length, data.starts(with: [255, 216]),
                  let jpeg = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let info = CGImageSourceCopyPropertiesAtIndex(jpeg, 0, nil) as? [CFString: Any],
                  let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
                  (info[kCGImagePropertyOrientation] as? Int).map({ $0 == orientation }) ?? true else { continue }
            let (ow, oh) = orientation >= 5 ? (h, w) : (w, h)
            guard max(ow, oh) >= 2 * edge, abs(ow * height - oh * width) * 100 <= max(ow * height, oh * width) else { continue }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: edge]
            guard let decoded = CGImageSourceCreateThumbnailAtIndex(jpeg, 0, options as CFDictionary),
                  CGImageSourceGetStatusAtIndex(jpeg, 0) == .statusComplete, same(decoded.colorSpace, space),
                  let image = upright(decoded, orientation) else { continue }
            return DecodedImage(cgImage: image, sourcePixelWidth: width, sourcePixelHeight: height)
        }
        return nil
    }

    private static func same(_ a: CGColorSpace?, _ b: CGColorSpace) -> Bool {
        guard let a else { return false }
        if let x = a.name, let y = b.name { return x == y }
        if let x = a.copyICCData(), let y = b.copyICCData() { return x == y }
        return false
    }

    /// JPEG 文件头里 MPF（CIPA DC-007）索引登记的大缩略图：类型 0x010001（VGA 级）或 0x010002（全高清级）、
    /// JPEG 格式。返回在文件中的偏移和长度，长的在前。head 是文件开头的字节；索引不在其中或格式不对时返回空。
    package static func largeThumbnails(in head: [UInt8]) -> [(offset: Int, length: Int)] {
        guard head.count >= 4, head[0] == 0xFF, head[1] == 0xD8 else { return [] }
        var i = 2
        while i + 4 <= head.count {
            guard head[i] == 0xFF else { return [] }
            let marker = head[i + 1]
            if marker == 0xFF { i += 1; continue }
            if marker == 0xD8 || marker == 0xD9 || marker == 0xDA { return [] }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
            let length = Int(head[i + 2]) << 8 | Int(head[i + 3])
            guard length >= 2 else { return [] }
            let end = i + 2 + length
            if marker == 0xE2, length >= 14, end <= head.count,
               head[i + 4] == 0x4D, head[i + 5] == 0x50, head[i + 6] == 0x46, head[i + 7] == 0 {
                return mpfEntries(head, base: i + 8, end: end)
            }
            i = end
        }
        return []
    }

    /// base 是 MPF 字节序标记的位置，索引里的偏移都从它算起；只读 [base, end) 内的字节。
    private static func mpfEntries(_ b: [UInt8], base: Int, end: Int) -> [(offset: Int, length: Int)] {
        let little: Bool
        switch (b[base], b[base + 1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return []
        }
        func u16(_ o: Int) -> Int? {
            guard o >= base, o + 2 <= end else { return nil }
            return little ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1])
        }
        func u32(_ o: Int) -> Int? {
            guard let low = u16(little ? o : o + 2), let high = u16(little ? o + 2 : o) else { return nil }
            return low | high << 16
        }
        guard u16(base + 2) == 42, let ifd = u32(base + 4), let count = u16(base + ifd) else { return [] }
        var found: [(offset: Int, length: Int)] = []
        for k in 0..<min(count, 32) {
            let entry = base + ifd + 2 + 12 * k
            guard let tag = u16(entry) else { break }
            guard tag == 0xB002, u16(entry + 2) == 7, let bytes = u32(entry + 4), let values = u32(entry + 8) else { continue }
            for j in 0..<min(bytes / 16, 16) {
                let p = base + values + 16 * j
                guard let attribute = u32(p), let length = u32(p + 4), let offset = u32(p + 8) else { break }
                let kind = attribute & 0xFF_FFFF, format = attribute >> 24 & 0x7
                if kind == 0x01_0001 || kind == 0x01_0002, format == 0, offset > 0, (4...16 << 20).contains(length) {
                    found.append((base + offset, length))
                }
            }
        }
        return found.sorted { $0.length > $1.length }
    }

    package static func orientedPixelSize(_ source: CGImageSource) -> (Int, Int) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32) ?? 1
        // Orientations 5–8 swap width and height.
        return orientation >= 5 ? (height, width) : (width, height)
    }
}
