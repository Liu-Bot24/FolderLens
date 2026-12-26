import AVFoundation
import ImageIO
import Synchronization

package struct MediaInfo: Sendable {
    var attributes = Attributes()
    /// 这次真的读了文件（不是取自磁盘缓存的封面）：attributes 与列表补读得到的相同。
    var probed = false
    /// 读文件得到的内容信息；取自缓存或读取失败时为 nil。
    package var content: Attributes? { probed && error == nil ? attributes : nil }
    package var cover: CGImage?
    package var seconds: Double?
    package var audio = false
    package var fields: [(String, String)] = []
    package var error: String?
    package var badge: String {
        guard let seconds else { return "未知" }
        return seconds < 1 ? "< 0:01" : Self.clock(seconds.rounded())
    }

    package static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, (0..<1e12).contains(seconds) else { return "未知" }
        let t = Int(seconds.rounded(.down))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t/3600, t/60%60, t%60)
                         : String(format: "%d:%02d", t/60, t%60)
    }

    package static func failure(_ message: String) -> Self { Self(error: message) }

    package static func checkLocal(_ file: ScannedFile) throws {
        var info = stat()
        guard !file.placeholder, lstat(file.url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw ImageDecodeError.cannotOpen }
        guard !CloudFile.check(file.url, flags: info.st_flags) else { throw ImageDecodeError.notDownloaded }
    }

    private static func codec(_ description: CMFormatDescription?) -> String {
        guard let description else { return "未知" }
        let code = CMFormatDescriptionGetMediaSubType(description)
        let bytes = [24,16,8,0].map { UInt8(truncatingIfNeeded: code >> $0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return "未知" }
        let name = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return ["avc1":"H.264", "hvc1":"HEVC", "hev1":"HEVC", "lpcm":"PCM",
                ".mp3":"MP3", "mp4a":"AAC"][name] ?? (name.isEmpty ? "未知" : name.uppercased())
    }

    // 静态附图不是主视频。多视频时优先启用的长轨，保留真正的短片和 MJPEG。
    private static func primary(_ tracks: [AVAssetTrack]) async throws -> AVAssetTrack? {
        var best: AVAssetTrack?
        var score = -1.0
        for track in tracks where track.mediaType == .video {
            let (enabled, range, fps, formats) = try await track.load(.isEnabled, .timeRange, .nominalFrameRate, .formatDescriptions)
            let still = ["JPEG", "PNG", "MJPA", "MJPB"].contains(codec(formats.first))
            if still && (fps <= 0 || range.duration.seconds * Double(fps) <= 1.01) { continue }
            let weight = (enabled ? 1e12 : 0) + max(0, range.duration.seconds)
            if weight > score { best = track; score = weight }
        }
        return best
    }

    static func trackKind(_ file: ScannedFile) async -> FileKind? {
        do {
            try checkLocal(file)
            try Task.checkCancellation()
            let tracks = try await AVURLAsset(url: file.url).load(.tracks)
            if try await primary(tracks) != nil { return .video }
            return tracks.contains(where: { $0.mediaType == .audio }) ? .audio : nil
        } catch { return nil }
    }

    private static func artwork(_ asset: AVAsset, limit: Int) async -> CGImage? {
        guard let items = try? await asset.load(.commonMetadata) else { return nil }
        for item in items where item.commonKey == .commonKeyArtwork {
            guard let data = try? await item.load(.dataValue), data.count <= 16_777_216,
                  let source = CGImageSourceCreateWithData(data as CFData, nil) else { continue }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                kCGImageSourceThumbnailMaxPixelSize:limit, kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceShouldCacheImmediately:true]
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) { return image }
        }
        return nil
    }

    static func frameWindow(_ seconds: Double) -> (target: Double, before: Double, after: Double) {
        let target = min(30, seconds * 0.1)
        return (target, min(2, target * 0.5), 2)
    }

    @concurrent package static func read(_ file: ScannedFile, limit: Int) async -> Self {
        do {
            try checkLocal(file)
            try Task.checkCancellation()
            let asset = AVURLAsset(url: file.url)
            let (tracks, duration, playable) = try await asset.load(.tracks, .duration, .isPlayable)
            let video = try await primary(tracks)
            let audio = tracks.filter { $0.mediaType == .audio }
            guard playable, let main = video ?? audio.first else { return .failure("系统不支持此格式或文件已损坏") }
            guard try await main.load(.isDecodable) else { return .failure("系统不支持此媒体编码") }
            var result = Self(audio: video == nil)
            if duration.seconds.isFinite, duration.seconds > 0 { result.seconds = duration.seconds }
            let format = try? await main.load(.formatDescriptions).first
            result.fields = [("编码", codec(format)), ("时长", result.badge)]
            if let video {
                let transform = try? await video.load(.preferredTransform)
                var size = "未知", ratio = "未知", rotation = "未知"
                if let format, let transform {
                    let raw = CMVideoFormatDescriptionGetDimensions(format)
                    let display = CMVideoFormatDescriptionGetPresentationDimensions(format,
                        usePixelAspectRatio: true, useCleanAperture: true)
                    let rect = CGRect(origin: .zero, size: display).applying(transform)
                    if rect.width > 0, rect.height > 0, rect.width.isFinite, rect.height.isFinite {
                        result.attributes.width = rect.width.rounded()
                        result.attributes.height = rect.height.rounded()
                        size = String(format: "%.0f × %.0f", rect.width, rect.height)
                    }
                    if raw.width > 0, display.width > 0 {
                        let square = CMVideoFormatDescriptionGetPresentationDimensions(format,
                            usePixelAspectRatio: false, useCleanAperture: true)
                        if square.width > 0 { ratio = String(format: "%.3g : 1", display.width/square.width) }
                    }
                    rotation = String(format: "%.0f°", atan2(transform.b, transform.a) * 180 / .pi)
                }
                let fps = try? await video.load(.nominalFrameRate)
                if let fps, fps.isFinite, fps > 0 { result.attributes.fps = Double(fps) }
                if codec(format) != "未知" { result.attributes.video = codec(format) }
                result.fields += [("显示尺寸", size), ("像素比例", ratio), ("旋转", rotation),
                                  ("帧率", fps.flatMap { $0.isFinite && $0 > 0 ? String(format: "%.3g fps", $0) : nil } ?? "未知")]
            }
            let audioFormat = try? await audio.first?.load(.formatDescriptions).first
            if codec(audioFormat) != "未知" { result.attributes.audio = codec(audioFormat) }
            result.attributes.milliseconds = result.seconds.map { $0 * 1000 }
            result.probed = true
            let bitrate = result.seconds.flatMap { seconds in file.byteSize.map { Double($0)*8/seconds/1000 } }
            result.fields += [("音轨", audio.isEmpty ? "无" : "\(audio.count) 条 · \(codec(audioFormat))"),
                              ("码率", bitrate.flatMap { $0.isFinite && $0 > 0 ? String(format: "%.3g kb/s", $0) : nil } ?? "未知")]
            if limit == 0 { return result }
            try Task.checkCancellation()
            result.cover = await artwork(asset, limit: limit)
            if video != nil && result.cover == nil {
                try Task.checkCancellation()
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.apertureMode = .cleanAperture
                generator.maximumSize = CGSize(width: limit, height: limit)
                let (target, before, after) = frameWindow(result.seconds ?? 0)
                generator.requestedTimeToleranceBefore = CMTime(seconds: before, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: after, preferredTimescale: 600)
                result.cover = try? await generator.image(at: CMTime(seconds: target, preferredTimescale: 600)).image
                if result.cover == nil && !Task.isCancelled {
                    generator.requestedTimeToleranceAfter = .positiveInfinity
                    result.cover = try? await generator.image(at: .zero).image
                }
            }
            return result
        } catch ImageDecodeError.notDownloaded { return .failure("云端文件未下载") }
        catch ImageDecodeError.cannotOpen { return .failure("无法读取文件，请检查权限或位置") }
        catch { return .failure("系统不支持此格式或文件已损坏") }
    }
}
