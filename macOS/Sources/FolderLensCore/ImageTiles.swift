import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// 方向摆正后的图像按 1024 像素见方切成的块（原版 fullTile）：第 column 列、第 row 行。
public struct TileKey: Hashable, Sendable {
    public let column: Int
    public let row: Int
    public init(column: Int, row: Int) {
        self.column = column
        self.row = row
    }
}

/// 一次读出的若干块，交回主线程。
public struct TileBatch: @unchecked Sendable {
    public let tiles: [TileKey: CGImage]
}

/// 原版 StaticDecoder 的 fullTile：按块读取原图的原始像素，已按 EXIF 方向摆正。
/// ImageIO 的延迟图像在绘制裁剪区域时只解码这一部分：相机 JPG 第一次要扫描整个文件，之后每块十几毫秒，
/// 内存只有读出的这几块，不必把整张图展开。只在一个串行队列上使用。
public final class ImageTiles: @unchecked Sendable {
    public static let edge = 1024
    /// 方向摆正后的像素尺寸。
    public let width: Int
    public let height: Int
    private let url: URL
    private let image: CGImage
    private let orientation: Int
    // 文件号是无符号 64 位值，网络卷等可能使用最高位。保持 stat 的原生类型。
    package struct FileStamp: Equatable {
        let size: off_t
        let seconds: time_t
        let nanoseconds: Int
        let inode: ino_t
        let device: dev_t
        let flags: UInt32
    }
    private let stamp: FileStamp

    /// width、height 是画面上这张图的原图尺寸（方向摆正后）。文件的实际尺寸与之不符时不按块读取，免得块和画面对不上。
    public init(url: URL, width: Int, height: Int) throws {
        let opened = try ImageDecoding.withoutMaterializing { () throws -> (CGImage, Int, FileStamp) in
            let stamp = try Self.stamp(url)
            guard !CloudFile.check(url, flags: stamp.flags) else { throw ImageDecodeError.notDownloaded }
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { throw ImageDecodeError.cannotOpen }
            guard !ImageDecoding.multipage(source), let image = CGImageSourceCreateImageAtIndex(source, 0, options) else {
                throw ImageDecodeError.cannotDecode
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            return (image, (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1, stamp)
        }
        let (image, orientation, stamp) = opened
        guard (1...8).contains(orientation), width > 0, height > 0,
              (orientation >= 5 ? image.height : image.width) == width,
              (orientation >= 5 ? image.width : image.height) == height else { throw ImageDecodeError.cannotDecode }
        self.url = url
        self.width = width
        self.height = height
        self.image = image
        self.orientation = orientation
        self.stamp = stamp
    }

    /// 文件的大小、修改时间、文件号、所在卷和标志：读取前后不同就是文件变了（或被系统移出本机）。
    private static func stamp(_ url: URL) throws -> FileStamp {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ImageDecodeError.cannotOpen }
        return stamp(info)
    }

    package static func stamp(_ info: stat) -> FileStamp {
        FileStamp(size: info.st_size, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec,
                  inode: info.st_ino, device: info.st_dev, flags: info.st_flags)
    }

    /// 读出第 row 行中 columns 范围内的块。整段一次裁剪解码再切开：渐进式 JPG 每次裁剪都要解码大半个文件，按行一次读完比逐块快。
    public func row(_ row: Int, columns: ClosedRange<Int>) throws -> TileBatch {
        let e = Self.edge
        guard row >= 0, columns.lowerBound >= 0, row <= (height-1)/e,
              columns.upperBound <= (width-1)/e else { throw ImageDecodeError.cannotDecode }
        let x0 = columns.lowerBound * e, y0 = row * e
        let x1 = min(width, (columns.upperBound + 1) * e), y1 = min(height, y0 + e)
        let band = try ImageDecoding.withoutMaterializing { () throws -> CGImage in
            guard let crop = image.cropping(to: stored(CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0))),
                  let upright = ImageDecoding.upright(crop, orientation, forceBitmap: true) else { throw ImageDecodeError.cannotDecode }
            // 读的过程中文件被改写或移出本机时，ImageIO 不一定报错，解出的可能是新旧混合或空白的像素。
            guard try Self.stamp(url) == stamp else { throw LibraryError("文件已变化，请刷新目录。") }
            return upright
        }
        guard band.width == x1 - x0, band.height == y1 - y0 else { throw ImageDecodeError.cannotDecode }
        var tiles: [TileKey: CGImage] = [:]
        for column in columns {
            let rect = CGRect(x: column * e - x0, y: 0, width: min(e, width - column * e), height: y1 - y0)
            guard let tile = columns.count == 1 ? band : copy(band, rect) else { throw ImageDecodeError.cannotDecode }
            tiles[TileKey(column: column, row: row)] = tile
        }
        return TileBatch(tiles: tiles)
    }

    /// 方向摆正后的矩形在文件存储方向中的位置（左上角为原点）。
    private func stored(_ r: CGRect) -> CGRect {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        switch orientation {
        case 2: return CGRect(x: w - r.maxX, y: r.minY, width: r.width, height: r.height)
        case 3: return CGRect(x: w - r.maxX, y: h - r.maxY, width: r.width, height: r.height)
        case 4: return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
        case 5: return CGRect(x: r.minY, y: r.minX, width: r.height, height: r.width)
        case 6: return CGRect(x: r.minY, y: h - r.maxX, width: r.height, height: r.width)
        case 7: return CGRect(x: w - r.maxY, y: h - r.maxX, width: r.height, height: r.width)
        case 8: return CGRect(x: w - r.maxY, y: r.minX, width: r.height, height: r.width)
        default: return r
        }
    }

    /// 从整段里拷出一块，各块的内存可以分别释放。
    private func copy(_ band: CGImage, _ rect: CGRect) -> CGImage? {
        guard let piece = band.cropping(to: rect), let space = band.colorSpace,
              let context = CGContext(data: nil, width: piece.width, height: piece.height, bitsPerComponent: band.bitsPerComponent,
                                      bytesPerRow: 0, space: space, bitmapInfo: band.bitmapInfo.rawValue) else { return nil }
        context.interpolationQuality = .none
        context.draw(piece, in: CGRect(x: 0, y: 0, width: piece.width, height: piece.height))
        return context.makeImage()
    }

    /// rect（方向摆正后的原图像素）覆盖的块，再向外扩 padding 圈，不超出图片（原版 ImageViewport.VisibleTiles）。
    public static func keys(covering rect: CGRect, width: Int, height: Int, padding: Int = 0) -> Set<TileKey> {
        guard width > 0, height > 0, width <= Int(UInt32.max), height <= Int(UInt32.max) else { return [] }
        let bounds = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !bounds.isNull, bounds.width > 0, bounds.height > 0, padding >= 0 else { return [] }
        let lastColumn = (width - 1) / edge, lastRow = (height - 1) / edge
        let padding = min(padding,max(lastColumn,lastRow))
        let c0 = max(0, Int(bounds.minX.rounded(.down)) / edge - padding)
        let c1 = min(lastColumn, (Int(bounds.maxX.rounded(.up)) - 1) / edge + padding)
        let r0 = max(0, Int(bounds.minY.rounded(.down)) / edge - padding)
        let r1 = min(lastRow, (Int(bounds.maxY.rounded(.up)) - 1) / edge + padding)
        var keys = Set<TileKey>()
        for row in r0...r1 {
            for column in c0...c1 { keys.insert(TileKey(column: column, row: row)) }
        }
        return keys
    }

    /// 这些块展开后的字节数（每像素 4 字节）。
    public static func bytes(_ keys: some Collection<TileKey>, width: Int, height: Int) -> Int {
        keys.reduce(0) { total, key in
            total + max(0, min(edge, width - key.column * edge)) * max(0, min(edge, height - key.row * edge)) * 4
        }
    }

    /// 块在方向摆正后的原图里的位置。
    public static func rect(of key: TileKey, width: Int, height: Int) -> CGRect {
        CGRect(x: key.column * edge, y: key.row * edge,
               width: max(0, min(edge, width - key.column * edge)), height: max(0, min(edge, height - key.row * edge)))
    }
}
