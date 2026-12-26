import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// This device as a voter (design sections 6.3 and 6.4): it keeps its store running, holds the coordinator's lease or
/// waits for its turn, and on the coordinator changes who votes, one step at a time. The rules are in CantripCluster
/// (`CoordinatorSeat`, `VoterChange`); here are the files, the clock and the order. Its one timer runs only while an
/// owner wants voters or this device is one.
final class ClusterVoting: @unchecked Sendable {
    weak var host: ClusterHost!
    private var member: ClusterMember!
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "cluster-voting", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var changed: (@Sendable () -> Void)?
    private var made: VoterStore?
    /// Cantrip quits: a step under way, or a change that is still told, must not start the store again.
    private var halted = false

    // Shared with the routes and the heartbeat, under `lock`.
    private var seatNow: CoordinatorSeat?
    private var reports: [String: (said: VoterReport, at: UInt64)] = [:]
    private var own = VoterReport(node: nil)
    private var offered = false

    // On the queue only.
    private var replica: ClusterKernel?
    private var waitingSince: UInt64?, shortened: UInt64 = 0, handed: UInt64 = 0, wrote: (text: String, at: UInt64) = ("", 0), problem = ""

    /// How long the first voters may take to get their stores ready before everything goes back.
    static let conversionMs: UInt64 = 120_000
    private static let freshMs: UInt64 = 15_000
    /// How often a voter asks whether it leads the store.
    private static let handOverMs: UInt64 = 5_000

    var store: VoterStore {
        lock.withLock {
            if made == nil { made = VoterStore(folder: host.folder.appendingPathComponent("voter")) }
            return made!
        }
    }
    private var folderExists: Bool { FileManager.default.fileExists(atPath: host.folder.appendingPathComponent("voter").path) }
    private func clock() -> UInt64 { ServiceRunner.clock() }

    /// This device is one of the voters.
    var votes: Bool { folderExists && store.plan != nil }

    /// Holds the lease, so its records may change. In another process than the app the store itself decides.
    var leads: Bool {
        let (running, seat) = lock.withLock { (timer != nil, seatNow) }
        return !running || seat?.leads == true
    }

    private var seat: CoordinatorSeat? {
        get { lock.withLock { seatNow } }
        set { lock.withLock { seatNow = newValue } }
    }

    private func seat(_ me: String) -> CoordinatorSeat {
        if let seat { return seat }
        let new = CoordinatorSeat(store.store, me: me, clock: { Double(ServiceRunner.clock()) / 1_000 })
        seat = new
        return new
    }

    /// Called while the host opens its kernel, which holds the host's lock.
    func attach(_ k: ClusterKernel, sign: @escaping (String) throws -> String) {
        guard let me = k.coordinatorId else { return }
        k.attach(store.store, me: me, leads: { [weak self] in self?.leads ?? false }, sign: sign)
    }

    // MARK: Start and stop

    private var needed: Bool {
        if folderExists { return true }
        return host.hasCluster && host.withKernel({ $0.isReplicated || $0.voterPlan != nil || $0.wantedVoters.count > 1 }) == true
    }

    /// After anything changed about the cluster. `changed` runs when this device became or stopped being the coordinator.
    func refresh(_ member: ClusterMember, changed: @escaping @Sendable () -> Void) {
        lock.withLock { (self.member, self.changed) = (member, changed) }
        guard needed else { return }
        lock.withLock {
            guard !halted, timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    private func rest() {
        lock.withLock {
            timer?.cancel()
            (timer, seatNow, reports, own, offered) = (nil, nil, [:], VoterReport(node: nil), false)
        }
        (replica, waitingSince) = (nil, nil)
    }

    /// Cantrip quits: the vote pauses with it. The files stay.
    func halt() {
        lock.withLock {
            halted = true
            timer?.cancel()
            timer = nil
        }
        if folderExists { store.halt() }
    }

    /// Undoes `halt`, for a test whose device comes back in the same process. `refresh` starts the vote again.
    func resume() {
        lock.withLock { halted = false }
        store.resume()
    }

    /// This device votes no more, or left its cluster.
    func erase() {
        guard folderExists else { return }
        queue.async { [self] in
            rest()
            store.erase()
        }
    }

    // MARK: The step

    private func tick() {
        guard lock.withLock({ timer != nil }) else { return }
        if let m = member.membership { follow(m) } else if host.hasCluster { coordinate() } else { rest() }
    }

    private func sign(_ text: String) throws -> String { try host.sign(text) }

    /// Starts the store with the list this device has, and notes what it says.
    private func run(_ me: String) {
        if let plan = store.plan {
            do { try store.run(plan, me: me) } catch { note("The store on this device can't start: \((error as? ClusterError)?.message ?? error.localizedDescription)") }
        }
        let state = store.state, said = VoterReport(node: (try? store.node(me)) ?? nil, generation: state.generation, ready: state.ready)
        lock.withLock { own = said }
    }

    private func fresh() -> [String: VoterReport] {
        let now = clock()
        return lock.withLock { reports.filter { now - min(now, $0.value.at) < Self.freshMs }.mapValues(\.said) }
    }

    private func coordinate() {
        guard let (me, epoch, plan, wanted, gone, replicated) = host.withKernel({ ($0.coordinatorId ?? "", $0.coordinatorEpoch, $0.voterPlan, $0.wantedVoters, $0.goneVoters, $0.isReplicated) }) else { return }
        replica = nil // From when this device followed another one.
        if plan == nil, wanted.count <= 1, !replicated {
            rest()
            return store.erase()
        }
        if replicated {
            switch seat(me).hold(epoch: epoch) {
            case .closed:
                return attempt("The voters couldn't be stopped") {
                    try host.withKernel { try $0.unreplicate(me: me, closed: true); try $0.dropVoters() }
                    seat = nil
                }
            // Nothing changes here from now on; `SuccessionWatch` finds the new one and steps down.
            case .deposed: Log.write("cluster-voter: another device coordinates now")
            case .took, .none: break
            }
        }
        if let plan, store.plan?.generation != plan.generation || store.plan?.password != plan.password, VoterChange.mayTake(me, plan: plan, last: me, reports: fresh()) {
            attempt("The voters' list couldn't be saved") { try store.keep(plan) }
        }
        run(me)
        lock.withLock { reports[me] = (own, clock()) }
        defer { writeStatus(plan, replicated) }
        guard !replicated || leads else { return }
        if replicated { attempt("The last change couldn't be checked") { try host.withKernel { try $0.settleStore() } } }
        change(me, plan, wanted, gone, replicated)
        if replicated, clock() - shortened > 60_000 {
            shortened = clock()
            attempt("The log couldn't be shortened") {
                try host.withKernel { try $0.shortenStore(me: me, sign: sign) }
            }
        }
    }

    private func change(_ me: String, _ plan: VoterPlan?, _ wanted: [String], _ gone: Set<String>, _ replicated: Bool) {
        let next = VoterChange.next(wanted: wanted, plan: plan, replicated: replicated, reports: fresh(), gone: gone)
        guard case .waiting(let late) = next else {
            waitingSince = nil
            return attempt("The voters couldn't be changed") {
                switch next {
                case .none, .waiting: problem = ""
                case .plan(let nodes):
                    do { try host.withKernel { try $0.planVoters(nodes, signerId: me, sign: sign) } } catch {
                        // The first list: trying it again every second would never end.
                        if plan == nil { try host.withKernel { try $0.dropVoters() } }
                        throw error
                    }
                    Log.write("cluster-voter: a new list of \(nodes.count) voters: \(nodes.map(\.id).joined(separator: ", "))")
                case .replicate:
                    try host.withKernel { k in
                        try k.replicate(store.store, me: me, sign: sign)
                        attach(k, sign: sign)
                    }
                    _ = seat(me).hold(epoch: host.withKernel { $0.coordinatorEpoch } ?? 1)
                    Log.write("cluster-voter: the cluster's records count with a majority of \(plan?.nodes.count ?? 0) voters from now on")
                    changed?()
                case .remove(let id):
                    try store.forget(id)
                    try host.withKernel { try $0.planVoters((plan?.nodes ?? []).filter { $0.id != id }, signerId: me, sign: sign) }
                case .stop:
                    try host.withKernel { k in
                        try k.unreplicate(me: me)
                        try k.dropVoters(wanted: wanted.count > 1)
                    }
                    seat = nil
                    store.erase()
                    Log.write("cluster-voter: this device alone keeps the cluster's records again")
                    changed?()
                }
            }
        }
        let since = waitingSince ?? clock()
        waitingSince = since
        problem = "Waiting for the store on \(late.joined(separator: ", "))"
        // Nothing depends on the new voters yet, so a device that doesn't manage it can't hold the cluster up.
        guard !replicated, clock() - since > Self.conversionMs else { return }
        waitingSince = nil
        attempt("The voters couldn't be stopped") {
            try host.withKernel { try $0.dropVoters() }
            store.erase()
            note("The voters weren't ready within two minutes (\(late.joined(separator: ", "))), so nothing was changed.")
        }
    }

    private func attempt(_ what: String, _ body: () throws -> Void) {
        do { try body() } catch { note("\(what): \((error as? ClusterError)?.message ?? "\(error)")") }
    }

    private func note(_ text: String) {
        if problem != text { Log.write("cluster-voter: \(text)") }
        problem = text
    }

    // MARK: Another device coordinates

    private func follow(_ m: ClusterMember.Membership) {
        guard votes else {
            // Offered, and no list yet.
            if !lock.withLock({ offered }) { rest() }
            return
        }
        try? FileManager.default.removeItem(at: statusFile) // From when this device coordinated.
        wrote = ("", 0)
        run(m.deviceId)
        do {
            let copy = try replica ?? ClusterKernel(path: store.folder.appendingPathComponent("replica.sqlite").path)
            replica = copy
            let seat = seat(m.deviceId), trust = ClusterMember.trust(m)
            if copy.copied == nil, !lock.withLock({ own.ready }) { return }
            let event = seat.watch(copy, trust: trust, place: copy.succession(of: m.deviceId))
            if let problem = seat.problem { note("This device can't follow the cluster's store: \(problem)") }
            guard case .took(let epoch) = event else {
                // Not to one that is gone: the voters would wait for it, when they are to agree on the next.
                guard lock.withLock({ own.ready }), seat.isRenewed, clock() - handed > Self.handOverMs else { return }
                handed = clock()
                return attempt("The store couldn't be handed to the coordinator") {
                    if try store.handOver(to: m.coordinatorId) { Log.write("cluster-voter: \(m.coordinatorId) leads the store from now on") }
                }
            }
            do { try takeOver(copy, epoch: epoch, m, seat) } catch {
                seat.failed()
                Log.write("cluster-voter: this device got the lease for epoch \(epoch) but couldn't take over: \((error as? ClusterError)?.message ?? "\(error)")")
            }
        } catch { note("The copy of the cluster's records can't be opened: \(error)") }
    }

    /// The lease is this device's. Like a promotion, everything happens in a second file that takes its place last.
    private func takeOver(_ copy: ClusterKernel, epoch: Int, _ m: ClusterMember.Membership, _ seat: CoordinatorSeat) throws {
        let next = host.folder.appendingPathComponent("kernel.next.sqlite"), key = try host.deviceKey()
        func clear() { for f in [next.path, next.path + "-wal", next.path + "-shm"] { try? FileManager.default.removeItem(atPath: f) } }
        clear()
        defer { clear() }
        try copy.write(to: next.path)
        let k = try ClusterKernel(path: next.path)
        try k.takeOver(store.store, epoch: epoch, me: (m.deviceId, key.publicKey), revoked: Set(m.revoked ?? []), leads: { seat.leads }, sign: { ClusterCrypto.sign($0, secretKey: key.secretKey) })
        try k.close()
        try member.copy.finish(next, me: m.deviceId)
        seat.succeeded()
        (replica, shortened) = (nil, 0)
        lock.withLock { reports = [:] }
        for f in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(at: store.folder.appendingPathComponent("replica.sqlite" + f)) }
        Log.write("cluster-voter: \(m.deviceId) coordinates now, epoch \(epoch), after \(m.coordinatorId)")
        member.reload()
        changed?()
    }

    // MARK: What a member and its coordinator say about the store

    /// Goes with a member's heartbeat; nil while nobody asked.
    func report(_ me: String) -> [String: Any]? {
        guard lock.withLock({ offered }) || folderExists else { return nil }
        var said = lock.withLock { own }
        if said.node == nil { said.node = (try? store.node(me)) ?? nil }
        return Self.json(said)
    }

    /// What the coordinator answered. Only a list it signed starts anything.
    func told(_ json: [String: Any], _ m: ClusterMember.Membership) {
        if json["off"] as? Bool == true { return erase() }
        if json["offer"] as? Bool == true { lock.withLock { offered = true } }
        guard let p = Self.object(VoterPlan.self, json["plan"]) else { return }
        guard let mine = (try? store.node(m.deviceId)) ?? nil else { return }
        if let refusal = p.refusal(clusterId: m.clusterId, leader: (m.coordinatorId, m.coordinatorKey), mine: mine, current: store.plan) {
            return Log.write("cluster-voter: refused a list of voters from \(m.coordinatorId): \(refusal)")
        }
        do { try store.keep(p) } catch { return Log.write("cluster-voter: the voters' list couldn't be saved: \(error)") }
        if let changed = lock.withLock({ changed }) { refresh(member, changed: changed) }
    }

    /// On the coordinator, with its kernel held: what a voter says, and what it should do next.
    func heard(_ id: String, _ json: Any?, _ k: ClusterKernel) -> [String: Any]? {
        var said = Self.object(VoterReport.self, json)
        // Each speaks for itself only: another one's name would end up on the list twice.
        if let node = said?.node, node.id != id { said?.node = nil }
        let plan = k.voterPlan
        if let said { lock.withLock { reports[id] = (said, clock()) } }
        if let plan, plan.nodes.contains(where: { $0.id == id }) {
            guard let said, said.generation != plan.generation, VoterChange.mayTake(id, plan: plan, last: k.coordinatorId ?? "", reports: fresh()) else { return nil }
            return Self.json(plan).map { ["plan": $0] }
        }
        // A witness always says what it would vote with, so it holds nothing to give up before its first list.
        if let said, said.generation > 0 || said.node != nil && !k.wantedVoters.contains(id) && k.device(id)?.tier != .witness {
            // It makes a new key next time: a list with the certificate it has just named would shut it out.
            _ = lock.withLock { reports.removeValue(forKey: id) }
            return ["off": true]
        }
        return said?.node == nil && k.wantedVoters.contains(id) ? ["offer": true] : nil
    }

    private static func json(_ v: some Encodable) -> [String: Any]? { (try? JSONEncoder().encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] }
    private static func object<T: Decodable>(_: T.Type, _ json: Any?) -> T? {
        guard let json = json as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: For people

    /// Whether a voter's store takes part right now, as it said itself.
    func isReady(_ id: String) -> Bool { fresh()[id]?.ready == true }

    /// How the voters are, for the app and for `cantrip cluster`, which runs in a process of its own.
    struct Status: Codable, Equatable {
        var voters: [String], ready: [String], replicated: Bool, leads: Bool, problem: String
        /// Everything is there: losing one more voter does no harm.
        var isWhole: Bool { replicated && leads && ready.count == voters.count }
        var line: String {
            guard replicated else { return problem.isEmpty ? "getting ready" : problem }
            let count = "\(ready.count) of \(voters.count) voters"
            if !leads { return "\(count) · nothing can change until a majority is back" }
            return isWhole ? count : "degraded, \(count) · missing \(voters.filter { !ready.contains($0) }.joined(separator: ", "))"
        }
    }

    private var statusFile: URL { store.folder.appendingPathComponent("status.json") }

    private func writeStatus(_ plan: VoterPlan?, _ replicated: Bool) {
        guard folderExists else { return }
        let ids = plan?.nodes.map(\.id) ?? [], now = fresh()
        let s = Status(voters: ids, ready: ids.filter { now[$0]?.ready == true }, replicated: replicated, leads: !replicated || leads, problem: problem), text = "\(s)"
        guard text != wrote.text || clock() - wrote.at > 10_000 else { return }
        if text != wrote.text { host.onChange?() }
        wrote = (text, clock())
        try? PrivateFile.write(s, to: statusFile)
    }

    /// Nil when this device isn't the coordinator of voters, or its Cantrip doesn't run.
    var status: Status? {
        guard folderExists, let at = (try? FileManager.default.attributesOfItem(atPath: statusFile.path))?[.modificationDate] as? Date, Date().timeIntervalSince(at) < 30 else { return nil }
        return (try? PrivateFile.read(Status.self, from: statusFile)) ?? nil
    }
}
#endif
