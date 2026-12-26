import AppKit
import Synchronization
import FolderLensCore

extension VerificationRunner {
    static func verifyLibrary(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        let ui = w.libraryUI, b = w.browser, grid = w.grid
        guard let db = b.library, let root = db.verificationRoot else { throw VerificationError(ui.notice ?? "无用户库") }
        try r.check("隔离目录", db.directory.path == options.values["data-dir"] && db.directory.path.hasPrefix(root.path + "/tmp/verify-"))
        func ready() async throws {
            try await waitUntil("查询完成", timeout: .seconds(10)) { b.hasSummary && !b.queryChanged && !ui.restoring }
        }
        func loadItems() async throws {
            ui.refresh()
            try await waitUntil("收藏夹", timeout: .seconds(5)) { !ui.items.groups.isEmpty }
        }
        switch options.scenario {
        case "identity":
            r.operations = try await ui.work { try measureIdentity($0) }
            try r.check("逐项核验真实文件状态和关系", r.operations.count == 10)
            r.metric("operations", r.operations.count)
            let repaired = try await ui.work { db in
                let dir = db.directory.appendingPathComponent("denied", isDirectory: true)
                let fm = FileManager.default
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent("old.txt")
                let replacement = db.directory.appendingPathComponent("rebound.txt")
                try Data([4]).write(to: file)
                try Data([5]).write(to: replacement)
                let id = try db.create("待恢复")
                try db.change([file], groups: [id], removing: false)
                try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: dir.path)
                defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
                try db.verify(group: id, flag: CancellationFlag()) { _, _ in }
                guard let link = try db.members(id).first, link.issue == "无权限" else { return false }
                try db.repair(link, to: replacement)
                guard try db.memberships(replacement) == [id] else { return false }
                try fm.removeItem(at: replacement)
                let stopped = CancellationFlag()
                stopped.set()
                try db.verify(group: id, flag: stopped) { _, _ in }
                guard try db.members(id).count == 1 else { return false }
                try db.verify(group: id, flag: CancellationFlag()) { _, _ in }
                return try db.members(id).isEmpty
            }
            try r.check("拒绝访问保留、明确重绑、取消保留、确认删除", repaired)
            let (base, group, spelling) = try await ui.work { try pathCases($0) }
            try r.check("文件与父目录大小写改名、符号链接、NFC 与 NFD 查重", spelling == "PHOTO.txt", spelling)
            try await loadItems()
            var filter = FileQuery()
            filter.filter.includeGroups = [group]
            b.change(filter)
            b.open(base)
            try await ready()
            let links = try await ui.work { db in
                let result = try db.members(group)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: base.appendingPathComponent("locked").path)
                return result
            }
            try r.check("失败子树保留、其余目录核销", links.count == 2 && links.contains { $0.location.path.hasSuffix("hidden.txt") } &&
                        !links.contains { $0.location.path.hasSuffix("removed.txt") } && grid.incompleteDetail?.contains("无权限") == true)
            try r.check("跨 Unicode 形式筛选", try await rows(w).map(\.name) == ["Café.txt"])
        case "exfat", "exfat-weak":
            let seed = options.values["phase"] == "seed"
            let weak = options.scenario == "exfat-weak"
            let key = try await ui.work { try exfat($0, seed: seed, weak: weak) }
            if weak { try r.check("仅对测试挂载点模拟无 UUID", key.hasPrefix("weak:exfat:")) }
            try r.check(seed ? "ExFAT 不存 inode，卸载保留" : "重启后挂到 share-1，恢复再卸载", !key.isEmpty, key)
        case "offline":
            let uuid = try await ui.work { try disk($0) }
            try r.check("卸载后离线保留，重挂后可读，已卸载清理", !uuid.isEmpty, uuid)
        case "corrupt":
            let intact = try await ui.work { db in
                guard let url = db.recovered else { return false }
                let old = try Data(contentsOf: url.appendingPathComponent("user.sqlite"))
                let id = try db.create("已恢复")
                return try db.contents().groups.first?.id == id && old == Data("FolderLens damaged fixture".utf8)
            }
            try r.check("原库逐字节保留、新库可写、用户收到提示", intact && ui.notice?.contains("损坏") == true)
        case "restart":
            guard let source = options.root else { throw VerificationError("缺少夹具") }
            let phase = options.values["phase"]
            let folder = db.directory.appendingPathComponent("photos", isDirectory: true)
            if phase == "seed" {
                try r.check("首次启动等待", b.root == nil && ui.items.groups.isEmpty && ui.items.views.isEmpty)
                let id = try await ui.work { db in
                    let id = try db.create("重启收藏")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let files = try (0..<120).map { i in
                        let url = folder.appendingPathComponent("red\(i).png")
                        try FileManager.default.copyItem(at: source.appendingPathComponent("A/red.png"), to: url)
                        return url
                    }
                    try db.change(files, groups: [id], removing: false)
                    return id
                }
                try await loadItems()
                b.openCollection(id)
                w.showDetails()
                var query = b.query
                query.search = "red"
                query.filter.formats = ["png"]
                query.sort = .size
                query.ascending = false
                b.change(query)
                try await ready()
                grid.select(index: 0)
                try r.check("首次启动写入", grid.selected == [0])
                grid.select(index: 91)
                grid.jump(to: 85)
                try await ui.save("重启视图")
                try r.check("多屏收藏深处退出", grid.selected == [91] && (grid.firstVisible ?? 0) > 60)
            } else if phase == "deep" {
                try await ready()
                try r.check("第二进程恢复收藏与视图", ui.items.groups.count == 1 && ui.items.views.count == 1 &&
                            ui.items.groups.first?.id == b.collection && b.results.count == 120)
                try r.check("会话从顶部开始", grid.selected.isEmpty && grid.firstVisible == 0 && grid.details &&
                            b.query.search == "red" && b.query.sort == .size && !b.query.ascending && b.query.filter.formats == ["png"])
                ui.openView(ui.items.views[0].id)
                try await ready()
                try r.check("显式打开恢复选中", grid.selected == [91] && (grid.firstVisible ?? 0) > 60)
                b.open(folder)
                try await ready()
                grid.select(index: 90)
                grid.jump(to: 80)
                try r.check("普通目录深处退出", (grid.firstVisible ?? 0) > 60 && grid.selected == [90])
            } else if phase == "folder" {
                try await ready()
                try r.check("普通目录重启", b.root?.path == folder.path && b.results.count == 120 && grid.selected.isEmpty &&
                            grid.firstVisible == 0 && grid.details && b.query.search == "red" && b.query.filter.formats == ["png"])
                try await ui.work { _ in try FileManager.default.moveItem(at: folder, to: folder.deletingLastPathComponent().appendingPathComponent("moved")) }
            } else if phase == "missing" || phase == "denied" {
                try await waitUntil("失败状态", timeout: .seconds(5)) { !b.isScanning }
                let denied = phase == "denied"
                guard case .failed = b.scanState else { throw VerificationError("失败根被忽略") }
                try r.check("重启提示 " + (phase ?? ""), grid.emptyMessage?.contains(denied ? "系统设置" : "无法读取") == true)
                try await ui.work { _ in
                    if !denied { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                    try FileManager.default.setAttributes([.posixPermissions: denied ? 0o700 : 0], ofItemAtPath: folder.path)
                }
                if denied {
                    let key = ui.items.groups[0].id
                    b.openCollection(key)
                    try await ready()
                    try await ui.work { try $0.edit(key, view: false, rename: nil) }
                }
            } else if phase == "stale" {
                try r.check("已删收藏夹仅提示一次", ui.notice?.contains("已删除") == true && b.root == nil)
            } else {
                let saved = try await ui.work { try $0.load() }
                try r.check("无效会话已清理", saved == nil && ui.notice == nil && b.root == nil)
            }
        case "collections":
            guard let source = options.root else { throw VerificationError("缺少夹具") }
            let id = try await ui.work { db in
                let id = try db.create("跨目录")
                let hidden = db.directory.appendingPathComponent("not-a-member", isDirectory: true)
                try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
                try Data([2]).write(to: hidden.appendingPathComponent("unlisted.txt"))
                let extra = try db.create("第二组")
                let urls = try (0..<139).map { i in
                    let url = db.directory.appendingPathComponent("note\(i).txt")
                    try Data([1]).write(to: url)
                    return url
                } + ["A/red.png", "C/blue.png", "A/B/green.jpg"].map { source.appendingPathComponent($0) }
                try db.change(urls, groups: [id, extra], removing: false)
                try db.change(Array(urls.prefix(5)), groups: [extra], removing: true)
                guard try db.memberships(urls[0]) == [id], try db.memberships(urls[10]) == [id, extra] else {
                    throw VerificationError("批量关系错误")
                }
                try db.edit(extra, view: false, rename: "临时")
                try db.edit(extra, view: false, rename: nil)
                return id
            }
            try await loadItems()
            let excluded = try await ui.work { db in
                let second = try db.create("排除")
                try db.change([source.appendingPathComponent("A/red.png"), source.appendingPathComponent("yellow.jpg")],
                              groups: [second], removing: false)
                return second
            }
            let traversals = Atomic<Int>(0)
            b.traversalProbe = { traversals.wrappingAdd(1, ordering: .relaxed) }
            b.open(source)
            var tags = b.query
            tags.filter.includeGroups = [id, excluded]
            b.change(tags)
            try await ready()
            try r.check("目录包含命中任一收藏夹", b.results.count == 4)
            try r.check("普通目录遍历探针有效", traversals.load(ordering: .relaxed) > 0)
            traversals.store(0, ordering: .relaxed)
            tags.filter.excludeGroups = [excluded]
            b.change(tags)
            try await ready()
            let remaining = try await rows(w)
            try r.check("排除优先", Set(remaining.map(\.name)) == ["green.jpg", "blue.png"])
            tags.filter = BasicFilter()
            b.change(tags)
            w.category(.all)
            var sizes = [Int]()
            b.onScanStateChanged { [weak b] in
                if let b, b.isScanning, b.results.count > 0 { sizes.append(b.results.count) }
            }
            b.openCollection(id)
            try await ready()
            r.metric("firstBatch", sizes.first ?? -1)
            r.metric("members", b.results.count)
            try r.check("分批且不遍历来源", sizes.first == UserLibrary.batchSize && b.results.count == 142)
            try r.check("来源目录遍历次数为零", traversals.load(ordering: .relaxed) == 0)
            r.metric("sourceTraversals", traversals.load(ordering: .relaxed))
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            b.collectionProbe = { _ = gate.wait(timeout: .now() + 8) }
            b.openCollection(id)
            try await waitUntil("首批核验暂停", timeout: .seconds(5)) { b.isScanning && b.results.count == 64 }
            let epoch = b.rootEpoch
            grid.select(index: 34)
            grid.jump(to: 28)
            let anchor = grid.firstVisible
            let offset = grid.visibleOffset
            let anchorID = anchor.flatMap(b.results.id)
            let focused = grid.previewID
            ui.quick(58)
            try await waitUntil("核验中移除", timeout: .seconds(5)) { b.reconciling }
            b.collectionProbe = nil
            gate.signal()
            try await ready()
            try await waitUntil("翻页回调", timeout: .seconds(5)) { grid.settled }
            let restoredAnchor = grid.firstVisible.flatMap(b.results.id)
            let detail = "epoch \(epoch)/\(b.rootEpoch), focus \(String(describing: focused))/\(String(describing: grid.previewID)), anchor \(anchor ?? -1)/\(grid.firstVisible ?? -1) ID \(anchorID ?? -1)/\(restoredAnchor ?? -1), count \(b.results.count)"
            try r.check("详情首批刷新后行数据可读", (try await rows(w)).count == 141)
            try r.check("首批移除保留代次、选择和位置", b.rootEpoch == epoch && focused != nil && grid.previewID == focused &&
                        b.results.count == 141 && anchorID != nil && restoredAnchor == anchorID &&
                        abs(grid.visibleOffset - offset) < 1 && (anchor ?? 0) > 0, detail)
            w.category(.images)
            w.sort(.name, false)
            try await ready()
            let files = try await rows(w)
            try r.check("跨目录分类与排序", files.map(\.name) == ["red.png", "green.jpg", "blue.png"] &&
                        files.allSatisfy { $0.relativePath == $0.url.path })
            w.showDetails()
            try await waitUntil("详情", timeout: .seconds(5)) { grid.settled }
            try r.check("详情菜单", grid.context(at: 0)?.items.filter { !$0.isSeparatorItem }.map(\.title) == ["收藏所选文件…", "加入收藏夹", "从收藏夹移除"])
            grid.select(index:0)
            w.windowPreview()
            try await waitUntil("首图", timeout: .seconds(5)) { w.viewing && w.viewer.displayedID == b.results.id(at: 0) }
            w.viewer.move(.next)
            try await waitUntil("切图", timeout: .seconds(5)) { w.viewer.displayedID == b.results.id(at: 1) }
            w.exitViewer()
            let retained = grid.previewID
            _ = try await ui.work { try $0.change([files[2].url], groups: [id], removing: true) }
            b.refresh()
            try await ready()
            try r.check("移除其他成员后保留选择", retained != nil && grid.previewID == retained && b.results.count == 2)
            _ = try await ui.work { try $0.change([files[2].url], groups: [id], removing: false) }
            b.refresh()
            try await ready()
            var query = b.query
            query.search = "blue"
            b.change(query)
            try await ready()
            try r.check("搜索", try await rows(w).map(\.name) == ["blue.png"])
        case "stars":
            guard let source = options.root else { throw VerificationError("缺少夹具") }
            let id = try await ui.work { try $0.create("星标") }
            try await loadItems()
            b.open(source)
            try await ready()
            // 原版星标：第一次打开“收藏所选文件”，之后收藏到最近选定的收藏夹；已收藏的点按即从全部收藏夹移除。
            var picks = 0
            ui.collectChoice = { _ in picks += 1; return ([id], nil, false) }
            w.window?.makeFirstResponder(grid.document)
            grid.select(index: 0)
            try await waitUntil("网格", timeout: .seconds(5)) { grid.settled }
            guard let item = grid.collectionView.item(at: grid.path(0)) as? GridItem else { throw VerificationError("无网格项") }
            try r.check("键盘焦点显示星标", !item.cell.star.isHidden &&
                        grid.context(at: 0)?.items.filter { !$0.isSeparatorItem }.count == 3)
            try shortcut("s", code: 1, command: false)
            try await waitUntil("首次打开收藏对话框", timeout: .seconds(5)) { item.cell.starred && picks == 1 }
            try r.check("记住目标收藏夹", ui.quickUsed && ui.quickTargets == [id])
            for mode in [NSAppearance.Name.aqua, .darkAqua] {
                w.window?.appearance = NSAppearance(named: mode)
                try await r.snapshot(mode == .aqua ? "light" : "dark", w.window?.contentView?.superview)
            }
            grid.select(index: 1)
            guard let next = grid.collectionView.item(at: grid.path(1)) as? GridItem else { throw VerificationError("无第二项") }
            next.cell.star.performClick(nil)
            try await waitUntil("复用", timeout: .seconds(5)) { next.cell.starred }
            try r.check("复用时提示收藏到", w.transientNote == "已收藏到：星标", w.transientNote ?? "")
            next.cell.star.performClick(nil)
            try await waitUntil("取消", timeout: .seconds(5)) { !next.cell.starred }
            try r.check("取消收藏提示", w.transientNote == "已取消收藏。", w.transientNote ?? "")
            let links = try await ui.work { try $0.members(id) }
            try r.check("一次选择，复用及取消", picks == 1 && links.count == 1 && item.cell.starred)
            try await waitUntil("星标缓存", timeout: .seconds(5)) { ui.starReady }
            let loads = ui.starLoads
            var lit = true
            for _ in 0..<100 {
                grid.refreshStars()
                lit = lit && item.cell.starred
            }
            try r.check("连续刷新 100 次保持点亮", lit)
            try r.check("单元格未再次加载星标", ui.starLoads == loads)
            r.metric("starLoads", loads)
            let url = try await rows(w)[0].url
            let second = try await ui.work { db in
                let group = try db.create("也属于")
                try db.create("不属于")
                try db.change([url], groups: [group], removing: false)
                return group
            }
            ui.refresh()
            ui.loadStars()
            try await waitUntil("多收藏", timeout: .seconds(5)) {
                ui.items.groups.count == 3 && ui.memberships(item.starPath ?? "") == [id, second]
            }
            ui.quick(0)
            try await waitUntil("从全部收藏夹移除", timeout: .seconds(5)) {
                !item.cell.starred && ui.memberships(item.starPath ?? "").isEmpty
            }
            let remaining = try await ui.work { db in (try db.members(id).count, try db.members(second).count) }
            try r.check("移除不改目标、不弹对话框", remaining == (0, 0) && picks == 1 && ui.quickTargets == [id])
            // 目标收藏夹被删除后，星标重新打开对话框。
            try await ui.work { try $0.edit(id, view: false, rename: nil) }
            ui.refresh()
            try await waitUntil("收藏夹删除", timeout: .seconds(5)) { ui.items.groups.count == 2 }
            ui.collectChoice = { _ in picks += 1; return ([second], nil, false) }
            ui.quick(0)
            try await waitUntil("重新选择目标", timeout: .seconds(5)) { item.cell.starred && picks == 2 }
            try r.check("新目标", ui.quickTargets == [second], ui.quickTargets.description)
        case "saved-view":
            let folder = try await ui.work { db in
                let folder = db.directory.appendingPathComponent("files", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for i in 0..<300 { try Data([1]).write(to: folder.appendingPathComponent("note\(i).txt")) }
                return folder
            }
            b.open(folder)
            w.category(.text)
            var query = b.query
            query.search = "note"
            query.filter.minimum = 1
            query.filter.formats = ["txt"]
            query.sort = .name
            query.ascending = false
            b.change(query)
            try await ready()
            grid.select(index: 107)
            grid.jump(to: 100)
            let position = grid.firstVisible
            let selected = try await rows(w)[107].url
            try await ui.save("深处")
            try await waitUntil("视图上架", timeout: .seconds(5)) { ui.items.views.count == 1 }
            let id = ui.items.views[0].id
            w.category(.images)
            w.showGrid()
            ui.openView(id)
            try await ready()
            try r.check("恢复分类、筛选、排序、详情、选中和锚点", b.query == query && grid.details &&
                        grid.selected == [107] && grid.firstVisible == position && (position ?? 0) > 80)
            r.metric("anchor", position ?? -1)
            try await ui.work { _ in try Data([1, 2, 3]).write(to: selected) }
            ui.openView(id)
            try await ready()
            try r.check("变化文件不选中", grid.selected.isEmpty)
            let state = try await ui.work { db in try JSONDecoder().decode(SavedBrowser.self, from: db.load(id)!) }
            ui.apply(state)
            w.showGrid()
            try await ready()
            try r.check("用户切换模式取消恢复", !grid.details && grid.selected.isEmpty && grid.firstVisible == 0)
            grid.selectAllFiles()
            try await ui.save("有限选择")
            let capped = try await ui.work { db in
                guard let key = try db.contents().views.first(where: { $0.name == "有限选择" })?.id,
                      let data = try db.load(key) else { throw VerificationError("书签丢失") }
                return try JSONDecoder().decode(SavedBrowser.self, from: data)
            }
            try r.check("全选只保存有限项", grid.selected.count == 300 && capped.selection.count == UserLibrary.bookmarkLimit)
            var attempts = 0
            var stillRestoring = false
            ui.restoreProbe = {
                attempts += 1
                if attempts == 1, let catalog = b.catalog, let results = b.results as? Snapshot {
                    b.presentForMeasurement(catalog, results)
                } else { stillRestoring = ui.restoring }
            }
            ui.apply(state)
            try await ready()
            try r.check("版本重试保持恢复状态", attempts == 2 && stillRestoring)
            var obsolete = false
            let notice = ui.notice
            ui.restoreProbe = {
                b.open(root.appendingPathComponent("fixtures/colors", isDirectory: true))
                try await waitUntil("切换关闭旧库", timeout: .seconds(5)) { b.hasSummary }
                obsolete = true
                throw VerificationError("已过期的旧库错误")
            }
            ui.apply(state)
            try await waitUntil("过期回调", timeout: .seconds(5)) { obsolete }
            ui.restoreProbe = nil
            try r.check("过期读取错误不弹窗", !ui.restoring && ui.notice == notice)
            let doomed = try await ui.work { try $0.create("待删除") }
            ui.refresh()
            try await loadItems()
            var old = state
            old.query.filter.includeGroups = [doomed]
            old.query.filter.excludeGroups = [doomed]
            ui.apply(old)
            try await ready()
            let persisted = try JSONEncoder().encode(old)
            try await ui.work { db in
                try db.save(persisted, name: "待清理")
                try db.edit(doomed, view: false, rename: nil)
            }
            ui.refresh()
            try await waitUntil("清除失效筛选", timeout: .seconds(5)) { !b.query.filter.usesGroups && b.results.count == 300 }
            let cleaned = try await ui.work { db in
                guard let key = try db.contents().views.first(where: { $0.name == "待清理" })?.id,
                      let data = try db.load(key) else { throw VerificationError("视图丢失") }
                return try JSONDecoder().decode(SavedBrowser.self, from: data)
            }
            ui.apply(old)
            try await ready()
            try r.check("删除同步清理当前与保存条件，旧视图打开也去除", !cleaned.query.filter.usesGroups && !b.query.filter.usesGroups)
            var lost = state
            lost.directory = folder.appendingPathComponent("不存在", isDirectory: true)
            ui.apply(lost)
            try await waitUntil("缺失根", timeout: .seconds(5)) { !b.isScanning }
            if case .failed = b.scanState { try r.check("缺失根显示失败", grid.emptyMessage?.contains("无法读取") == true) }
            else { throw VerificationError("缺失根被当成空目录") }
        default: throw VerificationError(options.scenario)
        }
        try await r.snapshot("library", w.window?.contentView?.superview)
    }
}
