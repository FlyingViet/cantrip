import SwiftUI

/// Dedicated resizable Efficiency & Evals Scoreboard for macOS Cantrip Launcher.
/// Strictly real data from `HarnessTelemetryStore` and `HarnessEvalRunner` — never renders missing data as zero.
struct HarnessTelemetryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var days = 7
    @State private var groupBy: HarnessTelemetryGroupBy = .model
    @State private var summary: HarnessTelemetrySummary = HarnessTelemetryStore.shared.summary(days: 7, groupBy: .model)
    @State private var evalReport: HarnessEvalReport? = HarnessEvalRunner.shared.latestReport()
    @State private var taskEvalReport: HarnessEvalReport? = HarnessEvalRunner.shared.latestTasksReport()
    @State private var codingEvalReport: HarnessEvalReport? = HarnessEvalRunner.shared.latestCodingReport()
    @State private var archivedRuns: [ArchivedEvalRunMeta] = EvalRunArchive.shared.list(limit: 8)
    @State private var runningEvals = false
    @State private var evalError: String?
    @State private var expandedCases: Set<String> = []

    private let columns = [
        GridItem(.flexible(minimum: 150), spacing: 10),
        GridItem(.flexible(minimum: 150), spacing: 10),
        GridItem(.flexible(minimum: 150), spacing: 10)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if summary.turnCount == 0 && summary.handoffCount == 0 && summary.hookEvaluations == 0 && summary.specialistConsultCount == 0 {
                        emptyBanner
                    }
                    kpiGrid
                    HarnessProfileSection(summary: summary)
                    breakdownSection
                    evalSection
                    if taskEvalReport != nil {
                        replayEvalSection(title: "Task Eval Suite (opt-in)", report: taskEvalReport!)
                    }
                    if codingEvalReport != nil {
                        replayEvalSection(title: "Coding Replay Suite (opt-in)", report: codingEvalReport!)
                    }
                    if !archivedRuns.isEmpty {
                        archivedRunsSection
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(18)
        .frame(minWidth: 660, idealWidth: 740, minHeight: 540, idealHeight: 620)
        .onAppear { reload() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Efficiency & Evals").font(.headline)
                Text("Updated \(summary.generatedAt.formatted(date: .omitted, time: .shortened)) · Real local telemetry")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Period", selection: $days) {
                Text("7d").tag(7)
                Text("14d").tag(14)
                Text("30d").tag(30)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 145)
            .onChange(of: days) { _, _ in reload() }

            Button(runningEvals ? "Running Evals…" : "Run Evals") {
                runEvals()
            }
            .buttonStyle(.borderedProminent)
            .disabled(runningEvals)

            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
    }

    private var emptyBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "chart.bar.xaxis")
                .font(.title3)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("No telemetry in this period").font(.subheadline.weight(.semibold))
                Text("Complete a turn, handoff, or hook evaluation in the last \(days) days to populate real metrics here. Deterministic evals can run immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
    }

    private var kpiGrid: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            kpiTile(
                title: "Tokens & Cache Hit",
                value: formatTokens(summary.totalInputTokens, out: summary.totalOutputTokens),
                detail: summary.cacheHitRate.map { String(format: "%.1f%% cached", $0 * 100) }
                    ?? (summary.turnCount == 0 ? "No telemetry in this period" : "Not recorded by this backend")
            )
            kpiTile(
                title: "Median Wall Time",
                value: formatMS(summary.medianWallClockMS) ?? "Not enough data",
                detail: summary.p95WallClockMS.map { "p95 \(formatMS($0) ?? "—") · \(summary.turnCount) turns" }
                    ?? "\(summary.turnCount) turns recorded"
            )
            kpiTile(
                title: "Turns / Handoff",
                value: summary.avgTurnsToDone.map { String(format: "%.1f", $0) } ?? "Not enough data",
                detail: summary.handoffCount == 0 ? "No handoffs in period" : "\(summary.handoffCount) handoffs completed"
            )
            kpiTile(
                title: "Run Success & Cost",
                value: formatPercent(summary.turnPassRate) ?? "Not enough data",
                detail: [
                    summary.turnCount > 0 ? "\(summary.succeededTurnCount)/\(summary.turnCount) succeeded" : "No turns in period",
                    summary.costPerSolvedTurnUSD.map { "\(formatUSD($0))/success" },
                    summary.smartRoutedTurnCount > 0 ? "\(summary.smartRoutedTurnCount) smart-routed" : nil
                ].compactMap { $0 }.joined(separator: " · ")
            )
            kpiTile(
                title: "Done-When 1st-Pass",
                value: formatPercent(summary.doneWhenFirstPassRate) ?? "Not enough data",
                detail: summary.doneWhenCheckedCount == 0
                    ? "No checked handoffs yet"
                    : "\(summary.doneWhenFirstPassCount)/\(summary.doneWhenCheckedCount) passed first try"
            )
            kpiTile(
                title: "Hook Catch Rate",
                value: formatPercent(summary.hookCatchRate) ?? "Not enough data",
                detail: summary.hookEvaluations == 0
                    ? "No hook runs in period"
                    : "\(summary.hookCatches) catches / \(summary.hookEvaluations) runs"
            )
            kpiTile(
                title: "Fallback & Consults",
                value: formatPercent(summary.fallbackRate) ?? "Not enough data",
                detail: "\(summary.fallbackTurnCount) fallbacks · \(summary.specialistConsultCount) consults"
                    + (summary.fallbackReasonSummary.map { "\n\($0)" } ?? "")
                    + (summary.avgSpecialistConsultMS.map { " (avg \(formatMS($0) ?? "—"))" } ?? "")
            )
        }
    }

    private func kpiTile(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(2)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
        .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10))
    }

    private var breakdownSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Breakdown").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("Group by", selection: $groupBy) {
                    Text("Model").tag(HarnessTelemetryGroupBy.model)
                    Text("Tier").tag(HarnessTelemetryGroupBy.tier)
                    Text("Tab").tag(HarnessTelemetryGroupBy.tab)
                    Text("Hook").tag(HarnessTelemetryGroupBy.hook)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 280)
                .onChange(of: groupBy) { _, _ in reload() }
            }

            switch groupBy {
            case .model:
                if summary.byModel.isEmpty {
                    Text("No model turns recorded in the last \(days) days.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(summary.byModel) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(row.backend) · \(row.model)").font(.caption.weight(.semibold))
                                Text(modelDetailText(row))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(formatPercent(row.passRate) ?? "n/a")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                Text(formatMS(row.medianWallClockMS) ?? "n/a")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        Divider().opacity(0.25)
                    }
                }
            case .tier:
                if summary.byTier.isEmpty {
                    Text("No tier telemetry recorded in the last \(days) days.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(summary.byTier) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(row.label).font(.caption.weight(.semibold))
                                    if row.smartRoutedTurns > 0 {
                                        Text("\(row.smartRoutedTurns) smart")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                Text(tierDetailText(row))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(formatPercent(row.passRate) ?? "n/a")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                Text(formatMS(row.medianWallClockMS) ?? "n/a")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        Divider().opacity(0.25)
                    }
                }
            case .tab:
                if summary.byTab.isEmpty {
                    Text("No tab telemetry recorded in the last \(days) days.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(summary.byTab) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(row.tabKey) (\(row.tabKind))").font(.caption.weight(.semibold).monospaced())
                                Text("\(row.turns) turns · \(row.handoffs) handoffs · 1st-pass \(formatPercent(row.doneWhenFirstPassRate) ?? "n/a")")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(formatMS(row.medianWallClockMS) ?? "n/a")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        Divider().opacity(0.25)
                    }
                }
            case .hook:
                if summary.byHook.isEmpty {
                    Text("No hook evaluations recorded in the last \(days) days.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(summary.byHook) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text("\(row.hookEvent) · \(row.hookKey)").font(.caption.weight(.semibold).monospaced())
                                    if row.lowROI {
                                        Text("Low ROI (0 catches)")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.orange.opacity(0.18), in: Capsule())
                                            .foregroundStyle(.orange)
                                    }
                                }
                                Text("\(row.evaluations) evals · \(row.catches) catches (\(String(format: "%.1f%%", row.catchRate * 100)))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(formatMS(row.avgDurationMS) ?? "n/a")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                        Divider().opacity(0.25)
                    }
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
    }

    private var evalSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Deterministic Eval Suite").font(.subheadline.weight(.semibold))
                Spacer()
                if let report = evalReport {
                    Text("\(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) · \(report.durationMS)ms · \(report.ranAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(report.passed ? Color.green : Color.orange)
                } else {
                    Text("Not run yet").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let evalError {
                Text(evalError).font(.caption).foregroundStyle(.orange)
            }
            if let report = evalReport {
                ForEach(report.cases) { item in
                    DisclosureGroup(
                        isExpanded: Binding(
                            get: { expandedCases.contains(item.id) || !item.passed },
                            set: { open in
                                if open { expandedCases.insert(item.id) } else { expandedCases.remove(item.id) }
                            }
                        )
                    ) {
                        Text(item.detail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 2)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(item.passed ? Color.green : Color.orange)
                            Text(item.label).font(.caption.weight(.medium))
                            Spacer()
                            Text(item.suite).font(.caption2).foregroundStyle(.secondary)
                            Text("\(item.durationMS)ms").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("Click Run Evals to verify policy rules, Seatbelt kernel EPERM enforcement, hook precedence, and Home protocol bloat ceilings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
    }

    private func replayEvalSection(title: String, report: HarnessEvalReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) · \(formatMS(report.durationMS) ?? "\(report.durationMS)ms") · \(report.ranAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(report.passed ? Color.green : Color.orange)
            }
            if let coding = report.codingSummary {
                let trials = coding.trials ?? 1
                let parts: [String] = [
                    coding.passAt1.map { String(format: "pass@1 %.0f%%", $0 * 100) },
                    (trials > 1 ? coding.passPowK : nil).map { String(format: "pass^%d %.0f%%", trials, $0 * 100) },
                    coding.avgTurnsToDone.map { String(format: "avg %.1f turns/solved", $0) },
                    coding.toolErrorRate.flatMap { $0 > 0 ? String(format: "toolErr %.0f%%", $0 * 100) : nil },
                    coding.cacheHitRate.map { String(format: "cache %.1f%%", $0 * 100) },
                    coding.costPerSolvedCaseUSD.map { "\(formatUSD($0))/solved" },
                    coding.backend.map { coding.model != nil ? "\($0)/\(coding.model!)" : $0 }
                ].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · "))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(report.cases) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(item.passed ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.label).font(.caption.weight(.medium))
                        Text(item.detail).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Text(formatMS(item.durationMS) ?? "\(item.durationMS)ms")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
    }

    private var archivedRunsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Archived Eval Runs").font(.subheadline.weight(.semibold))
                Spacer()
                Text("Compare with `cantrip eval compare <idA> <idB>`")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            ForEach(archivedRuns) { run in
                HStack(spacing: 8) {
                    Image(systemName: run.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(run.passed ? Color.green : Color.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        let modelLabel = [run.backend, run.model].compactMap { $0 }.joined(separator: "/")
                        Text("\(run.suite) · \(modelLabel.isEmpty ? "dry-run" : modelLabel)")
                            .font(.caption.weight(.semibold))
                        Text("\(run.id) · \(run.ranAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        let p1 = run.passAt1.map { String(format: "pass@1 %.0f%%", $0 * 100) } ?? "\(run.passedCount)/\(run.totalCount)"
                        let pk = (run.trials > 1 ? run.passPowK : nil).map { String(format: " · pass^%d %.0f%%", run.trials, $0 * 100) } ?? ""
                        Text(p1 + pk)
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Text("\(run.passedCount)/\(run.totalCount) · \(formatMS(run.durationMS) ?? "\(run.durationMS)ms")")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                Divider().opacity(0.2)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 10))
    }

    private func reload() {
        summary = HarnessTelemetryStore.shared.summary(days: days, groupBy: groupBy)
        evalReport = HarnessEvalRunner.shared.latestReport()
        taskEvalReport = HarnessEvalRunner.shared.latestTasksReport()
        codingEvalReport = HarnessEvalRunner.shared.latestCodingReport()
        archivedRuns = EvalRunArchive.shared.list(limit: 8)
    }

    private func runEvals() {
        guard !runningEvals else { return }
        runningEvals = true
        evalError = nil
        Task { @MainActor in
            do {
                evalReport = try HarnessEvalRunner.shared.run(suite: .all, persist: true)
            } catch {
                evalError = error.localizedDescription
            }
            runningEvals = false
        }
    }

    private func modelDetailText(_ row: HarnessModelBreakdown) -> String {
        var parts = [
            "\(row.turns) turns",
            "cache \(formatPercent(row.cacheHitRate) ?? "n/a")",
            "fallbacks \(row.fallbackCount)"
        ]
        if let cps = row.costPerSolvedTurnUSD {
            parts.append("\(formatUSD(cps))/success")
        }
        return parts.joined(separator: " · ")
    }

    private func tierDetailText(_ row: HarnessTierBreakdown) -> String {
        var parts = [
            "\(row.turns) turns",
            "cache \(formatPercent(row.cacheHitRate) ?? "n/a")"
        ]
        if let cps = row.costPerSolvedTurnUSD {
            parts.append("\(formatUSD(cps))/success")
        }
        if row.fallbackCount > 0 {
            parts.append("fallbacks \(row.fallbackCount)")
        }
        return parts.joined(separator: " · ")
    }

    private func formatUSD(_ value: Double) -> String {
        value < 0.1 ? String(format: "$%.3f", value) : String(format: "$%.2f", value)
    }

    private func formatPercent(_ value: Double?) -> String? {
        guard let value else { return nil }
        return String(format: "%.1f%%", value * 100)
    }

    private func formatMS(_ ms: Int?) -> String? {
        guard let ms else { return nil }
        if ms >= 60_000 { return String(format: "%.1fm", Double(ms) / 60_000) }
        if ms >= 1_000 { return String(format: "%.1fs", Double(ms) / 1_000) }
        return "\(ms)ms"
    }

    private func formatTokens(_ input: Int?, out: Int?) -> String {
        guard input != nil || out != nil else { return "Not recorded" }
        func compact(_ n: Int) -> String {
            if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
            if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
            return "\(n)"
        }
        return "\(compact(input ?? 0)) in / \(compact(out ?? 0)) out"
    }
}
