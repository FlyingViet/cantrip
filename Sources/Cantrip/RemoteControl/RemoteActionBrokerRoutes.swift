import Foundation

// MARK: - Approval-Gated Action Broker HTTP Routes

extension RemoteControlServer {
    /// `GET /api/v1/actions`: list recent and open Action Broker cards.
    /// `POST /api/v1/actions/{id}/approve`: explicitly approve & execute (bound to exact `revision` + `payloadDigest` + human gesture).
    /// `POST /api/v1/actions/{id}/edit`: update editable fields, bumping revision & digest and re-running Privacy Gate.
    /// `POST /api/v1/actions/{id}/cancel`: cancel an open action card.
    func handleActionBroker(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        Task { @MainActor in
            let first = parts.first
            let second = parts.count > 1 ? parts[1] : nil
            let isLocalPanel = LocalClientKey.matches(request.headers[LocalClientKey.header])
            let isWatchSigned: Bool = {
                guard WatchDeviceRegistry.isSigned(request.headers) else { return false }
                if case .success = self.watchDevices.verify(
                    method: request.method, target: request.rawTarget ?? request.target,
                    headers: request.headers, body: request.body
                ) { return true }
                return false
            }()
            let includeNonce = isLocalPanel || isWatchSigned

            switch (request.method, parts.count, first, second) {
            case ("GET", 0, _, _):
                let list = ActionBroker.shared.allCards().map { $0.snapshot(includeApprovalNonce: includeNonce) }
                self.sendJSON(["actions": list], on: connection)

            case ("GET", 1, let rawID?, _):
                guard let id = UUID(uuidString: rawID), let card = ActionBroker.shared.card(id: id) else {
                    self.sendError(404, "Action card not found.", on: connection)
                    return
                }
                self.sendJSON(["action": card.snapshot(includeApprovalNonce: includeNonce)], on: connection)

            case ("POST", 2, let rawID?, "approve"):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid action card ID.", on: connection)
                    return
                }
                guard request.body.count <= 8_192, let body = request.json,
                      let revision = body["revision"] as? Int,
                      let payloadDigest = body["payloadDigest"] as? String else {
                    self.sendError(400, "Send {\"revision\": N, \"payloadDigest\": \"...\"}.", on: connection)
                    return
                }
                // Bearer tokens alone cannot silently approve: require LocalClientKey, cryptographic Watch
                // device signature, or an explicit user-presence confirmation dialog on this Mac.
                let gesture: String
                let executorLabel: String
                let effectiveNonce: String
                if isLocalPanel {
                    guard let provided = (body["approvalNonce"] as? String) ?? request.headers["x-cantrip-approval-nonce"], !provided.isEmpty else {
                        self.sendError(403, "Missing single-use approvalNonce for local panel approval.", on: connection)
                        return
                    }
                    gesture = "mac_panel"
                    executorLabel = "Cantrip Home Window"
                    effectiveNonce = provided
                } else if isWatchSigned {
                    guard let provided = (body["approvalNonce"] as? String) ?? request.headers["x-cantrip-approval-nonce"], !provided.isEmpty else {
                        self.sendError(403, "Missing single-use approvalNonce for Watch approval.", on: connection)
                        return
                    }
                    gesture = "watch"
                    executorLabel = "Apple Watch"
                    effectiveNonce = provided
                } else {
                    guard let currentCard = ActionBroker.shared.card(id: id), currentCard.isOpen else {
                        self.sendError(404, "Action card not found or no longer open.", on: connection)
                        return
                    }
                    guard ActionBroker.shared.confirmRemotePresence(currentCard) else {
                        self.sendError(403, "Action Broker approval requires local user-presence confirmation or a signed Watch device.", on: connection)
                        return
                    }
                    gesture = "human_ui"
                    executorLabel = (body["executor"] as? String) ?? "Cantrip Remote UI (Mac Confirmed)"
                    effectiveNonce = currentCard.approvalNonce
                }
                do {
                    let updated = try await ActionBroker.shared.approve(
                        id: id,
                        revision: revision,
                        payloadDigest: payloadDigest,
                        approvalNonce: effectiveNonce,
                        gesture: gesture,
                        executorLabel: executorLabel
                    )
                    self.sendJSON(["ok": true, "action": updated.snapshot(includeApprovalNonce: includeNonce)], on: connection)
                } catch let error as ActionBrokerError {
                    self.sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let rawID?, "edit"):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid action card ID.", on: connection)
                    return
                }
                guard request.body.count <= 32_768, let body = request.json,
                      let rawPayload = body["payload"],
                      let payloadData = try? JSONSerialization.data(withJSONObject: rawPayload),
                      let decodedPayload = try? JSONDecoder().decode(ActionBrokerPayload.self, from: payloadData) else {
                    self.sendError(400, "Send {\"payload\": { ... }} with valid action fields.", on: connection)
                    return
                }
                do {
                    let updated = try ActionBroker.shared.edit(id: id, newPayload: decodedPayload)
                    self.sendJSON(["ok": true, "action": updated.snapshot(includeApprovalNonce: includeNonce)], on: connection)
                } catch let error as ActionBrokerError {
                    self.sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let rawID?, "cancel"):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid action card ID.", on: connection)
                    return
                }
                do {
                    let updated = try ActionBroker.shared.cancel(id: id, actor: "human_ui")
                    self.sendJSON(["ok": true, "action": updated.snapshot(includeApprovalNonce: includeNonce)], on: connection)
                } catch let error as ActionBrokerError {
                    self.sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            default:
                self.sendError(404, "not found", on: connection)
            }
        }
    }
}
