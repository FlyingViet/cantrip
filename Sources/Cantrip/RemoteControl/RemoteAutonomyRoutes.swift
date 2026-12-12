import Foundation

extension RemoteControlServer {
    /// `/api/v1/home/goals`:
    /// - `GET /api/v1/home/goals[?revision=]`
    /// - `POST /api/v1/home/goals` (create)
    /// - `GET /api/v1/home/goals/<id>`
    /// - `POST /api/v1/home/goals/<id>/(pause|resume|cancel|evaluate|advance)`
    /// - `DELETE /api/v1/home/goals/<id>`
    @MainActor
    func handleHomeGoals(
        _ request: HTTPRequest,
        json: [String: Any]?,
        parts: [Substring],
        on connection: RemoteRequestConnection
    ) {
        let engine = goalEngine

        func sendList(extra: [String: Any] = [:], status: Int = 200) {
            var payload = engine.snapshotPayload()
            if extra.isEmpty, let rev = payload["revision"] as? String, request.query("revision") == rev {
                sendJSON(["unchanged": true, "revision": rev], on: connection)
                return
            }
            for (k, v) in extra { payload[k] = v }
            sendJSON(payload, status: status, on: connection)
        }

        if parts.count == 4 {
            switch request.method {
            case "GET":
                sendList()
            case "POST":
                guard request.body.count <= 32_768 else {
                    sendError(413, "Goal payload is too large.", on: connection)
                    return
                }
                Task { @MainActor in
                    do {
                        let proposal = try JSONDecoder().decode(GoalProposal.self, from: request.body)
                        let (created, _) = try engine.applyHomeBlock(proposal, originSessionID: nil, allowCommandPredicates: true)
                        let advanced = try await engine.advance(goalID: created.id)
                        sendList(extra: ["goal": advanced.json], status: 201)
                    } catch let error as CantripHomeError {
                        sendError(error.status, error.message, on: connection)
                    } catch {
                        sendError(400, "Invalid goal payload: \(error.localizedDescription)", on: connection)
                    }
                }
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard parts.count >= 5, let goalID = UUID(uuidString: String(parts[4])) else {
            sendError(404, "goal not found", on: connection)
            return
        }

        if parts.count == 5 {
            switch request.method {
            case "GET":
                guard let goal = engine.goal(id: goalID) else {
                    sendError(404, "goal not found", on: connection)
                    return
                }
                sendJSON(["goal": goal.json], on: connection)
            case "DELETE":
                do {
                    try engine.deleteGoal(id: goalID)
                    sendList(extra: ["deleted": true])
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not delete goal.", on: connection)
                }
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard parts.count == 6, request.method == "POST" else {
            sendError(request.method == "POST" ? 404 : 405,
                      request.method == "POST" ? "not found" : "method not allowed", on: connection)
            return
        }
        guard request.body.count <= 4_096 else {
            sendError(413, "Goal action body is too large.", on: connection)
            return
        }

        let action = String(parts[5])
        switch action {
        case "pause":
            do {
                let reason = json?["reason"] as? String
                let updated = try engine.pauseGoal(id: goalID, reason: reason)
                sendList(extra: ["goal": updated.json])
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not pause goal.", on: connection)
            }
        case "resume":
            Task { @MainActor in
                do {
                    _ = try engine.resumeGoal(id: goalID)
                    let updated = try await engine.advance(goalID: goalID)
                    sendList(extra: ["goal": updated.json])
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not resume goal.", on: connection)
                }
            }
        case "cancel":
            do {
                let updated = try engine.cancelGoal(id: goalID)
                sendList(extra: ["goal": updated.json])
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not cancel goal.", on: connection)
            }
        case "advance":
            Task { @MainActor in
                do {
                    let updated = try await engine.advance(goalID: goalID)
                    sendList(extra: ["goal": updated.json])
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not advance goal.", on: connection)
                }
            }
        case "evaluate":
            Task { @MainActor in
                do {
                    guard let current = engine.goal(id: goalID) else {
                        sendError(404, "goal not found", on: connection)
                        return
                    }
                    let milestoneID = (json?["milestoneID"] as? String)
                        ?? current.milestones.first(where: { $0.status == .running || $0.status == .ready })?.id
                    guard let milestoneID else {
                        sendError(409, "No active or ready milestone to evaluate.", on: connection)
                        return
                    }
                    let updated = try await engine.evaluateMilestone(goalID: goalID, milestoneID: milestoneID)
                    sendList(extra: ["goal": updated.json])
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not evaluate goal milestone.", on: connection)
                }
            }
        case "telemetry":
            Task { @MainActor in
                do {
                    let milestoneID = json?["milestoneID"] as? String
                    let commitSHA = json?["commitSHA"] as? String
                    let (snapshot, updated) = try await engine.captureTelemetry(
                        goalID: goalID, milestoneID: milestoneID, commitSHA: commitSHA
                    )
                    sendList(extra: ["snapshot": snapshot.json, "goal": updated.json])
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not capture goal telemetry.", on: connection)
                }
            }
        default:
            sendError(404, "not found", on: connection)
        }
    }

    /// `/api/v1/home/decisions`:
    /// - `GET /api/v1/home/decisions[?revision=]`
    /// - `POST /api/v1/home/decisions` (create async 1-tap decision attached to a goal milestone)
    /// - `POST /api/v1/home/decisions/<id>/resolve` (`{"optionID": "...", "source": "..."}`)
    @MainActor
    func handleHomeDecisions(
        _ request: HTTPRequest,
        json: [String: Any]?,
        parts: [Substring],
        on connection: RemoteRequestConnection
    ) {
        let engine = goalEngine

        func sendList(extra: [String: Any] = [:], status: Int = 200) {
            var payload = engine.decisionsSnapshotPayload()
            if extra.isEmpty, let rev = payload["revision"] as? String, request.query("revision") == rev {
                sendJSON(["unchanged": true, "revision": rev], on: connection)
                return
            }
            for (k, v) in extra { payload[k] = v }
            sendJSON(payload, status: status, on: connection)
        }

        if parts.count == 4 {
            switch request.method {
            case "GET":
                sendList()
            case "POST":
                guard request.body.count <= 16_384 else {
                    sendError(413, "Decision payload is too large.", on: connection)
                    return
                }
                do {
                    let proposal = try JSONDecoder().decode(GoalDecisionProposal.self, from: request.body)
                    guard let goalID = proposal.goalID else {
                        sendError(400, "Decision payload requires goalID.", on: connection)
                        return
                    }
                    let (decision, goal) = try engine.enqueueDecision(goalID: goalID, proposal: proposal)
                    sendList(extra: ["decision": decision.json, "goal": goal.json], status: 201)
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(400, "Invalid decision payload: \(error.localizedDescription)", on: connection)
                }
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard parts.count == 6, parts[5] == "resolve",
              let decisionID = UUID(uuidString: String(parts[4])) else {
            sendError(404, "decision not found", on: connection)
            return
        }
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard request.body.count <= 4_096, let optionID = json?["optionID"] as? String else {
            sendError(400, "Send {\"optionID\": \"...\"}.", on: connection)
            return
        }
        let source = (json?["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            do {
                let (decision, goal) = try await engine.resolveDecision(
                    decisionID: decisionID,
                    optionID: optionID,
                    selectedBy: (source?.isEmpty == false ? source! : "Remote")
                )
                var extra: [String: Any] = ["decision": decision.json, "goal": goal.json]
                extra["goals"] = engine.snapshotPayload()["goals"]
                sendList(extra: extra)
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, "Could not resolve decision.", on: connection)
            }
        }
    }

    /// Apple Watch P-256 signed decision endpoints (`/api/v1/watch/decisions`,
    /// `/api/v1/watch/decisions/<id>/resolve`) accepted on both tailnet and `:8799` Funnel.
    @MainActor
    func handleWatchDecisions(
        _ request: HTTPRequest,
        json: [String: Any]?,
        on connection: RemoteRequestConnection
    ) {
        let parts = request.path.split(separator: "/")
        let engine = goalEngine
        if parts.count == 4, request.method == "GET" {
            sendJSON(engine.watchPendingDecisionsPayload(), on: connection)
            return
        }
        if parts.count == 6, parts[5] == "resolve", request.method == "POST",
           let decisionID = UUID(uuidString: String(parts[4])) {
            // Watch requests authenticate via P-256 device signatures (no Bearer Authorization
            // header), so `json` passed from the Bearer fast-path may be nil — parse body directly.
            let parsedBody = json ?? ((try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any])
            guard request.body.count <= 2_048, let optionID = parsedBody?["optionID"] as? String else {
                sendError(400, "Send {\"optionID\": \"...\"}.", on: connection)
                return
            }
            Task { @MainActor in
                do {
                    let (decision, _) = try await engine.resolveDecision(
                        decisionID: decisionID,
                        optionID: optionID,
                        selectedBy: "Watch"
                    )
                    var body = engine.watchPendingDecisionsPayload()
                    body["resolved"] = true
                    body["decision"] = decision.watchJSON
                    sendJSON(body, on: connection)
                } catch let error as CantripHomeError {
                    sendError(error.status, error.message, on: connection)
                } catch {
                    sendError(500, "Could not resolve decision from Watch.", on: connection)
                }
            }
            return
        }
        sendError(request.method == "GET" || request.method == "POST" ? 404 : 405,
                  "not found", on: connection)
    }

    /// `/api/v1/home/leases`:
    /// - `GET /api/v1/home/leases[?revision=]`
    /// - `POST /api/v1/home/leases/acquire`
    /// - `POST /api/v1/home/leases/<id>/release`
    /// - `POST /api/v1/home/leases/<id>/renew`
    @MainActor
    func handleHomeLeases(
        _ request: HTTPRequest,
        json: [String: Any]?,
        parts: [Substring],
        on connection: RemoteRequestConnection
    ) {
        let leaseManager = resourceLeases

        func sendSnapshot(extra: [String: Any] = [:], status: Int = 200) {
            var payload = leaseManager.snapshotPayload()
            if extra.isEmpty, let rev = payload["revision"] as? String, request.query("revision") == rev {
                sendJSON(["unchanged": true, "revision": rev], on: connection)
                return
            }
            for (k, v) in extra { payload[k] = v }
            sendJSON(payload, status: status, on: connection)
        }

        if parts.count == 4 {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            sendSnapshot()
            return
        }

        if parts.count == 5, parts[4] == "acquire" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard request.body.count <= 4096, let body = json,
                  let resource = body["resource"] as? String else {
                sendError(400, "Send {\"resource\": \"...\", ...}.", on: connection)
                return
            }
            let owner = (body["ownerLabel"] as? String) ?? (body["owner"] as? String) ?? "Remote client"
            let ownerPID: Int32?
            if let rawPID = body["ownerPID"] as? Int {
                guard let exact = Int32(exactly: rawPID), exact > 1 else {
                    sendError(400, "ownerPID must be a valid positive 32-bit process ID (> 1).", on: connection)
                    return
                }
                ownerPID = exact
            } else {
                ownerPID = nil
            }
            let result = leaseManager.acquire(
                resource: resource,
                ownerLabel: owner,
                capacity: body["capacity"] as? Int,
                ttlSeconds: body["ttlSeconds"] as? Int ?? body["ttl"] as? Int,
                ownerTabID: (body["ownerTabID"] as? String).flatMap(UUID.init(uuidString:)),
                ownerGoalID: (body["ownerGoalID"] as? String).flatMap(UUID.init(uuidString:)),
                ownerMilestoneID: body["ownerMilestoneID"] as? String,
                ownerPID: ownerPID,
                requiresMemoryAdmission: body["requiresMemoryAdmission"] as? Bool,
                minFreeMemoryGB: (body["minFreeMemoryGB"] as? Double) ?? (body["minFreeMemoryGB"] as? Int).map(Double.init)
            )
            switch result {
            case .acquired(let lease):
                sendSnapshot(extra: ["lease": lease.json], status: 201)
            case .deniedCapacity(let name, let cap, let active, let holders):
                sendJSON([
                    "error": "Resource '\(name)' is at capacity (\(active)/\(cap)).",
                    "reason": "capacity",
                    "holders": holders.map(\.json),
                ], status: 409, on: connection)
            case .deniedMemoryPressure(let name, let memory):
                sendJSON([
                    "error": "Memory pressure (\(memory.pressureLevel.rawValue)) deferred '\(name)'.",
                    "reason": "memory_pressure",
                    "memory": memory.json,
                ], status: 503, on: connection)
            case .deniedHardwareGate(let name, let eval):
                sendJSON([
                    "error": "Hardware gate (\(eval.dominantStatus)) deferred '\(name)'.",
                    "reason": "hardware_gate",
                    "hardwareGate": eval.json,
                ], status: 503, on: connection)
            case .invalid(let msg):
                sendError(400, msg, on: connection)
            }
            return
        }

        guard parts.count == 6, let leaseID = UUID(uuidString: String(parts[4])) else {
            sendError(404, "lease not found", on: connection)
            return
        }
        guard request.method == "POST" else {
            sendError(405, "method not allowed", on: connection)
            return
        }
        guard request.body.count <= 4_096 else {
            sendError(413, "Lease action body is too large.", on: connection)
            return
        }
        switch parts[5] {
        case "release":
            guard let released = leaseManager.release(id: leaseID) else {
                sendError(404, "lease not found", on: connection)
                return
            }
            sendSnapshot(extra: ["released": true, "lease": released.json])
        case "renew":
            let ttl = json?["ttlSeconds"] as? Int ?? json?["ttl"] as? Int
            guard let renewed = leaseManager.renew(id: leaseID, ttlSeconds: ttl) else {
                sendError(404, "lease not found", on: connection)
                return
            }
            sendSnapshot(extra: ["lease": renewed.json])
        default:
            sendError(404, "not found", on: connection)
        }
    }
}
