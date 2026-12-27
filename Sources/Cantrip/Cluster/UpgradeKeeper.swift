import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The coordinator's side of a cluster upgrade (design section 14.2): takes the approved build, hands it to
/// the devices, and moves the rollout on with what they report. `ClusterUpgrade` decides; the kernel keeps
/// it, so a coordinator that restarts into the new build goes on where it was. Its timer runs only while a
/// rollout is open.
@MainActor
final class UpgradeKeeper {
    static let shared = UpgradeKeeper()

    private var host: ClusterHost { ClusterSettings.host }
    var agent: UpgradeAgent = .shared
    var timing = UpgradeTiming()
    /// Restarting this device cuts every client off, so it waits for its members to have reported first.
    private var started = ServiceRunner.clock()
    private var timer: DispatchSourceTimer?
    private var packing = false
    private var offer: (at: UInt64, of: [String?], build: UpgradeBuild?)?
    private var probed: [String: UInt64] = [:]

    // Read and written by the member routes on their own threads.
    nonisolated private let lock = NSLock()
    nonisolated(unsafe) private var said: [String: Said] = [:]
    private struct Said { var rollout = "", attempt = 0, phase = "", detail = "", holds: [String] = [], at: UInt64 = 0 }

    // MARK: Start

    func refresh() {
        guard ClusterSettings.membership == nil, host.hasCluster, let u = host.withKernel({ $0.upgrade() }) ?? nil else { return stop() }
        guard u.isOpen || packing || agent.hasTrial || unsettled(u) else { return close(u) }
        guard timer == nil else { return }
        started = ServiceRunner.clock()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(200))
        t.setEventHandler { MainActor.assumeIsolated { UpgradeKeeper.shared.tick() } }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    /// A device still has the build before beside its new one.
    private func unsettled(_ u: ClusterUpgrade) -> Bool { u.devices.contains { $0.value.step.isActive } }

    // MARK: What the owner asks for

    /// The newest build here that another device doesn't have: the one staged beside this app, or this app.
    func available() -> UpgradeBuild? {
        let app = agent.app
        guard app.pathExtension == "app" else { return nil }
        // Hashing the app is the slow part; a build staged meanwhile is noticed at once.
        let of = [app, PendingUpdate.pendingURL(for: app)].map(PendingUpdate.buildIdentity)
        if let offer, offer.of == of, ServiceRunner.clock() - offer.at < 20_000 { return offer.build }
        let staged = PendingUpdate.stagedBuild(for: app) == nil ? app : PendingUpdate.pendingURL(for: app)
        let build = VerificationStamp.stagedBuildProblem(app: app) == nil || staged == app ? UpgradePackage.build(staged) : UpgradePackage.build(app)
        let wanted = host.withKernel { k in k.devices().contains { d in
            let p = Self.probe(d)
            // One that just joined hasn't said anything yet; one that names no build is older than this.
            guard ClusterBundles.object(d.probeJSON)?.isEmpty == false else { return false }
            return p.platform == "macos" && p.build != build?.id && (p.date.isEmpty || p.date < build?.date ?? "")
        } } ?? false
        offer = (ServiceRunner.clock(), of, wanted ? build : nil)
        return offer?.build
    }

    static func value(_ b: UpgradeBuild) -> String { ClusterBundles.text(["id": b.id, "date": b.date, "digest": b.digest, "platform": b.platform]) }

    /// What an owner's tap signs; nil with nothing to offer.
    func item() -> ClusterShareItem? {
        guard ClusterSettings.isCoordinatorSharing(), let build = available() else { return nil }
        return host.withKernel { k in ClusterShareItem(key: ClusterUpgrade.key, label: "Upgrade to \(ClusterDevicesPage.versionTitle(build.id))", value: Self.value(build), revision: k.settingsRevision + 1) }
    }

    /// What the Devices page shows.
    func view() -> DevicesView.Upgrade {
        let item = item()
        return .init(offer: item, build: item == nil ? nil : available()?.id, rollout: host.withKernel { $0.upgrade() } ?? nil)
    }

    /// Keeps an owner's approval and begins. Refused while another rollout is open, before anything is written.
    nonisolated static func start(_ k: ClusterKernel, _ item: ClusterShareItem, signer: String, signature: String, only: String? = nil, now: Int64) throws -> ClusterUpgrade {
        try ready(k, only)
        _ = try k.setClusterSetting(item.key, value: item.value, baseRevision: item.revision - 1, signerId: signer, signature: signature)
        return try begin(k, only: only, now: now)
    }

    nonisolated private static func ready(_ k: ClusterKernel, _ only: String?) throws {
        if let only { guard k.device(only) != nil else { throw ClusterError(code: "unknown-device", message: "No such device.", status: 404) } }
        if let u = k.upgrade(), u.isOpen || u.active != nil { throw ClusterError(code: "busy", message: "An upgrade to \(ClusterDevicesPage.versionTitle(u.build.id)) is still open. Stop it first.", status: 409) }
    }

    /// The approval is in the kernel; from here on the rollout runs by itself.
    nonisolated static func begin(_ k: ClusterKernel, only: String? = nil, now: Int64) throws -> ClusterUpgrade {
        guard let build = k.approvedBuild() else { throw ClusterError(code: "unapproved", message: "An owner has to approve this build first.", status: 403) }
        try ready(k, only)
        let u = ClusterUpgrade(id: UUID().uuidString.lowercased(), build: build, only: only, now: now)
        try k.replaceUpgrade(u)
        Log.write("upgrade: \(build.id) approved\(only.map { " for \($0)" } ?? "")")
        return u
    }

    nonisolated static func change(_ k: ClusterKernel, _ what: String, now: Int64) throws -> String {
        try k.changeUpgrade { u in
            guard u.isOpen else { throw ClusterError(code: "no-upgrade", message: "No upgrade is open.", status: 409) }
            switch what {
            case "pause": u.pause(); return "Paused. A device that is restarting finishes."
            case "resume": u.resume(now: now); return "Going on."
            default: u.abort(); return "Stopped. Devices that already have the new build keep it."
            }
        }
    }

    // MARK: What members say

    /// With each heartbeat, on the route's own thread. The answer is the device's order; nil without an upgrade.
    nonisolated func heard(_ device: String, _ json: [String: Any]?, _ k: ClusterKernel) -> [String: Any]? {
        let phase = json?["phase"] as? String ?? "", rollout = json?["rollout"] as? String ?? "", attempt = json?["attempt"] as? Int
        guard let (u, order) = k.upgradeOrder(for: device, rollout: rollout, phase: phase) else { return nil }
        lock.withLock {
            said[device] = Said(rollout: rollout, attempt: attempt ?? 0, phase: phase,
                                detail: String((json?["detail"] as? String ?? "").prefix(300)), holds: (json?["holds"] as? [String] ?? []).prefix(5).map { String($0.prefix(200)) }, at: ServiceRunner.clock())
        }
        // A rollout that is over speaks about the try the device is at.
        return UpgradeAgent.Order(rollout: u.id, attempt: u.isOpen ? u.devices[device]?.attempt ?? 1 : attempt ?? 1, what: order).json
    }

    nonisolated static func probe(_ d: DeviceRecord) -> (build: String, date: String, platform: String) {
        let p = ClusterBundles.object(d.probeJSON) ?? [:]
        let os = (p["os"] as? String ?? "").lowercased()
        return (p["build"] as? String ?? "", p["buildDate"] as? String ?? "", d.tier == .witness ? "witness" : d.tier == .linuxMember ? "linux" : os.hasPrefix("win") ? "windows" : "macos")
    }

    // MARK: The loop

    func facts(_ k: ClusterKernel, _ u: ClusterUpgrade, now: Int64) -> [UpgradeFact] {
        let me = k.coordinatorId ?? "", voters = k.voters(), clock = ServiceRunner.clock()
        let exclusive = TabMoves.shared.exclusive(k, running: ServiceKeeper.shared.benchmark), services = k.services()
        let known = lock.withLock { said }
        let others = k.devices().filter { $0.id != me && $0.tier == .member }
        let heard = others.isEmpty || known.contains { $0.key != me && $0.value.at > started }
        return k.devices().map { d in
            let p = Self.probe(d), own = d.id == me
            var s = known[d.id] ?? Said()
            if own, let r = agent.report() {
                s = Said(rollout: r["rollout"] as? String ?? "", attempt: r["attempt"] as? Int ?? 0, phase: r["phase"] as? String ?? "", detail: r["detail"] as? String ?? "", holds: agent.holds(), at: clock)
            }
            let current = s.rollout == u.id && s.attempt == u.devices[d.id]?.attempt ?? 1
            let build = own ? agent.build : p.build
            var holds = k.holdsFor(d.id, now: now).map(\.reason) + s.holds
            if exclusive.contains(d.id) { holds.append("Running a benchmark or another exclusive job") }
            // A service no other device can take keeps running here until the restart.
            let stuck = services.filter { $0.deviceId == d.id && $0.state != .off }.allSatisfy { $0.state == .running && $0.detail.hasPrefix("No eligible host") }
            // The probe is the new process's own: only it says this build.
            return UpgradeFact(id: d.id, name: d.name, platform: p.platform, coordinator: own, voter: voters.contains(d.id),
                               // A voter counts as there only while its store does: a witness says nothing else.
                               online: own || (k.isReplicated && voters.contains(d.id) ? host.voting.isReady(d.id) && (d.tier == .witness || clock - min(clock, s.at) < 10_000) : clock - min(clock, s.at) < 10_000),
                               build: build, date: own ? PendingUpdate.buildDate(of: agent.app) ?? "" : p.date, state: d.state.rawValue, holds: Array(Set(holds)).sorted(),
                               idle: own || (k.runningJobs(d.id).isEmpty && stuck), capabilities: d.capabilities, checked: p.build == build && !build.isEmpty && (!own || heard),
                               phase: current ? s.phase : "", detail: current ? s.detail : "")
        }
    }

    func tick() {
        let now = ClusterSettings.now()
        agent.start()
        var changed = false
        let result = host.withKernel { k -> ClusterUpgrade? in
            guard let before = k.upgrade() else { return nil }
            guard prepared(before.build) else { return before }
            let all = facts(k, before, now: now)
            return try? k.changeUpgrade { u in
                for a in u.advance(all, now: now, timing: timing) {
                    Log.write("upgrade: \(a.device) \(a.kind.rawValue) \(a.state)")
                    do { try k.apply(a, now: now) } catch { Log.write("upgrade: \((error as? ClusterError)?.message ?? error.localizedDescription)") }
                }
                changed = u != before
                if changed { self.log(before, u) }
                return u
            }
        } ?? nil
        guard let u = result else { return stop() }
        // A device under test checks itself again until nothing is missing.
        if let id = u.active, let step = u.devices[id]?.step, step == .checking || step == .soaking, ServiceRunner.clock() - (probed[id] ?? 0) > 10_000 {
            probed[id] = ServiceRunner.clock()
            if id == me() { Task { await ClusterSettings.probeSelf() } } else { _ = host.withKernel { try? $0.requestProbe(id) } }
        }
        let id = me(), mine = UpgradeAgent.Order(rollout: u.id, attempt: u.devices[id]?.attempt ?? 1, what: u.order(for: id))
        agent.follow(mine, u.build) { _, _ in throw ClusterError(code: "refused", message: "The build is no longer on this device", status: 409) }
        if changed { host.onChange?() }
        if !u.isOpen, !agent.hasTrial, !unsettled(u) { close(u) }
    }

    /// The rollout is over and every device is where it stays.
    private func close(_ u: ClusterUpgrade) {
        putBack(u)
        UpgradePackage.prune(keep: nil)
        stop()
    }

    /// This device still has the build before (stopped, or another device was the only one asked for): the update
    /// that was staged here is staged again. Not one that failed somewhere, nor one this device has moved past
    /// meanwhile: it would be offered as an update to a lower version.
    private func putBack(_ u: ClusterUpgrade) {
        let kept = UpgradePackage.app(u.build.digest), pending = PendingUpdate.pendingURL(for: agent.app)
        guard agent.build != u.build.id, !u.devices.values.contains(where: { $0.step == .failed || ($0.attempt > 1 && $0.step != .done) }),
              FileManager.default.fileExists(atPath: kept.path), !FileManager.default.fileExists(atPath: pending.path) else { return }
        if let problem = PendingUpdate.notNewerProblem(pending: kept, installed: agent.app) { return Log.write("upgrade: \(u.build.id) isn't staged here again: \(problem)") }
        do {
            try FileManager.default.moveItem(at: kept, to: pending)
            Log.write("upgrade: \(u.build.id) is staged here again")
        } catch { Log.write("upgrade: couldn't put the staged build back: \(error.localizedDescription)") }
    }

    private func me() -> String { host.withKernel { $0.coordinatorId ?? "" } ?? "" }

    private func log(_ a: ClusterUpgrade, _ b: ClusterUpgrade) {
        for (id, d) in b.devices.sorted(by: { $0.key < $1.key }) where a.devices[id]?.step != d.step { Log.write("upgrade: \(id) is \(d.step.rawValue)\(d.detail.isEmpty ? "" : " (\(d.detail))")") }
        if a.state != b.state { Log.write("upgrade: \(b.state.rawValue)\(b.reason.isEmpty ? "" : " (\(b.reason))")") }
    }

    /// The build is out of the way of an early install here, and packed. Called with the kernel held.
    private func prepared(_ b: UpgradeBuild) -> Bool {
        let fm = FileManager.default, kept = UpgradePackage.app(b.digest)
        if fm.fileExists(atPath: UpgradePackage.archive(b.digest).path) { return true }
        guard !packing else { return false }
        packing = true
        let app = agent.app, pending = PendingUpdate.pendingURL(for: app)
        Task { @MainActor in
            defer { packing = false }
            do {
                try await Task.detached(priority: .utility) {
                    if !fm.fileExists(atPath: kept.path) {
                        guard let from = [pending, app].first(where: { UpgradePackage.digest($0) == b.digest }) else { throw ClusterError(code: "gone", message: "The approved build is no longer here", status: 409) }
                        UpgradePackage.prune(keep: nil)
                        try fm.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        // Moved, not copied: this device is upgraded last, not at its next idle moment.
                        if from == pending { try fm.moveItem(at: from, to: kept) } else { try fm.copyItem(at: from, to: kept) }
                    }
                    try UpgradePackage.pack(kept, b.digest)
                }.value
            } catch {
                let why = (error as? ClusterError)?.message ?? error.localizedDescription
                Log.write("upgrade: \(why)")
                _ = host.withKernel { k in try? k.changeUpgrade { u in if u.state == .running { (u.state, u.reason) = (.paused, why) } } }
                host.onChange?()
                stop() // Until the owner resumes.
            }
        }
        return false
    }
}
#endif
