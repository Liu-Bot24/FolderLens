import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FolderLensCore

/// 相机 JPG 的 MPF 大缩略图：网格缩略图在它够用时用它，不够用或对不上时照常解码原图。
/// 合成的文件里原图是红色、大缩略图是绿色（左上角都有一块蓝色），看结果的颜色就知道用了哪一张。
@Suite struct LargeThumbnailTests {
    static let red = CGColor(srgbRed: 0.9, green: 0.1, blue: 0.1, alpha: 1)
    static let green = CGColor(srgbRed: 0.1, green: 0.8, blue: 0.1, alpha: 1)
    static let blue = CGColor(srgbRed: 0.1, green: 0.1, blue: 0.9, alpha: 1)

    static func jpeg(_ width: Int, _ height: Int, _ fill: CGColor, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
                     orientation: Int? = nil) throws -> [UInt8] {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // 存储方向的左上角（CGContext 原点在左下）。
        context.setFillColor(blue)
        context.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height - height / 2))
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, try #require(context.makeImage()), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(dest))
        return [UInt8](data as Data)
    }

    static func u16(_ v: Int, _ little: Bool) -> [UInt8] {
        little ? [UInt8(v & 255), UInt8(v >> 8 & 255)] : [UInt8(v >> 8 & 255), UInt8(v & 255)]
    }
    static func u32(_ v: Int, _ little: Bool) -> [UInt8] {
        little ? u16(v & 0xFFFF, true) + u16(v >> 16 & 0xFFFF, true) : u16(v >> 16 & 0xFFFF, false) + u16(v & 0xFFFF, false)
    }

    /// MPF 的 APP2 段：entries 是（属性, 长度, 相对偏移）。
    static func mpf(_ entries: [(attribute: Int, length: Int, offset: Int)], little: Bool = false) -> [UInt8] {
        var tiff: [UInt8] = little ? [0x49, 0x49] + u16(42, true) : [0x4D, 0x4D] + u16(42, false)
        tiff += u32(8, little)
        let values = 8 + 2 + 3 * 12 + 4
        tiff += u16(3, little)
        tiff += u16(0xB000, little) + u16(7, little) + u32(4, little) + [0x30, 0x31, 0x30, 0x30]
        tiff += u16(0xB001, little) + u16(4, little) + u32(1, little) + u32(entries.count, little)
        tiff += u16(0xB002, little) + u16(7, little) + u32(16 * entries.count, little) + u32(values, little)
        tiff += u32(0, little)
        for entry in entries {
            tiff += u32(entry.attribute, little) + u32(entry.length, little) + u32(entry.offset, little) + [0, 0, 0, 0]
        }
        let payload: [UInt8] = [0x4D, 0x50, 0x46, 0] + tiff
        return [0xFF, 0xE2] + u16(payload.count + 2, false) + payload
    }

    /// 原图开头的 APPn 段之后插入 MPF 段，原图之后是 pad 字节的填充（让文件超过 1 MiB），再接大缩略图；cut 从文件末尾截掉。
    static func cameraFile(primary: [UInt8], preview: [UInt8]?, kind: Int = 0x01_0002, pad: Bool = true,
                           cut: Int = 0) throws -> URL {
        var insert = 2
        while insert + 4 <= primary.count, primary[insert] == 0xFF, (0xE0...0xEF).contains(primary[insert + 1]) {
            insert += 2 + (Int(primary[insert + 2]) << 8 | Int(primary[insert + 3]))
        }
        let blank: (attribute: Int, length: Int, offset: Int) = (0, 0, 0)
        let total = primary.count + mpf(Array(repeating: blank, count: preview == nil ? 1 : 2)).count
        let padding = pad ? 1 << 20 : 0
        let base = insert + 8
        var entries: [(attribute: Int, length: Int, offset: Int)] = [(attribute: 0x2003_0000, length: total, offset: 0)]
        if let preview { entries.append((attribute: kind, length: preview.count, offset: total + padding - base)) }
        var file = Array(primary[..<insert]) + mpf(entries) + primary[insert...]
        file += [UInt8](repeating: 0, count: padding)
        if let preview { file += preview }
        if cut > 0 { file.removeLast(cut) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensMPF-\(UUID().uuidString).jpg")
        try Data(file).write(to: url)
        return url
    }

    enum Shade { case red, green, blue, other }
    /// 结果图在显示方向上的四个象限中心的颜色：左上、右上、左下、右下。
    static func quadrants(_ image: CGImage) throws -> [Shade] {
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let context = try #require(CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)].map { x, y in
            let i = (Int(y * Double(h)) * w + Int(x * Double(w))) * 4
            let (r, g, b) = (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
            if r > 150 && g < 100 && b < 100 { return .red }
            if g > 150 && r < 100 && b < 100 { return .green }
            if b > 150 && r < 100 && g < 100 { return .blue }
            return .other
        }
    }

    @Test func usesTheLargeThumbnailWhenItIsBigEnough() throws {
        let url = try Self.cameraFile(primary: Self.jpeg(1200, 800, Self.red), preview: Self.jpeg(600, 400, Self.green))
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try ImageDecoding.thumbnail(url: url, maxPixelSize: 100)
        #expect(try Self.quadrants(image.cgImage) == [.blue, .green, .green, .green])
        #expect(image.width == 100 && image.sourcePixelWidth == 1200 && image.sourcePixelHeight == 800)
        // 预览栏要原图的画质和几何，不用大缩略图。
        #expect(try Self.quadrants(ImageDecoding.decode(url: url, maxPixelSize: 100).cgImage) == [.blue, .red, .red, .red])
    }

    @Test func decodesThePrimaryWhenTheLargeThumbnailDoesNotFit() throws {
        let primary = try Self.jpeg(1200, 800, Self.red)
        let cases: [(preview: [UInt8]?, kind: Int, edge: Int, pad: Bool, cut: Int)] = [
            (try Self.jpeg(600, 400, Self.green), 0x01_0002, 301, true, 0),        // 不到所需尺寸的两倍
            (try Self.jpeg(600, 600, Self.green), 0x01_0002, 100, true, 0),        // 长宽比不同
            (try Self.jpeg(600, 400, Self.green), 0x00_0000, 100, true, 0),        // 未定义类型（如 HDR 增益图）
            (try Self.jpeg(600, 400, Self.green), 0x02_0002, 100, true, 0),        // 立体视差图
            (try Self.jpeg(600, 400, Self.green), 0x0101_0002, 100, true, 0),      // 不是 JPEG 格式
            (try Self.jpeg(600, 400, Self.green, space: CGColorSpace(name: CGColorSpace.displayP3)!), 0x01_0002, 100, true, 0),
            (try Self.jpeg(600, 400, Self.green), 0x01_0002, 100, false, 0),       // 1 MiB 以下不找
            (try Self.jpeg(600, 400, Self.green), 0x01_0002, 100, true, 200),      // 大缩略图被截断
            (nil, 0x01_0002, 100, true, 0),
        ]
        for (n, item) in cases.enumerated() {
            let url = try Self.cameraFile(primary: primary, preview: item.preview, kind: item.kind, pad: item.pad, cut: item.cut)
            defer { try? FileManager.default.removeItem(at: url) }
            let image = try ImageDecoding.thumbnail(url: url, maxPixelSize: item.edge)
            #expect(try Self.quadrants(image.cgImage) == [.blue, .red, .red, .red], "第 \(n) 种")
        }
    }

    @Test func turnsTheLargeThumbnailLikeThePrimary() throws {
        for orientation in 1...8 {
            let url = try Self.cameraFile(primary: Self.jpeg(1200, 800, Self.red, orientation: orientation),
                                          preview: Self.jpeg(600, 400, Self.green))
            defer { try? FileManager.default.removeItem(at: url) }
            let full = try ImageDecoding.decode(url: url, maxPixelSize: 120)
            let fast = try ImageDecoding.thumbnail(url: url, maxPixelSize: 120)
            let expected = try Self.quadrants(full.cgImage).map { $0 == .red ? Shade.green : $0 }
            #expect(expected.filter { $0 == .blue }.count == 1, "方向 \(orientation)")
            #expect(try Self.quadrants(fast.cgImage) == expected, "方向 \(orientation)")
            #expect(fast.width == full.width && fast.height == full.height, "方向 \(orientation)")
            #expect(fast.sourcePixelWidth == full.sourcePixelWidth && fast.sourcePixelHeight == full.sourcePixelHeight)
        }
    }

    /// 任意字节、以及在合法文件头上随机改动，解析都不越界，只返回登记为大缩略图的项。
    @Test func indexParsingStaysInBounds() throws {
        var rng = RegressionSeed(state: 0x1218_0000_0000_2001)
        let valid: [UInt8] = [0xFF, 0xD8] + Self.mpf([(attribute: 0x2003_0000, length: 5000, offset: 0),
                                                      (attribute: 0x01_0002, length: 900, offset: 4000)])
            + [0xFF, 0xDB, 0, 4, 0, 0, 0xFF, 0xDA]
        #expect(ImageDecoding.largeThumbnails(in: valid).map(\.length) == [900])
        for _ in 0..<3000 {
            var bytes = valid
            for _ in 0..<(1 + rng.pick(6)) {
                switch rng.pick(3) {
                case 0: bytes[rng.pick(bytes.count)] = UInt8(rng.pick(256))
                case 1: bytes.removeLast(rng.pick(min(40, bytes.count - 1)))
                default: bytes.insert(UInt8(rng.pick(256)), at: rng.pick(bytes.count))
                }
            }
            for entry in ImageDecoding.largeThumbnails(in: bytes) {
                #expect(entry.offset > 0 && (4...16 << 20).contains(entry.length))
            }
            let noise = (0..<rng.pick(300)).map { _ in UInt8(rng.pick(256)) }
            _ = ImageDecoding.largeThumbnails(in: [0xFF, 0xD8] + noise)
        }
    }

    /// 随机的字节序、APPn 段和 MPF 项：返回的正好是 JPEG 格式的 VGA 级、全高清级大缩略图，按长度从大到小。
    @Test func indexParsingFindsEveryLargeThumbnail() {
        var rng = RegressionSeed(state: 0x1218_0000_0000_2002)
        let kinds = [0x03_0000, 0x01_0001, 0x01_0002, 0x02_0001, 0x02_0002, 0x02_0003, 0x00_0000]
        for _ in 0..<3000 {
            let little = rng.pick(2) == 0
            var entries: [(attribute: Int, length: Int, offset: Int)] = []
            for _ in 0..<(1 + rng.pick(5)) {
                let attribute = (rng.pick(4) == 0 ? rng.pick(8) << 24 : rng.pick(2) << 30) | kinds[rng.pick(kinds.count)]
                entries.append((attribute: attribute, length: rng.pick(4) == 0 ? rng.pick(8) : 4 + rng.pick(1 << 20),
                                offset: rng.pick(5) == 0 ? 0 : 1 + rng.pick(1 << 24)))
            }
            var head: [UInt8] = [0xFF, 0xD8]
            for _ in 0..<rng.pick(4) {
                let size = rng.pick(200)
                head += [0xFF, UInt8(0xE0 + rng.pick(2) * 0xF)] + Self.u16(size + 2, false) + (0..<size).map { _ in UInt8(rng.pick(256)) }
            }
            let base = head.count + 8
            head += Self.mpf(entries, little: little) + [0xFF, 0xDA, 0, 2]
            let expected = entries.filter { e in
                let kind = e.attribute & 0xFF_FFFF
                return (kind == 0x01_0001 || kind == 0x01_0002) && e.attribute >> 24 & 7 == 0 && e.offset > 0 && (4...16 << 20).contains(e.length)
            }.map { (base + $0.offset, $0.length) }
            let found = ImageDecoding.largeThumbnails(in: head)
            #expect(found.map(\.length) == found.map(\.length).sorted(by: >))
            #expect(found.map { "\($0.offset):\($0.length)" }.sorted() == expected.map { "\($0.0):\($0.1)" }.sorted())
        }
    }
}
