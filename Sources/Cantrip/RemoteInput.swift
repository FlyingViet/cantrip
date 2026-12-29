import Foundation

extension ChatSession {
    var chatInputRequest: InputRequestSnapshot? {
        pendingInputs.first { $0.kind == .question && $0.id == inputReplyID }
            ?? pendingInputs.first { $0.kind == .question }
    }

    func validateChatInput(id: UUID) throws {
        guard isStreaming, !isLocalPrivate, let request = inputRequests[id],
              request.isPending, request.snapshot.expiresAt > Date().timeIntervalSince1970 else {
            throw InputRequestError.unavailable
        }
        guard request.snapshot.kind == .question else { throw InputRequestError.invalidAnswer }
    }

    func respondInChat(id: UUID, text: String) throws {
        try validateChatInput(id: id)
        try respondToInput(id: id, answer: .init(decision: .submit, text: text), typed: true)
    }

    func receiveInput(_ request: BackendInputRequest) {
        guard isStreaming, !isLocalPrivate, request.isPending, inputRequests.count < 8 else {
            request.cancel()
            if inputRequests.count >= 8 { deliveryStatusForInput("Additional input was declined: answer the existing pending requests first.") }
            return
        }
        let id = request.snapshot.id
        // Which tab and backend asked, so prompts that reach the user can be traced (no details:
        // they can hold commands and paths, and a background window's title names what it shows).
        Log.write("input: \(request.snapshot.kind) from \(request.snapshot.source) in tab \(self.id.uuidString.prefix(8)) "
                  + "on \((runningBackendKind ?? effectiveBackendKind).rawValue): \(request.snapshot.logTitle)")
        inputRequests[id] = request
        turnProfiler?.inputWait(true)
        request.onResolved = { [weak self] in
            Task { @MainActor in self?.removeInput(id) }
        }
        guard request.isPending else { removeInput(id); return }
        pendingInputs = inputRequests.values.filter(\.isPending).map(\.snapshot).sorted { $0.expiresAt < $1.expiresAt }
        statusText = "Waiting for your input"
        if !isPrivate {
            WatchSurfaceStore.shared.publishInput(request.snapshot, sessionID: id, sessionTitle: title)
        }
        onInputNeeded?(request.snapshot)
        // Agent questions and approvals are open-ended: they stay on screen until answered, the
        // agent withdraws them, or the turn stops. Only requests with a hard outside limit expire.
        guard request.expires else { return }
        let delay = max(0, request.snapshot.expiresAt - Date().timeIntervalSince1970)
        inputExpiryTasks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } // check:allow-timer: fixed-lifetime input request
            catch is CancellationError { return }
            catch { Log.write("input: expiry timer failed"); return }
            guard let self, let pending = self.inputRequests[id] else { return }
            pending.expire()
            WatchSurfaceStore.shared.markInputResolved(requestID: id, status: "expired", detail: "No answer in time.")
            self.removeInput(id)
            self.deliveryStatusForInput("No answer arrived before this request's time limit, so it closed as unanswered.")
        }
    }

    /// `typed`: the answer is a chat message the user wrote, not a control in the question's card.
    func respondToInput(id: UUID, answer: InputRequestAnswer, typed: Bool = false) throws {
        guard isStreaming, !isLocalPrivate, let request = inputRequests[id] else { throw InputRequestError.unavailable }
        try request.respond(answer)
        let resolvedStatus: String = switch answer.decision {
        case .approve: "approved"
        case .deny: "denied"
        case .submit: "submitted"
        case .cancel: "cancelled"
        case .unanswered: "expired"
        }
        WatchSurfaceStore.shared.markInputResolved(
            requestID: id,
            status: resolvedStatus,
            detail: answer.text
        )
        if request.snapshot.kind == .question, answer.decision == .submit, let text = answer.text {
            recordInputConversation(request.snapshot, answer: text, typed: typed)
        }
        removeInput(id)
    }

    func removeInput(_ id: UUID) {
        guard inputRequests.removeValue(forKey: id) != nil else { return }
        inputExpiryTasks.removeValue(forKey: id)?.cancel()
        pendingInputs.removeAll { $0.id == id }
        if pendingInputs.isEmpty { turnProfiler?.inputWait(false) }
        if inputReplyID == id { inputReplyID = nil }
        if let existing = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.inputSurfaceID(for: id)),
           existing.status == "active" {
            WatchSurfaceStore.shared.markInputResolved(requestID: id, status: "cancelled", detail: "Request closed.")
        }
        onInputResolved?(id)
        if pendingInputs.isEmpty, isStreaming { statusText = "Continuing..." }
    }

    func cancelInputs() {
        let requests = Array(inputRequests.values)
        for request in requests { request.cancel(); removeInput(request.snapshot.id) }
    }
}
