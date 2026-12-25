import Foundation

// Rolling upgrades (design section 14 and 16, phase 5): which device is next, when it may restart, and
// what stops the rollout. Pure: the host says what it sees, this says what to do. Mirrors upgrade.ts;
// both are checked against Tests/Fixtures/cluster/upgrade.json.

/// The build an owner approved. `digest` covers the whole signed app, so a device can check what it got.
public struct UpgradeBuild: Codable, Equatable, Sendable {
    public var id: String
    public var date: String
    public var digest: String
    public var platform: String
    public init(id: String, date: String, digest: String, platform: String) {
        (self.id, self.date, self.digest, self.platform) = (id, date, digest, platform)
    }
}

public struct UpgradeDevice: Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable {
        case waiting, held, offline
        /// Not updated this way: a container, or a system the build isn't for.
        case separate
        case fetching, draining, installing, checking, soaking, reverting
        case done, failed
        /// Exactly one device is in one of these.
        public var isActive: Bool { [.fetching, .draining, .installing, .checking, .soaking, .reverting].contains(self) }
    }
    public var step: Step
    public var detail: String
    public var since: Int64
    /// The build it had, which it goes back to.
    public var from: String
    /// Its state before, put back afterwards: an owner's cordon stays.
    public var prior: String
    public var attempt: Int
    /// What it could do before; losing any of it is a failed check.
    public var had: [String]
    /// Since when it is away, or misses something, during its trial period; 0 while all is well.
    public var away: Int64
    public init(step: Step = .waiting, detail: String = "", since: Int64, from: String = "", prior: String = "", attempt: Int = 1, had: [String] = []) {
        (self.step, self.detail, self.since, self.from, self.prior, self.attempt, self.had, away) = (step, detail, since, from, prior, attempt, had, 0)
    }
}

/// What the coordinator knows about a device now.
public struct UpgradeFact: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var platform: String
    public var coordinator: Bool
    public var voter: Bool
    public var online: Bool
    public var build: String
    /// When that build was made.
    public var date: String
    /// The kernel's state.
    public var state: String
    /// Deploy holds, benchmarks and exclusive leases that keep it as it is.
    public var holds: [String]
    /// Nothing the cluster gave it still runs there.
    public var idle: Bool
    public var capabilities: [String]
    /// It ran its own check since it came back.
    public var checked: Bool
    /// What it says about the order it has, for this rollout and attempt: "", fetched, waiting, restarting, reverted or failed.
    public var phase: String
    public var detail: String
    public init(id: String, name: String, platform: String, coordinator: Bool, voter: Bool, online: Bool, build: String, date: String, state: String, holds: [String],
                idle: Bool, capabilities: [String], checked: Bool, phase: String, detail: String) {
        (self.id, self.name, self.platform, self.coordinator, self.voter, self.online, self.build, self.date, self.state) = (id, name, platform, coordinator, voter, online, build, date, state)
        (self.holds, self.idle, self.capabilities, self.checked, self.phase, self.detail) = (holds, idle, capabilities, checked, phase, detail)
    }
}

public struct UpgradeTiming: Codable, Equatable, Sendable {
    public var canarySoakMs: Int64 = 600_000
    public var soakMs: Int64 = 60_000
    /// From the restart until it has to be back. Its own guard gives up sooner and returns it.
    public var returnMs: Int64 = 360_000
    public var checkMs: Int64 = 180_000
    public var fetchMs: Int64 = 1_800_000
    /// How long it may be away during the trial period.
    public var awayMs: Int64 = 30_000
    public init() {}
}

public struct UpgradeAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case drain, cordon, trial, restore }
    public var kind: Kind
    public var device: String
    /// For `restore`: the state to go back to.
    public var state: String
    public init(_ kind: Kind, _ device: String, state: String = "") { (self.kind, self.device, self.state) = (kind, device, state) }
}

public struct ClusterUpgrade: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case running, paused, done, aborted }
    public var id: String
    public var build: UpgradeBuild
    public var state: State
    public var reason: String
    public var startedAt: Int64
    /// The one device to upgrade, or nil for all.
    public var only: String?
    public var devices: [String: UpgradeDevice]

    /// The signed setting that carries an owner's approval of a build.
    public static let key = "upgrade.build"

    public init(id: String, build: UpgradeBuild, only: String? = nil, now: Int64) {
        (self.id, self.build, self.state, self.reason, self.startedAt, self.only, self.devices) = (id, build, .running, "", now, only, [:])
    }

    public var isOpen: Bool { state == .running || state == .paused }
    public var active: String? { devices.filter { $0.value.step.isActive }.keys.min { $0.utf8.lexicographicallyPrecedes($1.utf8) } }

    // MARK: Order and quorum

    /// Devices that don't vote, then voters, the coordinator last.
    public static func order(_ facts: [UpgradeFact]) -> [String] {
        func rank(_ f: UpgradeFact) -> Int { f.coordinator ? 2 : f.voter ? 1 : 0 }
        return facts.sorted { a, b in rank(a) != rank(b) ? rank(a) < rank(b) : a.id.utf8.lexicographicallyPrecedes(b.id.utf8) }.map(\.id)
    }

    /// Why restarting it now would leave fewer than a majority; nil when it may. A lone voter has no majority to keep.
    public static func quorumRefusal(_ id: String, _ facts: [UpgradeFact]) -> String? {
        let voters = facts.filter(\.voter)
        guard voters.count > 1, voters.contains(where: { $0.id == id }) else { return nil }
        let left = voters.filter { $0.online && $0.id != id }.count, need = voters.count / 2 + 1
        return left >= need ? nil : "Restarting it now would leave \(left) of \(voters.count) voters, and \(need) are needed"
    }

    // MARK: The owner

    public mutating func pause() { if state == .running { (state, reason) = (.paused, "Paused by you") } }

    public mutating func resume(now: Int64) {
        guard state == .paused else { return }
        (state, reason) = (.running, "")
        for (id, d) in devices where d.step == .failed { devices[id] = UpgradeDevice(since: now, attempt: d.attempt + 1) }
    }

    /// Devices already upgraded keep the new build; one that is restarting finishes.
    public mutating func abort() { if isOpen { (state, reason) = (.aborted, "Stopped by you") } }

    // MARK: One step

    /// What a device should be doing for its upgrade: fetch, install, commit or revert; "" for nothing.
    public func order(for id: String) -> String {
        switch devices[id]?.step {
        case .fetching: return isOpen ? "fetch" : ""
        case .draining: return isOpen ? "fetch" : ""
        case .installing, .checking, .soaking: return "install"
        // One that failed by coming back too late still runs the new build.
        case .reverting, .failed: return "revert"
        case .done: return "commit"
        default: return ""
        }
    }

    public mutating func advance(_ facts: [UpgradeFact], now: Int64, timing t: UpgradeTiming = .init()) -> [UpgradeAction] {
        var actions: [UpgradeAction] = []
        let known = Dictionary(facts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in devices.keys where known[id] == nil { devices[id] = nil } // Removed from the cluster.

        func set(_ id: String, _ step: UpgradeDevice.Step, _ detail: String = "") {
            guard var d = devices[id] else { return }
            if d.step != step { (d.since, d.away) = (now, 0) }
            (d.step, d.detail) = (step, detail)
            devices[id] = d
        }
        func back(_ id: String) { actions.append(.init(.restore, id, state: devices[id]?.prior ?? "ready")) }
        /// Before anything was installed: it takes work again and waits its turn.
        func leave(_ id: String, _ step: UpgradeDevice.Step, _ detail: String = "") {
            back(id)
            set(id, step, detail)
        }
        func pause(_ f: UpgradeFact, _ why: String) { if state == .running { (state, reason) = (.paused, "\(f.name): \(why)") } }
        func fail(_ f: UpgradeFact, _ why: String) {
            leave(f.id, .failed, why)
            pause(f, why)
        }

        // The one in the middle, whatever the rollout's own state.
        if let id = active, let f = known[id], let d = devices[id] {
            let took = now - d.since, held = f.holds.joined(separator: ", ")
            switch d.step {
            case .fetching, .draining:
                if !held.isEmpty { leave(id, .held, held) }
                else if state != .running { leave(id, .waiting) }
                else if !f.online { leave(id, .offline) }
                else if f.phase == "failed" { fail(f, f.detail) }
                else if d.step == .fetching {
                    if f.phase == "fetched" {
                        set(id, .draining)
                        actions.append(.init(f.coordinator ? .cordon : .drain, id))
                    } else if took > t.fetchMs { fail(f, "It couldn't fetch the build in time") }
                } else if let why = Self.quorumRefusal(id, facts) { set(id, .draining, why) }
                else if f.idle { set(id, .installing) }
            case .installing:
                if f.online, f.build == build.id { set(id, .checking) }
                else if f.phase == "reverted" || f.phase == "failed" { fail(f, f.detail) }
                else if f.online, f.phase != "restarting" {
                    // It waits for its own turns, so nothing here has a time limit yet.
                    if !held.isEmpty { leave(id, .held, held) }
                    else if state != .running { leave(id, .waiting) }
                    else if let why = Self.quorumRefusal(id, facts) { set(id, .draining, why) }
                    else {
                        set(id, .installing, f.detail)
                        devices[id]!.since = now
                    }
                } else if took > t.returnMs { fail(f, "It didn't come back after the restart") }
            case .checking, .soaking:
                if f.phase == "reverted" || f.phase == "failed" { fail(f, f.detail); break }
                var wrong: String?
                if f.online {
                    // A sign-in can blink after a restart, so what is missing has `checkMs` to come back.
                    let lost = f.checked ? d.had.filter { !f.capabilities.contains($0) } : []
                    let ready = f.checked && lost.isEmpty
                    if f.build != build.id { wrong = "It runs \(f.build) again" }
                    else if d.step == .checking {
                        if ready {
                            set(id, .soaking)
                            actions.append(.init(.trial, id))
                        } else if took > t.checkMs { wrong = lost.isEmpty ? "It didn't finish its own check" : "It lost \(lost.joined(separator: ", "))" }
                    } else if ready {
                        devices[id]!.away = 0
                        if took >= (devices.contains { $0.value.step == .done } ? t.soakMs : t.canarySoakMs) { leave(id, .done) }
                    } else if d.away == 0 { devices[id]!.away = now }
                    else if now - d.away > t.checkMs { wrong = lost.isEmpty ? "It didn't finish its own check" : "It lost \(lost.joined(separator: ", "))" }
                } else if d.away == 0 { devices[id]!.away = now }
                else if now - d.away > t.awayMs { wrong = "It went away during its trial period" }
                if let wrong {
                    set(id, .reverting, wrong)
                    pause(f, wrong)
                }
            case .reverting:
                if f.phase == "reverted" || (f.online && !f.build.isEmpty && f.build == d.from) { fail(f, d.detail) }
                else if took > t.returnMs { fail(f, "\(d.detail), and it hasn't returned to \(d.from)") }
            default: break
            }
        }
        guard isOpen else { return actions }

        // Everyone else, as they are now.
        for f in facts where only == nil || only == f.id {
            if devices[f.id] == nil { devices[f.id] = UpgradeDevice(since: now) }
            let d = devices[f.id]!
            if d.step.isActive || d.step == .failed || d.step == .done { continue }
            if f.platform != build.platform { set(f.id, .separate, f.build == build.id ? "It already has this build" : f.platform == "linux" ? "Update its container image" : "Update Cantrip on it") }
            else if f.build == build.id { set(f.id, .done) }
            else if !f.online { set(f.id, .offline) }
            else if !f.date.isEmpty, f.date >= build.date { set(f.id, .separate, "It already has a newer build") }
            else if !f.holds.isEmpty { set(f.id, .held, f.holds.joined(separator: ", ")) }
            else { set(f.id, .waiting, d.step == .waiting ? d.detail : "") }
        }
        guard state == .running, active == nil else { return actions }
        let others = facts.contains { !$0.coordinator && devices[$0.id].map { $0.step != .separate } == true }
        let proven = facts.contains { !$0.coordinator && devices[$0.id]?.step == .done }
        for id in Self.order(facts) where devices[id]?.step == .waiting {
            let f = known[id]!
            if let why = Self.quorumRefusal(id, facts) { set(id, .waiting, why); continue }
            // The coordinator never tries a build first while another device could.
            if f.coordinator, others, !proven { set(id, .waiting, "Waits until another device runs it"); continue }
            set(id, .fetching)
            devices[id]!.from = f.build
            devices[id]!.prior = f.state == "ready" || f.state == "canary" ? "ready" : "cordoned"
            devices[id]!.had = f.capabilities
            break
        }
        if !devices.isEmpty, devices.values.allSatisfy({ $0.step == .done || $0.step == .separate }) { state = .done }
        return actions
    }
}

extension ClusterKernel {
    public func upgrade() -> ClusterUpgrade? { meta("upgrade").flatMap { Self.decode(ClusterUpgrade.self, $0) } }

    public func saveUpgrade(_ u: ClusterUpgrade) throws { try setMeta("upgrade", Self.json(u)) }

    /// A new rollout takes the place of a closed one, which is kept for a device that hasn't heard how it ended.
    public func replaceUpgrade(_ u: ClusterUpgrade) throws {
        if let old = meta("upgrade") { try setMeta("upgrade.before", old) }
        try saveUpgrade(u)
    }

    /// What a device is told that says it is at `phase` of `rollout`; nil when there is nothing to say.
    public func upgradeOrder(for id: String, rollout: String, phase: String) -> (rollout: ClusterUpgrade, order: String)? {
        guard let u = upgrade() else { return nil }
        if phase == "restarting" || phase == "waiting", !rollout.isEmpty, rollout != u.id {
            let before = meta("upgrade.before").flatMap { Self.decode(ClusterUpgrade.self, $0) }
            guard var old = before, old.id == rollout else {
                // Older than both: it runs and answers, so it keeps what it has until this rollout reaches it.
                var gone = u
                (gone.id, gone.state) = (rollout, .aborted)
                return (gone, phase == "restarting" ? "commit" : "")
            }
            if old.isOpen { old.state = .aborted }
            return (old, old.order(for: id))
        }
        // A closed one still settles a device in its trial period, and calls off a restart that waits.
        return u.isOpen || phase == "restarting" || phase == "waiting" ? (u, u.order(for: id)) : nil
    }

    /// Reads, changes and writes it at once: the app and `cantrip cluster upgrade` both do.
    @discardableResult
    public func changeUpgrade<T>(_ body: (inout ClusterUpgrade) throws -> T) throws -> T {
        try db.exec("BEGIN IMMEDIATE")
        do {
            guard var u = upgrade() else { throw ClusterError(code: "no-upgrade", message: "No upgrade is open.", status: 409) }
            let before = u, out = try body(&u)
            if u != before { try saveUpgrade(u) }
            try db.exec("COMMIT")
            return out
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    /// Which devices vote. Until the coordinator is replicated (phase 3) it is the only one.
    public func voters() -> Set<String> { Set([coordinatorId].compactMap { $0 }) }

    /// The build an owner approved, checked again here.
    public func approvedBuild() -> UpgradeBuild? {
        guard let row = settingRows().first(where: { $0.key == ClusterUpgrade.key }),
              refusedSignedSettings([(row.key, row.value, row.revision, row.signerId, row.signature)]).isEmpty else { return nil }
        return Self.decode(UpgradeBuild.self, row.value)
    }

    public func apply(_ a: UpgradeAction, now: Int64) throws {
        switch a.kind {
        case .cordon: try cordon(a.device)
        // Nothing is cancelled for an upgrade: running work finishes, however long it takes.
        case .drain: try drain(a.device, deadline: now + 30 * 86_400_000, now: now)
        case .trial:
            if [.drained, .draining, .cordoned].contains(try liveDevice(a.device).state) { try setState(a.device, .canary) }
        case .restore:
            guard [.drained, .draining, .cordoned, .canary].contains(try liveDevice(a.device).state) else { return }
            try setState(a.device, a.state == "ready" ? .ready : .cordoned)
            try db.run("DELETE FROM drains WHERE device_id = ?", [.text(a.device)])
        }
    }
}
