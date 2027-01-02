import CryptoKit
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// Which copy a new main device opens: its own, unless another device that kept one has a newer one, or this one has
/// none that is whole. That device brings it here itself, so a storage-only member needs no way in.
final class HomeCopyRescue: @unchecked Sendable {
    let host: ClusterHost
    /// The other devices that keep a copy, without the one that is gone.
    private let expected: Set<String>
    private let lock = NSLock()
    private var own: HomeCopyObjects, given: HomeCopyObjects?, announced: [Int: HomeCopy.Record] = [:]
    private var refused: Set<String> = []
    private var heard: Set<String> = [], giver: (id: String, at: Date)?
    private let began = Date()
    /// How long it waits for the others to say what they have.
    var waitSeconds = 12.0

    init(_ host: ClusterHost, expected: Set<String>) {
        (self.host, self.expected) = (host, expected)
        own = HomeCopyObjects(HomeCopyReceiver.folder(host))
    }

    private var folder: URL { host.folder.appendingPathComponent("home-copy.given") }

    /// The copy to open, once it is known that nobody has a newer one. Nil: wait on.
    func ready() -> HomeCopyObjects? {
        lock.withLock {
            if let g = giver, Date().timeIntervalSince(g.at) > 60 { giver = nil } // It went away in the middle.
            guard giver == nil, own.report?.whole == true, heard.isSuperset(of: expected) || Date().timeIntervalSince(began) > waitSeconds else { return nil }
            return own
        }
    }

    /// Whether `device` should bring what it has.
    func wants(_ device: String, _ has: HomeCopy.Report?) -> Bool {
        lock.withLock {
            heard.insert(device)
            guard let has, !refused.contains(device), has.isNewer(than: own.report), giver == nil || giver?.id == device else { return false }
            giver = (device, Date())
            return true
        }
    }

    func take(_ device: String, _ path: [String], _ json: [String: Any]) throws -> [String: Any] {
        func bad() -> ClusterError { ClusterError(code: "bad-request", message: "Malformed request.") }
        return try lock.withLock {
            guard giver?.id == device else { throw ClusterError(code: "not-wanted", message: "Another device's copy is taken.", status: 409) }
            giver?.at = Date()
            if path.isEmpty {
                guard let m = json["meta"], let o = json["objects"], let meta = try? JSONDecoder().decode(HomeCopy.Meta.self, from: JSONSerialization.data(withJSONObject: m)),
                      let all = try? JSONDecoder().decode([HomeCopy.Record].self, from: JSONSerialization.data(withJSONObject: o)) else { throw bad() }
                // A full host of this cluster began it, and this device can open it: a storage-only member can make neither true.
                guard let by = host.withKernel({ k in k.device(meta.by).flatMap { $0.tier == .member && $0.state != .removed ? $0.publicKey : nil } }) ?? nil, meta.isSigned(by),
                      let me = host.withKernel({ $0.coordinatorId ?? "" }), let key = HomeCopy.openKey(meta, me, try host.deviceKey()) else {
                    (giver, _) = (nil, refused.insert(device))
                    throw ClusterError(code: "bad-signature", message: "That copy isn't from a main device of this cluster.", status: 403)
                }
                if given?.meta != meta {
                    let fresh = HomeCopyObjects(folder)
                    if fresh.meta != meta { try fresh.begin(meta) }
                    given = fresh
                }
                announced = Dictionary(all.map { ($0.n, $0) }) { a, _ in a }
                let missing = all.filter { r in ((try? FileManager.default.attributesOfItem(atPath: given!.file(r.n).path)[.size]) as? NSNumber)?.intValue != r.size }.map(\.n)
                guard missing.isEmpty else { return ["missing": Array(missing.sorted().prefix(200))] }
                for r in all.sorted(by: { $0.n < $1.n }) where given!.records[r.n] == nil { try given!.note(r) }
                giver = nil
                // This device's own copy goes only for one that opens, to the last object, and lacks nothing.
                let whole = (try? given!.verify(key)) ?? nil
                guard let whole, whole || own.report?.whole != true, given!.report?.isNewer(than: own.report) == true else {
                    refused.insert(device)
                    (given, announced) = (nil, [:])
                    try? FileManager.default.removeItem(at: folder)
                    throw ClusterError(code: "damaged", message: "That copy isn't whole.", status: 409)
                }
                if !whole { Log.write("home-copy: the only copy lacks a part") }
                try? FileManager.default.removeItem(at: HomeCopyReceiver.folder(host))
                try FileManager.default.moveItem(at: folder, to: HomeCopyReceiver.folder(host))
                (own, given, announced) = (HomeCopyObjects(HomeCopyReceiver.folder(host)), nil, [:])
                Log.write("home-copy: \(device) had a newer copy, which is here now")
                return ["missing": [Int]()]
            }
            guard path.count == 2, let n = Int(path[0]), let index = Int(path[1]), let r = announced[n], let given, let data = (json["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { throw bad() }
            let part = given.folder.appendingPathComponent("part"), so = index == 0 ? 0 : ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.intValue ?? 0
            guard so == index * HomeCopy.chunk, so + data.count <= r.size else { throw bad() }
            if index == 0 { try PrivateFile.write(data, to: part) } else {
                let handle = try FileHandle(forWritingTo: part)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
            if json["end"] as? Bool == true {
                guard HomeCopy.hash(try Data(contentsOf: part)) == r.hash else { throw ClusterError(code: "damaged", message: "A part didn't arrive whole.", status: 409) }
                try? FileManager.default.removeItem(at: given.file(n))
                try FileManager.default.moveItem(at: part, to: given.file(n))
            }
            return [:]
        }
    }
}

/// Opens a copy and makes it this device's Home. Every step can be done again after a power cut: the sealed copy goes
/// only when the next log is whole.
enum HomeCopyOpening {
    static let home: Set<String> = [ChatSession.cantripHomeID.uuidString, ChatSession.familiarID.uuidString, ChatSession.cantripHomeBackgroundID.uuidString]
    /// Home's own tables, which the copy replaces as a whole.
    static let whole = ["tasks", "workspace_records", "artifacts", "handoffs", "background_runs", "background_jobs"]

    /// The copy in the clear, in a folder of its own that only this user can read. The memory goes to its place at once.
    static func stage(_ objects: HomeCopyObjects, _ host: ClusterHost, memory: URL, in folder: URL) throws {
        guard let meta = objects.meta, let me = host.withKernel({ $0.coordinatorId ?? "" }), let key = HomeCopy.openKey(meta, me, try host.deviceKey()) else {
            throw ClusterError(code: "sealed", message: "This device has no key to Home's copy.", status: 409)
        }
        let fm = FileManager.default
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = try StateDatabase(url: folder.appendingPathComponent("state.sqlite"))
        defer { db.close() }
        try db.execute("PRAGMA foreign_keys=OFF") // Rows come in the order they changed.
        let notes = HomeCopyMemory(memory, cluster: host.folder)
        var kept: Set<String> = []
        for r in objects.after(0, most: .max) {
            switch try HomeCopy.open(Data(contentsOf: objects.file(r.n)), r, log: meta.log, key: key) {
            case .rows(let data): try HomeCopyRows.apply(data, to: db)
            case .file(let path, _, let modified, let data):
                if path.hasPrefix("memory/") { try notes.write(path, data, modified: modified); kept.insert(path); continue }
                try PrivateFile.write(data, to: folder.appendingPathComponent(path))
            case .gone(let path):
                if path.hasPrefix("memory/") { try notes.remove(path); kept.remove(path) } else { try? fm.removeItem(at: folder.appendingPathComponent(path)) }
            }
        }
        try notes.finish(kept)
    }

    /// Home's conversations and lists of the copy replace the ones here; every other conversation comes along unless this
    /// device has it as new or has it open. What only this device had in a replaced one becomes a conversation of its own.
    static func merge(_ folder: URL, into store: StateStore, open: Set<UUID>, name: String, aside: URL) throws {
        let db = store.database, fm = FileManager.default
        store.waitForTranscriptSaves()
        store.flushAllStreamedText()
        try db.run("ATTACH DATABASE ? AS copy", [.text(folder.appendingPathComponent("state.sqlite").path)])
        defer { try? db.execute("DETACH DATABASE copy") }
        var old: [String: [[String: Any]]] = [:]
        for t in whole { try db.query("SELECT * FROM main.\(t)") { old[t, default: []].append(HomeCopyRows.row($0)) } }
        if !old.isEmpty { try PrivateFile.write(try JSONSerialization.data(withJSONObject: old), to: aside.appendingPathComponent("lists.json")) }
        var blobs: [String] = []
        let blobFolder = folder.appendingPathComponent("blobs")
        for url in (try? fm.contentsOfDirectory(at: blobFolder, includingPropertiesForKeys: nil)) ?? [] { blobs.append(url.lastPathComponent) }
        var sessions: [(id: String, own: Bool, updated: Double)] = []
        try db.query("SELECT id, specialist_agent_id IS NOT NULL, updated_at FROM copy.sessions") {
            let id = StateDatabase.columnText($0, 0)
            sessions.append((id, home.contains(id) || StateDatabase.columnInt64($0, 1) != 0, StateDatabase.columnOptionalDouble($0, 2) ?? 0))
        }
        try db.inTransaction {
            for hash in blobs {
                let data = try Data(contentsOf: blobFolder.appendingPathComponent(hash))
                guard try db.storeBlob(data, mimeType: "application/json") == hash else { throw ClusterError(code: "damaged", message: "A part of Home's copy is damaged.", status: 409) }
            }
            for t in whole.reversed() { try db.execute("DELETE FROM main.\(t)") }
            for t in whole { try db.execute("INSERT INTO main.\(t) SELECT * FROM copy.\(t)") }
            for s in sessions {
                guard let id = UUID(uuidString: s.id), !StateStore.isExcludedSession(id) else { continue }
                var here: (updated: Double, seq: Int64)?
                try db.query("SELECT updated_at, last_seq FROM main.sessions WHERE id = ?", [.text(s.id)]) { here = (StateDatabase.columnOptionalDouble($0, 0) ?? 0, StateDatabase.columnInt64($0, 1)) }
                if !s.own, open.contains(id) || here.map({ $0.updated >= s.updated }) == true { continue }
                if s.own { try keepOwn(s.id, db, name) }
                for t in ["messages_fts", "messages", "session_events"] { try db.run("DELETE FROM main.\(t) WHERE session_id = ?", [.text(s.id)]) }
                try db.run("INSERT OR REPLACE INTO main.sessions SELECT * FROM copy.sessions WHERE id = ?", [.text(s.id)])
                try db.run("INSERT OR REPLACE INTO main.messages SELECT * FROM copy.messages WHERE session_id = ?", [.text(s.id)])
                try db.run("INSERT OR REPLACE INTO main.session_events SELECT * FROM copy.session_events WHERE session_id = ?", [.text(s.id)])
                try index(s.id, db)
                // Its events were numbered further than the copy knows, and an app must never see a number twice.
                try db.run("UPDATE main.sessions SET last_seq = MAX(last_seq, ?) + 100000 WHERE id = ?", [.int64(here?.seq ?? 0), .text(s.id)])
            }
            try db.execute("INSERT OR REPLACE INTO main.idempotency_keys SELECT * FROM copy.idempotency_keys")
        }
        // Their search index goes with the lists.
        try store.saveTasks(try store.loadTasks())
        try store.saveHandoffs(try store.loadHandoffs())
        store.activityLock.withLock { store.activityCache = [:] }
    }

    private static func index(_ session: String, _ db: StateDatabase) throws {
        try db.run("""
            INSERT INTO main.messages_fts(body, author, session_id, message_id, role, created_at)
            SELECT text, COALESCE(author, ''), session_id, id, role, COALESCE(created_at, updated_at) FROM main.messages WHERE session_id = ? AND role != 'freshStart' AND TRIM(text) != ''
            """, [.text(session)])
    }

    private static func keepOwn(_ session: String, _ db: StateDatabase, _ name: String) throws {
        let mine = "session_id = ? AND id NOT IN (SELECT id FROM copy.messages)"
        var count: Int64 = 0
        try db.query("SELECT COUNT(*) FROM main.messages WHERE \(mine) AND TRIM(text) != ''", [.text(session)]) { count = StateDatabase.columnInt64($0, 0) }
        guard count > 0 else { return }
        let id = UUID().uuidString, now = Date()
        try db.run("INSERT INTO main.sessions(id, title, created_at, updated_at) VALUES (?, ?, ?, ?)",
                   [.text(id), .text("Home on \(name) until \(now.formatted(date: .abbreviated, time: .shortened))"), .double(now.timeIntervalSince1970), .double(now.timeIntervalSince1970)])
        try db.run("UPDATE main.messages SET session_id = ? WHERE \(mine)", [.text(id), .text(session)])
        try index(id, db)
    }

    /// Home's folder: what the copy has takes its place, and what differed here goes aside.
    static func files(_ folder: URL, home: URL, aside: URL) throws {
        let fm = FileManager.default, new = HomeCopySource.list(folder.appendingPathComponent("home"), "home")
        let upcoming = UpcomingStore(url: home.appendingPathComponent("upcoming.json")), mine = upcoming.load()
        for (path, url) in HomeCopySource.list(home, "home", skipping: HomeCopy.skipped) {
            if let there = new[path], (try? Data(contentsOf: there)) == (try? Data(contentsOf: url)) { continue }
            let to = aside.appendingPathComponent(path)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.removeItem(at: to)
            try fm.moveItem(at: url, to: to)
        }
        for (path, url) in new {
            let to = home.appendingPathComponent(String(path.dropFirst("home/".count)))
            if !fm.fileExists(atPath: to.path) { try PrivateFile.write(try Data(contentsOf: url), to: to) }
        }
        // A wait watches a program on the device that is gone, and so do the notes on its jobs. This device's tabs keep theirs.
        var records = UpcomingStore(url: folder.appendingPathComponent("home/upcoming.json")).load()
        if !records.waits.isEmpty { Log.write("home-copy: \(records.waits.count) wait(s) of the last main device ended with it") }
        let known = Set(records.steps.map(\.id))
        records.steps += mine.steps.filter { !self.home.contains($0.tabID.uuidString) && !known.contains($0.id) }
        (records.waits, records.macJobs) = (mine.waits, mine.macJobs)
        try upcoming.save(records)
    }
}

/// Turns the copy on and off with this device's role.
@MainActor
enum HomeCopyControl {
    nonisolated static let receiver = HomeCopyReceiver(.shared)
    /// Until a main device that started again has asked whether another one took over, Home stays shut.
    static var isSure = false
    static var manager: () -> SessionManager? = { RemoteControlServer.activeServer?.manager }
    private static var opening: (epoch: Int, rescue: HomeCopyRescue)?
    /// Another device had Home at the last look.
    private static var isAway = false

    /// Home went to another device, which goes on with what was asked: a turn that still ran here would do it twice.
    static func stopHome(_ manager: SessionManager?) {
        guard let manager else { return }
        let runner = CantripHomeStore.shared.runner
        for id in runner.liveRunIDs { try? runner.stop(runID: id, now: Date()) }
        for tab in [manager.homeSession, manager.familiarSession, manager.homeBackgroundSession] + Array(manager.agentSessions.values) where tab.isStreaming { tab.cancel(keepQueue: true) }
    }

    /// Home is here, or is known to be: what couldn't go on meanwhile does.
    static func resume() {
        guard HomeRole.isHolding, HomeRole.refusal == nil, HomeRole.takeHeld() else { return }
        manager()?.continueHome()
    }

    static func sure(_ s: AppSettings) {
        guard !isSure else { return }
        isSure = true
        refresh(s)
    }

    static func memory(_ s: AppSettings) -> URL { URL(fileURLWithPath: s.memoryPath) }

    /// Called with every change of role. Without a cluster it looks for two files and is done.
    static func refresh(_ s: AppSettings) {
        let host = ClusterSettings.host, memory = memory(s), feed = HomeCopyFeed.shared
        HomeRole.cutOff = { feed.refusal(host) }
        defer { if ClusterSettings.membership == nil { isAway = false } }
        HomeRole.forward = { day, entry in receiver.forward(day, entry) }
        if let m = ClusterSettings.membership {
            (opening, isSure) = (nil, true) // It takes over only by being told to, and then it knows.
            feed.set(false, host, memory: { memory }, rescue: nil)
            HomeCopyReceiver.becomeCopy(host)
            guard HomeCopyReceiver.isOn(host) else { receiver.stop(); return HomeRole.set(away: nil, opening: nil) }
            try? HomeCopySource.unwatch(StateStore.shared.database)
            HomeRole.set(away: m.coordinatorName, opening: nil)
            if !isAway { stopHome(manager()) }
            isAway = true
            receiver.memory = { memory }
            return receiver.start()
        }
        guard let (epoch, home, on, others) = host.hasCluster ? host.withKernel({ k in
            (k.coordinatorEpoch, k.homeCopyEpoch, k.homeCopy, Set(k.devices().filter { HomeCopyFeed.mayKeep($0) && $0.state != .removed && $0.id != k.coordinatorId && $0.id != k.deposedDevice }.map(\.id)))
        }) : nil, on else {
            opening = nil
            feed.set(false, host, memory: { memory }, rescue: nil)
            for name in ["home-log", "home-copy-on"] where FileManager.default.fileExists(atPath: host.folder.appendingPathComponent(name).path) {
                name == "home-log" ? HomeCopyFeed.erase(host) : HomeCopyReceiver.erase(host, memory)
            }
            return HomeRole.set(away: nil, opening: nil)
        }
        receiver.stop()
        guard isSure else { return HomeRole.set(away: nil, opening: host.ownName) }
        if home == epoch {
            opening = nil
            HomeCopyMemory.unlock(memory, cluster: host.folder)
            HomeRole.set(away: nil, opening: nil)
            HomeCopyReceiver.keepOwn(host, memory)
            feed.set(true, host, memory: { memory }, rescue: nil)
            return resume()
        }
        HomeRole.set(away: nil, opening: host.ownName)
        guard opening?.epoch != epoch else { return }
        let rescue = HomeCopyRescue(host, expected: others)
        opening = (epoch, rescue)
        feed.set(true, host, memory: { memory }, rescue: rescue)
        Log.write("home-copy: this device coordinates now and brings Home here")
        Task { await open(rescue, epoch, host, memory, s) }
    }

    private static func open(_ rescue: HomeCopyRescue, _ epoch: Int, _ host: ClusterHost, _ memory: URL, _ s: AppSettings) async {
        let folder = host.folder.appendingPathComponent("home-opening")
        var tries = 0
        while opening?.rescue === rescue {
            guard let objects = rescue.ready() else {
                try? await Task.sleep(for: .milliseconds(200)) // check:allow-timer: until the other devices said what they have
                continue
            }
            let aside = HomeCopyMemory.before(host.folder), store = StateStore.shared, name = host.ownName, manager = manager()
            do {
                try await Task.detached(priority: .userInitiated) { try HomeCopyOpening.stage(objects, host, memory: memory, in: folder) }.value
                let own = ([manager?.homeSession, manager?.familiarSession, manager?.homeBackgroundSession].compactMap { $0 }) + (manager.map { Array($0.agentSessions.values) } ?? [])
                for tab in own where tab.isStreaming { tab.cancel(keepQueue: false) }
                let open = Set(manager?.sessions.map(\.id) ?? [])
                store.waitForTranscriptSaves()
                own.forEach { store.revokeSession($0.id) } // Nothing they still hold is saved over the copy.
                defer { own.forEach { store.unrevokeSession($0.id) } }
                try await Task.detached(priority: .userInitiated) {
                    try HomeCopyOpening.merge(folder, into: store, open: open, name: name, aside: aside)
                    try HomeCopyOpening.files(folder, home: CantripPaths.homeDirectory, aside: aside.appendingPathComponent("files"))
                }.value
                guard opening?.rescue === rescue else { break }
                own.forEach { store.unrevokeSession($0.id) }
                reload(manager)
                guard try host.withKernel({ k -> Bool in
                    guard k.coordinatorEpoch == epoch else { return false }
                    try k.setHomeCopyEpoch(epoch)
                    return true
                }) == true else { break }
                try? FileManager.default.removeItem(at: folder)
                Log.write("home-copy: Home is on this device now")
                refresh(s)
                if !s.cantripHomeEnabled { s.cantripHomeEnabled = true } // It may have been off here: Home was elsewhere.
                manager?.continueHome()
                return
            } catch {
                tries += 1
                Log.write("home-copy: Home couldn't be opened here (try \(tries)): \((error as? ClusterError)?.code ?? error.localizedDescription)")
                try? await Task.sleep(for: .seconds(min(30, tries * 2))) // check:allow-timer: bounded backoff before trying again
            }
        }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Everything that read Home's state at the start reads it again.
    private static func reload(_ manager: SessionManager?) {
        CantripHomeDelegations.shared.noteCoordinatorTakeover()
        ClusterSettings.hydrateTabSectionsFromKernel()
        CantripHomeStore.shared.loadAgain()
        SharedRuleLibrary.shared.load()
        SpecialistAgentStore.shared.load()
        FamiliarTeamStore.shared.load()
        HandoffLog.shared.loadAgain()
        HomeSpaces.shared.reset(loading: false)
        HomeSuggestions.shared.reset(loading: false)
        FamiliarRoundUps.shared.reset(loading: false)
        HomeViews.shared.reset(loading: false)
        HomeSpacePublishers.shared.reset()
        guard let manager else { return }
        manager.syncAgentSessions(with: SpecialistAgentStore.shared.agents)
        for tab in [manager.homeSession, manager.familiarSession, manager.homeBackgroundSession] + Array(manager.agentSessions.values) { tab.loadAgain() }
        HomeUpcoming.shared.start(manager: manager)
        RemoteControlServer.activeServer?.publishMVCCSnapshot()
    }
}

extension CantripHomeStore {
    /// Another device's Home came to this one: what is held in memory is the old one's.
    func loadAgain() {
        readState()
        runner = CantripHomeBackgroundRunner(store: self)
        guard let manager else { return }
        runner.attach(manager: manager)
        reconcileInterruptedRuns()
        CantripHomeDelegations.shared.attach(manager: manager)
    }
}
#endif
