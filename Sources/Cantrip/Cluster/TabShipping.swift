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

    /// This device coordinates and has a standby, which gets a copy of its own tabs too.
    nonisolated(unsafe) private static var own = false
    private static let ownLock = NSLock()
    static var copiesOwn: Bool { ownLock.withLock { own } }

    static func copyOwn(_ on: Bool) {
        guard ownLock.withLock({ () -> Bool in defer { own = on }; return own != on }), on else { return }
        Task { @MainActor in
            for s in shared.runner.manager()?.sessions ?? [] where !StateStore.isExcludedSession(s.id) { progressed(s.id, now: true) }
        }
    }

    /// Another device coordinates now: what the last one had doesn't count.
    func again() {
        lock.withLock { for id in tabs.keys { tabs[id]?.sent = nil } }
        for id in runner.state.hosted.keys.compactMap(UUID.init(uuidString:)) { Self.progressed(id, now: true) }
    }

    /// Someone closed one of this device's own tabs.
    static func closed(_ id: UUID) {
        guard copiesOwn, !TabPlacements.isGuest(id) else { return }
        let host = ClusterRelay.shared.host
        _ = host.withKernel { k in if k.sessions(on: k.coordinatorId ?? "").contains(where: { $0.id == id.uuidString }) { try? k.setSessionClosed(id.uuidString, true) } }
        TabShips.remove(id, host: host)
    }

    /// Called for every turn and step of every tab: only one run for the cluster, or one the standby keeps, goes further.
    static func progressed(_ id: UUID, now: Bool = false) {
        guard TabPlacements.isGuest(id) || (copiesOwn && !StateStore.isExcludedSession(id)) else { return }
        shared.lock.withLock {
            shared.tabs[id, default: Tab()].due = true
            if now { shared.tabs[id]?.next = .distantPast }
        }
        shared.pump()
    }

    /// The Private switch: what the main device has of the tab goes, also when that is off or this device restarts first.
    /// Switched off again before that was heard, it still goes; the tab itself is no longer private.
    static func turnedPrivate(_ id: UUID, _ on: Bool) {
        guard TabPlacements.isGuest(id) else {
            if on, copiesOwn {
                let host = ClusterRelay.shared.host
                _ = host.withKernel { k in if k.sessions(on: k.coordinatorId ?? "").contains(where: { $0.id == id.uuidString }) { try? k.setSessionClosed(id.uuidString, true) } }
                TabShips.remove(id, host: host)
            }
            return progressed(id, now: true)
        }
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
        // Told to hurry while this copy was on its way. The next attempt sets a time again, so this can't go round.
        let hurry = lock.withLock { () -> Bool in
            tabs[id]?.task = nil
            if again { tabs[id]?.due = true }
            // A large project takes at most a tenth of the time.
            if tabs[id]?.next != .distantPast { tabs[id]?.next = began.addingTimeInterval(max(everySeconds, 10 * Date().timeIntervalSince(began))) }
            return tabs[id]?.next == .distantPast
        }
        if !again || hurry { pump() }
    }

    private func ask(_ body: [String: Any], seconds: Double = 90) async throws -> [String: Any] {
        let reply = try await link.post("relay/ship", body, timeout: seconds)
        guard reply.status == 200 else { throw ClusterError(code: reply.json["code"] as? String ?? "failed", message: reply.json["error"] as? String ?? "", status: reply.status) }
        return reply.json
    }

    private func ship(_ id: UUID) async throws {
        let key = id.uuidString
        guard !runner.isStill(id) else { return }
        guard let epoch = runner.state.hosted[key]?.epoch else { return try await shipOwn(id) }
        let found = await MainActor.run { () -> (ChatSession, TabBundle.Head, String, Bool, String?, Bool, Bool)? in
            guard let s = runner.manager()?.sessions.first(where: { $0.id == id }) else { return nil }
            let isPrivate = s.isPrivate || s.isLocalPrivate || StateStore.isExcludedSession(s.id)
            return (s, TabBundle.Head(s), AppSettings.shared.claudeWorkdir, isPrivate, TabPin.quick(s), s.isStreaming || (!s.queued.isEmpty && !s.queuePaused), ClusterRunner.readsPrivateNow(s))
        }
        guard let (session, head, standard, isPrivate, pinned, running, reading) = found else { return }
        if runner.state.hosted[key]?.owesRemoval != nil {
            if link.loses("drop", false) { throw ClusterError(code: "lost", message: "") }
            _ = try await ask(["op": "drop", "id": key, "epoch": epoch, "private": true])
            lock.withLock { tabs[id]?.dropped = true; tabs[id]?.sent = nil }
            try runner.change { $0.hosted[key]?.owesRemoval = nil }
            Log.write("cluster-ship: \(key.prefix(8)) is private; the main device has nothing of it any more")
        }
        if let pinned {
            guard lock.withLock({ tabs[id]?.dropped != true }) else { return }
            var body: [String: Any] = ["op": "drop", "id": key, "epoch": epoch]
            if !isPrivate { body["pin"] = pinned }
            _ = try await ask(body)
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

extension TabShipper {
    /// A tab this device runs itself, for its standby. The same rules decide what may leave; tabs
    /// pinned to this device (private/homelab tools, active child tabs, Watch Voice, pre-Dec-13
    /// history, or non-repository folders) are still claimed in the kernel and advertised by
    /// placement metadata without ever shipping their conversation or workspace.
    private func shipOwn(_ id: UUID) async throws {
        let host = ClusterRelay.shared.host, key = id.uuidString
        guard Self.copiesOwn, TabPlacements.away(id) == nil, TabPlacements.movingTo(id) == nil else { return }
        let found = await MainActor.run { () -> (ChatSession, TabBundle.Head, String, Bool, Bool, String?, Bool, Bool, [String: Any])? in
            guard let manager = runner.manager(), let index = manager.sessions.firstIndex(where: { $0.id == id }) else { return nil }
            let s = manager.sessions[index]
            let isReserved = SessionManager.isCantripHomeReserved(s)
            let isPrivate = s.isPrivate || s.isLocalPrivate || StateStore.isExcludedSession(s.id)
            var place: [String: Any] = ["index": index, "row": RemoteControlServer.activeServer?.snapshotFields(s, includeMessages: false, stepSummaries: true, reasoningSummaries: true) ?? [:]]
            place["sectionID"] = s.tabMetadata.sectionID?.uuidString
            place["known"] = ([s.isStreaming || s.isParkedForMove ? s.currentRunPrompt : nil].compactMap { $0 } + s.queued.map(\.text)).map(TabBundle.fingerprint)
            return (s, TabBundle.Head(s), AppSettings.shared.claudeWorkdir, isReserved, isPrivate, TabPin.quick(s), s.isStreaming || (!s.queued.isEmpty && !s.queuePaused), ClusterRunner.readsPrivateNow(s), place)
        }
        guard let (session, head, standard, isReserved, isPrivate, pinned, running, reading, listed) = found else { return }
        if isReserved { return }
        if isPrivate {
            if TabShips.load(id, host: host) != nil || TabShips.loadPin(id, host: host) != nil { TabShips.remove(id, host: host) }
            return
        }
        func recordPin(_ reason: String, me: String, epoch: Int) throws {
            var place = listed
            var row = place["row"] as? [String: Any] ?? [:]
            row["devicePin"] = reason
            place["row"] = row
            try TabShips.keepPin(.init(epoch: epoch, device: me, reason: reason), id, place: place, host: host)
        }
        if let pinned {
            guard let (me, epoch) = try host.withKernel({ k -> (String, Int) in
                try k.claimOwn(key)
                let me = k.coordinatorId ?? ""
                return (me, k.session(key).epoch)
            }) else { return }
            try recordPin(pinned, me: me, epoch: epoch)
            return
        }
        guard !reading else { throw ClusterError(code: "busy", message: "", status: 409) }
        guard let (me, name, epoch) = try host.withKernel({ k -> (String, String, Int) in
            try k.claimOwn(key)
            let me = k.coordinatorId ?? ""
            return (me, k.device(me)?.name ?? me, k.session(key).epoch)
        }) else { return }
        let at = Int64(Date().timeIntervalSince1970 * 1000), move = UUID().uuidString
        defer { try? FileManager.default.removeItem(at: ClusterRunner.file(move, "tab").deletingLastPathComponent()) }
        let packed: ClusterRunner.Packed
        do { packed = try await runner.pack(session, head, move: move, have: ClusterWorkspace.published(head.workdir), device: name, standard: standard) } catch {
            // It may not leave any more, so neither may what was taken before; keep its placement recorded so failover still advertises it.
            if let e = error as? ClusterError, ["pinned", "not-repository"].contains(e.code) {
                try? recordPin(e.message, me: me, epoch: epoch)
                return
            }
            throw error
        }
        var place = listed
        place["project"] = packed.left?.work.key
        let hashes = Dictionary(uniqueKeysWithValues: packed.hashes)
        let ship = TabShips.Ship(epoch: epoch, at: at, device: me, tab: hashes["tab"] ?? "", work: hashes["work"], key: packed.left?.work.key, remote: packed.left?.work.remote, running: running)
        if let latePin = await MainActor.run(body: { () -> (isPrivate: Bool, reason: String)? in
            guard let reason = TabPin.quick(session) else { return nil }
            return (session.isPrivate || session.isLocalPrivate || StateStore.isExcludedSession(session.id), reason)
        }) {
            if latePin.isPrivate { TabShips.remove(id, host: host) } else { try? recordPin(latePin.reason, me: me, epoch: epoch) }
            return
        }
        try TabShips.keepOwn(ship, id, move: move, place: place, host: host) {
            guard TabPin.reason(id) == nil, !StateStore.shared.isRevoked(id) else { throw ClusterError(code: "stale-session", message: "", status: 409) }
            guard try host.withKernel({ try $0.checkSession(key, deviceId: me, epoch: epoch) }) != nil else { throw ClusterHost.noCluster }
        }
    }
}

/// The copies the main device keeps of tabs other devices run: one each, the newest whole one.
enum TabShips {
    struct Ship: Codable, Equatable {
        var epoch: Int, at: Int64, device: String
        var tab: String, work: String?
        var key: String?, remote: String?
        var running: Bool
        var parts: [(String, String)] { [("tab", tab)] + (work.map { [("work", $0)] } ?? []) }
    }
    /// Placement-only record for a tab pinned to its device (no conversation or workspace copy).
    struct Pin: Codable, Equatable {
        var epoch: Int, device: String, reason: String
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

    static func loadPin(_ id: UUID, host: ClusterHost) -> Pin? {
        try? PrivateFile.read(Pin.self, from: folder(host, id.uuidString).appendingPathComponent("pin.json"))
    }

    /// The copy a tab may go on from: the one its last device sent while the tab was its own.
    static func load(_ id: UUID, of at: SessionPlacement, host: ClusterHost) -> Ship? {
        load(id, host: host).flatMap { $0.epoch == at.epoch && $0.device == at.deviceId ? $0 : nil }
    }

    /// Replaces the copy as one step.
    private static func keep(_ ship: Ship, _ tab: String, move: String, place: [String: Any]? = nil, _ host: ClusterHost) throws {
        let fm = FileManager.default, to = folder(host, tab), new = to.appendingPathExtension("new")
        try? fm.removeItem(at: new)
        try fm.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (part, _) in ship.parts { try fm.moveItem(at: ClusterRunner.file(move, part), to: new.appendingPathComponent(part)) }
        try PrivateFile.write(ship, to: new.appendingPathComponent("ship.json"))
        if let place { try PrivateFile.write(try JSONSerialization.data(withJSONObject: place), to: new.appendingPathComponent("place.json")) }
        try? fm.removeItem(at: to)
        try fm.moveItem(at: new, to: to)
    }

    // MARK: For the standby

    /// A copy of a tab the main device runs itself. `check` runs as the copy is replaced.
    static func keepOwn(_ ship: Ship, _ id: UUID, move: String, place: [String: Any], host: ClusterHost, check: () throws -> Void) throws {
        try lock.withLock {
            try check()
            try keep(ship, id.uuidString, move: move, place: place, host)
        }
        StandbyFeed.shared.changed(host)
    }

    /// Records placement metadata for a tab pinned to this device without keeping any copy of its
    /// conversation or workspace. Any earlier shipped copy is removed in the same atomic swap.
    static func keepPin(_ pin: Pin, _ id: UUID, place: [String: Any], host: ClusterHost, relay: ClusterRelay = .shared) throws {
        let tab = id.uuidString
        let left = try lock.withLock { () -> Open? in
            let fm = FileManager.default, to = folder(host, tab), new = to.appendingPathExtension("new")
            try? fm.removeItem(at: new)
            try fm.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateFile.write(pin, to: new.appendingPathComponent("pin.json"))
            try PrivateFile.write(try JSONSerialization.data(withJSONObject: place), to: new.appendingPathComponent("place.json"))
            try? fm.removeItem(at: to)
            try fm.moveItem(at: new, to: to)
            return open.removeValue(forKey: tab)
        }
        at?(.removed, id)
        if let left { relay.endTransfer(left.move) }
        StandbyFeed.shared.changed(host)
    }

    static func ship(_ json: Any?) -> Ship? {
        guard let json, JSONSerialization.isValidJSONObject(json), let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(Ship.self, from: data)
    }

    static func pin(_ json: Any?) -> Pin? {
        guard let json, JSONSerialization.isValidJSONObject(json), let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? JSONDecoder().decode(Pin.self, from: data)
    }

    private static func json(_ url: URL) -> [String: Any]? { (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] }

    /// Every copy (or pinned-tab placement) here, with the tab's place in the list.
    static func manifest(_ host: ClusterHost) -> [String: Any] {
        let base = host.folder.appendingPathComponent("shipped")
        let placed = json(host.folder.appendingPathComponent("placed.json")) ?? [:]
        return lock.withLock {
            var out: [String: Any] = [:]
            for id in (try? FileManager.default.contentsOfDirectory(atPath: base.path)) ?? [] where UUID(uuidString: id) != nil {
                let place = placed[id] ?? json(base.appendingPathComponent("\(id)/place.json")) ?? [String: Any]()
                if let ship = json(base.appendingPathComponent("\(id)/ship.json")) {
                    out[id] = ["ship": ship, "place": place]
                } else if let pin = json(base.appendingPathComponent("\(id)/pin.json")) {
                    out[id] = ["pin": pin, "place": place]
                }
            }
            return out
        }
    }

    /// Moves with the copies, pinned placements and the tabs' names, not with every word of a reply.
    static func digest(_ all: [String: Any]) -> String {
        ClusterCrypto.hashHex(all.compactMap { id, item -> String? in
            guard let item = item as? [String: Any] else { return nil }
            let place = item["place"] as? [String: Any]
            let row = place?["row"] as? [String: Any]
            if let s = ship(item["ship"]) {
                return "\(id)|\(s.device)|\(s.epoch)|\(s.at)|\(s.tab)|\(row?["title"] ?? "")|\(row?["customTitle"] ?? "")"
            }
            if let p = pin(item["pin"]) {
                return "\(id)|pin|\(p.device)|\(p.epoch)|\(p.reason)|\(row?["title"] ?? "")|\(row?["customTitle"] ?? "")|\(place?["sectionID"] ?? "")|\(place?["index"] ?? "")"
            }
            return nil
        }.sorted().joined(separator: "\n"))
    }

    static func read(_ id: UUID, part: String, hash: String, index: Int, host: ClusterHost) throws -> (data: Data, end: Bool) {
        try lock.withLock {
            guard let ship = load(id, host: host), ship.parts.contains(where: { $0 == (part, hash) }) else { throw ClusterError(code: "no-copy", message: "That copy was replaced.", status: 404) }
            let handle = try FileHandle(forReadingFrom: folder(host, id.uuidString).appendingPathComponent(part))
            defer { try? handle.close() }
            let size = try handle.seekToEnd(), offset = UInt64(index * ClusterRelay.chunk)
            guard offset < size || index == 0 else { return (Data(), true) }
            try handle.seek(toOffset: offset)
            let data = try handle.read(upToCount: ClusterRelay.chunk) ?? Data()
            return (data, offset + UInt64(data.count) >= size)
        }
    }

    /// The standby takes over: the copies it kept are the main device's now, and so is the list of tabs others run.
    static func adopt(from: URL, _ known: [String: Any], me: String, host: ClusterHost) throws {
        let fm = FileManager.default, base = host.folder.appendingPathComponent("shipped")
        try lock.withLock {
            try? fm.removeItem(at: base)
            try fm.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var placed: [String: Any] = [:]
            for (id, item) in known {
                guard UUID(uuidString: id)?.uuidString == id, let item = item as? [String: Any] else { continue }
                if let ship = ship(item["ship"]), ship.device != me {
                    placed[id] = item["place"]
                    let copy = from.appendingPathComponent(id)
                    if fm.fileExists(atPath: copy.path) { try fm.copyItem(at: copy, to: base.appendingPathComponent(id)) }
                } else if let pin = pin(item["pin"]), pin.device != me {
                    placed[id] = item["place"]
                    let to = base.appendingPathComponent(id)
                    try fm.createDirectory(at: to, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try PrivateFile.write(pin, to: to.appendingPathComponent("pin.json"))
                    if let place = item["place"], JSONSerialization.isValidJSONObject(place) {
                        try PrivateFile.write(try JSONSerialization.data(withJSONObject: place), to: to.appendingPathComponent("place.json"))
                    }
                }
            }
            try PrivateFile.write(try JSONSerialization.data(withJSONObject: placed), to: host.folder.appendingPathComponent("placed.json"))
        }
    }

    /// This device coordinates no more: it keeps nobody's copies.
    static func removeAll(host: ClusterHost) {
        lock.withLock { try? FileManager.default.removeItem(at: host.folder.appendingPathComponent("shipped")) }
    }

    /// The tab is home, closed, or private now.
    static func remove(_ id: UUID, host: ClusterHost, relay: ClusterRelay = .shared) {
        let left = lock.withLock { () -> Open? in
            try? FileManager.default.removeItem(at: folder(host, id.uuidString))
            return open.removeValue(forKey: id.uuidString)
        }
        at?(.removed, id)
        if let left { relay.endTransfer(left.move) }
        StandbyFeed.shared.changed(host)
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
        func check() throws { guard try host.withKernel({ try $0.checkSession(tab, deviceId: device, epoch: epoch) }) != nil else { throw ClusterHost.noCluster } }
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
            // A standby may have to go on from it, and that one has only what is on the project's remote.
            return ["move": new.move, "have": root.map(TabShipper.copiesOwn ? ClusterWorkspace.published : ClusterWorkspace.commits) ?? [String](), "name": host.withKernel { $0.device(device)?.name ?? device } ?? device]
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
                try keep(ship, tab, move: mine.move, host)
            }
            StandbyFeed.shared.changed(host)
            return [:]
        case "drop":
            if json["private"] as? Bool == true {
                remove(id, host: host, relay: relay)
                try scrub(id)
            } else if let reason = json["pin"] as? String, !reason.isEmpty {
                let placed = self.json(host.folder.appendingPathComponent("placed.json"))?[tab] as? [String: Any]
                var place = placed ?? self.json(folder(host, tab).appendingPathComponent("place.json")) ?? [:]
                var row = place["row"] as? [String: Any] ?? [:]
                row["devicePin"] = reason
                place["row"] = row
                try keepPin(.init(epoch: epoch, device: device, reason: reason), id, place: place, host: host, relay: relay)
            } else {
                remove(id, host: host, relay: relay)
            }
            return [:]
        default: throw ClusterError(code: "bad-request", message: "Malformed copy.")
        }
    }
}
#else
enum TabShipper {
    static func progressed(_ id: UUID, now: Bool = false) {}
    static func turnedPrivate(_ id: UUID, _ on: Bool) {}
    static func closed(_ id: UUID) {}
}
#endif
