import AppKit
import FolderLensCore

/// 原版 EnsureCloudRead：云端未下载的文件默认不读取内容。用户点“读取此在线文件…”并确认后，
/// 只下载当前这一个文件，之后照常预览；离开该文件即放弃结果。
@MainActor
final class CloudReader {
    /// 验证用：代替确认对话框直接给出答复。
    var confirm: ((ScannedFile, @escaping @MainActor (Bool) -> Void) -> Void)?
    private(set) var reading: URL?
    private var ticket = 0
    private var job: CloudJob?

    func cancel() {
        ticket &+= 1
        job?.cancel()
        job = nil
        reading = nil
    }

    /// 确认后在后台下载；started 在开始下载时调用，done 只在仍是这次请求时调用。
    func read(_ file: ScannedFile, in window: NSWindow?, started: @escaping @MainActor () -> Void,
              done: @escaping @MainActor (Result<Bool, any Error>) -> Void) {
        let ask = confirm ?? { _, answer in Self.ask(window, answer) }
        ask(file) { [weak self] approved in
            guard approved else { return }
            self?.start(file, started: started, done: done)
        }
    }

    private func start(_ file: ScannedFile, started: @MainActor () -> Void,
                       done: @escaping @MainActor (Result<Bool, any Error>) -> Void) {
        cancel()
        let current = ticket
        let job = CloudJob(file.url)
        self.job = job
        reading = file.url
        started()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try job.run() }
            Task { @MainActor [weak self] in
                guard let self, ticket == current else { return }
                self.job = nil
                reading = nil
                done(result)
            }
        }
    }

    private static func ask(_ window: NSWindow?, _ answer: @escaping @MainActor (Bool) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "读取在线文件"
        alert.informativeText = "云存储提供方可能下载此文件的内容，会使用网络与本地磁盘空间。只读取当前选中的文件。"
        alert.addButton(withTitle: "读取并预览")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { answer(response == .alertFirstButtonReturn) }
        }
    }
}

/// 一次下载。协调读取让文件提供方（含 iCloud 云盘）先取回完整内容；再读一个字节，确保 APFS 占位文件已物化。
/// 返回文件是否已不再是占位文件。等待取回期间可取消。
final class CloudJob: @unchecked Sendable {
    let url: URL
    private let coordinator = NSFileCoordinator()

    init(_ url: URL) { self.url = url }

    func cancel() { coordinator.cancel() }

    func run() throws -> Bool {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var coordination: NSError?
        var failure: (any Error)?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordination) { actual in
            do {
                let handle = try FileHandle(forReadingFrom: actual)
                defer { try? handle.close() }
                _ = try handle.read(upToCount: 1)
            } catch { failure = error }
        }
        if let coordination { throw coordination }
        if let failure { throw failure }
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_flags & UInt32(SF_DATALESS) == 0
    }
}
