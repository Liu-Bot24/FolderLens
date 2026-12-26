import Foundation
import Testing
import GRDB
@testable import FolderLensCore

@Suite(.serialized) struct UserLibraryTests {
    @Test func keys() throws {
        func key(_ raw: String, name: String = "share") -> String {
            VolumeKey.make(uuid: nil, remount: URL(string: raw), type: "smbfs", name: name)
        }
        let original = key("smb://alice@MyNAS._smb._tcp.local/Photos/")
        #expect(original == "net:smb://mynas/Photos")
        #expect(original == key("smb://bob@MYNAS/Photos", name: "share-1"))
        #expect(original == key("smb://mynas._SMB._TCP.LOCAL./Photos", name: "share 1"))
        #expect(original != key("smb://mynas/Other"))
        #expect(original != key("smb://different/Photos"))
        #expect(VolumeKey.make(uuid: nil, remount: nil, type: "ExFAT", name: "DATA") == "weak:exfat:DATA")
        #expect(try MountedVolume.relative(path: "/System/Volumes/Data/PrivateTop/a", mount: MountedVolume.data) == "PrivateTop/a")
        #expect(try MountedVolume.relative(path: "/Users/test/a", mount: MountedVolume.data) == "Users/test/a")
        #expect(MountedVolume.displayRoot(URL(fileURLWithPath: MountedVolume.data, isDirectory: true),
                                         relative: "NonFirmlink-FolderLens-Checks/item").path == MountedVolume.data)
        #expect(FavoriteLocation.key("A", sensitive: true) != FavoriteLocation.key("a", sensitive: true))
        #expect(FavoriteLocation.key("A", sensitive: false) == FavoriteLocation.key("a", sensitive: false))
    }

    @Test func timeouts() {
        let flag = CancellationFlag()
        flag.set()
        #expect(FileProbe.run(flag) { 1 } == nil)
        let start = ContinuousClock.now
        let value = FileProbe.run(milliseconds: 40) { Thread.sleep(forTimeInterval: 1); return 42 }
        #expect(value == nil)
        #expect(ContinuousClock.now - start < .milliseconds(600))
        #expect(FavoriteLocation.confirmedRemoteAbsence("x", code: ENOENT, names: ["y"], sameMount: true))
        #expect(!FavoriteLocation.confirmedRemoteAbsence("x", code: ENOENT, names: ["x"], sameMount: true))
        #expect(!FavoriteLocation.confirmedRemoteAbsence("x", code: ENOENT, names: nil, sameMount: true))
        #expect(!FavoriteLocation.confirmedRemoteAbsence("x", code: ENOENT, names: [], sameMount: false))
        for code in [EIO, ENOTCONN, ETIMEDOUT, EHOSTDOWN, EACCES] {
            #expect(!FavoriteLocation.confirmedRemoteAbsence("x", code: code, names: [], sameMount: true))
            guard case .unavailable = FavoriteLocation.failure(code) else { Issue.record("错误被误判为删除"); return }
        }
    }

    @Test func corruptionAndMigration() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let path = tree.root.appendingPathComponent("user.sqlite").path
        let file = tree.root.appendingPathComponent("sample")
        try Data([1]).write(to: file)
        let location = try FavoriteLocation(url: file)
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE grdb_migrations(identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES ('1');
                CREATE TABLE folders(id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                INSERT INTO folders VALUES ('g','旧收藏');
                CREATE TABLE links(id INTEGER PRIMARY KEY AUTOINCREMENT,folder TEXT,volume TEXT,path TEXT,identity BLOB,issue TEXT,UNIQUE(volume,path,folder));
                CREATE TABLE views(id TEXT PRIMARY KEY,name TEXT,state BLOB);
                CREATE TABLE session(id INTEGER PRIMARY KEY,state BLOB);
                PRAGMA user_version=1;
                """)
            try db.execute(sql: "INSERT INTO links(folder,volume,path,identity,issue) VALUES ('g',?,?,x'FF','离线')",
                           arguments: [String(location.volume.dropFirst(5)),location.path])
        }
        try queue.close()
        do {
            let migrated = try UserLibrary(base: tree.root)
            #expect(migrated.recovered == nil)
            #expect(try migrated.contents().unresolved.first?.location.identity == nil)
            #expect(try migrated.memberships(file) == ["g"])
        }
        let broken = try DatabaseQueue(path: path)
        try broken.write { try $0.execute(sql: "DROP TABLE views") }
        try broken.close()
        let fresh = try UserLibrary(base: tree.root)
        let backup = try #require(fresh.recovered)
        #expect(FileManager.default.fileExists(atPath: backup.appendingPathComponent("user.sqlite").path))
        #expect(try fresh.contents().groups.isEmpty)
    }

    @Test func caseProbe() throws {
        let tree = try DirectoryScannerTests.TempTree()
        try tree.file("Folder/photo.txt")
        let original = tree.root.appendingPathComponent("Folder/photo.txt")
        let before = original.resolvingSymlinksInPath()
        let changed = tree.root.appendingPathComponent("Folder/PHOTO.txt")
        try FileManager.default.moveItem(at: original, to: changed)
        let resolved = original.resolvingSymlinksInPath()
        print("caseProbe", before.path, resolved.path, resolved.path == before.path)
        if try tree.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            #expect(resolved.lastPathComponent == "PHOTO.txt")
        }
    }

    @Test func replacement() {
        var info = stat()
        info.st_ino = 1
        let old = FileIdentity(info)
        info.st_ino = 2
        let other = FileIdentity(info)
        info.st_ino = 1
        info.st_birthtimespec.tv_nsec = 9
        let reused = FileIdentity(info)
        for policy in [ReplacementPolicy.sameLocation, .sameIdentity] {
            #expect(policy.retains(old, old))
            #expect(policy.retains(nil, other))
            #expect(policy.retains(old, nil))
            #expect(policy.retains(old, other) == (policy == .sameLocation))
            #expect(policy.retains(old, reused) == (policy == .sameLocation))
        }
    }

    @Test func oldRepairCannotRemoveANewerProblem() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let db = try UserLibrary(base: tree.root)
        let file = tree.root.appendingPathComponent("keep.txt")
        try Data([1]).write(to: file)
        let id = try db.create("保留")
        try db.change([file],groups:[id],removing:false)
        let volume = try #require(db.members(id).first?.location.volume)
        try db.markOffline(volume,reason:"暂时不可用")
        let stale = try #require(db.members(id).first)
        try db.markOffline(volume,reason:"卷离线")
        #expect(throws: LibraryError.self) { try db.repair(stale,to:nil) }
        let actual = try #require(db.members(id).first)
        #expect(actual.issue == "卷离线")
        try db.repair(actual,to:nil)
        #expect(try db.members(id).isEmpty)
        #expect(try Data(contentsOf:file) == Data([1]))
    }

    @Test func limitsAndRollback() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let db = try UserLibrary(base: tree.root)
        let file = tree.root.appendingPathComponent("a.txt")
        try Data([1]).write(to: file)
        #expect(throws: LibraryError.self) {
            try db.change(Array(repeating: file, count: UserLibrary.fileLimit + 1), groups: ["g"], removing: false)
        }
        let groups = try (0..<512).map { try db.create("收藏\($0)") }
        #expect(throws: LibraryError.self) { try db.create("超额") }
        try db.change([file], groups: Set(groups.prefix(64)), removing: false)
        #expect(try db.memberships(file).count == 64)
        #expect(throws: LibraryError.self) {
            try db.change([file], groups: Set(groups.prefix(65)), removing: false)
        }
        // 星标取消收藏时从全部所在收藏夹移除，不受 64 个目标的限制；返回实际变动的记录数。
        #expect(try db.change([file], groups: Set(groups.prefix(65)), removing: true) == 64)
        #expect(try db.memberships(file).isEmpty)
        #expect(try db.change([file], groups: Set(groups.prefix(64)), removing: false) == 64)
        #expect(try db.change([file], groups: Set(groups.prefix(64)), removing: false) == 0)
        try db.edit(groups[0], view: false, rename: nil)
        #expect(try db.memberships(file).count == 63)
        #expect(try Data(contentsOf: file) == Data([1]))
        #expect(throws: (any Error).self) {
            try db.change([file], groups: [groups[64], "invalid"], removing: false)
        }
        #expect(try db.memberships(file).count == 63)
    }

    @Test func staleProbeDoesNotUndoEjectOrRecovery() throws {
        let tree = try DirectoryScannerTests.TempTree()
        let db = try UserLibrary(base: tree.root)
        let file = tree.root.appendingPathComponent("keep.txt")
        try Data([1]).write(to: file)
        let id = try db.create("检查")
        try db.change([file],groups:[id],removing:false)
        let old = try #require(db.members(id).first)
        let flag = CancellationFlag()
        let sample = ScannedFile(url:file,relativePath:file.path,name:"keep.txt",kind:.text,byteSize:1,modified:nil)
        try db.markOffline(old.location.volume,reason:"卷离线")
        let offline = try #require(db.members(id).first)
        for value in [FavoriteLocation.Observation.missing,.unavailable("无权限"),.available(sample,old.location.identity)] {
            let results = try db.applyObservations([(old,value)],flag:flag)
            #expect(results.files.isEmpty && results.issues["卷离线"] == 1)
            #expect(try db.members(id).first == offline)
        }
        let restored = try db.applyObservations([(offline,.available(sample,nil))],flag:flag)
        #expect(restored.files.first?.favoriteID == old.id)
        #expect(try db.members(id).first == old)
        _ = try db.applyObservations([(offline,.missing)],flag:flag)
        #expect(try db.members(id).first == old)
        flag.set()
        #expect(throws: CancellationError.self) { try db.applyObservations([(old,.missing)],flag:flag) }
        #expect(try db.members(id).first == old)
        #expect(try Data(contentsOf:file) == Data([1]))
    }
}
