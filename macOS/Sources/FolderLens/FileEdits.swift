import AppKit
import FolderLensCore

struct TrashReceipt: Sendable {
    let file: ScannedFile
    let location: URL
}

enum FileEdit {
    static func validate(_ file:ScannedFile, at location:URL? = nil) throws {
        var info = stat()
        let url = location ?? file.url
        guard lstat(url.path,&info) == 0 else {
            if errno == EACCES || errno == EPERM { throw LibraryError("没有权限访问“\(file.name)”") }
            throw LibraryError("无法核对“\(file.name)”，请刷新后重选")
        }
        guard let identity = file.identity, identity == ScannedFile.fingerprint(info),
              info.st_mode & S_IFMT == S_IFREG || info.st_mode & S_IFMT == S_IFDIR else {
            throw LibraryError("“\(file.name)”的身份已变化或无法确认，请重新选择")
        }
    }

    private static func exclusiveMove(_ from:URL, _ to:URL) throws {
        // 网络卷等不支持排他改名时先核对目标不存在。
        let code = Transfer.exclusiveRename(from,to)
        guard code == 0 else {
            switch code {
            case EEXIST: throw LibraryError("已存在“\(to.lastPathComponent)”，不会覆盖")
            case EACCES, EPERM, EROFS: throw LibraryError("没有权限修改此文件夹，或磁盘只读")
            case EINVAL, ENAMETOOLONG: throw LibraryError("文件名无效或过长")
            default: throw LibraryError("无法移动“\(from.lastPathComponent)”（错误 \(code)）")
            }
        }
    }

    static func rename(_ file:ScannedFile, _ name:String) throws {
        guard !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              name != ".", name != "..", !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from:.controlCharacters) == nil else {
            throw LibraryError("文件名无效。请勿使用 /、冒号、控制字符、单独的点或空白名称。")
        }
        let target = file.url.deletingLastPathComponent().appendingPathComponent(name,isDirectory:false)
        try validate(file)
        guard file.name != name else { return }
        // 大小写不敏感的卷把目标解析为原目录项，RENAME_EXCL 会报 EEXIST。
        // 仅在确认同一目录项时允许系统直接更改拼写，撤销和其它移动始终排他。
        if file.name.caseInsensitiveCompare(name) == .orderedSame,
           try file.url.resourceValues(forKeys:[.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false,
           (try? validate(file,at:target)) != nil {
            try validate(file)
            guard Darwin.rename(file.url.path,target.path) == 0 else {
                throw LibraryError("无法修改文件名大小写，请检查权限（错误 \(errno)）")
            }
        } else { try exclusiveMove(file.url,target) }
    }

    static func trash(_ file:ScannedFile) throws -> TrashReceipt? {
        var result:NSURL?
        try validate(file)
        try FileManager.default.trashItem(at:file.url,resultingItemURL:&result)
        guard let result, (try? validate(file,at:result as URL)) != nil else { return nil }
        return TrashReceipt(file:file,location:result as URL)
    }

    static func restore(_ receipt:TrashReceipt) throws {
        try validate(receipt.file,at:receipt.location)
        try exclusiveMove(receipt.location,receipt.file.url)
    }
}

@MainActor
final class FileEdits: NSObject, NSTextFieldDelegate, NSMenuItemValidation {
    unowned let host: MainWindowController
    private var editing: ScannedFile?
    private(set) var field: NSTextField?
    private(set) var busy = false
    private(set) var receipts = [TrashReceipt]()
    private struct RenameSelection {
        let epoch, selection, revision: UInt64
        let check: Int
        let path, identity: String
    }
    private var renameRevision: UInt64 = 0
    private var pendingName: RenameSelection?
    var fixture: URL?

    init(_ host: MainWindowController) {
        self.host = host
        super.init()
        host.browser.onScanStateChanged { [weak self] in self?.restoreSelection() }
    }

    func append(to menu:NSMenu) {
        menu.addItem(.separator())
        menu.addItem(withTitle:"重命名",action:#selector(rename),keyEquivalent:"\u{F705}").target = self
        menu.items.last?.keyEquivalentModifierMask = []
        menu.addItem(withTitle:"移动到…",action:#selector(MainWindowController.moveTo(_:)),keyEquivalent:"").target = host
        menu.addItem(withTitle:"移到废纸篓",action:#selector(trash),keyEquivalent:"\u{7f}").target = self
    }

    private var files:[ScannedFile] {
        if host.viewing { return host.viewer.operationFile.map { [$0] } ?? [] }
        let grid = host.grid
        guard grid.dragReady, grid.folderRows.hidden.intersection(grid.selected).isEmpty else { return [] }
        let results = host.browser.results
        return grid.selected.compactMap { results.id(at:$0).flatMap { grid.selectionFiles[$0] } }
    }

    func validateMenuItem(_ item:NSMenuItem) -> Bool {
        guard !busy, field == nil, !host.transfer.busy else { return false }
        if let text = host.window?.firstResponder as? NSTextView, text.isEditable { return false }
        if item.action == #selector(undoTrash) { return !receipts.isEmpty }
        if item.action == #selector(rename) { return !host.viewing && host.grid.selected.count == 1 && host.grid.dragReady }
        return host.viewing ? host.viewer.operationFile != nil : !host.grid.selected.isEmpty
    }

    @objc func rename() {
        let g = host.grid
        guard !busy, field == nil, !host.viewing, g.selected.count == 1,
              let i = g.selected.first, let file = files.first, let frame = g.frame(at:i) else { return }
        var rect = frame.insetBy(dx:4,dy:0)
        if g.details {
            let column = g.table.column(withIdentifier:.init(Catalog.Sort.name.rawValue))
            guard column >= 0 else { return }
            rect = g.table.rect(ofColumn:column)
            rect.origin.x += 24
            rect.size.width -= 24
            rect.origin.y = frame.midY-12
        } else { rect.origin.y = frame.maxY-34 }
        rect.size.height = 24
        let input = NSTextField(frame:rect)
        input.stringValue = file.name
        input.delegate = self
        input.usesSingleLineMode = true
        g.document.scrollToVisible(rect)
        g.document.addSubview(input)
        field = input
        editing = file
        host.window?.makeFirstResponder(input)
        input.currentEditor()?.selectedRange = NSRange(location:0,length:(file.name as NSString).deletingPathExtension.utf16.count)
    }

    func cancelEdit() {
        field?.delegate = nil
        field?.removeFromSuperview()
        field = nil
        editing = nil
    }

    func controlTextDidEndEditing(_ obj:Notification) {
        let movement = obj.userInfo?["NSTextMovement"] as? Int
        finishRename(commit:movement == NSTextMovement.return.rawValue)
    }

    func finishRename(commit:Bool) {
        guard let file = editing, let name = field?.stringValue else { return }
        cancelEdit()
        guard commit, name != file.name else { return }
        perform([file],name:name)
    }

    @objc func trash() {
        let batch = files
        guard !batch.isEmpty, host.viewing || batch.count == host.grid.selected.count else {
            host.libraryUI.report("选区尚未就绪、包含折叠项或超过 2048 项，请展开或缩小选区后重试。")
            return
        }
        perform(batch)
    }

    @objc func undoTrash() {
        guard !receipts.isEmpty else { return }
        perform(receipts.map(\.file),undo:receipts)
    }

    private func perform(_ batch:[ScannedFile], name:String? = nil, undo:[TrashReceipt] = []) {
        guard !busy else { return }
        if host.browser.verification {
            guard let fixture, let data = host.browser.dataDir,
                  fixture.deletingLastPathComponent().path == data.path,
                  batch.allSatisfy({ $0.url.standardizedFileURL.path.hasPrefix(fixture.path+"/") }) else {
                host.libraryUI.report("验证仅允许操作本次夹具")
                return
            }
        }
        busy = true
        let epoch = host.browser.rootEpoch
        let displayed = host.viewing ? host.viewer.operationFile : nil
        let group = host.browser.collection, library = host.browser.library
        let selection = host.grid.selectionRevision
        Task {
            let (changed,records,failures) = await Task.detached {
                var changed = [ScannedFile](), records = [TrashReceipt](), failures = [String]()
                for (i,file) in batch.enumerated() {
                    do {
                        if let name {
                            let old = try group.map { _ in try FavoriteLocation(url:file.url) }
                            try FileEdit.rename(file,name)
                            if let group, let library, let old {
                                let target = file.url.deletingLastPathComponent().appendingPathComponent(name,isDirectory:false)
                                do {
                                    try FileEdit.validate(file,at:target)
                                    try library.renamed(in:group,from:old,to:target)
                                } catch { failures.append("文件已改名，更新收藏失败："+error.localizedDescription) }
                            }
                        }
                        else if !undo.isEmpty { try FileEdit.restore(undo[i]) }
                        else if let receipt = try FileEdit.trash(file) { records.append(receipt) }
                        else { failures.append("系统未返回可核对的位置，无法撤销“\(file.name)”") }
                        changed.append(file)
                    } catch {
                        if !undo.isEmpty { records.append(undo[i]) }
                        failures.append(file.name+"："+error.localizedDescription)
                    }
                }
                return (changed,records,failures)
            }.value
            busy = false
            if name == nil && (!changed.isEmpty || !undo.isEmpty) { receipts = records }
            if !changed.isEmpty {
                if displayed != nil && host.viewer.current == displayed && changed.contains(where:{ $0 == displayed }) {
                    host.exitViewer()
                }
                if epoch == host.browser.rootEpoch && (undo.isEmpty || batch.allSatisfy({ host.browser.root?.appendingPathComponent($0.relativePath,isDirectory:false).path == $0.url.path })) {
                    if let name, let file = changed.first, let identity = file.identity, selection == host.grid.selectionRevision {
                        let parent = (file.relativePath as NSString).deletingLastPathComponent as NSString
                        renameRevision &+= 1
                        pendingName = RenameSelection(epoch:epoch,selection:selection,revision:renameRevision,
                            check:host.browser.reconciliations + (group == nil ? 1 : 0),
                            path:parent.appendingPathComponent(name),identity:identity)
                    }
                    host.browser.filesChanged(changed)
                    restoreSelection()
                } else if host.browser.root != nil {
                    host.browser.refresh()
                }
            }
            if let first = failures.first {
                host.libraryUI.report("已完成 \(changed.count)/\(batch.count)。"+first)
            }
        }
    }

    private func restoreSelection() {
        let b = host.browser
        guard let pending = pendingName else { return }
        guard pending.epoch == b.rootEpoch, pending.selection == host.grid.selectionRevision else {
            pendingName = nil
            return
        }
        // 查询完成或上一轮目录核对结束时，旧 ID 可能仍在。等本次改名后的核对发布。
        guard !b.isScanning, !b.reconciling, !b.queryChanged, b.reconciliations >= pending.check,
              let catalog = b.catalog else { return }
        let revision = b.resultsRevision
        Task {
            let id = await Task.detached { () -> Int64? in
                guard let id = try? catalog.matchingPaths([pending.path])[pending.path],
                      let file = try? catalog.read([id])[id], file.identity == pending.identity else { return nil }
                return id
            }.value
            guard pendingName?.revision == pending.revision, pending.epoch == b.rootEpoch,
                  revision == b.resultsRevision else { return }
            pendingName = nil
            guard pending.selection == host.grid.selectionRevision, let id, let i = b.results.index(of:id),
                  host.grid.selected.isEmpty else { return }
            host.grid.select(index:i)
        }
    }
}
