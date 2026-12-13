import Foundation

extension RemoteControlServer {
    /// Handles `/api/v1/sessions/<sessionID>/checkpoints[/{checkpointID}/(diff|revert)]`.
    /// All git diff and revert I/O runs off `@MainActor` and off `DispatchQueue.global` on
    /// `TurnCheckpointEngine.workPool`, keeping remote HTTP endpoints completely non-blocking.
    @MainActor
    func handleSessionCheckpoints(
        _ request: HTTPRequest,
        json: [String: Any]?,
        session: ChatSession,
        subpath: [Substring],
        on connection: RemoteRequestConnection
    ) {
        guard !session.isPrivate, !session.isLocalPrivate, session.id != ChatSession.privateLocalID else {
            sendError(404, "session not found", on: connection)
            return
        }
        let sessionID = session.id
        let store = session.stateStoreOverride ?? StateStore.shared

        // `GET /api/v1/sessions/<id>/checkpoints`
        if subpath.count == 2 {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            connection.trace.enter(.encodeWait)
            TurnCheckpointEngine.workPool.async { [weak self] in
                guard let self else { return }
                let items = store.turnCheckpoints(sessionID: sessionID, limit: 50)
                let body: [String: Any] = ["checkpoints": items.map(\.json)]
                self.sendJSON(body, on: connection)
            }
            return
        }

        guard subpath.count == 4,
              let checkpointID = UUID(uuidString: String(subpath[2])) else {
            sendError(404, "checkpoint not found", on: connection)
            return
        }

        let action = String(subpath[3])
        switch action {
        case "diff":
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let pathFilter = request.query("path")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedFilter = (pathFilter?.isEmpty == false) ? pathFilter : nil
            connection.trace.enter(.encodeWait)
            TurnCheckpointEngine.workPool.async { [weak self] in
                guard let self else { return }
                guard let checkpoint = store.turnCheckpoint(id: checkpointID, sessionID: sessionID) else {
                    self.sendError(404, "checkpoint not found", on: connection)
                    return
                }
                do {
                    let response = try TurnCheckpointEngine.computeDiff(for: checkpoint, pathFilter: normalizedFilter)
                    self.sendJSON(response.json, on: connection)
                } catch let error as TurnCheckpointError {
                    self.sendError(error.statusCode, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, "Could not compute turn diff: \(error.localizedDescription)", on: connection)
                }
            }

        case "revert":
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard !session.isStreaming else {
                sendError(409, "Wait for the active turn to finish before reverting files.", on: connection)
                return
            }
            guard request.body.count <= 8_192 else {
                sendError(413, "Revert request body is too large.", on: connection)
                return
            }
            let body = json ?? [:]
            let scope = (body["scope"] as? String) ?? "turn"
            let path = body["path"] as? String
            let force = body["force"] as? Bool ?? false
            connection.trace.enter(.encodeWait)
            TurnCheckpointEngine.workPool.async { [weak self] in
                guard let self else { return }
                guard let checkpoint = store.turnCheckpoint(id: checkpointID, sessionID: sessionID) else {
                    self.sendError(404, "checkpoint not found", on: connection)
                    return
                }
                do {
                    let result = try TurnCheckpointEngine.revert(
                        checkpoint: checkpoint,
                        scope: scope,
                        path: path,
                        force: force,
                        store: store
                    )
                    Log.write("checkpoints: reverted \(result.revertedFiles.count) file(s) from checkpoint \(checkpointID.uuidString.prefix(8)) in tab \(sessionID.uuidString.prefix(8))")
                    self.sendJSON(result.json, on: connection)
                } catch TurnCheckpointError.conflict(let conflictingFiles) {
                    let payload: [String: Any] = [
                        "conflict": true,
                        "conflictingFiles": conflictingFiles,
                        "error": TurnCheckpointError.conflict(conflictingFiles: conflictingFiles).localizedDescription,
                    ]
                    self.sendJSON(payload, status: 409, on: connection)
                } catch let error as TurnCheckpointError {
                    self.sendError(error.statusCode, error.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, "Could not revert checkpoint: \(error.localizedDescription)", on: connection)
                }
            }

        default:
            sendError(404, "not found", on: connection)
        }
    }
}
