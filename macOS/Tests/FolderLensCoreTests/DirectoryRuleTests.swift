import Foundation
import Testing
@testable import FolderLensCore

/// 原版 DirectoryRules：文件夹筛选规则只看所在文件夹，例外保留优先，子文件夹按勾选继承。
@Suite struct DirectoryRuleTests {
    typealias Tree = DirectoryScannerTests.TempTree

    private func visible(_ rules: [DirectoryRule], _ relative: String, source: String? = nil) throws -> Bool {
        try DirectoryRuleSet(rules).isVisible(relative: relative, source: source ?? "/root/" + relative)
    }

    @Test func actionsTargetsAndChildren() throws {
        let cache = DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "CACHE")
        #expect(try !visible([cache], "A/cache"))
        #expect(try !visible([cache], "A/Cache/deep"))
        #expect(try visible([cache], "A/cached"))
        #expect(try visible([cache], ""))
        var shallow = cache
        shallow.includeChildren = false
        #expect(try visible([shallow], "A/cache/deep") && !visible([shallow], "A/cache"))
        let keep = DirectoryRule(action: .keep, target: .path, match: .equals, pattern: "A/cache/keep")
        #expect(try visible([cache, keep], "A/cache/keep/x") && !visible([cache, keep], "A/cache/other"))
        let only = DirectoryRule(action: .include, target: .path, match: .startsWith, pattern: "相册")
        #expect(try visible([only], "相册2024") && !visible([only], "其他") && !visible([only], ""))
        var disabled = cache
        disabled.enabled = false
        #expect(try visible([disabled], "A/cache"))
        let source = DirectoryRule(action: .exclude, target: .sourcePath, match: .equals, pattern: "/Volumes/NAS/照片/")
        #expect(try !DirectoryRuleSet([source]).isVisible(relative: nil, source: "/Volumes/NAS/照片/2024"))
        #expect(try DirectoryRuleSet([source]).isVisible(relative: nil, source: "/Volumes/NAS/视频"))
    }

    @Test func wildcardsRegexAndValidation() throws {
        let wild = DirectoryRule(action: .exclude, target: .name, match: .wildcard, pattern: "cache*")
        #expect(try !visible([wild], "x/cache01") && !visible([wild], "x/Cache") && visible([wild], "x/mycache"))
        let one = DirectoryRule(action: .exclude, target: .path, match: .wildcard, pattern: "A/?", includeChildren: false)
        #expect(try !visible([one], "A/b") && visible([one], "A/bc") && visible([one], "A/b/c"))
        let regex = DirectoryRule(action: .exclude, target: .name, match: .regex, pattern: "^\\d{4}$")
        #expect(try !visible([regex], "照片/2024") && visible([regex], "照片/2024年"))
        for bad in [DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "a/b"),
                    DirectoryRule(action: .exclude, target: .path, match: .equals, pattern: "/abs"),
                    DirectoryRule(action: .exclude, target: .path, match: .equals, pattern: "a/../b"),
                    DirectoryRule(action: .exclude, target: .name, match: .regex, pattern: "(a)\\1"),
                    DirectoryRule(action: .exclude, target: .name, match: .regex, pattern: "(?=x)"),
                    DirectoryRule(action: .exclude, target: .name, match: .regex, pattern: "(unclosed"),
                    DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "  ")] {
            #expect(throws: (any Error).self) { try bad.validate() }
        }
        #expect(throws: (any Error).self) { try DirectoryRuleSet(Array(repeating: wild, count: 65)) }
    }

    @Test func queryHidesFoldersAndPreviewCounts() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        let paths = ["top.jpg", "A/a.jpg", "A/cache/c1.jpg", "A/cache/c2.jpg", "B/b.jpg"]
        try db.store(paths.map { path in
            let url = tree.root.appendingPathComponent(path)
            return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent, kind: .of(fileName: path),
                               byteSize: 1, modified: nil)
        }, generation: 1)
        var q = FileQuery(category: .all)
        q.filter.rules = [DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "cache")]
        let s = try db.snapshot(query: q)
        let names = try db.read(Array(s.ids(in: 0..<10))).values.map(\.name)
        #expect(Set(names) == ["top.jpg", "a.jpg", "b.jpg"])
        #expect(s.counts.total == 3)
        #expect(try db.formats(for: q).reduce(0) { $0 + $1.count } == 3)
        q.filter.rules = [DirectoryRule(action: .include, target: .path, match: .equals, pattern: "A")]
        #expect(try db.snapshot(query: q).count == 3)
        let preview = try db.previewRules([DirectoryRule(action: .exclude, target: .name, match: .equals, pattern: "cache")])
        #expect(preview == RulePreview(shownFolders: 3, hiddenFolders: 1, shownFiles: 3, hiddenFiles: 2, examples: ["A/cache"]))
    }

    /// 原版 DirectoryScope：只浏览根目录内的某个文件夹，层级和“仅下一级”分组从这里算起。
    @Test func browseScopeLimitsResultsLevelsAndGroups() throws {
        let tree = try Tree()
        let db = try Catalog(root: tree.root, directory: tree.root)
        let paths = ["top.jpg", "A/a.jpg", "A/B/b.jpg", "A/B/C/c.jpg", "A0/x.jpg", "AB/y.jpg"]
        try db.store(paths.map { path in
            let url = tree.root.appendingPathComponent(path)
            return ScannedFile(url: url, relativePath: path, name: url.lastPathComponent, kind: .of(fileName: path),
                               byteSize: 1, modified: nil)
        }, generation: 1)
        func names(_ q: FileQuery) throws -> Set<String> {
            let s = try db.snapshot(query: q)
            return Set(try db.read(Array(s.ids(in: 0..<s.count))).values.map(\.name))
        }
        var q = FileQuery(category: .all)
        q.scope = "A"
        #expect(try names(q) == ["a.jpg", "b.jpg", "c.jpg"])
        #expect(try db.snapshot(query: q).counts.total == 3)
        q.maxLevels = 2
        #expect(try names(q) == ["a.jpg", "b.jpg"])
        q.maxLevels = 1
        #expect(try names(q) == ["a.jpg"])
        q.maxLevels = nil
        q.scopeDirect = true
        #expect(try names(q) == ["a.jpg"])
        q.scope = nil
        #expect(try names(q) == ["top.jpg"])
        q.scopeDirect = nil
        q.scope = "A"
        var grouping = FolderGrouping()
        grouping.nextOnly = true
        q.grouping = grouping
        #expect(try db.snapshot(query: q).folders.map(\.path).sorted() == ["A", "A/B"])
    }

    @Test func skippedFoldersAreNotScannedOrWatched() throws {
        let tree = try Tree()
        for name in ["keep.jpg", "Skip/a.jpg", "Skip/deep/b.jpg", "Other/Skip/c.jpg"] { try tree.file(name) }
        var files = Set<String>()
        var summary: ScanSummary?
        let scope = ScanScope(skip: ["Skip"])
        DirectoryScanner.run(root: tree.root, batchSize: 64, flushInterval: .seconds(60), isCancelled: { false },
                             emit: {
                                 if case .files(let batch) = $0 { files.formUnion(batch.map(\.relativePath)) }
                                 if case .finished(let s) = $0 { summary = s }
                             }, scope: scope)
        #expect(files == ["keep.jpg", "Other/Skip/c.jpg"])
        #expect(summary?.skippedFolders == 1)
        #expect(scope.excludes("Skip/deep") && !scope.excludes("Other/Skip") && !scope.excludes("Skipped"))
        #expect(try DirectoryScanner.checkedDirectory(root: tree.root, relative: "Skip/deep", scope: scope) == nil)
        var changes = DirectoryChanges()
        changes.include("Skip/new.jpg", directory: false, dropped: false, scope: scope)
        #expect(changes.empty)
    }
}
