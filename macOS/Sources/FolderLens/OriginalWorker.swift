import CoreGraphics
import Darwin
import Foundation
import FolderLensCore

/// Only an explicit full RAW render launches this child. No decoded picture,
/// filename or executable path is placed in a shared temporary directory.
enum OriginalWorker {
    private static let signature: UInt32 = 0x464c5231
    private static let maximumPixels = 48_000_000
    private static let maximumProfile = 1 << 20

    private struct Request: Codable {
        let path: String
        let identity: String?
        let size: Int64?
        let modified: TimeInterval?
    }

    private static func checkedSize(_ width: Int, _ height: Int) throws -> Int {
        guard (1...32768).contains(width), (1...32768).contains(height), width * height <= maximumPixels
        else { throw LibraryError("超出完整解码上限。") }
        return width * height * 4
    }

    // Child. Revalidate the original before and after ImageIO reads it. Keep
    // the file identity in its native type (SMB can set the top inode bit).
    static func serve() -> Int32 {
        do {
            guard let data = try FileHandle.standardInput.read(upToCount: 4097), data.count <= 4096
            else { return 2 }
            let request = try JSONDecoder().decode(Request.self, from: data)
            guard request.path.hasPrefix("/"), !request.path.utf8.contains(0) else { return 2 }
            let url = URL(fileURLWithPath: request.path, isDirectory: false)
            guard FileKind.of(fileName: url.lastPathComponent) == .raw else { return 2 }
            var info = stat()
            guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  request.size == nil || request.size == info.st_size,
                  request.identity == nil || request.identity == ScannedFile.fingerprint(info) else { return 3 }
            if let expected = request.modified {
                let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec)/1e9
                guard abs(expected-modified) < 0.00001 else { return 3 }
            }
            let before = ImageTiles.stamp(info)
            let image = try ImageDecoding.original(url,cancel:CancellationFlag()).cgImage
            guard lstat(url.path,&info) == 0, ImageTiles.stamp(info) == before else { return 3 }
            let size = try checkedSize(image.width,image.height)
            guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
                  image.alphaInfo == .premultipliedLast, image.bytesPerRow >= image.width*4,
                  let space = image.colorSpace, space.model == .rgb, let profile = space.copyICCData(),
                  (1...maximumProfile).contains(CFDataGetLength(profile)),
                  let buffer = image.dataProvider?.data, CFDataGetLength(buffer) >= image.bytesPerRow*image.height
            else { return 4 }
            let header: [UInt32] = [signature,UInt32(image.width),UInt32(image.height),
                                    UInt32(CFDataGetLength(profile)),UInt32(size)]
            try header.withUnsafeBytes { try send($0.baseAddress!, $0.count) }
            try withExtendedLifetime(profile) { try send(CFDataGetBytePtr(profile),CFDataGetLength(profile)) }
            try withExtendedLifetime(buffer) {
                let pixels = CFDataGetBytePtr(buffer)!
                if image.bytesPerRow == image.width*4 {
                    try send(pixels,size)
                } else {
                    for y in 0..<image.height { try send(pixels+y*image.bytesPerRow,image.width*4) }
                }
            }
            return 0
        } catch ImageDecodeError.notDownloaded { return 5 }
        catch is LibraryError { return 6 }
        catch { return 7 }
    }

    private static func send(_ bytes:UnsafeRawPointer, _ count:Int) throws {
        var offset = 0
        while offset < count {
            let n = Darwin.write(STDOUT_FILENO,bytes+offset,count-offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw ImageDecodeError.cannotDecode }
            offset += n
        }
    }

    // Parent, on the existing serial background queue. Polling the pipe keeps
    // cancellation responsive even when a native decoder stops responding.
    static func decode(_ file: ScannedFile, cancel: CancellationFlag, timeout: TimeInterval = 45,
                       launched: ((Process) -> Void)? = nil) throws -> DecodedImage {
        guard !cancel.abandoned else { throw CancellationError() }
        guard !file.placeholder else { throw ImageDecodeError.notDownloaded }
        guard file.kind == .raw, let executable = Bundle.main.executableURL else { throw ImageDecodeError.cannotOpen }
        let request = try JSONEncoder().encode(Request(path:file.url.path,identity:file.identity,size:file.byteSize,
                                                       modified:file.modified?.timeIntervalSince1970))
        guard request.count <= 4096 else { throw ImageDecodeError.cannotOpen }
        let process = Process(), input = Pipe(), output = Pipe()
        let ended = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["--decode-raw-original"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in ended.signal() }
        try input.fileHandleForWriting.write(contentsOf:request)
        try input.fileHandleForWriting.close()
        let deadline = DispatchTime.now() + timeout
        try process.run()
        defer {
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                if ended.wait(timeout:.now() + .milliseconds(300)) == .timedOut, process.isRunning {
                    Darwin.kill(process.processIdentifier,SIGKILL)
                    _ = ended.wait(timeout:.now() + .seconds(1))
                }
            }
        }
        launched?(process)
        let fd = output.fileHandleForReading.fileDescriptor
        func check() throws {
            guard !cancel.abandoned else { throw CancellationError() }
            guard DispatchTime.now() < deadline else { throw LibraryError("解码超时。") }
        }
        func finished() throws {
            while ended.wait(timeout:.now() + .milliseconds(20)) == .timedOut { try check() }
            try check()
            guard process.terminationReason == .exit else { throw LibraryError("解码进程意外退出。") }
            switch process.terminationStatus {
            case 0: return
            case 3: throw LibraryError("文件已变化，请刷新目录。")
            case 5: throw ImageDecodeError.notDownloaded
            case 6: throw LibraryError("文件超过完整解码上限或未能获得完整尺寸。")
            default: throw LibraryError("无法读取完整图像。")
            }
        }
        func read(_ count:Int) throws -> CFData {
            try check()
            guard let bytes = CFDataCreateMutable(nil,count) else { throw ImageDecodeError.cannotDecode }
            CFDataSetLength(bytes,count)
            guard let base = CFDataGetMutableBytePtr(bytes) else { throw ImageDecodeError.cannotDecode }
            var offset = 0
            var event = pollfd(fd:fd,events:Int16(POLLIN),revents:0)
            while offset<count {
                try check()
                let available = Darwin.poll(&event,1,30)
                if available == 0 || (available < 0 && errno == EINTR) { continue }
                guard available > 0 else { throw ImageDecodeError.cannotDecode }
                let n = Darwin.read(fd,base+offset,count-offset)
                if n < 0 && errno == EINTR { continue }
                if n == 0 { try finished(); throw LibraryError("解码结果不完整。") }
                guard n > 0 else { throw ImageDecodeError.cannotDecode }
                offset += n
            }
            return bytes
        }
        let header = try read(20)
        let words = (header as Data).withUnsafeBytes { ptr in
            (0..<5).map { ptr.loadUnaligned(fromByteOffset:$0*4,as:UInt32.self) }
        }
        let width = Int(words[1]),height = Int(words[2]),length = Int(words[3])
        let size = try checkedSize(width,height)
        guard words[0] == signature, (1...maximumProfile).contains(length),size == Int(words[4])
        else { throw ImageDecodeError.cannotDecode }
        let profile = try read(length)
        let pixels = try read(size)
        try finished()
        guard let color = CGColorSpace(iccData: profile),color.model == .rgb,
              let provider = CGDataProvider(data:pixels),
              let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,
                  bytesPerRow:width*4,space:color,bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent)
        else { throw ImageDecodeError.cannotDecode }
        return DecodedImage(cgImage:image,sourcePixelWidth:width,sourcePixelHeight:height,origin:.full)
    }
}
