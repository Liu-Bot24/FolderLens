import AppKit
import FolderLensCore

// 只在验证时记录同步操作的墙钟耗时。心跳按恢复执行时的阶段记录，包含之前的布局和调度。
@MainActor
final class SoakTiming {
    static weak var current: SoakTiming?
    private(set) var maxima = [String:Double]()
    static func measure<T>(_ name:String, _ action:() -> T) -> T {
        guard let current else { return action() }
        let start = CACurrentMediaTime()
        let result = action()
        current.maxima[name] = max(current.maxima[name] ?? 0,(CACurrentMediaTime()-start)*1000)
        return result
    }
    func flush(_ pulse:MainPulse,_ r:VerificationRunner.Recorder,minute:Int) {
        for (prefix,values) in [("sync.",maxima),("gap.",pulse.phaseGaps)] {
            for (name,value) in values {
                let key = prefix+name
                if r.series[key] == nil { r.series[key] = Array(repeating:0,count:minute-1) }
                r.series[key]?.append(value)
            }
            for key in Array(r.series.keys) where key.hasPrefix(prefix) && r.series[key]?.count != minute {
                r.series[key]?.append(0)
            }
        }
        maxima.removeAll(keepingCapacity:true)
        pulse.resetMinute()
    }
}

extension VerificationRunner {
    private static func footprintMiB() throws -> Double {
        var info = task_vm_info_data_t()
        let size = MemoryLayout.size(ofValue:info)/MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(size)
        let status = withUnsafeMutablePointer(to:&info) { p in
            p.withMemoryRebound(to:integer_t.self,capacity:size) {
                task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count)
            }
        }
        guard status == KERN_SUCCESS else { throw VerificationError("物理占用采样失败") }
        return Double(info.phys_footprint)/1048576
    }

    private static func recordViews(_ root:NSView?,_ r:Recorder) {
        var views = 0, layers = 0, tracking = 0, constraints = 0
        var areas = [String:Int]()
        func visit(_ view:NSView) {
            views += 1
            if view.layer != nil { layers += 1 }
            tracking += view.trackingAreas.count
            if !view.trackingAreas.isEmpty {
                let key = view is NSButton && view.superview is GridCellView ? "star" : String(describing:type(of:view))
                areas[key,default:0] += view.trackingAreas.count
            }
            constraints += view.constraints.count
            view.subviews.forEach { visit($0) }
        }
        if let root { visit(root) }
        let minute = r.series["elapsedSeconds"]?.count ?? 0
        for (name,value) in areas {
            let key = "tracking."+name
            if r.series[key] == nil { r.series[key] = Array(repeating:0,count:max(0,minute-1)) }
            r.series[key]?.append(Double(value))
        }
        for key in Array(r.series.keys) where key.hasPrefix("tracking.") && r.series[key]?.count != minute {
            r.series[key]?.append(0)
        }
        for (key,value) in [("views",views),("layerBackedViews",layers),("trackingAreas",tracking),("constraints",constraints)] {
            r.series[key,default:[]].append(Double(value))
        }
    }

    nonisolated private static func processCounts() throws -> (Int,Int) {
        var task = proc_taskinfo()
        let bytes = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(getpid(),PROC_PIDTASKINFO,0,&task,bytes) == bytes else {
            throw VerificationError("线程计数失败")
        }
        var size = 4096
        while size <= 1048576 {
            var buffer = [UInt8](repeating:0,count:size)
            let n = buffer.withUnsafeMutableBytes { proc_pidinfo(getpid(),PROC_PIDLISTFDS,0,$0.baseAddress,Int32(size)) }
            let stride = MemoryLayout<proc_fdinfo>.stride
            guard n > 0 else { throw VerificationError("描述符计数失败") }
            if Int(n)+stride < size { return (Int(task.pti_threadnum),Int(n)/stride) }
            size *= 2
        }
        throw VerificationError("描述符超过采样范围")
    }

    private static func slope(_ values: [Double]) -> Double {
        let mid = Double(values.count-1)/2
        var numerator = 0.0, denominator = 0.0
        for (i,y) in values.enumerated() {
            let x = Double(i)-mid
            numerator += x*y
            denominator += x*x
        }
        return numerator/denominator
    }

    static func soak(_ options: Options,_ r: Recorder,_ w: MainWindowController) async throws {
        guard let minutes = Int(options.values["minutes"] ?? "30"), minutes > 0,
              let db = w.browser.library else { throw VerificationError("分钟数或隔离库无效") }
        let scratch = db.directory.appendingPathComponent("watched",isDirectory:true)
        let group = try await Task.detached {
            try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:false)
            return try db.create("稳定性")
        }.value
        w.libraryUI.quickTargets = [group]
        w.libraryUI.quickUsed = true
        w.libraryUI.refresh()
        w.category(.all)
        let toolbar = w.window?.toolbar
        let pulse = MainPulse(), start = ContinuousClock.now
        let timing = SoakTiming()
        SoakTiming.current = timing
        defer { SoakTiming.current = nil }
        var peaks = [String:Int]()
        func jobs() -> [String:Int] {
            ["thumbnail":max(w.grid.thumbnails.pendingCount,w.grid.thumbnails.operations),
             "cover":MediaLoader.shared.pending,"metadata":Attributes.active.load(ordering:.relaxed),
             "decode":w.viewer.operations+w.preview.operations]
        }
        let sampler = Task {
            while !Task.isCancelled {
                peaks.merge(jobs(),uniquingKeysWith:max)
                try await Task.sleep(for:.milliseconds(25))
            }
        }
        defer { pulse.stop(); sampler.cancel() }
        var cycles = 0, completedClips = 0
        for minute in 1...minutes {
            pulse.phase = "disk"
            let deadline = start + .seconds(minute*60)
            let disk = StressDisk(db.directory,minute % 2 == 1 ? "APFS" : "ExFAT")
            try await disk.attach(create:minute <= 2)
            do {
                if minute <= 2 {
                    let from = fixturesRoot.appendingPathComponent("viewer/01.jpg",isDirectory:false)
                    try await Task.detached { try FileManager.default.copyItem(at:from,to:disk.point.appendingPathComponent("01.jpg")) }.value
                }
                w.browser.open(disk.point)
                try await waitUntil("映像就绪",timeout:.seconds(10)) { w.browser.hasSummary && w.browser.results.count == 1 }
                try await disk.detach()
            } catch { try? await disk.detach(); throw error }
            try await waitUntil("拔盘",timeout:.seconds(6)) { w.browser.disconnected }
            repeat {
                completedClips += try await mixedCycle(w,scratch,group,pulse)
                cycles += 1
            } while ContinuousClock.now < deadline - .seconds(26)

            pulse.phase = "drain"
            // 每次用相同的根、视图和排空条件对比，避免把大图与文本的工作集差值当成泄漏。
            w.browser.open(fixturesRoot.appendingPathComponent("viewer",isDirectory:true))
            try await waitUntil("排空",timeout:.seconds(10)) { w.browser.hasSummary && drained(w) }
            try await Task.sleep(until:deadline,clock:.continuous)
            let counts = try await Task.detached { try processCounts() }.value
            r.series["elapsedSeconds",default:[]].append(Double(ms(.now-start))/1000)
            r.series["rssMiB",default:[]].append(try residentMiB())
            r.series["footprintMiB",default:[]].append(try footprintMiB())
            r.series["history",default:[]].append(Double(w.browser.historyCount))
            recordViews(w.window?.contentView?.superview,r)
            r.series["threads",default:[]].append(Double(counts.0))
            r.series["fds",default:[]].append(Double(counts.1))
            r.series["maxMainGapMs",default:[]].append(pulse.minuteMax)
            r.series["disclosures",default:[]].append(Double(w.tree.disclosureCount))
            r.series["cycles",default:[]].append(Double(cycles))
            r.series["silentClips",default:[]].append(Double(completedClips))
            for (name,n) in jobs() {
                r.series[name,default:[]].append(Double(n))
                r.series[name+"Peak",default:[]].append(Double(peaks[name] ?? 0))
            }
            peaks.removeAll()
            timing.flush(pulse,r,minute:minute)
            let data = try JSONSerialization.data(withJSONObject:r.series,options:.sortedKeys)
            let file = options.outputDirectory.appendingPathComponent("series.json",isDirectory:false)
            try await Task.detached { try data.write(to:file,options:.atomic) }.value
        }
        if minutes > 1 {
            for key in ["maxMainGapMs","footprintMiB","rssMiB","threads","fds"] {
                guard let series = r.series[key] else { continue }
                r.metric(key+"Trend",slope(series))
                if minutes >= 7 { r.metric(key+"PerMinute",slope(Array(series.dropFirst(5)))) }
            }
        }
        r.metric("cycles",cycles)
        r.metric("minutes",minutes)
        try r.check("静音片段全部自然播放完成",completedClips == cycles*2 && completedClips>0)
        try r.check("浏览工具栏复用并恢复",toolbar != nil && w.window?.toolbar === toolbar && !w.modes.isHidden &&
                    toolbar?.items.contains { $0 === w.modes } == true &&
                    toolbar?.items.contains { ["编码","viewerBack","viewerZoom"].contains($0.itemIdentifier.rawValue) } == false)
        let buttons = r.series["disclosures"] ?? []
        try r.check("侧栏按钮数量有界",buttons.allSatisfy { $0 > 0 && $0 < 100 })
        try pulse.check(r)
        try r.check("完成全部分钟、任务排空",cycles >= minutes && drained(w) && jobs().values.allSatisfy { $0 == 0 })
        guard minutes >= 10 else { return } // 短跑只作功能冒烟，不报告稳定性结论。
        for name in ["rssMiB","threads","fds"] {
            let series = Array(r.series[name]!.dropFirst(5))
            let rate = slope(series)
            r.metric(name+"PerMinute",rate)
            if name == "rssMiB" {
                try r.check("预热后 RSS 上升不超过 1 MiB/分钟",rate <= 1)
            } else {
                let delta = series.suffix(3).sorted()[1] - series.prefix(3).sorted()[1]
                try r.check(name+" 无持续增长",rate <= 0.1 && delta <= 1,"斜率 \(rate)，首尾三点中位差 \(delta)")
            }
        }
    }

    private static func mixedCycle(_ w: MainWindowController,_ scratch: URL,_ group: String,_ pulse:MainPulse) async throws -> Int {
        var completedClips = 0
        let b = w.browser, g = w.grid, v = w.viewer, ui = w.libraryUI
        func browse(_ name: String) async throws {
            pulse.phase = "open."+name
            SoakTiming.measure("open") { b.open(fixturesRoot.appendingPathComponent(name,isDirectory:true)) }
            try await waitUntil("打开 "+name,timeout:.seconds(15)) { b.hasSummary && b.results.count > 0 }
        }
        func query(_ q: FileQuery) async throws {
            pulse.phase = "query"
            b.change(q)
            w.syncControls()
            try await waitUntil("应用查询",timeout:.seconds(10)) { !b.queryChanged && b.results.count > 0 }
        }
        try await browse("2000")
        for details in [false,true] {
            pulse.phase = details ? "table" : "grid"
            g.switchView(details:details)
            for i in stride(from:0,to:b.results.count,by:137) {
                g.jump(to:i)
                try await Task.sleep(for:.milliseconds(32))
            }
        }
        w.showGrid()
        try await browse("viewer")
        var q = FileQuery()
        q.search = "jpg"
        q.filter.formats = ["jpg"]
        q.sort = .size
        q.ascending = false
        q.grouping = FolderGrouping()
        try await query(q)
        try await query(FileQuery())
        try await waitUntil("星标就绪",timeout:.seconds(4)) { ui.starReady }
        pulse.phase = "stars"
        for add in [true,false] {
            ui.quick(0)
            try await waitUntil("收藏增删",timeout:.seconds(4)) { ui.memberships("01.jpg").contains(group) == add }
        }
        g.select(index:0)
        pulse.phase = "image"
        SoakTiming.measure("enterImage") { w.enterViewer(0) }
        for i in [0,1,2,1,0] {
            if i != v.index { v.perform(i > v.index ? .next : .previous) }
            try await waitUntil("翻页",timeout:.seconds(5)) { v.displayedID == b.results.id(at:i) }
            v.perform(.zoomIn)
            try await Task.sleep(for:.milliseconds(80))
            v.perform(.fit)
        }
        pulse.phase = "exit."+pulse.phase
        SoakTiming.measure(pulse.phase) { w.exitViewer() }
        try await browse("raw-samples")
        q = FileQuery()
        q.filter.advanced = [.width:Bounds(1)]
        try await query(q)
        let raw = try await rows(w)
        guard let index = raw.firstIndex(where:{ $0.kind == .raw }) else { throw VerificationError("缺少 RAW") }
        pulse.phase = "raw"
        SoakTiming.measure("enterRaw") { w.enterViewer(index) }
        try await waitUntil("RAW 显示",timeout:.seconds(8)) { v.displayedID == b.results.id(at:index) }
        pulse.phase = "exit."+pulse.phase
        SoakTiming.measure(pulse.phase) { w.exitViewer() }
        try await query(FileQuery())
        try await browse("media")
        let media = try await rows(w)
        for name in ["01-video.mp4","06-audio.m4a"] {
            guard let i = media.firstIndex(where:{ $0.name == name }) else { throw VerificationError(name) }
            pulse.phase = name.hasSuffix("mp4") ? "video" : "audio"
            g.select(index:i)
            let pane = w.preview.media
            try await waitUntil("媒体信息",timeout:.seconds(8)) { pane.file?.name == name && pane.info != nil }
            pane.playPause()
            try await playing(pane,video:name.hasSuffix(".mp4"))
            guard pane.player?.isMuted == true else {
                pane.stopPlayback()
                throw VerificationError("长测播放器没有静音")
            }
            // Play the whole eight-second piece. Repeated partial starts used
            // to turn the beginning of every clip into a short alert sound.
            try await waitUntil("静音播放至自然结束",timeout:.seconds(14)) {
                pane.ended && pane.player?.rate == 0 && pane.player?.isMuted == true
            }
            completedClips += 1
            SoakTiming.measure("stopPlayback") { pane.stopPlayback() }
            guard pane.player == nil else { throw VerificationError("停播失败") }
        }
        try await browse("reading")
        let texts = try await rows(w)
        for name in ["utf8.txt","sample.md"] {
            guard let i = texts.firstIndex(where:{ $0.name == name }) else { throw VerificationError(name) }
            pulse.phase = name.hasSuffix("md") ? "markdown" : "text"
            SoakTiming.measure("enterReader") { w.enterViewer(i) }
            try await waitUntil("阅读",timeout:.seconds(6)) { v.reading && v.reader.page != nil }
            if name.hasSuffix(".md") {
                try await waitUntil("排版",timeout:.seconds(6)) { v.reader.formatted != nil }
            }
            v.reader.text.scrollToEndOfDocument(nil)
            pulse.phase = "exit."+pulse.phase
            SoakTiming.measure(pulse.phase) { w.exitViewer() }
        }
        pulse.phase = "changes"
        b.open(scratch)
        try await waitUntil("监听夹具",timeout:.seconds(4)) { b.hasSummary }
        let target = scratch.path+"/test.jpg", source = fixturesRoot.path+"/viewer/"
        for path in ["01.jpg","13.jpg",""] {
            let previous = b.reconciliations
            try await Task.detached {
                if path.isEmpty { try external("/bin/rm",[target]) }
                else { try external("/bin/cp",[source+path,target]) }
            }.value
            try await waitUntil("外部增删改",timeout:.seconds(6)) {
                b.reconciliations > previous && !b.reconciling && b.results.count == (path.isEmpty ? 0 : 1)
            }
        }
        return completedClips
    }
}
