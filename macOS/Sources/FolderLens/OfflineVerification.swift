import AppKit
import FolderLensCore

/// 记录实际间隔，不减去 5 ms 定时器周期。直方图以 0.1 ms 向上取整。
@MainActor
final class MainPulse {
    private var timer: Timer?
    private var last = CACurrentMediaTime()
    private var bins = Array(repeating:0,count:2501)
    private(set) var maximum = 0.0
    var minuteMax = 0.0
    var phase = "setup"
    private(set) var phaseGaps = [String:Double]()
    func resetMinute() {
        minuteMax = 0
        phaseGaps.removeAll(keepingCapacity:true)
    }
    var samples: Int { bins.reduce(0,+) }
    var p99: Double {
        let target = Int(ceil(Double(samples)*0.99))
        var count = 0
        for (i,n) in bins.enumerated() {
            count += n
            if count >= target { return Double(i)/10 }
        }
        return maximum
    }
    init() {
        let pulse = Timer(timeInterval:0.005,repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(pulse,forMode:.common)
        timer = pulse
    }
    private func tick() {
        let now = CACurrentMediaTime(), gap = (now-last)*1000
        last = now
        bins[min(2500,Int(ceil(gap*10)))] += 1
        maximum = max(maximum,gap)
        minuteMax = max(minuteMax,gap)
        phaseGaps[phase] = max(phaseGaps[phase] ?? 0,gap)
    }
    func stop() { timer?.invalidate(); timer = nil }
    func check(_ r: VerificationRunner.Recorder) throws {
        tick()
        stop()
        r.metric("maxMainGapMs",maximum)
        r.metric("p99MainGapMs",p99)
        r.metric("samples",samples)
        try r.check("主线程最长间隔 < 250 ms、P99 < 50 ms",samples > 100 && maximum < 250 && p99 < 50)
    }
}

struct StressDisk: Sendable {
    let fs: String
    let point: URL
    let image: URL
    init(_ data: URL,_ fs: String, pointName:String? = nil, imageName:String? = nil) {
        self.fs = fs
        point = data.appendingPathComponent(pointName ?? "mount-"+fs,isDirectory:true)
        image = data.appendingPathComponent(imageName ?? fs+".dmg",isDirectory:false)
    }
    func attach(create: Bool = false) async throws {
        try await Task.detached {
            if create {
                try VerificationRunner.command("/usr/bin/hdiutil",["create","-size","256m","-fs",fs,"-volname","LENS9",image.path])
            }
            try FileManager.default.createDirectory(at:point,withIntermediateDirectories:true)
            try VerificationRunner.command("/usr/bin/hdiutil",["attach","-nobrowse","-mountpoint",point.path,image.path])
        }.value
    }
    func detach() async throws {
        try await Task.detached {
            try VerificationRunner.command("/usr/bin/hdiutil",["detach","-force",point.path])
        }.value
    }
}

extension VerificationRunner {
    static var fixturesRoot: URL {
        Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("fixtures",isDirectory:true)
    }

    static func drained(_ w: MainWindowController) -> Bool {
        w.grid.settled && w.grid.thumbnails.operations == 0 && w.preview.operations == 0 &&
        w.viewer.operations == 0 && MediaLoader.shared.pending == 0 && Attributes.active.load(ordering:.relaxed) == 0 &&
        !w.browser.isScanning && !w.browser.reconciling
    }

    static func slowFS(_ r: Recorder,_ w: MainWindowController) async throws {
        let b = w.browser, pulse = MainPulse()
        defer { pulse.stop(); b.probeDelay = nil }
        let entered = CancellationFlag(), returned = CancellationFlag()
        let gate = DispatchSemaphore(value:0)
        defer { gate.signal() }
        b.probeDelay = {
            entered.set()
            _ = gate.wait(timeout:.now()+35)
            returned.set()
        }
        let start = CACurrentMediaTime()
        b.open(fixturesRoot.appendingPathComponent("viewer",isDirectory:true))
        try await waitUntil("后台 stat 阻塞",timeout:.seconds(2)) { entered.isSet }
        try await waitUntil("卷超时",timeout:.seconds(5)) { b.disconnected }
        let elapsed = CACurrentMediaTime()-start
        r.metric("timeoutMs",elapsed*1000)
        try r.check("未等内核返回即提示",!returned.isSet && elapsed < 5 && w.grid.statusText.contains("超时"))
        try await r.snapshot("timeout",w.window?.contentView?.superview)
        b.probeDelay = nil
        b.refresh()
        try await waitUntil("阻塞时恢复",timeout:.seconds(5)) { b.hasSummary && b.results.count > 0 }
        let epoch = b.rootEpoch
        gate.signal()
        try await waitUntil("迟到读取返回",timeout:.seconds(2)) { returned.isSet }
        try await Task.sleep(for:.milliseconds(250))
        try r.check("迟到结果不覆盖新根",b.rootEpoch == epoch && b.hasSummary && b.results.count > 0)
        // 让实际扫描队列与后续根探测同时挂起，验证新根可以独立完成。
        let stalled = CancellationFlag(), scanGate = DispatchSemaphore(value:0)
        defer { scanGate.signal(); b.traversalProbe = nil }
        b.traversalProbe = {
            stalled.set()
            _ = scanGate.wait(timeout:.now()+30)
        }
        b.probeDelay = {
            if stalled.isSet { _ = scanGate.wait(timeout:.now()+30) }
        }
        let old = b.service
        b.refresh()
        try await waitUntil("扫描挂起",timeout:.seconds(4)) { stalled.isSet && b.isScanning }
        try await waitUntil("扫描中断线",timeout:.seconds(6)) { b.disconnected }
        b.traversalProbe = nil
        b.probeDelay = nil
        b.open(fixturesRoot.appendingPathComponent("2000",isDirectory:true))
        try await waitUntil("旧扫描挂起时切根",timeout:.seconds(8)) { b.hasSummary && b.results.count > 1000 }
        let idle = CancellationFlag()
        old.whenReady { _ in idle.set() }
        scanGate.signal()
        scanGate.signal()
        try await waitUntil("旧扫描退出",timeout:.seconds(4)) { idle.isSet }
        try r.check("阻塞扫描不占用新根写入队列",b.service !== old && b.results.count > 1000)
        try pulse.check(r)
    }

    static func offlineStress(_ r: Recorder,_ w: MainWindowController) async throws {
        guard let db = w.browser.library else { throw VerificationError("无隔离库") }
        let pulse = MainPulse()
        defer { pulse.stop() }
        w.category(.all)
        w.showGrid()
        for fs in ["APFS","ExFAT"] {
            let disk = StressDisk(db.directory,fs)
            try await disk.attach(create:true)
            do {
                try await detachCases(disk,db,r,w)
                try await remountState(disk,db,r,w)
                w.browser.open(fixturesRoot.appendingPathComponent("viewer",isDirectory:true))
                try await disk.detach()
            } catch {
                try? await disk.detach()
                throw error
            }
        }
        try pulse.check(r)
    }

    private static func detachCases(_ disk: StressDisk,_ db: UserLibrary,_ r: Recorder,_ w: MainWindowController) async throws {
        let root = disk.point, source = fixturesRoot, b = w.browser, v = w.viewer
        let group = try await Task.detached {
            let fm = FileManager.default
            for (from,to) in [("viewer-large/超大.jpg","a.jpg"),("media/01-video.mp4","b.mp4"),("reading/utf8.txt","c.txt")] {
                try fm.copyItem(at:source.appendingPathComponent(from),to:root.appendingPathComponent(to))
            }
            let id = try db.create(disk.fs)
            try db.change([root.appendingPathComponent("c.txt")],groups:[id],removing:false)
            return id
        }.value
        try await waitUntil("卷列表发现 "+disk.fs,timeout:.seconds(3)) { w.tree.volumePaths.contains(root.path) }
        b.open(root)
        try await waitUntil("首次挂载",timeout:.seconds(12)) { b.hasSummary && b.results.count == 3 }
        for mode in ["浏览","大图","视频","文本","扫描","收藏核验"] {
            let name = disk.fs+"-"+mode
            let gate = DispatchSemaphore(value:0), entered = CancellationFlag(), expired = CancellationFlag()
            defer { gate.signal(); b.collectionProbe = nil; b.traversalProbe = nil }
            let pause: @Sendable () -> Void = {
                entered.set()
                if gate.wait(timeout:.now()+15) == .timedOut { expired.set() }
            }
            switch mode {
            case "大图","视频","文本":
                let i = mode == "大图" ? 0 : mode == "视频" ? 1 : 2
                w.grid.select(index:i)
                w.enterViewer(i)
                if i == 0 {
                    try await waitUntil(name,timeout:.seconds(10)) { v.displayedID != nil && v.canvas.image != nil }
                } else if i == 1 { try await playing(v.media,video:true) }
                else { try await waitUntil(name,timeout:.seconds(6)) { v.reading && v.reader.page != nil } }
            case "浏览": w.grid.select(index:2)
            case "扫描":
                b.traversalProbe = pause
                b.refresh()
            case "收藏核验":
                b.collectionProbe = pause
                b.openCollection(group)
            default: break
            }
            if b.traversalProbe != nil || b.collectionProbe != nil {
                try await waitUntil(name+" 在途",timeout:.seconds(6)) { entered.isSet && b.isScanning }
            }
            if mode == "收藏核验" {
                try await waitUntil("可选择的核验批次",timeout:.seconds(2)) { b.results.count == 1 }
                w.grid.select(index:0)
            }
            let focus = w.grid.previewID
            try r.check(name+" 断线前选择",mode == "扫描" || focus != nil)
            try await disk.detach()
            let start = CACurrentMediaTime()
            b.collectionProbe = nil
            b.traversalProbe = nil
            gate.signal()
            try await waitUntil(name+" 侧栏移除",timeout:.seconds(3)) { !w.tree.volumePaths.contains(root.path) }
            r.metric(name+"RemoveMs",(CACurrentMediaTime()-start)*1000)
            try await waitUntil(name+" 离线",timeout:.seconds(6)) {
                (b.disconnected || (b.collection == group && w.grid.statusText.contains("卷离线"))) &&
                    !w.viewing && v.media.player == nil && drained(w)
            }
            // 在写入队列后排一个哨兵，确保旧扫描确实已退出。
            let idle = CancellationFlag()
            b.service.whenReady { _ in idle.set() }
            try await waitUntil("写入队列清空",timeout:.seconds(2)) { idle.isSet }
            var offline = false
            for _ in 0..<40 {
                let links = try await Task.detached { try db.members(group) }.value
                if links.count == 1 && links[0].issue == "卷离线" { offline = true; break }
                try await Task.sleep(for:.milliseconds(50))
            }
            let elapsed = (CACurrentMediaTime()-start)*1000
            r.metric(name+"Ms",elapsed)
            try r.check(name+" 退出读取、提示、收藏保留",!expired.isSet && offline && elapsed < 6000 &&
                !w.grid.statusText.contains("0 个文件") && w.grid.emptyMessage?.contains("不可用") == true &&
                (w.grid.statusText.contains("断开") || w.grid.statusText.contains("不可用")),w.grid.statusText)
            try await r.snapshot(name,w.window?.contentView?.superview)
            try await waitUntil(name+" 未恢复列表",timeout:.seconds(3)) {
                w.libraryUI.items.unresolved.contains { $0.group == group }
            }
            let starts = b.volumeRefreshes
            try await disk.attach()
            let reconnected = CACurrentMediaTime()
            try await waitUntil(name+" 自动重连",timeout:.seconds(3)) {
                b.hasSummary && !b.disconnected && b.results.count == (b.collection == nil ? 3 : 1) &&
                    w.tree.volumePaths.contains(root.path) && !w.libraryUI.items.unresolved.contains { $0.group == group } &&
                    (focus == nil || (w.grid.previewID == focus && w.grid.selected.first.flatMap(b.results.id) == focus))
            }
            r.metric(name+"RecoverMs",(CACurrentMediaTime()-reconnected)*1000)
            try r.check(name+" 无需手动刷新且保持 ID",b.volumeRefreshes == starts+1 && !w.grid.statusText.contains("离线"))
            let links = try await Task.detached { try db.members(group) }.value
            try r.check(name+" 刷新恢复",links.count == 1 && links[0].issue == nil)
        }
    }

    private static func remountState(_ disk:StressDisk,_ db:UserLibrary,_ r:Recorder,_ w:MainWindowController) async throws {
        let b = w.browser, g = w.grid, root = disk.point, fs = disk.fs
        let deep = root.appendingPathComponent("deep",isDirectory:true)
        let local = fixturesRoot.appendingPathComponent("viewer/01.jpg",isDirectory:false)
        let mixed = try await Task.detached {
            try FileManager.default.createDirectory(at:deep,withIntermediateDirectories:true)
            for i in 0..<180 { try Data([65]).write(to:deep.appendingPathComponent("\(i).txt")) }
            let group = try db.create(fs+" 跨卷")
            try db.change([local,root.appendingPathComponent("c.txt")],groups:[group],removing:false)
            return group
        }.value
        w.showDetails()
        b.open(deep)
        try await waitUntil("深目录就绪",timeout:.seconds(8)) { b.hasSummary && b.results.count == 180 && g.settled }
        g.select(index:72)
        g.jump(to:65)
        try await Task.sleep(for:.milliseconds(300))
        guard let focus = g.previewID, let anchor = g.firstVisible.flatMap(b.results.id), g.visibleOffset.isFinite else {
            throw VerificationError("无深处位置")
        }
        let offset = g.visibleOffset
        try await disk.detach()
        try await waitUntil("深目录离线",timeout:.seconds(3)) { b.disconnected && !w.tree.volumePaths.contains(root.path) }
        let starts = b.scanStarts
        try await disk.attach()
        try await disk.detach()
        try await disk.attach()
        let time = CACurrentMediaTime()
        for _ in 0..<24 {
            NSWorkspace.shared.notificationCenter.post(name:NSWorkspace.didMountNotification,object:NSWorkspace.shared,
                userInfo:[NSWorkspace.volumeURLUserInfoKey:root])
        }
        do {
            try await waitUntil("抖动恢复 "+fs,timeout:.seconds(3)) {
                b.hasSummary && b.results.count == 180 && g.previewID == focus && g.firstVisible.flatMap(b.results.id) == anchor &&
                    !w.libraryUI.items.unresolved.contains { $0.group == mixed }
            }
        } catch {
            throw VerificationError("\(fs) 抖动超时 卷存在 \(w.tree.volumePaths.contains(root.path)) 文件 \(b.results.count) 选择 \(String(describing:g.previewID))/\(focus) 锚点 \(String(describing:g.firstVisible.flatMap(b.results.id)))/\(anchor) 扫描 \(b.scanStarts-starts) \(b.volumeTrace.suffix(12))")
        }
        r.metric(fs+"BurstRecoverMs",(CACurrentMediaTime()-time)*1000)
        try await Task.sleep(for:.seconds(1))
        r.metric(fs+"BurstScans",b.scanStarts-starts)
        try r.check(fs+" 抖动合并并保留选择、滚动锚点", (1...2).contains(b.scanStarts-starts) && g.previewID == focus &&
                    g.firstVisible.flatMap(b.results.id) == anchor && abs(g.visibleOffset-offset)<1 && b.root == deep)

        // 原路径被另一块磁盘占用时不可恢复，原卷换挂载点后仍能按卷内相对路径定位。
        try await disk.detach()
        try await waitUntil("等待卷离线",timeout:.seconds(3)) { b.disconnected }
        let other = StressDisk(db.directory,fs,imageName:"other-"+fs+".dmg")
        let moved = StressDisk(db.directory,fs,pointName:"renamed-"+fs)
        let before = b.scanStarts
        try await other.attach(create:true)
        do {
            try await waitUntil("替代卷挂载",timeout:.seconds(3)) { w.tree.volumePaths.contains(root.path) }
            try await Task.sleep(for:.milliseconds(850))
            try r.check(fs+" 不按同名挂载点误恢复",b.disconnected && b.scanStarts == before &&
                w.libraryUI.items.unresolved.contains { $0.group == mixed })
            try await other.detach()
        } catch { try? await other.detach(); throw error }
        try await moved.attach()
        do {
            try await waitUntil("换挂载点后恢复 "+fs,timeout:.seconds(3)) {
                b.hasSummary && b.root?.path == moved.point.path+"/deep" && g.previewID == focus
            }
            let paths = try await rows(w)
            try r.check(fs+" 卷内相对路径不变且重新读页",paths.count == 180 &&
                paths.allSatisfy { $0.url.path.hasPrefix(moved.point.path+"/deep/") } &&
                g.firstVisible.flatMap(b.results.id) == anchor && abs(g.visibleOffset-offset)<1)
            try await moved.detach()
        } catch { try? await moved.detach(); throw error }
        try await waitUntil("新挂载点已断开",timeout:.seconds(3)) { b.disconnected }
        let gate = DispatchSemaphore(value:0), entered = CancellationFlag(), finished = CancellationFlag()
        defer { b.remountDelay = nil; gate.signal() }
        b.remountDelay = {
            entered.set()
            _ = gate.wait(timeout:.now()+6)
            finished.set()
        }
        try await disk.attach()
        try await waitUntil("挂载探测挂起",timeout:.seconds(3)) { entered.isSet }
        let newRoot = fixturesRoot.appendingPathComponent("viewer",isDirectory:true)
        b.open(newRoot)
        let epoch = b.rootEpoch
        try await waitUntil("仍能切到本地",timeout:.seconds(3)) { b.hasSummary && b.results.count > 0 }
        try r.check(fs+" 探测未返回时本地可浏览",!finished.isSet)
        b.remountDelay = nil
        gate.signal()
        try await waitUntil("过期卷核验结束",timeout:.seconds(3)) {
            finished.isSet && !w.libraryUI.items.unresolved.contains { $0.group == mixed }
        }
        try r.check(fs+" 迟到探测不替换用户新根",b.root == newRoot && b.rootEpoch == epoch && b.hasSummary)

        for editing in [false,true] {
            b.open(deep)
            try await waitUntil("重新打开",timeout:.seconds(5)) { b.hasSummary }
            try await disk.detach()
            try await waitUntil("混合收藏准备",timeout:.seconds(3)) { b.disconnected }
            b.openCollection(mixed)
            try await waitUntil("只显示本地成员",timeout:.seconds(4)) {
                b.hasSummary && b.results.count == 1 && w.libraryUI.items.unresolved.contains { $0.group == mixed }
            }
            g.select(index:0)
            try await waitUntil("本地选择",timeout:.seconds(3)) { g.dragReady }
            let id = g.previewID
            if editing {
                w.edits.rename()
                guard let field = w.edits.field else { throw VerificationError("编辑器未打开") }
                field.stringValue = "未完成的输入.jpg"
            } else {
                w.enterViewer(0)
                try await waitUntil("本地图像",timeout:.seconds(5)) { w.viewing && w.viewer.displayedID == id }
            }
            let scans = b.scanStarts
            try await disk.attach()
            try await waitUntil("活动期间发现卷",timeout:.seconds(3)) { w.tree.volumePaths.contains(root.path) }
            try await Task.sleep(for:.milliseconds(800))
            let active = editing ? w.edits.field?.stringValue == "未完成的输入.jpg" : w.viewing && w.viewer.displayedID == id
            try r.check(fs+(editing ? " 重命名不被打断" : " 查看器不被打断"),active && b.scanStarts == scans)
            if editing { w.edits.cancelEdit() } else { w.exitViewer() }
            try await waitUntil("结束操作后刷新",timeout:.seconds(3)) { b.hasSummary && b.results.count == 2 && !b.reconciling }
            try r.check(fs+" 延后刷新一次 "+String(editing),b.scanStarts == scans+1 && g.previewID == id)
        }
        // 仍在线的其他成员不会让离线项失去原 ID。换挂载点后拖出地址也应更新。
        guard let member = try await rows(w).firstIndex(where:{ $0.name == "c.txt" }) else {
            throw VerificationError("跨卷收藏缺少测试成员")
        }
        g.select(index:member)
        try await waitUntil("跨卷成员可拖出",timeout:.seconds(3)) { g.dragReady }
        let memberID = g.previewID
        try await disk.detach()
        try await waitUntil("局部离线",timeout:.seconds(3)) {
            b.hasSummary && b.results.count == 1 && w.grid.statusText.contains("卷离线")
        }
        try await moved.attach()
        do {
            try await waitUntil("收藏成员换路径恢复",timeout:.seconds(3)) {
                b.hasSummary && b.results.count == 2 && g.previewID == memberID && g.dragReady
            }
            let file = memberID.flatMap { g.selectionFiles[$0] }
            try r.check(fs+" 收藏 ID 和新挂载路径",memberID != nil && file?.url.path == moved.point.path+"/c.txt")
            try await moved.detach()
        } catch { try? await moved.detach(); throw error }
        try await waitUntil("收藏再次离线",timeout:.seconds(3)) { b.hasSummary && b.results.count == 1 }
        try await disk.attach()
        try await waitUntil("收藏回原位置",timeout:.seconds(3)) { b.hasSummary && b.results.count == 2 && g.previewID == memberID }

        // 自动恢复后手动刷新仍可使用。
        b.refresh()
        try await waitUntil("手动刷新",timeout:.seconds(5)) { b.hasSummary && b.results.count == 2 }
        w.showGrid()
    }
}
