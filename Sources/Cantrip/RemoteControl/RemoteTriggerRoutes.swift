import Foundation

// MARK: - Event Triggers & HMAC Webhook Receiver HTTP Routes

extension RemoteControlServer {
    /// Authenticated management routes: `GET|POST /api/v1/home/triggers`,
    /// `POST /api/v1/home/triggers/{id}/toggle|test`, `DELETE /api/v1/home/triggers/{id}`.
    func handleHomeTriggers(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "/").dropFirst(4).map(String.init)
        Task { @MainActor in
            let first = parts.first
            let second = parts.count > 1 ? parts[1] : nil
            switch (request.method, parts.count, first, second) {
            case ("GET", 0, _, _):
                let list = EventTriggerEngine.shared.list().map { $0.publicSnapshot(includeSecret: false) }
                self.sendJSON(["triggers": list], on: connection)

            case ("POST", 0, _, _):
                guard request.body.count <= 16_384 else {
                    self.sendError(413, "Trigger request too large.", on: connection)
                    return
                }
                do {
                    let proposal = try JSONDecoder().decode(EventTriggerCreateProposal.self, from: request.body)
                    let created = try EventTriggerEngine.shared.add(proposal)
                    self.sendJSON(["ok": true, "trigger": created.publicSnapshot(includeSecret: created.kind == .webhook)], status: 201, on: connection)
                } catch let err as EventTriggerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(400, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let rawID?, "toggle"):
                guard let id = UUID(uuidString: rawID),
                      let enabled = request.json?["enabled"] as? Bool else {
                    self.sendError(400, "Send {\"enabled\": true|false}.", on: connection)
                    return
                }
                do {
                    let updated = try EventTriggerEngine.shared.setEnabled(id: id, enabled: enabled)
                    self.sendJSON(["ok": true, "trigger": updated.publicSnapshot(includeSecret: false)], on: connection)
                } catch let err as EventTriggerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let rawID?, "test"):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid trigger ID.", on: connection)
                    return
                }
                do {
                    let record = try EventTriggerEngine.shared.test(id: id, samplePayload: request.json)
                    self.sendJSON(["ok": true, "fired": true, "summary": record.summary], on: connection)
                } catch let err as EventTriggerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("DELETE", 1, let rawID?, _):
                guard let id = UUID(uuidString: rawID) else {
                    self.sendError(400, "Invalid trigger ID.", on: connection)
                    return
                }
                do {
                    try EventTriggerEngine.shared.remove(id: id)
                    self.sendJSON(["ok": true, "removed": rawID], on: connection)
                } catch let err as EventTriggerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            default:
                self.sendError(404, "not found", on: connection)
            }
        }
    }

    /// Dedicated HMAC-SHA256 webhook endpoint: `POST /api/v1/webhooks/{triggerID}`.
    /// Uses per-trigger rotatable 256-bit HMAC signatures (never shared Remote bearer token, never URL query tokens).
    func handleWebhookTrigger(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        guard parts.count == 1, let id = UUID(uuidString: parts[0]) else {
            sendError(404, "Webhook trigger not found.", on: connection)
            return
        }
        Task { @MainActor in
            do {
                let record = try EventTriggerEngine.shared.receiveWebhook(
                    triggerID: id,
                    method: request.method,
                    path: request.path,
                    headers: request.headers,
                    body: request.body
                )
                self.sendJSON([
                    "ok": true,
                    "fired": record != nil,
                    "status": record != nil ? "accepted" : "suppressed_by_cooldown_or_dedupe",
                ], status: 202, on: connection)
            } catch let err as EventTriggerError {
                self.sendError(err.status, err.localizedDescription, on: connection)
            } catch {
                self.sendError(500, error.localizedDescription, on: connection)
            }
        }
    }
}
