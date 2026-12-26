import Foundation

package struct FileIdentity: Codable, Equatable, Sendable {
    package let inode: UInt64
    package let birthSeconds: Int
    package let birthNanos: Int

    package init(_ info: stat) {
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanos = info.st_birthtimespec.tv_nsec
    }
}

package enum ReplacementPolicy: Sendable {
    case sameLocation, sameIdentity
    package static let current = Self.sameLocation

    // 调用方已确认卷和路径一致。缺少稳定身份不能证明文件被替换。
    package func retains(_ saved: FileIdentity?, _ observed: FileIdentity?) -> Bool {
        guard self == .sameIdentity, let saved, let observed else { return true }
        return saved == observed
    }
}

package struct LibraryError: LocalizedError {
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

package struct FavoriteLocation: Sendable, Equatable {
    package let volume: String
    package let path: String
    package let identity: FileIdentity?

    let sensitive: Bool
    var pathKey: String { Self.key(path, sensitive: sensitive) }

    static func key(_ path: String, sensitive: Bool) -> String {
        (sensitive ? path : path.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")))
            .precomposedStringWithCanonicalMapping
    }

    package init(url: URL) throws {
        guard let result = FileProbe.run(nil, { Result { try FavoriteLocation(unchecked: url) } }) else {
            throw LibraryError("文件暂时不可用，请稍后重试。")
        }
        self = try result.get()
    }

    private init(unchecked url: URL) throws {
        let real = url.resolvingSymlinksInPath()
        var info = stat()
        guard lstat(real.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let mount = try MountedVolume(real)
        volume = mount.key
        sensitive = mount.sensitive
        path = try mount.relative(real)
        identity = mount.stable && info.st_birthtimespec.tv_sec > 0 ? FileIdentity(info) : nil
    }

    init(volume: String, path: String, identity: FileIdentity?) {
        self.sensitive = true
        self.volume = VolumeKey.canonical(volume)
        self.path = path
        self.identity = identity
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.volume == rhs.volume && lhs.path == rhs.path && lhs.identity == rhs.identity
    }

    enum Observation: Sendable {
        case available(ScannedFile, FileIdentity?), missing, unavailable(String)
    }

    func observe(_ lookup: inout VolumeLookup, policy: ReplacementPolicy, flag: CancellationFlag) -> Observation {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." })
        else { return .unavailable("路径无效") }
        guard let mount = lookup.mounted(volume, flag: flag),
              let root = lookup.resolve(volume, relative: path, flag: flag) else {
            return .unavailable(lookup.uncertain ? "暂时不可用" : "卷离线")
        }
        let url = root.appendingPathComponent(path, isDirectory: false)
        if let base = lookup.verificationRoot, !url.path.hasPrefix(base.path + "/") { return .unavailable("超出验证范围") }
        guard let observation = FileProbe.run(flag, { inspect(url, root: root, mount: mount, policy: policy) }) else {
            lookup.markTimeout(volume)
            return .unavailable("暂时不可用")
        }
        return observation
    }

    static func failure(_ code: Int32) -> Observation {
        .unavailable(code == EPERM || code == EACCES ? "无权限" : "暂时不可用")
    }

    // 远程或弱身份卷需要在同一挂载的可读父目录中确认旧名称确实消失。
    static func confirmedRemoteAbsence(_ name: String, code: Int32, names: [String]?, sameMount: Bool) -> Bool {
        guard code == ENOENT, sameMount, let names else { return false }
        return !names.contains(name)
    }

    private func confirmMissing(_ url: URL, mount: MountedVolume, code: Int32) -> Observation {
        guard code == ENOENT || code == ENOTDIR else { return Self.failure(code) }
        var parent = url.deletingLastPathComponent()
        var info = stat()
        if mount.network || mount.weak {
            guard code == ENOENT, (try? MountedVolume(parent))?.key == volume,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path),
                  Self.confirmedRemoteAbsence(url.lastPathComponent, code: code, names: names,
                                              sameMount: (try? MountedVolume(parent))?.key == volume) else {
                return .unavailable("暂时不可用")
            }
        } else {
            while lstat(parent.path, &info) != 0 {
                guard errno == ENOENT, parent.path != "/" else { return .unavailable("暂时不可用") }
                parent.deleteLastPathComponent()
            }
            guard (try? MountedVolume(parent))?.key == volume else { return .unavailable("卷离线") }
        }
        return .missing
    }

    private func inspect(_ url: URL, root: URL, mount: MountedVolume, policy: ReplacementPolicy) -> Observation {
        var info = stat()
        var ancestor = root
        for part in path.split(separator: "/").dropLast() {
            ancestor.appendPathComponent(String(part), isDirectory: true)
            guard lstat(ancestor.path, &info) == 0 else { return confirmMissing(url, mount: mount, code: errno) }
            if info.st_mode & S_IFMT == S_IFLNK { return .unavailable("祖先目录为符号链接") }
        }
        guard lstat(url.path, &info) == 0 else { return confirmMissing(url, mount: mount, code: errno) }
        if info.st_mode & S_IFMT == S_IFLNK {
            guard (try? MountedVolume(url.deletingLastPathComponent()))?.key == volume else { return .unavailable("暂时不可用") }
            return .missing
        }
        do {
            let current = try MountedVolume(url)
            guard current.key == volume else { return .unavailable("卷离线") }
            let actual = try current.relative(url.resolvingSymlinksInPath())
            if actual != path {
                guard !current.sensitive, Self.key(actual, sensitive: false) == Self.key(path, sensitive: false)
                else { return .unavailable("路径已改变") }
                if current.network {
                    var folder = root
                    for (old, new) in zip(path.split(separator: "/"), actual.split(separator: "/")) {
                        if old != new {
                            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                            guard names.contains(String(new)), !names.contains(String(old)) else { return .unavailable("暂时不可用") }
                            break
                        }
                        folder.appendPathComponent(String(old), isDirectory: true)
                    }
                }
                return .missing
            }
            let properties = try url.resourceValues(forKeys: [.isPackageKey, .fileSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey])
            guard info.st_mode & S_IFMT == S_IFREG || properties.isPackage == true else { return .unavailable("类型已改变") }
            if access(url.path, R_OK) != 0 { return Self.failure(errno) }
            let observed = current.stable && info.st_birthtimespec.tv_sec > 0 ? FileIdentity(info) : nil
            guard policy.retains(identity, observed) else { return .missing }
            let name = url.lastPathComponent
            let file = ScannedFile(url: url, relativePath: url.path, name: name,
                kind: properties.isPackage == true ? .other : FileKind.of(fileName: name),
                byteSize: properties.fileSize.map(Int64.init), modified: properties.contentModificationDate,
                placeholder: CloudFile.check(url, flags: info.st_flags), identity: ScannedFile.fingerprint(info),
                allocated: properties.isPackage == true ? nil : properties.fileAllocatedSize.map(Int64.init))
            return .available(file, observed)
        } catch { return .unavailable(isDenied(error) ? "无权限" : "暂时不可用") }
    }
}
