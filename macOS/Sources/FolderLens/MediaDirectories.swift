import AppKit
import FolderLensCore
import Synchronization

extension ImageViewer {
    var fullScreenMedia: Bool {
        guard let host, host.viewing, isImmersive, !host.transitioning, !host.exitingViewer,
              host.window?.styleMask.contains(.fullScreen) == true, !reading,
              let root = browser.root, let kind = browser.results.kind(at:index) else { return false }
        return FolderBrowsing(ordinary:browser.ordinary).usesFullScreenMedia(root:root,fullScreen:true,currentKind:kind)
    }

    func cancelDirectoryMove() {
        directoryRequest?.token.abandon()
        directoryRequest = nil
    }

    func moveToDirectory(_ direction: Direction) {
        guard directoryRequest == nil, fullScreenMedia, host?.crossEnabled == true, !sliding,
              let root = browser.root, let kind = browser.results.kind(at:index), let currentID,
              !browser.queryChanged, !browser.showingFirstPage else { return }
        if !browser.reconciling {
            guard case .finished(let summary) = browser.scanState, !summary.cancelled else { return }
        }
        let token = CancellationFlag()
        directoryRequest = (direction,token)
        let service = browser.service, library = browser.library
        let epoch = browser.rootEpoch, revision = browser.resultsRevision
        let query = browser.query, excluded = browser.catalog?.url.deletingLastPathComponent()
        let mode = FolderBrowsing(ordinary:true)
        let since = RootWatcher.currentEventID
        Task { [weak self] in
            let candidate = Mutex<PreparedMedia?>(nil)
            defer {
                if let skipped = candidate.withLock({ $0 }) { service.finishMedia(skipped,adopt:false) }
                if self?.directoryRequest?.token === token { self?.directoryRequest = nil }
            }
            do {
                let result = try await mode.cross(root:root,query:query,fullScreen:true,currentKind:kind,
                                                  direction:direction,excluding:excluded,cancellation:token) { directory,last in
                    var direct = mode.files(query,root:directory)
                    direct.scope = nil
                    let picked = try await service.prepareMedia(root:directory,query:direct,library:library,
                                                               last:last,cancellation:token)
                    candidate.withLock { $0 = picked }
                    return picked?.target
                }
                guard let self, !token.isSet, directoryRequest?.token === token,
                      fullScreenMedia, host?.crossEnabled == true, !sliding,
                      currentID == self.currentID, epoch == browser.rootEpoch, !browser.queryChanged,
                      query == browser.query, browser.results.id(at:index) == currentID else { return }
                // 后台核对可以在预检期间发布新快照。若同一项后面刚添了媒体，先在原目录继续。
                if revision != browser.resultsRevision {
                    guard case .finished(let summary) = browser.scanState, !summary.cancelled else { return }
                    if let adjacent = browser.results.adjacent(to:index,direction:direction,category:.media) {
                        show(adjacent)
                        return
                    }
                }
                guard let result, let picked = candidate.withLock({ $0 }), picked.target == result else { return }
                candidate.withLock { $0 = nil }
                directoryRequest = nil
                displayDirectory(picked,since:since,direction:direction)
            } catch is CancellationError {
                return
            } catch {
                if let self, !token.isSet, epoch == browser.rootEpoch, fullScreenMedia {
                    hud.flash("无法切换目录。" + error.localizedDescription)
                }
            }
        }
    }
}
