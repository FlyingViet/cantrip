import Foundation
import Network

extension RemoteControlServer {
    /// Handles `GET /api/v1/sandbox/status` and `POST /api/v1/sandbox/test`.
    @MainActor
    func handleGlobalSandbox(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        if request.path == "/api/v1/sandbox/status" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let policy = AgentPolicyGate.store.current()
            let projectDefaults = policy.projects.compactMap { project -> [String: Any]? in
                guard let mode = project.sandboxMode else { return nil }
                return ["path": project.path, "mode": mode.rawValue]
            }
            let tabs = (manager?.sessions ?? []).map { session -> [String: Any] in
                let res = session.effectiveSandboxResolution
                var row: [String: Any] = [
                    "id": session.id.uuidString,
                    "title": session.title,
                    "effectiveMode": res.effectiveMode.rawValue,
                    "inheritedFromProject": res.inheritedFromProject,
                    "verified": session.sandboxVerifiedActive,
                    "violationCount": session.sandboxViolations.count,
                ]
                if let o = res.tabOverride { row["tabOverride"] = o.rawValue }
                if let p = res.projectDefault { row["projectDefault"] = p.rawValue }
                return row
            }
            sendJSON([
                "available": WorkspaceSandbox.isAvailableOnHost,
                "sandboxExecPath": WorkspaceSandbox.sandboxExecPath,
                "projectDefaults": projectDefaults,
                "tabs": tabs
            ], on: connection)
            return
        }

        if request.path == "/api/v1/sandbox/test" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let rawMode = (json?["mode"] as? String) ?? WorkspaceSandboxMode.workspaceWriteOffline.rawValue
            let mode = WorkspaceSandboxMode(rawValue: rawMode) ?? .workspaceWriteOffline
            let dir = json?["dir"] as? String
            Task.detached(priority: .userInitiated) { [weak self] in
                let report = WorkspaceSandbox.runSelfTest(workspace: dir, mode: mode)
                await MainActor.run {
                    guard let self else { return }
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    self.sendEncoded(on: connection) { try encoder.encode(report) }
                }
            }
            return
        }

        sendError(404, "not found", on: connection)
    }

    /// Handles `GET/POST /api/v1/sessions/{id}/sandbox` and `POST /api/v1/sessions/{id}/sandbox/escape`.
    @MainActor
    func handleSessionSandbox(
        _ request: HTTPRequest,
        session: ChatSession,
        subpath: [Substring],
        json: [String: Any]?,
        on connection: RemoteRequestConnection
    ) {
        // `POST /api/v1/sessions/{id}/sandbox/escape` — explicit one-shot digest-bound escape hatch.
        if subpath.count == 3, subpath[2] == "escape" {
            guard request.method == "POST", let json else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let action = (json["action"] as? String ?? "propose").lowercased()
            do {
                if action == "propose" {
                    guard let argv = json["argv"] as? [String], !argv.isEmpty else {
                        throw WorkspaceSandboxError(400, "Provide non-empty argv array.")
                    }
                    let reason = (json["reason"] as? String) ?? "User requested one-shot unsandboxed execution"
                    let pending = try SandboxEscapeBroker.shared.propose(
                        tabID: session.id,
                        argv: argv,
                        cwd: session.workdir,
                        mode: session.effectiveSandboxMode,
                        reason: reason
                    )
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    sendEncoded(on: connection) { try encoder.encode(pending) }
                    return
                }
                if action == "execute" {
                    // Reject caller-asserted confirmation: requires a server-minted approvalNonce
                    // produced ONLY after verified human confirmation (LocalClientKey, P-256 signed Watch,
                    // or local interactive NSAlert user-presence confirmation on this Mac).
                    guard let rawID = json["escapeID"] as? String, let escapeID = UUID(uuidString: rawID),
                          let digest = json["digest"] as? String, !digest.isEmpty else {
                        throw WorkspaceSandboxError(400, "Provide escapeID and digest.")
                    }
                    let isLocalPanel = LocalClientKey.matches(request.headers[LocalClientKey.header])
                    let isWatchSigned: Bool = {
                        guard WatchDeviceRegistry.isSigned(request.headers) else { return false }
                        if case .success = self.watchDevices.verify(
                            method: request.method,
                            target: request.rawTarget ?? request.target,
                            headers: request.headers,
                            body: request.body
                        ) { return true }
                        return false
                    }()
                    let providedNonce = (json["approvalNonce"] as? String) ?? request.headers["x-cantrip-approval-nonce"]
                    let effectiveNonce: String
                    if (isLocalPanel || isWatchSigned), let providedNonce, !providedNonce.isEmpty {
                        effectiveNonce = providedNonce
                    } else {
                        // Plain bearer callers CANNOT self-approve: require explicit interactive Mac
                        // user-presence confirmation showing the exact command, cwd, reason, and hash.
                        guard let pendingRecord = SandboxEscapeBroker.shared.pendingEscape(id: escapeID, tabID: session.id),
                              pendingRecord.digest == digest else {
                            throw WorkspaceSandboxError(404, "Sandbox escape request not found or digest mismatch.")
                        }
                        guard SandboxEscapeBroker.shared.confirmLocalPresence(
                            tabTitle: session.title,
                            pending: pendingRecord
                        ) else {
                            throw WorkspaceSandboxError(403, "Human confirmation on the Mac host is required to run outside the sandbox.")
                        }
                        let grant = try SandboxEscapeBroker.shared.recordVerifiedHumanApproval(
                            id: escapeID,
                            expectedDigest: digest,
                            tabID: session.id,
                            approvedBy: "mac-local-presence"
                        )
                        effectiveNonce = grant.approvalNonce
                    }
                    let result = try SandboxEscapeBroker.shared.executeApproved(
                        id: escapeID,
                        expectedDigest: digest,
                        approvalNonce: effectiveNonce,
                        tabID: session.id
                    )
                    let encoder = JSONEncoder()
                    sendEncoded(on: connection) { try encoder.encode(result) }
                    return
                }
                throw WorkspaceSandboxError(400, "action must be propose or execute.")
            } catch let err as WorkspaceSandboxError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return
        }

        guard subpath.count == 2 else {
            sendError(404, "not found", on: connection)
            return
        }

        if request.method == "POST" {
            guard let json else {
                sendError(400, "Provide mode (off, workspace-write, workspace-write-offline, or null to inherit).", on: connection)
                return
            }
            let override: WorkspaceSandboxMode?
            if json["mode"] == nil || json["mode"] is NSNull {
                override = nil
            } else if let raw = json["mode"] as? String {
                if raw == "inherit" {
                    override = nil
                } else if let parsed = WorkspaceSandboxMode(rawValue: raw) {
                    override = parsed
                } else {
                    sendError(400, "Sandbox mode must be off, workspace-write, workspace-write-offline, or inherit.", on: connection)
                    return
                }
            } else {
                sendError(400, "Sandbox mode must be a string or null.", on: connection)
                return
            }
            do {
                try session.setSandboxMode(override)
            } catch let err as WorkspaceSandboxError {
                sendError(err.status, err.message, on: connection)
                return
            } catch {
                sendError(400, error.localizedDescription, on: connection)
                return
            }
        } else if request.method != "GET" {
            sendError(405, "method not allowed", on: connection)
            return
        }

        let res = session.effectiveSandboxResolution
        let previewMode: WorkspaceSandboxMode = res.effectiveMode.isActive ? res.effectiveMode : .workspaceWrite
        let profile = try? WorkspaceSandbox.generateProfile(
            mode: previewMode,
            workspace: session.workdir,
            tabID: session.id,
            backend: previewMode.isOffline ? nil : session.effectiveBackendKind,
            includeBuildCaches: true
        )
        let iso = ISO8601DateFormatter()
        let violations = session.sandboxViolations.map { v -> [String: Any] in
            [
                "id": v.id.uuidString,
                "timestamp": iso.string(from: v.timestamp),
                "mode": v.mode.rawValue,
                "operation": v.operation,
                "pathSummary": v.pathSummary,
                "detail": v.detail,
                "blockedByAgentPolicy": v.blockedByAgentPolicy,
            ]
        }
        var payload: [String: Any] = [
            "available": WorkspaceSandbox.isAvailableOnHost,
            "effectiveMode": res.effectiveMode.rawValue,
            "inheritedFromProject": res.inheritedFromProject,
            "verified": session.sandboxVerifiedActive,
            "violations": violations,
            "cloudBackendIncompatibleWithOffline": WorkspaceSandbox.isCloudBackend(session.effectiveBackendKind),
            "backend": session.effectiveBackendKind.rawValue,
        ]
        if let o = res.tabOverride { payload["tabOverride"] = o.rawValue }
        if let p = res.projectDefault { payload["projectDefault"] = p.rawValue }
        if let path = res.projectPath { payload["projectPath"] = path }
        if let failClosed = res.failClosedReason { payload["failClosedReason"] = failClosed }
        if let profile {
            payload["profile"] = [
                "mode": profile.mode.rawValue,
                "workspace": profile.workspaceRealPath,
                "writableRoots": profile.writableRoots,
                "gitWorktreeGrants": profile.gitWorktreeGrants,
                "sha256": profile.sha256,
                "sbpl": profile.sbpl,
            ]
        }
        sendJSON(payload, on: connection)
    }
}
