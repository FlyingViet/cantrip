import Foundation

/// What keeps a child tab open after a turn, though it isn't running: a wait it started that is
/// still going. A child whose work is in another repository has nothing to merge in its own
/// checkout, so without this its first turn that ends on a wait closes it as "Done · no code
/// changes", and the wait wakes a tab that doesn't know the work.
/// Docs: sessions-and-council.md "Child tabs".
extension ChildTabCoordinator {
    /// What the child's card says while one of its waits is open, or nil without one. The child
    /// counts as working until then: nothing is merged, and the wait's end starts its next turn.
    func openWaitNote(_ child: ChatSession) -> String? {
        guard child.upcomingSource.hasOpenWait(tab: child.id) else { return nil }
        return child.activeWaitSummary ?? "Waiting on a background wait"
    }

    /// A parked child whose waits are gone without waking it (cancelled) finishes like any other.
    /// Runs with Upcoming's 15 s check.
    func recheckParkedChildren() {
        for record in store.records.values where record.isParkedOnWait {
            guard let child = manager?.sessions.first(where: { $0.id == record.id }) else { continue }
            childChanged(child)
        }
    }
}

extension ChildTab {
    /// Its turn ended while a wait it started was still open (`note` names the wait).
    var isParkedOnWait: Bool { state == .working && note != nil }
}
