import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 原版“属性”对话框的内容：名称、位置、格式、大小、时间，以及图片的尺寸、色彩和拍摄参数，
/// 音视频的编码、时长和轨道。读不到的项写“未知”，云端未下载的文件不读取内容。
package enum FileProperties {
    private static func date(_ spec: timespec) -> String {
        guard spec.tv_sec > 0 else { return "未知" }
        let value = Date(timeIntervalSince1970: TimeInterval(spec.tv_sec) + TimeInterval(spec.tv_nsec) / 1e9)
        return value.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file) + "（\(value.formatted()) 字节）"
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue ?? (value as? [NSNumber])?.first?.doubleValue
    }

    package static func format(_ file: ScannedFile) -> String {
        let ext = file.url.pathExtension
        let described = UTType(filenameExtension: ext)?.localizedDescription
        guard !ext.isEmpty else { return described ?? "文件" }
        return (described ?? ext.uppercased() + " 文件") + "（.\(ext.lowercased())）"
    }

    @concurrent package static func read(_ file: ScannedFile, path: (String, String)) async -> [(String, String)] {
        var rows: [(String, String)] = [("名称", file.name), path, ("格式", format(file))]
        var failures: [String] = []
        var info = stat()
        guard lstat(file.url.path, &info) == 0 else {
            rows.append(("大小", "未知"))
            rows.append(("未能读取的信息", "文件已不存在或无法访问"))
            return rows
        }
        let regular = info.st_mode & S_IFMT == S_IFREG
        rows.append(("大小", regular ? bytes(Int64(info.st_size)) : "未知"))
        rows.append(("占用空间", regular ? bytes(Int64(info.st_blocks) * 512) : "未知"))
        rows.append(("修改时间", date(info.st_mtimespec)))
        rows.append(("创建时间", date(info.st_birthtimespec)))
        let cloud = file.placeholder || (regular && CloudFile.check(file.url, flags: info.st_flags))
        if cloud {
            rows.append(("状态", "云端，未下载"))
            rows.append(("未能读取的信息", "云端文件未下载，不读取内容"))
            return rows
        }
        guard regular, !Task.isCancelled else { return rows }
        if file.kind.hasImageThumbnail {
            if let image = image(file.url) { rows += image } else { failures.append("图片信息：无法读取") }
        }
        if file.kind == .video || file.kind == .audio {
            let media = await MediaInfo.read(file, limit: 0)
            if let error = media.error { failures.append("音视频信息：" + error) } else { rows += media.fields }
        }
        if !failures.isEmpty { rows.append(("未能读取的信息", failures.joined(separator: "\n"))) }
        return rows
    }

    /// 只读图片头信息，不解码像素。
    private static func image(_ url: URL) -> [(String, String)]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        var rows: [(String, String)] = []
        let width = number(props[kCGImagePropertyPixelWidth]).map(Int.init)
        let height = number(props[kCGImagePropertyPixelHeight]).map(Int.init)
        let oriented = ImageDecoding.orientedPixelSize(source)
        rows.append(("显示尺寸", oriented.0 > 0 && oriented.1 > 0 ? "\(oriented.0.formatted()) × \(oriented.1.formatted())" : "未知"))
        rows.append(("编码尺寸", width.flatMap { w in height.map { "\(w.formatted()) × \($0.formatted())" } } ?? "未知"))
        rows.append(("位深", number(props[kCGImagePropertyDepth]).map { "\(Int($0)) bit" } ?? "未知"))
        let model = props[kCGImagePropertyColorModel] as? String
        rows.append(("色彩空间", model.map { ["RGB": "RGB", "Gray": "灰度", "CMYK": "CMYK", "Lab": "Lab"][$0] ?? $0 } ?? "未知"))
        rows.append(("ICC", (props[kCGImagePropertyProfileName] as? String) ?? "未嵌入"))
        rows.append(("透明通道", (props[kCGImagePropertyHasAlpha] as? Bool).map { $0 ? "有" : "无" } ?? "未知"))
        let count = CGImageSourceGetCount(source)
        if count > 1 { rows.append(("帧数", "\(count.formatted()) 帧")) }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        if let taken = exif?[kCGImagePropertyExifDateTimeOriginal] as? String {
            let offset = exif?[kCGImagePropertyExifOffsetTimeOriginal] as? String
            // EXIF 写作“2024:05:01 13:45:10”，日期部分改用连字符。
            let text = taken.count >= 10 ? taken.prefix(10).replacingOccurrences(of: ":", with: "-") + taken.dropFirst(10) : taken
            rows.append(("拍摄时间", text + " " + (offset ?? "时区未知")))
        } else {
            rows.append(("拍摄时间", "未知"))
        }
        let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
        let camera = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        let body = [make, camera].compactMap { $0 }.filter { !$0.isEmpty }
        let joined = body.count == 2 && body[1].localizedCaseInsensitiveContains(body[0]) ? body[1] : body.joined(separator: " ")
        rows.append(("相机", joined.isEmpty ? "未知" : joined))
        rows.append(("镜头", (exif?[kCGImagePropertyExifLensModel] as? String) ?? "未知"))
        rows.append(("ISO", number(exif?[kCGImagePropertyExifISOSpeedRatings]).map { "\(Int($0))" } ?? "未知"))
        rows.append(("快门", number(exif?[kCGImagePropertyExifExposureTime]).map {
            $0 > 0 && $0 < 1 ? String(format: "1/%.0f s", 1 / $0) : String(format: "%g s", $0)
        } ?? "未知"))
        rows.append(("光圈", number(exif?[kCGImagePropertyExifFNumber]).map { String(format: "f/%.1f", $0) } ?? "未知"))
        rows.append(("焦距", number(exif?[kCGImagePropertyExifFocalLength]).map { String(format: "%g mm", $0) } ?? "未知"))
        return rows
    }
}
