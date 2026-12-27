import Foundation

/// A question, permission ask, child tab, Muse request or handoff that waits for the user
/// (`prompts` in `GET /api/v1/actions/open`), with what its card in the chat is drawn from.
struct CantripWaitingPrompt: Decodable, Equatable, Identifiable {
    enum Content: Equatable {
        case input(CantripInputRequest)
        case child(CantripRemoteChildResult)
        case muse(CantripRemoteMuseRequest)
        case handoff(CantripRemoteHandoffResult)
    }

    let id: String
    /// The chat whose transcript shows it, and whose routes answer it.
    let sessionID: String
    let originTitle: String
    let content: Content

    var isInput: Bool { if case .input = content { true } else { false } }

    private enum CodingKeys: String, CodingKey { case id, type, sessionID, originTitle, input, child, muse, handoff }

    init(id: String, sessionID: String, originTitle: String, content: Content) {
        (self.id, self.sessionID, self.originTitle, self.content) = (id, sessionID, originTitle, content)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        sessionID = try values.decode(String.self, forKey: .sessionID)
        originTitle = try values.decodeIfPresent(String.self, forKey: .originTitle) ?? ""
        switch try values.decode(String.self, forKey: .type) {
        case "input": content = .input(try values.decode(CantripInputRequest.self, forKey: .input))
        case "child": content = .child(try values.decode(CantripRemoteChildResult.self, forKey: .child))
        case "muse": content = .muse(try values.decode(CantripRemoteMuseRequest.self, forKey: .muse))
        case "handoff": content = .handoff(try values.decode(CantripRemoteHandoffResult.self, forKey: .handoff))
        case let type: throw DecodingError.dataCorruptedError(forKey: .type, in: values, debugDescription: "Unknown prompt \(type)")
        }
    }

    /// A kind this build can't draw is left out; its tab still shows it.
    struct List: Decodable {
        let items: [CantripWaitingPrompt]
        private struct Item: Decodable {
            let value: CantripWaitingPrompt?
            init(from decoder: Decoder) throws { value = try? CantripWaitingPrompt(from: decoder) }
        }
        init(from decoder: Decoder) throws { items = try [Item](from: decoder).compactMap(\.value) }
    }
}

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
        let prompts = list.prompts?.items ?? []
        if openPrompts != prompts { openPrompts = prompts }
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

    /// Answers a question or permission ask from the Live pane, as its card in the chat does.
    func answer(_ prompt: CantripWaitingPrompt, _ request: CantripInputRequest, _ answer: CantripInputAnswer) async -> Bool {
        let accepted = await respondToInput(sessionID: prompt.sessionID, id: request.id, answer: answer,
                                            identity: usageIdentity, questionOnly: request.kind == "question")
        await refreshNow()
        // Also when it was refused: someone may have answered it on another device.
        await refreshOpenApprovals()
        return accepted
    }

    /// The pane closed: answered cards are done with.
    func closeApprovals() {
        if !approvalReceipts.isEmpty { approvalReceipts = [] }
        if approvalFocus != nil { approvalFocus = nil }
    }
}
