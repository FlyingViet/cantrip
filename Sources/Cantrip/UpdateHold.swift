import Foundation

/// A staged Cantrip update installs only once nothing is running (`Headless.watchForUpdates`): the
/// restart stops every turn's backend, and with it the turn's background agents and shells. A tab
/// that chains background waits for hours would hold the update indefinitely, so once one has
/// waited `noticeDelay`, Cantrip names the tabs holding it (log and `cantrip status`) and tells
/// each running turn, once per build, to reach a stop the restart can't hurt: remaining waits
/// handed to `cantrip schedule wait` (which survives it) and the turn ended. Nothing is
/// interrupted; the update still installs only when everything is idle.
@MainActor
final class UpdateHold {
    static var noticeDelay: TimeInterval = 20 * 60

    private(set) var build: String?
    private(set) var since: Date?
    /// What holds the update now, each with why ("“CrazyGame” (working)").
    private(set) var holders: [String] = []
    private var loggedSummary: String?

    /// Runs with each update check. `build` names the update waiting to install (nil: none).
    func check(build: String?, sessions: [ChatSession], homeJobs: Int, now: Date = Date()) {
        guard let build else {
            (self.build, since, holders, loggedSummary) = (nil, nil, [], nil)
            return
        }
        if build != self.build { (self.build, since, loggedSummary) = (build, now, nil) }
        let busy = sessions.filter(\.holdsRestart)
        holders = busy.map(Self.describe)
            + (homeJobs > 0 ? ["Cantrip Home (\(homeJobs) background job\(homeJobs == 1 ? "" : "s"))"] : [])
        guard let since, now.timeIntervalSince(since) >= Self.noticeDelay, !holders.isEmpty else { return }
        for session in busy where session.isStreaming { session.noteUpdateWaiting(build: build) }
        let summary = holders.joined(separator: ", ")
        guard summary != loggedSummary else { return }
        loggedSummary = summary
        Log.write("engine: update \(build) has waited \(Int(now.timeIntervalSince(since) / 60)) min; held by \(summary)")
    }

    /// `cantrip status`: the update and what it's waiting on (nil while none waits).
    var snapshot: [String: Any]? {
        guard let build, let since, !holders.isEmpty else { return nil }
        return ["build": build, "since": ISO8601DateFormatter().string(from: since), "heldBy": holders]
    }

    static func describe(_ session: ChatSession) -> String {
        let name = session.isPrivate || session.isLocalPrivate ? "a private tab" : "“\(session.notificationTitle)”"
        let why: String
        if !session.isStreaming {
            why = session.shell.isRunning ? "running a shell command"
                : session.journalError != nil ? "messages queued until run history can be saved again" : "messages queued"
        } else if !session.pendingInputs.isEmpty {
            why = "waiting for your answer"
        } else if session.isWaitingOnBackgroundWatchers {
            why = session.statusText.map { $0.prefix(1).lowercased() + $0.dropFirst() } ?? "background tasks running"
        } else {
            why = "working"
        }
        return "\(name) (\(why))"
    }
}
