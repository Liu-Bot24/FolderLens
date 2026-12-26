import AppKit
import FolderLensCore
import UniformTypeIdentifiers

/// 目录没有文件 ID。只在网格、详情的界面索引前面插入，不进入文件操作和预览序列。
@MainActor
final class DirectoryItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("DirectoryItem")
    static let icon = NSWorkspace.shared.icon(for:.folder)
    var cell: GridCellView { view as! GridCellView }
    override func loadView() {
        let cell = GridCellView()
        cell.directory = true
        cell.icon = Self.icon
        view = cell
    }
    override var isSelected: Bool { didSet { cell.isSelected = isSelected } }
    func show(_ url: URL) {
        cell.title = url.lastPathComponent
        cell.toolTip = url.path
        cell.setAccessibilityLabel(url.lastPathComponent)
        cell.setAccessibilityRoleDescription("目录")
    }
}

@MainActor
final class DirectoryItems {
    private struct Key: Equatable {
        let epoch: UInt64
        let folder: String
        let scope: ScanScope
        let rules: [DirectoryRule]
        let revision: Int
    }
    private var request: Key?
    private var task: Task<Void,Never>?
    private(set) var message: String?
    private(set) var urls: [URL] = []
    var loading: Bool { task != nil }
    var count: Int { urls.count }
    subscript(_ index: Int) -> URL? { urls.indices.contains(index) ? urls[index] : nil }
    func index(of url: URL?) -> Int? { url.flatMap { urls.firstIndex(of:$0) } }

    func reset() {
        task?.cancel()
        task = nil
        request = nil
        message = nil
        urls = []
    }

    func update(_ browser: BrowserController, changed: @escaping () -> Void) {
        guard browser.ordinary, let root = browser.root, let catalog = browser.catalog else {
            if !urls.isEmpty || request != nil { reset(); changed() }
            return
        }
        let q = browser.query
        let key = Key(epoch:browser.rootEpoch,folder:q.scopeFolder,scope:q.filter.scanScope,
                      rules:q.filter.rules ?? [],revision:browser.reconciliations)
        guard key != request else { return }
        task?.cancel()
        request = key
        message = nil
        let excluded = catalog.url.deletingLastPathComponent()
        task = Task { [weak self] in
            let children: [URL]
            do {
                children = try await FolderBrowsing(ordinary:true).children(root:root,query:q,excluding:excluded)
            } catch {
                guard let self, !Task.isCancelled, request == key else { return }
                message = "无法列出子目录。" + error.localizedDescription
                children = []
            }
            guard let self, !Task.isCancelled, request == key, browser.rootEpoch == key.epoch else { return }
            task = nil
            urls = children
            changed()
        }
    }
}
