import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A device that runs a tab for the cluster sends the main device a copy of it: when it arrives, when
/// a turn starts or ends, and after a finished step at most once a minute (design sections 9.4, 9.5).
/// Should the device be lost, the tab goes on from there. A tab that may not leave its device sends nothing.
final class TabShipper: @unchecked Sendable {
    static let shared = TabShipper()
    private struct Tab {
        /// Before this moment nothing is sent.
        var next = Date.distantPast
        var due = false
        var task: Task<Void, Never>?
        var sent: String?, dropped = false
    }

    var link: ClusterLink = .shared
    var runner: ClusterRunner = .shared
    var everySeconds = 60.0
    private let lock = NSLock()
    private var tabs: [UUID: Tab] = [:]
    private var silentUntil = Date.distantPast

    /// Called for every turn and step of every tab: only one run for the cluster goes further.
    static func progressed(_ id: UUID, now: Bool = false) {
        guard TabPlacements.isGuest(id) else { return }
        shared.lock.withLock {
            shared.tabs[id, default: Tab()].due = true
            if now { shared.tabs[id]?.next = .distantPast }
        }
        shared.pump()
    }

    /// The Private switch: what the main device has of the tab goes, also when that is off or this device restarts first.
    /// Switched off again before that was heard, it still goes; the tab itself is no longer private.
    static func turnedPrivate(_ id: UUID, _ on: Bool) {
        guard TabPlacements.isGuest(id) else { return }
        if on || shared.runner.state.hosted[id.uuidString]?.owesRemoval != nil {
            do { try shared.runner.change { $0.hosted[id.uuidString]?.owesRemoval = on } } catch { Log.write("cluster-ship: couldn't note that \(id.uuidString.prefix(8)) is \(on ? "" : "no longer ")private: \(error.localizedDescription)") }
        }
        progressed(id, now: true)
    }

    /// Sends what is due. Also after every answer of the coordinator, so a lost connection only delays a copy.
    func pump() {
        lock.withLock {
            let now = Date()
            guard now >= silentUntil else { return }
            for (id, tab) in tabs where tab.due && tab.task == nil && now >= tab.next {
                tabs[id]?.due = false
                tabs[id]?.next = now.addingTimeInterval(everySeconds)
                tabs[id]?.task = Task.detached(priority: .utility) { [self] in await attempt(id, began: now) }
            }
        }
    }

    /// Waits for a copy that is being made.
    func finish(_ id: UUID) async { await lock.withLock { tabs[id]?.task }?.value }

    private func attempt(_ id: UUID, began: Date) async {
        var again = false
        do { try await ship(id) } catch {
            let e = error as? ClusterError
            again = e?.code != "stale-session"
            if e?.code == "not-found" { lock.withLock { silentUntil = Date().addingTimeInterval(3_600) } } // An older coordinator.
            Log.write("cluster-ship: \(id.uuidString.prefix(8)) not copied: \(e?.code ?? (error as? ClusterWorkspace.Failure)?.code ?? error.localizedDescription)")
        }
        lock.withLock {
            tabs[id]?.task = nil
            if again { tabs[id]?.due = true }
            // A large project takes at most a tenth of the time.
            if tabs[id]?.next != .distantPast { tabs[id]?.next = began.addingTimeInterval(max(everySeconds, 10 * Date().timeIntervalSince(began))) }
        }
        if !again { pump() }
    }

    private func ask(_ body: [String: Any], seconds: Double = 90) async throws -> [String: Any] {
        let reply = try await link.post("relay/ship", body, timeout: seconds)
        guard reply.status == 200 else { throw ClusterError(code: reply.json["code"] as? String ?? "failed", message: reply.json["error"] as? String ?? "", status: reply.status) }
        return reply.json
    }

    private func ship(_ id: UUID) async throws {
        let key = id.uuidString
        guard let epoch = runner.state.hosted[key]?.epoch, !runner.isStill(id) else { return }
        let found = await MainActor.run { () -> (ChatSession, TabBundle.Head, String, String?, Bool, Bool)? in
            guard let s = runner.manager()?.sessions.first(where: { $0.id == id }) else { return nil }
            return (s, TabBundle.Head(s), AppSettings.shared.claudeWorkdir, TabPin.quick(s), s.isStreaming || (!s.queued.isEmpty && !s.queuePaused), ClusterRunner.readsPrivateNow(s))
        }
        guard let (session, head, standard, pinned, running, reading) = found else { return }
        if runner.state.hosted[key]?.owesRemoval != nil {
            if link.loses("drop", false) { throw ClusterError(code: "lost", message: "") }
            _ = try await ask(["op": "drop", "id": key, "epoch": epoch, "private": true])
            lock.withLock { tabs[id]?.dropped = true; tabs[id]?.sent = nil }
            try runner.change { $0.hosted[key]?.owesRemoval = nil }
            Log.write("cluster-ship: \(key.prefix(8)) is private; the main device has nothing of it any more")
        }
        if pinned != nil {
            guard lock.withLock({ tabs[id]?.dropped != true }) else { return }
            _ = try await ask(["op": "drop", "id": key, "epoch": epoch])
            lock.withLock { tabs[id]?.dropped = true; tabs[id]?.sent = nil }
            return Log.write("cluster-ship: \(key.prefix(8)) stays here from now on; its copy is gone")
        }
        guard !reading else { return lock.withLock { tabs[id]?.due = true } }
        try await session.flushJournal()
        let state = "\(epoch) \(StateStore.shared.latestSeq(for: id)) \(running)"
        guard lock.withLock({ tabs[id]?.sent != state }) else { return }
        if link.loses("ship", false) { throw ClusterError(code: "lost", message: "") }
        // First, so that whatever happens from here on counts as after this copy.
        let place = try await ask(["op": "begin", "id": key, "epoch": epoch])
        guard let move = place["move"] as? String, ClusterRunner.isMove(move) else { throw ClusterError(code: "failed", message: "") }
        defer { try? FileManager.default.removeItem(at: ClusterRunner.file(move, "tab").deletingLastPathComponent()) }
        let packed = try await runner.pack(session, head, move: move, have: place["have"] as? [String] ?? [], device: place["name"] as? String ?? "another device", standard: standard)
        var body: [String: Any] = ["op": "commit", "id": key, "epoch": epoch, "move": move, "running": running]
        for (part, hash) in packed.hashes {
            try await link.files.put(move, part, ClusterRunner.file(move, part))
            body[part] = hash
        }
        body["key"] = packed.left?.work.key
        body["remote"] = packed.left?.work.remote
        // It may have turned private while the copy was on its way.
        guard await MainActor.run(body: { TabPin.quick(session) }) == nil else { return lock.withLock { tabs[id]?.due = true } }
        lock.withLock { tabs[id]?.dropped = false } // Before the answer, which may be lost though the copy is kept.
        _ = try await ask(body)
        if link.loses("ship", true) { throw ClusterError(code: "lost", message: "") }
        lock.withLock { tabs[id]?.sent = state }
    }
}

/// The copies the main device keeps of tabs other devices run: one each, the newest whole one.
enum TabShips {
    struct Ship: Codable, Equatable {
        var epoch: Int, at: Int64, device: String
        var tab: String, work: String?
        var key: String?, remote: String?
        var running: Bool
    }
    private struct Open { var move: String, epoch: Int, at: Int64, device: String }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var open: [String: Open] = [:]
    /// Tests act at a moment two requests can meet in.
    enum Moment { case keeping, removed, takingOver }
    nonisolated(unsafe) static var at: ((Moment, UUID) -> Void)?

    private static func folder(_ host: ClusterHost, _ tab: String) -> URL { host.folder.appendingPathComponent("shipped/\(tab)") }

    static func load(_ id: UUID, host: ClusterHost) -> Ship? {
        try? PrivateFile.read(Ship.self, from: folder(host, id.uuidString).appendingPathComponent("ship.json"))
    }

    /// The tab is home, closed, or private now.
    static func remove(_ id: UUID, host: ClusterHost, relay: ClusterRelay = .shared) {
        let left = lock.withLock { () -> Open? in
            try? FileManager.default.removeItem(at: folder(host, id.uuidString))
            return open.removeValue(forKey: id.uuidString)
        }
        at?(.removed, id)
        if let left { relay.endTransfer(left.move) }
    }

    /// Puts a copy where a move's files lie, for `stage`.
    static func lay(_ id: UUID, _ ship: Ship, move: String, host: ClusterHost) throws {
        try lock.withLock {
            guard load(id, host: host) == ship else { throw ClusterError(code: "changed", message: "A newer copy arrived.", status: 409) }
            let to = ClusterRunner.file(move, "tab").deletingLastPathComponent()
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for part in ["tab"] + (ship.work == nil ? [] : ["work"]) { try FileManager.default.copyItem(at: folder(host, id.uuidString).appendingPathComponent(part), to: to.appendingPathComponent(part)) }
        }
    }

    /// The tab turned private on its device. What it left here when it moved goes too, as `ChatSession.deleteTranscript` does for a tab that runs here.
    static func scrub(_ id: UUID) throws {
        // On its way here, or not closed here yet: asked again later.
        let runner = ClusterRunner.shared, state = runner.state
        guard state.staged[id.uuidString] == nil, state.left[id.uuidString] != nil else { throw ClusterError(code: "moving", message: "This tab is still moving.", status: 409) }
        try erase(id)
    }

    /// What this device has of the tab's conversation.
    static func erase(_ id: UUID) throws {
        RemoteSSEBroker.shared.disconnectAndClear(sessionID: id)
        StateStore.shared.waitForTranscriptSaves(of: id)
        try StateStore.shared.deleteSession(id)
        SessionOutputFolders.shared.remove(id)
        // Its rules stay, for the day it comes home; its name and last result go.
        let d = UserDefaults.standard, settings = "sessionTab-\(id.uuidString)"
        if var own = d.dictionary(forKey: settings) { own["customTitle"] = nil; d.set(own, forKey: settings) }
        d.removeObject(forKey: TabDefaults.lastRunOutcome(id))
        let fm = FileManager.default
        for file in [SessionManager.chatsDir.appendingPathComponent("\(id.uuidString).json"), RunJournal.defaultDirectory.appendingPathComponent("\(id.uuidString).jsonl")]
            + TabBundle.attachmentFolders.map({ CantripPaths.cache($0).appendingPathComponent(id.uuidString) }) where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
        Task { @MainActor in TabMoves.shared.turnedPrivate(id) }
    }

    /// `POST /cluster/v1/relay/ship`, from the device that runs the tab under its newest epoch.
    static func handle(_ host: ClusterHost, relay: ClusterRelay, device: String, _ json: [String: Any], now: Int64) throws -> [String: Any] {
        guard let tab = json["id"] as? String, let id = UUID(uuidString: tab), id.uuidString == tab, let epoch = json["epoch"] as? Int else { throw ClusterError(code: "bad-request", message: "Malformed copy.") }
        func check() throws { try host.withKernel { try $0.checkSession(tab, deviceId: device, epoch: epoch) } }
        try check()
        switch json["op"] as? String {
        case "begin":
            let free = (try? FileManager.default.attributesOfFileSystem(forPath: host.folder.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
            guard free > ClusterWorkspace.freeSpaceFloor else { throw ClusterError(code: "disk", message: "The main device is low on disk space, so it keeps no copy.", status: 507) }
            let new = Open(move: UUID().uuidString, epoch: epoch, at: now, device: device)
            let old = lock.withLock { () -> Open? in defer { open[tab] = new }; return open[tab] }
            if let old { relay.endTransfer(old.move) }
            relay.beginTransfer(new.move, writer: device, reader: "")
            // What the copy may leave out: what the folder it comes back to has.
            let root = ClusterRunner.shared.state.left[tab]?.files?.root
            return ["move": new.move, "have": root.map(ClusterWorkspace.commits) ?? [String](), "name": host.withKernel { $0.device(device)?.name ?? device } ?? device]
        case "commit":
            guard let hash = json["tab"] as? String, let mine = lock.withLock({ open[tab] }), mine.move == json["move"] as? String, mine.device == device, mine.epoch == epoch else {
                throw ClusterError(code: "no-transfer", message: "That copy was given up.", status: 409)
            }
            defer {
                lock.withLock { if open[tab]?.move == mine.move { open[tab] = nil } }
                relay.endTransfer(mine.move)
            }
            let ship = Ship(epoch: epoch, at: mine.at, device: device, tab: hash, work: json["work"] as? String, key: json["key"] as? String, remote: json["remote"] as? String, running: json["running"] as? Bool == true)
            for (part, hash) in [("tab", ship.tab), ("work", ship.work)] {
                if let hash, try ClusterRunner.hash(ClusterRunner.file(mine.move, part)) != hash { throw ClusterError(code: "damaged", message: "The copy didn't arrive whole.", status: 409) }
            }
            at?(.keeping, id)
            try lock.withLock {
                // Given up while its files were read: the tab acted on something private, turned private, or sent a newer one.
                guard open[tab]?.move == mine.move else { throw ClusterError(code: "no-transfer", message: "That copy was given up.", status: 409) }
                try check() // Taken over meanwhile: the copy the tab went on from stays.
                let fm = FileManager.default, to = folder(host, tab), new = to.appendingPathExtension("new")
                try? fm.removeItem(at: new)
                try fm.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for part in ["tab"] + (ship.work == nil ? [] : ["work"]) { try fm.moveItem(at: ClusterRunner.file(mine.move, part), to: new.appendingPathComponent(part)) }
                try PrivateFile.write(ship, to: new.appendingPathComponent("ship.json"))
                try? fm.removeItem(at: to)
                try fm.moveItem(at: new, to: to)
            }
            return [:]
        case "drop":
            remove(id, host: host, relay: relay)
            if json["private"] as? Bool == true { try scrub(id) }
            return [:]
        default: throw ClusterError(code: "bad-request", message: "Malformed copy.")
        }
    }
}
#else
enum TabShipper {
    static func progressed(_ id: UUID, now: Bool = false) {}
    static func turnedPrivate(_ id: UUID, _ on: Bool) {}
}
#endif
