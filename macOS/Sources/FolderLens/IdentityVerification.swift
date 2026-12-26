import Foundation
import FolderLensCore

extension VerificationRunner {
    nonisolated static func command(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let log = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw VerificationError("\(path) \(process.terminationStatus) " + String(decoding: log, as: UTF8.self))
        }
    }

    nonisolated static func measureIdentity(_ db: UserLibrary) throws -> [[String: String]] {
        let fm = FileManager.default
        let root = db.directory.appendingPathComponent("operations", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        var records: [[String: String]] = []
        func birth(_ id: FileIdentity) -> String {
            String(format: "%ld.%09ld", id.birthSeconds, id.birthNanos)
        }
        for name in ["replaceItemAt", "rsync", "rsync-inplace", "delete-insert", "rename", "move",
                     "swap", "delete", "copy", "new-copy"] {
            let group = try db.create(name)
            let original = root.appendingPathComponent(name + ".txt")
            let second = root.appendingPathComponent(name + "-second.txt")
            let moved = other.appendingPathComponent(original.lastPathComponent)
            try Data("original".utf8).write(to: original)
            try Data("new content".utf8).write(to: second)
            try db.change([original], groups: [group], removing: false)
            guard let saved = try db.members(group).first?.location, let before = saved.identity,
                  !saved.path.hasPrefix("/") else { throw VerificationError("无稳定身份或路径无效") }
            Thread.sleep(forTimeInterval: 0.015)
            var destination: URL? = original
            switch name {
            case "replaceItemAt": _ = try fm.replaceItemAt(original, withItemAt: second)
            case "rsync", "rsync-inplace":
                let args = name == "rsync" ? [String]() : ["--inplace"]
                try command("/usr/bin/rsync", args + [second.path, original.path])
            case "delete-insert":
                try fm.removeItem(at: original)
                try fm.moveItem(at: second, to: original)
            case "rename", "move":
                destination = name == "rename" ? root.appendingPathComponent("renamed.txt") : moved
                try command("/bin/mv", [original.path, destination!.path])
            case "swap":
                try fm.moveItem(at: original, to: moved)
                try fm.moveItem(at: second, to: original)
                try fm.moveItem(at: moved, to: second)
            case "delete":
                try fm.removeItem(at: original)
                destination = nil
            case "copy": try fm.copyItem(at: original, to: moved)
            default: try fm.copyItem(at: second, to: moved)
            }
            let target = try destination.map { try FavoriteLocation(url: $0) }
            let after = target?.identity
            let same = saved.path == target?.path && saved.volume == target?.volume
            let byPath = same && ReplacementPolicy.sameLocation.retains(before, after)
            let strict = same && ReplacementPolicy.sameIdentity.retains(before, after)
            let expected = !["rename", "move", "delete"].contains(name)
            guard byPath == expected, strict == (same && before == after) else { throw VerificationError(name) }
            if ["replaceItemAt", "rsync", "rsync-inplace", "delete-insert", "swap"].contains(name) {
                guard try Data(contentsOf: original) == Data("new content".utf8) else { throw VerificationError("内容未替换") }
            }
            if name == "rsync-inplace" && after?.inode != before.inode { throw VerificationError("原位写入更换了 inode") }
            if name == "swap" || name == "copy" || name == "new-copy" {
                let extra = name == "swap" ? second : moved
                guard try db.memberships(extra).isEmpty else { throw VerificationError("新位置继承了收藏") }
            }
            try db.verify(group: group, flag: CancellationFlag()) { _, _ in }
            let links = try db.members(group)
            let kept = ReplacementPolicy.current == .sameLocation ? byPath : strict
            guard links.count == (kept ? 1 : 0), !kept || links.first?.location == target else {
                throw VerificationError("核验错误 \(name)")
            }
            var row = ["operation": name, "beforePath": saved.path, "afterPath": target?.path ?? "—",
                       "beforeInode": String(before.inode), "afterInode": after.map { String($0.inode) } ?? "—",
                       "beforeBirth": birth(before), "afterBirth": after.map(birth) ?? "—",
                       "sameLocation": byPath ? "保留" : "移除", "sameIdentity": strict ? "保留" : "移除",
                       "actual": kept ? "保留" : "移除"]
            if ["swap", "copy", "new-copy"].contains(name) {
                let extra = try FavoriteLocation(url: name == "swap" ? second : moved)
                row["otherPath"] = extra.path
                row["otherInode"] = extra.identity.map { String($0.inode) }
                row["otherBirth"] = extra.identity.map(birth)
            }
            records.append(row)
        }
        return records
    }

    nonisolated static func pathCases(_ db: UserLibrary) throws -> (URL, String, String) {
        let fm = FileManager.default
        let base = db.directory.appendingPathComponent("path-cases", isDirectory: true)
        let parent = base.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let id = try db.create("路径")
        let original = parent.appendingPathComponent("photo.txt")
        let changed = parent.appendingPathComponent("PHOTO.txt")
        try Data([1]).write(to: original)
        func checkRemoved() throws {
            try db.verify(group: id, flag: CancellationFlag()) { _, _ in }
            guard try db.members(id).isEmpty else { throw VerificationError("只改大小写或替换为链接后收藏残留") }
        }
        try db.change([original], groups: [id], removing: false)
        try fm.moveItem(at: original, to: changed)
        let resolved = original.resolvingSymlinksInPath().lastPathComponent
        try checkRemoved()
        try db.change([changed], groups: [id], removing: false)
        let lower = base.appendingPathComponent("folder", isDirectory: true)
        try fm.moveItem(at: parent, to: lower)
        try checkRemoved()
        let actual = lower.appendingPathComponent("PHOTO.txt")
        try db.change([actual], groups: [id], removing: false)
        try fm.moveItem(at: actual, to: lower.appendingPathComponent("photo.txt"))
        try db.change([lower.appendingPathComponent("photo.txt")], groups: [id], removing: false)
        guard try db.members(id).count == 1 else { throw VerificationError("大小写重复收藏") }
        let link = lower.appendingPathComponent("photo.txt")
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: base)
        try checkRemoved()
        let nfd = lower.appendingPathComponent("Cafe\u{301}.txt")
        let nfc = lower.appendingPathComponent("Café.txt")
        try Data([1]).write(to: nfd)
        try db.change([nfd], groups: [id], removing: false)
        guard try db.memberships(nfc) == [id] else { throw VerificationError("NFC 星标丢失") }
        try Data([2]).write(to: nfc, options: .atomic)
        try db.verify(group: id, flag: CancellationFlag()) { _, _ in }
        guard try db.memberships(nfd) == [id] else { throw VerificationError("NFD 替换后丢失") }
        try db.change([nfc], groups: [id], removing: false)
        guard try db.members(id).count == 1 else { throw VerificationError("NFC 重复收藏") }
        let locked = base.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        let inaccessible = locked.appendingPathComponent("hidden.txt")
        let deleted = lower.appendingPathComponent("removed.txt")
        for file in [inaccessible, deleted] {
            try Data([3]).write(to: file)
            try db.change([file], groups: [id], removing: false)
            try fm.removeItem(at: file)
        }
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        return (base, id, resolved)
    }

    nonisolated static func exfat(_ db: UserLibrary, seed: Bool, weak: Bool) throws -> String {
        let fm = FileManager.default
        let image = db.directory.appendingPathComponent("mobile.dmg")
        let point = db.directory.appendingPathComponent(seed ? "share" : "share-1", isDirectory: true)
        if weak { MountedVolume.simulatedMissingUUID.withLock { $0 = point.path } }
        defer { MountedVolume.simulatedMissingUUID.withLock { $0 = nil } }
        if seed {
            try command("/usr/bin/hdiutil", ["create", "-size", "128m", "-fs", "ExFAT", "-volname", "LENS", image.path])
        }
        try fm.createDirectory(at: point, withIntermediateDirectories: true)
        try command("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", point.path, image.path])
        var mounted = true
        defer { if mounted { try? command("/usr/bin/hdiutil", ["detach", point.path]) } }
        let url = point.appendingPathComponent("example.txt")
        if seed {
            try Data([8]).write(to: url)
            let id = try db.create("移动卷")
            try db.change([url], groups: [id], removing: false)
        }
        guard let id = try db.contents().groups.first?.id, let link = try db.members(id).first,
              link.location.identity == nil, link.location.path == "example.txt",
              seed || link.issue == "卷离线" else { throw VerificationError("重启后身份或离线状态错误") }
        var files = [ScannedFile]()
        try db.verify(group: id, flag: CancellationFlag()) { files += $0; _ = $1 }
        guard files.map(\.url.path) == [url.path], try db.contents().unresolved.isEmpty else {
            throw VerificationError("挂载点改变后未恢复")
        }
        try command("/usr/bin/hdiutil", ["detach", point.path])
        mounted = false
        try db.verify(group: id, flag: CancellationFlag()) { _, _ in }
        guard try db.members(id).first?.issue == "卷离线" else { throw VerificationError("卸载后丢失收藏") }
        if !seed { try fm.removeItem(at: image) }
        return link.location.volume
    }

    nonisolated static func disk(_ db: UserLibrary) throws -> String {
        let image = db.directory.appendingPathComponent("offline.dmg")
        var point = db.directory.appendingPathComponent("disk", isDirectory: true)
        let fm = FileManager.default
        try command("/usr/bin/hdiutil", ["create", "-size", "64m", "-fs", "APFS", "-volname", "LensTest", image.path])
        var mounted = false
        func attach() throws {
            try fm.createDirectory(at: point, withIntermediateDirectories: true)
            try command("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", point.path, image.path])
            mounted = true
        }
        func detach() throws {
            try command("/usr/bin/hdiutil", ["detach", point.path])
            mounted = false
        }
        defer {
            if mounted { try? detach() }
            if !mounted { try? fm.removeItem(at: image) }
        }
        try attach()
        let file = point.appendingPathComponent("member.txt")
        try Data([1]).write(to: file)
        let id = try db.create("离线")
        try db.change([file], groups: [id], removing: false)
        let saved = try FavoriteLocation(url: file)
        try detach()
        try db.verify(group: id, flag: CancellationFlag()) { files, _ in
            if !files.isEmpty { throw VerificationError("离线仍可读") }
        }
        guard try db.members(id).first?.issue == "卷离线", try db.contents().unresolved.count == 1 else {
            throw VerificationError("离线时收藏未保留或未标明状态")
        }
        point = db.directory.appendingPathComponent("disk 1", isDirectory: true)
        try attach()
        var found: [ScannedFile] = []
        try db.verify(group: id, flag: CancellationFlag()) { files, _ in found += files }
        guard found.map(\.url.path) == [point.appendingPathComponent("member.txt").path], found.first?.url.path != file.path, try db.members(id).first?.location == saved,
              try db.contents().unresolved.isEmpty else { throw VerificationError("重新挂载未恢复") }
        try detach()
        try fm.removeItem(at: image)
        return saved.volume
    }
}
