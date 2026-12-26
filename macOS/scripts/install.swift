import AppKit
import CoreServices
import UniformTypeIdentifiers

// Launch Services may publish individual document types at different times.
// Poll the actual application path. A development build with the same ID is
// not proof that the copy in Applications will appear in Open With.
func registerViewer(_ application: URL) -> Bool {
    let status = LSRegisterURL(application as CFURL, true)
    guard status == noErr else {
        print("无法注册访达打开方式（系统状态 \(status)）")
        return false
    }
    let types = ["jpg","jpeg","png","webp","heic","gif","tiff","avif","dng","arw"]
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    while true {
        let missing = types.filter { ext in
            guard let type = UTType(filenameExtension:ext) else { return true }
            return !NSWorkspace.shared.urlsForApplications(toOpen:type).contains {
                $0.standardizedFileURL.path == application.standardizedFileURL.path
            }
        }
        if missing.isEmpty {
            print("已验证访达的图片打开方式")
            return true
        }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            print("访达尚未列出以下格式的打开方式：" + missing.joined(separator:", "))
            return false
        }
        RunLoop.current.run(until:Date(timeIntervalSinceNow:0.2))
    }
}

// 同目录暂存，签名通过才替换。若最后一步失败，尝试从废纸篓恢复原应用。
let fm = FileManager.default
guard CommandLine.arguments.count == 3 else { exit(2) }
let source = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let directory = URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true).resolvingSymlinksInPath()
let target = directory.appendingPathComponent("FolderLens.app",isDirectory:true)
guard source.resolvingSymlinksInPath() != target, !directory.path.hasPrefix(source.path+"/") else { exit(2) }
try fm.createDirectory(at:directory,withIntermediateDirectories:true)
let staged = directory.appendingPathComponent(".FolderLens-\(UUID()).app",isDirectory:true)
let id = "io.github.liu-bot24.folderlens"
func check(_ url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath:"/usr/bin/codesign")
    process.arguments = ["--verify","--deep","--strict",url.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, Bundle(url:url)?.bundleIdentifier == id else {
        throw CocoaError(.fileReadCorruptFile)
    }
}
try fm.copyItem(at:source,to:staged)
try check(staged)
var previous: NSURL?
if fm.fileExists(atPath:target.path) {
    guard try target.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink == false,
          Bundle(url:target)?.bundleIdentifier == id else { throw CocoaError(.fileWriteFileExists) }
    try fm.trashItem(at:target,resultingItemURL:&previous)
    print("旧版已移到废纸篓")
}
do { try fm.moveItem(at:staged,to:target) }
catch {
    if let previous { try fm.moveItem(at:previous as URL,to:target) }
    throw error
}
try check(target)
print("已安装 \(target.path)")
if directory.path == "/Applications" && !registerViewer(target) { exit(1) }
