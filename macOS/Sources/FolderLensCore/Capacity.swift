import Foundation

/// 原版 Capacity：按文件夹汇总文件数和大小（含子文件夹），按层级排名，并给出本层分布。
package struct CapacityRow: Sendable, Equatable {
    package var path: String
    package var directFiles = 0
    package var files = 0
    package var directBytes: Int64 = 0
    package var bytes: Int64 = 0
    package init(path: String, directFiles: Int = 0, files: Int = 0, directBytes: Int64 = 0, bytes: Int64 = 0) {
        self.path = path; self.directFiles = directFiles; self.files = files; self.directBytes = directBytes; self.bytes = bytes
    }
}

/// 排名或分布中的一项。direct 表示不是可进入的子文件夹（直属文件或“其他”）。
package struct CapacityItem: Sendable, Equatable {
    package var path: String
    package var label: String
    package var files: Int
    package var bytes: Int64
    package var fraction: Double?
    package var direct: Bool
}

package struct CapacityReport: Sendable {
    package enum State: Sendable, Equatable { case scanning, ready, partial, cancelled }
    package var state: State
    package var rows: [String: CapacityRow]
    /// 尚未读取的文件夹数。
    package var pending = 0
    /// 无法完整读取的文件夹数。
    package var unresolvable = 0
    package var calculated = Date()
    package var complete: Bool { state == .ready }
    package init(state: State, rows: [String: CapacityRow], pending: Int = 0, unresolvable: Int = 0) {
        self.state = state; self.rows = rows; self.pending = pending; self.unresolvable = unresolvable
    }
}

package enum Capacity {
    package static func parent(_ path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// 由各文件夹的直属文件得到含子文件夹的合计；补齐只含文件夹的上层，保证层级完整可进入。
    package static func rollup(_ direct: [String: (files: Int, bytes: Int64)]) -> [String: CapacityRow] {
        var rows: [String: CapacityRow] = ["": CapacityRow(path: "")]
        for (path, value) in direct {
            rows[path] = CapacityRow(path: path, directFiles: value.files, files: value.files, directBytes: value.bytes, bytes: value.bytes)
        }
        for path in Array(rows.keys) {
            var directory = path
            while !directory.isEmpty {
                directory = parent(directory)
                if rows[directory] != nil { break }
                rows[directory] = CapacityRow(path: directory)
            }
        }
        for path in rows.keys.sorted(by: { $0.utf8.count > $1.utf8.count }) where !path.isEmpty {
            guard let child = rows[path] else { continue }
            let up = parent(path)
            rows[up]?.files += child.files
            rows[up]?.bytes += child.bytes
        }
        return rows
    }

    /// 原版 RankAtDepth：列出第 depth 级子文件夹；较浅的分支没有更深的文件夹时列该分支最深的文件夹。大小降序。
    package static func rank(_ rows: [String: CapacityRow], in directory: String, depth: Int) -> [CapacityItem] {
        guard depth >= 1, let top = rows[directory] else { return [] }
        let prefix = directory.isEmpty ? "" : directory + "/"
        var descendants: [(CapacityRow, String)] = []
        var branches = Set<String>()
        for (path, row) in rows where path != directory && path.hasPrefix(prefix) && !path.isEmpty {
            descendants.append((row, String(path.dropFirst(prefix.count))))
            branches.insert(parent(path))
        }
        let total = top.bytes
        return descendants.compactMap { row, label -> CapacityItem? in
            let level = 1 + label.utf8.reduce(0) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 }
            guard level == depth || (level < depth && !branches.contains(row.path)) else { return nil }
            return CapacityItem(path: row.path, label: label, files: row.files, bytes: row.bytes,
                                fraction: total == 0 ? nil : Double(row.bytes) / Double(total), direct: false)
        }.sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.path < $1.path }
    }

    /// 原版 SharesAtDepth：排名前 maximum 项，其余合为“其他子文件夹”，未列入排名的文件单独一项。
    package static func shares(_ rows: [String: CapacityRow], in directory: String, depth: Int, maximum: Int = 20) -> [CapacityItem] {
        guard let top = rows[directory] else { return [] }
        let ranked = rank(rows, in: directory, depth: depth)
        var visible = Array(ranked.prefix(maximum))
        let included = ranked.reduce(Int64(0)) { $0 + $1.bytes }
        let files = ranked.reduce(0) { $0 + $1.files }
        func share(_ bytes: Int64) -> Double? { top.bytes == 0 ? nil : Double(bytes) / Double(top.bytes) }
        if ranked.count > maximum {
            let rest = ranked.dropFirst(maximum)
            let bytes = rest.reduce(Int64(0)) { $0 + $1.bytes }
            visible.append(CapacityItem(path: "", label: "其他子文件夹（\(rest.count.formatted()) 项）",
                                        files: rest.reduce(0) { $0 + $1.files }, bytes: bytes, fraction: share(bytes), direct: true))
        }
        let direct = top.bytes - included, directFiles = top.files - files
        if direct > 0 || directFiles > 0 {
            visible.append(CapacityItem(path: directory, label: "未列入排名的直属文件", files: directFiles, bytes: direct,
                                        fraction: share(direct), direct: true))
        }
        return visible
    }

    /// 当前目录下所有文件夹的最深层级（当前目录的子文件夹为第 1 级）。
    package static func depth(_ rows: [String: CapacityRow], in directory: String) -> Int {
        let prefix = directory.isEmpty ? "" : directory + "/"
        var deepest = 0
        for path in rows.keys where path != directory && path.hasPrefix(prefix) && !path.isEmpty {
            deepest = max(deepest, 1 + path.dropFirst(prefix.count).utf8.reduce(0) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 })
        }
        return deepest
    }
}

/// 原版 PhysicalCapacityScanner：独立于浏览索引，逐个文件夹统计文件大小。
/// 包含隐藏项，不进入“不扫描的文件夹”、系统卷数据目录、符号链接和其他卷；软件包按一个文件计入所在文件夹。
package enum CapacityScanner {
    package static func scan(root: URL, skip: Set<String>, cancelled: () -> Bool,
                             progress: (CapacityReport) -> Void) -> CapacityReport {
        let base = root.resolvingSymlinksInPath()
        let volume = DirectoryScanner.volumeIdentifier(base)
        let scope = ScanScope(hidden: true, skip: skip)
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey, .fileSizeKey, .volumeIdentifierKey]
        var direct: [String: (files: Int, bytes: Int64)] = ["": (0, 0)]
        var queue = [""]
        var head = 0
        var unresolvable = 0
        var last = Date.distantPast
        func report(_ state: CapacityReport.State) -> CapacityReport {
            CapacityReport(state: state, rows: Capacity.rollup(direct), pending: queue.count - head, unresolvable: unresolvable)
        }
        func package(_ url: URL) -> Int64? {
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                              options: [], errorHandler: { _, _ in true }) else {
                unresolvable += 1
                return 0
            }
            var bytes: Int64 = 0
            for case let item as URL in walker {
                if cancelled() { return nil }
                guard let v = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true else { continue }
                bytes += Int64(v.fileSize ?? 0)
            }
            return bytes
        }
        while head < queue.count {
            if cancelled() { return report(.cancelled) }
            let relative = queue[head]
            head += 1
            let url = relative.isEmpty ? base : base.appendingPathComponent(relative, isDirectory: true)
            var files = 0, bytes: Int64 = 0
            do {
                let entries = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])
                for entry in entries {
                    if cancelled() { return report(.cancelled) }
                    let name = entry.lastPathComponent
                    let child = relative.isEmpty ? name : relative + "/" + name
                    guard let v = try? entry.resourceValues(forKeys: Set(keys)) else { unresolvable += 1; continue }
                    if v.isSymbolicLink == true { continue }
                    if v.isDirectory == true {
                        if scope.excludes(child) { continue }
                        if let volume, let other = (v.volumeIdentifier as? NSObject).map(AnyHashable.init), other != volume { continue }
                        if v.isPackage == true {
                            guard let size = package(entry) else { return report(.cancelled) }
                            files += 1
                            bytes += size
                            continue
                        }
                        direct[child] = (0, 0)
                        queue.append(child)
                    } else if v.isRegularFile == true {
                        files += 1
                        bytes += Int64(v.fileSize ?? 0)
                    }
                }
            } catch {
                unresolvable += 1
            }
            direct[relative] = (files, bytes)
            if Date().timeIntervalSince(last) >= 1 {
                progress(report(.scanning))
                last = Date()
            }
        }
        return report(unresolvable == 0 ? .ready : .partial)
    }
}
