import Foundation
import Synchronization

/// 目录只占浏览视图的前缀，文件序号、数据库 ID 与预览序列不变。
package enum FolderRow: Sendable, Equatable {
    case directory(URL)
    case file(index: Int, id: Int64)
}

package struct FolderBrowsing: Sendable, Equatable {
    package var ordinary = false
    package var crossFolders = true
    package typealias Resolver = @Sendable (URL, Bool) async throws -> URL?
    private static let lane = DispatchQueue(label: "FolderLens.FolderBrowsing", qos: .userInitiated)

    package init(ordinary: Bool = false, crossFolders: Bool = true) {
        self.ordinary = ordinary
        self.crossFolders = crossFolders
    }

    /// 仅对物理目录派生本层查询，不改写穿透层级、收藏和分组偏好。
    package func files(_ query: FileQuery, root: URL) -> FileQuery {
        guard ordinary, root.isFileURL else { return query }
        var scoped = query
        scoped.scopeDirect = true
        scoped.maxLevels = 1
        scoped.grouping = nil
        return scoped
    }

    package static func page(folders: [URL], files: Snapshot, start: Int, count: Int = 128) throws -> [FolderRow] {
        guard start >= 0, (1...128).contains(count), start - folders.count <= files.count else {
            throw ReadingError("目录列表范围无效。")
        }
        let prefix = folders.dropFirst(start).prefix(count)
        var result = prefix.map(FolderRow.directory)
        let offset = max(0, start - folders.count)
        let end = offset + min(files.count - offset, count - prefix.count)
        for (i, id) in files.ids(in: offset..<end).enumerated() {
            result.append(.file(index: offset + i, id: id))
        }
        return result
    }

    private static func check(_ flag: CancellationFlag) throws {
        if flag.isSet || flag.abandoned || Task.isCancelled { throw CancellationError() }
    }

    private static func current(root: URL, query: FileQuery) throws -> URL {
        let scope = query.scopeFolder
        if scope.isEmpty { return root.standardizedFileURL }
        guard !scope.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
            $0.isEmpty || $0 == ".." || $0 == "." || $0.utf8.contains(0)
        }) else { throw ReadingError("目录不在当前根目录内。") }
        return root.appendingPathComponent(scope, isDirectory: true)
    }

    /// 每次只列一层，不读文件正文。枚举和自然排序都在独立队列上。
    private static func list(root: URL, query: FileQuery, siblings: Bool, excluding: URL?,
                             cancellation: CancellationFlag) async throws -> [URL] {
        let cancelled = CancellationFlag()
        let children: [URL] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lane.async {
                    continuation.resume(with: Result {
                        try check(cancelled)
                        try check(cancellation)
                        let current = try current(root: root, query: query)
                        let parent = siblings ? current.deletingLastPathComponent() : current
                        let scope = query.filter.scanScope
                        let relative = siblings ? query.scopeFolder.split(separator: "/").dropLast().joined(separator: "/") : query.scopeFolder
                        let ruleSet = try DirectoryRuleSet(query.filter.rules ?? [])
                        let base = siblings && query.scopeFolder.isEmpty ? parent : root
                        guard let directory = try DirectoryScanner.checkedDirectory(root: base, relative: relative,
                                                                                    excluding: excluding, scope: scope) else {
                            throw ReadingError("无法访问当前目录。")
                        }
                        let error = Mutex<Error?>(nil)
                        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isHiddenKey]
                        guard let entries = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                            options: scope.hidden || siblings ? [.skipsSubdirectoryDescendants] : [.skipsSubdirectoryDescendants,.skipsHiddenFiles],
                            errorHandler: { _, problem in error.withLock { $0 = problem }; return false }) else {
                            throw error.withLock { $0 } ?? CocoaError(.fileReadUnknown)
                        }
                        var urls = [URL]()
                        guard let volume = DirectoryScanner.volumeIdentifier(directory) else {
                            throw ReadingError("无法确认目录所在的磁盘。")
                        }
                        for case let url as URL in entries {
                            try check(cancelled)
                            try check(cancellation)
                            let properties = try url.resourceValues(forKeys: keys)
                            guard properties.isDirectory == true, properties.isSymbolicLink == false,
                                  properties.isPackage == false, url != excluding else { continue }
                            let name = url.lastPathComponent
                            let path = relative.isEmpty ? name : relative + "/" + name
                            let anchor = siblings && name.utf8.elementsEqual(current.lastPathComponent.utf8)
                            if !anchor && (scope.excludes(path) || (!scope.hidden && properties.isHidden == true)
                                || !ruleSet.isVisible(relative: path, source: url.path)) { continue }
                            var info = stat()
                            guard lstat(url.path,&info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                            guard info.st_mode & S_IFMT == S_IFDIR,
                                  !CloudFile.placeholder(flags: info.st_flags, status: nil) else { continue }
                            guard let childVolume = DirectoryScanner.volumeIdentifier(url) else {
                                throw ReadingError("无法确认子目录所在的磁盘。")
                            }
                            guard childVolume == volume else { continue }
                            urls.append(url)
                        }
                        if let problem = error.withLock({ $0 }) { throw problem }
                        try urls.sort {
                            try check(cancelled)
                            try check(cancellation)
                            return NaturalOrder.before($0.lastPathComponent, $1.lastPathComponent)
                        }
                        return urls
                    })
                }
            }
        } onCancel: { cancelled.set() }
        try check(cancellation)
        return children
    }

    package func children(root: URL, query: FileQuery, excluding: URL? = nil,
                          cancellation: CancellationFlag = CancellationFlag()) async throws -> [URL] {
        guard ordinary, root.isFileURL else { return [] }
        return try await Self.list(root: root, query: query, siblings: false, excluding: excluding, cancellation: cancellation)
    }

    /// 开关只控制能否越过边界，目录内的媒体顺序不随开关改变。
    package func usesFullScreenMedia(root: URL, fullScreen: Bool, currentKind: FileKind) -> Bool {
        ordinary && root.isFileURL && fullScreen && Category.media.includes(currentKind)
    }

    /// 用既有查询结果确定图片或视频的首末项。空结果可以跳过，目录读取失败要交给调用方处理。
    package static func mediaEdge(catalog: Catalog, files: Snapshot, last: Bool) throws -> URL? {
        guard catalog.root.isFileURL else { throw ReadingError("收藏夹没有同级目录。") }
        guard let index = files.adjacent(to: last ? files.count : -1, direction: last ? .previous : .next,
                                         category: .media) else {
            let counts = files.counts
            if counts.unknownMetadata > 0 || counts.unknownDate > 0 || counts.unknownSize > 0 {
                throw ReadingError("仍有文件无法判断是否符合筛选条件。")
            }
            return nil
        }
        guard let id = files.id(at: index) else { throw ReadingError("文件列表已变化，请刷新。") }
        guard let file = try catalog.read([id])[id] else { throw ReadingError("文件列表已变化，请刷新。") }
        return file.url
    }

    /// 仅显式到达边界才请求相邻目录。每次只让调用方解析一个候选，不改变当前结果集。
    package func cross(root: URL, query: FileQuery, fullScreen: Bool, currentKind: FileKind,
                       direction: Direction, excluding: URL? = nil,
                       cancellation: CancellationFlag = CancellationFlag(), resolve: Resolver) async throws -> URL? {
        guard crossFolders, usesFullScreenMedia(root: root, fullScreen: fullScreen, currentKind: currentKind) else { return nil }
        try Self.check(cancellation)
        let current = try Self.current(root: root, query: query)
        guard current.deletingLastPathComponent().path != current.path else { return nil }
        let siblings = try await Self.list(root: root, query: query, siblings: true, excluding: excluding, cancellation: cancellation)
        guard let origin = siblings.firstIndex(where: { $0.lastPathComponent.utf8.elementsEqual(current.lastPathComponent.utf8) }) else {
            throw ReadingError("当前目录已不在上级目录中。")
        }
        var i = origin + direction.rawValue
        while siblings.indices.contains(i) {
            try Self.check(cancellation)
            let dir = siblings[i]
            let target = try await resolve(dir, direction == .previous)
            try Self.check(cancellation)
            if let target {
                guard target.isFileURL, !target.hasDirectoryPath,
                      target.standardizedFileURL.deletingLastPathComponent().path.utf8.elementsEqual(dir.path.utf8) else {
                    throw ReadingError("候选文件不属于目标目录。")
                }
                guard Category.media.includes(.of(fileName: target.lastPathComponent)) else {
                    throw ReadingError("跨目录浏览仅支持图片和视频。")
                }
                return target
            }
            i += direction.rawValue
        }
        return nil
    }
}
