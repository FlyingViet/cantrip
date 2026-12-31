import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// This Mac as a member of another device's cluster (design sections 10.2-10.5 and 19.5): it asks
/// to join, sends a signed heartbeat, applies cluster settings it can verify, reports its own
/// settings and runs the changes a paired client addressed to it. Nothing here runs, and no file
/// exists, until `cantrip cluster join` is approved.
final class ClusterMember: @unchecked Sendable {
    static let shared = ClusterMember(host: .shared)

    struct Membership: Codable, Equatable {
        var address: String
        var clusterId: String
        var clusterName: String
        var deviceId: String
        var coordinatorId: String
        var coordinatorName: String
        /// The founding device's key, pinned when this device was admitted.
        var coordinatorKey: String
        var roles: [String] = []
        var state = "ready"
        var epoch = 0
        var settingsRevision = 0
        /// Newest revision applied of each signed setting.
        var applied: [String: Int] = [:]
        /// Cluster values as applied here, so a change made around Settings is put back.
        var values: [String: String] = [:]
        var seeded = false
        var managed = ClusterBundles.Managed()
        /// Bundle key → digest applied.
        var bundles: [String: String] = [:]
        /// What still needs a person on this device, by bundle or refused setting.
        var steps: [String: [String]] = [:]
        var lastHeartbeat: Int64 = 0
        /// Who may approve, as the founding device signed them; the coordinator's last answer. Nil in older files.
        var approvers: [ClusterApprover]?
        /// The build an owner approved for an upgrade, as verified here.
        var approvedBuild: UpgradeBuild?
        // For the day the coordinator is lost. All nil in older files.
        /// How often the cluster had changed its coordinator by the one this device follows.
        var coordinatorEpoch: Int?
        /// Who else may coordinate, and where to ask them.
        var candidates: [Succession.Candidate]?
        /// Keys of the coordinators this device followed before, by ID: their grants lead to the next one.
        var followed: [String: String]?
        /// Every removal heard of. It only grows, so a coordinator that missed one can't undo it here.
        var revoked: [String]?
        /// The paired clients with a key of their own, removed ones too, and where clients find each member.
        var clients: [ClusterClient]?
        var hosts: [ClientHost]?
    }

    private struct PendingJoin: Codable {
        var address: String; var requestId: String; var deviceId: String
        /// Adoption: the key that proved the code. Nobody else can take this device.
        var coordinatorKey: String?
    }

    /// What the member reads and changes on this Mac. Tests replace it.
    struct Local {
        /// Applies one verified value; returns the value as this Mac stored it.
        var apply: @MainActor (String, String) -> String?
        /// This Mac's Device and Pinned settings, and a digest that moves when they do.
        var settings: @MainActor () -> (revision: String, manifest: [String: Any])
        /// Runs a paired client's change: `{changes}`, `{action}` or `{verify}`. The reply goes back as is.
        var run: @MainActor ([String: Any]) async -> [String: Any]
        var probe: @MainActor () async -> ClusterProbe
        var bundles: ClusterBundles
        /// The services this device runs for the cluster.
        var services: ServiceRunner?
        var upgrades: UpgradeAgent?
    }

    typealias Transport = (URLRequest) async throws -> (Data, Int)

    let host: ClusterHost
    var local: Local?
    private let send: Transport
    private let clock: () -> Int64
    private let lock = NSLock()
    private var cached: Membership?
    private var loaded = false
    /// Raised as the membership is erased, so what a heartbeat still brings can't save it again.
    private var erasures = 0
    private var timer: DispatchSourceTimer?
    private var beating = false
    private var beats = 0
    private var wantsProbe = true
    private var sentSettings = ""
    private var results: [[String: Any]] = []
    private var finished: [String] = []
    private var steps: [String] = []
    /// Whether the last heartbeat reached the coordinator.
    private(set) var online = false
    /// Heartbeats without an answer, and since when.
    private var misses = 0, lostAt: Date?
    /// When the coordinator last answered, on a clock that nobody sets.
    private var heardAt: UInt64?
    /// The copy of the cluster's records, on the standby.
    private(set) lazy var copy = StandbyCopy(self)
    /// Tells the owner's phones when the coordinator goes quiet.
    private(set) lazy var headWatch = HeadWatch(file: { [host] in host.folder.appendingPathComponent("head-watch.json") })
    /// Another device coordinates from now on.
    var onFollow: (@Sendable () -> Void)?
    /// Whether the cluster copies Home to this device, with each answer; true when that is news.
    var onHomeCopy: (@Sendable (Bool) -> Bool)?
    /// The membership or what Settings show about it changed.
    var onChange: (@Sendable () -> Void)?

    /// The coordinator didn't answer twice in a row.
    var isLost: Bool { lock.withLock { misses >= 2 } }

    static let interval: DispatchTimeInterval = .seconds(2)
    static let probeEvery = 60

    init(host: ClusterHost, clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         send: @escaping Transport = ClusterMember.http) {
        self.host = host
        self.clock = clock
        self.send = send
        host.clients.member = self
    }

    /// Milliseconds since the coordinator answered; nil when it hasn't since this start.
    func silence() -> UInt64? {
        let now = host.clients.ticks()
        return lock.withLock { heardAt }.map { now - min(now, $0) }
    }

    static let http: Transport = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    var membershipFile: URL { host.folder.appendingPathComponent("membership.json") }
    private var pendingFile: URL { host.folder.appendingPathComponent("pending-join.json") }

    var membership: Membership? {
        lock.withLock {
            if !loaded {
                loaded = true
                cached = (try? Data(contentsOf: membershipFile)).flatMap { try? JSONDecoder().decode(Membership.self, from: $0) }
            }
            return cached
        }
    }

    func reload() { lock.withLock { loaded = false } }

    /// Whose word counts here, for the store's entries.
    static func trust(_ m: Membership) -> StoreTrust {
        StoreTrust(clusterId: m.clusterId, rank: CoordinatorRank(epoch: m.coordinatorEpoch ?? 1, holder: m.coordinatorId), keys: (m.followed ?? [:]).merging([m.coordinatorId: m.coordinatorKey]) { $1 }, revoked: Set(m.revoked ?? []))
    }

    private func save(_ m: Membership) throws {
        try PrivateFile.write(m, to: membershipFile)
        lock.withLock { cached = m; loaded = true }
    }

    /// Whether this Mac is still in the cluster `m` names, and hasn't left it since `mark`. `cantrip cluster leave`
    /// erases the file from its own process.
    private func stays(_ m: Membership, _ mark: Int) -> Bool { lock.withLock { staysLocked(m, mark) } }

    private func staysLocked(_ m: Membership, _ mark: Int) -> Bool {
        guard erasures == mark, let data = try? Data(contentsOf: membershipFile), let now = try? JSONDecoder().decode(Membership.self, from: data) else { return false }
        return now.clusterId == m.clusterId && now.deviceId == m.deviceId && now.coordinatorKey == m.coordinatorKey
    }

    /// Keeps what a heartbeat learned, unless this Mac left meanwhile: checked and written as one step.
    private func keep(_ m: Membership, _ mark: Int, write: Bool) -> Bool {
        lock.withLock {
            guard staysLocked(m, mark) else { return false }
            if write { try? PrivateFile.write(m, to: membershipFile) }
            cached = m
            loaded = true
            return true
        }
    }

    // MARK: Join

    /// A full member talks only to an encrypted address (Tailscale Serve's https) or this Mac itself.
    static func address(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        let full = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URL(string: full), let host = url.host, !host.isEmpty, url.user == nil, url.query == nil,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)) else {
            throw ClusterError(code: "bad-address", message: "Use the other device's https address, such as https://desk-a.example.ts.net.")
        }
        return full
    }

    func request(_ address: String, _ method: String, _ path: String, body: Data = Data(), signedAs device: String? = nil, timeout: TimeInterval = 10) async throws -> (json: [String: Any], status: Int) {
        guard let url = URL(string: address + path) else { throw ClusterError(code: "bad-address", message: "Malformed address.") }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = method
        if !body.isEmpty { r.httpBody = body }
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        if let device {
            let ts = clock(), nonce = ClusterCrypto.randomNonceText()
            let text = try ClusterText.requestAuth(deviceId: device, method: method, path: path, timestamp: ts, nonce: nonce,
                                                   bodyHash: ClusterCrypto.hashHex(String(decoding: body, as: UTF8.self)))
            r.setValue(device, forHTTPHeaderField: "x-cantrip-device")
            r.setValue(String(ts), forHTTPHeaderField: "x-cantrip-ts")
            r.setValue(nonce, forHTTPHeaderField: "x-cantrip-nonce")
            r.setValue(try host.sign(text), forHTTPHeaderField: "x-cantrip-signature")
        }
        let (data, status) = try await send(r)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:], status)
    }

    /// Asks to join; returns the code the owner types in, or nil when Tailscale vouches for this device.
    func requestJoin(_ text: String, name: String) async throws -> String? {
        guard membership == nil else { throw ClusterError(code: "exists", message: "This Mac is already in a cluster. Run `cantrip cluster leave` first.", status: 409) }
        guard !host.hasCluster else { throw ClusterError(code: "exists", message: "This Mac already coordinates a cluster.", status: 409) }
        let address = try Self.address(text)
        let id = ClusterHost.deviceID(name)
        let body = try JSONSerialization.data(withJSONObject: [
            "deviceId": id, "name": name, "publicKey": try host.deviceKey().publicKey, "tier": "member",
            "roles": ["runner", "executor", "service", "storage"], "nonce": UUID().uuidString.lowercased(), "protocol": ClusterProtocol.version,
        ] as [String: Any])
        let reply = try await request(address, "POST", "/cluster/v1/join", body: body)
        guard reply.status == 202, let requestId = reply.json["requestId"] as? String else {
            throw ClusterError(code: reply.json["code"] as? String ?? "join", message: reply.json["error"] as? String ?? "The other device didn't take the request (\(reply.status)).", status: reply.status)
        }
        try PrivateFile.write(PendingJoin(address: address, requestId: requestId, deviceId: id), to: pendingFile)
        return reply.json["code"] as? String
    }

    /// A request lives five minutes. One that Cantrip quit in the middle of leaves its file, which stops counting.
    var hasPendingJoin: Bool {
        guard let written = (try? FileManager.default.attributesOfItem(atPath: pendingFile.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(written) < 600
    }

    /// Adoption: checks that the main device's encrypted address answers here, then remembers where to finish.
    func expectAdmission(_ invitation: AdoptionInvitation, deviceId: String) async throws {
        guard membership == nil, !host.hasCluster else { throw ClusterAdoption.error("closed") }
        let address = try Self.address(invitation.address)
        guard let reply = try? await request(address, "GET", "/cluster/v1/discovery"), reply.status == 200, reply.json["protocol"] != nil else {
            throw ClusterAdoption.error("unreachable")
        }
        try PrivateFile.write(PendingJoin(address: address, requestId: invitation.requestId, deviceId: deviceId, coordinatorKey: invitation.mainKey), to: pendingFile)
    }

    func forgetPendingJoin() { try? FileManager.default.removeItem(at: pendingFile) }

    /// "pending", "admitted", "refused" or "expired".
    /// Right after an adoption the main device may not have written the request yet.
    func pollJoin(adopted: Bool = false) async throws -> String {
        guard let pending = try PrivateFile.read(PendingJoin.self, from: pendingFile) else { return membership == nil ? "expired" : "admitted" }
        let reply = try await request(pending.address, "GET", "/cluster/v1/join/\(pending.requestId)")
        let state = reply.json["state"] as? String ?? (reply.status == 404 && !adopted ? "expired" : "pending")
        if state == "pending" { return state }
        if state == "admitted", let device = reply.json["device"] as? [String: Any], let cluster = reply.json["clusterId"] as? String,
           let key = reply.json["coordinatorKey"] as? String, !key.isEmpty, pending.coordinatorKey == nil || pending.coordinatorKey == key, let coordinator = reply.json["coordinator"] as? String {
            try save(Membership(address: pending.address, clusterId: cluster, clusterName: reply.json["clusterName"] as? String ?? "Cantrip",
                                deviceId: pending.deviceId, coordinatorId: coordinator, coordinatorName: reply.json["coordinatorName"] as? String ?? coordinator,
                                coordinatorKey: key, roles: device["roles"] as? [String] ?? []))
        }
        try? FileManager.default.removeItem(at: pendingFile)
        return state
    }

    /// Erases the key and everything the cluster gave this device; its settings keep their last values.
    func erase() {
        stop()
        copy.drop()
        host.voting.erase()
        headWatch.forget()
        local?.services?.stopAllSoon()
        ClusterAdoptable(folder: host.folder).left()
        lock.withLock {
            erasures += 1
            for file in [membershipFile, pendingFile] { try? FileManager.default.removeItem(at: file) }
            cached = nil; loaded = true; online = false
        }
        try? host.forgetDeviceKey()
        onChange?()
    }

    // MARK: Heartbeat

    func start() {
        guard membership != nil, timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now(), repeating: Self.interval, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.local?.services?.fence()
            Task { await self.beat() }
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        copy.stop()
    }

    /// Tells the coordinator that this Mac restarts or sleeps, so nobody is told that it is gone. An older one doesn't know the
    /// question, which changes nothing.
    @discardableResult
    func leaves(_ kind: ClusterOutages.Away, timeout: TimeInterval = 2) async -> Bool {
        guard let m = membership, let body = try? JSONSerialization.data(withJSONObject: ["kind": kind.rawValue]) else { return false }
        return (try? await request(m.address, "POST", "/cluster/v1/away", body: body, signedAs: m.deviceId, timeout: timeout))?.status == 200
    }

    /// The same from the main thread of an app that is about to quit: it waits, but never longer than the request may take.
    func leavesNow(_ kind: ClusterOutages.Away) {
        guard membership != nil else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached { await self.leaves(kind); done.signal() }
        _ = done.wait(timeout: .now() + 2.5)
    }

    func probeSoon() { lock.withLock { wantsProbe = true } }

    enum Outcome: Equatable { case ok, removed, unreachable, notMember, busy }

    @discardableResult
    func beat() async -> Outcome {
        guard lock.withLock({ () -> Bool in if beating { return false }; beating = true; return true }) else { return .busy }
        defer { lock.withLock { beating = false } }
        var outcome = await exchange()
        // A finished command answers right away, not a beat later.
        if outcome == .ok, lock.withLock({ !results.isEmpty }) { outcome = await exchange() }
        if outcome == .ok { lock.withLock { (misses, lostAt) = (0, nil) } } else if outcome == .unreachable, await followNext() { outcome = await exchange() }
        if outcome == .unreachable, let m = membership { headWatch.unanswered(m.coordinatorName, from: host.ownName, now: clock()) }
        return outcome
    }

    /// The coordinator didn't answer. After a few tries this device asks the others that may coordinate, and follows one that proves it does.
    private func followNext() async -> Bool {
        let due = lock.withLock { () -> Bool in
            misses += 1
            lostAt = lostAt ?? Date()
            return misses >= 3 || Date().timeIntervalSince(lostAt!) > 6
        }
        let mark = lock.withLock { erasures }
        guard due, let m = membership else { return false }
        let trusted = (m.followed ?? [:]).merging([m.coordinatorId: m.coordinatorKey]) { $1 }
        for c in m.candidates ?? [] where c.id != m.deviceId && c.id != m.coordinatorId {
            guard let claim = await Succession.ask(c.address, clusterId: m.clusterId, rank: CoordinatorRank(epoch: m.coordinatorEpoch ?? 1, holder: m.coordinatorId),
                                                   trusted: trusted, revoked: Set(m.revoked ?? []), over: self) else { continue }
            guard claim.holder == c.id, claim.publicKey == c.key else { continue }
            var next = m
            (next.address, next.coordinatorId, next.coordinatorName, next.coordinatorKey, next.coordinatorEpoch) = (c.address, claim.holder, claim.name, claim.publicKey, claim.epoch)
            next.followed = trusted
            next.candidates = (m.candidates ?? []).filter { $0.id != c.id } + [.init(id: m.coordinatorId, key: m.coordinatorKey, name: m.coordinatorName, address: m.address)]
            // It signed everything again itself, and nothing the last one signed counts any more.
            (next.applied, next.settingsRevision) = ([:], 0)
            guard lock.withLock({ () -> Bool in
                guard staysLocked(m, mark), (try? PrivateFile.write(next, to: membershipFile)) != nil else { return false }
                (cached, loaded, misses, lostAt, sentSettings, wantsProbe) = (next, true, 0, nil, "", true)
                return true
            }) else { return false }
            host.clients.reportAgain()
            Log.write("cluster-leader: \(m.coordinatorId) is gone; following \(claim.holder), epoch \(claim.epoch)")
            copy.stop()
            onFollow?()
            onChange?()
            return true
        }
        return false
    }

    private func exchange() async -> Outcome {
        let mark = lock.withLock { erasures }
        guard var m = membership, let local else { return .notMember }
        let (probeNow, sending) = lock.withLock { () -> (Bool, [[String: Any]]) in
            beats += 1
            let due = wantsProbe || beats % Self.probeEvery == 0
            wantsProbe = false
            return (due, results)
        }
        var body: [String: Any] = ["settingsRevision": m.settingsRevision, "watches": true]
        if !sending.isEmpty { body["results"] = sending }
        if probeNow {
            await retryBundles(&m, local, mark)
            var probe = await local.probe()
            probe.details["pendingManualSteps"] = m.steps.sorted { $0.key < $1.key }.flatMap(\.value)
            body["probe"] = probe.json
        }
        let own = await local.settings()
        if own.revision != lock.withLock({ sentSettings }) { body["settings"] = ["revision": own.revision, "manifest": own.manifest] }
        let services = local.services?.reports ?? [:], asked = ServiceRunner.clock()
        if !services.isEmpty { body["services"] = services.mapValues(\.json) }
        if let said = await local.upgrades?.report() { body["upgrade"] = said }
        if let vote = host.voting.report(m.deviceId) { body["store"] = vote }
        if let said = host.clients.report(m, probing: probeNow) { body["clients"] = said }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return .unreachable }
        guard stays(m, mark) else { return left() } // Signing would make a new key.
        let answer = try? await request(m.address, "POST", "/cluster/v1/heartbeat", body: data, signedAs: m.deviceId)
        guard stays(m, mark) else { return left() }
        guard let reply = answer else {
            if probeNow { probeSoon() }
            host.clients.reportAgain()
            return offline()
        }
        if reply.status == 401, reply.json["code"] as? String == "revoked" {
            Log.write("cluster: this Mac was removed; its cluster key is erased")
            erase()
            return .removed
        }
        guard reply.status == 200 else {
            if probeNow { probeSoon() }
            host.clients.reportAgain()
            return offline()
        }
        lock.withLock {
            sentSettings = own.revision
            heardAt = host.clients.ticks()
            results.removeFirst(min(sending.count, results.count))
        }
        headWatch.answered(m.coordinatorId, offer: reply.json["watch"] as? [String: Any], now: clock())
        let before = m
        m.epoch = reply.json["epoch"] as? Int ?? m.epoch
        m.state = reply.json["state"] as? String ?? m.state
        m.roles = reply.json["roles"] as? [String] ?? m.roles
        m.clusterName = reply.json["clusterName"] as? String ?? m.clusterName
        m.coordinatorName = reply.json["coordinatorName"] as? String ?? m.coordinatorName
        if reply.json["probe"] as? Bool == true { probeSoon() }
        if let list = reply.json["successors"] as? [[String: Any]] {
            m.coordinatorEpoch = reply.json["coordinatorEpoch"] as? Int ?? m.coordinatorEpoch
            m.candidates = list.compactMap { c in
                guard let id = c["id"] as? String, let key = c["key"] as? String, let name = c["name"] as? String, let address = c["address"] as? String else { return nil }
                return .init(id: id, key: key, name: name, address: address)
            }
            m.revoked = Set(m.revoked ?? []).union(reply.json["revoked"] as? [String] ?? []).sorted()
        }
        // A coordinator that went back to an older version has no list, and then this device takes none either.
        m.clients = reply.json["clients"] == nil ? nil : Self.list(reply.json["clients"]) ?? m.clients
        m.hosts = Self.list(reply.json["hosts"]) ?? m.hosts
        await applySettings(reply.json, &m, local, mark)
        guard stays(m, mark) else { return left() }
        if let runner = local.services {
            let wanted = reply.json["services"] as? [String: Int] ?? [:]
            Task.detached { runner.apply(wanted, asked: asked) } // Waits for a program that ends.
        }
        await followUpgrade(reply.json["upgrade"], m, local)
        var visible = m != before
        m.lastHeartbeat = clock()
        guard keep(m, mark, write: visible) else { return left() }
        if m.clients != before.clients || m.hosts != before.hosts || m.revoked != before.revoked { host.clients.changed() }
        if !online { visible = true }
        lock.withLock { online = erasures == mark }
        for command in reply.json["commands"] as? [[String: Any]] ?? [] {
            guard stays(m, mark) else { return left() }
            await run(command, local)
        }
        guard stays(m, mark) else { return left() }
        if let on = reply.json["standby"] as? Bool { copy.set(on) }
        if let on = reply.json["home"] as? Bool, let onHomeCopy, onHomeCopy(on) { visible = true }
        if let store = reply.json["store"] as? [String: Any] { host.voting.told(store, m) }
        if m.state == "draining" { _ = try? await request(m.address, "POST", "/cluster/v1/drained", body: Data("{}".utf8), signedAs: m.deviceId) }
        if visible { onChange?() }
        return .ok
    }

    private static func list<T: Decodable>(_ json: Any?) -> [T]? {
        (json as? [Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder().decode([T].self, from: $0) }
    }

    private func followUpgrade(_ json: Any?, _ m: Membership, _ local: Local) async {
        guard let agent = local.upgrades else { return }
        await agent.follow(UpgradeAgent.Order(json: json), m.approvedBuild) { [weak self] digest, part in
            guard let self else { return nil }
            let reply = try await self.request(m.address, "GET", "/cluster/v1/upgrade/\(digest)/\(part)", signedAs: m.deviceId, timeout: 120)
            if reply.status == 404 { return nil }
            guard reply.status == 200, let data = (reply.json["data"] as? String).flatMap({ Data(base64Encoded: $0) }), let parts = reply.json["parts"] as? Int else {
                throw ClusterError(code: "fetch", message: reply.json["error"] as? String ?? "The coordinator didn't send the build (\(reply.status)).", status: reply.status)
            }
            return (data, parts)
        }
    }

    /// This Mac left during the heartbeat: nothing it brought counts, and the membership is read again.
    private func left() -> Outcome {
        lock.withLock { loaded = false; online = false }
        return .notMember
    }

    private func offline() -> Outcome {
        let changed = lock.withLock { () -> Bool in defer { online = false }; return online }
        if changed { onChange?() }
        return .unreachable
    }

    private func run(_ command: [String: Any], _ local: Local) async {
        guard let id = command["id"] as? String, !lock.withLock({ finished.contains(id) }) else { return }
        lock.withLock { finished = finished.suffix(50) + [id] }
        var result = await local.run(command)
        result["id"] = id
        lock.withLock { results.append(result) }
    }

    // MARK: Cluster settings

    static func rows(_ json: [String: Any]) -> [ClusterSettingRow] {
        (json["settings"] as? [[String: Any]] ?? []).compactMap { r in
            guard let key = r["key"] as? String, let value = r["value"] as? String, let revision = r["revision"] as? Int else { return nil }
            return ClusterSettingRow(key: key, value: value, revision: revision, signerId: r["signerId"] as? String, signature: r["signature"] as? String)
        }.sorted { $0.revision < $1.revision }
    }

    private func applySettings(_ json: [String: Any], _ m: inout Membership, _ local: Local, _ mark: Int) async {
        guard let revision = json["settingsRevision"] as? Int else { return }
        let approvers = (json["approvers"] as? [[String: Any]] ?? []).compactMap { a -> ClusterApprover? in
            guard let id = a["id"] as? String, let name = a["name"] as? String, let key = a["publicKey"] as? String, let nonce = a["nonce"] as? String,
                  let signer = a["signerId"] as? String, let signature = a["signature"] as? String else { return nil }
            return ClusterApprover(id: id, name: name, publicKey: key, nonce: nonce, signerId: signer, signature: signature)
        }
        let trust = ClusterTrust(founderId: m.coordinatorId, founderKey: m.coordinatorKey, approvers: approvers, revoked: json["revoked"] as? [String] ?? [])
        m.approvers = approvers.filter { trust.approver($0.id) == $0.publicKey }
        let seeding = !m.seeded
        for row in Self.rows(json) {
            guard stays(m, mark) else { return }
            if let reason = trust.refusal(row, applied: m.applied[row.key] ?? 0) {
                m.steps[row.key] = ["The change to \(ClusterBundles.labels[row.key] ?? row.key) was refused: \(reason)"]
                Log.write("cluster: refused \(row.key) (\(reason))")
                continue
            }
            if row.key == ClusterUpgrade.key {
                m.approvedBuild = try? JSONDecoder().decode(UpgradeBuild.self, from: Data(row.value.utf8))
            } else if ClusterBundles.labels[row.key] != nil {
                guard await applyBundle(row.key, row.value, &m, local, mark) else { return } // Asked for again next time.
            } else if row.key.hasPrefix(ClusterSettings.seedPrefix) {
                if seeding { _ = await local.apply(String(row.key.dropFirst(ClusterSettings.seedPrefix.count)), row.value) }
            } else if let stored = await local.apply(row.key, row.value) {
                m.values[row.key] = stored
                m.steps[row.key] = nil
            }
            if ClusterKernel.isSignedSetting(row.key) { m.applied[row.key] = row.revision }
        }
        m.seeded = true
        m.settingsRevision = revision
    }

    /// False when the bundle couldn't be fetched now.
    private func applyBundle(_ key: String, _ hash: String, _ m: inout Membership, _ local: Local, _ mark: Int) async -> Bool {
        guard let reply = try? await request(m.address, "GET", "/cluster/v1/blob/\(hash)", signedAs: m.deviceId), reply.status == 200,
              let body = reply.json["body"] as? String, stays(m, mark) else { return false }
        guard ClusterCrypto.hashHex(body) == hash else {
            m.steps[key] = ["The shared \(ClusterBundles.labels[key] ?? key) didn't match its signature"]
            return true
        }
        do {
            m.steps[key] = try local.bundles.apply(key, body: body, managed: &m.managed)
            m.bundles[key] = hash
            try PrivateFile.write(Data(body.utf8), to: bundleFile(key))
            if key == ClusterServices.key { probeSoon() } // Which of them could run here.
        } catch {
            m.steps[key] = [error.localizedDescription]
            Log.write("cluster: couldn't apply \(key): \(error.localizedDescription)")
        }
        return true
    }

    /// The services an owner registered, as last verified here, with this device's own paths.
    func serviceRegistry() -> [String: ServiceDefinition] {
        guard let hash = membership?.bundles[ClusterServices.key], let data = try? Data(contentsOf: bundleFile(ClusterServices.key)) else { return [:] }
        let body = String(decoding: data, as: UTF8.self)
        guard ClusterCrypto.hashHex(body) == hash else { return [:] }
        return (ClusterServices.parse(body) ?? [:]).mapValues { $0.localized() }
    }

    private func bundleFile(_ key: String) -> URL { host.folder.appendingPathComponent("bundle-\(key).json") }

    /// A tool installed since then makes its server usable: checked with each probe.
    private func retryBundles(_ m: inout Membership, _ local: Local, _ mark: Int) async {
        guard stays(m, mark), m.steps[ClusterBundles.mcpKey]?.isEmpty == false, let hash = m.bundles[ClusterBundles.mcpKey],
              let data = try? Data(contentsOf: bundleFile(ClusterBundles.mcpKey)) else { return }
        let body = String(decoding: data, as: UTF8.self)
        guard ClusterCrypto.hashHex(body) == hash,
              let steps = try? local.bundles.apply(ClusterBundles.mcpKey, body: body, managed: &m.managed), steps != m.steps[ClusterBundles.mcpKey] else { return }
        m.steps[ClusterBundles.mcpKey] = steps
        _ = keep(m, mark, write: true)
    }
}
#endif
