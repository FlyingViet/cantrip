import Foundation

@MainActor
extension RemoteControlServer {
    /// Handles queue edit, merge, and reorder endpoints under `/api/v1/sessions/{id}/queue/...`.
    /// Returns true if the route was handled.
    func handleQueueManagementRoute(
        parts: [Substring],
        request: HTTPRequest,
        session: ChatSession,
        recentExchanges: Int?,
        on connection: RemoteRequestConnection
    ) -> Bool {
        guard parts.count >= 3, parts[1] == "queue" else { return false }
        guard let manager else {
            sendError(503, "Session manager unavailable.", on: connection)
            return true
        }

        // POST /api/v1/sessions/{id}/queue/merge
        if parts.count == 3, parts[2] == "merge" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return true
            }
            guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let ids = body["ids"] as? [String], ids.count >= 2 else {
                sendError(400, "Provide an `ids` array with at least two queued item or handoff IDs.", on: connection)
                return true
            }
            do {
                _ = try QueueManagementService.merge(
                    tabReference: session.id.uuidString,
                    itemReferences: ids,
                    text: body["text"] as? String,
                    summary: body["summary"] as? String,
                    clearDependsOn: body["clearDependsOn"] as? Bool == true,
                    from: nil,
                    manager: manager
                )
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as QueueManagementError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return true
        }

        // POST /api/v1/sessions/{id}/queue/reorder
        if parts.count == 3, parts[2] == "reorder" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return true
            }
            guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
                sendError(400, "Send a JSON object with `ids` (full order) or `id` + `toIndex`.", on: connection)
                return true
            }
            do {
                if let ids = body["ids"] as? [String] {
                    _ = try QueueManagementService.reorder(
                        tabReference: session.id.uuidString,
                        orderedReferences: ids,
                        from: nil,
                        manager: manager
                    )
                } else if let id = body["id"] as? String, let toIndex = body["toIndex"] as? Int {
                    _ = try QueueManagementService.reorder(
                        tabReference: session.id.uuidString,
                        moveReference: id,
                        toPosition: toIndex + 1,
                        from: nil,
                        manager: manager
                    )
                } else if let id = body["id"] as? String, let position = body["position"] as? Int {
                    _ = try QueueManagementService.reorder(
                        tabReference: session.id.uuidString,
                        moveReference: id,
                        toPosition: position,
                        from: nil,
                        manager: manager
                    )
                } else {
                    sendError(400, "Provide `ids` (full order) or `id` with `toIndex` (0-based) or `position` (1-based).", on: connection)
                    return true
                }
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as QueueManagementError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return true
        }

        // PATCH /api/v1/sessions/{id}/queue/{promptID} or POST /api/v1/sessions/{id}/queue/{promptID}/edit
        let isEdit = (parts.count == 3 && request.method == "PATCH")
            || (parts.count == 4 && parts[3] == "edit" && request.method == "POST")
        if isEdit {
            let promptRef = String(parts[2])
            guard UUID(uuidString: promptRef) != nil else {
                sendError(400, "queued message ID must be a UUID", on: connection)
                return true
            }
            guard let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let text = body["text"] as? String else {
                sendError(400, "Provide a JSON object with `text`.", on: connection)
                return true
            }
            do {
                _ = try QueueManagementService.edit(
                    tabReference: session.id.uuidString,
                    itemReference: promptRef,
                    text: text,
                    summary: body["summary"] as? String,
                    from: nil,
                    manager: manager
                )
                sendSession(session, recentExchanges: recentExchanges, on: connection)
            } catch let error as QueueManagementError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return true
        }

        return false
    }
}
