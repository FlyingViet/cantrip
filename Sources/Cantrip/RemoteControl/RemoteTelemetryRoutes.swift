import Foundation

extension RemoteControlServer {
    /// Handles `GET /api/v1/telemetry/summary?days=7&by=model`, `GET /api/v1/eval/latest`, and `POST /api/v1/eval/run`.
    @MainActor
    func handleTelemetryAndEval(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        if request.path == "/api/v1/telemetry/summary" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let days = request.query("days").flatMap(Int.init) ?? 7
            let groupBy = request.query("by").flatMap { HarnessTelemetryGroupBy(rawValue: $0.lowercased()) } ?? .model
            let summary = HarnessTelemetryStore.shared.summary(days: days, groupBy: groupBy)
            sendEncoded(on: connection) { try encoder.encode(summary) }
            return
        }

        if request.path == "/api/v1/eval/latest" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            struct LatestPayload: Encodable {
                let running: Bool
                let report: HarnessEvalReport?
                let codingRunning: Bool
                let codingReport: HarnessEvalReport?
            }
            let payload = LatestPayload(
                running: HarnessEvalRunner.shared.isRunning,
                report: HarnessEvalRunner.shared.latestReport(),
                codingRunning: HarnessEvalRunner.shared.isCodingRunning,
                codingReport: HarnessEvalRunner.shared.latestCodingReport()
            )
            sendEncoded(on: connection) { try encoder.encode(payload) }
            return
        }

        if request.path == "/api/v1/eval/run" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let rawSuite = (json?["suite"] as? String) ?? HarnessEvalSuite.all.rawValue
            guard let suite = HarnessEvalSuite(rawValue: rawSuite.lowercased()) else {
                sendError(400, "suite must be all, policy, sandbox, hooks, protocol, or coding.", on: connection)
                return
            }
            if suite == .coding {
                // Opt-in coding replay runs off-MainActor and never accepts arbitrary remote manifest paths.
                let workdir = AppSettings.shared.claudeWorkdir.trimmingCharacters(in: .whitespacesAndNewlines)
                let repoPath = workdir.isEmpty ? FileManager.default.currentDirectoryPath : (workdir as NSString).expandingTildeInPath
                var options = CodingReplayOptions(repoURL: URL(fileURLWithPath: repoPath, isDirectory: true))
                if let rawBackend = json?["backend"] as? String {
                    guard let parsed = CodingReplayOptions.parseBackend(rawBackend) else {
                        sendError(400, "Unknown backend '\(rawBackend)'.", on: connection)
                        return
                    }
                    options.backend = parsed
                }
                if let rawModel = json?["model"] as? String, !rawModel.isEmpty {
                    guard CodingReplayOptions.isValidModelOrEffortToken(rawModel) else {
                        sendError(400, "Invalid model identifier.", on: connection)
                        return
                    }
                    options.model = rawModel
                }
                if let rawEffort = json?["effort"] as? String, !rawEffort.isEmpty {
                    guard CodingReplayOptions.isValidModelOrEffortToken(rawEffort) else {
                        sendError(400, "Invalid effort value.", on: connection)
                        return
                    }
                    options.effort = rawEffort
                }
                if let rawTier = json?["tier"] as? String, let tier = ModelTier(model: rawTier) {
                    options.tier = tier
                }
                if let ids = json?["cases"] as? [String] {
                    options.caseFilterIDs = Set(ids)
                }
                options.dryRun = (json?["dryRun"] as? Bool) ?? false
                // Every coding replay run executes repository verification commands (and live agent
                // turns when dryRun is false), so all coding suite requests require allowActions.
                guard AppSettings.shared.allowActions else {
                    sendError(403, "Coding replay evals over the remote API require 'Act on my behalf' (allowActions) to be enabled on the Mac.", on: connection)
                    return
                }
                Task.detached(priority: .userInitiated) { [weak self] in
                    let result: Result<HarnessEvalReport, Error> = Result {
                        try HarnessEvalRunner.shared.runCoding(options: options, persist: true)
                    }
                    await MainActor.run {
                        guard let self else { return }
                        let enc = JSONEncoder()
                        enc.dateEncodingStrategy = .iso8601
                        switch result {
                        case .success(let report):
                            self.sendEncoded(on: connection) { try enc.encode(report) }
                        case .failure(let err as WorkspaceSandboxError):
                            self.sendError(err.status, err.message, on: connection)
                        case .failure(let err as CodingReplayError):
                            self.sendError(400, err.localizedDescription, on: connection)
                        case .failure(let err):
                            self.sendError(500, err.localizedDescription, on: connection)
                        }
                    }
                }
                return
            }
            do {
                let report = try HarnessEvalRunner.shared.run(suite: suite, persist: true)
                sendEncoded(on: connection) { try encoder.encode(report) }
            } catch let err as WorkspaceSandboxError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return
        }

        sendError(404, "not found", on: connection)
    }
}
