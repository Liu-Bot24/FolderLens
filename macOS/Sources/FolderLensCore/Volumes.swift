import Foundation
import Synchronization

enum VolumeKey {
    static func canonical(_ key: String) -> String {
        if let uuid = UUID(uuidString: key) { return "uuid:" + uuid.uuidString }
        return key
    }

    static func make(uuid: String?, remount: URL?, type: String, name: String) -> String {
        if let uuid, !uuid.isEmpty { return "uuid:" + uuid.uppercased() }
        if let remount, let scheme = remount.scheme?.lowercased(), scheme != "file",
           var host = remount.host?.lowercased(), !host.isEmpty {
            if host.hasSuffix(".") { host.removeLast() }
            if let range = host.range(of: #"\._[a-z0-9-]+\._(?:tcp|udp)\.local$"#, options: .regularExpression) {
                host.removeSubrange(range)
            }
            let share = remount.path.split(separator: "/").joined(separator: "/").precomposedStringWithCanonicalMapping
            if !host.isEmpty && !share.isEmpty {
                let port = remount.port.map { ":\($0)" } ?? ""
                return "net:\(scheme)://\(host)\(port)/\(share)"
            }
        }
        return "weak:" + type.lowercased() + ":" + name.precomposedStringWithCanonicalMapping
    }
}

/// 同步系统调用无法强制中断。最多允许四个在途探测，超时后丢弃迟到结果。
package enum FileProbe {
    private static let slots = DispatchSemaphore(value: 4)
    private static let rootSlots = DispatchSemaphore(value: 4)
    // 新卷的首个 statfs 不得占光当前浏览根的健康探测名额。
    private static let attachmentSlots = DispatchSemaphore(value: 3)
    package static func run<T: Sendable>(_ flag: CancellationFlag? = nil, milliseconds: Int = 2000, root: Bool = false,
                                 attachment: Bool = false,
                                 _ body: @escaping @Sendable () -> T) -> T? {
        let slots = attachment ? attachmentSlots : (root ? rootSlots : Self.slots)
        guard flag?.isSet != true, slots.wait(timeout: .now()) == .success else { return nil }
        let result = Mutex<T?>(nil)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { slots.signal(); done.signal() }
            let value = body()
            result.withLock { $0 = value }
        }
        let deadline = DispatchTime.now() + .milliseconds(milliseconds)
        while flag?.isSet != true && DispatchTime.now() < deadline {
            if done.wait(timeout: .now() + .milliseconds(25)) == .success {
                return result.withLock { $0 }
            }
        }
        return nil
    }
}

private func string<T>(_ bytes: T) -> String {
    withUnsafeBytes(of: bytes) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
}

package struct MountedVolume: Sendable {
    static let data = "/System/Volumes/Data"
    // 仅供隔离验证模拟系统未报告 UUID 的映像，限定到本次临时挂载点。
    package static let simulatedMissingUUID = Mutex<String?>(nil)
    package let key: String
    package let root: URL
    let stable: Bool
    package let network: Bool
    let sensitive: Bool
    var weak: Bool { key.hasPrefix("weak:") }

    package init(_ url: URL) throws {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let path = string(fs.f_mntonname)
        let type = string(fs.f_fstypename)
        root = URL(fileURLWithPath: path, isDirectory: true)
        network = fs.f_flags & UInt32(MNT_LOCAL) == 0 || ["smbfs", "nfs", "afpfs"].contains(type)
        let attributes = try url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey,
                                                          .volumeSupportsCaseSensitiveNamesKey, .volumeURLForRemountingKey])
        let omit = Self.simulatedMissingUUID.withLock { $0 == path }
        key = VolumeKey.make(uuid: omit ? nil : attributes.volumeUUIDString,
                             remount: omit ? nil : attributes.volumeURLForRemounting,
                             type: type, name: attributes.volumeName ?? root.lastPathComponent)
        stable = !network && ["apfs", "hfs"].contains(type)
        sensitive = attributes.volumeSupportsCaseSensitiveNames ?? true
    }

    static func probe(_ url: URL, flag: CancellationFlag? = nil) -> MountedVolume? {
        FileProbe.run(flag) { try? MountedVolume(url) } ?? nil
    }

    static func relative(path: String, mount: String) throws -> String {
        if path == mount { return "" }
        let prefix = mount == "/" ? "/" : mount + "/"
        if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        if mount == data && path.hasPrefix("/") { return String(path.dropFirst()) }
        throw LibraryError("文件不在原卷内。")
    }

    package func relative(_ url: URL) throws -> String {
        try Self.relative(path: url.path, mount: root.path)
    }

    // 仅当两个名称确实指向同一节点才使用启动卷上的短路径。
    static func displayRoot(_ mount: URL, relative: String) -> URL {
        guard mount.path == data, let component = relative.split(separator: "/").first else { return mount }
        let short = "/" + component
        var a = stat(), b = stat()
        guard lstat(String(short), &a) == 0, lstat(data + short, &b) == 0,
              a.st_dev == b.st_dev && a.st_ino == b.st_ino else { return mount }
        return URL(fileURLWithPath: "/", isDirectory: true)
    }
}

struct RootScope: Sendable {
    let volume: MountedVolume
    let prefix: String

    static func read(_ url: URL, flag: CancellationFlag? = nil) -> RootScope? {
        FileProbe.run(flag) { () -> RootScope? in
            let real = url.resolvingSymlinksInPath()
            guard let volume = try? MountedVolume(real), let path = try? volume.relative(real) else { return nil }
            return RootScope(volume: volume, prefix: path.isEmpty ? "" : path + "/")
        } ?? nil
    }

    func local(_ file: FavoriteLocation) -> String? {
        guard file.volume == volume.key else { return nil }
        if prefix.isEmpty { return file.path }
        let options: String.CompareOptions = volume.sensitive ? [.anchored] : [.anchored, .caseInsensitive]
        guard let match = file.path.range(of: prefix, options: options) else { return nil }
        return String(file.path[match.upperBound...])
    }
}

package struct VolumeLookup {
    let verificationRoot: URL?
    private var mounts: [URL] = []
    private var known: [String: MountedVolume] = [:]
    private var failed = Set<String>()
    private(set) var uncertain = false

    package init(verificationRoot: URL?) {
        self.verificationRoot = verificationRoot
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        var entries = Array(repeating: statfs(), count: max(1, Int(count) + 8))
        let bytes = Int32(entries.count * MemoryLayout<statfs>.stride)
        let n = getfsstat(&entries, bytes, MNT_NOWAIT)
        var local = [URL]()
        for entry in entries.prefix(max(0, Int(n))) {
            let path = string(entry.f_mntonname)
            if let verificationRoot, !path.hasPrefix(verificationRoot.path + "/tmp/") { continue }
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if entry.f_flags & UInt32(MNT_LOCAL) == 0 { mounts.append(url) }
            else { local.append(url) }
        }
        mounts += local
        mounts.append(verificationRoot ?? URL(fileURLWithPath: MountedVolume.data, isDirectory: true))
    }

    package var mountPaths: Set<URL> { Set(mounts) }

    mutating func remember(_ volume: MountedVolume) { known[volume.key] = volume }
    mutating func markTimeout(_ key: String) { failed.insert(key); uncertain = true }

    mutating func mounted(_ key: String, flag: CancellationFlag?) -> MountedVolume? {
        if failed.contains(key) { return nil }
        if let value = known[key] { return value }
        while flag?.isSet != true, let probe = mounts.popLast() {
            guard let volume = MountedVolume.probe(probe, flag: flag) else { uncertain = true; continue }
            remember(volume)
            if volume.key == key { return volume }
        }
        return nil
    }

    package mutating func resolve(_ key: String, relative: String, flag: CancellationFlag? = nil) -> URL? {
        guard let volume = mounted(VolumeKey.canonical(key), flag: flag) else { return nil }
        if verificationRoot != nil && volume.root.path == MountedVolume.data {
            return URL(fileURLWithPath: "/", isDirectory: true)
        }
        return MountedVolume.displayRoot(volume.root, relative: relative)
    }
}
