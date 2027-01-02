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
                let tasksRunning: Bool
                let tasksReport: HarnessEvalReport?
                let codingRunning: Bool
                let codingReport: HarnessEvalReport?
            }
            let payload = LatestPayload(
                running: HarnessEvalRunner.shared.isRunning,
                report: HarnessEvalRunner.shared.latestReport(),
                tasksRunning: HarnessEvalRunner.shared.isTasksRunning,
                tasksReport: HarnessEvalRunner.shared.latestTasksReport(),
                codingRunning: HarnessEvalRunner.shared.isCodingRunning,
                codingReport: HarnessEvalRunner.shared.latestCodingReport()
            )
            sendEncoded(on: connection) { try encoder.encode(payload) }
            return
        }

        if request.path == "/api/v1/eval/runs" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let suite = request.query("suite")
            let limit = request.query("limit").flatMap(Int.init) ?? 20
            let runs = EvalRunArchive.shared.list(suite: suite, limit: limit)
            sendEncoded(on: connection) { try encoder.encode(runs) }
            return
        }

        if request.path == "/api/v1/eval/compare" {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let rawRuns = request.query("runs") ?? ""
            let refs = rawRuns.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard refs.count >= 2, refs.count <= 8 else {
                sendError(400, "Provide 2 to 8 comma-separated archived run IDs or aliases in ?runs=idA,idB.", on: connection)
                return
            }
            // Remote callers may only reference archived runs by ID/prefix/alias, never arbitrary file paths.
            for ref in refs {
                if ref.contains("/") || ref.contains("..") || ref.lowercased().hasSuffix(".json") {
                    sendError(400, "Run reference '\(ref)' must be an archived run ID or alias, not a file path.", on: connection)
                    return
                }
            }
            do {
                let loaded = try refs.map { try EvalRunArchive.shared.load(reference: $0) }
                let comparison = try EvalRunComparison.compare(runs: loaded)
                sendEncoded(on: connection) { try encoder.encode(comparison) }
            } catch let err as EvalArchiveError {
                sendError(404, err.localizedDescription, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return
        }

        if request.path == "/api/v1/eval/run" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let rawSuite = (json?["suite"] as? String) ?? HarnessEvalSuite.all.rawValue
            guard let suite = HarnessEvalSuite(rawValue: rawSuite.lowercased()) else {
                sendError(400, "suite must be all, policy, sandbox, hooks, protocol, tasks, or coding.", on: connection)
                return
            }
            if suite == .coding || suite == .tasks {
                // Opt-in task/coding replay runs off-MainActor and never accepts arbitrary remote manifest or endpoint paths.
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
                if let rawTrials = (json?["trials"] as? NSNumber)?.intValue {
                    guard rawTrials >= 1 && rawTrials <= 20 else {
                        sendError(400, "trials must be between 1 and 20.", on: connection)
                        return
                    }
                    options.trials = rawTrials
                }
                let rawTemp = (json?["temperature"] as? NSNumber)?.doubleValue
                let rawMaxTokens = (json?["maxTokens"] as? NSNumber)?.intValue
                let rawProfile = json?["promptProfile"] as? String
                let rawToolMode = json?["toolMode"] as? String
                if options.backend == .localModel || rawTemp != nil || rawMaxTokens != nil || rawProfile != nil || rawToolMode != nil {
                    var localCfg = LocalModelEvalConfig.current()
                    if let m = options.model, !m.isEmpty { localCfg.model = m }
                    if let t = rawTemp {
                        guard t.isFinite && t >= 0.0 && t <= 2.0 else {
                            sendError(400, "temperature must be between 0.0 and 2.0.", on: connection)
                            return
                        }
                        localCfg.temperature = t
                    }
                    if let mt = rawMaxTokens {
                        guard mt >= 64 && mt <= 65_536 else {
                            sendError(400, "maxTokens must be between 64 and 65536.", on: connection)
                            return
                        }
                        localCfg.maxTokens = mt
                    }
                    if let rp = rawProfile {
                        guard let parsed = LocalEvalPromptProfile(rawValue: rp.lowercased()) else {
                            sendError(400, "Unknown promptProfile '\(rp)'.", on: connection)
                            return
                        }
                        localCfg.promptProfile = parsed
                    }
                    if let tm = rawToolMode {
                        guard let parsed = EvalToolMode(rawValue: tm.lowercased()) else {
                            sendError(400, "Unknown toolMode '\(tm)'.", on: connection)
                            return
                        }
                        localCfg.toolMode = parsed
                    }
                    options.localConfig = localCfg
                }
                options.dryRun = (json?["dryRun"] as? Bool) ?? false
                // Every task/coding replay run executes repository verification commands (and live agent
                // turns when dryRun is false), so all requests require allowActions.
                guard AppSettings.shared.allowActions else {
                    sendError(403, "Task and coding evals over the remote API require 'Act on my behalf' (allowActions) to be enabled on the Mac.", on: connection)
                    return
                }
                Task.detached(priority: .userInitiated) { [weak self] in
                    let result: Result<HarnessEvalReport, Error> = Result {
                        if suite == .tasks {
                            return try HarnessEvalRunner.shared.runTasks(options: options, persist: true)
                        }
                        return try HarnessEvalRunner.shared.runCoding(options: options, persist: true)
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
                        case .failure:
                            self.sendError(500, "Eval run failed.", on: connection)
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
