import Foundation

/// Every prompt besides the action cards that waits for the user's answer: what
/// `GET /api/v1/actions/open` lists as `prompts`, so clients show it first in the Live pane with the
/// chat's own card. Each one is answered at the route its chat card uses; nothing here can answer,
/// dismiss or expire one. Private tabs' prompts are never listed. Docs: docs/cluster.md "Action cards".
@MainActor
enum WaitingPrompts {
    /// Questions and permission asks (work is stopped on them), then child tabs, Muse requests and
    /// handoffs, each newest first where the prompt has a date.
    static func list(manager: SessionManager, now: Date = Date()) -> [[String: Any]] {
        inputs(manager) + children(manager) + muse(manager) + handoffs(manager, now: now)
    }

    /// Changes whenever the list does, and is empty while nothing waits.
    static func digest(_ prompts: [[String: Any]]) -> String {
        guard !prompts.isEmpty, let data = try? JSONSerialization.data(withJSONObject: prompts, options: .sortedKeys) else { return "" }
        var hasher = Hasher()
        hasher.combine(data)
        return String(UInt(bitPattern: hasher.finalize()), radix: 16)
    }

    /// The approvals' revision with the prompts': the approvals' own while no prompt waits.
    static func revision(_ approvals: String, _ prompts: [[String: Any]]) -> String {
        let digest = digest(prompts)
        return digest.isEmpty ? approvals : "\(approvals).p\(digest)"
    }

    private static func isShareable(_ session: ChatSession) -> Bool { !session.isPrivate && !session.isLocalPrivate }

    private static func item(_ type: String, id: UUID, session: UUID, title: String, _ payload: Any) -> [String: Any] {
        ["id": id.uuidString, "type": type, "sessionID": session.uuidString, "originTitle": title, type: payload]
    }

    private static func inputs(_ manager: SessionManager) -> [[String: Any]] {
        let runs = CantripHomeStore.shared.runner.runsNeedingInput
        let runTitles = Dictionary(runs.map { ($0.session.id, $0.run.label) }, uniquingKeysWith: { a, _ in a })
        var seen: Set<UUID> = []
        return (manager.managedSessions + runs.map(\.session)).filter { isShareable($0) && !$0.pendingInputs.isEmpty }.flatMap { session in
            RemoteControlServer.presentedInputs(session).filter { seen.insert($0.id).inserted }.map {
                item("input", id: $0.id, session: session.id, title: runTitles[session.id] ?? session.title, RemoteControlServer.inputObject($0))
            }
        }
    }

    private static func children(_ manager: SessionManager) -> [[String: Any]] {
        ChildTabStore.shared.records.values.filter(\.waitsForUser).sorted { $0.updatedAt > $1.updatedAt }.compactMap { child in
            // Its card is in the parent's chat, and its buttons go through the parent.
            guard let parent = manager.managedSession(id: child.parentID), isShareable(parent),
                  manager.managedSession(id: child.id).map(isShareable) != false else { return nil }
            return item("child", id: child.id, session: parent.id, title: parent.title, child.snapshot)
        }
    }

    private static func muse(_ manager: SessionManager) -> [[String: Any]] {
        MuseRequests.shared.cards.filter(\.isOpen).sorted { $0.updatedAt > $1.updatedAt }.map {
            item("muse", id: $0.id, session: manager.homeSession.id, title: manager.homeSession.title, $0.snapshot)
        }
    }

    private static func handoffs(_ manager: SessionManager, now: Date) -> [[String: Any]] {
        let delegations = CantripHomeDelegations.shared
        guard delegations.attachedManager === manager else { return [] }
        return delegations.allHandoffs.reversed().compactMap { handoff in
            guard handoff.waitsForUser(now: now), manager.managedSession(id: handoff.tabID).map(isShareable) != false,
                  let card = CantripHomeHandoffResult(handoff, now: handoff.finishedAt ?? now) else { return nil }
            let origin = handoff.originSessionID.flatMap { $0 == manager.familiarSession.id ? manager.familiarSession : nil } ?? manager.homeSession
            return item("handoff", id: handoff.id, session: origin.id, title: origin.title, card.snapshot)
        }
    }
}

extension ChildTab {
    static let keptOpenUnconfirmed = "Nothing to merge; open because its handoff's Done when isn't confirmed"
    static let leftUnmergedPrefix = "Left unmerged on "

    /// It goes no further until the user taps one of its buttons. A child that Cantrip tries again by
    /// itself, one the user already chose Leave for, and one whose question or approval card is listed
    /// on its own don't count.
    var waitsForUser: Bool {
        if stackedBaseLost == true, !state.isSettled { return true }
        guard checksRunning == nil, !waitsForApproval else { return false }
        switch state {
        case .conflict, .failed, .stopped: return true
        case .unmerged: return note?.hasPrefix(Self.leftUnmergedPrefix) != true
        case .finished:
            guard let note else { return false }
            return keepOpen != nil ? note == Self.keptOpenUnconfirmed : note.hasPrefix("Waiting: pre-merge check (")
                && (note.contains(ChildTabMerge.failedMark) || note.contains(ChildTabMerge.timedOutMark))
        case .working, .needsInput, .merging, .merged, .noChanges, .discarded, .requeued: return false
        }
    }
}

extension CantripHomeDelegation {
    /// It ended waiting on the user, and Cantrip still reads its tab's later turns for the answer
    /// (`recheckWindow`): it leaves when such a check finds it done, or waiting on something else.
    func waitsForUser(now: Date) -> Bool {
        guard isAgent != true, status == .completed, let finishedAt, now.timeIntervalSince(finishedAt) <= CantripHomeDoneWhen.recheckWindow else { return false }
        return CantripHomeProvedLater.waitingKind(doneWhenState, waiting: doneWhenWaiting, later: provedLater) == .user
    }
}
