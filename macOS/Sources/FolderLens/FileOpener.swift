import AppKit
import FolderLensCore

/// 原版 OpenPath：打开文件夹时直接浏览它；打开单个文件时浏览它所在的文件夹并选中它。
/// 显式打开文件使用中性的浏览条件（全部类型、无搜索），保留分组和视图方式。
/// 列表在扫描过程中分批出现，文件一出现就选中；扫描结束仍找不到时说明原因。
/// 期间用户换了位置或自己选了文件，这次打开就作废。
@MainActor
final class FileOpener {
    private unowned let host: MainWindowController
    private struct Pending {
        let ticket: UInt64
        let name: String
        let epoch: UInt64
        let selection: UInt64
        let opening: FinderOpening?
    }
    private var pending: Pending?
    private var ticket: UInt64 = 0
    private var looking = false
    /// 最近一次打开失败的说明，供验证读取。
    private(set) var notice: String?
    var waiting: Bool { pending != nil }

    init(host: MainWindowController) {
        self.host = host
        host.browser.onScanStateChanged { [weak self] in self?.consume() }
    }

    private enum Target: Sendable { case directory, file, missing }

    func open(_ url: URL, opening: FinderOpening? = nil) {
        let url = url.standardizedFileURL
        ticket &+= 1
        let ticket = ticket
        pending = nil
        notice = nil
        if let opening {
            opening.ready(in:host) { [weak self,weak opening] order in
                guard let self, let opening, self.ticket == ticket else { return }
                host.inBrowser { [weak self] in
                    guard let self, self.ticket == ticket else { return }
                    self.openFile(url,ticket:ticket,opening:opening,order:order)
                }
            }
            return
        }
        Task { [weak self] in
            let target = await Task.detached(priority: .userInitiated) { () -> Target in
                var info = stat()
                guard stat(url.path, &info) == 0 else { return .missing }
                return info.st_mode & S_IFMT == S_IFDIR ? .directory : .file
            }.value
            guard let self, ticket == self.ticket else { return }
            switch target {
            case .missing:
                fail("无法打开“\(url.lastPathComponent)”：路径不存在或无法访问。")
            case .directory:
                host.browser.open(URL(fileURLWithPath: url.path, isDirectory: true))
            case .file:
                host.inBrowser { [weak self] in
                    guard let self, self.ticket == ticket else { return }
                    self.openFile(url,ticket:ticket)
                }
            }
        }
    }

    private func openFile(_ url: URL, ticket: UInt64, opening: FinderOpening? = nil, order:FinderOrder = FinderOrder()) {
        if opening != nil {
            let library = host.libraryUI
            library.externalImageSession = library.externalImageSession ?? .init(previous:library.session)
        }
        let b = host.browser, g = host.grid
        let parent = URL(fileURLWithPath: url.deletingLastPathComponent().path, isDirectory: true)
        var query = FileQuery(category: .all)
        query.grouping = b.query.grouping
        if opening != nil { query.sort = order.sort; query.ascending = order.ascending }
        if Category.media.includes(.of(fileName:url.lastPathComponent)) {
            query.ordinary = true
            query.maxLevels = b.query.maxLevels
        } else {
            query.ordinary = b.query.ordinary
        }
        // 保留是否显示隐藏文件，不悄悄显示全部隐藏文件。
        query.filter.hidden = b.query.filter.hidden
        let details = g.details
        if b.collection != nil || b.root?.standardizedFileURL.path != parent.path {
            b.open(parent,initialQuery:query)
        } else { b.change(query) }
        host.searchItem.searchField.stringValue = ""
        host.viewChoices[.all] = details
        g.switchView(details: details)
        host.syncControls()
        pending = Pending(ticket: ticket, name: url.lastPathComponent, epoch: b.rootEpoch, selection: g.selectionRevision, opening:opening)
        consume()
    }

    private func fail(_ text: String) {
        notice = text
        host.libraryUI.report(text)
    }

    private func consume() {
        guard let p = pending, !looking else { return }
        let b = host.browser, g = host.grid
        func recover() {
            if let opening = p.opening {
                opening.stop()
                host.window?.makeKeyAndOrderFront(nil)
            }
            pending = nil
        }
        guard p.epoch == b.rootEpoch, p.selection == g.selectionRevision else { recover(); return }
        if case .failed = b.scanState, !b.queryChanged {
            recover()
            fail("当前已加载的文件中没有找到“\(p.name)”，请先处理文件夹扫描错误。")
            return
        }
        guard !b.queryChanged, let catalog = b.catalog else { return }
        let results = b.results, revision = b.resultsRevision, finished = !b.isScanning
        if p.opening != nil && (!finished || b.showingFirstPage) { return }
        let name = p.opening?.current.lastPathComponent ?? p.name
        let cache = p.opening?.frames ?? [:]
        looking = true
        Task { [weak self] in
            let (index,ready) = await Task.detached(priority: .userInitiated) { () -> (Int?,[Int64:(ScannedFile,DecodedImage)]) in
                guard let ids = try? catalog.matchingPaths(Array(Set([name]+cache.keys.map(\.lastPathComponent)))),
                      let id = ids[name] else { return (nil,[:]) }
                var frames = [Int64:(ScannedFile,DecodedImage)]()
                if !cache.isEmpty, let rows = try? catalog.read(Array(ids.values)) {
                    for (key,row) in rows {
                        var st = stat()
                        guard let fit = cache[row.url], !row.placeholder, lstat(row.url.path,&st) == 0,
                              ImageTiles.stamp(st) == fit.stamp else { continue }
                        frames[key] = (row,fit.image)
                    }
                }
                return (results.index(of:id),frames)
            }.value
            guard let self else { return }
            looking = false
            guard pending?.ticket == p.ticket else { consume(); return }
            guard revision == b.resultsRevision, p.epoch == b.rootEpoch, p.selection == g.selectionRevision else {
                consume()
                return
            }
            if let opening = p.opening, name != opening.current.lastPathComponent { consume(); return }
            if let index {
                pending = nil
                g.select(index: index)
                if let opening = p.opening {
                    if !opening.escaped { host.viewer.seedOpeningFrames(ready) }
                    opening.handoff(host,at:index)
                }
                else if let window = host.window, !host.viewing { window.makeFirstResponder(g.document) }
            } else if finished {
                recover()
                fail("没有在列表中找到“\(p.name)”。它可能已移动、无法访问，或是隐藏文件。")
            }
        }
    }
}
