import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// This device's side of a cluster upgrade (design section 14.2): fetches the build an owner approved, stages
/// it, restarts once nothing runs here, says how it goes, and goes back when told to. The coordinator uses it
/// for itself too. Without an upgrade nothing here runs.
@MainActor
final class UpgradeAgent {
    static let shared = UpgradeAgent()

    struct Order: Equatable {
        var rollout: String, attempt: Int, what: String
        init(rollout: String, attempt: Int, what: String) { (self.rollout, self.attempt, self.what) = (rollout, attempt, what) }
        init?(json: Any?) {
            guard let j = json as? [String: Any], let rollout = j["rollout"] as? String, let attempt = j["attempt"] as? Int, let what = j["order"] as? String else { return nil }
            self.init(rollout: rollout, attempt: attempt, what: what)
        }
        var json: [String: Any] { ["rollout": rollout, "attempt": attempt, "order": what] }
    }

    /// Where this device's app is; tests replace these.
    var app = Bundle.main.bundleURL
    var restart: () throws -> Void = { try GracefulRestartCoordinator.shared.request(mode: .whenIdle, reason: "A cluster upgrade", from: nil) }
    var cancelRestart: () -> Void = { _ = try? GracefulRestartCoordinator.shared.cancel(from: nil) }
    var readiness: () -> DeployHoldMonitor.Readiness = { DeployHoldMonitor.shared.readiness() }
    /// How long the guard waits for a first sign of life, for the next one, and with no process at all.
    var patience = (start: 180.0, silent: 120.0, gone: 20.0)
    private var lastHolds: [String]?

    /// The deploy holds here. While other devices are asked again the last answer stands, so a rollout doesn't
    /// let go of a device every time; the restart itself still waits for a fresh one.
    func holds() -> [String] {
        switch readiness() {
        case .clear: lastHolds = []
        case .checking: break
        // Another device's work is that device's hold.
        case .held(let all): lastHolds = all.filter { $0.source != .fleet }.map(\.summary)
        }
        return lastHolds ?? ["Checking for protected work"]
    }

    var waitingFor: () -> String = {
        let held = GracefulRestartCoordinator.shared.status()["heldBy"] as? [String] ?? []
        return held.isEmpty ? "" : "Waiting for \(held.joined(separator: ", "))"
    }

    private var fetching: String?
    private var order: Order?
    private var trial: UpgradeTrial?
    private var restarting = false
    private(set) var started = false

    var build: String { PendingUpdate.buildIdentity(of: app) ?? "" }
    /// A build that is only fetched here isn't on trial yet: nothing waits for it.
    var hasTrial: Bool { trial.map { !$0.phase.isSettled && $0.phase != .fetched } ?? false }

    /// Before the first heartbeat: what the last launch left.
    func start() {
        guard !started else { return }
        started = true
        trial = UpgradeTrial.load()
        guard var t = trial else { return }
        if let settled = UpgradeTrial.settled(), settled.rollout == t.rollout, settled.attempt == t.attempt { t = settled }
        else if t.phase == .armed {
            // Still the build before: a hold kept the new one out, or it was refused at launch.
            if build == t.build { t.phase = .trial }
            else if PendingUpdate.stagedBuild(for: app)?.identity != t.build { (t.phase, t.detail) = (.failed, "The new build wasn't installed; Cantrip's log says why") }
        }
        store(t)
        if t.phase == .trial { UpgradeTrial.ensureGuard() }
    }

    private func store(_ t: UpgradeTrial) {
        trial = t
        do { try t.save() } catch { Log.write("upgrade: couldn't save its state: \(error.localizedDescription)") }
    }

    /// What this device says about its order; nil when there is nothing to say.
    func report() -> [String: Any]? {
        start()
        guard let order = order ?? trial.map({ Order(rollout: $0.rollout, attempt: $0.attempt, what: "") }) else { return nil }
        var phase = "", detail = ""
        if let t = trial, t.rollout == order.rollout, t.attempt == order.attempt {
            detail = t.detail
            switch t.phase {
            case .fetched: phase = "fetched"
            case .armed: (phase, detail) = restarting ? ("restarting", "") : ("waiting", waitingFor())
            case .trial, .revert: phase = "restarting"
            case .reverted: phase = "reverted"
            case .failed: phase = "failed"
            case .committed: phase = "committed"
            }
        }
        return ["rollout": order.rollout, "attempt": order.attempt, "phase": phase, "detail": detail, "holds": self.order == nil ? [] : holds()]
    }

    /// The cluster answered this build: the guard sees it.
    func reached() { if let t = trial, t.phase == .trial, build == t.build { UpgradeTrial.touch(build: t.build) } }

    /// With each answer of the coordinator. `fetch` gets one part of the build.
    func follow(_ order: Order?, _ approved: UpgradeBuild?, fetch: @escaping (_ digest: String, _ part: Int) async throws -> (data: Data, parts: Int)?) {
        start()
        reached()
        self.order = order
        guard let order else { return }
        let mine = trial.flatMap { $0.rollout == order.rollout && $0.attempt == order.attempt ? $0 : nil }
        switch order.what {
        case "fetch":
            if mine?.phase == .armed { disarm() }
            guard mine == nil || mine?.phase == .fetched && !FileManager.default.fileExists(atPath: approved.map { UpgradePackage.app($0.digest).path } ?? ""), !hasOther(order), let approved else { return }
            get(approved, order, fetch)
        case "install":
            guard let approved, var t = mine, t.phase == .fetched, holds().isEmpty else { return }
            do {
                try stage(approved)
                t.phase = .armed
                store(t)
                restarting = false
                try restart()
            } catch {
                (t.phase, t.detail) = (.failed, "It couldn't be installed: \(error.localizedDescription)")
                try? FileManager.default.removeItem(at: PendingUpdate.pendingURL(for: app))
                store(t)
            }
        case "revert":
            guard var t = mine else { return }
            if t.phase == .armed { disarm() }
            if t.phase == .trial {
                (t.phase, t.detail) = (.revert, "The cluster sent it back")
                store(t)
                UpgradeTrial.ensureGuard()
            }
        case "commit":
            guard var t = mine, t.phase == .trial, build == t.build else { return }
            t.phase = .committed
            store(t)
            // The guard deletes the build before; without one, this does.
            UpgradePackage.prune(keep: ClusterSettings.membership == nil ? approved?.digest : nil)
            Log.write("upgrade: \(t.build) stays")
        default:
            if mine?.phase == .armed { disarm() }
        }
    }

    /// A trial of another rollout is still open.
    private func hasOther(_ order: Order) -> Bool {
        guard let t = trial, t.rollout != order.rollout || t.attempt != order.attempt else { return false }
        return t.phase == .trial || t.phase == .revert
    }

    /// GracefulRestart is about to start the new build.
    func willRestart() { if trial?.phase == .armed { restarting = true } }

    /// The restart is off: a hold, a pause, or a vote that is needed. The build stays fetched.
    private func disarm() {
        guard var t = trial, t.phase == .armed, !restarting else { return }
        cancelRestart()
        let pending = PendingUpdate.pendingURL(for: app)
        if PendingUpdate.buildIdentity(of: pending) == t.build { try? FileManager.default.removeItem(at: pending) }
        t.phase = .fetched
        store(t)
    }

    private func stage(_ b: UpgradeBuild) throws {
        let from = UpgradePackage.app(b.digest), fm = FileManager.default, pending = PendingUpdate.pendingURL(for: app)
        if let problem = UpgradePackage.problem(from, b, running: app) { throw ClusterError(code: "refused", message: problem, status: 409) }
        if let other = PendingUpdate.stagedBuild(for: app), other.identity != b.id, (other.date ?? "") > b.date {
            throw ClusterError(code: "newer", message: "A newer build is already staged here (\(other.identity))", status: 409)
        }
        // Whole or not at all: the next launch installs whatever is at this path.
        let part = pending.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        try fm.copyItem(at: from, to: part)
        try? fm.removeItem(at: pending)
        try fm.moveItem(at: part, to: pending)
    }

    private func get(_ b: UpgradeBuild, _ order: Order, _ fetch: @escaping (String, Int) async throws -> (data: Data, parts: Int)?) {
        guard fetching == nil else { return }
        fetching = b.digest
        let here = build, app = app
        Task { @MainActor in
            defer { fetching = nil }
            @MainActor func settle(_ phase: UpgradeTrial.Phase, _ detail: String = "") {
                UpgradeTrial.forget()
                var t = UpgradeTrial(rollout: order.rollout, attempt: order.attempt, build: b.id, from: here, app: app.path, phase: phase, detail: detail)
                (t.startSeconds, t.silentSeconds, t.goneSeconds) = patience
                store(t)
            }
            do {
                let ready = UpgradePackage.app(b.digest)
                if !FileManager.default.fileExists(atPath: ready.path) || UpgradePackage.problem(ready, b, running: app) != nil {
                    UpgradePackage.prune(keep: b.digest)
                    let folder = UpgradePackage.home(b.digest), file = UpgradePackage.archive(b.digest), part = file.appendingPathExtension("part")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    if !FileManager.default.fileExists(atPath: file.path) {
                        FileManager.default.createFile(atPath: part.path, contents: nil)
                        let out = try FileHandle(forWritingTo: part)
                        defer { try? out.close() }
                        var index = 0, parts = 1
                        while index < parts {
                            guard let got = try await fetch(b.digest, index) else { return } // Not packed yet; the next answer tries again.
                            parts = got.parts
                            try out.write(contentsOf: got.data)
                            index += 1
                        }
                        try FileManager.default.moveItem(at: part, to: file)
                    }
                    try await Task.detached(priority: .utility) { try UpgradePackage.unpack(b) }.value
                }
                settle(.fetched)
            } catch let e as ClusterError where ["refused", "damaged", "stamp"].contains(e.code) {
                UpgradePackage.prune(keep: nil)
                settle(.failed, e.message)
            } catch { Log.write("upgrade: couldn't fetch the build yet: \(error.localizedDescription)") }
        }
    }
}
#endif
