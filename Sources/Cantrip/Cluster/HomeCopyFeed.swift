import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The coordinator's side of Home's copy: receivers wait here for the next object, and what a client sent counts as
/// copied once they have it. Nothing runs here while the copy is off.
final class HomeCopyFeed: @unchecked Sendable {
    static let shared = HomeCopyFeed()

    struct Receiver: Codable, Equatable { var id: String, name: String, opens: Bool, log: String, n: Int, at: Double }
    struct Status: Codable { var log: String, head: Int, whole: Bool, bytes: Int, receivers: [Receiver], tooLarge: [String], waiting: String? }
    private struct Waiter { var id = UUID(), device: String, log: String, n: Int, send: ([String: Any]) -> Void, timer: DispatchSourceTimer }
    private struct Pending { var target: Int, done: (Bool) -> Void, timer: DispatchSourceTimer }

    var waitSeconds = 20.0, confirmSeconds = 3.0, lookSeconds = 1.0
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "home-copy", qos: .userInitiated)
    // Only on the queue.
    private(set) var source: HomeCopySource?, timer: DispatchSourceTimer?, looks = 0
    private var waiters: [String: Waiter] = [:], receivers: [String: Receiver] = [:], pending: [UUID: Pending] = [:]
    private var failed = ""
    // Under the lock.
    private var on = false
    /// This device took over and hasn't brought Home here yet, so it has nothing of its own to say.
    private var adopting: HomeCopyRescue?

    static func takes(_ path: String) -> Bool { path == HomeCopy.route || path.hasPrefix(HomeCopy.route + "/") }
    var isOn: Bool { lock.withLock { on } }

    // MARK: On and off

    /// Called with each change of role or of the setting.
    func set(_ on: Bool, _ host: ClusterHost, memory: @escaping () -> URL, rescue: HomeCopyRescue?) {
        let was = lock.withLock { () -> Bool in defer { (self.on, adopting) = (on, rescue) }; return self.on }
        queue.async { [self] in
            if on {
                if source == nil { source = HomeCopySource(host, memory: memory) }
                source?.memory = memory
                guard timer == nil else { return }
                let t = DispatchSource.makeTimerSource(queue: queue)
                t.schedule(deadline: .now(), repeating: lookSeconds, leeway: .milliseconds(200))
                t.setEventHandler { [weak self] in self?.look() }
                timer = t
                t.resume()
            } else if was {
                timer?.cancel()
                (timer, source) = (nil, nil)
                for w in waiters.values { w.timer.cancel(); w.send([:]) }
                for p in pending.values { p.timer.cancel(); p.done(false) }
                (waiters, receivers, pending) = ([:], [:], [:])
            }
        }
    }

    /// The owner turned it off: the log goes, and the database stops noting changes.
    static func erase(_ host: ClusterHost, _ state: StateStore = .shared) {
        try? HomeCopySource.unwatch(state.database)
        try? FileManager.default.removeItem(at: host.folder.appendingPathComponent("home-log"))
    }

    /// Rows each second, the memory and Home's lists every third, all of Home's folder every fifteenth: files by size and time.
    private func look() {
        guard let source, lock.withLock({ adopting == nil }) else { return }
        looks += 1
        if HomeRole.isHolding { DispatchQueue.main.async { MainActor.assumeIsolated { HomeCopyControl.resume() } } } // The voters are heard again.
        guard !waiters.isEmpty || source.objects.meta == nil || source.objects.meta?.whole == 0 || looks % 15 == 0 else { return }
        pump(looks % 15 == 0 ? .all : looks % 3 == 0 ? .few : .none)
    }

    private func pump(_ files: HomeCopySource.Files) {
        guard let source, lock.withLock({ adopting == nil }) else { return }
        do {
            let before = source.objects.head
            guard files != .none || source.hasRows() || source.objects.meta?.whole ?? 0 == 0 else { return }
            try source.pump(files)
            failed = ""
            if source.objects.head != before { answer(); save() }
        } catch {
            if failed != "\(error)" { Log.write("home-copy: couldn't be brought up to date: \(error)") }
            failed = "\(error)"
        }
    }

    // MARK: What was acknowledged

    /// Why a message to Home can't be taken now: this device was cut off, and another one may coordinate already.
    func refusal(_ host: ClusterHost) -> String? {
        guard isOn else { return nil }
        if lock.withLock({ adopting != nil }) { return "\(host.ownName) just took over and is still bringing Home here. Try again in a moment." }
        guard host.withKernel({ $0.isReplicated }) == true, !host.voting.leads else { return nil }
        return "\(host.ownName) can't reach the other devices right now, so it can't tell whether one of them took over. Try again in a moment."
    }

    /// `done` hears whether every connected device that could take over has what is saved here now. Nil at once, on this
    /// thread, while the copy is off.
    func confirm(_ store: StateStore = .shared, _ done: @escaping (Bool?) -> Void) {
        guard isOn else { return done(nil) }
        queue.async { [self] in
            store.waitForTranscriptSaves()
            pump(.none)
            guard let source, let log = source.objects.meta?.log, failed.isEmpty, !source.hasRows() else { return done(false) }
            let target = source.objects.head
            guard receivers.values.contains(where: { $0.opens && isConnected($0) }) else { return done(false) }
            if isCopied(target, log) { return done(true) }
            let id = UUID(), timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + confirmSeconds)
            timer.setEventHandler { [weak self] in self?.pending.removeValue(forKey: id)?.done(false) }
            pending[id] = Pending(target: target, done: done, timer: timer)
            timer.resume()
        }
    }

    private func isConnected(_ r: Receiver) -> Bool { waiters[r.id] != nil || Date().timeIntervalSince1970 - r.at < 5 }
    private func isCopied(_ n: Int, _ log: String) -> Bool { receivers.values.allSatisfy { !$0.opens || !isConnected($0) || ($0.log == log && $0.n >= n) } }

    /// Whether `deviceId` has received a complete Home copy up to the current log head.
    /// Always true when `home-copy` is disabled.
    func isCaughtUp(deviceId: String) -> Bool {
        guard isOn else { return true }
        return queue.sync {
            guard lock.withLock({ adopting == nil }), failed.isEmpty,
                  let source, let meta = source.objects.meta, meta.whole > 0 else { return false }
            guard let r = receivers[deviceId], isConnected(r), r.log == meta.log else { return false }
            return r.n >= source.objects.head
        }
    }

    /// Pumps pending rows and waits briefly for `deviceId` to acknowledge the newest Home copy head before handover.
    func syncForHandover(deviceId: String, store: StateStore = .shared, timeoutSeconds: Double = 3.0) -> Bool {
        guard isOn else { return true }
        store.waitForTranscriptSaves()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        queue.sync { pump(.none) }
        while true {
            let caught = queue.sync { () -> Bool in
                guard lock.withLock({ adopting == nil }), failed.isEmpty,
                      let source, let meta = source.objects.meta, meta.whole > 0, !source.hasRows() else { return false }
                guard let r = receivers[deviceId], isConnected(r), r.log == meta.log else { return false }
                return r.n >= source.objects.head
            }
            if caught { return true }
            if Date() >= deadline { return false }
            usleep(50_000)
        }
    }

    private func settle() {
        guard let log = source?.objects.meta?.log else { return }
        for (id, p) in pending where isCopied(p.target, log) {
            pending[id] = nil
            p.timer.cancel()
            p.done(true)
        }
    }

    // MARK: Routes

    func handle(_ host: ClusterHost, method: String, path: String, headers: [String: String], body: Data, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                onGone: ((@escaping () -> Void) -> Void)? = nil, reply: @escaping (ClusterHost.Reply) -> Void) {
        func fail(_ error: Error) {
            let e = error as? ClusterError
            reply(.init(status: e?.status ?? 500, body: ["error": e?.message ?? "cluster request failed", "code": e?.code ?? "failed"]))
        }
        do {
            guard let k = host.openKernel(), k.clusterId != nil else { throw ClusterHost.noCluster }
            guard !HomeCopy.isPublic(headers) else { throw ClusterError(code: "public", message: "Home's copy never leaves your own network.", status: 403) }
            let device = try host.authenticate(k, method: method, path: path, headers: headers, body: body, now: now)
            guard isOn else { throw ClusterError(code: "no-home-copy", message: "Home isn't copied in this cluster.", status: 404) }
            guard Self.mayKeep(device) else { throw ClusterError(code: "role", message: "This device doesn't keep Home's copy.", status: 403) }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let parts = path.dropFirst(HomeCopy.route.count).split(separator: "/").map(String.init)
            let key = try host.deviceKey().secretKey
            queue.async { [self] in
                do {
                    switch (method, parts.first, parts.count) {
                    case ("POST", nil, _): try poll(device, json, key, onGone, reply)
                    case ("GET", _, 3):
                        guard let source, source.objects.meta?.log == parts[0], let n = Int(parts[1]), let index = Int(parts[2]) else { throw ClusterError(code: "no-copy", message: "That part was replaced.", status: 404) }
                        let got = try source.objects.read(n, index)
                        reply(.init(status: 200, body: ["data": got.data.base64EncodedString(), "end": got.end]))
                    case ("POST", "give", 1), ("POST", "give", 3):
                        guard let rescue = lock.withLock({ adopting }) else { throw ClusterError(code: "not-wanted", message: "This device has Home already.", status: 409) }
                        reply(.init(status: 200, body: try rescue.take(device.id, Array(parts.dropFirst()), json)))
                    case ("POST", "exchange", 1):
                        guard device.tier == .member, lock.withLock({ adopting == nil }), let source else { throw ClusterError(code: "role", message: "This device doesn't write to the memory.", status: 403) }
                        try HomeCopyExchanges.add(json, to: source.memory(), host)
                        reply(.init(status: 200, body: [:]))
                    default: throw ClusterError(code: "not-found", message: "Unknown cluster route.", status: 404)
                    }
                } catch { fail(error) }
            }
        } catch { fail(error) }
    }

    /// Full hosts, which may coordinate one day, and members that the owner gave the storage role.
    static func mayKeep(_ d: DeviceRecord) -> Bool { d.tier == .member || (d.tier == .linuxMember && d.roles.contains(.storage)) }

    private func poll(_ device: DeviceRecord, _ json: [String: Any], _ key: String, _ onGone: ((@escaping () -> Void) -> Void)?, _ reply: @escaping (ClusterHost.Reply) -> Void) throws {
        guard let nonce = json["nonce"] as? String, nonce.count <= 128 else { throw ClusterError(code: "bad-request", message: "Malformed request.") }
        let log = json["log"] as? String ?? "", n = (json["n"] as? NSNumber)?.intValue ?? 0
        let send: ([String: Any]) -> Void = { body in
            guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]) else { return reply(.init(status: 500, body: ["error": "cluster request failed"])) }
            let payload = String(decoding: data, as: UTF8.self)
            guard let text = try? StandbyFeed.signedText(device.id, nonce, payload) else { return }
            reply(.init(status: 200, body: ["payload": payload, "signature": ClusterCrypto.sign(text, secretKey: key)]))
        }
        receivers[device.id] = Receiver(id: device.id, name: device.name, opens: device.tier == .member, log: log, n: n, at: Date().timeIntervalSince1970)
        if let rescue = lock.withLock({ adopting }) {
            let has = (json["has"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder().decode(HomeCopy.Report.self, from: $0) }
            return send(rescue.wants(device.id, has) ? ["want": true] : ["wait": true])
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + waitSeconds)
        let mine = Waiter(device: device.id, log: log, n: n, send: send, timer: timer)
        timer.setEventHandler { [weak self] in self?.end(mine.id, [:]) }
        if let old = waiters.updateValue(mine, forKey: device.id) { old.timer.cancel(); old.send([:]) }
        timer.resume()
        onGone? { [weak self] in self?.queue.async { self?.end(mine.id, nil) } }
        settle()
        save()
        answer()
    }

    private func end(_ id: UUID, _ body: [String: Any]?) {
        guard let w = waiters.values.first(where: { $0.id == id }) else { return }
        waiters[w.device] = nil
        w.timer.cancel()
        if let body { receivers[w.device]?.at = Date().timeIntervalSince1970; w.send(body) }
    }

    private func answer() {
        guard let source, let meta = source.objects.meta else { return }
        for w in waiters.values {
            let from = w.log == meta.log ? w.n : 0
            let new = source.objects.after(from)
            guard !new.isEmpty || w.log != meta.log else { continue }
            guard let m = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(meta)), let o = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(new)) else { continue }
            end(w.id, ["meta": m, "objects": o])
        }
    }

    private func save() {
        guard let source, let meta = source.objects.meta else { return }
        let status = Status(log: meta.log, head: source.objects.head, whole: meta.whole > 0, bytes: source.objects.bytes, receivers: receivers.values.sorted { $0.id < $1.id }, tooLarge: source.tooLarge, waiting: nil)
        try? PrivateFile.write(status, to: source.host.folder.appendingPathComponent("home-copy-status.json"))
    }
}
#endif
