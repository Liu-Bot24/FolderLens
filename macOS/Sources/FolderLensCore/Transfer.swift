import Foundation

/// 原版剪切粘贴、移动到…与拖入文件（ShellFileOperations）的拷贝和移动。
/// 不覆盖已有项目：拷贝先写入目标文件夹中的临时名称，完成后再排他地改为正式名称。
package enum TransferAction: Sendable, Equatable {
    case copy, move
    package var verb: String { self == .copy ? "拷贝" : "移动" }
}

/// 目标文件夹已有同名项目时的处理方式。替换会把原有项目移到废纸篓。
package enum ConflictPolicy: Sendable, Equatable { case keepBoth, skip, replace }

package struct TransferItem: Sendable {
    package let source: URL
    package let name: String
    package let directory: Bool
    /// 源与目标文件夹在同一卷上，移动只需改名。
    package var sameVolume: Bool
    /// 需要写入的数据量；同一卷上的移动为 0。
    package var bytes: Int64
    /// 开始前目标文件夹已有同名的其他项目。
    package var conflict: Bool
    /// 源已在目标文件夹中：拷贝时自动编号，移动时跳过。
    package let sameFolder: Bool
    /// 目标中的同名项目是源所在的上层文件夹，替换会连同源一起移走，只能保留两者。
    package var encloses = false
    /// 来自列表选区时的文件身份，操作前再次核对。
    package let identity: String?
}

package struct TransferPlan: Sendable {
    package let action: TransferAction
    package let destination: URL
    package var items: [TransferItem] = []
    /// 开始前已排除的项目及原因。
    package var problems: [String] = []
    package var bytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    package var conflicts: [TransferItem] { items.filter(\.conflict) }
}

package struct TransferStatus: Sendable, Equatable {
    package var done = 0
    package var total = 0
    package var bytes: Int64 = 0
    package var totalBytes: Int64 = 0
    package var name = ""
    package init(total: Int = 0, totalBytes: Int64 = 0) {
        self.total = total
        self.totalBytes = totalBytes
    }
}

package struct TransferResult: Sendable {
    package var completed: [(source: URL, target: URL, directory: Bool)] = []
    package var skipped = 0
    package var failures: [String] = []
    /// 目标已生成但原项目未能移除的移动。
    package var retained: [String] = []
    package var cancelled = false
    package init() {}
}

package enum Transfer {
    package static let maximumItems = 10_000
    static let temporaryPrefix = ".FolderLens-"

    package static func describe(_ code: Int32) -> String {
        switch code {
        case EACCES, EPERM: "没有权限"
        case EROFS: "磁盘只读"
        case ENOSPC, EDQUOT: "磁盘空间不足"
        case ENAMETOOLONG: "名称过长"
        case ENOENT: "项目已不存在"
        case EEXIST: "已存在同名项目"
        case ENOTDIR, EISDIR: "目标类型不符"
        case EBUSY: "项目正在使用"
        default: "错误 \(code)"
        }
    }

    private static func device(_ path: String) -> stat? {
        var info = stat()
        return stat(path, &info) == 0 ? info : nil
    }

    /// 核对来源、目标和同名项目，统计需要写入的数据量。不读取任何文件内容。
    package static func plan(_ sources: [URL], identities: [String: String] = [:], into destination: URL,
                             action: TransferAction, cancelled: () -> Bool) throws -> TransferPlan {
        guard sources.count <= maximumItems else {
            throw LibraryError("一次最多处理 \(maximumItems.formatted()) 个项目，请分批操作，或在访达中操作整个文件夹。")
        }
        let target = destination.standardizedFileURL
        guard let folder = device(target.path), folder.st_mode & S_IFMT == S_IFDIR else {
            throw LibraryError("目标文件夹不存在或无法访问。")
        }
        // 目标文件夹及其各级上层文件夹，用于排除把文件夹放进它自身之中。
        var ancestors = Set<[UInt64]>()
        var walk = target.resolvingSymlinksInPath()
        while true {
            if let info = device(walk.path) { ancestors.insert([UInt64(info.st_dev), info.st_ino]) }
            if walk.path == "/" { break }
            walk.deleteLastPathComponent()
        }
        var plan = TransferPlan(action: action, destination: target)
        var seen = Set<String>()
        for url in sources {
            if cancelled() { throw CancellationError() }
            let source = url.standardizedFileURL
            guard seen.insert(source.path).inserted else { continue }
            let name = source.lastPathComponent
            var info = stat()
            guard source.path != "/", lstat(source.path, &info) == 0 else {
                plan.problems.append("“\(name)”：" + (errno == EACCES || errno == EPERM ? "没有权限访问" : "已不存在"))
                continue
            }
            if let expected = identities[source.path], ScannedFile.fingerprint(info) != expected {
                plan.problems.append("“\(name)”：身份已变化，请重新选择")
                continue
            }
            let directory = info.st_mode & S_IFMT == S_IFDIR
            let parent = device(source.deletingLastPathComponent().path)
            if directory, ancestors.contains([UInt64(info.st_dev), info.st_ino]) {
                plan.problems.append("“\(name)”：不能放进它自身之中")
                continue
            }
            if directory, let parent, parent.st_dev != info.st_dev, action == .move {
                plan.problems.append("“\(name)”是磁盘或卷，不能移动")
                continue
            }
            let sameFolder = parent.map { $0.st_dev == folder.st_dev && $0.st_ino == folder.st_ino } ?? false
            let sameVolume = info.st_dev == folder.st_dev
            var bytes: Int64 = 0
            if action == .copy || !sameVolume {
                if directory {
                    let measured = try measure(source, cancelled: cancelled)
                    if measured.dataless {
                        plan.problems.append("“\(name)”中有云端尚未下载的文件，请先下载后再操作")
                        continue
                    }
                    bytes = measured.bytes
                } else {
                    if info.st_mode & S_IFMT == S_IFREG, CloudFile.check(source, flags: info.st_flags) {
                        plan.problems.append("“\(name)”在云端尚未下载，请先下载后再操作")
                        continue
                    }
                    bytes = info.st_mode & S_IFMT == S_IFREG ? Int64(info.st_size) : 0
                }
            }
            var existing = stat()
            let conflict = !sameFolder && lstat(target.appendingPathComponent(name).path, &existing) == 0
            var encloses = false
            if conflict, existing.st_mode & S_IFMT == S_IFDIR {
                var up = source.deletingLastPathComponent()
                while up.path != "/" {
                    if let info = device(up.path), info.st_dev == existing.st_dev, info.st_ino == existing.st_ino {
                        encloses = true
                        break
                    }
                    up.deleteLastPathComponent()
                }
            }
            plan.items.append(TransferItem(source: source, name: name, directory: directory, sameVolume: sameVolume,
                                           bytes: bytes, conflict: conflict, sameFolder: sameFolder,
                                           encloses: encloses, identity: identities[source.path]))
        }
        return plan
    }

    private static func measure(_ url: URL, cancelled: () -> Bool) throws -> (bytes: Int64, dataless: Bool) {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [],
                                                          errorHandler: { _, _ in true }) else { return (0, false) }
        var total: Int64 = 0
        var count = 0
        for case let item as URL in walker {
            count += 1
            if count % 256 == 0, cancelled() { throw CancellationError() }
            var info = stat()
            guard lstat(item.path, &info) == 0 else { continue }
            if info.st_flags & UInt32(SF_DATALESS) != 0 { return (total, true) }
            if info.st_mode & S_IFMT == S_IFREG { total += Int64(info.st_size) }
        }
        return (total, false)
    }

    /// 在文件夹中找一个未使用的名称：“名称 2.扩展名”、“名称 3.扩展名”……
    package static func available(_ name: String, in folder: URL, directory: Bool) -> String? {
        let text = name as NSString
        let ext = directory ? "" : text.pathExtension
        let stem = ext.isEmpty ? name : text.deletingPathExtension
        for number in 2...9999 {
            let candidate = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            var info = stat()
            if lstat(folder.appendingPathComponent(candidate).path, &info) != 0 && errno == ENOENT { return candidate }
        }
        return nil
    }

    /// 不覆盖的改名。文件系统不支持排他改名时先核对目标不存在。
    package static func exclusiveRename(_ from: URL, _ to: URL) -> Int32 {
        if renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { return code }
        var info = stat()
        guard lstat(to.path, &info) != 0, errno == ENOENT else { return EEXIST }
        return rename(from.path, to.path) == 0 ? 0 : errno
    }

    /// copyfile 回调的上下文，只在执行拷贝的线程上使用。
    private final class Copying {
        let flag: CancellationFlag
        let report: (Int64) -> Void
        var base: Int64 = 0
        var file: Int64 = 0
        var failed = false
        var stopped = false
        init(flag: CancellationFlag, report: @escaping (Int64) -> Void) {
            self.flag = flag
            self.report = report
        }
    }

    private static let callback: copyfile_callback_t = { what, stage, state, _, _, context in
        guard let context else { return COPYFILE_CONTINUE }
        let copying = Unmanaged<Copying>.fromOpaque(context).takeUnretainedValue()
        if copying.flag.isSet || copying.flag.abandoned {
            copying.stopped = true
            return COPYFILE_QUIT
        }
        // 任何一项出错都中止，避免把不完整的拷贝当成功并删除源项目。
        if stage == COPYFILE_ERR {
            copying.failed = true
            return COPYFILE_QUIT
        }
        if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_START {
            copying.base += copying.file
            copying.file = 0
        }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            if copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 {
                copying.file = Int64(copied)
                copying.report(copying.base + copying.file)
            }
        }
        return COPYFILE_CONTINUE
    }

    /// 拷贝到目标文件夹中的临时名称。失败或停止时移除临时项目；成功时返回临时位置。
    private static func copy(_ source: URL, into folder: URL, flag: CancellationFlag,
                             report: @escaping (Int64) -> Void) -> Result<URL, TransferError> {
        let temporary = folder.appendingPathComponent(temporaryPrefix + UUID().uuidString + ".tmp")
        let copying = Copying(flag: flag, report: report)
        guard let state = copyfile_state_alloc() else { return .failure(.failed(ENOMEM)) }
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        let context = Unmanaged.passRetained(copying)
        defer { context.release() }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context.toOpaque())
        let flags = copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC)
        errno = 0
        let status = copyfile(source.path, temporary.path, state, flags)
        let code = errno
        if status == 0 && !copying.failed && !copying.stopped { return .success(temporary) }
        try? FileManager.default.removeItem(at: temporary)
        if copying.stopped { return .failure(.cancelled) }
        return .failure(.failed(code == 0 || code == ECANCELED ? EIO : code))
    }

    package enum TransferError: Error, Sendable {
        case cancelled
        case failed(Int32)
    }

    /// 依次执行。每一项开始前再核对来源；停止后保留已完成的项目。
    package static func run(_ plan: TransferPlan, policy: ConflictPolicy, flag: CancellationFlag,
                            progress: @escaping @Sendable (TransferStatus) -> Void) -> TransferResult {
        var result = TransferResult()
        var status = TransferStatus(total: plan.items.count, totalBytes: plan.bytes)
        var lastReport: UInt64 = 0
        func send(_ force: Bool = false) {
            let now = DispatchTime.now().uptimeNanoseconds
            if force || now - lastReport > 100_000_000 {
                lastReport = now
                progress(status)
            }
        }
        let folder = plan.destination
        var finishedBytes: Int64 = 0
        for item in plan.items {
            if flag.isSet || flag.abandoned { result.cancelled = true; break }
            status.name = item.name
            status.bytes = finishedBytes
            send(true)
            defer {
                finishedBytes += item.bytes
                status.done += 1
                status.bytes = finishedBytes
            }
            if item.sameFolder && plan.action == .move { result.skipped += 1; continue }
            var before = stat()
            guard lstat(item.source.path, &before) == 0 else {
                result.failures.append("“\(item.name)”：项目已不存在")
                continue
            }
            if let identity = item.identity, ScannedFile.fingerprint(before) != identity {
                result.failures.append("“\(item.name)”：身份已变化，未操作")
                continue
            }
            var name = item.name
            if item.conflict {
                switch item.encloses && policy == .replace ? .keepBoth : policy {
                case .skip:
                    result.skipped += 1
                    continue
                case .replace:
                    do { try FileManager.default.trashItem(at: folder.appendingPathComponent(name), resultingItemURL: nil) }
                    catch {
                        result.failures.append("“\(item.name)”：无法将原有项目移到废纸篓，未替换")
                        continue
                    }
                case .keepBoth:
                    guard let free = available(name, in: folder, directory: item.directory) else {
                        result.failures.append("“\(item.name)”：找不到可用的名称")
                        continue
                    }
                    name = free
                }
            } else if item.sameFolder {
                guard let free = available(name, in: folder, directory: item.directory) else {
                    result.failures.append("“\(item.name)”：找不到可用的名称")
                    continue
                }
                name = free
            }
            var target = folder.appendingPathComponent(name, isDirectory: item.directory)
            /// 正式名称被本批其他项目或其他应用占用时保留两者。
            func place(_ from: URL) -> Int32 {
                var code = exclusiveRename(from, target)
                if code == EEXIST, let free = available(name, in: folder, directory: item.directory) {
                    target = folder.appendingPathComponent(free, isDirectory: item.directory)
                    code = exclusiveRename(from, target)
                }
                return code
            }
            if plan.action == .move && item.sameVolume {
                let code = place(item.source)
                if code == 0 {
                    result.completed.append((item.source, target, item.directory))
                    continue
                }
                if code != EXDEV {
                    result.failures.append("“\(item.name)”：" + describe(code))
                    continue
                }
            }
            let base = finishedBytes
            let copied = copy(item.source, into: folder, flag: flag) { bytes in
                status.bytes = base + min(bytes, item.bytes)
                send()
            }
            switch copied {
            case .failure(.cancelled):
                result.cancelled = true
            case .failure(.failed(let code)):
                result.failures.append("“\(item.name)”：" + describe(code))
            case .success(let temporary):
                let code = place(temporary)
                guard code == 0 else {
                    try? FileManager.default.removeItem(at: temporary)
                    result.failures.append("“\(item.name)”：" + describe(code))
                    continue
                }
                result.completed.append((item.source, target, item.directory))
                guard plan.action == .move else { continue }
                // 跨卷移动：确认原文件在拷贝期间未变，再移除原项目。
                var after = stat()
                let unchanged = lstat(item.source.path, &after) == 0 && after.st_ino == before.st_ino
                    && after.st_dev == before.st_dev && (item.directory || (after.st_size == before.st_size
                    && after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec
                    && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec))
                if !unchanged { result.retained.append(item.name); continue }
                do { try FileManager.default.removeItem(at: item.source) }
                catch { result.retained.append(item.name) }
            }
            if result.cancelled { break }
        }
        send(true)
        return result
    }
}
