import Foundation

/// 路径均相对真实根。超出单批预算时只保留全量核对请求。
package struct DirectoryChanges: Sendable {
    package private(set) var full = false
    package private(set) var parents = Set<String>()
    package private(set) var subtrees = Set<String>()
    package var empty: Bool { !full && parents.isEmpty }
    package init() {}

    package mutating func include(_ path: String, directory: Bool, dropped: Bool, scope: ScanScope = ScanScope()) {
        guard !full else { return }
        let components = path.split(separator: "/")
        guard !scope.excludes(path) else { return }
        if scope.direct && !dropped && components.count > 1 { return }
        if dropped {
            full = true
        } else {
            parents.insert(components.dropLast().joined(separator: "/"))
            if directory && !scope.direct && !components.isEmpty { subtrees.insert(components.joined(separator: "/")) }
            full = parents.count + subtrees.count > 64
        }
        if full { parents.removeAll(); subtrees.removeAll() }
    }
}

/// 仅在 IndexService 的串行写入队列上使用。保留完整目录边界，局部扫描也能
/// 识别已消失的整棵子树，并保留其他目录的失败和跳过计数。
package final class DirectoryInventory {
    struct Listing {
        var children = Set<String>()
        var links = 0
        var mounts = 0
    }
    private var entries: [String: Listing] = [:]
    private var problems: [String: Bool] = [:] // true 表示无权限

    func contains(_ path: String) -> Bool { entries[path] != nil || problems[path] != nil }
    func parentToList(_ path: String) -> String {
        var key = path
        while !key.isEmpty && !contains(key) {
            key = key.lastIndex(of: "/").map { String(key[..<$0]) } ?? ""
        }
        return key
    }

    func record(_ path: String, _ listing: Listing, removed: (String) -> Void) -> Bool {
        let old = entries.updateValue(listing, forKey: path)?.children ?? []
        problems[path] = nil
        var work = Array(old.subtracting(listing.children))
        while let missing = work.popLast() {
            if let entry = entries.removeValue(forKey: missing) { work.append(contentsOf: entry.children) }
            problems[missing] = nil
            removed(missing)
        }
        return old != listing.children
    }

    func finish(_ summary: inout ScanSummary) {
        for path in summary.denied { problems[path] = true }
        for path in summary.errors { problems[path] = false }
        summary.directories = entries.count
        summary.skippedMountPoints = 0
        summary.skippedLinks = 0
        for entry in entries.values {
            summary.skippedMountPoints += entry.mounts
            summary.skippedLinks += entry.links
        }
        for (path, denied) in problems {
            if denied { summary.denied.insert(path) } else { summary.errors.insert(path) }
        }
        summary.failedDirectories = problems.count
    }
}
