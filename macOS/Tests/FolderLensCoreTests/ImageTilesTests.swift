import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FolderLensCore

/// 按块读取原图（原版 fullTile）：各种 EXIF 方向下拼起来的块与整张解码、摆正后的原图逐像素相同。
@Suite struct ImageTilesTests {
    @Test func invalidTileBoundsNeverOverflowBeforeTheyAreRejected() throws {
        let url = try Self.picture(1025,15)
        defer { try? FileManager.default.removeItem(at: url) }
        let tiles = try ImageTiles(url:url,width:1025,height:15)
        #expect(throws: ImageDecodeError.cannotDecode) { try tiles.row(.max,columns:0...0) }
        #expect(throws: ImageDecodeError.cannotDecode) { try tiles.row(.min,columns:0...0) }
        #expect(throws: ImageDecodeError.cannotDecode) { try tiles.row(0,columns:0...Int.max) }
        #expect(throws: ImageDecodeError.cannotDecode) { try tiles.row(0,columns:Int.min...0) }
        #expect(ImageTiles.keys(covering:CGRect(x:1024,y:2,width:1,height:1),width:1025,height:15,padding:.max).count == 2)
        #expect(try tiles.row(0,columns:1...1).tiles.values.first?.width == 1)
    }
    @Test func highBitFileNumbers() {
        var info = stat()
        info.st_ino = 42
        let low = ImageTiles.stamp(info)
        info.st_ino |= 1 << 63
        let high = ImageTiles.stamp(info)
        #expect(low != high)
        #expect(high == ImageTiles.stamp(info))
        info.st_ino = .max
        #expect(high != ImageTiles.stamp(info))
    }

    /// 大小不一的色块，每块颜色由位置决定，错位、翻转、转向都看得出来。
    static func picture(_ width: Int, _ height: Int, orientation: Int = 1, type: UTType = .jpeg, alpha: Bool = false) throws -> URL {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue))
        for y in stride(from: 0, to: height, by: 61) {
            for x in stride(from: 0, to: width, by: 47) {
                context.setFillColor(CGColor(srgbRed: CGFloat(x % 255) / 255, green: CGFloat(y % 233) / 233,
                                             blue: CGFloat((x / 47 + y / 61) % 7) / 7, alpha: alpha ? CGFloat((x + y) % 5 + 1) / 5 : 1))
                context.fill(CGRect(x: x, y: y, width: 47, height: 61))
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tiles-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "img")")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.9]
        if orientation != 1 { properties[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }

    /// 画进同一种 RGBA 缓冲区比较。
    static func pixels(_ width: Int, _ height: Int, draw: (CGContext) -> Void) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        try buffer.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            draw(context)
        }
        return buffer
    }

    /// 拼起全部块：single 为真时逐块读取，否则逐行读取。与整张解码摆正后的原图比较。
    static func assemble(_ tiles: ImageTiles, single: Bool) throws -> [UInt8] {
        let e = ImageTiles.edge
        var all: [TileKey: CGImage] = [:]
        for row in 0...(tiles.height - 1) / e {
            let columns = 0...(tiles.width - 1) / e
            if single {
                for column in columns { all.merge(try tiles.row(row, columns: column...column).tiles) { a, _ in a } }
            } else {
                all.merge(try tiles.row(row, columns: columns).tiles) { a, _ in a }
            }
        }
        return try pixels(tiles.width, tiles.height) { context in
            for (key, tile) in all {
                let r = ImageTiles.rect(of: key, width: tiles.width, height: tiles.height)
                #expect(tile.width == Int(r.width) && tile.height == Int(r.height))
                context.draw(tile, in: CGRect(x: r.minX, y: CGFloat(tiles.height) - r.maxY, width: r.width, height: r.height))
            }
        }
    }

    /// 无损格式逐像素相同。JPG 整张解码与区域解码在锐利的色彩边缘会差几级（解码器的色度插值不同），方向用无损格式查。
    @Test(arguments: 1...8) func tilesMatchTheOrientedOriginal(orientation: Int) throws {
        let url = try Self.picture(2500, 1300, orientation: orientation, type: .tiff)
        defer { try? FileManager.default.removeItem(at: url) }
        let reference = try ImageDecoding.original(url, cancel: CancellationFlag())
        let w = reference.sourcePixelWidth, h = reference.sourcePixelHeight
        #expect(orientation >= 5 ? (w, h) == (1300, 2500) : (w, h) == (2500, 1300))
        let tiles = try ImageTiles(url: url, width: w, height: h)
        let expected = try Self.pixels(w, h) { $0.draw(reference.cgImage, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        #expect(try Self.assemble(tiles, single: false) == expected)
        #expect(try Self.assemble(tiles, single: true) == expected)
    }

    /// 相机 JPG 常见的竖拍方向：与整张解码只在色块边缘差几级，错位或转错方向会整片不同。
    @Test(arguments: [1, 6, 8]) func jpegTilesMatchTheOrientedOriginal(orientation: Int) throws {
        let url = try Self.picture(2500, 1300, orientation: orientation)
        defer { try? FileManager.default.removeItem(at: url) }
        let reference = try ImageDecoding.original(url, cancel: CancellationFlag())
        let w = reference.sourcePixelWidth, h = reference.sourcePixelHeight
        #expect(orientation >= 5 ? (w, h) == (1300, 2500) : (w, h) == (2500, 1300))
        let tiles = try ImageTiles(url: url, width: w, height: h)
        let expected = try Self.pixels(w, h) { $0.draw(reference.cgImage, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        for single in [false, true] {
            let got = try Self.assemble(tiles, single: single)
            var total = 0, far = 0
            for i in 0..<got.count {
                let d = abs(Int(got[i]) - Int(expected[i]))
                total += d
                if d > 48 { far += 1 }
            }
            #expect(Double(total) / Double(got.count) < 2)
            #expect(far * 100 < got.count)
        }
    }

    /// 带透明通道的 PNG：透明度原样保留。
    @Test func keepsTransparency() throws {
        let url = try Self.picture(1500, 1100, type: .png, alpha: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let reference = try ImageDecoding.original(url, cancel: CancellationFlag())
        let tiles = try ImageTiles(url: url, width: 1500, height: 1100)
        let expected = try Self.pixels(1500, 1100) { $0.draw(reference.cgImage, in: CGRect(x: 0, y: 0, width: 1500, height: 1100)) }
        let assembled = try Self.assemble(tiles, single: true)
        #expect(try Self.assemble(tiles, single: false) == expected)
        #expect(assembled == expected)
        #expect(stride(from: 3, to: assembled.count, by: 4).contains { assembled[$0] < 255 })
    }

    @Test func refusesASizeThatDoesNotMatchTheShownImage() throws {
        let url = try Self.picture(1200, 900)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: ImageDecodeError.cannotDecode) { try ImageTiles(url: url, width: 1201, height: 900) }
        #expect(throws: ImageDecodeError.cannotDecode) { try ImageTiles(url: url, width: 900, height: 1200) }
        #expect(throws: ImageDecodeError.cannotOpen) {
            try ImageTiles(url: url.appendingPathExtension("missing"), width: 1200, height: 900)
        }
    }

    /// 打开后文件被改写：不交出可能新旧混合的像素。
    @Test func stopsWhenTheFileChanges() throws {
        let url = try Self.picture(1200, 900)
        defer { try? FileManager.default.removeItem(at: url) }
        let tiles = try ImageTiles(url: url, width: 1200, height: 900)
        _ = try tiles.row(0, columns: 0...1)
        let other = try Self.picture(1200, 900, alpha: true)
        defer { try? FileManager.default.removeItem(at: other) }
        try Data(contentsOf: other).write(to: url)
        #expect(throws: (any Error).self) { try tiles.row(0, columns: 0...1) }
    }

    /// 覆盖的块恰好是与矩形相交的块：矩形里的每个像素所在的块都在内，每个块都与矩形相交。
    @Test func keysCoverExactlyTheRectangle() {
        var seed = RegressionSeed()
        let e = ImageTiles.edge
        for _ in 0..<3000 {
            let width = 1 + seed.pick(6000), height = 1 + seed.pick(6000)
            let rect = CGRect(x: Double(seed.pick(7000)) - 500 + Double(seed.pick(100)) / 100,
                              y: Double(seed.pick(7000)) - 500 + Double(seed.pick(100)) / 100,
                              width: Double(seed.pick(5000)) + Double(seed.pick(100)) / 100,
                              height: Double(seed.pick(5000)) + Double(seed.pick(100)) / 100)
            let keys = ImageTiles.keys(covering: rect, width: width, height: height)
            let image = CGRect(x: 0, y: 0, width: width, height: height)
            for key in keys {
                let tile = ImageTiles.rect(of: key, width: width, height: height)
                #expect(tile.width > 0 && tile.height > 0 && tile.intersects(rect.intersection(image)))
            }
            let inside = rect.intersection(image)
            guard !inside.isNull, inside.width > 0, inside.height > 0 else { #expect(keys.isEmpty); continue }
            for point in [CGPoint(x: inside.minX, y: inside.minY), CGPoint(x: inside.maxX - 0.001, y: inside.maxY - 0.001),
                          CGPoint(x: inside.midX, y: inside.midY)] {
                #expect(keys.contains(TileKey(column: Int(point.x) / e, row: Int(point.y) / e)))
            }
        }
        #expect(ImageTiles.bytes(ImageTiles.keys(covering: CGRect(x: 0, y: 0, width: 2500, height: 1300), width: 2500, height: 1300),
                                 width: 2500, height: 1300) == 2500 * 1300 * 4)
    }

    /// 原版放大画面多读外面一圈（VisibleTiles 的 padding 1），到图片边上为止。
    @Test func paddingAddsOneRingInsideTheImage() {
        func range(_ keys: Set<TileKey>) -> [Int] {
            [keys.map(\.column).min() ?? -1, keys.map(\.column).max() ?? -1, keys.map(\.row).min() ?? -1, keys.map(\.row).max() ?? -1]
        }
        let middle = CGRect(x: 2100, y: 1100, width: 1500, height: 900)
        let visible = ImageTiles.keys(covering: middle, width: 9000, height: 6000)
        let padded = ImageTiles.keys(covering: middle, width: 9000, height: 6000, padding: 1)
        #expect(range(visible) == [2, 3, 1, 1])
        #expect(range(padded) == [1, 4, 0, 2] && padded.count == 12 && visible.isSubset(of: padded))
        // 左上角和右下角：外面一圈只扩到图片里有的块。
        #expect(range(ImageTiles.keys(covering: CGRect(x: 10, y: 10, width: 100, height: 100), width: 9000, height: 6000, padding: 1))
                == [0, 1, 0, 1])
        #expect(range(ImageTiles.keys(covering: CGRect(x: 8950, y: 5950, width: 500, height: 500), width: 9000, height: 6000, padding: 1))
                == [7, 8, 4, 5])
        // 看得到的部分已贴满整张图时，外面一圈为空。
        let whole = CGRect(x: -50, y: -50, width: 2200, height: 1200)
        #expect(ImageTiles.keys(covering: whole, width: 2048, height: 1024, padding: 1)
                == ImageTiles.keys(covering: whole, width: 2048, height: 1024))
        #expect(ImageTiles.keys(covering: CGRect(x: 9100, y: 0, width: 10, height: 10), width: 9000, height: 6000, padding: 1).isEmpty)
    }
}
