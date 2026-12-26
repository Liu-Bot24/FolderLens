// Generates a synthetic fixture folder for development and verification.
// Usage: FolderLensFixtures <output-dir> [image-count]
// The output directory is deleted and recreated. Only synthetic content is written.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: FolderLensFixtures <output-dir> [image-count]\n".utf8))
    exit(2)
}
let root = URL(fileURLWithPath: arguments[1], isDirectory: true)
let mode = arguments.count >= 3 ? arguments[2] : "200"

let fm = FileManager.default
if mode == "navigation", fm.fileExists(atPath: root.path + "/Real/Locked") {
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path + "/Real/Locked")
}
if mode == "permission", fm.fileExists(atPath: root.path + "/Locked") {
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path + "/Locked")
}
try? fm.removeItem(at: root)
try fm.createDirectory(at: root, withIntermediateDirectories: true)

@MainActor func writeSolid(_ relative: String, red: CGFloat, green: CGFloat, blue: CGFloat, type: UTType, width: Int = 1200, height: Int = 800) throws {
    let url = root.appendingPathComponent(relative)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: red, green: green, blue: blue, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else { fatalError("cannot create \(url.path)") }
    CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
}

// Small deterministic tree with solid colours whose names say the colour, for pixel checks.
if mode == "reading" {
    func write(_ name: String, _ data: Data) throws {
        try data.write(to:root.appendingPathComponent(name,isDirectory:false))
    }
    let gb = String.Encoding(rawValue:CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
    let matrix: [(String,String.Encoding,[UInt8],Int,String)] = [
        ("utf8",.utf8,[],32767,"😀中"),("utf8-cn",.utf8,[],32766,"中😀"),
        ("bom",.utf8,[239,187,191],32767,"😀中"),
        ("le",.utf16LittleEndian,[255,254],16383,"😀中"),
        ("be",.utf16BigEndian,[254,255],16383,"😀中"),
        ("gb",gb,[],32765,"😀中"),("gb-cn",gb,[],32767,"中😀")]
    for (name,encoding,bom,n,marker) in matrix {
        let value = String(repeating:"a",count:n) + marker + "End\r\n第二行\nTail"
        guard let bytes = value.data(using:encoding) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        try write(name+".txt",Data(bom)+bytes)
    }
    try write("README",Data("无扩展名纯文本\n".utf8))
    try write("binary.txt",Data([1,0,2,0,255]))
    try write("large.txt",Data(repeating:65,count:65536))
    let handle = try FileHandle(forWritingTo:root.appendingPathComponent("large.txt"))
    try handle.seek(toOffset:2147483648-4)
    try handle.write(contentsOf:Data("Tail".utf8))
    try handle.close()
    try writeSolid("local.png",red:0.16,green:0.52,blue:0.85,type:.png,width:160,height:56)
    try fm.createSymbolicLink(atPath:root.path+"/alias.png",withDestinationPath:"local.png")
    let sample = """
    # 阅读测试
    > 保留原文，在本地阅读。
    - [x] 已完成
    - [ ] 待办
    - 列表
    | 格式 | 状态 |
    | --- | --- |
    | UTF-8 | 正常 |
    ~~~swift
    let answer = 42
    ~~~
    [示例链接](https://example.invalid/test)
    ![本地图片](local.png)
    ![外部图片](https://example.invalid/tracker.png)
    ![越界](../local.png)
    ![链接](alias.png)
    <script>document.title='executed'</script>
    """
    try write("sample.md",Data(sample.utf8))
    try write("oversize.md",Data(repeating:65,count:8388609))
    try write("lines.md",Data(String(repeating:"x\n",count:50000).utf8))
    print("文本、Markdown 与 2 GiB 稀疏文件已生成")
    exit(0)
}

if mode == "viewer-large" {
    // 每 256 像素见方一个色块，颜色由它的列和行决定（与 ViewerVerification.largeBlock 一致），用来核对原图块画在哪里。
    // 边长 256 与 JPEG 的编码块对齐，块内颜色不受压缩影响。
    let width = 9000, height = 6000, side = 256
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    for by in 0..<(height + side - 1) / side {
        for bx in 0..<(width + side - 1) / side {
            ctx.setFillColor(CGColor(srgbRed: CGFloat(24 + bx * 6) / 255, green: CGFloat(24 + by * 9) / 255,
                                     blue: (bx + by) % 2 == 0 ? 60.0 / 255 : 190.0 / 255, alpha: 1))
            let top = by * side, bottom = min(height, top + side)
            ctx.fill(CGRect(x: bx * side, y: height - bottom, width: min(side, width - bx * side), height: bottom - top))
        }
    }
    let url = root.appendingPathComponent("超大.jpg")
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw CocoaError(.fileWriteUnknown) }
    CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    print("5400 万像素夹具已生成")
    exit(0)
}

if mode == "viewer" {
    let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                        space: rgb, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    for (i, color) in [(1.0,0.0,0.0),(0,1,0),(0,0,1),(1,1,0)].enumerated() {
        ctx.setFillColor(CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1))
        ctx.fill(CGRect(x: i % 2 * 320, y: (1 - i / 2) * 240, width: 320, height: 240))
    }
    for i in 1...9 {
        let url = root.appendingPathComponent(i == 9 ? "09.heic" : "0\(i).jpg")
        let type: UTType = i == 9 ? .heic : .jpeg
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImagePropertyOrientation: i == 9 ? 1 : i] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }
    let side = 4096
    let checker = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    let bytes = checker.data!.assumingMemoryBound(to: UInt8.self)
    for y in 0..<side {
        for x in 0..<side { bytes[y * side + x] = (x ^ y) & 1 == 0 ? 0 : 255 }
    }
    let png = root.appendingPathComponent("10.png")
    let dest = CGImageDestinationCreateWithURL(png as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, checker.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    try Data([1]).write(to: root.appendingPathComponent("11.mov"))
    try Data([2]).write(to: root.appendingPathComponent("12.txt"))
    for i in 13...24 {
        try autoreleasepool {
            try writeSolid("\(i).jpg", red: CGFloat(i % 3) / 2, green: 0.35, blue: 0.8, type: .jpeg,
                           width: 6000, height: 4000)
        }
    }
    print("查看器夹具已生成")
    exit(0)
}

if mode == "mixed" {
    try writeSolid("B/file2.png", red: 1, green: 0, blue: 0, type: .png)
    try writeSolid("A/file10.jpg", red: 0, green: 0, blue: 1, type: .jpeg)
    // Pad after the encoded image, preserving valid previews while making
    // size order independent of the OS image encoders.
    for (path, size, time) in [("B/file2.png", 104_858, 1_699_000_000), ("A/file10.jpg", 131_072, 1_698_000_000)] {
        let url = root.appendingPathComponent(path, isDirectory: false)
        let handle = try FileHandle(forWritingTo: url)
        guard try handle.seekToEnd() <= UInt64(size) else { throw CocoaError(.fileWriteOutOfSpace) }
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(time))], ofItemAtPath: url.path)
    }
    let paths = ["Clip.mov", "Song.mp3", "Blue Sky.MD", "sky deep BLUE.txt", "Blue table.csv",
                 "Report.pdf", "Letter.docx", "Budget.xlsx", "Talk.pptx", "C/file4.zip",
                 "100%_done.txt", "100xxdone.txt", "OnlyFolder/无扩展名", "ＡＢＣ.txt",
                 "say \"Hello\".txt", "Cafe\u{301}.txt"]
    for (i, path) in paths.enumerated() {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let size = i == 2 ? 1_048_576 : i == 4 ? 2_097_152 : 100 + i
        try Data(repeating: 42, count: size).write(to: url)
        let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(i * 86400))
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
    print("mixed: \(paths.count + 2) files")
    exit(0)
}

if mode == "colors" {
    try writeSolid("yellow.jpg", red: 1, green: 0.8, blue: 0, type: .jpeg)
    try writeSolid("A/red.png", red: 1, green: 0, blue: 0, type: .png, width: 800, height: 1200)
    try writeSolid("A/B/green.jpg", red: 0, green: 0.75, blue: 0, type: .jpeg)
    try writeSolid("C/blue.png", red: 0, green: 0, blue: 1, type: .png)
    try writeSolid(".hidden.jpg", red: 1, green: 0, blue: 1, type: .jpeg)
    try "A text file.\n".write(to: root.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
    print("fixtures=\(root.path) images=4 hidden=1 other=1")
    exit(0)
}

if mode == "navigation" {
    try writeSolid("Real/Locked/secret.png", red: 1, green: 0, blue: 0, type: .png)
    try writeSolid("Real/Open/visible.png", red: 0, green: 0, blue: 1, type: .png)
    try fm.createSymbolicLink(atPath: root.path + "/Alias", withDestinationPath: "Real")
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path + "/Real/Locked")
    print("navigation: Alias -> Real")
    exit(0)
}

if mode == "permission" {
    try writeSolid("Locked/hidden.png", red: 1, green: 0, blue: 0, type: .png)
    try writeSolid("Open/visible.png", red: 0, green: 0.6, blue: 1, type: .png)
    try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path + "/Locked")
    print("permission: one readable, one denied")
    exit(0)
}

if mode == "anchor" || mode.hasPrefix("tiny-") {
    let anchor = mode == "anchor"
    let count = anchor ? 10001 : Int(mode.dropFirst(5))!
    try writeSolid(anchor ? "z 1.png" : "0.png", red: 1, green: 0, blue: 0, type: .png, width: 160, height: 120)
    let byte = Data([42])
    for i in 1..<count {
        if !anchor && i < 50 {
            try byte.write(to: root.appendingPathComponent("1 文件 \(i).txt", isDirectory: false))
            continue
        }
        let folder = "a 目录 \(i / 5000)/Cafe\u{301} \(i / 500)"
        if i == (anchor ? 1 : 50) || i % 500 == 0 {
            try fm.createDirectory(at: root.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        let path = "\(folder)/文件 e\u{301} \(i)"
        if i % 500 == 0 {
            try writeSolid(path + ".png", red: 0, green: 0.6, blue: 1, type: .png, width: 80, height: 60)
        } else {
            try byte.write(to: root.appendingPathComponent(path + ".txt", isDirectory: false))
        }
    }
    print("fixtures=\(root.path) count=\(count)")
    exit(0)
}

let imageCount = max(1, Int(mode) ?? 200)

let folders = ["", "Trips/2025 Kyoto", "Trips/2026 Lisbon", "Family", "Family/Birthday", "Scans/Deep/Deeper/Deepest"]
let formats: [(ext: String, type: UTType)] = [
    ("jpg", .jpeg), ("png", .png), ("heic", .heic), ("tiff", .tiff), ("gif", .gif),
]
let sizes: [(Int, Int)] = [(1600, 1200), (1200, 1600), (2000, 1000), (800, 800), (3000, 2000)]

func makeImage(index: Int, width: Int, height: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let hue = CGFloat(index % 24) / 24
    func color(_ h: CGFloat, _ b: CGFloat) -> CGColor {
        // Simple HSB to RGB.
        let i = Int(h * 6) % 6, f = h * 6 - CGFloat(Int(h * 6)), s: CGFloat = 0.65
        let p = b * (1 - s), q = b * (1 - f * s), t = b * (1 - (1 - f) * s)
        let rgb: (CGFloat, CGFloat, CGFloat) = [(b, t, p), (q, b, p), (p, b, t), (p, q, b), (t, p, b), (b, p, q)][i]
        return CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }
    ctx.setFillColor(color(hue, 0.85))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    ctx.setFillColor(color((hue + 0.5).truncatingRemainder(dividingBy: 1), 0.95))
    let side = CGFloat(min(width, height)) * 0.4
    ctx.fillEllipse(in: CGRect(x: CGFloat(width) / 2 - side / 2, y: CGFloat(height) / 2 - side / 2, width: side, height: side))
    // Index marks so images are distinguishable.
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.9))
    for bit in 0..<10 where index & (1 << bit) != 0 {
        ctx.fill(CGRect(x: 20 + bit * 40, y: 20, width: 30, height: 30))
    }
    return ctx.makeImage()!
}

if mode == "photos" {
    // Keep the first screen stable. Smaller companions extend enumeration
    // beyond three periodic publications even on a warm local filesystem.
    for i in 0..<2048 {
        try autoreleasepool {
            let folder = i < 48 ? root : root.appendingPathComponent("Photos/Album \(i / 100)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("0 photo \(i).jpg", isDirectory: false)
            let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, makeImage(index: i, width: 2200, height: 1200),
                                       [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
        }
    }
    for i in 0..<80 {
        let folder = root.appendingPathComponent("Notes/Batch \(i)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for j in 0..<500 {
            try Data([42]).write(to: folder.appendingPathComponent("note \(j).txt", isDirectory: false))
        }
    }
    print("photos: 2048 JPEG 2200x1200, 40000 small companions")
    exit(0)
}

var written = 0
for i in 0..<imageCount {
    let folder = root.appendingPathComponent(folders[i % folders.count], isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let format = formats[i % formats.count]
    let (w, h) = sizes[i % sizes.count]
    let url = folder.appendingPathComponent(String(format: "IMG_%04d.%@", i + 1, format.ext))
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.type.identifier as CFString, 1, nil) else {
        fatalError("cannot create \(url.path)")
    }
    CGImageDestinationAddImage(dest, makeImage(index: i, width: w, height: h), [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("cannot write \(url.path)") }
    written += 1
}

// A few non-image files so the scan sees mixed content.
try "Plain text fixture.\nSecond line.\n".write(to: root.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
try "# Fixture\n\nSome *Markdown* text.\n".write(to: root.appendingPathComponent("Family/readme.md"), atomically: true, encoding: .utf8)
try Data(repeating: 0, count: 4096).write(to: root.appendingPathComponent("Scans/blob.bin"))
try fm.createDirectory(at: root.appendingPathComponent("Empty Folder"), withIntermediateDirectories: true)

print("fixtures=\(root.path) images=\(written) other=3")
