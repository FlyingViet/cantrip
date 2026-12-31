import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// What the main device lends the one member that watches it: who to alert, and a pass for Apple push that Apple
/// takes for an hour. Apple's key itself stays where it is.
struct HeadWatchKit: Codable, Equatable {
    /// Apple's limit is an hour; the rest is room for a clock that is off.
    static let passSeconds: TimeInterval = 3500

    var pass: String
    var issuedAt: Date
    var fingerprint: String
    var registrations: [RemotePushRegistration]
}

/// On a member: alerts the owner's phones when the main device stops answering its heartbeats. That device can't say so
/// itself. The kit is only ever in memory; what was told is saved first, so a restart here repeats nothing.
final class HeadWatch: @unchecked Sendable {
    private let lock = NSLock()
    private let file: () -> URL
    private var state: HeadOutage?
    private var kit: HeadWatchKit?
    private var listening: ClusterListening?
    var send: (URLRequest) async throws -> (Data, HTTPURLResponse) = APNs.send
    /// A notification on this Mac.
    var show: @Sendable (_ title: String, _ body: String) -> Void = { title, body in MacNotices.post(MacNotice(id: UUID().uuidString, title: title, body: body)) }
    /// Waits between tries, in seconds.
    var pause: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) } // check:allow-timer: bounded retries of a push Apple did not take
    /// The alert on its way.
    private(set) var sending: Task<Void, Never>?

    init(file: @escaping () -> URL) { self.file = file }

    /// Every answer of the main device. `offer` is there only while this member is the one that watches.
    func answered(_ head: String, offer: [String: Any]?, now: Int64) {
        let next = offer?["kit"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder().decode(HeadWatchKit.self, from: $0) }
        let leaving = (offer?["leaving"] as? String).flatMap(ClusterOutages.Away.init(rawValue:))
        lock.withLock {
            var s = loadedLocked()
            let told = s.toldAt
            s.heard(head, leaving: leaving, now: now)
            (state, kit) = (s, next)
            tickLocked(now)
            if told != s.toldAt { try? PrivateFile.write(s, to: file()) }
        }
    }

    func unanswered(_ name: String, from device: String, now: Int64) {
        let due = lock.withLock { () -> (HeadWatchKit, HeadOutage)? in
            var s = loadedLocked()
            let since = tickLocked(now)
            // Without a kit another member watches, or nobody's phone is to hear of it.
            guard let kit else { return nil }
            let due = s.missed(since: since, now: now)
            // Not saved, so not told: the next beat finds it again.
            guard !due || (try? PrivateFile.write(s, to: file())) != nil else { return nil }
            state = s
            return due ? (kit, s) : nil
        }
        guard let (kit, s) = due else { return }
        let title = HeadOutage.title(name), body = s.text(from: device, now: now)
        Log.write("cluster: no answer from the main device \(s.head) since \(s.heardAt); alerting \(kit.registrations.count) app(s)")
        show(title, body)
        let task = Task { await deliver(kit, title, body, at: Date(timeIntervalSince1970: Double(now) / 1000)) }
        lock.withLock { sending = task }
    }

    /// This device left the cluster.
    func forget() {
        lock.withLock { (state, kit, listening) = (nil, nil, nil) }
        try? FileManager.default.removeItem(at: file())
    }

    private func loadedLocked() -> HeadOutage { state ?? (try? PrivateFile.read(HeadOutage.self, from: file())) ?? HeadOutage() }

    /// A Mac that slept asked nobody meanwhile: the five minutes start again.
    @discardableResult
    private func tickLocked(_ now: Int64) -> Int64 {
        var l = listening ?? ClusterListening(now: now)
        l.tick(now: now)
        listening = l
        return l.since
    }

    /// Straight to Apple. One that isn't taken is tried again while the main device stays quiet and the pass lasts.
    private func deliver(_ kit: HeadWatchKit, _ title: String, _ body: String, at: Date) async {
        let alert = RemoteCompletion(id: UUID(), sessionID: UUID(uuid: UUID_NULL), title: title, summary: body, completedAt: at, kind: "clusterDevice")
        var left = kit.registrations.map { (id: UUID(), to: $0) }, waited = 0.0
        for delay in [0.0, 15, 30, 60, 120, 240, 480] {
            if delay > 0 {
                await pause(delay)
                waited += delay
                guard lock.withLock({ state?.isOut == true }) else { return Log.write("cluster: the main device answers again; the rest of the alert is dropped") }
            }
            guard at.addingTimeInterval(waited).timeIntervalSince(kit.issuedAt) < HeadWatchKit.passSeconds else { break }
            var again = left
            again.removeAll()
            for one in left {
                do {
                    let request = try RemoteNotifications.request(deliveryID: one.id, completion: alert, registration: one.to, fingerprint: kit.fingerprint, authorization: kit.pass)
                    let status = try await send(request).1.statusCode
                    if status == 200 { continue }
                    Log.write("cluster: Apple push refused the outage alert (\(status))")
                    if status == 429 || status >= 500 { again.append(one) }
                } catch { again.append(one) }
            }
            left = again
            if left.isEmpty { return }
        }
        Log.write("cluster: the outage alert didn't reach \(left.count) app(s)")
    }
}

/// On the main device: chooses the member that watches it, keeps that one's kit fresh and tells it before a planned
/// restart or sleep. Members say with each heartbeat that they can watch; older ones and Windows don't.
final class HeadWatchOffer: @unchecked Sendable {
    /// A restart that was called off counts no longer.
    static let leavingMs: Int64 = 60_000

    private let lock = NSLock()
    private var kit: HeadWatchKit?
    private var watcher: (id: String, at: Int64)?
    private var leaving: (kind: ClusterOutages.Away, at: Int64, heard: Bool)?
    private let told = DispatchSemaphore(value: 0)
    var make: @Sendable () async -> HeadWatchKit? = { await RemoteControlServer.activeServer?.notifications.headWatchKit() }

    func refresh() async {
        let next = await make()
        lock.withLock { kit = next }
    }

    /// Whether it still waits for the member to hear that this device leaves; nil when it doesn't leave.
    var isLeavingUnheard: Bool? { lock.withLock { leaving.map { !$0.heard } } }

    func stop() { lock.withLock { (kit, watcher, leaving) = (nil, nil, nil) } }

    /// For the answer to a heartbeat. Nil for every member but one.
    func offer(_ device: DeviceRecord, _ said: Any?, now: Int64) -> [String: Any]? {
        lock.withLock {
            guard said as? Bool == true, device.tier == .member, [.ready, .canary].contains(device.state) else {
                if watcher?.id == device.id { watcher = nil }
                return nil
            }
            guard watcher == nil || watcher!.id == device.id || now - watcher!.at > ClusterReporting.silentAfterMs else { return nil }
            watcher = (device.id, now)
            guard let kit, let data = try? JSONEncoder().encode(kit), let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
            var body: [String: Any] = ["kit": json]
            if let l = leaving, now - l.at < Self.leavingMs {
                body["leaving"] = l.kind.rawValue
                if !l.heard { leaving?.heard = true; told.signal() }
            }
            return body
        }
    }

    /// Before Cantrip quits or the Mac sleeps: returns once the watching member's next heartbeat was answered with it. It never
    /// waits longer than one takes, and not at all when nobody watches.
    func leaves(_ kind: ClusterOutages.Away, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), seconds: Double = 3) {
        let wait = lock.withLock { () -> Bool in
            guard kit != nil, let w = watcher, now - w.at < Self.leavingMs else { return false }
            if let l = leaving, l.kind == kind, l.heard, now - l.at < Self.leavingMs { return false }
            leaving = (kind, now, false)
            while told.wait(timeout: .now()) == .success {}
            return true
        }
        guard wait else { return }
        guard told.wait(timeout: .now() + seconds) == .success else { return Log.write("cluster: the member that watches this device didn't hear that it leaves") }
        Thread.sleep(forTimeInterval: 0.3) // The answer is written after this lock; Cantrip may quit next.
    }
}
#endif
