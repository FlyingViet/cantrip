import Foundation

struct GracefulRestartError: LocalizedError, Equatable {
    let status: Int
    let message: String

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }

    var errorDescription: String? { message }
}

/// Coordinates safe, host-mediated graceful restarts requested by Cantrip Home or the terminal.
/// Enforces caller authorization, `AgentPolicy` quiet-window rules, polite draining (`when-idle`)
/// or clean checkpointing of running turns (`now`), and waits for Home's own active reply turn to
/// finish before exiting so replies are never cut off and interrupted tabs always resume first.
@MainActor
final class GracefulRestartCoordinator {
    static let shared = GracefulRestartCoordinator()

    enum Mode: String, Codable, Equatable {
        case whenIdle = "when-idle"
        case now
    }

    struct CheckpointSummary: Codable, Equatable {
        let restartedAt: Date
        let mode: Mode
        let reason: String
        let checkpointedTabIDs: [UUID]
        let checkpointedTabTitles: [String]
        let queuedItemCount: Int
    }

    struct PendingRestart: Equatable {
        let mode: Mode
        let reason: String
        let requestedAt: Date
        let requestedBy: UUID?
        var waitForHomeTurn: Bool
        var waitingOnQuietWindowRule: String?
    }

    private weak var services: HostServices?
    private weak var manager: SessionManager?
    private(set) var pending: PendingRestart?
    private var pollTimer: DispatchSourceTimer?
    private var notifiedSessions: Set<UUID> = []
    private var executing = false

    // Injectable dependencies for deterministic tests.
    var clock: () -> Date = Date.init
    var calendar: Calendar = .current
    var policyProvider: () -> AgentPolicyDocument = { AgentPolicyStore.shared.current() }
    var homeJobsProvider: () -> Int = { CantripHomeStore.shared.runner.jobs.count }
    var receiptURL: URL = CantripPaths.cache("recovery/graceful-restart.json")
    var pollInterval: TimeInterval = 5
    var replyGraceDelay: TimeInterval = 1.5
    var relaunchHandler: ((Bool) throws -> Void)?
    /// Right before a restart that nothing stops any more.
    var onRestart: (() -> Void)?
    /// Why the staged build may not be installed (see `VerificationStamp`); nil when it may.
    var stagedBuildProblem: () -> String? = { VerificationStamp.stagedBuildProblem() }
    /// Whether a deploy hold keeps restarts away (`DeployHolds`). The running host asks its
    /// monitor; anything else (tests) is clear unless it says otherwise.
    var deployReadiness: () -> DeployHoldMonitor.Readiness = { .clear }

    private init() {}

    func attach(services: HostServices) {
        self.services = services
        self.manager = services.manager
        deployReadiness = { DeployHoldMonitor.shared.readiness() }
    }

    /// What holds a restart besides running work: each active deploy hold, or the fleet check that
    /// hasn't answered yet.
    private func deployHoldDescriptions() -> [String] {
        switch deployReadiness() {
        case .clear: return []
        case .checking: return ["a check of the fleet for protected work"]
        case .held(let holds): return holds.map { "deploy hold \($0.summary)" }
        }
    }

    func attachForTesting(manager: SessionManager, services: HostServices? = nil) {
        self.services = services
        self.manager = manager
        resetForTesting()
    }

    func resetForTesting() {
        pollTimer?.cancel()
        pollTimer = nil
        pending = nil
        notifiedSessions.removeAll()
        executing = false
    }

    var hasPendingAfterHomeTurn: Bool {
        pending?.waitForHomeTurn == true
    }

    /// Evaluates whether `AgentPolicy` currently blocks a Cantrip restart (e.g. quiet windows).
    func policyDecision(at date: Date? = nil) -> AgentPolicyDecision {
        let policy = policyProvider()
        guard policy.enabled else { return AgentPolicyDecision() }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var context = AgentPolicyContext.current(workdir: home)
        context.now = date ?? clock()
        context.calendar = calendar
        let request = CantripHomeActionRequest(
            kind: .shell,
            command: "cantrip restart",
            cwd: home,
            paths: [],
            tool: "bash"
        )
        return policy.evaluate(request, context: context)
    }

    /// Requests a safe graceful restart.
    /// - Parameters:
    ///   - mode: `.whenIdle` waits for running tabs/jobs and any active quiet window to clear;
    ///           `.now` finishes Home's active reply (if invoked from Home), checkpoints all
    ///           running tabs cleanly, and restarts immediately (still respecting quiet windows).
    ///   - reason: Human-readable reason logged and stored in the checkpoint receipt.
    ///   - from: Calling tab ID (`nil` = terminal, `cantripHomeID` = attended Home chat).
    ///   - fromBlock: True when invoked from a fenced `cantrip-restart` Home block (which runs
    ///                at the end of Home's reply turn, so no separate CLI approval dialog ran).
    ///   - unverified: The caller's reason for installing a staged build the verification gate
    ///                 did not pass. Without one such a restart is refused; with one it is logged.
    @discardableResult
    func request(
        mode: Mode = .whenIdle,
        reason: String = "Requested by Cantrip Home",
        from callerID: UUID?,
        fromBlock: Bool = false,
        unverified: String? = nil
    ) throws -> [String: Any] {
        guard let manager else {
            throw GracefulRestartError(503, "Cantrip host isn't ready to restart yet.")
        }
        if let callerID {
            guard callerID == ChatSession.cantripHomeID else {
                throw GracefulRestartError(
                    403,
                    "Only Cantrip Home (attended chat) or a local terminal can initiate a graceful restart."
                )
            }
        }
        guard !executing else {
            throw GracefulRestartError(409, "A graceful restart is already in progress.")
        }
        do {
            try VerificationStamp.require(problem: stagedBuildProblem(), override: unverified, action: "cantrip restart")
        } catch let refusal as VerificationStamp.OverrideRequired {
            throw GracefulRestartError(412, refusal.message)
        }

        let cleanedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReason = cleanedReason.isEmpty ? "Graceful restart requested" : String(cleanedReason.prefix(200))
        let now = clock()
        let decision = policyDecision(at: now)
        let ruleHasHours = !(decision.rule?.hours ?? []).isEmpty

        if decision.verdict == .deny {
            if mode == .whenIdle, ruleHasHours {
                return armPending(
                    mode: .whenIdle,
                    reason: effectiveReason,
                    requestedBy: callerID,
                    waitForHomeTurn: false,
                    quietRuleID: decision.ruleID,
                    quietReason: decision.reason
                )
            }
            throw GracefulRestartError(403, decision.denial)
        }
        if decision.verdict == .ask {
            if mode == .whenIdle, ruleHasHours {
                return armPending(
                    mode: .whenIdle,
                    reason: effectiveReason,
                    requestedBy: callerID,
                    waitForHomeTurn: false,
                    quietRuleID: decision.ruleID,
                    quietReason: decision.reason
                )
            }
            if fromBlock || callerID != nil {
                throw GracefulRestartError(
                    403,
                    "Graceful restart requires approval right now (policy rule \(decision.ruleID): \(decision.reason)). "
                        + "Use `when-idle` to wait until the quiet window ends, or approve interactively."
                )
            }
        }

        let homeStreaming = callerID == ChatSession.cantripHomeID && manager.homeSession.isStreaming
        let busyHolders = busyDescriptions(excludingHome: callerID == ChatSession.cantripHomeID)
        // A deploy hold is never restarted over: --when-idle waits for it like running work.
        let deployHolders = deployHoldDescriptions()
        if mode == .now, !deployHolders.isEmpty {
            throw GracefulRestartError(
                409,
                "A deploy hold is active (\(deployHolders.joined(separator: ", "))), so Cantrip won't restart now. "
                    + "Use `when-idle` to restart once it ends, or end it (`cantrip deploy-hold list`)."
            )
        }

        switch mode {
        case .whenIdle:
            if !busyHolders.isEmpty {
                notifyRunningTabs(reason: effectiveReason)
                return armPending(
                    mode: .whenIdle,
                    reason: effectiveReason,
                    requestedBy: callerID,
                    waitForHomeTurn: homeStreaming,
                    quietRuleID: nil,
                    quietReason: nil
                )
            }
            if homeStreaming {
                return armPending(
                    mode: .whenIdle,
                    reason: effectiveReason,
                    requestedBy: callerID,
                    waitForHomeTurn: true,
                    quietRuleID: nil,
                    quietReason: nil
                )
            }
            return try scheduleImmediateCheckpointRestart(mode: .whenIdle, reason: effectiveReason)

        case .now:
            if homeStreaming {
                return armPending(
                    mode: .now,
                    reason: effectiveReason,
                    requestedBy: callerID,
                    waitForHomeTurn: true,
                    quietRuleID: nil,
                    quietReason: nil
                )
            }
            return try scheduleImmediateCheckpointRestart(mode: .now, reason: effectiveReason)
        }
    }

    /// Called by `ChatSession.finishStream` when Cantrip Home finishes its reply turn.
    func homeTurnFinished() {
        guard var current = pending, current.waitForHomeTurn else { return }
        current.waitForHomeTurn = false
        pending = current
        evaluatePending()
    }

    /// Re-evaluates an armed graceful restart (called periodically by timer or directly in tests).
    @discardableResult
    func evaluatePending() -> Bool {
        guard var current = pending, !executing else { return false }
        if current.waitForHomeTurn, manager?.homeSession.isStreaming == true {
            return false
        }
        current.waitForHomeTurn = false

        let decision = policyDecision()
        if decision.verdict == .deny || decision.verdict == .ask {
            current.waitingOnQuietWindowRule = decision.ruleID
            pending = current
            return false
        }
        current.waitingOnQuietWindowRule = nil
        pending = current

        if !deployHoldDescriptions().isEmpty { return false }
        if current.mode == .whenIdle {
            let holders = busyDescriptions(excludingHome: false)
            if !holders.isEmpty {
                notifyRunningTabs(reason: current.reason)
                return false
            }
        }

        pollTimer?.cancel()
        pollTimer = nil
        pending = nil
        do {
            _ = try scheduleImmediateCheckpointRestart(mode: current.mode, reason: current.reason)
            return true
        } catch {
            Log.write("graceful-restart: deferred restart could not proceed: \(error.localizedDescription)")
            return false
        }
    }

    func cancel(from callerID: UUID?) throws -> [String: Any] {
        if let callerID, callerID != ChatSession.cantripHomeID {
            throw GracefulRestartError(403, "Only Cantrip Home or a local terminal can cancel a pending graceful restart.")
        }
        guard let existing = pending else {
            return [
                "ok": true,
                "cancelled": false,
                "text": "No graceful restart is currently pending.",
            ]
        }
        pollTimer?.cancel()
        pollTimer = nil
        pending = nil
        notifiedSessions.removeAll()
        Log.write("graceful-restart: cancelled pending \(existing.mode.rawValue) restart")
        return [
            "ok": true,
            "cancelled": true,
            "text": "Cancelled pending graceful restart (\(existing.mode.rawValue)).",
        ]
    }

    func status() -> [String: Any] {
        let holders = busyDescriptions(excludingHome: false)
        let decision = policyDecision()
        let lastReceipt = readLastCheckpoint()
        var reply: [String: Any] = [
            "pending": pending != nil,
            "executing": executing,
            "busyCount": holders.count,
            "heldBy": holders,
            "quietWindowBlocked": decision.verdict == .deny,
        ]
        if decision.verdict == .deny || decision.verdict == .ask {
            reply["policyRule"] = decision.ruleID
            reply["policyReason"] = decision.reason
            reply["policyVerdict"] = decision.verdict.rawValue
        }
        if let pending {
            reply["mode"] = pending.mode.rawValue
            reply["reason"] = pending.reason
            reply["requestedAt"] = ISODate.string(from: pending.requestedAt)
            reply["waitingForHomeTurn"] = pending.waitForHomeTurn
            if let rule = pending.waitingOnQuietWindowRule { reply["waitingOnQuietWindowRule"] = rule }
        }
        if let lastReceipt {
            reply["lastCheckpoint"] = [
                "restartedAt": ISODate.string(from: lastReceipt.restartedAt),
                "mode": lastReceipt.mode.rawValue,
                "reason": lastReceipt.reason,
                "checkpointedTabs": lastReceipt.checkpointedTabTitles,
                "checkpointedTabCount": lastReceipt.checkpointedTabIDs.count,
                "queuedItemCount": lastReceipt.queuedItemCount,
            ]
        }
        var lines: [String] = []
        if let pending {
            lines.append("Graceful restart armed (\(pending.mode.rawValue)): \(pending.reason).")
            if pending.waitForHomeTurn { lines.append("- Waiting for Cantrip Home's active reply to finish.") }
            if let rule = pending.waitingOnQuietWindowRule { lines.append("- Waiting for quiet-window policy rule \(rule) to clear.") }
            if !holders.isEmpty { lines.append("- Held by: \(holders.joined(separator: ", ")).") }
        } else {
            lines.append("No graceful restart is pending.")
            if !holders.isEmpty { lines.append("Active work: \(holders.joined(separator: ", ")).") }
            else { lines.append("All tabs and Home background jobs are idle.") }
        }
        if decision.verdict == .deny {
            lines.append("Quiet window active (rule \(decision.ruleID)): \(decision.reason)")
        }
        if let lastReceipt {
            lines.append("Last graceful restart: \(ISODate.string(from: lastReceipt.restartedAt)) (\(lastReceipt.checkpointedTabIDs.count) active tab(s) checkpointed, \(lastReceipt.queuedItemCount) queued item(s)).")
        }
        reply["text"] = lines.joined(separator: "\n")
        return reply
    }

    func handleCLI(_ request: [String: Any]) -> [String: Any] {
        do {
            let from: UUID?
            do {
                from = try QueueManagementService.parseVerifiedCaller(from: request)
            } catch let error as QueueManagementError {
                throw GracefulRestartError(error.status, error.message)
            }
            switch request["action"] as? String {
            case "status":
                return status()
            case "cancel":
                return try cancel(from: from)
            case "request", nil:
                let modeRaw = (request["mode"] as? String)?.lowercased() ?? Mode.whenIdle.rawValue
                guard let mode = Mode(rawValue: modeRaw) else {
                    throw GracefulRestartError(400, "Restart mode must be `when-idle` or `now`.")
                }
                let reason = request["reason"] as? String ?? "Graceful restart requested"
                return try self.request(mode: mode, reason: reason, from: from, fromBlock: false,
                                        unverified: request["unverified"] as? String)
            default:
                throw GracefulRestartError(400, "Unknown restart action. Use `cantrip restart [--when-idle|--now] | status | cancel`.")
            }
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    /// Synchronously checkpoints all managed sessions, writes the restart receipt, flushes all
    /// `RunJournal`s, and returns the summary. Separated from relaunch so tests can verify
    /// checkpointing without exiting the test process.
    @discardableResult
    func performCheckpoint(mode: Mode, reason: String) -> CheckpointSummary {
        guard let manager else {
            return CheckpointSummary(
                restartedAt: clock(),
                mode: mode,
                reason: reason,
                checkpointedTabIDs: [],
                checkpointedTabTitles: [],
                queuedItemCount: 0
            )
        }
        HomeUpcoming.shared.stop()
        var checkpointedIDs: [UUID] = []
        var checkpointedTitles: [String] = []
        var totalQueued = 0
        for session in manager.managedSessions {
            totalQueued += session.queued.count
            if session.checkpointForGracefulShutdown(gracefulRestart: true) {
                checkpointedIDs.append(session.id)
                let label = (session.isPrivate || session.isLocalPrivate) ? "a private tab" : session.title
                checkpointedTitles.append(label)
            }
        }
        let summary = CheckpointSummary(
            restartedAt: clock(),
            mode: mode,
            reason: reason,
            checkpointedTabIDs: checkpointedIDs,
            checkpointedTabTitles: checkpointedTitles,
            queuedItemCount: totalQueued
        )
        writeCheckpointReceipt(summary)
        for error in RunJournal.drainForTermination() {
            Log.write("graceful-restart: journal drain failed code=\((error as NSError).code)")
        }
        Log.write("graceful-restart: checkpointed \(checkpointedIDs.count) active tab(s) and \(totalQueued) queued item(s)")
        return summary
    }

    func readLastCheckpoint() -> CheckpointSummary? {
        guard let data = try? Data(contentsOf: receiptURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(CheckpointSummary.self, from: data)
    }

    // MARK: - Internal helpers

    private func armPending(
        mode: Mode,
        reason: String,
        requestedBy: UUID?,
        waitForHomeTurn: Bool,
        quietRuleID: String?,
        quietReason: String?
    ) -> [String: Any] {
        let state = PendingRestart(
            mode: mode,
            reason: reason,
            requestedAt: clock(),
            requestedBy: requestedBy,
            waitForHomeTurn: waitForHomeTurn,
            waitingOnQuietWindowRule: quietRuleID
        )
        pending = state
        startPolling()
        let holders = busyDescriptions(excludingHome: waitForHomeTurn)
        var messageParts: [String] = []
        if waitForHomeTurn {
            messageParts.append("finishing Cantrip Home's current reply")
        }
        if let quietRuleID {
            let suffix = quietReason.map { " (\($0))" } ?? ""
            messageParts.append("quiet-window rule \(quietRuleID)\(suffix) to clear")
        }
        if mode == .whenIdle, !holders.isEmpty {
            messageParts.append("running work to finish (\(holders.joined(separator: ", ")))")
        }
        let detail = messageParts.isEmpty ? "ready to checkpoint" : "waiting for " + messageParts.joined(separator: " and ")
        Log.write("graceful-restart: armed (\(mode.rawValue)) — \(detail)")
        var reply: [String: Any] = [
            "ok": true,
            "state": "armed",
            "mode": mode.rawValue,
            "reason": reason,
            "waitingForHomeTurn": waitForHomeTurn,
            "heldBy": holders,
            "text": "Graceful restart armed (\(mode.rawValue)): \(detail). Active turns and queues will be checkpointed cleanly before restarting.",
        ]
        if let quietRuleID { reply["waitingOnQuietWindowRule"] = quietRuleID }
        return reply
    }

    private func scheduleImmediateCheckpointRestart(mode: Mode, reason: String) throws -> [String: Any] {
        let decision = policyDecision()
        if decision.verdict == .deny {
            throw GracefulRestartError(403, decision.denial)
        }
        executing = true
        pollTimer?.cancel()
        pollTimer = nil
        pending = nil
        let activeTabs = (manager?.managedSessions ?? []).filter { $0.isStreaming && !$0.isPrivate }
        let queuedCount = (manager?.managedSessions ?? []).reduce(0) { $0 + $1.queued.count }
        let activeLabels = activeTabs.map { $0.isLocalPrivate ? "a private tab" : $0.title }

        let perform = { [weak self] in
            guard let self else { return }
            self.onRestart?()
            _ = self.performCheckpoint(mode: mode, reason: reason)
            do {
                if let custom = self.relaunchHandler {
                    try custom(true)
                } else {
                    try self.defaultRelaunch()
                }
            } catch {
                self.executing = false
                Log.write("graceful-restart: relaunch failed: \(error.localizedDescription)")
            }
        }
        if replyGraceDelay <= 0 {
            perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + replyGraceDelay) { // check:allow-timer: bounded reply flush grace before graceful restart exit
                perform()
            }
        }
        let checkpointNote = activeTabs.isEmpty
            ? "All tabs are idle"
            : "Checkpointing \(activeTabs.count) active tab(s) (\(activeLabels.joined(separator: ", ")))"
        return [
            "ok": true,
            "state": "restarting",
            "mode": mode.rawValue,
            "reason": reason,
            "checkpointedTabCount": activeTabs.count,
            "queuedItemCount": queuedCount,
            "text": "Graceful restart starting (\(mode.rawValue)). \(checkpointNote) and \(queuedCount) queued item(s); interrupted turns will resume first on startup.",
        ]
    }

    private func defaultRelaunch() throws {
        RemoteMaintenance.willRelaunch?() // While the server still answers: the member that watches a main device asks it.
        if HostMode.isHeadless {
            HeadlessHost.restartInPlace(gracefulRestart: true, alreadyCheckpointed: true)
        }
        services?.stop(gracefulRestart: true, alreadyCheckpointed: true)
        try RemoteMaintenance.relaunch(Bundle.main.bundleURL)
    }

    private func startPolling() {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let interval = max(pollInterval, 0.05)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                _ = self?.evaluatePending()
            }
        }
        timer.resume()
        pollTimer = timer
    }

    private func busyDescriptions(excludingHome: Bool) -> [String] {
        guard let manager else { return [] }
        let sessions = manager.sessions + (excludingHome ? [] : [manager.homeSession])
        let busy = sessions.filter(\.holdsRestart).map(UpdateHold.describe)
        let jobs = homeJobsProvider()
        return busy + (jobs > 0 ? ["Cantrip Home (\(jobs) background job\(jobs == 1 ? "" : "s"))"] : [])
            + deployHoldDescriptions()
    }

    private func notifyRunningTabs(reason: String) {
        guard let manager else { return }
        for session in manager.sessions where session.isStreaming && !notifiedSessions.contains(session.id) {
            notifiedSessions.insert(session.id)
            session.noteUpdateWaiting(build: "graceful restart (\(reason))")
        }
    }

    private func writeCheckpointReceipt(_ summary: CheckpointSummary) {
        do {
            try FileManager.default.createDirectory(
                at: receiptURL.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(summary).write(to: receiptURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: receiptURL.path)
        } catch {
            Log.write("graceful-restart: could not write receipt: \(error.localizedDescription)")
        }
    }
}

// MARK: - Cantrip Home `cantrip-restart` Protocol Block

struct CantripHomeRestartProposal: Decodable {
    let mode: String?
    let reason: String?
}

@MainActor
enum CantripHomeRestartBlocks {
    static func apply(
        _ payload: String,
        allowed: Bool,
        from callerID: UUID,
        coordinator: GracefulRestartCoordinator? = nil
    ) throws -> String {
        let coordinator = coordinator ?? .shared
        guard allowed, callerID == ChatSession.cantripHomeID else {
            throw CantripHomeError(403, "Only Cantrip Home chat can trigger a graceful restart.")
        }
        let proposal = try CantripHomeProtocol.decode(CantripHomeRestartProposal.self, from: payload)
        let rawMode = (proposal.mode ?? GracefulRestartCoordinator.Mode.whenIdle.rawValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let mode = GracefulRestartCoordinator.Mode(rawValue: rawMode) else {
            throw CantripHomeError(422, "`cantrip-restart` `mode` must be `when-idle` or `now`.")
        }
        let reason = proposal.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Requested in Cantrip Home"
        do {
            let reply = try coordinator.request(mode: mode, reason: reason, from: callerID, fromBlock: true)
            return reply["text"] as? String ?? "Graceful restart scheduled."
        } catch let error as GracefulRestartError {
            throw CantripHomeError(error.status, error.message)
        }
    }
}
