import AppKit
import FolderLensCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var mainWindowController: MainWindowController?
    /// 启动过程中收到的打开请求，窗口建好后处理；它优先于恢复上次的会话。
    private var launchURLs: [URL] = []
    private(set) var opening: FinderOpening?
    var verificationOrder: FinderOrder?

    /// 拖到程序坞图标、访达“打开方式”或 `open -a FolderLens 路径`：文件夹直接浏览，文件打开所在文件夹并选中它。
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: \.isFileURL) else { return }
        opening?.stop()
        let picture = FileKind.of(fileName:url.lastPathComponent).hasImageThumbnail && !url.hasDirectoryPath
        opening = picture ? FinderOpening(file:url,hidden:mainWindowController?.browser.query.filter.hidden == true,
            verification:CommandLine.arguments.contains("--verify"),forcedOrder:verificationOrder) : nil
        guard let controller = mainWindowController else {
            launchURLs = [url]
            return
        }
        if opening == nil {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        controller.opener.open(url, opening:opening)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `--appearance dark|light` forces one appearance, for checking both looks
        // and for verification snapshots; without it the app follows the system.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--appearance"), i + 1 < args.count {
            NSApp.appearance = NSAppearance(named: args[i + 1] == "dark" ? .darkAqua : .aqua)
        }
        let setup = args.contains("--setup-access")
        let installed = Bundle.main.bundleURL.path == "/Applications/FolderLens.app"
        if installed && !args.contains("--verify") && !args.contains("--data-dir") &&
            (setup || (launchURLs.isEmpty && !args.contains("--open") && !UserDefaults.standard.bool(forKey:FinderAccess.key))) {
            NSApp.activate()
            Task {
                await Task.detached { FinderAccess.setup() }.value
                if setup && launchURLs.isEmpty { NSApp.terminate(nil) }
                else { startBrowser() }
            }
            return
        }
        startBrowser()
    }

    private func startBrowser() {
        let browser = BrowserController()
        browser.service.whenReady { [weak self] result in
            DispatchQueue.main.async {
                if case .failure(let error) = result {
                    let prefix = CommandLine.arguments.contains("--data-dir") ? "--data-dir" : "缓存目录"
                    FileHandle.standardError.write(Data("\(prefix) 无法使用：\(error.localizedDescription)\n".utf8))
                    exit(2)
                }
                self?.prepare(browser)
            }
        }
    }

    private func prepare(_ browser: BrowserController) {
        let base = browser.dataDir
        let verification = browser.verification
        let explicit = CommandLine.arguments.contains("--open")
        DispatchQueue(label: "FolderLens.Start").async { [weak self] in
            var store: ThumbnailStore?
            let result = Result { () -> (UserLibrary, LibraryContents, SavedBrowser?, String?, ViewerSettings) in
                let db = try UserLibrary(base: base, verificationRoot: verification
                    ? base?.deletingLastPathComponent().deletingLastPathComponent() : nil)
                Playlist.cleanup(db.directory.appendingPathComponent("playlists", isDirectory: true))
                store = try? ThumbnailStore(directory: db.directory.appendingPathComponent("thumbnails", isDirectory: true))
                store?.trim()
                let items = try db.contents()
                do {
                    let session = explicit ? nil : try db.load().map { try JSONDecoder().decode(SavedBrowser.self, from: $0) }
                    return (db, items, session, nil, ViewerSettings.read(db.directory))
                } catch { return (db, items, nil, "无法恢复会话：" + error.localizedDescription, ViewerSettings.read(db.directory)) }
            }
            DispatchQueue.main.async { [weak self, store] in
                guard let self else { return }
                switch result {
                case .success(let (db, items, session, warning, settings)):
                    browser.library = db
                    MediaLoader.shared.store = store
                    self.showBrowser(browser, items: items, session: session)
                    self.mainWindowController?.grid.thumbnails.store = store
                    self.mainWindowController?.applyPreferences(settings)
                    if let warning { self.mainWindowController?.libraryUI.report(warning) }
                case .failure(let error):
                    self.showBrowser(browser, items: LibraryContents(), session: nil)
                    self.mainWindowController?.libraryUI.report("用户数据库无法打开，收藏与保存功能不可用：" + error.localizedDescription)
                }
            }
        }
    }

    private func showBrowser(_ browser: BrowserController, items: LibraryContents, session: SavedBrowser?) {
        let controller = MainWindowController(browser: browser)
        mainWindowController = controller
        NSApp.mainMenu = buildMainMenu()
        // 原版启动后窗口最大化，Mac 上对应铺满屏幕可用区域（不进入系统全屏）。
        // 验证场景保持 1240×800 的固定窗口，计时门槛按这个尺寸设定；
        // parity 场景专门检查启动铺满。
        let scenario = VerificationRunner.parse(CommandLine.arguments)?.scenario
        if scenario == nil || scenario == "parity", let window = controller.window,
           let screen = window.screen ?? NSScreen.main {
            window.setFrame(screen.visibleFrame, display: false)
        }
        if opening != nil {
            // Keep the browser off screen until it can present the selected file.
            controller.window?.orderOut(nil)
        } else if scenario == "soak" {
            controller.window?.orderBack(nil)
        } else {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        let launch = launchURLs.first
        launchURLs = []
        controller.libraryUI.start(items, session: launch == nil ? session : nil)
        VerificationRunner.startIfRequested(browser: controller.browser, window: controller)
        // 原版 `--open <路径>`：文件夹直接浏览，文件打开所在文件夹并选中它。
        let args = CommandLine.arguments
        if let launch { controller.opener.open(launch, opening:opening) }
        else if let i = args.firstIndex(of: "--open"), i + 1 < args.count {
            controller.opener.open(URL(fileURLWithPath: (args[i + 1] as NSString).expandingTildeInPath))
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { mainWindowController?.browser.verification != true }

    private var closing = false
    private var cleaned = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !cleaned, let browser = mainWindowController?.browser else { return .terminateNow }
        // Avoid waiting in AppKit's modal termination loop when the quit
        // request itself came from a main-actor task.
        if !closing {
            closing = true
            opening?.stop()
            mainWindowController?.stopMedia()
            browser.abandonScan()
            let library = mainWindowController?.libraryUI
            // 先停止拷贝或移动，移除未完成的临时副本。
            mainWindowController?.transfer.finish { [weak self] in
                library?.finish { [weak self] in
                    browser.service.shutdown { [weak self] in
                        DispatchQueue.main.async {
                            self?.cleaned = true
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
        return .terminateCancel
    }

    @objc func openFolder(_ sender: Any?) { mainWindowController?.openFolderPanel(sender) }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 FolderLens", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 FolderLens", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 FolderLens", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "文件")
        let open = fileMenu.addItem(withTitle: "打开目录…", action: #selector(openFolder(_:)), keyEquivalent: "o")
        open.target = self
        fileMenu.addItem(.separator())
        mainWindowController?.fileActions.append(to: fileMenu)
        fileMenu.addItem(.separator())
        let refresh = fileMenu.addItem(withTitle: "刷新", action: #selector(MainWindowController.refresh(_:)), keyEquivalent: "r")
        refresh.target = mainWindowController
        fileMenu.addItem(withTitle: "停止扫描", action: #selector(MainWindowController.stop(_:)), keyEquivalent: ".").target = mainWindowController
        let goItem = NSMenuItem()
        let goMenu = NSMenu(title: "前往")
        for (title, key, action) in [
            ("后退", "[", #selector(MainWindowController.back(_:))),
            ("前进", "]", #selector(MainWindowController.forward(_:))),
            ("上一级", "\u{F700}", #selector(MainWindowController.up(_:))),
            ("编辑地址", "l", #selector(MainWindowController.focusAddress)),
            ("前往文件夹…", "g", #selector(MainWindowController.go(_:)))
        ] {
            let item = goMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = mainWindowController
            if key == "g" { item.keyEquivalentModifierMask = [.command, .shift] }
        }
        goItem.submenu = goMenu
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle:"撤销移到废纸篓",action:#selector(FileEdits.undoTrash),keyEquivalent:"z").target = mainWindowController?.edits
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        // 访达：按住 ⌥ 时“粘贴”变为“将项目移到这里”。
        let moveHere = editMenu.addItem(withTitle: "将项目移到这里", action: #selector(MainWindowController.moveItemsHere(_:)), keyEquivalent: "v")
        moveHere.keyEquivalentModifierMask = [.command, .option]
        moveHere.isAlternate = true
        let path = editMenu.addItem(withTitle:"复制文件路径",action:#selector(FileActions.copyPaths),keyEquivalent:"c")
        path.target = mainWindowController?.fileActions
        path.keyEquivalentModifierMask = [.command,.shift]
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        for (title, key, action) in [
            ("窗口预览 / 返回列表", "", #selector(MainWindowController.windowPreview)),
            ("全屏 / 窗口查看", "f", #selector(MainWindowController.fullPreview)),
            ("网格", "1", #selector(MainWindowController.showGrid)),
            ("详情", "2", #selector(MainWindowController.showDetails)),
            ("搜索文件名", "f", #selector(MainWindowController.focusSearch)),
            ("首项", "", #selector(MainWindowController.firstFile)),
            ("末项", "", #selector(MainWindowController.lastFile))
        ] {
            let item = viewMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = mainWindowController
            if action == #selector(MainWindowController.fullPreview) { item.keyEquivalentModifierMask = [.command,.control] }
        }
        mainWindowController?.appendPresentation(to: viewMenu)
        viewMenu.addItem(.separator())
        // 原版 Ctrl+Space。Mac 上 ⌃空格默认切换输入法，改用“预览”的幻灯片快捷键 ⇧⌘F。
        let slides = viewMenu.addItem(withTitle:"开始幻灯片",action:#selector(MainWindowController.slides),keyEquivalent:"f")
        slides.keyEquivalentModifierMask = [.command,.shift]
        slides.target = mainWindowController
        viewMenu.addItem(withTitle:"幻灯片设置…",action:#selector(MainWindowController.slideshowSettings),keyEquivalent:"").target = mainWindowController
        // 原版“查看”菜单的图片命令。B、R、⇧R 在查看器中直接按，不作菜单快捷键，以免在输入框中误触。
        viewMenu.addItem(.separator())
        for (title, key, command) in [("适应屏幕", "", ImageViewer.Command.toggleFit), ("原图 100%", "0", .actual),
                                      ("顺时针旋转", "", .rotateRight), ("逆时针旋转", "", .rotateLeft)] {
            let item = viewMenu.addItem(withTitle:title,action:#selector(MainWindowController.imageCommand(_:)),keyEquivalent:key)
            item.tag = command.rawValue
            item.target = mainWindowController
        }
        viewItem.submenu = viewMenu
        main.addItem(viewItem)
        main.addItem(goItem)
        // 原版菜单栏“筛选”：更多条件与目录排除、重新读取文件信息、清除筛选。
        let filterItem = NSMenuItem()
        let filterMenu = NSMenu(title: "筛选")
        for (title, key, action) in [
            ("筛选条件…", "f", #selector(MainWindowController.openFilter)),
            ("文件夹筛选…", "", #selector(MainWindowController.openFolderRules(_:))),
            ("重新读取文件信息", "", #selector(MainWindowController.fillMetadata(_:))),
            ("清除筛选", "", #selector(MainWindowController.clearFilters(_:)))
        ] {
            if action == #selector(MainWindowController.clearFilters(_:)) { filterMenu.addItem(.separator()) }
            let item = filterMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = mainWindowController
            if key == "f" { item.keyEquivalentModifierMask = [.command, .option] }
        }
        filterItem.submenu = filterMenu
        main.addItem(filterItem)
        // 原版菜单栏“工具”。
        let toolsItem = NSMenuItem()
        let toolsMenu = NSMenu(title: "工具")
        for (title, action) in [
            ("目录容量…", #selector(MainWindowController.showCapacity(_:))),
            ("播放器设置…", #selector(MainWindowController.playerSettings)),
            ("图片查看设置…", #selector(MainWindowController.viewerSettings)),
            ("播放筛选结果…", #selector(MainWindowController.playResults(_:)))
        ] {
            let item = toolsMenu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = mainWindowController
            if action == #selector(MainWindowController.playResults(_:)) {
                item.toolTip = "在播放器设置中选择支持 M3U8 的播放器后使用"
            }
        }
        toolsMenu.addItem(.separator())
        toolsMenu.addItem(withTitle: "缓存与诊断…", action: #selector(MainWindowController.showDiagnostics(_:)), keyEquivalent: "").target = mainWindowController
        toolsItem.submenu = toolsMenu
        let favorites = NSMenuItem()
        favorites.submenu = mainWindowController?.libraryUI.menu
        main.addItem(favorites)

        main.addItem(toolsItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        // 原版“帮助 → 使用帮助与快捷键 F1”。
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "帮助")
        helpMenu.addItem(withTitle: "FolderLens 使用帮助与快捷键", action: #selector(MainWindowController.showHelp(_:)), keyEquivalent: "?").target = mainWindowController
        helpItem.submenu = helpMenu
        main.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        return main
    }
}
