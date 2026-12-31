import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The coordinator's side of running a tab on another device (design sections 7.2-7.5): which
/// devices can take it and why not, the move itself, and the list entry of a tab that runs
/// elsewhere. A tab moves only when the user chooses. The kernel's compare-and-set decides who runs
/// it: before that step a failed move is undone, after it the new device has it.
@MainActor
final class TabMoves {
    static let shared = TabMoves()

    nonisolated static let capability = "session-moves"

    var relay: ClusterRelay { .shared }
    var runner: ClusterRunner { .shared }
    var host: ClusterHost { ClusterSettings.host }
    private var moving: Set<UUID> = []
    private var settling: Set<UUID> = []
    /// The cluster the relay and the runner work for.
    private var started: ClusterHost?
    private var placed: [String: [String: Any]] = [:]
    /// The fleet's own worker list, which names the processes and leases that protect a device.
    var fleet: () -> FleetConfigFile = { FleetCoordinator.shared.loadConfig() }
    var leases: () -> [ResourceLease] = { GateFleetDispatcher.persistedLeases() }

    /// How long the new device may take to open the tab before the move goes on without its answer.
    var activateSeconds = 300.0
    var settleSeconds = 60.0
    /// How long a working tab may take to reach its next step.
    var checkpointSeconds = 900.0
    /// Tabs whose turn still runs until its next step; their move can be called off.
    private var stopping: [UUID: String] = [:]
    /// Fingerprints of what was asked in tabs that run elsewhere: only that goes on by itself when they come back.
    var known: [UUID: [String]] = [:]
    /// How long a device may be away before its working tabs go on here, and between tries when they can't.
    var graceSeconds = 180.0, retrySeconds = 60.0
    /// When a tab was last asked to leave a device that is drained.
    private var asked: [UUID: Date] = [:]
    /// Devices that are away: each waits out its grace period.
    var lost: [String: Task<Void, Never>] = [:]

    private var server: RemoteControlServer? { RemoteControlServer.activeServer }
    private var placedFile: URL { host.folder.appendingPathComponent("placed.json") }

    // MARK: Start

    /// With every change of the cluster: starts what a second full member needs, and nothing before.
    func refresh() {
        if ClusterSettings.membership != nil {
            ClusterLink.shared.member = ClusterSettings.member
            OutsideActions.setRole(.member(ClusterSettings.member, runner))
            ClusterLink.shared.start()
            DeviceSleep.shared.start()
            if started != nil { // It coordinated until now: the list of tabs elsewhere is the new coordinator's.
                started = nil
                lost.values.forEach { $0.cancel() }
                lost = [:]
                TabPlacements.setAway([:])
                TabPlacements.setDevices([])
            }
            runner.folder = { [host = ClusterSettings.host] in host.folder }
            reopenHosted()
            return
        }
        ClusterLink.shared.stop()
        ClusterSettings.isCoordinatorSharing() ? DeviceSleep.shared.start() : DeviceSleep.shared.stop()
        runner.adoptHosted(host)
        runner.leaveCluster() // While its outside actions are still refused.
        guard ClusterSettings.isCoordinatorSharing() else {
            // The last other device is gone. What it did for the tabs that are back still asks before it happens again.
            let unsettled = host.withKernel { $0.hasUnsettledIntents() } == true
            OutsideActions.setRole(unsettled ? .coordinator(host) : nil)
            if started != nil {
                showDevices()
                returnRemoved()
            }
            return
        }
        OutsideActions.setRole(.coordinator(host))
        if started !== host {
            started = host
            relay.host = host
            runner.folder = { [host = ClusterSettings.host] in host.folder }
            runner.onDetach = { [weak self] id, index, section in self?.detached(id, index, section) }
            runner.onHeld = { id, device in TabPlacements.setMoving(id, to: device) }
            relay.onHeld = { device, held in Task { @MainActor in TabMoves.shared.releaseForgotten(device, held) } }
            runner.onAttach = { [weak self] id in self?.attached(id) }
            relay.onReport = { device, hosted, staged in Task { @MainActor in TabMoves.shared.reconcile(device, hosted, staged) } }
            relay.onRows = { device, rows in Task { @MainActor in TabMoves.shared.rows(device, rows) } }
            relay.onCards = { device, cards in
                Task { @MainActor in
                    // A device can't take over a card this one raised by sending its ID.
                    AwayTabs.setCards(cards.filter { ($0["id"] as? String).flatMap(UUID.init(uuidString:)).map { ActionBroker.shared.card(id: $0) == nil } == true }, of: device)
                    TabMoves.shared.publish()
                }
            }
            relay.onPrompts = { device, prompts in Task { @MainActor in AwayTabs.setPrompts(prompts, of: device); TabMoves.shared.publish() } }
            relay.onNotice = { device, notice in Task { @MainActor in TabMoves.shared.notice(device, notice) } }
            relay.onOnline = { Task { @MainActor in TabMoves.shared.onlineChanged() } }
            restorePlaced()
        }
        let config = fleet()
        var names = Array(Set(config.workers.flatMap(GateFleetDispatcher.protectedProcesses(for:)))).sorted()
        host.withKernel { k in
            if names.isEmpty { // It took over, and the list is a file of the device that is gone.
                names = Self.recordedNames(k)
            } else {
                let plan = ClusterCLI.migrationPlan(config)
                if !NSArray(array: plan.sorted { "\($0["id"] ?? "")" < "\($1["id"] ?? "")" }).isEqual(to: k.attachedWorkers()) { try? k.saveAttachedWorkers(plan, source: "workers.json") }
            }
        }
        relay.protected = { [names] in names }
        runner.protected = { [names] in names }
        showDevices()
        finishStagedHere()
        returnRemoved()
    }

    /// The benchmarks that the last main device protected, from the cluster's own records.
    static func recordedNames(_ k: ClusterKernel) -> [String] {
        Array(Set(k.attachedWorkers().flatMap { ($0["gateOffload"] as? [String: Any])?["protectedProcesses"] as? [String] ?? [] })).sorted()
    }

    private func showDevices() {
        let me = host.withKernel { $0.coordinatorId } ?? nil
        let all = host.withKernel { k in k.devices().filter { $0.tier == .member }.map { ["id": $0.id, "name": $0.name, "current": $0.id == me] as [String: Any] } } ?? []
        TabPlacements.setDevices(all)
    }

    /// Entries of tabs that ran elsewhere when Cantrip quit; their devices send newer ones when they connect.
    /// A device can have connected already, and then no change of its connection follows to correct the entry.
    func restorePlaced() {
        placed = (try? Data(contentsOf: placedFile)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: [String: Any]] ?? [:]
        guard let (sessions, names) = host.withKernel({ k in (k.placedSessions(), Dictionary(uniqueKeysWithValues: k.devices().map { ($0.id, $0.name) })) }) else { return }
        let left = runner.state.left
        var away: [UUID: TabPlacements.Away] = [:]
        for s in sessions {
            guard let id = UUID(uuidString: s.id) else { continue }
            let entry = placed[s.id] ?? [:]
            known[id] = entry["known"] as? [String]
            away[id] = .init(deviceID: s.deviceId, deviceName: names[s.deviceId] ?? s.deviceId, index: entry["index"] as? Int ?? left[s.id]?.index ?? .max,
                             sectionID: entry["sectionID"] as? String ?? left[s.id]?.sectionID?.uuidString, online: relay.isOnline(s.deviceId),
                             row: entry["row"] as? [String: Any] ?? ["title": "Tab on \(names[s.deviceId] ?? s.deviceId)", "customTitle": "", "isStreaming": false])
            // Cantrip quit after the hand-over and before the tab closed here.
            if runner.manager()?.sessions.contains(where: { $0.id == id }) == true { settle(id) { try await self.finishRetire(id, s, names[s.deviceId] ?? s.deviceId) } }
        }
        TabPlacements.setAway(away)
        watchLost()
    }

    private func finishRetire(_ id: UUID, _ s: SessionPlacement, _ name: String) async throws {
        _ = try await runner.perform("retire", ["id": id.uuidString, "epoch": s.epoch, "device": name])
    }

    /// A removed device's tabs are the coordinator's again (`returnSessions`): what they were when they left reopens.
    private func returnRemoved() {
        guard let manager = runner.manager() else { return }
        for (key, left) in runner.state.left {
            guard let id = UUID(uuidString: key), !moving.contains(id), !settling.contains(id),
                  let s = host.withKernel({ $0.session(key) }), s.deviceId == host.withKernel({ $0.coordinatorId }) ?? nil,
                  runner.state.staged[key] == nil, !manager.sessions.contains(where: { $0.id == id }) else { continue }
            Log.write("cluster-move: \(key.prefix(8)) is back; its device left the cluster")
            // Clients may have seen numbers that device gave out since.
            let seen = max(StateStore.shared.latestSeq(for: id), TabPlacements.away(id).flatMap { TabPlacements.seq($0.row) } ?? 0)
            StateStore.shared.advanceSeqFloor(for: id, to: seen + TabBundle.seqLeap)
            try? runner.forget(id)
            attached(id)
            if !s.closed { manager.attach(runner.makeSession(id), at: left.index) }
        }
    }

    /// On a member: tabs it runs that weren't open when it quit.
    private func reopenHosted() {
        guard let manager = runner.manager() else { return }
        for key in runner.state.hosted.keys.sorted() {
            guard let id = UUID(uuidString: key), !manager.sessions.contains(where: { $0.id == id }) else { continue }
            let session = runner.makeSession(id)
            session.childMergeHold = ClusterRunner.mustWait(id)
            manager.attach(session, at: nil)
        }
    }

    // MARK: Which device

    private static func text(_ code: String, _ device: String, _ backend: String?) -> String {
        if code.hasPrefix("state offline") { return "\(device) is offline." }
        if code.hasPrefix("state ") { return "\(device) takes no new work right now." }
        if code == "exclusive lease held" { return "A benchmark is running on \(device)." }
        if code.hasPrefix("missing ") { return "Update Cantrip on \(device) to run tabs there." }
        if code.hasSuffix("sign-in not verified on this device") {
            return "\(backend.flatMap(MonitoredBackend.init(rawValue:))?.name ?? "This tab's backend") isn't signed in on \(device)."
        }
        if code == "not enough free memory" || code == "no free slot" { return "\(device) is busy." }
        return "\(device) can't run tabs."
    }

    /// Devices an exclusive job holds: by a cluster lease, by one of the fleet's leases, or by a protected process.
    func exclusive(_ k: ClusterKernel, running: String?) -> Set<String> {
        var out = k.exclusiveDevices(now: ClusterSettings.now())
        let held = Set(leases().map(\.resource)), workers = fleet().workers
        for d in k.devices() {
            if d.id == k.coordinatorId ? running != nil : relay.busy(d.id) != nil { out.insert(d.id) }
            for w in workers where [w.id, w.label ?? ""].contains(where: { !$0.isEmpty && ClusterHost.deviceID($0) == d.id }) {
                if !held.isDisjoint(with: GateFleetDispatcher.exclusiveLeaseNames(for: w)) { out.insert(d.id) }
            }
        }
        return out
    }

    private func refusal(_ target: String, backend: String?) async -> String? {
        let names = relay.protected(), check = runner.runningProcess
        let running = await Task.detached { check(names) }.value
        return host.withKernel { k -> String? in
            guard let d = k.placementView().first(where: { $0.id == target }), let name = k.device(target)?.name else { return "That device isn't in the cluster." }
            let held = exclusive(k, running: running)
            // A tab may always come home, except into a benchmark: there it says itself when its backend needs a sign-in.
            if target == k.coordinatorId { return held.contains(target) ? Self.text("exclusive lease held", name, backend) : nil }
            let unit = WorkUnit(kind: .session, requires: [Self.capability], backend: backend)
            if let code = ClusterPlacement.ineligibility(d, unit, exclusive: held) { return Self.text(code, name, backend) }
            return relay.isOnline(target) ? nil : "\(name) isn't connected right now."
        } ?? "This device has no cluster."
    }

    private func backend(of id: UUID) -> String? {
        if let away = TabPlacements.away(id) { return (away.row["backend"] as? String).flatMap(BackendKind.init(rawValue:)).flatMap { MonitoredBackend(kind: $0)?.rawValue } }
        return (runner.manager()?.managedSession(id: id)).flatMap { MonitoredBackend(kind: $0.effectiveBackendKind)?.rawValue }
    }

    /// Where a tab runs and where it could: `GET …/placement`.
    func placement(_ id: UUID) async -> [String: Any] {
        if let m = ClusterSettings.membership { return ["devices": [Any](), "reason": "Choose this on \(m.coordinatorName)."] }
        guard ClusterSettings.isCoordinatorSharing(), let at = host.withKernel({ $0.session(id.uuidString) }) else { return ["devices": [Any]()] }
        let backend = backend(of: id)
        var pinned: String?
        if let away = TabPlacements.away(id) {
            pinned = away.row["devicePin"] as? String
        } else if let s = runner.manager()?.managedSession(id: id) {
            pinned = TabPin.quick(s)
            if pinned == nil { pinned = await Task.detached { TabPin.scan(id) }.value }
        }
        var devices: [[String: Any]] = []
        for d in host.withKernel({ k in k.devices().filter { $0.tier == .member } }) ?? [] {
            var item: [String: Any] = ["id": d.id, "name": d.name, "current": d.id == at.deviceId]
            if d.id != at.deviceId {
                let reason = if let pinned { pinned } else { await refusal(d.id, backend: backend) }
                item["eligible"] = reason == nil
                item["reason"] = reason
            }
            devices.append(item)
        }
        var out: [String: Any] = ["current": at.deviceId, "devices": devices, "moving": moving.contains(id), "canStay": stopping[id] != nil]
        out["reason"] = pinned
        return out
    }

    // MARK: Moving

    func note(_ id: UUID, _ state: String, _ device: String, _ message: String? = nil) {
        var note: [String: Any] = ["state": state, "to": device]
        note["message"] = message
        TabPlacements.setNote(id, note)
        publish(id)
    }

    func publish(_ id: UUID? = nil) {
        if let s = id.flatMap({ id in runner.manager()?.sessions.first { $0.id == id } }) { RemoteControlServer.notifySessionMutated(s) } else { server?.scheduleMVCCPublish() }
    }

    /// Starts a move and returns; the tab's entry shows how it goes.
    func start(_ id: UUID, to target: String) throws {
        if let m = ClusterSettings.membership { throw ClusterError(code: "member", message: "Choose this on \(m.coordinatorName).", status: 409) }
        guard let name = host.withKernel({ $0.device(target)?.name }) ?? nil else { throw ClusterError(code: "no-device", message: "That device isn't in the cluster.", status: 404) }
        // It still works here and the user wants it to stay.
        if let source = stopping[id], source == target {
            Task { _ = try? await perform(source, host.withKernel { $0.coordinatorId ?? "" } ?? "", "release", ["id": id.uuidString]) }
            return
        }
        try claim(id)
        note(id, "moving", name)
        Task {
            do { try await moveClaimed(id, to: target) } catch let e as ClusterError where e.code == "cancelled" {
                TabPlacements.setNote(id, nil)
                publish(id)
            } catch {
                note(id, "failed", name, (error as? ClusterError)?.message ?? error.localizedDescription)
                try? await Task.sleep(for: .seconds(300)) // check:allow-timer: the row says so for a while, then what it always says
                if !moving.contains(id), TabPlacements.device(id)?["state"] as? String == "failed" { TabPlacements.setNote(id, nil); publish(id) }
            }
        }
    }

    func perform(_ device: String, _ me: String, _ op: String, _ arguments: [String: Any], seconds: Double = 60) async throws -> [String: Any] {
        guard device != me else {
            let runner = runner
            return try await Task.detached { try await runner.perform(op, arguments) }.value
        }
        return try await relay.step(device, op, arguments, seconds: seconds)
    }

    /// Taken before a move is accepted: one that is refused later shows on the tab as a failed move.
    private func claim(_ id: UUID) throws {
        guard ClusterSettings.isCoordinatorSharing(), !settling.contains(id), moving.insert(id).inserted else {
            throw ClusterError(code: "moving", message: "This tab is already moving.", status: 409)
        }
    }

    /// `onlyIfLost`: nobody chose this, so a device that is back meanwhile keeps its tab.
    /// `within`: how long its turn may take to reach a step. `patience`: how long the new device may take to get ready.
    func move(_ id: UUID, to target: String, onlyIfLost: Bool = false, within: Double? = nil, patience: Double = 700) async throws {
        try claim(id)
        try await moveClaimed(id, to: target, onlyIfLost: onlyIfLost, within: within, patience: patience)
    }

    private func moveClaimed(_ id: UUID, to target: String, onlyIfLost: Bool = false, within: Double? = nil, patience: Double = 700) async throws {
        let key = id.uuidString, began = Date()
        guard let (at, me, names) = host.withKernel({ k in (k.session(key), k.coordinatorId ?? "", Dictionary(uniqueKeysWithValues: k.devices().map { ($0.id, $0.name) })) }) else {
            moving.remove(id)
            throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404)
        }
        let source = at.deviceId, name = names[target] ?? target, move = UUID().uuidString
        defer {
            stopping[id] = nil
            moving.remove(id)
            TabPlacements.setMoving(id, to: nil)
            // A tab that was taken over and couldn't open yet still needs its files.
            if runner.state.staged[key]?.move != move { relay.endTransfer(move) }
            publish(id)
        }
        guard source != target else { throw ClusterError(code: "same-device", message: "This tab already runs on \(name).", status: 409) }
        note(id, "moving", name, "Checking")
        if let reason = await refusal(target, backend: backend(of: id)) { throw ClusterError(code: "not-placeable", message: reason, status: 409) }
        if target == me, !relay.isOnline(source) {
            TabPlacements.setMoving(id, to: name)
            return try await takeOver(id, at, me: me, from: names[source] ?? source, name: name, move: move)
        }
        guard !onlyIfLost else { throw ClusterError(code: "back", message: "\(names[source] ?? source) is connected again.", status: 409) }
        // It works on until its next step; only then is it held, and closed to requests.
        stopping[id] = source
        if source == me ? runner.manager()?.sessions.first(where: { $0.id == id })?.isStreaming == true : TabPlacements.away(id)?.row["isStreaming"] as? Bool == true {
            note(id, "moving", name, "Finishing the current step")
        }
        let within = within ?? checkpointSeconds
        do { _ = try await perform(source, me, "checkpoint", ["id": key, "device": name, "seconds": within], seconds: within + 30) } catch let e as ClusterError where e.code == "bad-request" {
            // A device with an older Cantrip moves idle tabs only.
        }
        stopping[id] = nil
        TabPlacements.setMoving(id, to: name)
        relay.beginTransfer(move, writer: source, reader: target)
        do { try await carry(id, at, to: target, me: me, names: names, move: move, began: began, patience: patience) } catch {
            _ = try? await perform(source, me, "release", ["id": key])
            throw error
        }
    }

    /// The tab is still: from here the move is a matter of seconds.
    private func carry(_ id: UUID, _ at: SessionPlacement, to target: String, me: String, names: [String: String], move: String, began: Date, patience: Double) async throws {
        let key = id.uuidString, source = at.deviceId, name = names[target] ?? target
        note(id, "moving", name, "Checking")
        let facts = try await perform(source, me, "describe", ["id": key])
        if let reason = await refusal(target, backend: facts["backend"] as? String) { throw ClusterError(code: "not-placeable", message: reason, status: 409) }

        var arguments: [String: Any] = ["id": key]
        // What a member says about its tab is checked: only this device's own word opens another project.
        if source != me { try await checkProject(id, facts["key"] as? String, from: names[source] ?? source) }
        let remote = repository(facts["key"] as? String, facts["remote"] as? String, on: target, &arguments)
        note(id, "moving", name, "Getting the project ready")
        let place = try await perform(target, me, "prepare", arguments, seconds: patience)
        note(id, "moving", name, "Copying the tab")
        var staged = try await perform(source, me, "export", ["id": key, "move": move, "have": place["have"] ?? [String](), "device": names[source] ?? source], seconds: 400)
        let epoch: Int
        do {
            staged.merge(["id": key, "move": move, "epoch": at.epoch + 1]) { $1 }
            staged["root"] = place["root"]
            staged["key"] = facts["key"]
            staged["trusted"] = source == me
            if source == me { rememberRequests(id) }
            staged["known"] = known[id]
            _ = try await perform(target, me, "stage", staged, seconds: patience)
            // From here on the new device has the tab, whatever happens to a reply.
            guard let moved = try host.withKernel({ try $0.moveSession(key, from: source, to: target, epoch: at.epoch) }) else { throw ClusterHost.noCluster }
            epoch = moved
        } catch {
            _ = try? await perform(target, me, "discard", ["id": key])
            throw error
        }
        if source == me { rememberRow(id) }
        do {
            _ = try await perform(target, me, "activate", ["id": key, "epoch": epoch, "home": target == me], seconds: activateSeconds)
        } catch let e as ClusterError where e.code != "unknown" && e.code != "offline" {
            // It said no, so it doesn't run there: the tab goes back to where it still is.
            _ = try host.withKernel { try $0.moveSession(key, from: target, to: source, epoch: epoch) }
            _ = try? await perform(target, me, "discard", ["id": key])
            throw e
        } catch {
            Log.write("cluster-move: \(key.prefix(8)) no answer to activate; settling when \(target) connects")
        }
        TabPlacements.setNote(id, nil)
        if source != me {
            // It works on the new device already; the old one only has to hear that it left.
            if target != me { TabPlacements.updateAway(id) { ($0.deviceID, $0.deviceName, $0.online) = (target, name, true) }; savePlaced(id) }
            TabPlacements.setMoving(id, to: nil)
            publish(id)
        }
        // A lost answer here is made good when the source next connects (`reconcile`).
        let left = try? await perform(source, me, "retire", ["id": key, "epoch": epoch, "device": name], seconds: 10)
        let late = left?["late"] as? [[String: Any]] ?? []
        if left?["stopped"] as? Bool == true { _ = try? await perform(target, me, "stop", ["id": key]) }
        // Only what was sent on the coordinator itself goes on by itself: a member can't start work elsewhere.
        if source == me { remember(id, late.compactMap { $0["text"] as? String }) }
        if source == me, !late.isEmpty { _ = try? await perform(target, me, "enqueue", ["id": key, "items": late]) }
        if let repository = facts["key"] as? String {
            _ = host.withKernel { k in
                for (device, root) in [(source, facts["root"]), (target, place["root"])] {
                    if let root = root as? String { try? k.recordRepository(repository, remote: remote, deviceId: device, path: root) }
                }
            }
        }
        Log.write("cluster-move: \(key.prefix(8)) \(source) to \(target) in \(Int(Date().timeIntervalSince(began) * 1000)) ms, project \(facts["key"] == nil ? "none" : place["cloned"] as? Bool == true ? "copied" : "present")")
    }

    func checkProject(_ id: UUID, _ key: String?, from device: String) async throws {
        let left = runner.state.left[id.uuidString]?.files?.work.key ?? placed[id.uuidString]?["project"] as? String
        let project = await Task.detached { left ?? UserDefaults.standard.string(forKey: TabDefaults.workdir(id)).flatMap(ClusterWorkspace.root).flatMap(ClusterWorkspace.identity)?.key }.value
        guard key == project else {
            throw ClusterError(code: "other-project", message: "This tab works in another project than when it left, so it stays on \(device). Give it its old folder, or close it.", status: 409)
        }
    }

    /// What `prepare` needs to find or copy the project. Returns the remote, if it is this project's.
    @discardableResult
    func repository(_ key: String?, _ said: String?, on target: String, _ arguments: inout [String: Any]) -> String? {
        guard let key else { return nil }
        let remote = said.flatMap(RepositoryRemote.init).flatMap { $0.key == key ? $0.remote : nil }, known = host.withKernel { $0.repository(key) }
        arguments["key"] = key
        arguments["remote"] = remote ?? known?.remote
        arguments["hints"] = [known?.paths[target]].compactMap { $0 }
        return remote
    }

    // MARK: The list

    private var pendingRows: [UUID: [String: Any]] = [:]

    private func rememberRow(_ id: UUID) {
        guard let s = runner.manager()?.sessions.first(where: { $0.id == id }) else { return }
        pendingRows[id] = server?.snapshotFields(s, includeMessages: false, stepSummaries: true, reasoningSummaries: true)
    }

    /// What was asked here before the tab leaves.
    private func rememberRequests(_ id: UUID) {
        guard let s = runner.manager()?.sessions.first(where: { $0.id == id }) else { return }
        known[id] = nil
        remember(id, [s.isParkedForMove ? s.currentRunPrompt : nil].compactMap { $0 } + s.queued.map(\.text))
    }

    /// A request for a tab that runs elsewhere came through this device.
    func remember(_ id: UUID, _ texts: [String]) {
        guard !texts.isEmpty else { return }
        known[id] = Array(((known[id] ?? []) + texts.map(TabBundle.fingerprint)).suffix(200))
        if TabPlacements.away(id) != nil { savePlaced(id) }
    }

    /// A tab left this device, in the same main-thread turn as it leaves the list.
    private func detached(_ id: UUID, _ index: Int, _ section: UUID?) {
        guard let (s, name) = host.withKernel({ k in (k.session(id.uuidString), k.device(k.session(id.uuidString).deviceId)?.name ?? "") }), s.deviceId != host.withKernel({ $0.coordinatorId }) ?? nil else { return }
        var all = TabPlacements.allAway
        let row = pendingRows.removeValue(forKey: id) ?? all[id]?.row ?? ["title": "Tab on \(name)", "customTitle": "", "isStreaming": false]
        all[id] = .init(deviceID: s.deviceId, deviceName: name, index: index, sectionID: section?.uuidString, online: relay.isOnline(s.deviceId), row: row)
        TabPlacements.setAway(all)
        savePlaced(id)
    }

    /// It is back, or closed.
    private func attached(_ id: UUID) {
        var all = TabPlacements.allAway
        guard all.removeValue(forKey: id) != nil else { return }
        TabPlacements.setAway(all)
        TabPlacements.setNote(id, nil)
        RemoteSSEBroker.shared.disconnectAndClear(sessionID: id)
        savePlaced(id)
        TabShips.remove(id, host: host)
    }

    /// Its title came from the conversation, so the list forgets that too.
    func turnedPrivate(_ id: UUID) {
        guard TabPlacements.away(id) != nil else { return }
        known[id] = nil
        TabPlacements.updateAway(id) { $0.row = ["title": "Private tab", "customTitle": "", "isStreaming": false, "devicePin": "Private tabs stay on this device."] }
        savePlaced(id)
        listChanged()
        publish(id)
    }

    private func savePlaced(_ id: UUID) {
        if let away = TabPlacements.away(id) {
            var entry: [String: Any] = ["index": away.index, "row": away.row]
            entry["sectionID"] = away.sectionID
            entry["known"] = known[id]
            // For a standby that takes over: it never saw the tab leave, so it couldn't tell another project from the tab's own.
            entry["project"] = runner.state.left[id.uuidString]?.files?.work.key ?? placed[id.uuidString]?["project"]
            placed[id.uuidString] = entry
        } else { placed[id.uuidString] = nil; known[id] = nil }
        guard let data = try? JSONSerialization.data(withJSONObject: placed) else { return }
        do { try PrivateFile.write(data, to: placedFile) } catch { Log.write("cluster-move: couldn't save the list of placed tabs: \(error.localizedDescription)") }
    }

    /// Whether what a device says about a tab counts: only while the tab is its own, under the newest epoch.
    static func takes(_ id: UUID, from device: String, epoch: Int, _ host: ClusterHost) -> Bool {
        host.withKernel { (try? $0.checkSession(id.uuidString, deviceId: device, epoch: epoch)) != nil } == true
    }

    private func rows(_ device: String, _ rows: [(id: UUID, epoch: Int, row: [String: Any])]) {
        for var r in rows {
            r.row = TabPlacements.sound(r.row)
            guard Self.takes(r.id, from: device, epoch: r.epoch, host), let old = TabPlacements.away(r.id) else { continue }
            TabPlacements.updateAway(r.id) { $0.row = TabPlacements.newer(r.row, than: $0.row); $0.online = true }
            // While a reply streams only its counters change; those needn't be on disk.
            if Self.shown(old.row) != Self.shown(r.row) || !old.online { listChanged() }
            if r.row["isStreaming"] as? Bool != true || old.row["title"] as? String != r.row["title"] as? String { savePlaced(r.id) }
        }
        publish()
    }

    /// What the quick panel and live status say about a tab.
    private static func shown(_ row: [String: Any]) -> [String] {
        ["title", "customTitle", "isStreaming", "isWaiting", "pendingInputCount", "queuedCount", "status"].map { "\(row[$0] ?? "")" }
    }

    /// This device's own views follow the tabs other devices run; both take changes at their own pace.
    private func listChanged() { runner.manager()?.objectWillChange.send() }

    private func onlineChanged() {
        for (id, away) in TabPlacements.allAway {
            let online = relay.isOnline(away.deviceID)
            guard online != away.online else { continue }
            TabPlacements.updateAway(id) { $0.online = online }
            if !online { RemoteSSEBroker.shared.disconnectAndClear(sessionID: id) }
            // What was said about the wait for it is over.
            if online, !moving.contains(id), TabPlacements.device(id)?["state"] as? String == "failed" { TabPlacements.setNote(id, nil) }
        }
        watchLost()
        listChanged()
        publish()
    }

    private func notice(_ device: String, _ n: [String: Any]) {
        // Its lid closed: what works there comes home at its next step, if that comes in time.
        if n["kind"] as? String == "sleep" { return bringHome(from: device, idle: false, within: max(1, min(n["seconds"] as? Double ?? 20, 30) - 4)) }
        guard let id = (n["id"] as? String).flatMap(UUID.init(uuidString:)), host.withKernel({ $0.session(id.uuidString).deviceId }) == device else { return }
        let request = (n["request"] as? String).flatMap(UUID.init(uuidString:))
        switch n["kind"] as? String {
        case "closed": forgetPlaced(id)
        case "completion":
            guard let title = n["title"] as? String, let summary = n["summary"] as? String, let run = request else { return }
            server?.notify(RemoteCompletion(id: run, sessionID: id, title: title, summary: summary, completedAt: Date()), topics: [RemotePushTopic.cantripAgent])
        case "input":
            guard let request, let expires = n["expiresAt"] as? Double else { return }
            server?.notifyRelayedInput(request, session: id, expiresAt: Date(timeIntervalSince1970: expires))
        case "inputResolved": if let request { server?.resolveInputNotification(request) }
        default: break
        }
    }

    private func forgetPlaced(_ id: UUID) {
        _ = host.withKernel { try? $0.setSessionClosed(id.uuidString, true) }
        try? runner.forget(id)
        attached(id)
        publish()
    }

    /// Closing a tab that runs elsewhere brings it home first, so its history is here. One that
    /// can't come (it read private data there) closes on its device and stays in that one's history.
    func close(_ id: UUID) async throws {
        guard let away = TabPlacements.away(id), let me = host.withKernel({ $0.coordinatorId }) ?? nil else { return }
        if away.row["isLocked"] as? Bool == true { throw ClusterError(code: "locked", message: "This tab is locked. Unlock it to close it.", status: 409) }
        do {
            try await move(id, to: me)
            runner.manager()?.close(id)
        } catch let e as ClusterError where e.code == "pinned" || e.code == "not-repository" || e.code == "secret" || e.code == "other-project" {
            _ = try await relay.step(away.deviceID, "close", ["id": id.uuidString], seconds: 30)
            forgetPlaced(id)
        }
    }

    /// A device that sleeps or is drained gives up its tabs. One that can't come now is asked for again a minute later.
    private func bringHome(from device: String, idle: Bool, within: Double? = nil) {
        guard let me = host.withKernel({ $0.coordinatorId }) ?? nil else { return }
        for (id, away) in TabPlacements.allAway where away.deviceID == device && !moving.contains(id) && !settling.contains(id) {
            guard idle || away.row["isStreaming"] as? Bool == true, away.row["devicePin"] as? String == nil, within != nil || asked[id].map({ $0.timeIntervalSinceNow < -60 }) ?? true else { continue }
            asked[id] = Date()
            Task {
                do { try await move(id, to: me, within: within); asked[id] = nil } catch {
                    let e = error as? ClusterError
                    Log.write("cluster-move: \(id.uuidString.prefix(8)) stays on \(device): \(e?.code ?? error.localizedDescription)")
                    if !moving.contains(id) { TabPlacements.setNote(id, nil); publish(id) }
                }
            }
        }
    }
    // MARK: After a lost connection

    /// What a member runs against what the kernel says: finishes what a lost answer left half done.
    private func reconcile(_ device: String, _ hosted: [String: Int], _ staged: [String: Int]) {
        for (key, epoch) in staged {
            guard let id = UUID(uuidString: key), let s = host.withKernel({ $0.session(key) }) else { continue }
            let mine = s.deviceId == device && s.epoch == epoch && !s.closed
            settle(id) { _ = try await ClusterRelay.shared.step(device, mine ? "activate" : "discard", ["id": key, "epoch": epoch], seconds: 300) }
        }
        if ["draining", "drained"].contains(host.withKernel { $0.device(device)?.state.rawValue } ?? nil) { bringHome(from: device, idle: true) }
        for (key, epoch) in hosted {
            guard let id = UUID(uuidString: key), let s = host.withKernel({ $0.session(key) }) else { continue }
            // Opened on the last coordinator after this one took over: nobody else has it, so it stays that device's own.
            // One that is open here too was never given away, so the other copy goes.
            if host.withKernel({ $0.knowsSession(key) }) == false, runner.manager()?.sessions.contains(where: { $0.id == id }) != true {
                settle(id) { _ = try await ClusterRelay.shared.step(device, "keep", ["id": key], seconds: 30) }
                continue
            }
            guard s.deviceId != device || s.epoch != epoch || s.closed else { continue }
            let name = host.withKernel { $0.device(s.deviceId)?.name } ?? nil
            settle(id) {
                var arguments: [String: Any] = ["id": key, "epoch": s.epoch, "device": name ?? s.deviceId]
                do { _ = try await ClusterRelay.shared.step(device, "retire", arguments, seconds: self.settleSeconds) } catch let e as ClusterError where e.code == "turned-private" {
                    try await self.passOnPrivate(id, from: device)
                    arguments["private"] = true
                    _ = try await ClusterRelay.shared.step(device, "retire", arguments, seconds: self.settleSeconds)
                }
            }
        }
    }

    /// The tab turned private on a device that was lost before it could say so, and went on elsewhere from an
    /// older copy. That tab turns private too. A failure here is tried again with the device's next report.
    private func passOnPrivate(_ id: UUID, from device: String) async throws {
        let key = id.uuidString
        guard let (now, me, name) = host.withKernel({ k in (k.session(key), k.coordinatorId ?? "", k.device(device)?.name ?? device) }) else { return }
        if now.closed || now.deviceId == me && runner.state.staged[key] == nil && runner.manager()?.sessions.contains(where: { $0.id == id }) != true {
            return try TabShips.erase(id) // Only its history is left here.
        }
        _ = try await perform(now.deviceId, me, "private", ["id": key, "device": name])
    }

    /// A device keeps a tab still for a move this one no longer makes: a lost answer, or a restart here.
    private func releaseForgotten(_ device: String, _ held: [String]) {
        for key in held {
            guard let id = UUID(uuidString: key), host.withKernel({ $0.session(key).deviceId }) == device else { continue }
            settle(id) { _ = try await ClusterRelay.shared.step(device, "release", ["id": key], seconds: 30) }
        }
    }

    func settle(_ id: UUID, _ body: @escaping @MainActor () async throws -> Void) {
        guard !moving.contains(id), settling.insert(id).inserted else { return }
        Task {
            defer { settling.remove(id) }
            do { try await body() } catch { Log.write("cluster-move: \(id.uuidString.prefix(8)) not settled yet: \(error)") }
        }
    }
}
#endif
