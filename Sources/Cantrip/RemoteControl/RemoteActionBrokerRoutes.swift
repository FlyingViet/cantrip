import Foundation

// MARK: - Approval-Gated Action Broker HTTP Routes

extension RemoteControlServer {
    /// This device's waiting prompts, then those of tabs other devices run.
    @MainActor
    func waitingPrompts() -> [[String: Any]] {
        AwayTabs.mergePrompts(into: manager.map { WaitingPrompts.list(manager: $0) } ?? [])
    }

    /// `GET /api/v1/actions`: list recent and open Action Broker cards.
    /// `GET /api/v1/actions/open`: every card still waiting, newest first, without the one-time approval value,
    /// and as `prompts` everything else that waits for the user (`WaitingPrompts`).
    /// `POST /api/v1/actions/{id}/approve`: explicitly approve & execute (bound to exact `revision` + `payloadDigest` + human gesture).
    /// Without a proof it answers 403 `needs-proof` at once; `confirm: "mac"` asks on this Mac's screen and answers 202.
    /// `POST /api/v1/actions/{id}/challenge`: what an iPhone signs into its proof, and whether it may approve here.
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
                let list = ActionBroker.shared.allCards().filter { includeNonce || !ActionBroker.shared.staysOnThisMac($0) }.map { $0.snapshot(includeApprovalNonce: includeNonce) }
                self.sendJSON(["actions": list], on: connection)

            case ("GET", 1, "open"?, _):
                let actions = AwayTabs.mergeCards(into: ActionBroker.shared.openSnapshot(onThisMac: isLocalPanel))
                let prompts = self.waitingPrompts()
                self.sendJSON(["actions": actions, "prompts": prompts,
                               "revision": WaitingPrompts.revision(AwayTabs.approvalsRevision(ActionBroker.shared.revision), prompts)], on: connection)

            case ("GET", 1, let rawID?, _):
                guard let id = UUID(uuidString: rawID), let card = ActionBroker.shared.card(id: id),
                      includeNonce || !ActionBroker.shared.staysOnThisMac(card) else {
                    self.sendError(404, "Action card not found.", on: connection)
                    return
                }
                self.sendJSON(["action": card.snapshot(includeApprovalNonce: includeNonce)], on: connection)

            case ("POST", 2, let rawID?, "approve"):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid action card ID.", on: connection)
                    return
                }
                guard request.body.count <= 65_536, let body = request.json,
                      let revision = body["revision"] as? Int,
                      let payloadDigest = body["payloadDigest"] as? String else {
                    self.sendError(400, "Send {\"revision\": N, \"payloadDigest\": \"...\"}.", on: connection)
                    return
                }
                // The bearer token alone isn't enough here: it takes LocalClientKey, a signed Watch, the owner's
                // iPhone proving itself, or the owner answering on this Mac, asked for with `confirm: "mac"`.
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
                } else if let proof = body["proof"] {
                    // The owner's iPhone, on any network: what it signed names this card and this revision.
                    guard let currentCard = ActionBroker.shared.card(id: id), currentCard.isOpen else {
                        self.sendError(404, "Action card not found or no longer open.", on: connection)
                        return
                    }
                    do {
                        executorLabel = try PhoneCardProof.check(proof, card: currentCard, revision: revision, digest: payloadDigest)
                    } catch {
                        let refusal = PhoneCardProof.answer(error)
                        self.sendError(refusal.status, refusal.message, on: connection)
                        return
                    }
                    gesture = "phone"
                    effectiveNonce = currentCard.approvalNonce
                } else if body["confirm"] as? String == "mac" {
                    do {
                        let asked = try ActionBroker.shared.askOnThisMac(
                            id: id, revision: revision, payloadDigest: payloadDigest,
                            executorLabel: "\((body["executor"] as? String ?? "Cantrip").prefix(40)) (confirmed on the Mac)")
                        self.sendJSON(["ok": true, "action": asked.snapshot(includeApprovalNonce: false)], status: 202, on: connection)
                    } catch {
                        self.sendError((error as? ActionBrokerError)?.status ?? 500, error.localizedDescription, on: connection)
                    }
                    return
                } else {
                    guard let currentCard = ActionBroker.shared.card(id: id), currentCard.isOpen else {
                        self.sendError(404, "Action card not found or no longer open.", on: connection)
                        return
                    }
                    self.sendJSON(["error": ActionBroker.waysToApprove, "code": "needs-proof"], status: 403, on: connection)
                    return
                }
                do {
                    let updated = try await ActionBroker.shared.approve(
                        id: id,
                        revision: revision,
                        payloadDigest: payloadDigest,
                        approvalNonce: effectiveNonce,
                        gesture: gesture,
                        executorLabel: executorLabel,
                        phoneProofVerified: gesture == "phone"
                    )
                    self.sendJSON(["ok": true, "action": updated.snapshot(includeApprovalNonce: includeNonce)], on: connection)
                } catch let error as ActionBrokerError {
                    self.sendError(error.status, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let rawID?, "challenge"):
                guard let id = UUID(uuidString: rawID), ActionBroker.shared.card(id: id)?.isOpen == true else {
                    self.sendError(404, "Action card not found or no longer open.", on: connection)
                    return
                }
                do {
                    self.sendJSON(try PhoneCardProof.challenge(signerId: request.json?["signerId"] as? String), on: connection)
                } catch {
                    let refusal = PhoneCardProof.answer(error)
                    self.sendError(refusal.status, refusal.message, on: connection)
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
