import Foundation

/// Action cards waiting for approval, from Home and every tab, for the Inspector's Live pane.
/// The list never carries a card's one-time approval value; approving goes through
/// `approveActionCard`, as it does in the transcript.
extension CantripRemoteModel {
    /// What Live shows, newest first: the open cards, and those answered since the pane opened.
    var shownApprovals: [CantripRemoteActionCard] {
        let open = Set(openApprovals.map(\.id))
        return (openApprovals + approvalReceipts.filter { !open.contains($0.id) })
            .sorted { ($0.createdAt ?? $0.updatedAt) > ($1.createdAt ?? $1.updatedAt) }
    }

    /// Opens the Live pane, on `id`'s card when given. One already answered shows its receipt.
    func openApproval(_ id: String?) {
        approvalFocus = id
        approvalRequest = UUID()
        Task { await refreshOpenApprovals() }
    }

    /// A child tab waiting for its repository's merge checks opens that card.
    func openApproval(forRepository name: String?) {
        let checks = openApprovals.filter { $0.kind == "gates_trust" }
        openApproval((checks.first { $0.targetSummary == name } ?? checks.first)?.id)
    }

    /// Reads the list when the Mac's revision of it moved, whether or not the pane is open: the
    /// button that opens the pane shows the count. A failed read is tried again at the next poll.
    func refreshOpenApprovals() async {
        guard isConfigured, !approvalsRefreshInFlight else { return }
        approvalsRefreshInFlight = true
        defer { approvalsRefreshInFlight = false }
        let generation = configurationGeneration
        guard let list = try? await performHistoryRead({ try await $0.openActionCards() }),
              generation == configurationGeneration else { return }
        let previous = openApprovals, open = Set(list.actions.map(\.id))
        if openApprovals != list.actions { openApprovals = list.actions }
        syncedHomeRevisions.approvals = list.revision
        approvalReceipts.removeAll { open.contains($0.id) }
        // Answered here or on another device while the pane shows it, or before its alert was opened.
        var answered = homeInspectorViewers > 0 ? previous.map(\.id).filter { !open.contains($0) } : []
        if let focus = approvalFocus, !open.contains(focus), !answered.contains(focus) { answered.append(focus) }
        for id in answered where !approvalReceipts.contains(where: { $0.id == id }) {
            guard let card = try? await performHistoryRead({ try await $0.actionCard(id: id) }),
                  generation == configurationGeneration else { continue }
            approvalReceipts.append(card)
        }
    }

    /// The pane closed: answered cards are done with.
    func closeApprovals() {
        if !approvalReceipts.isEmpty { approvalReceipts = [] }
        if approvalFocus != nil { approvalFocus = nil }
    }
}
