import CryptoKit
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// What one device does when a tab is moved to it or away from it (design section 7.5). Each step
/// can be asked for twice: a reply lost on the way changes nothing. The coordinator (`TabMoves`)
/// decides; this only acts for tabs it runs. Folders and Git are read off the main thread.
final class ClusterRunner: @unchecked Sendable {
    static let shared = ClusterRunner()

    /// A tab this device runs for the cluster.
    struct Hosted: Codable {
        var epoch: Int
        var work: ClusterWorkspace.Work?
        var actualBranch: String?
        /// The backend it had was only its device's default.
        var inheritedBackend: String?
        /// It turned private, and the main device still has to delete what it has of it. False: that, but it is no longer private.
        var owesRemoval: Bool?
    }
    /// A tab that arrived whole but doesn't run here yet.
    struct Staged: Codable {
        var epoch: Int
        var move: String
        var restored: ClusterWorkspace.Restored?
        var stayed: [String]
        /// It comes from the coordinator. A member's word doesn't loosen this device's rules or start work here.
        var trusted: Bool
        /// Its open run and its queue were asked for on the coordinator, so they go on by themselves.
        var runKnown: Bool?, queueKnown: Bool?
        var lost: Lost?
    }
    /// The tab comes from the copy its device sent before it was lost.
    struct Lost: Codable {
        var device: String
        /// When that copy was made, and the last number a client may have seen.
        var at: Double, seq: UInt64
        /// It was working when it was last heard of, on something this copy doesn't have.
        var missed: Bool
    }
    /// A tab that left. What it had here stays, to be brought up to date when it comes back.
    struct Left: Codable {
        var epoch: Int
        var device: String
        var index: Int
        var sectionID: UUID?
        var files: ClusterWorkspace.Left?
    }
    struct Saved: Codable {
        var hosted: [String: Hosted] = [:]
        var staged: [String: Staged] = [:]
        var left: [String: Left] = [:]
        /// What a moved tab's agent is told about its folder.
        var notes: [String: String] = [:]
    }

    /// A file of a move, between this device and the coordinator (which has it already).
    struct Files {
        var get: (_ move: String, _ part: String, _ hash: String) async throws -> URL
        var put: (_ move: String, _ part: String, _ file: URL) async throws -> Void
        static let here = Files(get: { move, part, hash in
            let url = ClusterRunner.file(move, part)
            guard try ClusterRunner.hash(url) == hash else { throw ClusterError(code: "damaged", message: "The tab didn't arrive whole. Nothing was changed.", status: 409) }
            return url
        }, put: { _, _, _ in })
    }

    var folder: () -> URL = { ClusterHost.shared.folder }
    /// Names of processes no tab may disturb, as the coordinator's worker list has them.
    var protected: () -> [String] = { [] }
    var runningProcess: ([String]) -> String? = { protectedProcess($0) }

    /// The first of these names on any command line here, as the fleet's gate hold looks for them: a
    /// benchmark's script runs under Python, whose own name says nothing. A command this device only sends to
    /// another one doesn't count: that one measures. What can't be checked counts as running.
    static func protectedProcess(_ names: [String], lines: () -> String? = { ProcessRunner.output("/bin/ps", ["-axo", "pid=,command="], timeout: 5) }) -> String? {
        guard !names.isEmpty else { return nil }
        guard let text = lines(), !text.isEmpty else { return "something this device couldn't check" }
        let own = "\(ProcessInfo.processInfo.processIdentifier) "
        let running = text.lowercased().split(separator: "\n").filter { !$0.drop { $0 == " " }.hasPrefix(own) }
        return names.first { name in
            running.contains { line in line.range(of: name.lowercased()).map { !sends(line[..<$0.lowerBound]) } ?? false }
        }
    }

    /// Whether what comes next on a command line belongs to another device: `ssh host …`, also inside a shell or
    /// `cantrip fleet ssh`, and a copy up to the shell's next command.
    private static func sends(_ before: Substring) -> Bool {
        before.range(of: #"(^|[\s/;&|('"])(ssh\s|fleet (run|fanout)\s|(scp|sftp|rsync)\s[^;&|]*$)"#, options: .regularExpression) != nil
    }
    @MainActor var makeSession: (UUID) -> ChatSession = { ChatSession(id: $0) }
    @MainActor var manager: () -> SessionManager? = { RemoteControlServer.activeServer?.manager ?? HostServices.running?.manager }
    /// Waits and scheduled steps, which would start a turn by themselves.
    @MainActor var upcoming: () -> HomeUpcoming = { .shared }
    /// The coordinator's list changes in the same main-thread turn as the tab goes or comes.
    @MainActor var onDetach: (UUID, _ index: Int, UUID?) -> Void = { _, _, _ in }
    @MainActor var onAttach: (UUID) -> Void = { _ in }
    /// Nothing runs in the tab any more, and nothing starts until its move is over.
    @MainActor var onHeld: (UUID, _ device: String) -> Void = { _, _ in }

    private let lock = NSLock()
    private var saved = Saved()
    private var loaded = false
    private var exports: [UUID: (queue: Set<UUID>, files: ClusterWorkspace.Left?, parked: Bool)] = [:]
    /// Tabs stopped, or about to stop, for a move.
    private var stopping: Set<UUID> = []
    /// Tabs this device ran for the cluster when Cantrip quit. Another device may have taken them over
    /// since, so they wait until the coordinator says they are still this one's.
    private var unconfirmed: Set<UUID> = []
    /// The same for the coordinator: one it no longer moves goes on here.
    var held: [UUID] { lock.withLock { Array(stopping) } }

    static func file(_ move: String, _ part: String) -> URL { CantripPaths.cache("moves/\(move)/\(part)") }
    static func isMove(_ text: String) -> Bool { UUID(uuidString: text) != nil }
    static let parts = ["tab", "work", "data"]

    static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { sha.update(data: data) }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: What is saved

    private var savedFile: URL { folder().appendingPathComponent("sessions.json") }

    var state: Saved { lock.withLock { load(); return saved } }

    private func load() {
        guard !loaded else { return }
        loaded = true
        do { saved = try PrivateFile.read(Saved.self, from: savedFile) ?? Saved() } catch {
            Log.write("cluster-move: couldn't read what this device runs: \(error.localizedDescription)")
        }
    }

    func change(_ body: (inout Saved) -> Void) throws {
        try lock.withLock {
            load()
            var next = saved
            body(&next)
            try PrivateFile.write(next, to: savedFile)
            saved = next
        }
        publish()
    }

    private func publish() {
        let s = state
        func ids<T, V>(_ all: [String: T], _ value: (T) -> V) -> [UUID: V] {
            Dictionary(uniqueKeysWithValues: all.compactMap { key, item in UUID(uuidString: key).map { ($0, value(item)) } })
        }
        TabPlacements.setGuests(ids(s.hosted) { String($0.epoch) })
        TabPlacements.setLeft(ids(s.left) { $0.device })
    }

    /// Reads the file again: this device stepped down, and its tabs are the cluster's.
    func reloadSaved() {
        lock.withLock { loaded = false; saved = Saved() }
        publish()
    }

    /// The coordinator's own tabs go on after a launch: no other device took over.
    func confirmOwn() {
        guard state.hosted.isEmpty else { return }
        confirm(nil)
    }

    /// This device coordinates now. What it ran for the cluster is simply its own, and works on.
    func adoptHosted(_ host: ClusterHost) {
        let mine = host.withKernel { k in state.hosted.filter { (try? k.checkSession($0.key, deviceId: k.coordinatorId ?? "", epoch: $0.value.epoch)) != nil }.map(\.key) } ?? []
        guard !mine.isEmpty else { return }
        confirm(Set(mine.compactMap(UUID.init(uuidString:))))
        do { try change { s in for key in mine { s.hosted[key] = nil } } } catch { return Log.write("cluster-move: couldn't save that \(mine.count) tab(s) are this device's own: \(error.localizedDescription)") }
        Log.write("cluster-move: \(mine.count) tab(s) run here are this device's own now")
    }

    /// Before this device's tabs are restored: which ones run elsewhere now.
    static func loadPlacements() {
        ClusterHost.shared.settleFiles()
        // A coordinator with a standby or voters finds out first whether another one took over; its tabs may be working there.
        if let own = ClusterHost.shared.withKernel({ k in k.standbyId == nil && !k.isReplicated ? [] : k.sessions(on: k.coordinatorId ?? "").compactMap { UUID(uuidString: $0.id) } }), !own.isEmpty {
            shared.lock.withLock { shared.unconfirmed = Set(own) }
            TabPlacements.setUnconfirmed(Set(own))
        }
        guard FileManager.default.fileExists(atPath: shared.savedFile.path) else { return }
        shared.publish()
        let mine = Set(shared.state.hosted.keys.compactMap(UUID.init(uuidString:)))
        TabPlacements.setUnconfirmed(shared.lock.withLock { shared.unconfirmed.formUnion(mine); return shared.unconfirmed })
    }

    /// Restored after a launch and not confirmed yet: it starts nothing.
    static func mustWait(_ id: UUID) -> Bool { TabPlacements.isUnconfirmed(id) }
    func isStill(_ id: UUID) -> Bool { lock.withLock { stopping.contains(id) || unconfirmed.contains(id) } }

    /// This device left the cluster or was taken out of it, so its main device has these tabs again. What
    /// ran here stops. The tabs stay, as this device's own: nothing goes on in them unless the user says so.
    @MainActor
    func leaveCluster() {
        // Also what a turn of a tab that had moved on still tries here: without a cluster nobody else refuses it.
        if OutsideActions.isMember { OutsideActions.fence(Set(state.left.keys.compactMap(UUID.init(uuidString:)))) }
        let mine = Set(state.hosted.keys.compactMap(UUID.init(uuidString:)))
        guard !mine.isEmpty else { return }
        OutsideActions.fence(mine)
        upcoming().dropAll(ofTabs: mine) // Before the stop: a wait that ends would start a turn, also in a paused tab.
        for s in manager()?.sessions ?? [] where mine.contains(s.id) {
            s.queuePaused = true
            s.stop()
            s.childMergeHold = false
        }
        lock.withLock { unconfirmed = []; stopping.subtract(mine) }
        TabPlacements.setUnconfirmed([])
        for id in mine { try? forget(id) }
        Log.write("cluster-move: this device left its cluster; \(mine.count) tab(s) stopped and are its own now")
    }

    /// The coordinator says which tabs are still this device's; nil from one that doesn't know the question.
    func confirm(_ current: Set<UUID>?) {
        let sure = lock.withLock { () -> Set<UUID> in
            guard !unconfirmed.isEmpty else { return [] }
            let sure = current.map(unconfirmed.intersection) ?? unconfirmed
            unconfirmed.subtract(sure)
            return sure
        }
        guard !sure.isEmpty else { return }
        TabPlacements.setUnconfirmed(lock.withLock { unconfirmed })
        Log.write("cluster-move: \(sure.count) restored tab(s) still run here")
        Task { @MainActor in
            for s in self.manager()?.sessions ?? [] where sure.contains(s.id) && !self.lock.withLock({ self.stopping.contains(s.id) }) {
                s.childMergeHold = false
                s.continueAfterLaunch()
                if !s.autoResumePending { s.resumeQueueAfterChildMerge() }
                TabShipper.progressed(s.id, now: true)
            }
        }
    }

    /// Every published snapshot: the coordinator's list follows the tabs run here for it.
    static func published(_ rows: @autoclosure () -> [UUID: Data]) {
        guard TabPlacements.hasGuests else { return }
        ClusterLink.shared.publish(rows())
        Task { @MainActor in ClusterLink.shared.publishCards() }
    }

    static func contextNote(for id: UUID) -> String? {
        shared.lock.withLock { shared.loaded ? shared.saved.notes[id.uuidString] : nil }
    }

    // MARK: Steps

    private static func error(_ code: String, _ message: String) -> ClusterError { ClusterError(code: code, message: message, status: 409) }

    func perform(_ op: String, _ a: [String: Any], files: Files = .here) async throws -> [String: Any] {
        do {
            guard let id = (a["id"] as? String).flatMap(UUID.init(uuidString:)) else { throw Self.error("bad-request", "Malformed tab ID.") }
            switch op {
            case "checkpoint": return try await stop(id, a)
            case "describe": return try await describe(id)
            case "prepare": return try await prepare(id, a)
            case "export": return try await export(id, a, files)
            case "stage": return try await stage(id, a, files)
            case "activate": return try await activate(id, a)
            case "release": await release(id); return [:]
            case "discard": try discard(id); return [:]
            case "retire": return try await retire(id, a)
            case "stop":
                try await MainActor.run { try open(id).cancel(keepQueue: true) }
                return [:]
            case "enqueue": try await enqueue(id, a); return [:]
            case "close": try await close(id); return [:]
            case "keep":
                try forget(id)
                confirm(lock.withLock { unconfirmed.intersection([id]) })
                return [:]
            case "private": try await turnPrivate(id, a["device"] as? String ?? "another device"); return [:]
            case "tab":
                // What it says would go into an agent's context on another device (design section 8, rule 2).
                if ["read", "notes", "ask", "reply"].contains((a["request"] as? [String: Any])?["action"] as? String), let reason = TabPin.scan(id) {
                    throw Self.error("pinned", "\(reason) Open the tab to read it.")
                }
                return try await command(id, a)
            default: throw Self.error("bad-request", "This device doesn't know that step. Update Cantrip on it.")
            }
        } catch let failure as ClusterWorkspace.Failure { throw Self.error(failure.code, failure.message) }
    }

    enum Presence { case absent, opening, open }

    /// Whether a client's request for a tab can be answered here. It counts as this device's before it is open, and what is
    /// saved is read once: between two reads it goes from staged to hosted, and would look like neither.
    @MainActor
    func presence(_ id: UUID) -> Presence {
        let s = state, key = id.uuidString
        guard s.hosted[key] != nil || s.staged[key] != nil else { return .absent }
        return s.hosted[key] != nil && manager()?.managedSession(id: id) != nil ? .open : .opening
    }

    @MainActor
    private func open(_ id: UUID) throws -> ChatSession {
        guard let session = manager()?.sessions.first(where: { $0.id == id }) else { throw Self.error("no-session", "This tab isn't open on that device.") }
        return session
    }

    /// Why the tab can't leave right now, though it may later.
    @MainActor
    static func busyReason(_ s: ChatSession, stopping: Bool) -> String? {
        if !s.pendingInputs.isEmpty { return "This tab waits for your answer. Answer it, then move the tab." }
        if s.isStreaming, !stopping { return "This tab is working. Move it when it's done." }
        if s.shell.isRunning || (!stopping && s.shell.hasAgentCommandRunning) { return "A command is still running in this tab. Move it when that's done." }
        if !s.activeWaits.isEmpty { return "This tab waits for something on this device. Move it when that's done." }
        if s.hasActiveBackgroundWatcher { return "A background agent still works for this tab. Move it when that's done." }
        if s.hasRestoredInterruptedRun || s.autoResumePending || s.awaitsLaunchResume { return "This tab has an interrupted task. Let it finish, then move the tab." }
        if s.childMergeHold, !stopping { return "This tab is waiting for a merge. Move it when that's done." }
        if ChildTabStore.shared.children(of: s.id).contains(where: { !$0.state.isSettled }) { return "This tab has open child tabs. Finish them, then move the tab." }
        if !s.queued.isEmpty, !s.queuePaused, !stopping { return "This tab has queued messages. Move it when they're done, or pause the queue." }
        return nil
    }

    /// Before a move: the running turn writes a checkpoint at its next step and waits (`ChatSessionMove`).
    /// One that can't, or a shell command, ends first. Nothing starts here afterwards until `retire` or `release`.
    private func stop(_ id: UUID, _ a: [String: Any]) async throws -> [String: Any] {
        let device = a["device"] as? String ?? "another device", seconds = a["seconds"] as? Double ?? 900
        final class Once: @unchecked Sendable { var continuation: CheckedContinuation<TabMoveStop.Reached?, Never>? }
        let reached = try await MainActor.run { () throws -> Task<TabMoveStop.Reached?, Never> in
            let s = try open(id)
            if let reason = TabPin.quick(s) { throw Self.error("pinned", reason) }
            if let busy = Self.busyReason(s, stopping: !s.childMergeHold || TabPlacements.isPlacing(id)) { throw Self.error("busy", busy) }
            guard lock.withLock({ stopping.insert(id).inserted }) else { throw Self.error("moving", "This tab is already moving.") }
            let once = Once()
            func finish(_ reached: TabMoveStop.Reached?) { once.continuation?.resume(returning: reached); once.continuation = nil }
            return Task { @MainActor in
                await withCheckedContinuation { c in
                    once.continuation = c
                    s.stopForMove(to: device) { [weak self] reached in
                        // Released meanwhile: what it was stopped for is over.
                        guard let self, lock.withLock({ self.stopping.contains(id) }) else { return finish(nil) }
                        s.childMergeHold = true
                        onHeld(id, device)
                        finish(reached)
                    }
                    guard once.continuation != nil else { return }
                    let end = Date().addingTimeInterval(seconds)
                    Task { @MainActor in
                        while once.continuation != nil, Date() < end, self.lock.withLock({ self.stopping.contains(id) }) {
                            try? await Task.sleep(for: .milliseconds(200)) // check:allow-timer: bounds the wait for a turn's next step
                        }
                        finish(nil)
                    }
                }
            }
        }.value
        guard let reached else {
            let off = lock.withLock { !stopping.contains(id) }
            await release(id)
            throw off ? Self.error("cancelled", "The move was cancelled.") : Self.error("busy", "This tab is still working. Try again when it's done.")
        }
        return ["parked": reached == .parked]
    }

    static func repository(_ folder: String, default standard: String) throws -> (root: String, key: String, remote: String?)? {
        if let root = ClusterWorkspace.root(of: folder), let identity = ClusterWorkspace.identity(root) { return (root, identity.key, identity.remote) }
        guard URL(fileURLWithPath: folder).standardizedFileURL == URL(fileURLWithPath: standard).standardizedFileURL else {
            throw error("not-repository", "This tab's folder isn't a Git repository, so its files can't travel. Put them in one, or give the tab another folder.")
        }
        return nil
    }

    private func describe(_ id: UUID) async throws -> [String: Any] {
        let (head, standard, busy) = try await MainActor.run {
            let s = try open(id)
            if let reason = TabPin.quick(s) { throw Self.error("pinned", reason) }
            return (TabBundle.Head(s), AppSettings.shared.claudeWorkdir, Self.busyReason(s, stopping: held.contains(id) && (!s.isStreaming || s.isParkedForMove)))
        }
        if let reason = TabPin.scan(id) { throw Self.error("pinned", reason) }
        if let busy { throw Self.error("busy", busy) }
        var out: [String: Any] = ["backend": MonitoredBackend(kind: head.backend)?.rawValue ?? head.backend.rawValue]
        if let repository = try Self.repository(head.workdir, default: standard) {
            if let refusal = ClusterWorkspace.refusal(repository.root) { throw refusal }
            out["key"] = repository.key
            out["remote"] = repository.remote
            out["root"] = repository.root
        }
        return out
    }

    private func prepare(_ id: UUID, _ a: [String: Any]) async throws -> [String: Any] {
        try refuseWhileProtected()
        guard let key = a["key"] as? String else { return [:] }
        let (standard, open) = await MainActor.run { (AppSettings.shared.claudeWorkdir, manager()?.sessions.map(\.workdir) ?? []) }
        let hints = [state.left[id.uuidString]?.files?.root].compactMap { $0 } + (a["hints"] as? [String] ?? []) + open
        let place = try ClusterWorkspace.prepare(key: key, remote: a["remote"] as? String, hints: hints, projects: URL(fileURLWithPath: standard))
        return ["root": place.root, "have": place.have, "cloned": place.cloned]
    }

    private func refuseWhileProtected() throws {
        guard let name = runningProcess(protected()) else { return }
        Log.write("cluster-move: refused, \(name) is running")
        throw Self.error("benchmark", "A benchmark is running on that device, so it takes no tabs now.")
    }

    private func export(_ id: UUID, _ a: [String: Any], _ files: Files) async throws -> [String: Any] {
        guard let move = a["move"] as? String, Self.isMove(move) else { throw Self.error("bad-request", "Malformed move.") }
        let hosted = state.hosted[id.uuidString]
        let (session, head, standard, queue, parked) = try await MainActor.run {
            let s = try open(id)
            if let reason = TabPin.quick(s) { throw Self.error("pinned", reason) }
            if let busy = Self.busyReason(s, stopping: held.contains(id) && (!s.isStreaming || s.isParkedForMove)) { throw Self.error("busy", busy) }
            s.childMergeHold = true // Nothing starts here until the move is over, either way.
            var head = TabBundle.Head(s)
            if hosted?.inheritedBackend == head.backend.rawValue { head.inherited = true }
            return (s, head, AppSettings.shared.claudeWorkdir, Set(s.queued.map(\.id)), s.isParkedForMove)
        }
        do {
            await TabShipper.shared.finish(id) // Both pack the same folder.
            let packed = try await pack(session, head, move: move, have: a["have"] as? [String] ?? [], device: a["device"] as? String ?? "another device", standard: standard)
            // From here on the Private switch waits: the copy that leaves doesn't know of it.
            try await MainActor.run {
                if let reason = TabPin.quick(session) { throw Self.error("pinned", reason) }
                TabPlacements.setLeaving(id, true)
            }
            var out: [String: Any] = [:]
            for (part, hash) in packed.hashes {
                try await files.put(move, part, Self.file(move, part))
                out[part] = hash
            }
            lock.withLock { exports[id] = (queue, packed.left, parked); stopping.insert(id) }
            return out
        } catch {
            await release(id)
            throw error
        }
    }

    /// Tests: runs where a project is about to be packed.
    var packing: @Sendable () -> Void = {}

    /// Git takes its time in a large project, and every tab run here is packed on its own. On the shared worker threads,
    /// of which there is one per core, a few of them would leave none for the heartbeat and the coordinator's calls:
    /// this device would seem lost, and its tabs would be taken over while they work.
    private static func apart<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { done in
            // A serial queue of its own always gets a thread; the global ones may not.
            DispatchQueue(label: "cluster-pack", qos: .utility).async { done.resume(with: Result(catching: body)) }
        }
    }

    struct Packed { var hashes: [(String, String)], left: ClusterWorkspace.Left? }

    /// Writes a tab's files for a move or a copy. The conversation is read before the folder: files
    /// may be newer than the steps they are told with, never older. Refuses what may not leave.
    func pack(_ session: ChatSession, _ head: TabBundle.Head, move: String, have: [String], device: String, standard: String) async throws -> Packed {
        let id = head.id, hosted = state.hosted[id.uuidString]
        try await session.flushJournal()
        StateStore.shared.waitForTranscriptSaves(of: id)
        try? FileManager.default.createDirectory(at: Self.file(move, "tab").deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Reads the whole conversation again: what was private since `describe` keeps the tab here.
        var bundle = try TabBundle.collect(head, device: device), left: ClusterWorkspace.Left?, hashes: [(String, String)] = []
        if try Self.repository(head.workdir, default: standard) != nil {
            let (e, branch) = try await Self.apart { [packing] in
                packing()
                let e = try ClusterWorkspace.export(head.workdir, id: id, have: have, to: Self.file(move, "work"), known: hosted?.actualBranch.map { ($0, hosted?.work?.branch) })
                return (e, ClusterWorkspace.currentBranch(e.root))
            }
            (bundle.work, bundle.stayed) = (e.work, e.stayed)
            left = .init(root: e.root, work: e.work, actualBranch: branch)
            if e.hasBundle { hashes.append(("work", try Self.hash(Self.file(move, "work")))) }
        }
        // The folder was read after the conversation: a private tool may have written to it in between.
        if let reason = await MainActor.run(body: { TabPin.quick(session) ?? (Self.readsPrivateNow(session) ? TabPin.unreadable : nil) }) { throw Self.error("pinned", reason) }
        try PrivateFile.write(try bundle.sealed(), to: Self.file(move, "tab"))
        hashes.append(("tab", try Self.hash(Self.file(move, "tab"))))
        return Packed(hashes: hashes, left: left)
    }

    @MainActor
    static func readsPrivateNow(_ s: ChatSession) -> Bool { s.messages.suffix(20).contains { $0.activities.contains(where: TabPin.readsPrivateNow) } }

    @MainActor
    private func release(_ id: UUID) {
        let held = lock.withLock { exports[id] = nil; return stopping.remove(id) != nil }
        TabPlacements.setLeaving(id, false)
        guard let s = manager()?.sessions.first(where: { $0.id == id }), held || s.childMergeHold else { return }
        s.childMergeHold = false
        s.dropMoveStop()
        s.resumeQueueAfterChildMerge()
        TabShipper.progressed(id, now: true) // It may have turned private meanwhile.
    }

    private func stage(_ id: UUID, _ a: [String: Any], _ files: Files) async throws -> [String: Any] {
        guard let move = a["move"] as? String, Self.isMove(move), let epoch = a["epoch"] as? Int, let hash = a["tab"] as? String else { throw Self.error("bad-request", "Malformed move.") }
        if let staged = state.staged[id.uuidString], staged.move == move { return [:] }
        try refuseWhileProtected()
        try discard(id)
        let tab = try await files.get(move, "tab", hash)
        let trusted = a["trusted"] as? Bool == true
        let lost = try (a["lost"] as? [String: Any]).map { try JSONDecoder().decode(Lost.self, from: JSONSerialization.data(withJSONObject: $0)) }
        let bundle = try TabBundle.read(try Data(contentsOf: tab, options: .mappedIfSafe), id: id)
        guard bundle.work?.key == a["key"] as? String else { throw Self.error("other-project", "The tab's files are from another project. Nothing was changed.") }
        // A member can't start work here: what goes on by itself was asked for through this cluster's coordinator.
        let starts = bundle.startsByItself(), known = Set(a["known"] as? [String] ?? [])
        func asked(_ text: String) -> Bool { trusted || known.contains(TabBundle.fingerprint(text)) }
        // The tab ran elsewhere until now, so a copy still open here is one that never heard it left.
        if await MainActor.run(body: { manager()?.sessions.contains { $0.id == id } == true }) {
            Log.write("cluster-move: \(id.uuidString.prefix(8)) returns before its old copy was told it left")
            _ = try await retire(id, ["epoch": epoch - 1, "device": bundle.fromDevice])
        }
        var restored: ClusterWorkspace.Restored?
        if let work = bundle.work {
            guard let repository = a["root"] as? String else { throw Self.error("bad-request", "Malformed move.") }
            let file = try await (a["work"] as? String).asyncMap { try await files.get(move, "work", $0) }
            restored = try ClusterWorkspace.receive(work, id: id, bundle: file, repository: repository, left: state.left[id.uuidString]?.files, epoch: epoch, trusted: trusted)
        }
        do {
            try change { $0.staged[id.uuidString] = Staged(epoch: epoch, move: move, restored: restored, stayed: bundle.stayed, trusted: trusted,
                                                               runKnown: starts.run.map(asked) ?? true, queueKnown: starts.queue.allSatisfy(asked), lost: lost) }
        } catch {
            if let restored, restored.created { ClusterWorkspace.discard(restored.root) }
            throw error
        }
        return [:]
    }

    private func discard(_ id: UUID) throws {
        guard let staged = state.staged[id.uuidString] else { return }
        if let restored = staged.restored, restored.created { ClusterWorkspace.discard(restored.root) }
        try? FileManager.default.removeItem(at: Self.file(staged.move, "tab").deletingLastPathComponent())
        try change { $0.staged[id.uuidString] = nil }
    }

    private func activate(_ id: UUID, _ a: [String: Any]) async throws -> [String: Any] {
        let key = id.uuidString
        guard let epoch = a["epoch"] as? Int else { throw Self.error("bad-request", "Malformed move.") }
        let home = a["home"] as? Bool == true
        guard let staged = state.staged[key], staged.epoch == epoch else {
            if await MainActor.run(body: { manager()?.sessions.contains { $0.id == id } == true }) { return [:] }
            throw Self.error("not-staged", "The tab's files aren't on that device any more.")
        }
        var bundle = try TabBundle.read(try Data(contentsOf: Self.file(staged.move, "tab"), options: .mappedIfSafe), id: id)
        let maybe = a["unsettled"] as? [String] ?? []
        if let lost = staged.lost { try bundle.recovered(seq: lost.seq, reason: Self.lostText(lost, maybe)) }
        let before = state.left[key]
        var restored = staged.restored
        if let r = restored, r.pending, let work = bundle.work {
            if let files = before?.files, try ClusterWorkspace.updateInPlace(files, to: work, id: id, trusted: staged.trusted) {
                restored?.pending = false
                restored?.folder = ClusterWorkspace.join(files.root, work.folder) // Its files are here only now, and may hold a link.
            } else { // Someone changed the folder meanwhile: it stays as it is, and the tab gets its own.
                restored = try ClusterWorkspace.receive(work, id: id, bundle: nil, repository: r.root, left: nil, epoch: epoch, keepRef: true, trusted: staged.trusted)
            }
        }
        let standard = await MainActor.run { (AppSettings.shared.claudeWorkdir, AppSettings.shared.backend.rawValue) }
        let folder = restored?.folder ?? standard.0
        try bundle.save(folder: folder, keepsBackend: bundle.backendInherited && bundle.backend != standard.1, sectionID: home ? before?.sectionID : nil, trusted: staged.trusted, queueMayRun: staged.queueKnown ?? staged.trusted)
        let me = await MainActor.run { ClusterHost.shared.ownName }
        try change { s in
            s.staged[key] = nil
            s.left[key] = nil
            s.notes[key] = Self.note(bundle, folder: folder, here: me, stayed: staged.stayed) + (staged.lost.map { " " + Self.lostText($0, maybe) } ?? "")
            s.hosted[key] = home ? nil : Hosted(epoch: epoch, work: bundle.work, actualBranch: restored?.actualBranch, inheritedBackend: bundle.backendInherited ? bundle.backend : nil)
        }
        try await MainActor.run {
            guard let manager = manager() else { throw Self.error("not-ready", "Cantrip is shutting down on that device.") }
            guard !manager.sessions.contains(where: { $0.id == id }) else { return }
            onAttach(id)
            let session = makeSession(id)
            manager.attach(session, at: home ? before?.index : nil)
            if let lost = staged.lost, bundle.startsByItself().run == nil, lost.missed || !maybe.isEmpty {
                session.messages.append(ChatMessage(role: .error, text: Self.lostText(lost, maybe) + (lost.missed ? " Your last message isn't in it, so send that again." : "")))
                session.persistTranscript()
            }
            session.continueAfterMove(mayStart: staged.runKnown ?? staged.trusted, lost: staged.lost != nil)
        }
        try? FileManager.default.removeItem(at: Self.file(staged.move, "tab").deletingLastPathComponent())
        Log.write("cluster-move: \(id.uuidString.prefix(8)) runs here now (epoch \(epoch))")
        TabShipper.progressed(id, now: true)
        return ["folder": folder]
    }

    static func note(_ b: TabBundle, folder: String, here: String, stayed: [String]) -> String {
        var text = "This tab moved from \(b.fromDevice) to \(here). Commands now run on \(here)."
        if b.fromPath != folder { text += " Its folder is \(folder) here; on \(b.fromDevice) it was \(b.fromPath), so older paths in this conversation may not exist." }
        if b.work != nil { text += " Ignored files such as dependencies and build output didn't travel." }
        if !stayed.isEmpty {
            text += " These untracked files stayed on \(b.fromDevice) because they are large or may hold credentials: \(stayed.prefix(10).joined(separator: ", "))\(stayed.count > 10 ? " and \(stayed.count - 10) more" : "")."
        }
        return text
    }

    /// What the user and the tab's agent are told about a tab whose device was lost.
    static func lostText(_ lost: Lost, _ maybe: [String]) -> String {
        let at = DateFormatter.localizedString(from: Date(timeIntervalSince1970: lost.at), dateStyle: .none, timeStyle: .short)
        var text = "\(RunJournal.lostReason) \(lost.device) went offline, so it goes on from the copy that device sent at \(at). What it did after that isn't here."
        if !maybe.isEmpty { text += " It may have done this already: \(maybe.joined(separator: ", ")). Check before doing it again." }
        return text
    }

    private func retire(_ id: UUID, _ a: [String: Any]) async throws -> [String: Any] {
        guard let epoch = a["epoch"] as? Int, let device = a["device"] as? String else { throw Self.error("bad-request", "Malformed move.") }
        // Taken over from a copy that nobody knew was private by then: that is passed on first.
        if state.hosted[id.uuidString]?.owesRemoval == true, a["private"] as? Bool != true, lock.withLock({ exports[id] == nil }) {
            throw Self.error("turned-private", "This tab turned private here before it was taken over.")
        }
        let exported = lock.withLock { stopping.remove(id); return exports.removeValue(forKey: id) }
        // Another device took it over: what was done here since stays findable.
        let own = state.hosted[id.uuidString], orphan = exported == nil && own != nil
        let folder = orphan ? await MainActor.run { manager()?.sessions.first { $0.id == id }?.workdir } : nil
        defer {
            if let folder, let own {
                Task.detached(priority: .utility) {
                    let ref = try? ClusterWorkspace.keepOrphan(folder, id: id, epoch: own.epoch)
                    Log.write("cluster-move: \(id.uuidString.prefix(8)) was taken over; its work here is \(ref.map { "kept at \($0)" } ?? "in its folder")")
                }
            }
        }
        TabPlacements.setUnconfirmed(lock.withLock { unconfirmed.remove(id); return unconfirmed })
        return try await MainActor.run {
            defer { TabPlacements.setLeaving(id, false) }
            guard let manager = manager() else { throw Self.error("not-ready", "Cantrip is shutting down on that device.") }
            guard let session = manager.sessions.first(where: { $0.id == id }) else {
                if state.hosted[id.uuidString] != nil { try change { $0.hosted[id.uuidString] = nil } }
                return [:]
            }
            // Sent here while the tab was on its way: it goes on to the other device.
            let late = exported.map { e in session.queued.filter { !e.queue.contains($0.id) && $0.waitNotice == nil } } ?? []
            let index = manager.sessions.firstIndex { $0 === session } ?? 0, section = session.tabMetadata.sectionID
            // Saved first: after a crash here the tab is known to be gone.
            try change { s in
                s.hosted[id.uuidString] = nil
                s.notes[id.uuidString] = nil
                s.left[id.uuidString] = Left(epoch: epoch, device: device, index: index, sectionID: section, files: exported?.files)
            }
            // The user pressed Stop on the way: the copy that goes on over there stops too.
            let stopped = exported?.parked == true && !session.isParkedForMove
            if orphan { upcoming().dropAll(ofTabs: [id]) } // Else they would go to this device's Home.
            _ = manager.detach(id)
            onDetach(id, index, section)
            Log.write("cluster-move: \(id.uuidString.prefix(8)) left (epoch \(epoch))")
            return ["stopped": stopped, "late": late.map { item in
                var out: [String: Any] = ["text": item.text]
                if let reply = item.replyTo, let data = try? JSONEncoder().encode(reply) { out["replyTo"] = String(decoding: data, as: UTF8.self) }
                return out
            }]
        }
    }

    @MainActor
    private func enqueue(_ id: UUID, _ a: [String: Any]) throws {
        let session = try open(id)
        for item in a["items"] as? [[String: Any]] ?? [] {
            guard let text = item["text"] as? String else { continue }
            let reply = (item["replyTo"] as? String).flatMap { try? JSONDecoder().decode(MessageReplyReference.self, from: Data($0.utf8)) }
            session.enqueue(text, includesAmbientContext: false, replyTo: reply)
        }
        session.resumeQueueAfterChildMerge()
    }

    /// `cantrip tab` from the main device, which has checked who asks. Only for a tab run here for it.
    @MainActor
    private func command(_ id: UUID, _ a: [String: Any]) throws -> [String: Any] {
        guard var request = a["request"] as? [String: Any], let manager = manager() else { throw Self.error("bad-request", "Malformed command.") }
        request["_verifiedCaller"] = "terminal"
        request["from"] = nil
        // The copy that answers is on this device and could read more of it than the tab ever did.
        request["conversationOnly"] = true
        guard TabPlacements.isGuest(id) else { throw Self.error("no-session", "This tab isn't open on that device.") }
        request["id"] = id.uuidString
        return TabInsight.handle(request, manager: manager)
    }

    @MainActor
    private func close(_ id: UUID) throws {
        guard let manager = manager(), manager.sessions.contains(where: { $0.id == id }) else { return try forget(id) }
        manager.close(id)
        if manager.sessions.contains(where: { $0.id == id }) { throw Self.error("locked", manager.tabActionError ?? "This tab is locked.") }
        try forget(id)
    }

    /// The user turned on Private where the tab ran before, and nobody heard it until now.
    @MainActor
    private func turnPrivate(_ id: UUID, _ device: String) throws {
        let session = try open(id)
        guard !session.isPrivate else { return }
        session.isPrivate = true
        guard session.isPrivate else { throw Self.error("moving", session.tabActionError ?? "This tab is moving.") }
        try TabShips.erase(id) // Also what the switch itself leaves, such as attachments.
        session.tabActionError = "Private was turned on for this tab on \(device), which could only say so now. It is on here too, and the earlier conversation is deleted."
        Log.write("cluster-move: \(id.uuidString.prefix(8)) turned private on the device it ran on before; it is private here now")
    }

    /// The tab was closed, or its device left the cluster: the copy here is ordinary history again.
    func forget(_ id: UUID) throws {
        let key = id.uuidString, s = state
        TabPlacements.setLeaving(id, false)
        guard s.hosted[key] != nil || s.left[key] != nil else { return }
        try change { $0.hosted[key] = nil; $0.left[key] = nil; $0.notes[key] = nil }
        StateStore.shared.unrevokeSession(id)
    }

    /// Someone closed a tab here that this device runs for the cluster.
    @MainActor
    static func closed(_ id: UUID) {
        guard TabPlacements.isGuest(id) else { return TabShipper.closed(id) }
        try? shared.forget(id)
        ClusterLink.shared.closed(id)
    }

    // MARK: News for the user's devices

    private static let inputLock = NSLock()
    nonisolated(unsafe) private static var inputs: [UUID: UUID] = [:]

    /// A tab run for the cluster has its alerts sent by the coordinator, once.
    static func passesOn(completion c: RemoteCompletion) -> Bool {
        guard TabPlacements.isGuest(c.sessionID) else { return false }
        ClusterLink.shared.notice(["kind": "completion", "id": c.sessionID.uuidString, "request": c.id.uuidString, "title": c.title, "summary": c.summary])
        return true
    }

    static func passesOn(input id: UUID, session: UUID, expiresAt: Double) -> Bool {
        guard TabPlacements.isGuest(session) else { return false }
        inputLock.withLock { inputs[id] = session }
        ClusterLink.shared.notice(["kind": "input", "id": session.uuidString, "request": id.uuidString, "expiresAt": expiresAt])
        return true
    }

    static func passesOnResolved(_ id: UUID) {
        guard let session = inputLock.withLock({ inputs.removeValue(forKey: id) }) else { return }
        ClusterLink.shared.notice(["kind": "inputResolved", "id": session.uuidString, "request": id.uuidString])
    }
}

private extension Optional {
    func asyncMap<T>(_ body: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await body(self)
    }
}
#else
enum ClusterRunner {
    static func loadPlacements() {}
    static func contextNote(for id: UUID) -> String? { nil }
    static func mustWait(_ id: UUID) -> Bool { false }
    @MainActor static func closed(_ id: UUID) {}
    static func passesOn(completion: RemoteCompletion) -> Bool { false }
    static func passesOn(input id: UUID, session: UUID, expiresAt: Double) -> Bool { false }
    static func passesOnResolved(_ id: UUID) {}
    static func published(_ rows: @autoclosure () -> [UUID: Data]) {}
}
#endif
