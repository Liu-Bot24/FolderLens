import CoreGraphics
import FolderLensCore
import Foundation
import ImageIO

/// 查看器切图各环节的耗时：适屏帧解码（翻页时先读的受限尺寸，停留后补读的完整尺寸），
/// 以及把解码结果按适屏比例画到画布大小、主显示器色彩空间的位图上。每项连测 5 次，首次单列。
func viewerBench(_ paths: [String]) throws {
    let viewports: [(String, CGSize)] = [("window", CGSize(width: 2480, height: 1496)),
                                         ("fullscreen", CGSize(width: 3840, height: 2160))]
    let space = CGDisplayCopyColorSpace(CGMainDisplayID())
    var rows = [[String: Any]]()
    for path in paths {
        let url = URL(fileURLWithPath: path)
        for (name, viewport) in viewports {
            let factor = min(1, (3_600_000 / (viewport.width * viewport.height)).squareRoot())
            let capped = CGSize(width: viewport.width * factor, height: viewport.height * factor)
            var row: [String: Any] = ["file": url.lastPathComponent, "viewport": name]
            for (label, size) in [("capped", capped), ("full", viewport)] {
                var times = [Double](), decoded: DecodedImage?
                do {
                    for _ in 0..<5 {
                        let start = DispatchTime.now().uptimeNanoseconds
                        decoded = try autoreleasepool { try ImageDecoding.viewer(url: url, viewport: size, zoom: nil) }
                        times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                    }
                } catch {
                    row["error"] = "\(error)"
                    break
                }
                guard let image = decoded else { continue }
                row[label + "DecodeMs"] = summary(times)
                row[label + "Pixels"] = "\(image.width)x\(image.height)"
                row["source"] = "\(image.sourcePixelWidth)x\(image.sourcePixelHeight)"
                row["origin"] = "\(image.origin)"
                row["bytes"] = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
                row[label + "DrawMs"] = summary((0..<5).map { _ in drawTime(image, viewport: viewport, space: space) })
            }
            rows.append(row)
        }
    }
    let data = try JSONSerialization.data(withJSONObject: ["displayColorSpace": "\(space)", "rows": rows],
                                          options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: data, as: UTF8.self))
}

private func summary(_ times: [Double]) -> [String: Double] {
    let rest = times.dropFirst().sorted()
    return ["first": times[0], "median": rest[rest.count / 2], "min": rest.first ?? 0, "max": rest.last ?? 0]
}

private func drawTime(_ image: DecodedImage, viewport: CGSize, space: CGColorSpace) -> Double {
    guard let ctx = CGContext(data: nil, width: Int(viewport.width), height: Int(viewport.height), bitsPerComponent: 8,
                              bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return -1 }
    let scale = min(viewport.width / CGFloat(image.sourcePixelWidth), viewport.height / CGFloat(image.sourcePixelHeight))
    let w = CGFloat(image.sourcePixelWidth) * scale, h = CGFloat(image.sourcePixelHeight) * scale
    let start = DispatchTime.now().uptimeNanoseconds
    ctx.setFillColor(gray: 1, alpha: 1)
    ctx.fill(CGRect(origin: .zero, size: viewport))
    ctx.interpolationQuality = .high
    ctx.draw(image.cgImage, in: CGRect(x: (viewport.width - w) / 2, y: (viewport.height - h) / 2, width: w, height: h))
    return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
}
