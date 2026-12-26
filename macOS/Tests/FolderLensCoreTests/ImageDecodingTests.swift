import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FolderLensCore

@Suite struct ImageDecodingTests {
    func writeImage(width: Int, height: Int, orientation: Int? = nil, type: UTType = .png) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensImage-\(UUID().uuidString).\(type.preferredFilenameExtension ?? "img")")
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0.6, blue: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [:]
        if let orientation { props[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, ctx.makeImage()!, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    @Test func downsamplesToTheRequestedLongEdge() throws {
        let url = try writeImage(width: 400, height: 200)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try ImageDecoding.decode(url: url, maxPixelSize: 100)
        #expect(image.width == 100)
        #expect(image.height == 50)
        #expect(image.sourcePixelWidth == 400)
        #expect(image.sourcePixelHeight == 200)
    }

    @Test func appliesExifOrientationThatSwapsAxes() throws {
        // Orientation 6: stored landscape, displayed portrait.
        let url = try writeImage(width: 400, height: 200, orientation: 6, type: .jpeg)
        defer { try? FileManager.default.removeItem(at: url) }
        let image = try ImageDecoding.decode(url: url, maxPixelSize: 100)
        #expect(image.width == 50)
        #expect(image.height == 100)
        #expect(image.sourcePixelWidth == 200)
        #expect(image.sourcePixelHeight == 400)
    }

    @Test func embeddedPreviewPrecedesUnsupportedMainImage() throws {
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let context = try #require(CGContext(data:nil,width:800,height:600,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue))
        let picture = try #require(context.makeImage())
        CGImageDestinationAddImage(dest,picture,[kCGImageDestinationEmbedThumbnail:true] as CFDictionary)
        try #require(CGImageDestinationFinalize(dest))
        let source = try #require(CGImageSourceCreateWithData(data,nil))
        var reads = 0
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("unsupported.nef",isDirectory:false)
        func attempt(_ raw:Bool) throws -> DecodedImage {
            try ImageDecoding.render(source,mode:.viewer,raw:raw,limit:4096,url:url,cancel:nil,
                dimensions:{ _ in reads += 1; return (0,0) }) { w,h in
                    guard w > 0, h > 0 else { throw ImageDecodeError.cannotDecode }
                    return max(w,h)
                }
        }
        let preview = try attempt(true)
        #expect(preview.origin == .camera && preview.width > 0)
        #expect(reads == 0)
        #expect(throws:ImageDecodeError.cannotDecode) { try attempt(false) }
        #expect(reads == 1)
    }

    @Test func nonImageFileFails() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FolderLensNotImage-\(UUID().uuidString).jpg")
        try Data("not an image".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: ImageDecodeError.self) { try ImageDecoding.decode(url: url, maxPixelSize: 100) }
    }
}
