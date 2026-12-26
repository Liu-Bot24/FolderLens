import Foundation
import Synchronization

/// One best-effort job for one terminal scan publication. The scan's stop bit
/// preserves partial results. Only abandonment retires the job.
package final class NamePrebuild: Sendable {
    private static let queue = DispatchQueue(label: "FolderLens.NamePrebuild", qos: .utility)
    private let flag: CancellationFlag
    private let committed = Atomic<Int64>(0)
    private let elapsed = Atomic<Int64>(0)

    // Lock-free observations for the in-app scale measurement. Negative
    // elapsed time denotes abandonment or failure, zero denotes pending.
    package var through: Int64 { committed.load(ordering: .acquiring) }
    package var elapsedMs: Double { Double(elapsed.load(ordering: .acquiring)) / 1e6 }
    package func abandon() { flag.abandon() }

    init(catalog: Catalog, scan: CancellationFlag) {
        flag = CancellationFlag { scan.abandoned }
        // Give the final viewport and its page requests a head start.
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [self, weak catalog] in
            guard let catalog else { elapsed.store(-1, ordering: .releasing); return }
            let began = DispatchTime.now().uptimeNanoseconds
            do {
                guard !flag.abandoned else { throw CancellationError() }
                guard try catalog.needsNameBuild() else {
                    elapsed.store(Int64(DispatchTime.now().uptimeNanoseconds - began), ordering: .releasing)
                    return
                }
                step(catalog, began: began, limit: 1024)
            } catch {
                elapsed.store(-1, ordering: .releasing)
            }
        }
    }

    private func schedule(_ catalog: Catalog, began: UInt64, limit: Int64, delay: Int) {
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [self, weak catalog] in
            guard let catalog else { elapsed.store(-1, ordering: .releasing); return }
            step(catalog, began: began, limit: limit)
        }
    }

    private func step(_ catalog: Catalog, began: UInt64, limit: Int64) {
        do {
            guard !flag.abandoned else { throw CancellationError() }
            if catalog.queryActive {
                schedule(catalog, began: began, limit: limit, delay: 10)
                return
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let batch = try catalog.prebuildNameBatch(flag, limit: limit)
            let now = DispatchTime.now().uptimeNanoseconds
            committed.store(batch.through, ordering: .releasing)
            if batch.complete {
                elapsed.store(Int64(now - began), ordering: .releasing)
                return
            }

            // Random names can touch many different leaves. Reduce the next
            // batch if the last transaction ran long, and always yield the
            // writer and names lock before scheduling more work.
            let cost = now - start
            let next = cost > 15_000_000 ? max(8, limit / 2)
                : cost < 5_000_000 ? min(1024, limit * 2) : limit
            schedule(catalog, began: began, limit: next, delay: 1)
        } catch {
            // This is an optimization. A foreground request can resume
            // from the last committed batch without surfacing this error.
            elapsed.store(-1, ordering: .releasing)
        }
    }
}
