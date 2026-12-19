import Foundation
import SwiftUI

// MARK: - Telemetry & Eval Remote Models

struct CantripModelBreakdown: Decodable, Equatable, Identifiable {
    var id: String { "\(backend):\(model)" }
    let model: String
    let backend: String
    let turns: Int
    var succeededTurns: Int? = nil
    var passRate: Double? = nil
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let cacheHitRate: Double?
    var totalCostUSD: Double? = nil
    var costPerSolvedTurnUSD: Double? = nil
    let medianWallClockMS: Int?
    let fallbackCount: Int
}

struct CantripTierBreakdown: Decodable, Equatable, Identifiable {
    var id: String { tier }
    let tier: String
    let label: String
    let turns: Int
    let succeededTurns: Int
    let passRate: Double?
    let smartRoutedTurns: Int
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let cacheHitRate: Double?
    let totalCostUSD: Double?
    let costPerSolvedTurnUSD: Double?
    let medianWallClockMS: Int?
    let fallbackCount: Int
}

struct CantripTabBreakdown: Decodable, Equatable, Identifiable {
    var id: String { tabKey }
    let tabKey: String
    let tabKind: String
    let turns: Int
    let handoffs: Int
    let totalTokens: Int?
    let medianWallClockMS: Int?
    let fallbackCount: Int
    let doneWhenFirstPassRate: Double?
}

struct CantripHookBreakdown: Decodable, Equatable, Identifiable {
    var id: String { "\(hookEvent):\(hookKey)" }
    let hookKey: String
    let hookEvent: String
    let evaluations: Int
    let passes: Int
    let catches: Int
    let catchRate: Double
    let avgDurationMS: Int?
    let lowROI: Bool
}

struct CantripTelemetrySummary: Decodable, Equatable {
    let days: Int
    let groupBy: String
    let generatedAt: String
    let turnCount: Int
    var succeededTurnCount: Int? = nil
    var turnPassRate: Double? = nil
    let handoffCount: Int
    let totalInputTokens: Int?
    let totalCachedTokens: Int?
    let totalOutputTokens: Int?
    let cacheHitRate: Double?
    let turnsWithTokenData: Int
    var totalCostUSD: Double? = nil
    var costPerSolvedTurnUSD: Double? = nil
    var smartRoutedTurnCount: Int? = nil
    let avgTurnsToDone: Double?
    let medianWallClockMS: Int?
    let p95WallClockMS: Int?
    let fallbackTurnCount: Int
    let fallbackRate: Double?
    /// Why fallbacks happened ("3 failed attempts: outage 2 · …"); nil from older hosts.
    let fallbackReasonSummary: String?
    let hookEvaluations: Int
    let hookPasses: Int
    let hookCatches: Int
    let hookCatchRate: Double?
    let specialistConsultCount: Int
    let avgSpecialistConsultMS: Int?
    let doneWhenCheckedCount: Int
    let doneWhenFirstPassCount: Int
    let doneWhenFirstPassRate: Double?
    let sandboxedTurnCount: Int
    let sandboxViolationTotal: Int
    let byModel: [CantripModelBreakdown]
    var byTier: [CantripTierBreakdown]? = nil
    let byTab: [CantripTabBreakdown]
    let byHook: [CantripHookBreakdown]
}

struct CantripCodingReplayCaseMetrics: Decodable, Equatable {
    let turns: Int
    let wallClockMS: Int
    let verifyDurationMS: Int
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let costUSD: Double?
    let toolCallCount: Int?
    let backend: String?
    let model: String?
    let tier: String?
    let filesChanged: Int
    let verifyExitCode: Int32
}

struct CantripCodingReplaySummary: Decodable, Equatable {
    let passRate: Double
    let avgTurnsToDone: Double?
    let totalWallClockMS: Int
    let medianWallClockMS: Int?
    let totalInputTokens: Int?
    let totalCachedTokens: Int?
    let totalOutputTokens: Int?
    let cacheHitRate: Double?
    let totalCostUSD: Double?
    let costPerSolvedCaseUSD: Double?
    let backend: String?
    let model: String?
    let tier: String?
    let dryRun: Bool
}

struct CantripEvalCaseResult: Decodable, Equatable, Identifiable {
    let id: String
    let suite: String
    let label: String
    let passed: Bool
    let durationMS: Int
    let detail: String
    var metrics: CantripCodingReplayCaseMetrics? = nil
}

struct CantripEvalReport: Decodable, Equatable {
    let ranAt: String
    let suite: String
    let passed: Bool
    let passedCount: Int
    let failedCount: Int
    let durationMS: Int
    let cases: [CantripEvalCaseResult]
    var codingSummary: CantripCodingReplaySummary? = nil
}

struct CantripEvalLatestPayload: Decodable, Equatable {
    let running: Bool
    let report: CantripEvalReport?
    var codingRunning: Bool? = nil
    var codingReport: CantripEvalReport? = nil
}

// MARK: - Compact Summary Link Card (Home Autonomy & Inspector)

/// Compact, WCAG-compliant summary card linking into the full Efficiency & Evals Scoreboard.
/// Shared across Cantrip iOS / iPhone Duo and macOS Home Window (NOT Familiar).
struct CantripEfficiencySummaryCard: View {
    @ObservedObject var remote: CantripRemoteModel
    @State private var showScoreboard = false
    @State private var summary: CantripTelemetrySummary?
    @State private var evalLatest: CantripEvalLatestPayload?
    @State private var unsupported = false

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !unsupported {
            Button {
                showScoreboard = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.67percent")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Efficiency & Evals")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            if let report = evalLatest?.report {
                                Text(report.passed ? "Evals PASS" : "\(report.failedCount) Eval Fail")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background((report.passed ? Color.green : Color.orange).opacity(0.16), in: Capsule())
                                    .foregroundStyle(report.passed
                                                     ? (colorScheme == .light ? Color(red: 0.02, green: 0.46, blue: 0.28) : Color.green)
                                                     : (colorScheme == .light ? Color(red: 0.68, green: 0.34, blue: 0.02) : Color.orange))
                            }
                        }
                        Text(subtitleText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                .frame(minHeight: 52)
                .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("autonomy.efficiency.card")
            .sheet(isPresented: $showScoreboard) {
                CantripEfficiencyView(remote: remote)
            }
            .task { await loadSummary() }
        }
    }

    private var accentColor: Color {
        colorScheme == .light ? Color(red: 0.09, green: 0.37, blue: 0.78) : Color(red: 0.48, green: 0.72, blue: 1.0)
    }

    private var subtitleText: String {
        guard let summary else { return "7d real telemetry & deterministic evals" }
        if summary.turnCount == 0 && summary.hookEvaluations == 0 {
            return "No telemetry in last 7d · tap to run deterministic evals"
        }
        var parts = ["\(summary.turnCount) turns (7d)"]
        if let pass = summary.turnPassRate {
            parts.append(String(format: "%.0f%% pass", pass * 100))
        }
        if let cache = summary.cacheHitRate {
            parts.append(String(format: "%.0f%% cached", cache * 100))
        }
        if let cps = summary.costPerSolvedTurnUSD {
            parts.append("\(CantripEfficiencyFormat.usd(cps))/solved")
        } else if let ms = summary.medianWallClockMS {
            parts.append("median \(CantripEfficiencyFormat.ms(ms))")
        }
        return parts.joined(separator: " · ")
    }

    private func loadSummary() async {
        do {
            summary = try await remote.telemetrySummary(days: 7, by: "model")
            evalLatest = try? await remote.latestEvalReport()
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            unsupported = true
        } catch {
            // Leave card clickable so the user can retry inside the full scoreboard.
        }
    }
}

// MARK: - Full Efficiency & Evals Scoreboard

struct CantripEfficiencyView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme

    @State private var days = 7
    @State private var groupBy = "model"
    @State private var summary: CantripTelemetrySummary?
    @State private var evalReport: CantripEvalReport?
    @State private var codingEvalReport: CantripEvalReport?
    @State private var loading = false
    @State private var runningEvals = false
    @State private var error: String?
    @State private var expandedCases: Set<String> = []

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let useTwoColumns = !dynamicTypeSize.isAccessibilitySize && geo.size.width >= 340
                let kpiCols = useTwoColumns
                    ? [GridItem(.flexible(minimum: 150), spacing: 10), GridItem(.flexible(minimum: 150), spacing: 10)]
                    : [GridItem(.flexible())]
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        controlsHeader
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if loading && summary == nil {
                            ProgressView("Loading harness telemetry…")
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 24)
                        } else if let summary {
                            if summary.turnCount == 0 && summary.handoffCount == 0 && summary.hookEvaluations == 0 && summary.specialistConsultCount == 0 {
                                emptyStateCard
                            }
                            kpiGrid(summary: summary, columns: kpiCols)
                            CantripEfficiencyBreakdownSection(
                                summary: summary,
                                groupBy: $groupBy,
                                onSelectGroup: { Task { await loadSummary() } }
                            )
                        }
                        evalSection
                        if let codingEvalReport {
                            CantripCodingReplaySection(
                                report: codingEvalReport,
                                expandedCases: $expandedCases
                            )
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Efficiency & Evals")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("efficiency.done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await runEvals() }
                    } label: {
                        if runningEvals {
                            ProgressView()
                        } else {
                            Text("Run Evals")
                        }
                    }
                    .disabled(runningEvals)
                    .accessibilityIdentifier("efficiency.runEvals")
                }
            }
            .task { await loadAll() }
        }
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 720, minHeight: 540, idealHeight: 620)
        #endif
    }

    private var controlsHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Period", selection: $days) {
                Text("7d").tag(7)
                Text("14d").tag(14)
                Text("30d").tag(30)
            }
            .pickerStyle(.segmented)
            .onChange(of: days) { _, _ in Task { await loadSummary() } }
            .accessibilityIdentifier("efficiency.period")

            if let updated = summary?.generatedAt {
                Text("Updated \(updated) · Real local telemetry")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyStateCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No telemetry in this period")
                .font(.subheadline.weight(.semibold))
            Text("No turns, handoffs, or hook evaluations were recorded in the last \(days) days. You can run the Deterministic Eval Suite right now.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func kpiGrid(summary: CantripTelemetrySummary, columns: [GridItem]) -> some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            kpiCard(
                title: "Tokens & Cache Hit",
                value: CantripEfficiencyFormat.tokens(inTokens: summary.totalInputTokens, outTokens: summary.totalOutputTokens),
                detail: summary.cacheHitRate.map { String(format: "%.1f%% cached", $0 * 100) }
                    ?? (summary.turnCount == 0 ? "No telemetry in this period" : "Not recorded by this backend")
            )
            kpiCard(
                title: "Median Wall Time",
                value: summary.medianWallClockMS.map(CantripEfficiencyFormat.ms) ?? "Not enough data",
                detail: summary.p95WallClockMS.map { "p95 \(CantripEfficiencyFormat.ms($0)) · \(summary.turnCount) turns" }
                    ?? "\(summary.turnCount) turns recorded"
            )
            kpiCard(
                title: "Turns / Handoff",
                value: summary.avgTurnsToDone.map { String(format: "%.1f", $0) } ?? "Not enough data",
                detail: summary.handoffCount == 0 ? "No handoffs in period" : "\(summary.handoffCount) handoffs"
            )
            kpiCard(
                title: "Turn Pass & Cost",
                value: summary.turnPassRate.map(CantripEfficiencyFormat.pct) ?? "Not enough data",
                detail: [
                    summary.turnCount > 0
                        ? "\(summary.succeededTurnCount ?? 0)/\(summary.turnCount) solved"
                        : "No turns in period",
                    summary.costPerSolvedTurnUSD.map { "\(CantripEfficiencyFormat.usd($0))/solved" },
                    (summary.smartRoutedTurnCount ?? 0) > 0 ? "\(summary.smartRoutedTurnCount ?? 0) smart-routed" : nil
                ].compactMap { $0 }.joined(separator: " · ")
            )
            kpiCard(
                title: "Done-When 1st-Pass",
                value: summary.doneWhenFirstPassRate.map(CantripEfficiencyFormat.pct) ?? "Not enough data",
                detail: summary.doneWhenCheckedCount == 0
                    ? "No checked handoffs yet"
                    : "\(summary.doneWhenFirstPassCount)/\(summary.doneWhenCheckedCount) first try"
            )
            kpiCard(
                title: "Hook Catch Rate",
                value: summary.hookCatchRate.map(CantripEfficiencyFormat.pct) ?? "Not enough data",
                detail: summary.hookEvaluations == 0
                    ? "No hook evaluations"
                    : "\(summary.hookCatches)/\(summary.hookEvaluations) catches"
            )
            kpiCard(
                title: "Fallbacks & Consults",
                value: summary.fallbackRate.map(CantripEfficiencyFormat.pct) ?? "Not enough data",
                detail: "\(summary.fallbackTurnCount) fallbacks · \(summary.specialistConsultCount) consults"
                    + (summary.fallbackReasonSummary.map { "\n\($0)" } ?? "")
                    + (summary.avgSpecialistConsultMS.map { " (avg \(CantripEfficiencyFormat.ms($0)))" } ?? "")
            )
        }
    }

    private func kpiCard(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .font(.headline.monospacedDigit())
                .fixedSize(horizontal: false, vertical: true)
            Text(detail)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 82, alignment: .topLeading)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 12))
    }

    private var evalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Deterministic Eval Suite").font(.subheadline.weight(.semibold))
                Spacer()
                if let report = evalReport {
                    Text("\(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) · \(report.durationMS)ms")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(report.passed
                                         ? (colorScheme == .light ? Color(red: 0.02, green: 0.46, blue: 0.28) : Color.green)
                                         : (colorScheme == .light ? Color(red: 0.68, green: 0.34, blue: 0.02) : Color.orange))
                } else {
                    Text("Not Run").font(.caption).foregroundStyle(.secondary)
                }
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
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(item.passed ? Color.green : Color.orange)
                            Text(item.label)
                                .font(.caption.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Text("\(item.durationMS)ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44)
                    }
                }
            } else {
                Text("Tap Run Evals to verify policy rules, Seatbelt EPERM kernel isolation, hook precedence, and Home protocol bloat ceilings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
    }

    private func loadAll() async {
        await loadSummary()
        if let latest = try? await remote.latestEvalReport() {
            evalReport = latest.report
            codingEvalReport = latest.codingReport
            runningEvals = latest.running
        }
    }

    private func loadSummary() async {
        loading = true
        defer { loading = false }
        do {
            summary = try await remote.telemetrySummary(days: days, by: groupBy)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func runEvals() async {
        guard !runningEvals else { return }
        runningEvals = true
        error = nil
        defer { runningEvals = false }
        do {
            evalReport = try await remote.runDeterministicEval(suite: "all")
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Extracted breakdown subview keeping `CantripEfficiencyView.body` shallow for Release arm64 stack safety.
private struct CantripEfficiencyBreakdownSection: View {
    let summary: CantripTelemetrySummary
    @Binding var groupBy: String
    let onSelectGroup: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            breakdownPicker
                .onChange(of: groupBy) { _, _ in onSelectGroup() }
                .accessibilityIdentifier("efficiency.breakdown")

            if groupBy == "model" {
                modelRows
            } else if groupBy == "tier" {
                tierRows
            } else if groupBy == "tab" {
                tabRows
            } else {
                hookRows
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var breakdownPicker: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Picker("Breakdown", selection: $groupBy) {
                Text("By Model").tag("model")
                Text("By Tier").tag("tier")
                Text("By Tab").tag("tab")
                Text("By Hook").tag("hook")
            }
            .pickerStyle(.menu)
            .frame(minHeight: 44, alignment: .leading)
        } else {
            Picker("Breakdown", selection: $groupBy) {
                Text("Model").tag("model")
                Text("Tier").tag("tier")
                Text("Tab").tag("tab")
                Text("Hook").tag("hook")
            }
            .pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var modelRows: some View {
        if summary.byModel.isEmpty {
            Text("No model turns recorded in this period.").font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(summary.byModel) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(row.backend) · \(row.model)")
                            .font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(modelSubtitle(row))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(row.passRate.map(CantripEfficiencyFormat.pct) ?? "n/a")
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Text(row.medianWallClockMS.map(CantripEfficiencyFormat.ms) ?? "n/a")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                Divider().opacity(0.25)
            }
        }
    }

    @ViewBuilder
    private var tierRows: some View {
        let tiers = summary.byTier ?? []
        if tiers.isEmpty {
            Text("No tier telemetry recorded in this period.").font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(tiers) { row in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(row.label)
                                .font(.subheadline.weight(.semibold))
                            if row.smartRoutedTurns > 0 {
                                Text("\(row.smartRoutedTurns) smart")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(smartBadgeColor.opacity(0.16), in: Capsule())
                                    .foregroundStyle(smartBadgeColor)
                            }
                        }
                        Text(tierSubtitle(row))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(row.passRate.map(CantripEfficiencyFormat.pct) ?? "n/a")
                            .font(.caption.weight(.semibold).monospacedDigit())
                        Text(row.medianWallClockMS.map(CantripEfficiencyFormat.ms) ?? "n/a")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                Divider().opacity(0.25)
            }
        }
    }

    @ViewBuilder
    private var tabRows: some View {
        if summary.byTab.isEmpty {
            Text("No tab telemetry recorded in this period.").font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(summary.byTab) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(row.tabKey) (\(row.tabKind))").font(.subheadline.monospaced().weight(.semibold))
                        Text("\(row.turns) turns · \(row.handoffs) handoffs · 1st-pass \(row.doneWhenFirstPassRate.map(CantripEfficiencyFormat.pct) ?? "n/a")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(row.medianWallClockMS.map(CantripEfficiencyFormat.ms) ?? "n/a")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Divider().opacity(0.25)
            }
        }
    }

    @ViewBuilder
    private var hookRows: some View {
        if summary.byHook.isEmpty {
            Text("No hook evaluations recorded in this period.").font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(summary.byHook) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("\(row.hookEvent) · \(row.hookKey)").font(.subheadline.monospaced().weight(.semibold))
                            if row.lowROI {
                                Text("Low ROI")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.16), in: Capsule())
                                    .foregroundStyle(colorScheme == .light ? Color(red: 0.68, green: 0.34, blue: 0.02) : Color.orange)
                            }
                        }
                        Text("\(row.evaluations) evals · \(row.catches) catches (\(CantripEfficiencyFormat.pct(row.catchRate)))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(row.avgDurationMS.map(CantripEfficiencyFormat.ms) ?? "n/a")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Divider().opacity(0.25)
            }
        }
    }

    private var smartBadgeColor: Color {
        colorScheme == .light ? Color(red: 0.09, green: 0.37, blue: 0.78) : Color(red: 0.48, green: 0.72, blue: 1.0)
    }

    private func modelSubtitle(_ row: CantripModelBreakdown) -> String {
        var parts = [
            "\(row.turns) turns",
            "cache \(row.cacheHitRate.map(CantripEfficiencyFormat.pct) ?? "n/a")",
            "fallbacks \(row.fallbackCount)"
        ]
        if let cps = row.costPerSolvedTurnUSD {
            parts.append("\(CantripEfficiencyFormat.usd(cps))/solved")
        }
        return parts.joined(separator: " · ")
    }

    private func tierSubtitle(_ row: CantripTierBreakdown) -> String {
        var parts = [
            "\(row.turns) turns",
            "cache \(row.cacheHitRate.map(CantripEfficiencyFormat.pct) ?? "n/a")"
        ]
        if let cps = row.costPerSolvedTurnUSD {
            parts.append("\(CantripEfficiencyFormat.usd(cps))/solved")
        }
        if row.fallbackCount > 0 {
            parts.append("fallbacks \(row.fallbackCount)")
        }
        return parts.joined(separator: " · ")
    }
}

/// Extracted opt-in Coding Replay Eval scoreboard section.
private struct CantripCodingReplaySection: View {
    let report: CantripEvalReport
    @Binding var expandedCases: Set<String>
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Coding Replay Suite").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) · \(CantripEfficiencyFormat.ms(report.durationMS))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(report.passed
                                     ? (colorScheme == .light ? Color(red: 0.02, green: 0.46, blue: 0.28) : Color.green)
                                     : (colorScheme == .light ? Color(red: 0.68, green: 0.34, blue: 0.02) : Color.orange))
            }
            if let coding = report.codingSummary {
                let parts: [String] = [
                    coding.avgTurnsToDone.map { String(format: "avg %.1f turns/solved", $0) },
                    coding.cacheHitRate.map { "cache \(CantripEfficiencyFormat.pct($0))" },
                    coding.costPerSolvedCaseUSD.map { "\(CantripEfficiencyFormat.usd($0))/solved" },
                    coding.backend.map { coding.model != nil ? "\($0)/\(coding.model!)" : $0 }
                ].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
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
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(item.passed ? Color.green : Color.orange)
                        Text(item.label)
                            .font(.caption.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Text(CantripEfficiencyFormat.ms(item.durationMS))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
    }
}

enum CantripEfficiencyFormat {
    static func pct(_ value: Double) -> String {
        String(format: "%.1f%%", value * 100)
    }

    static func ms(_ ms: Int) -> String {
        if ms >= 60_000 { return String(format: "%.1fm", Double(ms) / 60_000) }
        if ms >= 1_000 { return String(format: "%.1fs", Double(ms) / 1_000) }
        return "\(ms)ms"
    }

    static func usd(_ value: Double) -> String {
        value < 0.1 ? String(format: "$%.3f", value) : String(format: "$%.2f", value)
    }

    static func tokens(inTokens: Int?, outTokens: Int?) -> String {
        guard inTokens != nil || outTokens != nil else { return "Not recorded" }
        func compact(_ n: Int) -> String {
            if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
            if n >= 1_000 { return String(format: "%.1fk", Double(n) / 1_000) }
            return "\(n)"
        }
        return "\(compact(inTokens ?? 0)) in / \(compact(outTokens ?? 0)) out"
    }
}
