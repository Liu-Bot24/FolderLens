import AppKit
import FolderLensCore

extension VerificationRunner {
    private nonisolated static func million(_ base: URL, flat: Bool) throws -> (Catalog, Snapshot, Double, Double) {
        let root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let catalog = try Catalog(root: root, directory: base)
        let count = 1_000_000
        let start = CACurrentMediaTime()
        for lower in stride(from: 0, to: count, by: 512) {
            try autoreleasepool {
                let batch = (lower..<min(count, lower + 512)).reversed().map { i -> ScannedFile in
                    let name = "照片 \(i)." + (i % 4 == 0 ? "jpg" : "txt")
                    let path = flat ? name : "相册 \(i / 1000)/" + name
                    return ScannedFile(url: root.appendingPathComponent(path, isDirectory: false),
                        relativePath: path, name: name, kind: .of(fileName: name),
                        byteSize: Int64(i * 7919 % 1000000),
                        modified: Date(timeIntervalSince1970: Double(1700000000 + i * 37 % 999983)))
                }
                try catalog.store(batch, generation: 1)
            }
        }
        let stored = CACurrentMediaTime()
        let snapshot = try catalog.snapshot()
        return (catalog, snapshot, (stored - start) * 1000, (CACurrentMediaTime() - stored) * 1000)
    }

    // Compare identical foreground SQL with and without a running idle job.
    // Keep this separate from the interactive name-sort and scrolling timers.
    private nonisolated static func probes(_ db: Catalog) throws -> [String: Double] {
        var search = FileQuery(), filter = FileQuery(), sort = FileQuery()
        search.search = "\"照片 9999\""
        filter.filter.minimum = 999_900
        sort.sort = .size
        var times: [String: Double] = [:]
        for (key, query, count) in [("searchMs", search, 111), ("filterMs", filter, 100),
                                    ("sizeSortMs", sort, 1_000_000)] {
            let began = CACurrentMediaTime()
            let snapshot = try db.snapshot(query: query, cancellation: CancellationFlag())
            times[key] = (CACurrentMediaTime() - began) * 1000
            guard snapshot.count == count else { throw VerificationError("\(key): \(snapshot.count) != \(count)") }
        }
        return times
    }

    private enum NameScenario: String, CaseIterable {
        case flat, cold, prebuilt, during
        var prefix: String { self == .cold ? "firstNameSort" : rawValue + "NameSort" }
    }

    static func scale(_ options: Options, _ r: Recorder, _ w: MainWindowController) async throws {
        guard let path = options.values["data-dir"], let window = w.window else { throw VerificationError("no data directory") }
        if let value = options.values["inspector-width"], let width = Double(value), (260...660).contains(width) {
            w.positionInspector(width:width)
        }
        r.metric("inspectorWidth",w.preview.view.frame.width)
        let base = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try await Task.detached { try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false) }.value
        do {
            // A fresh catalog for every phase keeps the first-use measurements
            // independent without clearing tables or changing production state.
            for scenario in NameScenario.allCases {
                let (db, snapshot, write, build) = try await Task.detached { try million(base, flat: scenario == .flat) }.value
                if scenario == .flat {
                    r.metric("flatWriteMs", write)
                    r.metric("flatSnapshotMs", build)
                }
                if scenario == .cold {
                    r.metric("writeMs", write)
                    r.metric("snapshotMs", build)
                    let lookup = try await Task.detached {
                        let start = CACurrentMediaTime()
                        for i in 0..<512 {
                            let position = (i * 7919 + 997_611) % snapshot.count
                            guard let id = snapshot.id(at: position), snapshot.index(of: id) == position,
                                  snapshot.index(of: -id) == nil else { throw VerificationError("文件位置反查错误") }
                        }
                        return (CACurrentMediaTime() - start) * 1000
                    }.value
                    r.metric("reverseLookup1024Ms", lookup)
                }
                do {
                    try await controls(db, snapshot, r, w, window, scenario)
                } catch {
                    w.browser.abandonScan()
                    try? await Task.detached { try db.close() }.value
                    throw error
                }
                w.browser.abandonScan()
                try await Task.detached { try db.close() }.value
            }
        } catch {
            try? await Task.detached { try FileManager.default.removeItem(at: base) }.value
            throw error
        }
        try await Task.detached { try FileManager.default.removeItem(at: base) }.value
    }

    private static func controls(_ db: Catalog, _ snapshot: Snapshot, _ r: Recorder,
                                 _ w: MainWindowController, _ window: NSWindow, _ scenario: NameScenario) async throws {
        let g = w.grid, b = w.browser
        let layout = g.collectionView.collectionViewLayout as! AdaptiveGridLayout
        var failures: [String] = []
        func record(_ key: String, _ time: Double, _ limit: Double) {
            r.metric(key, time)
            if time > limit { failures.append("\(key) \(time) > \(limit)") }
        }
        func display() {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func loaded(_ i: Int) -> Bool {
            guard let id = snapshot.id(at: i), let frame = g.frame(at: i),
                  frame.intersects(g.document.visibleRect) else { return false }
            if g.details {
                guard let cell = g.table.view(atColumn: 0, row: i, makeIfNecessary: false) as? DetailCell else { return false }
                return cell.rowID == id && cell.loaded && cell.textField?.stringValue.hasPrefix("照片 \(i).") == true
            }
            guard let item = g.collectionView.item(at: g.path(i)) as? GridItem else { return false }
            return item.rowID == id && (item.view as? GridCellView)?.title.hasPrefix("照片 \(i).") == true
        }
        func visiblePageLoaded(_ index: Int) -> Bool {
            guard loaded(index) else { return false }
            if g.details {
                let range = g.table.rows(in: g.table.visibleRect)
                return range.length > 0 && (range.location..<range.upperBound).allSatisfy { loaded($0) }
            }
            return g.collectionView.indexPathsForVisibleItems().allSatisfy { loaded(g.ordinal($0)) }
        }
        func page(_ index: Int) async throws {
            let start = CACurrentMediaTime()
            display()
            while !g.settled || !visiblePageLoaded(index) {
                if CACurrentMediaTime() - start > 10 {
                    throw VerificationError("page \(index) details=\(g.details) visible=\(g.document.visibleRect) frame=\(String(describing: g.frame(at: index))) first=\(String(describing: g.firstVisible))")
                }
                try await Task.sleep(for: .milliseconds(1))
                display()
            }
            display()
        }
        func measureProbes() async throws {
            let times = try await Task.detached(priority: .userInitiated) { try probes(db) }.value
            for (key, value) in times { r.metric(scenario.rawValue + "." + key, value) }
        }
        func measureNameSort() async throws {
            // Album numbers preserve ascending basename order. Reverse direction
            // so the old page cannot be mistaken for the name-sorted page.
            let capture = b.willReplace, replace = b.didReplace
            var publishing = 0.0, replaced = 0.0
            var early: Double?, firstDraw: Double?
            b.willReplace = { publishing = CACurrentMediaTime(); capture?() }
            b.didReplace = { indexes in
                replace?(indexes)
                replaced = CACurrentMediaTime()
                if b.showingFirstPage && b.results.count == 256 && b.results.id(at: 0) == snapshot.id(at: snapshot.count-1) {
                    early = replaced
                }
            }
            defer { b.willReplace = capture; b.didReplace = replace }
            let began = CACurrentMediaTime()
            var previous = began, maxGap = 0.0
            var published: Double?
            var displayMax = 0.0, maxAt = 0.0
            w.sort(.name, false)
            while true {
                try await Task.sleep(for: .milliseconds(4))
                if case .failed(let error) = b.scanState { throw VerificationError(error) }
                var ready = false
                if b.showingFirstPage || !b.queryChanged {
                    if !b.queryChanged && published == nil { published = CACurrentMediaTime() }
                    let drawing = CACurrentMediaTime()
                    display()
                    displayMax = max(displayMax, (CACurrentMediaTime() - drawing) * 1000)
                    let range = g.table.rows(in: g.table.visibleRect)
                    ready = g.settled && range.location == 0 && range.length > 0 &&
                        (0..<range.upperBound).allSatisfy { i in
                            let number = snapshot.count - 1 - i
                            let cell = g.table.view(atColumn: 0, row: i, makeIfNecessary: false) as? DetailCell
                            return cell?.rowID == snapshot.id(at: number) && cell?.loaded == true &&
                                cell?.textField?.stringValue.hasPrefix("照片 \(number).") == true
                        }
                }
                let now = CACurrentMediaTime()
                if (now - previous) * 1000 > maxGap {
                    maxAt = (now - began) * 1000
                    maxGap = (now - previous) * 1000
                }
                previous = now
                if ready && firstDraw == nil { firstDraw = now }
                if ready && !b.queryChanged { break }
                if now - began > 45 { throw VerificationError("name publication did not settle") }
                if let published, now - published > 10 {
                    throw VerificationError("name sort did not display reversed rows: \(g.table.visibleRect)")
                }
            }
            guard let result = b.results as? Snapshot else { throw VerificationError("missing measured snapshot") }
            for (key, value) in result.nameTimings { r.metric(scenario.rawValue + "." + key, value) }
            let startThrough = result.nameTimings["startThrough"] ?? -1
            let endThrough = result.nameTimings["endThrough"] ?? -1
            switch scenario {
            case .flat:
                try r.check("flat order reused", result.nameTimings["sharedPathOrder"] == 1)
                try r.check("exact first page published before completion", early != nil && early! < publishing)
                if let early { r.metric("flatFirstPublishMs", (early-began)*1000) }
                if let firstDraw { r.metric("flatFirstDrawMs", (firstDraw-began)*1000) }
            case .cold:
                try r.check("cold starts with no keys", startThrough == 0 && endThrough == Double(snapshot.count))
            case .prebuilt:
                try r.check("no foreground extension", startThrough == Double(snapshot.count) &&
                            endThrough == startThrough && result.nameTimings["planMs"] == nil)
            case .during:
                try r.check("foreground finished a partial build", startThrough > 0 &&
                            startThrough < Double(snapshot.count) && endThrough == Double(snapshot.count))
            }
            if scenario != .flat {
                try r.check("deep selection preserved after name sort",g.selected == IndexSet(integer: snapshot.count-1-910_000))
            }
            r.metric(scenario.prefix + "BeforePublishMs", (publishing - began) * 1000)
            r.metric(scenario.prefix + "ReplaceMs", (replaced - publishing) * 1000)
            r.metric(scenario.prefix + "DisplayMaxMs", displayMax)
            r.metric(scenario.prefix + "MaxPauseEndMs", maxAt)
            r.metric(scenario.prefix + "Ms", (previous - began) * 1000)
            record(scenario.prefix + "MaxPauseMs", maxGap, 50)
            try r.check(scenario.rawValue + " name sort displayed", b.query.sort == .name && b.results.count == snapshot.count &&
                b.results.id(at: 0) == snapshot.id(at: snapshot.count - 1) &&
                b.results.id(at: snapshot.count - 1) == snapshot.id(at: 0))
            try await r.snapshot(scenario == .cold ? "name-sort" : scenario.rawValue + "-name-sort", window.contentView?.superview)
        }

        func reset() async throws {
            b.presentForMeasurement(db, .empty)
            try await waitUntil("empty between controls", timeout: .seconds(5)) { b.results.count == 0 && g.settled }
            g.filesReset()
        }

        try r.check("catalog size", snapshot.count == 1_000_000)
        if scenario == .flat {
            g.switchView(details: true)
            window.makeFirstResponder(g.document)
            b.presentForMeasurement(db,snapshot)
            w.syncControls()
            try await page(0)
            try await measureNameSort()
            let replace = b.didReplace
            var selectedEarly = false
            b.didReplace = { indexes in
                replace?(indexes)
                if b.showingFirstPage {
                    g.selectAllFiles()
                    selectedEarly = g.selected.isEmpty
                }
            }
            defer { b.didReplace = replace }
            w.sort(.name,true)
            try await waitUntil("select all after first page", timeout: .seconds(10)) { !b.queryChanged }
            try r.check("partial list never selected as complete",selectedEarly && g.selected.count == snapshot.count)
            b.didReplace = replace
            try await reset()
            try r.check("flat time budgets", failures.isEmpty, failures.joined(separator: ", "))
            return
        }
        if scenario != .cold {
            g.switchView(details: true)
            window.makeFirstResponder(g.document)
            guard let job = b.presentForMeasurement(db, snapshot, prebuild: true) else {
                throw VerificationError("finished catalog did not schedule prebuild")
            }
            defer { job.abandon() }
            w.syncControls()
            try await page(0)
            g.select(index: 910_000)
            try await page(910_000)
            try await waitUntil("background batches", timeout: .seconds(15)) { job.through > 0 || job.elapsedMs != 0 }
            try r.check("background started", job.through > 0 && job.elapsedMs == 0)
            if scenario == .prebuilt {
                let startRow = g.firstVisible ?? -1
                let startThrough = job.through
                var longest = 0.0, previous = CACurrentMediaTime()
                let began = previous
                var steps = 0
                while job.elapsedMs == 0 {
                    g.document.scroll(NSPoint(x: 0, y: g.document.visibleRect.minY + 96))
                    display()
                    try await Task.sleep(for: .milliseconds(4))
                    let now = CACurrentMediaTime()
                    longest = max(longest, (now - previous) * 1000)
                    previous = now
                    steps += 1
                    if now - began > 60 { throw VerificationError("prebuild stalled at \(job.through)") }
                }
                r.metric("namePrebuildMs", job.elapsedMs)
                r.metric("namePrebuildScrollSteps", steps)
                record("namePrebuildScrollMaxMs", longest, 50)
                try r.check("scroll overlapped prebuild", steps > 1 && (g.firstVisible ?? -1) > startRow &&
                            job.elapsedMs > 0 && startThrough < job.through && job.through == Int64(snapshot.count))
                // Match the same deep selection and settled viewport as the cold run.
                g.select(index: 910_000)
                try await page(910_000)
                try await Task.sleep(for: .milliseconds(250))
            } else {
                try await measureProbes()
                try r.check("queries during prebuild", job.elapsedMs == 0 && job.through > 0)
                try await waitUntil("partial name keys", timeout: .seconds(30)) {
                    job.through >= 250_000 || job.elapsedMs != 0
                }
                r.metric("namePrebuildThroughAtSwitch", Int(job.through))
                try r.check("switch during prebuild", job.elapsedMs == 0 && job.through < Int64(snapshot.count))
            }
            try await measureNameSort()
            try await waitUntil("idle writer retired", timeout: .seconds(5)) { job.elapsedMs != 0 }
            try r.check("idle writer caught up", job.elapsedMs > 0 && job.through == Int64(snapshot.count))
            try await reset()
            try r.check(scenario.rawValue + " time budgets", failures.isEmpty, failures.joined(separator: ", "))
            return
        }
        for details in [false, true] {
            let key = details ? "details" : "grid"
            g.switchView(details: details)
            window.makeFirstResponder(g.document)
            display()
            layout.maxPrepareMs = 0
            var start = CACurrentMediaTime()
            b.presentForMeasurement(db, snapshot)
            try await page(0)
            record(key + "FirstMs", (CACurrentMediaTime() - start) * 1000, 500)
            let count = details ? g.table.numberOfRows : g.collectionView.numberOfItems(inSection: 0)
            try r.check(key + " real row count", count == snapshot.count)
            start = CACurrentMediaTime()
            g.jump(to: 900_000)
            try await page(900_000)
            record(key + "DeepMs", (CACurrentMediaTime() - start) * 1000, 100)
            let oldWidth = g.scrollView.bounds.width
            var frame = window.frame
            frame.size.width += details ? 90 : -90
            start = CACurrentMediaTime()
            window.setFrame(frame, display: true)
            display()
            record(key + "WidthMs", (CACurrentMediaTime() - start) * 1000, 50)
            try r.check(key + " resized content", oldWidth != g.scrollView.bounds.width)
            if !details {
                record("gridPrepareMs", layout.maxPrepareMs, 50)
                try r.check("layout prepared", layout.maxPrepareMs > 0)
            }
            g.jump(to: 900_000)
            try await page(900_000)
            if !details {
                let size = g.frame(at:900_000)?.size
                try r.check("深处改变窗口宽度后实际卡片尺寸正确",size == layout.itemSize,
                            "viewport=\(g.document.visibleRect) expected=\(layout.itemSize) actual=\(String(describing:size))")
            }
            // Include drawing, queued page completions and scheduling latency.
            // A main-actor heartbeat also samples gaps between scroll steps.
            var longest = 0.0
            var last = CACurrentMediaTime()
            var drawMax = 0.0
            for _ in 0..<120 {
                let y = g.document.visibleRect.minY + 96
                g.document.scroll(NSPoint(x: 0, y: y))
                display()
                drawMax = max(drawMax,(CACurrentMediaTime()-last)*1000)
                try await Task.sleep(for: .milliseconds(4))
                let now = CACurrentMediaTime()
                longest = max(longest, (now - last) * 1000)
                last = now
            }
            r.metric(key+"DrawingMaxMs",drawMax)
            record(key + "ScrollMaxMs", longest, 50)
            try r.check(key + " advanced", (g.firstVisible ?? 0) > 900_100,
                        "first=\(g.firstVisible ?? -1) viewport=\(g.document.visibleRect) tile=\(layout.itemSize)")
            try await r.snapshot(key, window.contentView?.superview)
            // Snapshot encoding yields to AppKit. Re-establish and verify the
            // actual shortcut target immediately before timing the menu action.
            let action = #selector(NSText.selectAll(_:))
            r.metric(key + "FocusedBeforeSelectAll", window.firstResponder === g.document && window.isKeyWindow ? 1 : 0)
            try await prepareKeyboard(window)
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            let focused = window.makeFirstResponder(g.document)
            let target = NSApp.target(forAction: action) as? NSView
            try r.check(key + " shortcut target", focused && window.firstResponder === g.document && target === g.document,
                        "key=\(window.isKeyWindow) active=\(NSApp.isActive) front=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?") target=\(String(describing: target))")
            start = CACurrentMediaTime()
            let focus = g.firstVisible.flatMap(b.results.id(at:))
            try shortcut("a", code: 0)
            display()
            record(key + "SelectAllMs", (CACurrentMediaTime() - start) * 1000, 300)
            try r.check(key + " select all", g.selected.count == snapshot.count, "\(g.selected.count)")
            try r.check(key + " select all focuses viewport", focus != nil && g.previewID == focus &&
                        focus != snapshot.id(at: snapshot.count - 1))
            if !details {
                guard let path = g.collectionView.indexPathsForVisibleItems().first(where: { path in
                    guard let frame = g.frame(at: g.ordinal(path)) else { return false }
                    return g.document.visibleRect.insetBy(dx: 0, dy: 64).contains(frame)
                }), let item = g.collectionView.item(at: path) as? GridItem else {
                    throw VerificationError("missing selected grid item")
                }
                let cell = item.view as! GridCellView
                try await waitUntil("selected cell loaded", timeout: .seconds(5)) { g.settled && loaded(g.ordinal(path)) }
                display()
                let before = cell.drawCount
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
                try await waitUntil("display cycle for selection redraw", timeout: .seconds(2)) { cell.drawCount > before }
                try r.check("virtual highlight redrawn", item.rangeSelected && !item.isSelected && cell.drawCount > before,
                            "before=\(before) after=\(cell.drawCount) range=\(item.rangeSelected)")
            }
            g.jump(to: 150_000)
            try await page(150_000)
            let highlighted = details ? g.table.isRowSelected(150_000)
                : (g.collectionView.item(at: g.path(150_000))?.view as? GridCellView)?.isSelected == true
            try r.check(key + " selected offscreen row", highlighted)
            g.select(index: 910_000)
            try r.check(key + " single after all", g.selected == IndexSet(integer: 910_000))
            try await Task.sleep(for: .milliseconds(250))
            if details {
                try await measureProbes()
                try await measureNameSort()
            }
            try await reset()
        }
        try r.check("time budgets", failures.isEmpty, failures.joined(separator: ", "))
    }
}
