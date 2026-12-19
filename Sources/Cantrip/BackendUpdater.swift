import Darwin
import Foundation

/// Keeps each backend's CLI current with its own `update` command (docs/remote-control.md "Keeping
/// the CLIs up to date"): every 6 hours between 9 AM and 9 PM, at once when a run fails because its CLI
/// is too old, and on Update now. A backend with a run going waits for it (Copilot only downloads
/// beside the copy that's running, so it never waits). After an update Cantrip checks the CLI the
/// way Settings › Backends does; if that check fails it points the install back at the old version
/// (Claude Code's and Codex's version links, a saved copy of Antigravity's binary), alerts, and
/// skips that version for a day. Every attempt is in Cantrip.log (`backend-update:`).
final class BackendUpdater {
    static let shared = BackendUpdater()
    static var interval: TimeInterval = 6 * 3_600
    /// A version that failed its check isn't tried again on schedule for this long.
    static var skipRetry: TimeInterval = 24 * 3_600
    static var updateTimeout: TimeInterval = 15 * 60
    /// Scheduled updates run in the day, when someone is around to notice a change.
    static let routineHours = 9..<21
    /// No scheduled update this close before a Home task's run.
    static var homeTaskMargin: TimeInterval = 20 * 60
    /// A failed check after an update is tried once more after this long.
    static var recheckDelay: TimeInterval = 5

    /// Why an update was asked for; a stronger reason replaces a weaker one that's waiting.
    enum Trigger: Int, Comparable {
        case scheduled, manual, outdated
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Result: Codable, Equatable {
        enum Outcome: String, Codable { case updated, upToDate, rolledBack, failed }
        var outcome: Outcome
        var from: String?
        var to: String?
        var at: String
        var message: String
    }

    /// Everything outside this class it uses, so tests can stand in for each.
    struct Hooks {
        var enabled: () -> Bool = { AppSettings.shared.backendAutoUpdate }
        var executable: (MonitoredBackend) -> String? = { BackendProbes.executable($0, settings: .shared) }
        var run: (String, [String], TimeInterval) -> ProcessRunner.Result? = { BackendProbes.run($0, $1, timeout: $2) }
        var probe: (MonitoredBackend, @escaping (BackendProbe) -> Void) -> Void = { backend, done in
            BackendProbes.probe(backend, copilotAccount: QuotaFetcher.fetchCopilotQuota, completion: done)
        }
        /// Whether the last check found it signed in, so an update that loses the sign-in counts as broken.
        var signedIn: (MonitoredBackend) -> Bool? = { BackendStatusMonitor.shared.status($0)?.signedIn }
        /// The run that keeps it from updating now ("a tab's Codex run"), or nil.
        var busy: (MonitoredBackend) -> String? = { _ in nil }
        /// The next Home task run, so a scheduled update doesn't land just before it.
        var nextHomeTask: () -> Date? = { nil }
        var clock: () -> Date = Date.init
        var calendar = Calendar.current
        var alert: (String, String) -> Void = { BackendStatusMonitor.shared.notify(title: $0, body: $1) }
        var changed: (MonitoredBackend, _ finished: Bool) -> Void = { backend, finished in
            BackendStatusMonitor.shared.updaterChanged(backend, finished: finished)
        }
    }

    private struct Saved: Codable {
        var checkedAt: [String: String] = [:]
        var results: [String: Result] = [:]
        /// A version that failed its check: when, and which.
        var skipped: [String: String] = [:]
        var skippedAt: [String: String] = [:]
    }

    var hooks: Hooks
    private let store: URL
    /// Saved copies of plain-file CLIs (Antigravity) while they update.
    private let copies: URL
    private let queue = DispatchQueue(label: "backend-updates", qos: .utility)
    private var saved = Saved()
    private var pending: [MonitoredBackend: Trigger] = [:]
    private var waiting: [MonitoredBackend: String] = [:]
    private var updating: Set<MonitoredBackend> = []
    private var timer: Timer?
    private var started = false

    init(store: URL = CantripPaths.cache("backend-updates.json"),
         copies: URL = CantripPaths.cache("backend-updates"), hooks: Hooks = Hooks()) {
        self.store = store
        self.copies = copies
        self.hooks = hooks
        if let data = try? Data(contentsOf: store), let loaded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = loaded
        }
    }

    /// Starts the schedule (a minute's tick; the first check of a backend comes 10 minutes after launch).
    func start(manager: SessionManager) {
        dispatchPrecondition(condition: .onQueue(.main))
        hooks.busy = { [weak manager] backend in
            MainActor.assumeIsolated {
                guard let manager, backend != .copilot else { return nil }
                let sessions = manager.sessions + manager.homeRuns + [manager.homeSession, manager.familiarSession, manager.homeBackgroundSession] + Array(manager.agentSessions.values)
                guard let running = sessions.first(where: { $0.isStreaming && $0.runningBackendKind == backend.kind }) else { return nil }
                let home = running.id == ChatSession.cantripHomeID || running.id == ChatSession.familiarID || running.id == ChatSession.cantripHomeBackgroundID
                    || running.isSpecialistAgent
                    || manager.homeRuns.contains(where: { $0.id == running.id })
                return home ? "Cantrip Home's \(backend.name) run" : "a tab's \(backend.name) run"
            }
        }
        hooks.nextHomeTask = {
            MainActor.assumeIsolated { CantripHomeStore.shared.tasks.filter { $0.enabled && $0.isScheduled }.compactMap(\.nextRunAt).min() }
        }
        let launched = hooks.clock()
        started = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.tick(scheduling: self.hooks.clock().timeIntervalSince(launched) >= 600)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: Asking for updates

    /// Asks for each backend that's due (`scheduling`), and retries the ones waiting.
    func tick(scheduling: Bool = true) {
        dispatchPrecondition(condition: .onQueue(.main))
        let now = hooks.clock()
        if hooks.enabled() {
            for backend in MonitoredBackend.allCases where scheduling && pending[backend] == nil && isDue(backend, now: now) {
                pending[backend] = .scheduled
            }
        } else {
            pending = pending.filter { $0.value != .scheduled }
            waiting = waiting.filter { pending[$0.key] != nil }
        }
        for backend in MonitoredBackend.allCases where pending[backend] != nil { attempt(backend) }
    }

    private func isDue(_ backend: MonitoredBackend, now: Date) -> Bool {
        let id = backend.rawValue
        if let skippedAt = saved.skippedAt[id].flatMap({ ISODate.date(from: $0) }), now.timeIntervalSince(skippedAt) < Self.skipRetry {
            return false
        }
        guard let last = saved.checkedAt[id].flatMap({ ISODate.date(from: $0) }) else { return true }
        return now.timeIntervalSince(last) >= Self.interval
    }

    /// Update now (`manual`), or a run failed because its CLI is too old (`outdated`). Returns what happens next.
    @discardableResult
    func request(_ backend: MonitoredBackend, _ trigger: Trigger) -> String {
        dispatchPrecondition(condition: .onQueue(.main))
        if updating.contains(backend) { return "\(backend.name) is updating now." }
        if trigger > (pending[backend] ?? .scheduled) || pending[backend] == nil { pending[backend] = trigger }
        if trigger == .outdated { Log.write("backend-update: \(backend.rawValue): a run says the CLI is too old; updating") }
        attempt(backend)
        if updating.contains(backend) { return "Updating \(backend.name)…" }
        return "\(backend.name) updates once \(waiting[backend] ?? "it can")."
    }

    /// Why a scheduled update can't start now, or nil. Asked-for ones only wait for a run.
    private func gate(_ backend: MonitoredBackend, _ trigger: Trigger, now: Date) -> String? {
        if let busy = hooks.busy(backend) { return "\(busy) finishes" }
        guard trigger == .scheduled else { return nil }
        let hour = hooks.calendar.component(.hour, from: now)
        if !Self.routineHours.contains(hour) { return "it's between 9 AM and 9 PM" }
        if let next = hooks.nextHomeTask(), next > now, next.timeIntervalSince(now) < Self.homeTaskMargin {
            return "the Home task due at \(Self.clock(next)) has started"
        }
        return nil
    }

    private func attempt(_ backend: MonitoredBackend) {
        guard let trigger = pending[backend], !updating.contains(backend) else { return }
        if let reason = gate(backend, trigger, now: hooks.clock()) {
            if waiting[backend] != reason {
                waiting[backend] = reason
                if trigger != .scheduled { Log.write("backend-update: \(backend.rawValue): waiting until \(reason)") }
                hooks.changed(backend, false)
            }
            return
        }
        pending[backend] = nil
        waiting[backend] = nil
        updating.insert(backend)
        hooks.changed(backend, false)
        let hooks = hooks, copies = copies, wasSignedIn = hooks.signedIn(backend), skipped = saved.skipped[backend.rawValue]
        queue.async {
            let result = Self.update(backend, trigger: trigger, hooks: hooks, copies: copies,
                                     wasSignedIn: wasSignedIn, skipped: skipped)
            DispatchQueue.main.async { self.finish(backend, result) }
        }
    }

    private func finish(_ backend: MonitoredBackend, _ result: Result) {
        let id = backend.rawValue
        updating.remove(backend)
        saved.checkedAt[id] = result.at
        saved.results[id] = result
        // A version that failed its check (even one too broken to say its number) waits a day.
        if result.outcome == .rolledBack || result.outcome == .failed && result.to != nil || result.message.contains("failed its check") {
            saved.skipped[id] = result.to ?? "unknown"
            saved.skippedAt[id] = result.at
        } else if result.outcome == .updated {
            saved.skipped[id] = nil
            saved.skippedAt[id] = nil
        }
        save()
        if result.outcome == .rolledBack || result.outcome == .failed && result.to != nil {
            hooks.alert(result.outcome == .rolledBack ? "\(backend.name) went back to \(result.from ?? "its old version")"
                        : "\(backend.name) \(result.to ?? "") failed its check", result.message)
        }
        hooks.changed(backend, true)
        // Asked for again while it ran.
        if pending[backend] != nil { attempt(backend) }
    }

    // MARK: Updating (off the main thread)

    private static func update(_ backend: MonitoredBackend, trigger: Trigger, hooks: Hooks, copies: URL,
                               wasSignedIn: Bool?, skipped: String?) -> Result {
        let at = { ISODate.string(from: hooks.clock()) }
        let name = backend.rawValue
        guard let path = hooks.executable(backend) else {
            return Result(outcome: .failed, at: at(), message: "\(backend.name) isn't installed on the Mac.")
        }
        let before = version(path, hooks: hooks)
        let restore = backend == .copilot ? nil : Restore.snapshot(path, version: before, backend: backend, folder: copies)
        Log.write("backend-update: \(name): running `\((path as NSString).lastPathComponent) update` (\(before ?? "version unknown")"
                  + ", \(trigger == .scheduled ? "scheduled" : trigger == .manual ? "asked for" : "a run says it's too old"))")
        let output = hooks.run(path, ["update"], updateTimeout)
        let after = version(path, hooks: hooks)
        let said = output.map { firstLine($0.text) } ?? "it didn't start"
        if let after, after == before {
            restore?.discard()
            guard output?.succeeded == true else {
                Log.write("backend-update: \(name): update failed at \(after): \(said)")
                return Result(outcome: .failed, from: before, at: at(), message: "The update didn't finish: \(said)")
            }
            Log.write("backend-update: \(name): up to date at \(after)")
            return Result(outcome: .upToDate, from: after, to: after, at: at(), message: "Up to date at \(after)")
        }
        let problem = after == nil ? "it didn't answer --version after updating (\(said))" : check(backend, hooks: hooks, wasSignedIn: wasSignedIn)
        if problem == nil, let after {
            restore?.discard()
            Log.write("backend-update: \(name): updated \(before ?? "?") -> \(after); its check passed")
            return Result(outcome: .updated, from: before, to: after, at: at(), message: "Updated \(before ?? "") → \(after)")
        }
        let reason = problem ?? "its check failed"
        let new = after ?? "The new version"
        guard let restore, restore.canRestore else {
            Log.write("backend-update: \(name): \(new) failed its check (\(reason)); nothing to go back to")
            let own = backend == .copilot ? " Copilot keeps its own versions, so Cantrip can't go back to \(before ?? "the old one")." : ""
            return Result(outcome: .failed, from: before, to: after, at: at(),
                          message: "\(new) failed its check: \(reason).\(own) Try Update now or reinstall \(backend.name).")
        }
        do {
            try restore.restore()
        } catch {
            Log.write("backend-update: \(name): couldn't go back to \(before ?? "?"): \(error.localizedDescription)")
            return Result(outcome: .failed, from: before, to: after, at: at(),
                          message: "\(new) failed its check (\(reason)), and going back to \(before ?? "the old version") failed: \(error.localizedDescription)")
        }
        let back = version(path, hooks: hooks)
        Log.write("backend-update: \(name): \(new) failed its check (\(reason)); went back to \(back ?? "?")")
        return Result(outcome: .rolledBack, from: back ?? before, to: after, at: at(),
                      message: "\(new) failed its check (\(reason)), so Cantrip went back to \(back ?? before ?? "the old version"). "
                        + (skipped == after ? "It failed before too; " : "") + "It tries again in a day.")
    }

    /// Settings › Backends' check, once more after a few seconds if it fails (a slow network isn't a broken CLI).
    private static func check(_ backend: MonitoredBackend, hooks: Hooks, wasSignedIn: Bool?) -> String? {
        func once() -> String? {
            let done = DispatchSemaphore(value: 0)
            var found: BackendProbe?
            hooks.probe(backend) { found = $0; done.signal() }
            guard done.wait(timeout: .now() + 120) == .success, let probe = found else { return "its check didn't finish" }
            if !probe.installed { return "the CLI isn't found any more" }
            if wasSignedIn == true, probe.signedIn != true {
                return probe.signedIn == false ? "it's signed out" : "its sign-in check failed: \(probe.problem ?? "no answer")"
            }
            return nil
        }
        guard let first = once() else { return nil }
        Thread.sleep(forTimeInterval: recheckDelay)
        return once() == nil ? nil : first
    }

    private static func version(_ path: String, hooks: Hooks) -> String? {
        guard let result = hooks.run(path, ["--version"], BackendProbes.versionTimeout), result.succeeded else { return nil }
        return BackendProbes.parseVersion(result.text)
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.isEmpty ? "no output" : String(line.prefix(200))
    }

    // MARK: Going back

    /// How to undo an update: the links on the way to the CLI and where each pointed (Claude Code's
    /// `~/.local/bin/claude` → `versions/X`, Codex's `standalone/current` → `releases/X`), or for a CLI
    /// that's a plain file (Antigravity), a copy (an APFS clone) taken before it updated.
    struct Restore {
        var links: [(path: String, target: String)]
        var copy: (saved: String, original: String)?

        static func snapshot(_ path: String, version: String?, backend: MonitoredBackend, folder: URL) -> Restore? {
            let links = linkChain(path)
            // The command itself is a link: an update moves a link. A plain file is replaced, so keep a copy.
            if links.contains(where: { $0.path == URL(fileURLWithPath: path).standardized.path }) { return Restore(links: links) }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return links.isEmpty ? nil : Restore(links: links) }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let saved = folder.appendingPathComponent("\(backend.rawValue)-\(version ?? "previous")").path
            try? FileManager.default.removeItem(atPath: saved)
            guard copyfile(path, saved, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL)) == 0 else { return nil }
            return Restore(links: links, copy: (saved, path))
        }

        /// Each symbolic link met while resolving `path`, in order, with its target as written.
        static func linkChain(_ path: String) -> [(path: String, target: String)] {
            var chain: [(String, String)] = []
            var current = URL(fileURLWithPath: path).standardized.path
            for _ in 0..<16 {
                let parts = URL(fileURLWithPath: current).pathComponents
                var prefix = "/"
                var next: String?
                for (index, part) in parts.enumerated().dropFirst() {
                    prefix = (prefix as NSString).appendingPathComponent(part)
                    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: prefix) else { continue }
                    chain.append((prefix, target))
                    let resolved = target.hasPrefix("/") ? target : ((prefix as NSString).deletingLastPathComponent as NSString).appendingPathComponent(target)
                    next = URL(fileURLWithPath: ([resolved] + parts[(index + 1)...]).joined(separator: "/")).standardized.path
                    break
                }
                guard let next else { break }
                current = next
            }
            return chain
        }

        /// The links that now point somewhere else, whose old targets are still there.
        private var movedLinks: [(path: String, target: String)] {
            links.filter { link in
                guard let now = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), now != link.target else { return false }
                let old = link.target.hasPrefix("/") ? link.target
                    : ((link.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(link.target)
                return FileManager.default.fileExists(atPath: old)
            }
        }

        var canRestore: Bool { !movedLinks.isEmpty || copy.map { FileManager.default.fileExists(atPath: $0.saved) } == true }

        /// Points each moved link back (a new link renamed over the old one), or puts the copy back.
        func restore() throws {
            let moved = movedLinks
            for link in moved {
                let temporary = link.path + ".cantrip-restore"
                try? FileManager.default.removeItem(atPath: temporary)
                try FileManager.default.createSymbolicLink(atPath: temporary, withDestinationPath: link.target)
                guard rename(temporary, link.path) == 0 else {
                    let error = String(cString: strerror(errno))
                    try? FileManager.default.removeItem(atPath: temporary)
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "\(link.path): \(error)"])
                }
            }
            if moved.isEmpty, let copy {
                let temporary = copy.original + ".cantrip-restore"
                try? FileManager.default.removeItem(atPath: temporary)
                guard copyfile(copy.saved, temporary, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL)) == 0,
                      rename(temporary, copy.original) == 0 else {
                    let error = String(cString: strerror(errno))
                    try? FileManager.default.removeItem(atPath: temporary)
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "\(copy.original): \(error)"])
                }
            }
        }

        func discard() {
            if let copy { try? FileManager.default.removeItem(atPath: copy.saved) }
        }
    }

    // MARK: Status

    /// What every client shows for `backend` (`BackendStatus.update`).
    func status(_ backend: MonitoredBackend, installed: Bool) -> BackendStatus.Update {
        dispatchPrecondition(condition: .onQueue(.main))
        let result = saved.results[backend.rawValue]
        var update = BackendStatus.Update(state: "idle", message: result?.message, at: result?.at,
                                          outcome: result?.outcome.rawValue, auto: hooks.enabled(), canUpdate: installed)
        if updating.contains(backend) {
            update.state = "updating"
            update.message = "Updating…"
            update.at = nil
            update.canUpdate = false
        } else if let reason = waiting[backend], let trigger = pending[backend] {
            update.state = "waiting"
            update.message = trigger == .scheduled ? "Next update check once \(reason)" : "Updates once \(reason)"
            update.at = nil
        }
        return update
    }

    /// Home's Upcoming: the next scheduled check, with what the last ones did.
    func upcomingItem(now: Date) -> HomeUpcoming.Item? {
        guard started, hooks.enabled() else { return nil }
        let due = MonitoredBackend.allCases.map { backend -> Date in
            let id = backend.rawValue
            let last = saved.checkedAt[id].flatMap({ ISODate.date(from: $0) }).map { $0.addingTimeInterval(Self.interval) } ?? now
            let skip = saved.skippedAt[id].flatMap({ ISODate.date(from: $0) }).map { $0.addingTimeInterval(Self.skipRetry) } ?? now
            return max(last, skip, now)
        }.min() ?? now
        let recent = MonitoredBackend.allCases.compactMap { backend -> String? in
            guard let result = saved.results[backend.rawValue], result.outcome != .upToDate else { return nil }
            return "\(backend.name): \(result.message)"
        }
        return HomeUpcoming.Item(
            id: "backends:update", kind: .reminder, title: "Keep the backend CLIs up to date",
            detail: "Runs Copilot's, Claude Code's, Codex's and Antigravity's own update when that backend has no run going, "
                + "checks the new version and goes back to the old one if the check fails."
                + (recent.isEmpty ? "" : " Last: " + recent.joined(separator: "; ")),
            nextRunAt: nextAllowed(after: due), schedule: "Every 6 hours, 9 AM–9 PM", owner: "Cantrip", state: .scheduled)
    }

    private func nextAllowed(after date: Date) -> Date {
        let hour = hooks.calendar.component(.hour, from: date)
        if Self.routineHours.contains(hour) { return date }
        let start = hooks.calendar.date(bySettingHour: Self.routineHours.lowerBound, minute: 0, second: 0, of: date) ?? date
        return start > date ? start : hooks.calendar.date(byAdding: .day, value: 1, to: start) ?? date
    }

    /// A run's failure that means its CLI is too old for the service. A usage-limit error's
    /// "Please upgrade your subscription" is about the plan, not the CLI.
    static func saysOutdated(_ message: String) -> Bool {
        if UsageLimit.isLimitError(message) { return false }
        let text = message.lowercased()
        return ["no longer supported", "outdated version", "upgrade required", "update required", "requires a newer version",
                "minimum supported version", "please update", "please upgrade", "update copilot cli"].contains { text.contains($0) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: store, options: .atomic)
    }

    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter.string(from: date)
    }
}
