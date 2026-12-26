import Foundation
import Synchronization

/// One file found under the scanned root.
public struct ScannedFile: Sendable, Hashable {
    public let url: URL
    /// Path relative to the root, using "/" separators, including the file name.
    public let relativePath: String
    public let name: String
    public internal(set) var kind: FileKind
    /// Logical size in bytes; nil when the file system did not report it.
    public let byteSize: Int64?
    public let modified: Date?
    package let identity: String?
    // 仅在收藏夹核验入库时使用。相同成员的绝对路径可能随挂载点变化。
    package var favoriteID: Int64?
    package static func fingerprint(_ info:stat) -> String? {
        info.st_ino == 0 ? nil : "\(info.st_dev)/\(info.st_ino)"
    }
    public var placeholder: Bool
    /// 原版“占用空间”：文件在磁盘上实际分配的字节数；文件系统不报告时为 nil。
    public let allocatedSize: Int64?

    package init(url: URL, relativePath: String, name: String, kind: FileKind, byteSize: Int64?,
                 modified: Date?, placeholder: Bool = false, identity: String? = nil, allocated: Int64? = nil) {
        self.identity = identity
        self.allocatedSize = allocated
        self.url = url
        self.relativePath = relativePath
        self.name = name
        self.kind = kind
        self.byteSize = byteSize
        self.modified = modified
        self.placeholder = placeholder
    }

    /// Relative directory of the file ("" for files directly in the root).
    public var relativeDirectory: String {
        guard let slash = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slash])
    }
}

public struct ScanSummary: Sendable, Equatable {
    package var inspected = Set<String>()
    package var changedParents = Set<String>()
    package var fullRecheck = false
    public var files = 0
    public var directories = 0
    package var unavailable: [String: Int] = [:]
    public var failedDirectories = 0
    public var denied = Set<String>()
    public var errors = Set<String>()
    public var rootFailure: String?
    public var skippedLinks = 0
    /// Subdirectories on another volume, not entered.
    public var skippedMountPoints = 0
    /// 按“不扫描的文件夹”跳过的文件夹数。
    public var skippedFolders = 0
    public var cancelled = false
    public init() {}
}

/// A thread-safe one-way flag.
public final class CancellationFlag: Sendable {
    private let value = Atomic<UInt8>(0)
    private let additionallyAbandoned: (@Sendable () -> Bool)?
    private let scan: CancellationFlag?
    public init() { additionallyAbandoned = nil; scan = nil }
    init(scan: CancellationFlag? = nil, alsoAbandoned: @escaping @Sendable () -> Bool) {
        self.scan = scan
        additionallyAbandoned = alsoAbandoned
    }
    public var isSet: Bool { value.load(ordering: .acquiring) != 0 || scan?.isSet == true }
    public var abandoned: Bool { value.load(ordering: .acquiring) == 2 || additionallyAbandoned?() == true }
    public func set() { _ = value.compareExchange(expected: 0, desired: 1, ordering: .acquiringAndReleasing) }
    public func abandon() { value.store(2, ordering: .releasing) }
}

public enum ScanEvent: Sendable {
    /// Newly found files, in discovery order.
    case files([ScannedFile])
    /// A directory below the root could not be listed. Its contents are unknown, not empty.
    case directoryFailed(relativePath: String, message: String)
    case finished(ScanSummary)
}

/// Recursively lists a root folder breadth-first on a dedicated thread, so blocking
/// file-system calls never run on the main thread or the Swift concurrency pool.
///
/// Rules: hidden files are skipped unless `hidden` is set (the system's own volume
/// stores such as .Spotlight-V100 stay skipped); symbolic links are not followed (a link is not
/// listed); packages such as `.app` bundles are listed as single files, not entered;
/// directories on a different volume than the root (mount points) are not entered.
/// Within a directory, entries are ordered with Finder's natural comparison.
public enum DirectoryScanner {
    public static func scan(
        root: URL,
        batchSize: Int = 256,
        flushInterval: Duration = .milliseconds(100)
    ) -> AsyncStream<ScanEvent> {
        let cancelled = CancellationFlag()
        return AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let thread = Thread {
                run(root: root.standardizedFileURL, batchSize: batchSize, flushInterval: flushInterval,
                    isCancelled: { cancelled.isSet },
                    emit: { continuation.yield($0) })
                continuation.finish()
            }
            thread.name = "FolderLens.DirectoryScanner"
            thread.qualityOfService = .userInitiated
            continuation.onTermination = { _ in cancelled.set() }
            thread.start()
        }
    }

    private static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isRegularFileKey,
        .fileSizeKey, .fileAllocatedSizeKey, .contentModificationDateKey, .volumeIdentifierKey, .isUbiquitousItemKey,
    ]

    /// The volume a URL lives on, or nil when the file system does not say.
    package static func volumeIdentifier(_ url: URL) -> AnyHashable? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject).map(AnyHashable.init)
    }

    /// 显示隐藏文件时仍不进入的系统卷数据目录：内容不是用户文件，而且通常无权读取。
    package static let systemStores: Set<String> = [".Spotlight-V100", ".fseventsd", ".Trashes", ".DocumentRevisions-V100",
                                                   ".TemporaryItems", ".MobileBackups", ".PKInstallSandboxManager",
                                                   ".PKInstallSandboxManager-SystemSoftware", ".vol", ".file"]

    // 事件路径不可信。逐层检查，禁止通过链接、包、挂载点进入监听范围之外。
    package static func checkedDirectory(root: URL, relative: String, excluding: URL? = nil, scope: ScanScope = ScanScope()) throws -> URL? {
        let base = root.resolvingSymlinksInPath()
        var url = base
        let volume = volumeIdentifier(base)
        guard !scope.excludes(relative) else { return nil }
        let hidden = scope.hidden
        for part in relative.split(separator: "/") {
            url.appendPathComponent(String(part), isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard info.st_mode & S_IFMT == S_IFDIR, url != excluding,
                  let volume, volumeIdentifier(url) == volume else { return nil }
            let v = try url.resourceValues(forKeys: [.isHiddenKey, .isPackageKey])
            guard hidden || v.isHidden != true, v.isPackage != true else { return nil }
        }
        return url
    }

    package static func run(
        root: URL, batchSize: Int, flushInterval: Duration,
        isCancelled: () -> Bool, emit: (ScanEvent) -> Void,
        volumeOf: (URL) -> AnyHashable? = volumeIdentifier,
        completed: (String) -> Void = { _ in },
        sortEntries: Bool = true, excluding: URL? = nil, profile: ScanProfile? = nil,
        abandoned: () -> Bool = { false }, pulse: () -> Void = {},
        changes: DirectoryChanges? = nil, inventory: DirectoryInventory? = nil,
        traversing: (@Sendable () -> Void)? = nil, scope: ScanScope = ScanScope()
    ) {
        let hidden = scope.hidden
        var summary = ScanSummary()
        // Directories on another volume (mount points such as /Volumes/* or
        // /System/Volumes/Data under /) are not entered: the scan stays on the root's volume.
        let root = root.resolvingSymlinksInPath()
        let rootVolume = volumeOf(root)
        var batch: [ScannedFile] = []
        batch.reserveCapacity(batchSize)
        var lastFlush = ContinuousClock.now
        let fm = FileManager.default
        let keySet = Set(keys).subtracting([.isUbiquitousItemKey])
        let localKeys = Array(keySet)

        func flush() {
            guard !batch.isEmpty, !abandoned() else { return }
            let start = profile?.tick()
            CloudFile.prefetch(&batch)
            profile?.add("cloud", since: start)
            emit(.files(batch))
            batch.removeAll(keepingCapacity: true)
            lastFlush = .now
        }

        func flushIfDue() {
            guard ContinuousClock.now - lastFlush >= flushInterval else { return }
            if batch.isEmpty {
                pulse()
                lastFlush = .now
            } else { flush() }
        }

        // Breadth-first queue of (directory URL, relative path).
        let partial = !scope.direct && (changes.map { !$0.full } ?? false)
        summary.fullRecheck = changes?.full == true
        var queue: [(URL, String, Bool)] = partial ? [] : [(root, "", true)]
        var scheduled = Set<String>()
        var head = 0
        func failure(_ relative: String, _ error: Error, listing: Bool = true) {
            summary.failedDirectories += 1
            if relative.isEmpty && listing {
                summary.rootFailure = isDenied(error) ? "无权限访问此文件夹" : error.localizedDescription
            }
            if isDenied(error) { summary.denied.insert(relative) }
            else { summary.errors.insert(relative) }
            emit(.directoryFailed(relativePath: relative, message: error.localizedDescription))
        }

        if partial, let changes, let inventory {
            for parent in changes.parents.sorted() {
                var path = inventory.parentToList(parent)
                do {
                    while true {
                        if let url = try checkedDirectory(root: root, relative: path, excluding: excluding, scope: scope) {
                            if scheduled.insert(path).inserted { queue.append((url, path, false)) }
                            break
                        }
                        guard !path.isEmpty else { break }
                        path = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
                    }
                } catch { failure(path, error) }
            }
        }
        var recursive = changes?.subtrees ?? []
        var signalled = false
        while head < queue.count {
            flushIfDue()
            if isCancelled() { summary.cancelled = true; break }
            let (directory, relative, deep) = queue[head]
            head += 1
            if head > 4096 { queue.removeFirst(head); head = 0 }

            if partial {
                do {
                    guard try checkedDirectory(root: root, relative: relative, excluding: excluding, scope: scope) != nil else { continue }
                } catch { failure(relative, error); continue }
                summary.inspected.insert(relative)
            }
            let recurse = deep || recursive.contains(relative)
            var listing = DirectoryInventory.Listing()
            var incomplete: Error?
            let errorBox = Mutex<Error?>(nil)
            // Foundation re-queries isUbiquitousItem even after enumerator
            // prefetch on local APFS. Prefetch this key once in our batch
            // instead. Keep full Foundation prefetch inside iCloud folders.
            let cloudStart = profile?.tick()
            let cloudFolder = fm.isUbiquitousItem(at: directory)
            profile?.add("cloud", since: cloudStart)
            let prefetch = cloudFolder ? keys : localKeys
            guard let stream = fm.enumerator(at: directory, includingPropertiesForKeys: prefetch,
                options: hidden ? [.skipsSubdirectoryDescendants] : [.skipsHiddenFiles, .skipsSubdirectoryDescendants],
                errorHandler: { _, error in
                    errorBox.withLock { $0 = error }
                    return false
                }) else {
                failure(relative, errorBox.withLock { $0 } ?? CocoaError(.fileReadUnknown))
                continue
            }

            let opened = profile?.tick()
            let flags = BulkFlags(directory)
            profile?.add("bulkFlags", since: opened)

            func visit(_ entry: URL) {
                defer { flushIfDue() }
                if !signalled, let traversing { signalled = true; traversing() }
                let name = entry.lastPathComponent
                let values: URLResourceValues
                var info = stat()
                do {
                    values = try entry.resourceValues(forKeys: keySet)
                    let bulkStart = profile?.tick()
                    let bulk = flags?.entry(name)
                    profile?.add("bulkFlags", since: bulkStart)
                    if let bulk {
                        info.st_flags = bulk.flags
                        info.st_dev = bulk.device
                        info.st_ino = bulk.inode
                    } else {
                        let start = profile?.tick()
                        let rc = lstat(entry.path, &info)
                        let code = errno
                        profile?.add("lstat", since: start)
                        guard rc == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
                    }
                } catch {
                    if incomplete == nil || isDenied(error) { incomplete = error }
                    return
                }
                let childRelative = relative.isEmpty ? name : relative + "/" + name
                if values.isSymbolicLink == true || info.st_mode & S_IFMT == S_IFLNK {
                    listing.links += 1
                    summary.skippedLinks += 1
                    return
                }
                if values.isDirectory == true && values.isPackage != true {
                    if entry == excluding { return }
                    if hidden && systemStores.contains(name) { return }
                    // 原版“不扫描的文件夹”：不读取这个文件夹及其子文件夹。
                    if scope.skip.contains(childRelative) {
                        summary.skippedFolders += 1
                        return
                    }
                    if let rootVolume, let volume = volumeOf(entry), volume != rootVolume {
                        listing.mounts += 1
                        summary.skippedMountPoints += 1
                        return
                    }
                    listing.children.insert(childRelative)
                    if scope.direct { return }
                    if !partial {
                        queue.append((entry, childRelative, true))
                    } else if recurse || recursive.contains(childRelative) || inventory?.contains(childRelative) != true {
                        recursive.insert(childRelative)
                        if scheduled.insert(childRelative).inserted { queue.append((entry, childRelative, true)) }
                    }
                    return
                }
                let placeholder = CloudFile.placeholder(flags: info.st_flags, status: nil)
                let file = ScannedFile(
                    url: entry,
                    relativePath: childRelative,
                    name: name,
                    kind: values.isPackage == true ? .other : FileKind.of(fileName: name),
                    byteSize: values.fileSize.map(Int64.init),
                    modified: values.contentModificationDate,
                    placeholder: placeholder, identity: ScannedFile.fingerprint(info),
                    allocated: values.isPackage == true ? nil : values.fileAllocatedSize.map(Int64.init))
                batch.append(file)
                summary.files += 1
                if batch.count >= batchSize { flush() }
            }

            // The standalone discovery API promises sorted directory batches.
            // The catalog sorts at write time and streams even a single huge folder.
            if sortEntries {
                let sorted = stream.compactMap { $0 as? URL }.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                for entry in sorted {
                    if isCancelled() { break }
                    visit(entry)
                }
            } else {
                var more = true
                while more && !isCancelled() {
                    autoreleasepool {
                        for _ in 0..<batchSize {
                            guard !isCancelled(), let entry = stream.nextObject() as? URL else {
                                more = false
                                break
                            }
                            visit(entry)
                        }
                    }
                }
            }
            flush()
            if let error = errorBox.withLock({ $0 }) {
                failure(relative, error)
            } else if let incomplete {
                failure(relative, incomplete, listing: false)
            } else if !isCancelled() {
                summary.directories += 1
                completed(relative)
                if let inventory, inventory.record(relative, listing, removed: completed), partial {
                    summary.changedParents.insert(relative)
                }
            }
        }
        flush()
        if isCancelled() { summary.cancelled = true }
        inventory?.finish(&summary)
        emit(.finished(summary))
    }
}

public func isDenied(_ error: Error) -> Bool {
    let e = error as NSError
    if e.domain == NSPOSIXErrorDomain { return e.code == EACCES || e.code == EPERM }
    if e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoPermissionError { return true }
    return (e.userInfo[NSUnderlyingErrorKey] as? Error).map(isDenied) ?? false
}

public enum CloudFile {
    public static func placeholder(flags: UInt32, status: URLUbiquitousItemDownloadingStatus?) -> Bool {
        flags & UInt32(SF_DATALESS) != 0 || status == .notDownloaded
    }

    static func prefetch(_ batch: inout [ScannedFile]) {
        let files = batch
        let matches = Mutex<[Int]>([])
        let workers = min(4, (files.count + 31) / 32)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            autoreleasepool {
                var found: [Int] = []
                let lower = worker * files.count / workers
                let upper = (worker + 1) * files.count / workers
                for i in lower..<upper where !files[i].placeholder {
                    if check(files[i].url, flags: 0) { found.append(i) }
                }
                matches.withLock { $0 += found }
            }
        }
        matches.withLock { for index in $0 { batch[index].placeholder = true } }
    }

    package static func check(_ url: URL, flags: UInt32) -> Bool {
        if placeholder(flags: flags, status: nil) { return true }
        guard (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
        else { return false }
        let status = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus
        return placeholder(flags: flags, status: status)
    }
}

/// Optional single-writer timings for the synchronous benchmark path only.
package final class ScanProfile {
    package private(set) var times: [String: Double] = ["lstat": 0, "bulkFlags": 0, "cloud": 0]
    package init() {}
    package func tick() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    package func add(_ key: String, since start: UInt64?) {
        if let start { times[key, default: 0] += Double(tick() - start) / 1e6 }
    }
}
