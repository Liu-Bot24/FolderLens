import AppKit
import FolderLensCore

/// 通知只唤醒读取。根据内核缓存的挂载表更新侧栏，不在主线程上访问卷。
/// -nobrowse 映像或 SMB 快速重连可能没有完整通知，低频核对补齐遗漏。
@MainActor
final class VolumeEvents: NSObject {
    struct Mount: Equatable, Sendable {
        let path: String
        let device: fsid_t
        let network: Bool
        let hidden: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.path == rhs.path && lhs.device.val == rhs.device.val &&
                lhs.network == rhs.network && lhs.hidden == rhs.hidden
        }

        nonisolated static func list(under base: String?) -> [String:Mount]? {
            let count = getfsstat(nil,0,MNT_NOWAIT)
            guard count > 0 else { return nil }
            var entries = Array(repeating:statfs(),count:Int(count)+16)
            let bytes = Int32(entries.count * MemoryLayout<statfs>.stride)
            let n = getfsstat(&entries,bytes,MNT_NOWAIT)
            guard n > 0, Int(n) < entries.count else { return nil }
            var result = [String:Mount]()
            for item in entries.prefix(Int(n)) {
                let path = withUnsafeBytes(of:item.f_mntonname) { String(decoding:$0.prefix { $0 != 0 },as:UTF8.self) }
                if let base, !path.hasPrefix(base+"/") { continue }
                let hidden = base == nil && path != "/" && (item.f_flags & UInt32(MNT_DONTBROWSE) != 0 ||
                    path.hasPrefix("/System/Volumes/") || path.hasPrefix("/private/") || path == "/dev")
                result[path] = Mount(path:path,device:item.f_fsid,network:item.f_flags & UInt32(MNT_LOCAL) == 0,hidden:hidden)
            }
            return result
        }
    }

    private let base: String?
    private var snapshot: [String:Mount]?
    private var poll: Task<Void,Never>?
    private var reading = false
    private var again = false
    private var hints = Set<String>()
    private let changed: ([String:Mount],Set<String>,Set<String>) -> Void

    init(base:String?, changed:@escaping ([String:Mount],Set<String>,Set<String>) -> Void) {
        self.base = base
        self.changed = changed
        super.init()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(self,selector:#selector(receive(_:)),name:name,object:nil)
        }
        read()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(650)) } catch { return }
                guard let self else { return }
                self.read()
            }
        }
    }

    @objc nonisolated private func receive(_ note:Notification) {
        let hint = note.name == NSWorkspace.didUnmountNotification ? nil :
            (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let hint, base == nil || hint.hasPrefix((base ?? "")+"/") { hints.insert(hint) }
            read()
        }
    }

    private func read() {
        if reading { again = true; return }
        reading = true
        let notified = hints
        hints.removeAll()
        Task { [weak self,base] in
            let next = await Task.detached(priority:.utility) { Mount.list(under:base) }.value
            guard let self else { return }
            reading = false
            defer { if again { again = false; read() } }
            guard let next else { hints.formUnion(notified); return }
            // 快速重挂可能复用相同挂载路径及 fsid，真实挂载通知仍需触发匹配。
            let signalled = notified.intersection(next.keys)
            guard next != snapshot || !signalled.isEmpty else { return }
            let previous = snapshot ?? next
            snapshot = next
            let lost = Set(previous.keys.filter { previous[$0] != next[$0] })
            let added = Set(next.keys.filter { previous[$0] != next[$0] })
            changed(next,lost,added.union(signalled))
        }
    }
}
