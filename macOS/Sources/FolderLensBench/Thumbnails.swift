import CoreGraphics
import FolderLensCore
import Foundation

/// 网格缩略图（ImageDecoding.thumbnail，相机 JPG 可用内嵌大缩略图）和整张解码（ImageDecoding.decode）
/// 逐个文件对照：两种结果画到同一尺寸的 sRGB 位图上比较像素，各连测 3 次取中位数。首次读取单列，
/// 文件不在系统缓存里时它包含读盘时间。
func thumbnailBench(_ edge: Int, _ paths: [String]) throws {
    var rows = [[String: Any]]()
    var faster = [Double]()
    for path in paths {
        let url = URL(fileURLWithPath: path)
        var row: [String: Any] = ["file": url.lastPathComponent]
        do {
            let (fast, fastMs) = try timed { try ImageDecoding.thumbnail(url: url, maxPixelSize: edge) }
            let (full, fullMs) = try timed { try ImageDecoding.decode(url: url, maxPixelSize: edge) }
            row["thumbnailMs"] = fastMs
            row["decodeMs"] = fullMs
            row["pixels"] = "\(fast.width)x\(fast.height) / \(full.width)x\(full.height)"
            row["source"] = "\(fast.sourcePixelWidth)x\(fast.sourcePixelHeight) / \(full.sourcePixelWidth)x\(full.sourcePixelHeight)"
            let (mean, worst, psnr) = difference(fast.cgImage, full.cgImage)
            row["meanDiff"] = mean
            row["worstPercentile99"] = worst
            row["psnr"] = psnr
            row["identical"] = mean == 0
            if mean > 0 { faster.append(fullMs["median"]! / fastMs["median"]!) }
        } catch {
            row["error"] = "\(error)"
        }
        rows.append(row)
    }
    let speedups = faster.sorted()
    let data = try JSONSerialization.data(withJSONObject: [
        "edge": edge, "files": paths.count, "usedLargeThumbnail": faster.count,
        "medianSpeedup": speedups.isEmpty ? 0 : speedups[speedups.count / 2], "rows": rows,
    ], options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

private func timed(_ body: () throws -> DecodedImage) throws -> (DecodedImage, [String: Double]) {
    var times = [Double](), result: DecodedImage?
    for _ in 0..<4 {
        let start = DispatchTime.now().uptimeNanoseconds
        result = try autoreleasepool { try body() }
        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    }
    let rest = times.dropFirst().sorted()
    return (result!, ["first": times[0], "median": rest[rest.count / 2]])
}

/// 每个通道的平均差、99% 像素不超过的差（0–255），以及 PSNR（dB，完全相同时为 99）。
private func difference(_ a: CGImage, _ b: CGImage) -> (Double, Int, Double) {
    let w = b.width, h = b.height
    func pixels(_ image: CGImage) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return data
    }
    let x = pixels(a), y = pixels(b)
    var sum = 0.0, squares = 0.0, histogram = [Int](repeating: 0, count: 256)
    for i in stride(from: 0, to: x.count, by: 4) {
        var largest = 0
        for c in 0..<3 {
            let d = abs(Int(x[i + c]) - Int(y[i + c]))
            sum += Double(d)
            squares += Double(d * d)
            largest = max(largest, d)
        }
        histogram[largest] += 1
    }
    let samples = Double(w * h * 3)
    var seen = 0, percentile = 255
    for (d, n) in histogram.enumerated() {
        seen += n
        if Double(seen) >= 0.99 * Double(w * h) { percentile = d; break }
    }
    let mse = squares / samples
    return (sum / samples, percentile, mse == 0 ? 99 : 10 * log10(255 * 255 / mse))
}
