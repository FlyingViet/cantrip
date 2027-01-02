import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The main device's side of a pair (design sections 4.3 and 6.3): the standby waits here for the next change of
/// the cluster's records and for newer copies of the tabs that may leave their device. Its first request starts
/// the change log, so without a standby nothing is recorded and nothing here runs.
final class StandbyFeed: @unchecked Sendable {
    static let shared = StandbyFeed()
    static let route = "/cluster/v1/standby"
    /// A device that can keep a copy and take over says so.
    static let capability = ClusterDevicesPage.copyCapability

    private struct Waiter { var id = UUID(), position: KernelPosition?, tabs: String, send: ([String: Any]) -> Void, timer: DispatchSourceTimer }
    var waitSeconds = 20.0
    private let lock = NSLock()
    private var waiter: Waiter?
    private var heardAt = Date.distantPast
    private var looking = false
    private let queue = DispatchQueue(label: "standby-feed", qos: .userInitiated)
    private static let onQueue = DispatchSpecificKey<Bool>()

    init() { queue.setSpecific(key: Self.onQueue, value: true) }

    /// Whether the standby is connected.
    var isHeard: Bool { lock.withLock { waiter != nil || Date().timeIntervalSince(heardAt) < 5 } }

    static func takes(_ path: String) -> Bool { path == route || path.hasPrefix(route + "/") }

    static func signedText(_ device: String, _ nonce: String, _ payload: String) throws -> String {
        try ClusterText.canonical("standby", [("device", device), ("nonce", nonce), ("body", ClusterCrypto.hashHex(payload))])
    }

    func handle(_ host: ClusterHost, method: String, path: String, headers: [String: String], body: Data, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                onGone: ((@escaping () -> Void) -> Void)? = nil, reply: @escaping (ClusterHost.Reply) -> Void) {
        do {
            guard let k = host.openKernel(), k.clusterId != nil else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
            let device = try host.authenticate(k, method: method, path: path, headers: headers, body: body, now: now)
            guard host.withKernel({ $0.standbyId }) == device.id else { throw ClusterError(code: "not-standby", message: "This device isn't the standby.", status: 403) }
            if method == "POST", path == Self.route { return try poll(host, device, (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:], now, onGone, reply) }
            let parts = path.dropFirst(Self.route.count).split(separator: "/").map(String.init) // tab/<id>/<part>/<index>/<hash>
            guard method == "GET", parts.count == 5, parts[0] == "tab", let id = UUID(uuidString: parts[1]), let index = Int(parts[3]), (0..<100_000).contains(index) else {
                throw ClusterError(code: "not-found", message: "Unknown cluster route.", status: 404)
            }
            let got = try TabShips.read(id, part: parts[2], hash: parts[4], index: index, host: host)
            reply(.init(status: 200, body: ["data": got.data.base64EncodedString(), "end": got.end]))
        } catch {
            let e = error as? ClusterError
            reply(.init(status: e?.status ?? 500, body: ["error": e?.message ?? "cluster request failed", "code": e?.code ?? "failed"]))
        }
    }

    private func poll(_ host: ClusterHost, _ device: DeviceRecord, _ json: [String: Any], _ now: Int64, _ onGone: ((@escaping () -> Void) -> Void)?, _ reply: @escaping (ClusterHost.Reply) -> Void) throws {
        guard let nonce = json["nonce"] as? String, nonce.count <= 128 else { throw ClusterError(code: "bad-request", message: "Malformed request.") }
        let position = (json["log"] as? String).flatMap { log in (json["seq"] as? NSNumber).map { KernelPosition(log: log, seq: $0.int64Value) } }
        let key = try host.deviceKey().secretKey
        let send: ([String: Any]) -> Void = { body in
            guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]) else { return reply(.init(status: 500, body: ["error": "cluster request failed"])) }
            let payload = String(decoding: data, as: UTF8.self)
            guard let text = try? Self.signedText(device.id, nonce, payload) else { return }
            reply(.init(status: 200, body: ["payload": payload, "signature": ClusterCrypto.sign(text, secretKey: key)]))
        }
        let began = try host.withKernel { k -> Bool in
            // With voters the records come from the store, and only the tabs' copies from here.
            guard !k.isReplicated else { return false }
            let new = !k.isLogging
            try k.setLogging(true)
            if k.standbyHeard.map({ now - $0.at > 5_000 || $0.seq != position?.seq ?? 0 }) ?? true { try k.hearStandby(seq: position?.seq ?? 0, now: now) }
            return new
        } ?? false
        if began { Log.write("cluster-standby: \(device.id) keeps a copy from now on") }
        TabShipper.copyOwn(true)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + waitSeconds)
        timer.setEventHandler { [weak self] in self?.answer([:]) }
        let mine = Waiter(position: position, tabs: json["tabs"] as? String ?? "", send: send, timer: timer)
        let old = lock.withLock { () -> Waiter? in
            defer { waiter = mine }
            return waiter
        }
        old?.timer.cancel()
        old?.send([:])
        timer.resume()
        // It hung up, as a standby does that takes over: waiting on would keep this device from asking whether it did.
        onGone? { [weak self] in self?.forget(mine.id) }
        changed(host)
    }

    /// Not `heardAt`: a hang-up says nothing new about the standby.
    private func forget(_ id: UUID) {
        let gone = lock.withLock { () -> Waiter? in
            guard waiter?.id == id else { return nil }
            defer { waiter = nil }
            return waiter
        }
        gone?.timer.cancel()
        gone?.send([:])
    }

    private func answer(_ body: [String: Any]) {
        let now = lock.withLock { () -> Waiter? in
            defer { waiter = nil; heardAt = Date() }
            return waiter
        }
        now?.timer.cancel()
        now?.send(body)
    }

    /// Something may have changed: the kernel, or a tab's copy. One flag without a standby.
    func changed(_ host: ClusterHost) {
        // Looking uses the kernel too, which says so here again.
        guard DispatchQueue.getSpecific(key: Self.onQueue) == nil, lock.withLock({ () -> Bool in
            guard waiter != nil, !looking else { return false }
            looking = true
            return true
        }) else { return }
        queue.async { [self] in
            lock.withLock { looking = false }
            guard let (position, tabs) = lock.withLock({ waiter.map { ($0.position, $0.tabs) } }) else { return }
            var body: [String: Any] = [:]
            let (voters, new) = (try? host.withKernel { k -> (Bool, [String: Any]?) in k.isReplicated ? (true, nil) : (false, k.logHead == position ? nil : try k.copy(after: position)) }) ?? (false, nil)
            if let new { body["copy"] = new }
            if voters, position != nil { body["voters"] = true }
            let all = TabShips.manifest(host), digest = TabShips.digest(all)
            if digest != tabs { (body["tabs"], body["digest"]) = (all, digest) }
            if !body.isEmpty { answer(body) }
        }
    }
}

/// The standby's side: a copy of the cluster's records in a file of its own, and the tabs' copies beside it.
final class StandbyCopy: @unchecked Sendable {
    let member: ClusterMember
    private var host: ClusterHost { member.host }
    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    private var mirror: ClusterKernel?
    private var fetching: Task<Void, Never>?

    init(_ member: ClusterMember) { self.member = member }

    private var file: URL { host.folder.appendingPathComponent("standby.sqlite") }
    private var tabs: URL { host.folder.appendingPathComponent("standby") }
    private var list: URL { tabs.appendingPathComponent("tabs.json") }

    /// What each heartbeat's answer says.
    func set(_ on: Bool) { on ? start() : drop() }

    private func start() {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task.detached(priority: .utility) { [weak self] in
                var pause = 1.0
                while !Task.isCancelled, let self {
                    if await self.poll() { pause = 1; continue }
                    pause = min(pause * 2, 10)
                    try? await Task.sleep(for: .seconds(pause)) // check:allow-timer: the main device is away; bounded backoff before asking again
                }
            }
        }
    }

    func stop() {
        lock.withLock {
            loop?.cancel(); fetching?.cancel()
            (loop, fetching, mirror) = (nil, nil, nil)
        }
    }

    /// Another device is the standby now: nothing of the cluster's records stays here.
    func drop() {
        stop()
        forgetRecords()
        try? FileManager.default.removeItem(at: tabs)
    }

    /// The voters keep the records now: an old copy must never be promoted.
    private func forgetRecords() {
        lock.withLock {
            mirror = nil
            for f in [file.path, file.path + "-wal", file.path + "-shm"] { try? FileManager.default.removeItem(atPath: f) }
        }
    }

    private func withMirror<T>(_ body: (ClusterKernel) throws -> T) throws -> T {
        try lock.withLock {
            if mirror == nil { mirror = try ClusterKernel(path: file.path) }
            return try body(mirror!)
        }
    }

    /// Up to where this device has everything.
    var position: KernelPosition? { FileManager.default.fileExists(atPath: file.path) ? (try? withMirror { $0.copied }) ?? nil : nil }

    private func poll() async -> Bool {
        guard let m = member.membership else { return false }
        let nonce = ClusterCrypto.randomNonceText(), have = try? withMirror { $0.copied }
        var body: [String: Any] = ["nonce": nonce, "tabs": TabShips.digest(known())]
        (body["log"], body["seq"]) = (have?.log, have?.seq)
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let reply = try? await member.request(m.address, "POST", StandbyFeed.route, body: data, signedAs: m.deviceId, timeout: 45), reply.status == 200,
              let payload = reply.json["payload"] as? String, let signature = reply.json["signature"] as? String,
              let text = try? StandbyFeed.signedText(m.deviceId, nonce, payload), ClusterCrypto.verify(text, signature: signature, publicKey: m.coordinatorKey),
              !Task.isCancelled, let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return false }
        do {
            if json["voters"] as? Bool == true { forgetRecords() }
            if let copy = json["copy"] as? [String: Any] { _ = try withMirror { try $0.apply(copy) } }
        } catch {
            Log.write("cluster-standby: a change couldn't be kept: \(error)")
            return false
        }
        if let all = json["tabs"] as? [String: Any] {
            do { try await take(all, m) } catch {
                Log.write("cluster-standby: a tab's copy didn't arrive: \((error as? ClusterError)?.code ?? error.localizedDescription)")
                return false
            }
        }
        return true
    }

    private func known() -> [String: Any] { (try? Data(contentsOf: list)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:] }

    /// Brings the copies here to what the main device has. Each is replaced whole.
    private func take(_ all: [String: Any], _ m: ClusterMember.Membership) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: tabs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var now = known()
        for id in now.keys where all[id] == nil { try? fm.removeItem(at: tabs.appendingPathComponent(id)); now[id] = nil }
        for (id, item) in all {
            guard UUID(uuidString: id)?.uuidString == id, let entry = item as? [String: Any] else { continue }
            let to = tabs.appendingPathComponent(id), new = tabs.appendingPathComponent("\(id).new")
            if let ship = TabShips.ship(entry["ship"]) {
                // What this device runs itself is here already.
                if ship.device != m.deviceId, (try? PrivateFile.read(TabShips.Ship.self, from: to.appendingPathComponent("ship.json"))) != ship {
                    try? fm.removeItem(at: new)
                    try fm.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    do { for (part, hash) in ship.parts { try await fetch(id, part, hash, to: new.appendingPathComponent(part), m) } } catch let e as ClusterError where e.code == "no-copy" {
                        continue // Replaced meanwhile: the next answer names the newer one.
                    }
                    try PrivateFile.write(ship, to: new.appendingPathComponent("ship.json"))
                    try lock.withLock {
                        guard !Task.isCancelled else { throw CancellationError() }
                        try? fm.removeItem(at: to)
                        try fm.moveItem(at: new, to: to)
                    }
                }
                now[id] = entry
                try PrivateFile.write(try JSONSerialization.data(withJSONObject: now), to: list)
            } else if TabShips.pin(entry["pin"]) != nil {
                // A pinned tab never ships conversation or workspace files; drop any earlier copy if it was just pinned.
                if fm.fileExists(atPath: to.path) { try? fm.removeItem(at: to) }
                now[id] = entry
                try PrivateFile.write(try JSONSerialization.data(withJSONObject: now), to: list)
            }
        }
        try PrivateFile.write(try JSONSerialization.data(withJSONObject: now), to: list)
    }

    private func fetch(_ id: String, _ part: String, _ hash: String, to file: URL, _ m: ClusterMember.Membership) async throws {
        try PrivateFile.write(Data(), to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var index = 0, end = false
        while !end {
            let reply = try await member.request(m.address, "GET", "\(StandbyFeed.route)/tab/\(id)/\(part)/\(index)/\(hash)", signedAs: m.deviceId, timeout: 60)
            guard reply.status == 200, let data = (reply.json["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
                throw ClusterError(code: reply.json["code"] as? String ?? "transfer", message: "A tab's copy didn't arrive.", status: 409)
            }
            try handle.write(contentsOf: data)
            end = reply.json["end"] as? Bool ?? true
            index += 1
        }
        guard try ClusterRunner.hash(file) == hash else { throw ClusterError(code: "damaged", message: "A tab's copy didn't arrive whole.", status: 409) }
    }

    // MARK: Promotion

    /// Whether the copy knows this paired device as one that may approve.
    func canApprove(_ signerId: String) -> Bool { position != nil && (try? withMirror { $0.approver(signerId) != nil }) == true }

    /// What shows an app that this device may take over.
    func proof() -> [GrantProof] {
        guard let m = member.membership, position != nil else { return [] }
        return (try? withMirror { k in k.device(m.deviceId).map { k.proof(of: ($0.id, $0.publicKey)) } }) ?? []
    }

    /// What the owner signs, here at the console or on a phone.
    func promotion(signerId: String, knows: (epoch: Int, revoked: [RevokedKey])? = nil, now: Int64) throws -> Promotion {
        try refuseWithVoters()
        guard let m = member.membership, position != nil else { throw ClusterError(code: "no-copy", message: "This device keeps no copy of the cluster, so it can't take over.", status: 404) }
        return try withMirror { try $0.promotionFor(m.deviceId, signerId: signerId, knows: knows, now: now) }
    }

    /// Makes this device the coordinator. Everything happens in a second file that takes its place as the last step,
    /// so a failure or a power cut before that leaves a standby.
    func promote(_ p: Promotion, now: Int64) throws {
        try refuseWithVoters()
        guard let m = member.membership, position != nil else { throw ClusterError(code: "no-copy", message: "This device keeps no copy of the cluster, so it can't take over.", status: 404) }
        let key = try host.deviceKey(), fm = FileManager.default, next = host.folder.appendingPathComponent("kernel.next.sqlite")
        try withMirror { try $0.write(to: next.path) }
        defer { for f in [next.path, next.path + "-wal", next.path + "-shm"] { try? fm.removeItem(atPath: f) } }
        do {
            let k = try ClusterKernel(path: next.path)
            try k.promote(p, me: (m.deviceId, key.publicKey), now: now, sign: { ClusterCrypto.sign($0, secretKey: key.secretKey) })
            try k.close()
        }
        try finish(next, me: m.deviceId)
        Log.write("cluster-standby: \(m.deviceId) coordinates now, epoch \(p.toEpoch), after \(p.fromHolder)")
    }

    private func refuseWithVoters() throws {
        guard !host.voting.votes else { throw ClusterError(code: "voters", message: "This cluster's voters choose the next main device by themselves, so there is nothing to promote.", status: 409) }
    }

    /// The last steps of a change of coordinator, whoever decided it. `next` is this device's kernel, ready and closed.
    func finish(_ next: URL, me: String) throws {
        stop()
        try TabShips.adopt(from: tabs, known(), me: me, host: host)
        try FileManager.default.moveItem(at: next, to: URL(fileURLWithPath: host.kernelPath))
        host.settleFiles()
        drop()
    }
}
#endif
