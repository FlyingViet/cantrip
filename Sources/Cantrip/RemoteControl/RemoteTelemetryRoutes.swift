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
            }
            let payload = LatestPayload(
                running: HarnessEvalRunner.shared.isRunning,
                report: HarnessEvalRunner.shared.latestReport()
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
                sendError(400, "suite must be all, policy, sandbox, hooks, or protocol.", on: connection)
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
