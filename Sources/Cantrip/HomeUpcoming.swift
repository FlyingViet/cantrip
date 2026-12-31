import Darwin
import Foundation

/// Home's Upcoming list (docs/cantrip-home.md "Upcoming"): everything set to run later, in one
/// place. Home tasks' next runs; one-off steps tabs and Home register with `cantrip schedule add`,
/// which Cantrip delivers itself when they're due; waits started or registered with `cantrip
/// schedule wait`; background jobs tabs started without registering them (found by their Copilot
/// job wrapper, so nothing runs hidden); and this Mac's recurring LaunchAgents. Each item says what
/// it does, when it runs next and who set it up, and can be cancelled (a recurring one is paused,
/// with Resume).
@MainActor
final class HomeUpcoming {
    static let shared = HomeUpcoming()

    struct Item: Equatable {
        /// `reminder`: something Cantrip does itself later, such as signing Muse back in each week.
        enum Kind: String { case task, step, wait, job, macJob, reminder }
        enum State: String { case scheduled, waiting, paused }

        var id: String
        var kind: Kind
        var title: String
        var detail: String?
        var nextRunAt: Date?
        var schedule: String
        /// Who set it up: a tab's title, "Cantrip Home" or "This Mac".
        var owner: String
        var ownerTabID: String?
        var state: State
        /// "Cancel", "Stop" or "Pause"; nil when it can't be cancelled from here.
        var cancelLabel: String?
        /// The question every client asks before cancelling, naming what will stop.
        var confirm: String?
        var canResume = false

        /// Where clients list it: "next" (has a next run time), "waiting" (waits, jobs, a step
        /// waiting for Home), "repeating" (runs every few minutes, no fixed time) or "paused".
        var group: String {
            if state == .paused { return "paused" }
            if state == .waiting { return "waiting" }
            return nextRunAt == nil ? "repeating" : "next"
        }

        var json: [String: Any] {
            var object: [String: Any] = [
                "id": id, "kind": kind.rawValue, "title": title, "schedule": schedule, "owner": owner,
                "state": state.rawValue, "canResume": canResume, "group": group,
            ]
            object["detail"] = detail
            object["nextRunAt"] = nextRunAt?.timeIntervalSince1970
            object["ownerTabID"] = ownerTabID
            object["cancelLabel"] = cancelLabel
            object["confirm"] = confirm
            return object
        }
    }

    struct Failure: LocalizedError {
        let status: Int
        let message: String
        var errorDescription: String? { message }
    }

    var store = UpcomingStore.standard
    private(set) var records = UpcomingRecords()
    struct FinishedWait {
        let exitCode: Int?
        let summary: String
        let finishedAt: Date
    }
    private var finishedWaits: [UUID: FinishedWait] = [:]
    private weak var manager: SessionManager?
    private var timer: Timer?
    private var isReapingWaits = false
    /// When Home last had no background runs, for steps that wait for a quiet Home.
    private var homeQuietSince: Date?
    /// `ps` and launchd, read off the main thread for whoever can wait (`prepared`).
    var machine = UpcomingMachineReads()
    var now: () -> Date = Date.init
    /// Runs a due step that checks one later proof of a Home handoff (tests replace it).
    var runHandoffCheck: @MainActor (ScheduledStep.HandoffCheck) -> Void = { check in
        CantripHomeDelegations.shared.checkProvedLater(handoffID: check.handoffID, itemID: check.itemID, scheduled: true)
    }
    /// Told when such a step is cancelled, so the handoff stops promising a check.
    var cancelledHandoffCheck: @MainActor (ScheduledStep.HandoffCheck) -> Void = { check in
        CantripHomeDelegations.shared.provedLaterCheckCancelled(handoffID: check.handoffID, itemID: check.itemID)
    }

    /// Prefix of automated wake-up messages sent when a registered wait ends.
    static let waitWakePrefix = "(Automated: your wait "

    /// Reads the saved waits and steps without delivering any. Before Home reads its handoffs: one
    /// whose wait ended while Cantrip was down is still waiting, not finished.
    func prepare(manager: SessionManager) {
        self.manager = manager
        manager.upcoming = self
        for session in manager.managedSessions { session.upcoming = self }
        records = store.load()
    }

    func start(manager: SessionManager) {
        prepare(manager: manager)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.timerFired() }
        }
        tick()
    }

    /// The 15 s timer. A wait past its deadline is stopped with its whole family, which takes a
    /// fresh `ps`: read off the main thread first, like the list's.
    private func timerFired() {
        guard hasWaitPastDeadline else {
            tick()
            return
        }
        machine.prepared(reads: [], fresh: [.processes], now: now) { [weak self] in self?.tick() }
    }

    private var hasWaitPastDeadline: Bool {
        let date = now()
        return records.waits.contains { wait in wait.until.map { date > $0.addingTimeInterval(Self.deadlineGrace) } ?? false }
    }

    /// Runs `work` on the main thread once the `ps` and launchd reads behind the list are in:
    /// at once when they're recent enough, otherwise after reading them off the main thread.
    /// Home's poll and `cantrip schedule list` go through here, so neither waits on a command.
    func prepared(_ work: @escaping @MainActor () -> Void) {
        machine.prepared(reads: [.processes, .macJobs], fresh: hasWaitPastDeadline ? [.processes] : [], now: now, work)
    }

    /// The same before `cancel` or `resume` of one item: what its kind acts on is read again.
    func prepared(changing id: String, _ work: @escaping @MainActor () -> Void) {
        var fresh: Set<UpcomingMachineReads.Read> = hasWaitPastDeadline ? [.processes] : []
        switch Self.split(id).0 {
        case "wait", "job": fresh.insert(.processes)
        case "mac": fresh.insert(.macJobs)
        default: break
        }
        machine.prepared(reads: [], fresh: fresh, now: now, work)
    }

    /// `cantrip schedule`: the reads its action will use (none for `add`, `wait` and `describe`).
    func prepared(forCLI request: [String: Any], _ work: @escaping @MainActor () -> Void) {
        switch request["action"] as? String {
        case "list", nil: prepared(work)
        case "cancel", "resume": prepared(changing: request["id"] as? String ?? "", work)
        default: work()
        }
    }

    /// Stops delivering (the app quitting; tests standing in for a relaunch).
    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func persist() {
        do { try store.save(records, now: now()) } catch { Log.write("upcoming: couldn't save: \(error.localizedDescription)") }
    }

    // MARK: Delivering steps

    /// Home's own steps run where Home is; a tab's own run where the tab is.
    private func awayWithHome(_ step: ScheduledStep) -> Bool {
        guard HomeRole.refusal != nil else { return false }
        return SessionManager.isCantripHomeReserved(step.tabID) || manager?.managedSession(id: step.tabID) == nil
    }

    /// Delivers each step that's due. One waiting for a quiet Home goes once Home has had no
    /// background runs for a minute, or at its deadline (three hours after it was due if it set none).
    func tick() {
        let date = now()
        let homeBusy = !CantripHomeStore.shared.runner.jobs.isEmpty
        homeQuietSince = homeBusy ? nil : (homeQuietSince ?? date)
        let quiet = homeQuietSince.map { date.timeIntervalSince($0) >= 60 } ?? false
        var changed = false
        var due: [ScheduledStep] = []
        for index in records.steps.indices {
            let step = records.steps[index]
            guard step.status == .scheduled, step.runAt <= date, !awayWithHome(step) else { continue }
            let deadline = step.deadline ?? step.runAt.addingTimeInterval(3 * 3_600)
            if step.whenHomeIsQuiet, !quiet, date < deadline { continue }
            if step.handoffCheck == nil {
                records.steps[index].status = deliver(step, homeStillBusy: step.whenHomeIsQuiet && !quiet) ? .delivered : .failed
            } else {
                // Cantrip's own check of a handoff's later proof: saved as done first, so a check
                // that changes the handoff never runs twice.
                records.steps[index].status = .delivered
                due.append(step)
            }
            records.steps[index].finishedAt = date
            changed = true
        }
        if changed { persist() }
        for step in due {
            guard let check = step.handoffCheck else { continue }
            Log.write("upcoming: running scheduled step \(Self.short(step.id)) (a handoff's later proof)")
            runHandoffCheck(check)
        }
        reapWaits()
        // A tab whose waits follow each other never reaches its queue by itself.
        for session in manager?.sessions ?? [] { session.takeWorkPastWaitHold() }
        manager?.childTabs?.recheckParkedChildren()
        _ = ResourceLeaseManager.shared.reapExpiredAndDead()
        Task { @MainActor in
            await GoalEngine.shared.tick()
        }
    }

    /// Every wait Cantrip lists now, ended ones included until they're reaped (`DeployHolds`).
    var registeredWaits: [RegisteredWait] { records.waits }
    /// Waits that ended or were stopped in the last week.
    var endedWaits: [EndedWait] { records.endedWaits ?? [] }

    private func noteEnded(_ waits: [RegisteredWait]) {
        let date = now()
        records.endedWaits = Array((endedWaits + waits.map { EndedWait(id: $0.id, title: $0.title, tabID: $0.tabID, runID: $0.runID, endedAt: date) }).suffix(200))
    }

    func hasActiveWait(id: UUID) -> Bool {
        records.waits.contains { $0.id == id }
    }

    /// Running registered waits owned by `tabID`. When `reapIfEnded` is true and a wait owned by
    /// this tab has already exited (or passed its deadline+grace), reaps waits first so its
    /// wake-up notice is delivered ahead of any held queue items and dead waits never block.
    func activeWaits(forTab tabID: UUID, reapIfEnded: Bool = false) -> [RegisteredWait] {
        if reapIfEnded, !isReapingWaits {
            let date = now()
            let needsReap = records.waits.contains { wait in
                guard wait.tabID == tabID else { return false }
                if !Self.isRunning(wait) { return true }
                if let until = wait.until, date > until.addingTimeInterval(Self.deadlineGrace) { return true }
                return false
            }
            if needsReap { reapWaits() }
        }
        return records.waits.filter { $0.tabID == tabID && $0.movedFrom == nil && Self.isRunning($0) }
    }

    /// Waits of `tabID` whose end it hasn't been told yet: running, or exited a moment ago and
    /// still to wake it. Work that depends on the wake counts these, not only running processes.
    func undeliveredWaits(forTab tabID: UUID) -> [RegisteredWait] {
        records.waits.filter { $0.tabID == tabID && $0.movedFrom == nil }
    }

    /// Whether `text` is the wake of a wait one of `runs` in this tab started. A wait whose turn
    /// isn't known (older records) counts; one another request started doesn't.
    static func wake(_ text: String, inTab tabID: UUID, isFrom runs: Set<UUID>, endedWaits: [EndedWait]) -> Bool {
        guard text.hasPrefix(waitWakePrefix) else { return false }
        let wait = endedWaits.last { $0.tabID == tabID && text.hasPrefix("\(waitWakePrefix)“\($0.title)” ended") }
        return runs.isEmpty || wait?.runID.map(runs.contains) ?? true
    }

    /// Returns the first undelivered tab-owned wait armed by a handoff's span (matched by `runID`, or
    /// `createdAt` for legacy waits without a `runID`) along with its user-facing status line.
    static func handoffActiveWaitStatus(
        for target: ChatSession,
        spanRunIDs: Set<UUID>,
        handoffCreatedAt: Date
    ) -> String? {
        guard target.holdsQueueForActiveWaits else { return nil }
        // Its end was delivered but still waits in the tab's queue (behind a resumed turn, or for
        // the turn that just ended to settle): the tab goes on with it in a moment.
        if !target.queuePaused, target.queued.contains(where: {
            wake($0.text, inTab: target.id, isFrom: spanRunIDs, endedWaits: target.upcomingSource.endedWaits)
        }) { return "Continuing after a wait…" }
        guard let wait = target.upcomingSource.undeliveredWaits(forTab: target.id).first(where: { wait in
            if let waitRunID = wait.runID, !spanRunIDs.isEmpty { return spanRunIDs.contains(waitRunID) }
            return wait.createdAt >= handoffCreatedAt.addingTimeInterval(-5)
        }) else { return nil }
        let title = wait.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Waiting for the tab's active wait to finish…" : "Waiting for “\(title)” to finish…"
    }

    /// Whether something `tab` started is still to wake it: a wait until its end was delivered (its
    /// process may have exited a moment ago), or the follow-up step that a wait's waiter scheduled.
    func hasOpenWait(tab: UUID) -> Bool {
        records.waits.contains { $0.tabID == tab }
            || records.steps.contains { $0.tabID == tab && $0.status == .scheduled && $0.waitID != nil }
    }

    private func notifyTabWaitsChanged(for tabIDs: [UUID]) {
        guard let manager else { return }
        var seen = Set<UUID>()
        for tabID in tabIDs where seen.insert(tabID).inserted {
            manager.managedSession(id: tabID)?.handleActiveWaitsChanged()
        }
    }

    func finishedWaitSnapshot(id: UUID) -> FinishedWait? {
        finishedWaits[id]
    }

    private func deliver(_ step: ScheduledStep, homeStillBusy: Bool) -> Bool {
        guard let manager else { return false }
        var text = "(Automated: the step you scheduled for \(Self.clock(step.runAt)) is due: \(step.title).)\n\n\(step.message)"
        let session: ChatSession
        if let tab = manager.managedSession(id: step.tabID), !manager.homeRuns.contains(where: { $0.id == tab.id }) {
            session = tab
        } else {
            // Its tab (or the Home run that set it up) is gone: Home decides what to do with it.
            session = manager.homeSession
            text += "\n\n(The tab that scheduled this was closed, so it came to Home.)"
        }
        if homeStillBusy {
            text += "\n\n(Home background runs were still running at the deadline: check before acting.)"
        } else if !step.whenHomeIsQuiet, now().timeIntervalSince(step.runAt) > 300 {
            text += "\n\n(Delivered late: Cantrip wasn't running at \(Self.clock(step.runAt)).)"
        }
        session.submitRemote(text, mode: .queue)
        Log.write("upcoming: delivered scheduled step \(step.id.uuidString.prefix(8)) to \(session.id == manager.homeSession.id ? "Home" : "its tab")")
        return true
    }

    /// A tab is closing: what it set to run later goes to `owner` (its parent tab, or Home), which
    /// can finish the work, with a line saying where it comes from. Cantrip's own checks of a
    /// handoff's later proof don't belong to the tab's work and stay as they are.
    func rehome(tab: UUID, called name: String, to owner: UUID) {
        var steps = 0, waits = 0
        for index in records.steps.indices {
            let step = records.steps[index]
            guard step.tabID == tab, step.status == .scheduled, step.handoffCheck == nil else { continue }
            records.steps[index].tabID = owner
            records.steps[index].message += "\n\n(\(name) scheduled this and was closed before it was due, so it came to you. "
                + "Read that tab with `cantrip tab read \(tab.uuidString)` if you need its context.)"
            steps += 1
        }
        for index in records.waits.indices where records.waits[index].tabID == tab {
            records.waits[index].tabID = owner
            records.waits[index].movedFrom = "\(name) (\(tab.uuidString))"
            waits += 1
        }
        guard steps + waits > 0 else { return }
        persist()
        Log.write("upcoming: tab \(Self.short(tab)) closed; \(steps) scheduled step(s) and \(waits) wait(s) went to "
                  + (owner == manager?.homeSession.id ? "Home" : "tab \(Self.short(owner))"))
        CantripHomeDelegations.shared.refresh(now: now())
    }

    /// These tabs may start nothing more here (another device has them, or this one left its cluster): their waits
    /// stop and their steps are cancelled. Nobody is woken, no tab and not Home. Returns how many there were.
    @discardableResult
    func dropAll(ofTabs tabs: Set<UUID>) -> Int {
        let waits = records.waits.filter { $0.tabID.map(tabs.contains) == true }
        let steps = records.steps.indices.filter { tabs.contains(records.steps[$0].tabID) && records.steps[$0].status == .scheduled }
        guard !waits.isEmpty || !steps.isEmpty else { return 0 }
        let running = waits.filter(Self.isRunning)
        records.waits.removeAll { wait in waits.contains { $0.id == wait.id } }
        noteEnded(waits)
        for index in steps { (records.steps[index].status, records.steps[index].finishedAt) = (.cancelled, now()) }
        persist() // First: what a stopped waiter still does finds no wait and no step.
        if !running.isEmpty {
            let rows = processes(fresh: true)
            for wait in running { Self.stop(pid: wait.pid, ownGroup: wait.ownGroup, rows: rows) }
        }
        for check in steps.compactMap({ records.steps[$0].handoffCheck }) { cancelledHandoffCheck(check) }
        Log.write("upcoming: dropped \(waits.count) wait(s) and \(steps.count) step(s) of tabs that run nothing here any more")
        notifyTabWaitsChanged(for: waits.compactMap(\.tabID))
        CantripHomeDelegations.shared.refresh(now: now())
        return waits.count + steps.count
    }

    // MARK: Ending waits

    /// How long a waiter may run past its `until` before Cantrip stops it (its own give-up comes first).
    static let deadlineGrace: TimeInterval = 300

    /// Ends each wait whose process has exited, or that is still running past its deadline: logs it,
    /// drops it and wakes the tab that started it with how it ended. A waiter that scheduled its own
    /// follow-up step (`cantrip schedule add` from inside it) has already said what comes next.
    func reapWaits() {
        guard !isReapingWaits else { return }
        isReapingWaits = true
        let date = now()
        var ended: [(RegisteredWait, String)] = []
        for wait in records.waits {
            if !Self.isRunning(wait) {
                ended.append((wait, exitDescription(wait)))
            } else if let until = wait.until, date > until.addingTimeInterval(Self.deadlineGrace) {
                Log.write("upcoming: wait \(Self.short(wait.id)) passed its deadline (\(Self.clock(until))); stopping process \(wait.pid)")
                Self.stop(pid: wait.pid, ownGroup: wait.ownGroup, rows: processes(fresh: true))
                ended.append((wait, "it was still waiting at its deadline (\(Self.clock(until))), so Cantrip stopped it"))
            }
        }
        guard !ended.isEmpty else {
            isReapingWaits = false
            return
        }
        let gone = Set(ended.map(\.0.id))
        records.waits.removeAll { gone.contains($0.id) }
        noteEnded(ended.map(\.0))
        persist()
        for (wait, how) in ended {
            Log.write("upcoming: wait \(Self.short(wait.id)) ended: \(how)")
            let exitCode: Int? = wait.statusPath
                .flatMap { Self.waitFile($0) }
                .flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            finishedWaits[wait.id] = FinishedWait(exitCode: exitCode, summary: how, finishedAt: date)
            if finishedWaits.count > 128 {
                let oldest = finishedWaits.sorted { $0.value.finishedAt < $1.value.finishedAt }.prefix(finishedWaits.count - 128)
                for (oldID, _) in oldest { finishedWaits.removeValue(forKey: oldID) }
            }
            let waitID = wait.id
            Task { @MainActor in
                await GoalEngine.shared.handleWaiterFinished(waitID: waitID, exitCode: exitCode, summary: how)
            }
            wake(wait, how: how)
        }
        isReapingWaits = false
        notifyTabWaitsChanged(for: ended.compactMap(\.0.tabID))
        CantripHomeDelegations.shared.refresh(now: date)
    }

    private static func isRunning(_ wait: RegisteredWait) -> Bool {
        guard let start = processStart(wait.pid) else { return false }
        return abs(start - wait.processStart) < 2
    }

    /// "process 14125 exited with status 0 after 8 min".
    private func exitDescription(_ wait: RegisteredWait) -> String {
        let status = wait.statusPath.flatMap { Self.waitFile($0) }
        let endedAt = status.flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate] as? Date } ?? now()
        let seconds = endedAt.timeIntervalSince(Date(timeIntervalSince1970: wait.processStart))
        let ran = seconds < 60 ? "\(max(Int(seconds), 1)) s" : Self.duration(seconds)
        guard wait.statusPath != nil else { return "process \(wait.pid) exited after about \(ran)" }
        guard let path = status, let text = try? String(contentsOfFile: path, encoding: .utf8),
              let code = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return "process \(wait.pid) ended without an exit status (it was stopped or killed) after about \(ran)"
        }
        return "process \(wait.pid) exited with status \(code) after \(ran)"
    }

    /// Queues the end of `wait` in the tab that started it (Home if that tab is gone).
    private func wake(_ wait: RegisteredWait, how: String) {
        let id = Self.short(wait.id)
        if let step = records.steps.first(where: { $0.waitID == wait.id }) {
            Log.write("upcoming: not waking a tab for wait \(id): its waiter scheduled step \(Self.short(step.id)) itself")
            return
        }
        guard let manager, let tabID = wait.tabID else {
            Log.write("upcoming: wait \(id) has no tab to wake (registered outside a tab)")
            return
        }
        var text = "\(Self.waitWakePrefix)“\(wait.title)” ended: \(how).)"
        if let output = wait.outputPath.flatMap({ Self.waitFile($0) }), let tail = Self.tail(of: output) {
            text += "\n\nIts last output (\(output)):\n```\n\(tail)\n```"
        }
        text += "\n\nDo the step it was waiting for now, or say why not."
        if let from = wait.movedFrom { text += "\n\n(\(from) started this wait and was closed, so it came to you. `cantrip tab read` shows that tab.)" }
        let session: ChatSession
        var notice: WaitNotice?
        if let tab = manager.managedSession(id: tabID), !manager.homeRuns.contains(where: { $0.id == tab.id }) {
            session = tab
            notice = WaitNotice(waitID: wait.id, title: wait.title, ended: "\(how), at \(Self.clock(now()))",
                                files: [wait.outputPath, wait.statusPath].compactMap { $0 })
        } else {
            session = manager.homeSession
            text += "\n\n(The tab that started this wait was closed, so it came to Home.)"
        }
        // A tab that's still working may take it in the running turn, fold it into an earlier
        // notice from the same waiter or drop it once the turn reads the result (`receiveWaitNotice`).
        if let notice { session.receiveWaitNotice(text, notice: notice) } else { session.submitRemote(text, mode: .queue) }
        Log.write("upcoming: delivered the end of wait \(id) to \(session.id == manager.homeSession.id ? "Home" : "its tab")")
    }

    /// A waiter's own existing file, only inside ~/.cache/Cantrip/home/waits/.
    private static func waitFile(_ path: String) -> String? {
        waitFolderPath(path).flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    /// The last 20 lines (at most 2 KB) of a waiter's output.
    private static func tail(of path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 2_048 ? size - 2_048 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        let text = lines.suffix(20).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    // MARK: Registering

    func addStep(_ step: ScheduledStep) throws -> ScheduledStep {
        guard !step.title.trimmingCharacters(in: .whitespaces).isEmpty,
              !step.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Failure(status: 400, message: "A step needs a title and a message.")
        }
        guard step.runAt > now().addingTimeInterval(-60) else { throw Failure(status: 400, message: "That time has passed.") }
        guard step.title.count <= 200, step.message.count <= 20_000 else {
            throw Failure(status: 400, message: "Keep the title under 200 characters and the message under 20,000.")
        }
        if let manager, manager.managedSession(id: step.tabID) == nil {
            throw Failure(status: 404, message: "No tab \(step.tabID.uuidString).")
        }
        records.steps.append(step)
        persist()
        Log.write("upcoming: scheduled step \(Self.short(step.id)) for \(Self.clock(step.runAt))"
                  + (step.waitID.map { " (from the waiter of wait \(Self.short($0)))" } ?? ""))
        return step
    }

    /// The running wait whose waiter is one of `processes` (a `cantrip schedule add` run inside it).
    func waitRunning(among processes: [Int32]) -> RegisteredWait? {
        records.waits.first { processes.contains($0.pid) && Self.isRunning($0) }
    }

    func addWait(_ wait: RegisteredWait) throws -> RegisteredWait {
        guard !wait.title.trimmingCharacters(in: .whitespaces).isEmpty, wait.title.count <= 200 else {
            throw Failure(status: 400, message: "A wait needs a title under 200 characters.")
        }
        guard let start = Self.processStart(wait.pid), abs(start - wait.processStart) < 2 else {
            throw Failure(status: 404, message: "Process \(wait.pid) isn't running.")
        }
        guard Self.processOwner(wait.pid) == getuid() else { throw Failure(status: 403, message: "That process isn't this user's.") }
        var wait = wait
        wait.outputPath = wait.outputPath.flatMap { Self.waitFile($0) }
        wait.statusPath = wait.statusPath.flatMap { Self.waitFolderPath($0) }
        if wait.runID == nil, let tabID = wait.tabID {
            wait.runID = manager?.managedSession(id: tabID)?.currentRunID
        }
        var affectedTabIDs: [UUID] = []
        for replaced in records.waits where replaced.pid == wait.pid {
            Log.write("upcoming: wait \(Self.short(wait.id)) replaces wait \(Self.short(replaced.id)) (same process)")
            if let oldTabID = replaced.tabID { affectedTabIDs.append(oldTabID) }
        }
        records.waits.removeAll { $0.pid == wait.pid }
        records.waits.append(wait)
        persist()
        Log.write("upcoming: registered wait \(Self.short(wait.id)) (process \(wait.pid)"
                  + (wait.tabID.map { ", tab \(Self.short($0))" } ?? ", no tab")
                  + (wait.until.map { ", until \(Self.clock($0))" } ?? "") + ")")
        if let tabID = wait.tabID { affectedTabIDs.append(tabID) }
        notifyTabWaitsChanged(for: affectedTabIDs)
        return wait
    }

    /// A path inside ~/.cache/Cantrip/home/waits/ (the file may not exist yet).
    private static func waitFolderPath(_ path: String) -> String? {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/Cantrip/home/waits").standardizedFileURL.path + "/"
        let standard = URL(fileURLWithPath: path).standardizedFileURL.path
        return standard.hasPrefix(folder) ? standard : nil
    }

    func describeMacJob(label: String, note: MacJobNote) throws {
        guard macJobs().jobs.contains(where: { $0.label == label }) else {
            throw Failure(status: 404, message: "No recurring LaunchAgent \(label) in ~/Library/LaunchAgents.")
        }
        guard !note.title.trimmingCharacters(in: .whitespaces).isEmpty, note.title.count <= 120 else {
            throw Failure(status: 400, message: "Give a title under 120 characters.")
        }
        records.macJobs[label] = note
        persist()
    }

    // MARK: Listing

    func items() -> [Item] {
        let date = now()
        var items: [Item] = []
        let tabTitles = Dictionary((manager?.sessions ?? []).map { ($0.id.uuidString, $0.title) }) { first, _ in first }
        func owner(_ tabID: UUID?) -> String {
            guard let tabID else { return "A tab" }
            if tabID == manager?.homeSession.id || manager?.homeRuns.contains(where: { $0.id == tabID }) == true { return "Cantrip Home" }
            return tabTitles[tabID.uuidString].map { "\($0) tab" } ?? "A closed tab"
        }

        for task in CantripHomeStore.shared.tasks where task.isScheduled {
            let paused = !task.enabled
            if !paused && task.nextRunAt == nil { continue }
            items.append(Item(
                id: "task:\(task.id.uuidString)", kind: .task, title: task.title, detail: nil,
                nextRunAt: paused ? nil : task.nextRunAt, schedule: task.schedule.summary, owner: "Cantrip Home",
                state: paused ? .paused : .scheduled, cancelLabel: paused ? nil : "Pause",
                confirm: paused ? nil : "Pause the Home task “\(task.title)”? It won't run until you resume it.",
                canResume: paused))
        }

        for step in records.steps where step.status == .scheduled {
            let waitingForHome = step.whenHomeIsQuiet && step.runAt <= date
            let who = owner(step.tabID)
            items.append(Item(
                id: "step:\(step.id.uuidString)", kind: .step, title: step.title,
                detail: waitingForHome ? "Waiting for Home's background runs to finish" : step.whenHomeIsQuiet
                    ? "Once Home's background runs have finished" : nil,
                nextRunAt: step.runAt, schedule: "Once", owner: who, ownerTabID: step.tabID.uuidString,
                state: waitingForHome ? .waiting : .scheduled, cancelLabel: "Cancel",
                confirm: step.handoffCheck != nil
                    ? "Cancel “\(step.title)”? Cantrip won't check this later proof at \(Self.clock(step.runAt)); the handoff keeps waiting."
                    : "Cancel “\(step.title)”? \(who == "Cantrip Home" ? "Cantrip Home" : "The \(who)") won't get this step at \(Self.clock(step.runAt))."))
        }

        let rows = processes()
        var shown: Set<Int32> = []
        // A wait whose process ended is logged and its tab woken, never just dropped from the list.
        reapWaits()
        for wait in records.waits {
            shown.insert(wait.pid)
            items.append(Item(
                id: "wait:\(wait.id.uuidString)", kind: .wait, title: wait.title, detail: wait.detail,
                nextRunAt: nil, schedule: wait.until.map { "Waiting, until \(Self.clock($0))" } ?? "Waiting",
                owner: owner(wait.tabID), ownerTabID: wait.tabID?.uuidString, state: .waiting, cancelLabel: "Stop",
                confirm: "Stop “\(wait.title)”? It stops waiting and won't do its next step."))
        }
        for job in UpcomingJobs.unregistered(in: rows, registered: shown, uid: getuid()) {
            let tab = Self.tabID(of: job.pid, rows: rows)
            let title = UpcomingNames.commandTitle(job.arguments) ?? UpcomingNames.humanize(job.name)
            items.append(Item(
                id: "job:\(job.pid):\(Int(Self.processStart(job.pid) ?? 0))", kind: .job, title: title,
                detail: "A background job a tab started without registering it",
                nextRunAt: nil, schedule: "Running for \(Self.duration(job.age))", owner: owner(tab),
                ownerTabID: tab?.uuidString, state: .waiting, cancelLabel: "Stop",
                confirm: "Stop “\(title)”? The job ends now and won't do whatever it was waiting to do."))
        }

        if let reminder = MuseLoginWatcher.shared.upcomingItem(now: date) { items.append(reminder) }
        if let updates = BackendUpdater.shared.upcomingItem(now: date) { items.append(updates) }

        let mac = macJobs()
        for job in mac.jobs {
            let paused = mac.state.disabled.contains(job.label) || !mac.state.loaded.contains(job.label)
            let note = records.macJobs[job.label]
            let title = note?.title ?? UpcomingNames.macJobTitle(label: job.label, ownNames: Self.ownNames)
            items.append(Item(
                id: "mac:\(job.label)", kind: .macJob, title: title, detail: note?.detail,
                nextRunAt: paused ? nil : MacLaunchJobs.nextRun(job.calendar, after: date),
                schedule: MacLaunchJobs.scheduleText(job), owner: "This Mac", state: paused ? .paused : .scheduled,
                cancelLabel: paused ? nil : "Pause",
                confirm: paused ? nil : "Pause “\(title)”? The Mac stops running it until you resume it. Its setup stays on the Mac.",
                canResume: paused))
        }
        return Self.sorted(items)
    }

    /// Next up (soonest first), then waiting, repeating and paused.
    static func sorted(_ items: [Item]) -> [Item] {
        func rank(_ item: Item) -> Int { ["next": 0, "waiting": 1, "repeating": 2, "paused": 3][item.group] ?? 4 }
        return items.sorted { lhs, rhs in
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            if let left = lhs.nextRunAt, let right = rhs.nextRunAt, left != right { return left < right }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    // MARK: Cancel and resume

    /// Cancels, stops or pauses one item, then says what happened.
    func cancel(_ id: String) throws -> String {
        let (kind, value) = Self.split(id)
        switch kind {
        case "task":
            guard let taskID = UUID(uuidString: value) else { break }
            let task = try CantripHomeStore.shared.update(id: taskID, update: CantripHomeTaskUpdate(title: nil, prompt: nil, enabled: false))
            return "Paused the Home task “\(task.title)”."
        case "step":
            guard let index = records.steps.firstIndex(where: { $0.id.uuidString == value && $0.status == .scheduled }) else { break }
            records.steps[index].status = .cancelled
            records.steps[index].finishedAt = now()
            persist()
            Log.write("upcoming: cancelled scheduled step \(value.prefix(8))")
            if let check = records.steps[index].handoffCheck { cancelledHandoffCheck(check) }
            return "Cancelled “\(records.steps[index].title)”."
        case "wait":
            guard let wait = records.waits.first(where: { $0.id.uuidString == value }) else { break }
            guard Self.isRunning(wait) else {
                // Ended before the cancel arrived: logged and its tab told like any other end.
                reapWaits()
                return "“\(wait.title)” had already finished."
            }
            Self.stop(pid: wait.pid, ownGroup: wait.ownGroup, rows: processes(fresh: true))
            records.waits.removeAll { $0.id == wait.id }
            noteEnded([wait])
            persist()
            Log.write("upcoming: stopped registered wait \(Self.short(wait.id)) (process \(wait.pid)); cancelled, so no tab is woken")
            if let tabID = wait.tabID { notifyTabWaitsChanged(for: [tabID]) }
            CantripHomeDelegations.shared.refresh(now: now())
            return "Stopped “\(wait.title)”."
        case "job":
            let parts = value.split(separator: ":")
            guard parts.count == 2, let pid = Int32(parts[0]), let start = Double(parts[1]) else { break }
            let rows = processes(fresh: true)
            guard let job = Self.detachedJobs(in: rows).first(where: { $0.pid == pid }),
                  let current = Self.processStart(pid), abs(current - start) < 2 else {
                throw Failure(status: 404, message: "That job has already finished.")
            }
            Self.stop(pid: pid, ownGroup: false, rows: rows)
            Log.write("upcoming: stopped a tab's background job")
            return "Stopped “\(UpcomingNames.commandTitle(job.arguments) ?? job.name)”."
        case "mac":
            guard let job = macJobs(fresh: true).jobs.first(where: { $0.label == value }) else { break }
            try MacLaunchJobs.pause(job)
            machine.forgetMacJobs()
            Log.write("upcoming: paused LaunchAgent \(job.label)")
            return "Paused “\(records.macJobs[job.label]?.title ?? UpcomingNames.macJobTitle(label: job.label, ownNames: Self.ownNames))”."
        default:
            break
        }
        throw Failure(status: 404, message: "That item isn't in Upcoming any more.")
    }

    func resume(_ id: String) throws -> String {
        let (kind, value) = Self.split(id)
        switch kind {
        case "task":
            guard let taskID = UUID(uuidString: value) else { break }
            let task = try CantripHomeStore.shared.update(id: taskID, update: CantripHomeTaskUpdate(title: nil, prompt: nil, enabled: true))
            return "Resumed the Home task “\(task.title)”."
        case "mac":
            guard let job = macJobs(fresh: true).jobs.first(where: { $0.label == value }) else { break }
            try MacLaunchJobs.resume(job)
            machine.forgetMacJobs()
            Log.write("upcoming: resumed LaunchAgent \(job.label)")
            return "Resumed “\(records.macJobs[job.label]?.title ?? UpcomingNames.macJobTitle(label: job.label, ownNames: Self.ownNames))”."
        default:
            break
        }
        throw Failure(status: 404, message: "Only paused Home tasks and Mac jobs can be resumed.")
    }

    static func split(_ id: String) -> (String, String) {
        guard let colon = id.firstIndex(of: ":") else { return ("", "") }
        return (String(id[..<colon]), String(id[id.index(after: colon)...]))
    }

    // MARK: Processes and launchd

    private func processes(fresh: Bool = false) -> [Int32: MachineJobs.ProcessRow] {
        machine.processes(fresh: fresh, now: now())
    }

    private func macJobs(fresh: Bool = false) -> (jobs: [MacLaunchJobs.Job], state: MacLaunchJobs.State) {
        machine.macJobs(fresh: fresh, now: now())
    }

    /// The account's own names, left out of LaunchAgent titles.
    static var ownNames: Set<String> {
        Set(([NSUserName()] + NSFullUserName().split(separator: " ").map(String.init)).map { $0.lowercased() })
    }

    /// Jobs a tab's Copilot shell started in the background (`detach`): a job wrapper's own
    /// command, skipping the wrappers themselves.
    static func detachedJobs(in rows: [Int32: MachineJobs.ProcessRow]) -> [MachineJobs.ProcessRow] {
        UpcomingJobs.unregistered(in: rows, registered: [], uid: getuid())
    }

    /// The tab whose agent started a job: the nearest ancestor with `CANTRIP_TAB_ID` (Copilot keeps
    /// it; its job wrappers don't). Nil once the agent that started it has exited.
    static func tabID(of pid: Int32, rows: [Int32: MachineJobs.ProcessRow]) -> UUID? {
        var current = pid
        for _ in 0..<6 {
            if let value = MachineJobs.environmentValue(MachineJobs.tabIDVariable, pid: current), let id = UUID(uuidString: value) {
                return id
            }
            guard let parent = rows[current]?.ppid, parent > 1 else { return nil }
            current = parent
        }
        return nil
    }

    /// SIGTERM to the process, everything it started and, for a wait Cantrip started, its group.
    static func stop(pid: Int32, ownGroup: Bool, rows: [Int32: MachineJobs.ProcessRow]) {
        var family = [pid]
        var index = 0
        while index < family.count {
            family += rows.values.filter { $0.ppid == family[index] }.map(\.pid)
            index += 1
        }
        if ownGroup { kill(-pid, SIGTERM) }
        for member in family.reversed() { kill(member, SIGTERM) }
    }

    static func processStart(_ pid: Int32) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    static func processOwner(_ pid: Int32) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_uid
    }

    nonisolated static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "h:mm a" : "EEE MMM d, h:mm a"
        return formatter.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(max(minutes, 1)) min" }
        if minutes < 48 * 60 { return "\(minutes / 60) h" }
        return "\(minutes / 1_440) days"
    }

    // MARK: CLI (`cantrip schedule`)

    func handle(_ request: [String: Any]) -> [String: Any] {
        do {
            switch request["action"] as? String {
            case "add":
                guard let title = request["title"] as? String, let message = request["message"] as? String,
                      let at = request["at"] as? Double, let rawTab = request["tab"] as? String,
                      let tab = UUID(uuidString: rawTab) else {
                    throw Failure(status: 400, message: "Give --at, --title, the message and the tab.")
                }
                var step = ScheduledStep(title: title, message: message, tabID: tab, runAt: Date(timeIntervalSince1970: at))
                step.whenHomeIsQuiet = request["whenHomeIsQuiet"] as? Bool ?? false
                step.deadline = (request["deadline"] as? Double).map(Date.init(timeIntervalSince1970:))
                step.waitID = waitRunning(among: (request["ancestors"] as? [Int] ?? []).map(Int32.init))?.id
                let saved = try addStep(step)
                return ["id": "step:\(saved.id.uuidString)",
                        "text": "Scheduled “\(saved.title)” for \(Self.clock(saved.runAt)) (step:\(saved.id.uuidString)). It's listed in Home's Upcoming; cancel it there or with `cantrip schedule cancel step:\(saved.id.uuidString)`."]
            case "wait":
                guard let title = request["title"] as? String, let pid = request["pid"] as? Int,
                      let start = Self.processStart(Int32(pid)) else {
                    throw Failure(status: 400, message: "Give --title and a running process.")
                }
                var wait = RegisteredWait(title: title, pid: Int32(pid), processStart: start)
                wait.detail = request["detail"] as? String
                wait.ownGroup = request["ownGroup"] as? Bool ?? false
                wait.tabID = (request["tab"] as? String).flatMap(UUID.init(uuidString:))
                wait.until = (request["until"] as? Double).map(Date.init(timeIntervalSince1970:))
                wait.outputPath = request["output"] as? String
                wait.statusPath = request["status"] as? String
                if request["holdDeploys"] as? Bool == true { wait.holdsDeploys = true }
                let saved = try addWait(wait)
                let holds = saved.holdsDeploys == true ? " Cantrip installs and restarts wait until it ends." : ""
                return ["id": "wait:\(saved.id.uuidString)",
                        "text": "Listed “\(saved.title)” (process \(pid)) in Home's Upcoming as wait:\(saved.id.uuidString).\(holds)"]
            case "describe":
                guard let label = request["label"] as? String, let title = request["title"] as? String else {
                    throw Failure(status: 400, message: "Give the LaunchAgent's label and --title.")
                }
                try describeMacJob(label: label, note: MacJobNote(title: title, detail: request["detail"] as? String))
                return ["text": "“\(label)” shows as “\(title)” in Upcoming."]
            case "cancel":
                return ["text": try cancel(request["id"] as? String ?? "")]
            case "resume":
                return ["text": try resume(request["id"] as? String ?? "")]
            case "list", nil:
                let items = items()
                let lines = items.map { item in
                    let when = item.nextRunAt.map { Self.clock($0) } ?? item.state.rawValue
                    return "\(item.id)\t\(when)\t\(item.title)\t\(item.schedule)\t\(item.owner)"
                }
                return ["text": lines.isEmpty ? "Nothing is scheduled." : lines.joined(separator: "\n"),
                        "items": items.map(\.json)]
            default:
                throw Failure(status: 400, message: "Unknown schedule action.")
            }
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    // MARK: Agent guidance

    /// Appended to every tab's system message (each backend) and Home's.
    nonisolated static func agentGuidance(command: String) -> String {
        """
        Future steps go through Cantrip, never a hidden timer. To do something later (check \
        tonight's results, report in the morning), schedule it: `\(command) schedule add --at 22:35 \
        --title "Compare tonight's runs with last night's" -- "what your future self should do"` \
        (also "+2h" or "2026-11-20 08:00"; add `--when-home-quiet --deadline 23:50` to wait for \
        Home's background runs). When it's due, Cantrip queues that message in this tab. Don't start \
        detached `sleep` scripts or wakers that post to a tab yourself. To wait for something to \
        happen (a Mac waking up, a deploy, a first event), start the waiter through Cantrip: \
        `\(command) schedule wait --title "Waits for the laptop to wake, then installs the update" \
        --until +48h -- /bin/bash waiter.sh`, or list one that's already running with `--pid PID`. \
        A waiter only has to exit once its condition holds: Cantrip then wakes this tab with its exit \
        status and last output (unless the waiter scheduled its own step), and stops it past --until. \
        If this tab is still working when it ends, the notice joins the running turn instead. \
        Titles say what it will do in plain words, without commands, paths or secrets. Everything \
        shows in Home's Upcoming list (Tasks) with when and who set it up, where the user can \
        cancel it; `\(command) schedule list` and `\(command) schedule cancel ID` do the same here.
        """
    }
}
