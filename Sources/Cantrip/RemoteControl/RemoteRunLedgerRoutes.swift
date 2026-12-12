import Foundation

// MARK: - Run Metric & Visual Diff Ledger HTTP Routes

extension RemoteControlServer {
    /// `GET /api/v1/runs`: lists recorded runs with KPIs & visual captures.
    /// `GET /api/v1/runs/compare?a=RUN_A&b=RUN_B`: diffs two runs and returns structured KPIs + CardDocument.
    /// `POST /api/v1/runs/{runID}/attach`: attaches structured metrics to a run.
    func handleRunLedger(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        Task { @MainActor in
            let first = parts.first
            let second = parts.count > 1 ? parts[1] : nil
            switch (request.method, parts.count, first, second) {
            case ("GET", 0, _, _):
                let runs = RunMetricLedger.shared.list().map(\.json)
                self.sendJSON(["runs": runs], on: connection)

            case ("GET", 1, "compare", _):
                guard let a = request.query("a"), let b = request.query("b"), !a.isEmpty, !b.isEmpty else {
                    self.sendError(400, "Provide ?a=RUN_A&b=RUN_B query parameters.", on: connection)
                    return
                }
                do {
                    let result = try RunMetricLedger.shared.compare(runA: a, runB: b)
                    self.sendJSON(result.json, on: connection)
                } catch let err as RunLedgerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }

            case ("POST", 2, let runID?, "attach"):
                guard request.body.count <= 32_768, let body = request.json else {
                    self.sendError(400, "Send JSON with `metrics` array.", on: connection)
                    return
                }
                do {
                    let rawMetrics = body["metrics"] as? [String] ?? []
                    let metrics = try rawMetrics.map(RunMetricEntry.parse)
                    let rec = try RunMetricLedger.shared.attachArtifacts(
                        runID: runID,
                        label: body["label"] as? String,
                        metrics: metrics
                    )
                    self.sendJSON(["ok": true, "run": rec.json], on: connection)
                } catch let err as RunLedgerError {
                    self.sendError(err.status, err.localizedDescription, on: connection)
                } catch {
                    self.sendError(400, error.localizedDescription, on: connection)
                }

            default:
                self.sendError(404, "not found", on: connection)
            }
        }
    }
}
