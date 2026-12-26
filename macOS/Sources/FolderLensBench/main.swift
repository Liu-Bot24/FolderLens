import FolderLensCore
import Foundation

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "viewer" {
    try viewerBench(Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "thumbs" {
    try thumbnailBench(Int(CommandLine.arguments[2]) ?? 288, Array(CommandLine.arguments.dropFirst(3)))
    exit(0)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
func measure(_ body: () throws -> Void) rethrows -> Double {
    let start = ContinuousClock.now
    try body()
    let elapsed = (ContinuousClock.now - start).components
    return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
}

// Visit 64 branches round-robin, one 512-file directory per batch.
// Flat input retains the original best-case benchmark.
func synthetic(scattered: Bool) throws -> [String: Any] {
    let db = try Catalog(root: directory, directory: directory)
    defer { try? db.close() }
    let count = 1_000_000
    var results = ["rows": count]

    // Reverse each batch to exercise the same ingestion sort used by the browser.
    var times: [String: Double] = [:]
    times["writeMs"] = try measure {
        for start in stride(from: 0, to: count, by: 512) {
            try autoreleasepool {
                let batch = (start..<min(count, start + 512)).reversed().map { i -> ScannedFile in
                    let name = "照片 \(i)." + (i % 4 == 0 ? "jpg" : "txt")
                    let block = i / 512
                    let path = scattered ? "相册 \(block % 64)/分组 \(block / 64)/\(name)" : name
                    return ScannedFile(url: directory.appendingPathComponent(path, isDirectory: false),
                                       relativePath: path, name: name, kind: .of(fileName: name),
                                       byteSize: Int64((i * 7919) % 1000000),
                                       modified: Date(timeIntervalSince1970: Double(1700000000 + i * 37 % 999983)))
                }
                try db.store(batch, generation: 1)
            }
        }
    }
    for (key, sort) in [("nameMs", Catalog.Sort.path), ("sizeMs", .size), ("modifiedMs", .modified)] {
        times[scattered && key == "nameMs" ? "pathMs" : key] = try measure {
            let rows = try db.snapshot(sort: sort)
            precondition(rows.count == count)
        }
    }
    times["extensionCountMs"] = try measure { results["jpgCount"] = try db.count(ext: "jpg") }
    precondition(results["jpgCount"] == count / 4)
    var usage = rusage()
    precondition(getrusage(RUSAGE_SELF, &usage) == 0)
    results["peakRSSBytes"] = usage.ru_maxrss
    results["databaseWithSidecarsBytes"] = db.diskBytes
    results["databaseBytes"] = try FileManager.default.attributesOfItem(atPath: db.url.path)[.size] as? Int
    return ["measurements": results, "times": times]
}

func profileScan(_ root: URL) throws -> [String: Double] {
    let db = try Catalog(root: root, directory: directory)
    defer { try? db.close() }
    let p = ScanProfile()
    var failure: Error?
    var final: ScanSummary?
    let total = measure {
        DirectoryScanner.run(root: root, batchSize: 512, flushInterval: .milliseconds(100),
            isCancelled: { failure != nil }, emit: { event in
                switch event {
                case .files(let files):
                    let start = p.tick()
                    do { try db.store(files, generation: 1, profile: p) } catch { failure = error }
                    p.add("store", since: start)
                case .finished(let summary): final = summary
                case .directoryFailed: break
                }
            }, completed: { path in
                let start = p.tick()
                do { try db.reconcile(path, generation: 1) } catch { failure = error }
                p.add("store", since: start)
            }, sortEntries: false, profile: p)
    }
    if let failure { throw failure }
    let snapshot = try db.snapshot()
    precondition(final?.failedDirectories == 0 && snapshot.count == 100000)
    var phases = p.times
    let store = phases.removeValue(forKey: "store")!
    phases["enumeration"] = total - store - phases["lstat"]! - phases["cloud"]! - phases["bulkFlags"]!
    phases["catalog"] = store - phases["naturalOrder"]!
    phases["total"] = total
    return phases
}

var report: [String: Any] = [:]
if CommandLine.arguments.count > 2 {
    let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    report["scanMs"] = try profileScan(root)
}
if !CommandLine.arguments.contains("--scan-only") {
    report["flat"] = try synthetic(scattered: false)
    report["scattered"] = try synthetic(scattered: true)
}
let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
