import AppKit
import FolderLensCore

extension VerificationRunner {
    static func fileEdits(_ r:Recorder,_ w:MainWindowController) async throws {
        let b = w.browser, g = w.grid, e = w.edits
        guard let data = b.dataDir, let library = b.library else { throw VerificationError("缺少独立用户库") }
        let unique = UUID().uuidString
        let dir = data.appendingPathComponent("edits-"+unique,isDirectory:true)
        e.fixture = dir
        let prefix = "FolderLens-"+unique
        let first = dir.appendingPathComponent(prefix+"-1.gif")
        let second = dir.appendingPathComponent(prefix+"-2.png")
        let target = dir.appendingPathComponent(prefix+"-0.gif")
        let group = try await Task.detached {
            try motionFixtures(dir)
            let fm = FileManager.default
            try fm.moveItem(at:dir.appendingPathComponent("1.gif"),to:first)
            try fm.moveItem(at:dir.appendingPathComponent("3.png"),to:second)
            return try library.create("一次性验证")
        }.value
        func ready(_ count:Int) async throws {
            try await waitUntil("文件核对 \(count)",timeout:.seconds(12)) {
                !e.busy && b.hasSummary && !b.reconciling && b.results.count == count && g.settled
            }
        }
        func select(_ index:Int) async throws {
            g.select(index:index)
            try await waitUntil("选中夹具",timeout:.seconds(4)) { g.dragReady && g.selected == IndexSet(integer:index) }
        }
        func edit(_ name:String) async throws {
            try await prepareKeyboard(w.window)
            e.rename()
            guard let field = e.field, let editor = field.currentEditor() else { throw VerificationError("未进入原地编辑") }
            try r.check("只选名称 \(g.details)",editor.selectedRange == NSRange(location:0,length:field.stringValue.utf16.count-4))
            editor.string = name
            try shortcut("\r",code:36,command:false)
            try r.check("回车提交原地编辑",e.field == nil)
            try await waitUntil("完成改名",timeout:.seconds(4)) { !e.busy }
        }
        func undo(_ count:Int) async throws {
            let saved = e.receipts
            try r.check("系统返回夹具路径",saved.count == count && saved.allSatisfy { $0.file.name.hasPrefix(prefix) })
            try shortcut("z",code:6)
            try await ready(2)
            let clean = try await Task.detached {
                for receipt in saved {
                    try FileEdit.validate(receipt.file)
                    var info = stat()
                    guard lstat(receipt.location.path,&info) != 0 && errno == ENOENT else { return false }
                }
                return true
            }.value
            try r.check("撤销恢复原身份，废纸篓无残留",clean && e.receipts.isEmpty)
        }
        b.open(dir)
        try await ready(2)
        do {
            try await select(0)
            try await edit(second.lastPathComponent)
            try r.check("冲突拒绝",w.libraryUI.notice?.contains("不会覆盖") == true,w.libraryUI.notice ?? "")
            try await edit("invalid/name.gif")
            try r.check("非法拒绝",w.libraryUI.notice?.contains("无效") == true)
            let file = try await rows(w)[0]
            let denied = try await Task.detached {
                guard chmod(dir.path,0o500) == 0 else { throw VerificationError("无法设置只读") }
                defer { chmod(dir.path,0o700) }
                do { try FileEdit.rename(file,target.lastPathComponent); return false }
                catch { return error.localizedDescription.contains("权限") }
            }.value
            try r.check("不可写目录拒绝",denied)
            w.showDetails()
            try await select(0)
            let beforeCheck = b.reconciliations
            try await edit(target.lastPathComponent)
            var query = b.query
            query.sort = .name
            b.change(query)
            try await waitUntil("前置排序回调",timeout:.seconds(3)) { !b.queryChanged }
            try r.check("核对前有独立查询发布",b.reconciliations == beforeCheck && g.selected.count == 1)
            try await waitUntil("改名保留选择",timeout:.seconds(12)) {
                g.dragReady && g.selectionURL(at:0)?.path == target.path && w.preview.selectedFile?.url.path == target.path
            }
            let renamed = try await rows(w)
            try r.check("改名保留文件身份",renamed[0].identity != nil && renamed[0].identity == file.identity)
            let upper = prefix+"-0.GIF"
            try await edit(upper)
            try await waitUntil("大小写改名",timeout:.seconds(10)) { g.dragReady && w.preview.selectedFile?.name == upper }
            let spelling = try await Task.detached { try FileManager.default.contentsOfDirectory(atPath:dir.path) }.value
            try r.check("仅改大小写保留原身份",spelling.contains(upper) && !spelling.contains(target.lastPathComponent) &&
                        w.preview.selectedFile?.identity == file.identity)
            try await edit(target.lastPathComponent)
            try await waitUntil("还原大小写",timeout:.seconds(10)) { g.dragReady && w.preview.selectedFile?.name == target.lastPathComponent }
            _ = try await Task.detached { try library.change([target],groups:[group],removing:false) }.value
            w.showGrid()
            try await select(0)
            w.enterViewer(0)
            try await waitUntil("正在查看",timeout:.seconds(4)) { w.viewer.displayedID != nil }
            let v = w.viewer
            v.suspendVerificationDecodes(true)
            defer { v.suspendVerificationDecodes(false) }
            // RootWatcher 忽略本进程的写入。由独立进程把同目录临时文件原子替换到目标位置。
            try await Task.detached {
                let incoming = dir.appendingPathComponent(".replacement-"+unique,isDirectory:false)
                try FileManager.default.copyItem(at:target,to:incoming)
                try external("/bin/mv",[incoming.path,target.path])
            }.value
            try await waitUntil("原位置替换，重新解码",timeout:.seconds(12)) {
                v.current != nil && v.current?.identity != file.identity && v.displayedID == nil
            }
            try r.check("新图呈现前禁止操作",v.operationFile == nil && !e.validateMenuItem(NSMenuItem(
                title:"移到废纸篓",action:#selector(FileEdits.trash),keyEquivalent:"")))
            v.suspendVerificationDecodes(false)
            try await waitUntil("替换完成",timeout:.seconds(6)) { v.displayedID != nil }
            try r.check("删除目标与新画面一致",v.operationFile == v.current && v.operationFile?.identity != file.identity)
            try shortcut("\u{7f}",code:51)
            try await ready(1)
            let removed = try await Task.detached { try library.members(group).isEmpty }.value
            try r.check("单项移除，关闭查看器并清理收藏",!w.viewing && g.selected.isEmpty && removed)
            try await undo(1)
            g.selectAllFiles()
            try await waitUntil("两项就绪",timeout:.seconds(3)) { g.dragReady && g.selected.count == 2 }
            e.trash()
            try await ready(0)
            try r.check("多选移除",g.selected.isEmpty)
            try await undo(2)
            try await select(0)
            try await Task.detached {
                let copy = try Data(contentsOf:target)
                try copy.write(to:target,options:.atomic)
            }.value
            e.trash()
            try await waitUntil("陈旧拒绝",timeout:.seconds(4)) { !e.busy }
            let stillThere = await Task.detached { FileManager.default.fileExists(atPath:target.path) }.value
            try r.check("同路径同内容替换拒绝",stillThere && e.receipts.isEmpty && w.libraryUI.notice?.contains("身份") == true)
            _ = try await Task.detached { try library.change([second],groups:[group],removing:false) }.value
            b.openCollection(group)
            try await ready(1)
            try await select(0)
            let newName = prefix+"-favorite.png"
            try await edit(newName)
            try await waitUntil("收藏夹选中新名称",timeout:.seconds(10)) {
                g.dragReady && g.selected == IndexSet(integer:0) && w.preview.selectedFile?.name == newName
            }
            let members = try await Task.detached { try library.members(group) }.value
            try r.check("收藏夹路径与选区一致",members.count == 1 && members.first?.location.path.hasSuffix("/"+newName) == true &&
                        g.selectionURL(at:0)?.lastPathComponent == newName)
        } catch {
            let pending = e.receipts
            try await Task.detached {
                for receipt in pending where receipt.file.name.hasPrefix(prefix) && receipt.file.url.deletingLastPathComponent().path == dir.path {
                    try FileEdit.restore(receipt)
                }
            }.value
            throw error
        }
    }
}
