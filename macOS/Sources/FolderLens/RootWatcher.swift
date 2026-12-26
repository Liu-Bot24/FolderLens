import CoreServices
import FolderLensCore
import Foundation

/// stream 只在独立串行队列上操作，事件投递主队列后再校验根代次。
final class RootWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label:"FolderLens.Watch",qos:.userInitiated)
    private var stream: FSEventStreamRef?
    private let changed: @MainActor @Sendable (String, Bool, Bool) -> Void
    private let path: String
    /// 只报告扫描范围内的变化：隐藏项按设置，不扫描的文件夹不报告。
    let scope: ScanScope
    private let since: FSEventStreamEventId
    static var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    init(root: URL, scope: ScanScope = ScanScope(), since: UInt64? = nil, _ changed: @escaping @MainActor @Sendable (String, Bool, Bool) -> Void) {
        path = root.path
        self.scope = scope
        self.since = since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        self.changed = changed
    }

    nonisolated static func relative(_ event: String, to path: String, scope: ScanScope = ScanScope()) -> String? {
        if event == path { return "" }
        let prefix = path == "/" ? path : path + "/"
        guard event.hasPrefix(prefix) else { return nil }
        let relative = String(event.dropFirst(prefix.count))
        guard !scope.excludes(relative) else { return nil }
        return relative
    }

    func start(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        queue.async { [self] in
            let ok = register()
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private func register() -> Bool {
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<RootWatcher>.fromOpaque(pointer).retain()
                return pointer
            }, release: { pointer in
                if let pointer { Unmanaged<RootWatcher>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf
            | kFSEventStreamCreateFlagWatchRoot
        guard let handle = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<RootWatcher>.fromOpaque(info).takeUnretainedValue()
            let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let fallback = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                                  kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
            let topology = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
                                  kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemChangeOwner |
                                  kFSEventStreamEventFlagItemInodeMetaMod)
            for i in 0..<count {
                guard let relative = RootWatcher.relative(String(cString: names[i]), to: watcher.path, scope: watcher.scope) else { continue }
                let directory = flags[i] & UInt32(kFSEventStreamEventFlagItemIsDir) != 0
                let full = flags[i] & fallback != 0
                // 目录本身的 mtime 也可能只是子文件写入的副作用。
                if directory && !full && flags[i] & topology == 0 { continue }
                MainActor.assumeIsolated { watcher.changed(relative, directory, full) }
            }
        }, &context, [path] as CFArray, since,
            0.18, FSEventStreamCreateFlags(flags)) else { return false }
        stream = handle
        FSEventStreamSetDispatchQueue(handle, .main)
        guard FSEventStreamStart(handle) else {
            FSEventStreamInvalidate(handle)
            FSEventStreamRelease(handle)
            stream = nil
            return false
        }
        return true
    }

    func stop() { queue.async { [self] in invalidate() } }

    private func invalidate() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}
