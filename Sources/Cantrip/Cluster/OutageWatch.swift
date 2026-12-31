import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// On the main device: tells the owner once when another device stops reporting (docs/cluster.md).
/// Windows: `outageWatch.ts`.
final class OutageWatch: @unchecked Sendable {
    static let shared = OutageWatch()

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var listening: ClusterListening?
    /// A push to the paired devices and a notification on this Mac.
    var tell: @Sendable (_ title: String, _ body: String) -> Void = { title, body in
        RemoteControlServer.activeServer?.notifyNotice(title: title, body: body, kind: "clusterDevice")
        MacNotices.post(MacNotice(id: UUID().uuidString, title: title, body: body))
    }

    /// With every change of the cluster. A single device has nobody to listen to.
    func refresh(_ host: ClusterHost, coordinates: Bool) {
        lock.withLock {
            guard coordinates else {
                timer?.cancel()
                (timer, listening) = (nil, nil)
                host.headWatch.stop()
                return
            }
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            t.schedule(deadline: .now(), repeating: .milliseconds(Int(ClusterListening.everyMs)), leeway: .seconds(2))
            t.setEventHandler { [weak self] in
                Task { await host.headWatch.refresh() }
                self?.tick(host, now: Int64(Date().timeIntervalSince1970 * 1000))
            }
            timer = t
            t.resume()
        }
    }

    func tick(_ host: ClusterHost, now: Int64) {
        // Never the lock around the kernel: it may wait for the voters' store, and `refresh` runs on the main thread.
        let found = host.withKernel { k -> [DeviceRecord] in
            guard !k.isReplicated || host.voting.leads else { lock.withLock { listening = nil }; return [] } // Whoever leads next listens from then on.
            let since = lock.withLock { () -> Int64 in
                var l = listening ?? ClusterListening(now: now)
                l.tick(now: now)
                listening = l
                return l.since
            }
            do { return try k.newOutages(since: since, now: now) } catch { return [] } // Not saved, so not told: the next look finds it again.
        } ?? []
        guard !found.isEmpty else { return }
        Log.write("cluster: no report from \(found.map(\.id).joined(separator: ", ")); told the owner")
        tell(ClusterOutages.title(found), ClusterOutages.text(found, now: now))
    }
}
#endif
