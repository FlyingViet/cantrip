import Foundation

extension SessionTabTests {
    @MainActor
    static func testRunMetricAndVisualDiffLedger() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-run-ledger-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Minimal 1x1 PNG fixtures (before & after).
        let pngBase64A = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let pngBase64B = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
        let imgA = tmp.appendingPathComponent("before.png")
        let imgB = tmp.appendingPathComponent("after.png")
        try Data(base64Encoded: pngBase64A)!.write(to: imgA)
        try Data(base64Encoded: pngBase64B)!.write(to: imgB)

        let ledger = RunMetricLedger.shared
        ledger.resetForTesting(storageDir: tmp)

        // 1. Attach structured KPIs + visual captures for baseline & candidate runs.
        let recA = try ledger.attachArtifacts(
            runID: "run-baseline",
            label: "Baseline",
            metrics: [
                try RunMetricEntry.parse("fps:fps=42.0"),
                try RunMetricEntry.parse("p95_ms:ms=24.5"),
                try RunMetricEntry.parse("ram_mb:MB=512"),
            ],
            imageFiles: [(path: imgA.path, label: "Main Screen")]
        )
        let recB = try ledger.attachArtifacts(
            runID: "run-candidate",
            label: "Candidate",
            metrics: [
                try RunMetricEntry.parse("fps:fps=58.5"),
                try RunMetricEntry.parse("p95_ms:ms=16.2"),
                try RunMetricEntry.parse("ram_mb:MB=580"),
            ],
            imageFiles: [(path: imgB.path, label: "Main Screen")]
        )
        precondition(recA.metrics.count == 3 && recA.images.count == 1)
        precondition(recB.metrics.count == 3 && recB.images.count == 1)

        // 2. Compare runs -> verifies outcome-aware direction (higher FPS = improved, lower p95_ms = improved, higher RAM = regressed).
        let cmp = try ledger.compare(runA: "run-baseline", runB: "run-candidate")
        precondition(cmp.improvedCount == 2 && cmp.regressedCount == 1)
        precondition(cmp.imagePairs.count == 1 && cmp.imagePairs[0].label == "Main Screen")

        let fpsDiff = cmp.metrics.first { $0.key == "fps" }!
        precondition(fpsDiff.verdict == "improved" && fpsDiff.tone == "positive")
        let p95Diff = cmp.metrics.first { $0.key == "p95_ms" }!
        precondition(p95Diff.verdict == "improved" && p95Diff.tone == "positive")
        let ramDiff = cmp.metrics.first { $0.key == "ram_mb" }!
        precondition(ramDiff.verdict == "regressed" && ramDiff.tone == "negative")

        // 3. CardDocument contains header, imageCompare block, primary KPI strip, and full table.
        let card = cmp.toCardDocument()
        precondition(card.blocks.contains { $0.type == "imageCompare" && $0.beforeImageID != nil && $0.afterImageID != nil })
        precondition(card.blocks.contains { $0.type == "strip" })
        precondition(card.blocks.contains { $0.type == "table" && ($0.tableRows?.count ?? 0) == 3 })

        // 4. Symlink refusal on image attach.
        let symLink = tmp.appendingPathComponent("evil-link.png")
        try FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: imgA)
        var symBlocked = false
        do {
            _ = try ledger.attachArtifacts(runID: "run-sym", imageFiles: [(path: symLink.path, label: "Bad")])
        } catch let err as RunLedgerError {
            symBlocked = err.status == 404
        }
        precondition(symBlocked, "Symlink image paths must be rejected via O_NOFOLLOW")

        // 5. CLI attach + compare round-trip + Home cantrip-run-compare block attaches card to session!
        let cliAttach = ledger.handleCLI([
            "action": "attach",
            "runID": "cli-run-1",
            "metrics": ["score=90", "latency_ms=10"],
        ])
        precondition(cliAttach["ok"] as? Bool == true)

        let manager = SessionManager()
        ledger.attach(manager: manager)
        manager.homeSession.messages.append(ChatMessage(role: .assistant, text: "Comparing runs."))
        let notice = try CantripHomeRunCompareBlocks.apply(#"{"runA":"run-baseline","runB":"run-candidate"}"#, session: manager.homeSession)
        precondition(notice.contains("2 improved") && notice.contains("1 regressed"))
        precondition(manager.homeSession.messages.last?.cards.first?.type == "runDiff")

        print("Run Metric & Visual Diff Ledger tests passed")
    }
}
