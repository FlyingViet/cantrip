import Foundation

/// "Checks running": work Cantrip does for a tab outside its conversation (a child tab's merge and
/// its pre-merge gates, the post-turn gate). A tab counts as busy only while its agent replies, so
/// without this a tab whose child merges, or a child whose retry runs `xcodebuild`, looks Idle.
/// Clients get it as `checksRunning` + `checksDetail` in the session list (additive: older clients
/// ignore it) and list the tab under Active with its own dot and label. It is not the
/// waiting-on-a-wait state (`isWaiting`): that tab parks on a `cantrip schedule wait`, this one has
/// Cantrip's own work running for it.
struct TabChecksState: Equatable, Sendable {
    static let label = "Checks running"
    /// One short line: "Merging · running checks (iOS launch gate)".
    let detail: String

    /// The state for one tab, from its own child record (when it is a child), its children's
    /// records and its post-turn gate. Nil when nothing runs for it.
    static func resolve(own: ChildTab?, children: [ChildTab], postTurnGate: (running: Bool, label: String?) = (false, nil)) -> TabChecksState? {
        if let own, let detail = ownDetail(own) { return TabChecksState(detail: detail) }
        // The newest child merging holds this tab's queue: say which one and what runs.
        if let child = children.last(where: { ownDetail($0) != nil }), let detail = ownDetail(child) {
            return TabChecksState(detail: "Child tab “\(child.title)” · \(detail)")
        }
        if postTurnGate.running {
            return TabChecksState(detail: "Running post-turn gate" + (postTurnGate.label.map { " (\($0))" } ?? ""))
        }
        return nil
    }

    /// A child's own line while its merge runs: its gates (`checksRunning`), else its merge.
    /// A conflict its parent was asked to resolve is the parent's turn, not background work.
    static func ownDetail(_ record: ChildTab) -> String? {
        if let checks = record.checksRunning, record.state == .finished || record.state == .merging { return checks }
        if record.state == .merging, !record.resolveRequested { return record.statusLine }
        return nil
    }

    /// What a child shows while `label` runs on its branch tip.
    static func gateDetail(_ record: ChildTab, label: String) -> String {
        "\(record.remote != nil ? "Pushing" : "Merging") · running checks (\(label))"
    }

    var snapshot: [String: Any] { ["checksRunning": true, "checksDetail": detail] }
}

@MainActor
extension ChildTabCoordinator {
    /// A gate started on the merging child's tip: the child (and its parent, whose queue it holds)
    /// show "Checks running" now, replacing a retry's previous failure until this attempt ends.
    func gateStarted(_ id: UUID, label: String) {
        let targets: [UUID]
        if landingLine.active.contains(id) {
            targets = landingLine.active
        } else if mergingChild == id {
            targets = [id]
        } else {
            return
        }
        for targetID in targets {
            guard var record = store.record(targetID),
                  record.state == .finished || record.state == .merging else { continue }
            let detail = TabChecksState.gateDetail(record, label: label)
            guard record.checksRunning != detail else { continue }
            record.checksRunning = detail
            Log.write("child-tabs: \"\(record.title)\" \(detail)")
            save(record)
            notifyChecks(record)
        }
    }

    /// The attempt ended: its result (or, for a quiet retry, the unchanged wait) shows again.
    func clearChecks(_ id: UUID) {
        guard var record = store.record(id), record.checksRunning != nil else { return }
        record.checksRunning = nil
        save(record)
        notifyChecks(record)
    }

    /// Republishes the child's and its parent's session-list entries (`checksRunning`).
    func notifyChecks(_ record: ChildTab) {
        for id in [record.id, record.parentID] {
            if let session = manager?.sessions.first(where: { $0.id == id }) {
                RemoteControlServer.notifySessionMutated(session)
            }
        }
    }

    /// What the session list says runs for `sessionID` outside its conversation (nil: nothing).
    func checksState(for sessionID: UUID, postTurnGate: (running: Bool, label: String?) = (false, nil)) -> TabChecksState? {
        TabChecksState.resolve(own: store.record(sessionID), children: store.children(of: sessionID), postTurnGate: postTurnGate)
    }
}

@MainActor
extension ChatSession {
    /// The post-turn gate running for this tab (`MainTabGate`), for `TabChecksState`.
    var postTurnGateActivity: (running: Bool, label: String?) {
        let entry = MainTabGateRuntimeStore.shared.entry(for: id)
        return (entry.status == .running, entry.gateLabel)
    }
}
