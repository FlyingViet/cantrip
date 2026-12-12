import SwiftUI

/// Compact, accessible Goals list with milestone DAG progress, stuck-loop trip diagnostics,
/// and swipe-safe Pause / Resume / Cancel controls. Shared across Home Window macOS, Cantrip Agent iOS,
/// and Familiar iOS (iPhone & iPhone Duo).
struct CantripGoalsSectionView: View {
    enum SurfaceStyle {
        case inspector
        case familiar
    }

    @ObservedObject var remote: CantripRemoteModel
    var style: SurfaceStyle = .inspector
    var twoColumn: Bool = false
    var inList: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var expandedGoalIDs: Set<String> = []
    @State private var cancellingGoal: CantripGoal?

    private var semanticGreen: Color {
        colorScheme == .light ? Color(red: 0.016, green: 0.471, blue: 0.341) : CantripHomeTheme.connectedGreen
    }

    private var semanticAmber: Color {
        colorScheme == .light ? Color(red: 0.706, green: 0.325, blue: 0.035) : CantripHomeTheme.workingAmber
    }

    private var semanticRed: Color {
        colorScheme == .light ? Color(red: 0.725, green: 0.110, blue: 0.110) : Color(red: 0.973, green: 0.443, blue: 0.443)
    }

    private var primaryCTABackground: Color {
        style == .familiar ? Color(red: 0.96, green: 0.72, blue: 0.32) : Color(red: 0.145, green: 0.388, blue: 0.922)
    }

    private var primaryCTAForeground: Color {
        style == .familiar ? .black : .white
    }

    private var activeCount: Int {
        remote.homeGoals.filter { !$0.isTerminal }.count
    }

    private var gridColumns: [GridItem] {
        twoColumn
            ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible())]
    }

    var body: some View {
        if remote.homeGoalsSupported && (!remote.homeGoals.isEmpty || remote.homeGoalsError != nil) {
            VStack(alignment: .leading, spacing: 10) {
                headerRow
                if let error = remote.homeGoalsError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                    }
                }
                if twoColumn {
                    LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 10) {
                        ForEach(remote.homeGoals) { goal in
                            goalCard(goal)
                        }
                    }
                } else {
                    ForEach(remote.homeGoals) { goal in
                        goalCard(goal)
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("autonomy.goals.section")
            .confirmationDialog(
                "Cancel goal?",
                isPresented: Binding(
                    get: { cancellingGoal != nil },
                    set: { if !$0 { cancellingGoal = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let target = cancellingGoal {
                    Button("Cancel Goal", role: .destructive) {
                        cancellingGoal = nil
                        Task { _ = await remote.cancelGoal(id: target.id) }
                    }
                }
                Button("Keep Goal", role: .cancel) { cancellingGoal = nil }
            } message: {
                if let target = cancellingGoal {
                    Text("Cancelling \"\(target.title)\" releases its active resource leases and stops remaining milestones.")
                }
            }
        }
    }

    private var headerRow: some View {
        HStack {
            Text(style == .familiar ? "Goals" : "GOALS")
                .font(style == .familiar ? .headline : .system(size: 11, weight: .semibold))
                .tracking(style == .familiar ? 0 : 0.5)
                .foregroundStyle(style == .familiar ? .primary : .secondary)
            Spacer()
            if activeCount > 0 {
                Text("\(activeCount) ACTIVE")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(chipSurface, in: Capsule())
            }
        }
    }

    private func goalCard(_ goal: CantripGoal) -> some View {
        let isExpanded = expandedGoalIDs.contains(goal.id)
        let isBusy = remote.homeGoalChangingID == goal.id
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    if isExpanded {
                        expandedGoalIDs.remove(goal.id)
                    } else {
                        expandedGoalIDs.insert(goal.id)
                    }
                }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: statusIcon(for: goal.status))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(statusIconColor(for: goal.status))
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(goal.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        if !goal.summary.isEmpty {
                            Text(goal.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(isExpanded ? 4 : 2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 4) {
                        statusChip(goal.status)
                        Text("\(goal.passedCount)/\(goal.totalMilestones)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 44, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)

            ProgressView(value: goal.progressFraction)
                .tint(statusIconColor(for: goal.status))

            if let snapshot = goal.latestTelemetrySnapshot, !snapshot.samples.isEmpty {
                telemetryStrip(snapshot)
            }

            if let detail = goal.tripDetail, !detail.isEmpty,
               goal.status == "blocked" || goal.status == "paused" {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(goal.milestones) { milestone in
                        milestoneRow(milestone)
                    }
                    if let collectors = goal.telemetryCollectors, !collectors.isEmpty {
                        HStack(spacing: 8) {
                            Text("KPI guards: \(collectors.map(\.label).joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Button {
                                guard CantripSwipeTaps.allowsTap() else { return }
                                Task { _ = await remote.captureGoalTelemetry(id: goal.id) }
                            } label: {
                                Label("Check KPIs", systemImage: "waveform.path.ecg")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 10)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .background(chipSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .disabled(isBusy)
                        }
                    }
                    Text("Budget: \(goal.iterations)/\(goal.budget.maxIterations) runs · \(goal.budget.maxWallMinutes)m max · \(goal.budget.maxConsecutiveSameError)x same-error limit")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }

            if !goal.isTerminal {
                HStack(spacing: 10) {
                    if goal.canPause {
                        Button {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            Task { _ = await remote.pauseGoal(id: goal.id) }
                        } label: {
                            Label("Pause", systemImage: "pause.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 12)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(chipSurface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(isBusy)
                    }
                    if goal.canResume {
                        Button {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            Task { _ = await remote.resumeGoal(id: goal.id) }
                        } label: {
                            Label("Resume", systemImage: "play.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(primaryCTAForeground)
                                .padding(.horizontal, 12)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(primaryCTABackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(isBusy)
                    }
                    Spacer(minLength: 4)
                    Button(role: .destructive) {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        cancellingGoal = goal
                    } label: {
                        Text("Cancel")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(cardBorder, lineWidth: 1)
        )
        .accessibilityIdentifier("autonomy.goal.\(goal.id)")
    }

    private func telemetryStrip(_ snapshot: CantripGoalTelemetrySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: snapshot.hasRegression ? "exclamationmark.triangle.fill" : "chart.line.uptrend.xyaxis")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(snapshot.hasRegression ? semanticRed : semanticGreen)
                Text(snapshot.hasRegression ? "Telemetry regression" : "Telemetry")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                if let sha = snapshot.commitSHA, !sha.isEmpty {
                    Text(String(sha.prefix(7)))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            ForEach(snapshot.samples) { sample in
                telemetrySampleRow(sample)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            snapshot.hasRegression ? Color.red.opacity(0.12) : chipSurface.opacity(0.75),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(snapshot.hasRegression ? semanticRed.opacity(0.45) : Color.clear, lineWidth: 1)
        )
    }

    private func telemetrySampleRow(_ sample: CantripGoalTelemetrySample) -> some View {
        let unitSuffix = sample.unit.map { " \($0)" } ?? ""
        let formattedValue = formatTelemetryNumber(sample.value) + unitSuffix
        let deltaLabel: String? = sample.deltaPercent.map { pct in
            let sign = pct > 0 ? "+" : ""
            return "\(sign)\(String(format: "%.1f", pct))%"
        }
        let isImproving: Bool = {
            guard let pct = sample.deltaPercent, abs(pct) >= 0.05 else { return false }
            return sample.direction == "lowerIsBetter" ? pct < 0 : pct > 0
        }()
        let iconName: String = {
            if sample.regressed { return "exclamationmark.triangle.fill" }
            guard let pct = sample.deltaPercent else { return "checkmark.circle.fill" }
            if abs(pct) < 0.05 { return "equal.circle.fill" }
            return pct > 0 ? "arrow.up.right.circle.fill" : "arrow.down.right.circle.fill"
        }()
        let tint: Color = {
            if sample.regressed { return semanticRed }
            if sample.deltaPercent == nil || isImproving { return semanticGreen }
            return .secondary
        }()
        let voiceOverLabel: String = {
            var parts = ["\(sample.label): \(formattedValue)"]
            if let deltaLabel { parts.append(deltaLabel) }
            if sample.regressed {
                parts.append(sample.reason.map { "regressed, \($0)" } ?? "regressed")
            }
            return parts.joined(separator: ", ")
        }()
        return HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.caption2)
                .foregroundStyle(tint)
            Text(sample.label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(formattedValue)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
            if let deltaLabel {
                Text(sample.regressed ? "\(deltaLabel) · Regressed" : deltaLabel)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(
                        sample.regressed ? Color.red.opacity(0.24) : chipSurface,
                        in: Capsule()
                    )
            } else if sample.regressed {
                Text("Regressed")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.red.opacity(0.24), in: Capsule())
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(voiceOverLabel)
    }

    private func formatTelemetryNumber(_ value: Double) -> String {
        if value.rounded() == value && abs(value) < 1_000_000 {
            return String(Int(value))
        }
        return String(format: "%.1f", value)
    }

    private func milestoneRow(_ milestone: CantripGoalMilestone) -> some View {
        let displayStatus = milestone.status == "waitingDecision" ? "Waiting Decision" : milestone.status.capitalized
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: milestoneIcon(for: milestone.status))
                    .font(.caption)
                    .foregroundStyle(statusIconColor(for: milestone.status))
                Text(milestone.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(displayStatus)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if !milestone.requiredLeases.isEmpty {
                Text("Leases: \(milestone.requiredLeases.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
            }
            if let waiting = milestone.waitingReason, !waiting.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                    Text(waiting)
                        .font(.caption2)
                        .foregroundStyle(.primary)
                }
                .padding(.leading, 18)
            } else if let err = milestone.lastErrorSummary, !err.isEmpty, milestone.status != "passed" {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.leading, 18)
            }
        }
        .padding(.vertical, 2)
    }

    private var cardSurface: Color {
        style == .familiar ? Color.white.opacity(0.06) : Color.secondary.opacity(0.10)
    }

    private var cardBorder: Color {
        style == .familiar ? Color.white.opacity(0.10) : Color.secondary.opacity(0.18)
    }

    private var chipSurface: Color {
        style == .familiar ? Color.white.opacity(0.10) : Color.secondary.opacity(0.14)
    }

    /// High-contrast neutral chip with semantic status dot + `.primary` text (passes WCAG AA >= 7:1
    /// in both Light and Dark modes without accent-color variability).
    private func statusChip(_ status: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusIconColor(for: status))
                .frame(width: 6, height: 6)
            Text(status.capitalized)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(chipSurface, in: Capsule())
    }

    private func statusIcon(for status: String) -> String {
        switch status {
        case "active": return "target"
        case "paused": return "pause.circle.fill"
        case "blocked": return "exclamationmark.triangle.fill"
        case "completed": return "checkmark.circle.fill"
        case "cancelled": return "xmark.circle"
        default: return "circle"
        }
    }

    private func milestoneIcon(for status: String) -> String {
        switch status {
        case "passed": return "checkmark.circle.fill"
        case "running": return "arrow.triangle.2.circlepath.circle.fill"
        case "waitingDecision": return "questionmark.circle.fill"
        case "ready": return "play.circle"
        case "blocked", "failed": return "exclamationmark.circle.fill"
        case "cancelled": return "minus.circle"
        default: return "circle.dotted"
        }
    }

    private func statusIconColor(for status: String) -> Color {
        switch status {
        case "active", "running": return colorScheme == .light ? Color(red: 0.145, green: 0.388, blue: 0.922) : CantripHomeTheme.accentSky
        case "passed", "completed": return semanticGreen
        case "paused", "blocked", "waitingDecision": return semanticAmber
        case "failed": return semanticRed
        default: return .secondary
        }
    }
}

/// Non-Blocking Decision Queue section for async human-in-the-loop Goal choices.
/// Displays 1-tap option buttons (44 pt minimum height, swipe-safe) with Recommended highlight,
/// clear single-milestone pause scope, high-risk confirmation guard, and live countdown only for
/// opt-in low-risk timeouts.
struct CantripDecisionQueueSectionView: View {
    enum SurfaceStyle {
        case inspector
        case familiar
    }

    private struct PendingHighRiskSelection: Identifiable {
        let id = UUID()
        let decision: CantripGoalDecision
        let option: CantripGoalDecisionOption
    }

    @ObservedObject var remote: CantripRemoteModel
    var style: SurfaceStyle = .inspector
    var twoColumn: Bool = false
    var sourceLabel: String = "Cantrip"

    @Environment(\.colorScheme) private var colorScheme
    @State private var confirmingHighRisk: PendingHighRiskSelection?

    private var semanticAmber: Color {
        colorScheme == .light ? Color(red: 0.706, green: 0.325, blue: 0.035) : CantripHomeTheme.workingAmber
    }

    private var semanticRed: Color {
        colorScheme == .light ? Color(red: 0.725, green: 0.110, blue: 0.110) : Color(red: 0.973, green: 0.443, blue: 0.443)
    }

    private var recommendedBg: Color {
        style == .familiar ? Color(red: 0.96, green: 0.72, blue: 0.32) : Color(red: 0.145, green: 0.388, blue: 0.922)
    }

    private var recommendedFg: Color {
        style == .familiar ? .black : .white
    }

    private var recommendedBadgeBg: Color {
        style == .familiar ? Color.black.opacity(0.16) : Color.black.opacity(0.32)
    }

    private var pendingDecisions: [CantripGoalDecision] {
        remote.homeDecisions.filter(\.isPending)
    }

    private var gridColumns: [GridItem] {
        twoColumn
            ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible())]
    }

    var body: some View {
        if remote.homeDecisionsSupported && (!pendingDecisions.isEmpty || remote.homeDecisionsError != nil) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(style == .familiar ? "Decisions Waiting" : "DECISIONS WAITING")
                            .font(style == .familiar ? .headline : .system(size: 11, weight: .semibold))
                            .tracking(style == .familiar ? 0 : 0.5)
                            .foregroundStyle(style == .familiar ? .primary : .secondary)
                        Spacer()
                        if !pendingDecisions.isEmpty {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(semanticAmber)
                                    .frame(width: 6, height: 6)
                                Text("\(pendingDecisions.count) WAITING")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(chipSurface, in: Capsule())
                        }
                    }

                    if let error = remote.homeDecisionsError {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(semanticAmber)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                    }

                    if twoColumn {
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 10) {
                            ForEach(pendingDecisions) { item in
                                decisionCard(item, now: context.date)
                            }
                        }
                    } else {
                        ForEach(pendingDecisions) { item in
                            decisionCard(item, now: context.date)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("autonomy.decisions.section")
            .confirmationDialog(
                "Confirm high-risk choice?",
                isPresented: Binding(
                    get: { confirmingHighRisk != nil },
                    set: { if !$0 { confirmingHighRisk = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = confirmingHighRisk {
                    Button("Apply “\(pending.option.label)”", role: .destructive) {
                        confirmingHighRisk = nil
                        Task {
                            _ = await remote.resolveDecision(
                                id: pending.decision.id,
                                optionID: pending.option.id,
                                source: sourceLabel
                            )
                        }
                    }
                }
                Button("Cancel", role: .cancel) { confirmingHighRisk = nil }
            } message: {
                if let pending = confirmingHighRisk {
                    Text("\(pending.decision.goalTitle): \(pending.decision.title)")
                }
            }
        }
    }

    private func decisionCard(_ item: CantripGoalDecision, now: Date) -> some View {
        let isBusy = remote.homeDecisionResolvingID == item.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(semanticAmber)
                Text(item.goalTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                let milestoneTitle = remote.homeGoals
                    .first(where: { $0.id == item.goalID })?
                    .milestones.first(where: { $0.id == item.milestoneID })?.title ?? item.milestoneID
                Text("Pauses \(milestoneTitle) only")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            if !item.contextSummary.isEmpty {
                Text(item.contextSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if item.canAutoDefault, let expiresAt = item.expiresAt {
                let mins = max(0, Int((expiresAt - now.timeIntervalSince1970) / 60))
                let recLabel = item.options.first { $0.id == item.recommendedOptionID }?.label
                    ?? item.options.first?.label ?? "default"
                HStack(spacing: 5) {
                    Image(systemName: "timer")
                        .font(.caption2)
                        .foregroundStyle(semanticAmber)
                    Text("Low-risk auto-default: “\(recLabel)” in \(mins)m")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else if item.riskLevel == "high" {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(semanticRed)
                    Text("High risk · confirm before applying")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            } else if item.riskLevel == "low" {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.shield")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Low risk · reversible")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Requires explicit tap · no auto-default")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 6) {
                ForEach(item.options) { option in
                    let isRecommended = option.recommended == true || option.id == item.recommendedOptionID
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        if item.riskLevel == "high" {
                            confirmingHighRisk = PendingHighRiskSelection(decision: item, option: option)
                        } else {
                            Task {
                                _ = await remote.resolveDecision(
                                    id: item.id,
                                    optionID: option.id,
                                    source: sourceLabel
                                )
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isRecommended ? "checkmark.circle.fill" : "circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isRecommended ? recommendedFg : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(option.label)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isRecommended ? recommendedFg : .primary)
                                        .multilineTextAlignment(.leading)
                                    if isRecommended {
                                        Text("Recommended")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(recommendedFg)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(recommendedBadgeBg, in: Capsule())
                                    }
                                }
                                if let detail = option.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(isRecommended ? recommendedFg : .secondary)
                                        .multilineTextAlignment(.leading)
                                }
                            }
                            Spacer(minLength: 4)
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(isRecommended ? recommendedFg : .primary)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .background(
                            isRecommended ? recommendedBg : chipSurface,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityIdentifier("autonomy.decision.\(item.id).option.\(option.id)")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    item.riskLevel == "high" ? semanticRed.opacity(0.55) : semanticAmber.opacity(0.45),
                    lineWidth: 1
                )
        )
        .accessibilityIdentifier("autonomy.decision.\(item.id)")
    }

    private var cardSurface: Color {
        style == .familiar ? Color.white.opacity(0.06) : Color.secondary.opacity(0.10)
    }

    private var chipSurface: Color {
        style == .familiar ? Color.white.opacity(0.10) : Color.secondary.opacity(0.14)
    }
}

/// Shows active host Resource Leases and macOS RAM-pressure admission state, with swipe-safe
/// manual Release confirmation and live remaining-TTL countdown.
struct CantripLeasesSectionView: View {
    enum SurfaceStyle {
        case inspector
        case familiar
    }

    @ObservedObject var remote: CantripRemoteModel
    var style: SurfaceStyle = .inspector
    var twoColumn: Bool = false
    var inList: Bool = false

    @State private var releasingLease: CantripResourceLease?

    private var gridColumns: [GridItem] {
        twoColumn
            ? [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]
            : [GridItem(.flexible())]
    }

    var body: some View {
        if remote.homeLeasesSupported && (!remote.homeLeases.isEmpty || remote.homeLeaseMemory != nil || !remote.homeHardwareGates.isEmpty || remote.homeLeasesError != nil) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(style == .familiar ? "Resource Leases" : "RESOURCE LEASES")
                            .font(style == .familiar ? .headline : .system(size: 11, weight: .semibold))
                            .tracking(style == .familiar ? 0 : 0.5)
                            .foregroundStyle(style == .familiar ? .primary : .secondary)
                        Spacer()
                        if let memory = remote.homeLeaseMemory {
                            memoryBadge(memory)
                        }
                    }
                    if !remote.homeHardwareGates.isEmpty {
                        ForEach(remote.homeHardwareGates) { gate in
                            DisclosureGroup {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(gate.checks) { check in
                                        HStack(spacing: 6) {
                                            Image(systemName: check.state == "pass" ? "checkmark.circle.fill"
                                                  : check.state == "unavailable" ? "questionmark.circle.fill" : "exclamationmark.triangle.fill")
                                                .font(.caption2)
                                                .foregroundStyle(check.state == "pass" ? CantripChildTabStyle.ok
                                                                 : check.state == "unavailable" ? CantripChildTabStyle.work : CantripChildTabStyle.bad)
                                            Text("\(check.label): \(check.detail)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                .padding(.top, 4)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: gate.admits ? "checkmark.shield.fill"
                                          : gate.dominantStatus == "Status unavailable" ? "questionmark.diamond.fill" : "lock.fill")
                                        .font(.caption)
                                        .foregroundStyle(gate.admits ? CantripChildTabStyle.ok
                                                         : gate.dominantStatus == "Status unavailable" ? CantripChildTabStyle.work : CantripChildTabStyle.bad)
                                    Text(gate.resource)
                                        .font(.caption.weight(.semibold))
                                    Spacer(minLength: 4)
                                    Text(gate.dominantStatus)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(gate.admits ? CantripChildTabStyle.ok
                                                         : gate.dominantStatus == "Status unavailable" ? CantripChildTabStyle.work : CantripChildTabStyle.bad)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background((gate.admits ? CantripChildTabStyle.ok
                                                     : gate.dominantStatus == "Status unavailable" ? CantripChildTabStyle.work : CantripChildTabStyle.bad).opacity(0.14), in: Capsule())
                                }
                            }
                            .padding(8)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if let error = remote.homeLeasesError {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(CantripHomeTheme.workingAmber)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.primary)
                        }
                    }

                    if remote.homeLeases.isEmpty {
                        Text("No active resource leases.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if twoColumn {
                        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 8) {
                            ForEach(remote.homeLeases) { lease in
                                leaseRow(lease, now: context.date)
                            }
                        }
                    } else {
                        ForEach(remote.homeLeases) { lease in
                            leaseRow(lease, now: context.date)
                        }
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("autonomy.leases.section")
            .confirmationDialog(
                "Release resource lease?",
                isPresented: Binding(
                    get: { releasingLease != nil },
                    set: { if !$0 { releasingLease = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let lease = releasingLease {
                    Button("Release Lease", role: .destructive) {
                        releasingLease = nil
                        Task { _ = await remote.releaseResourceLease(id: lease.id) }
                    }
                }
                Button("Keep Lease", role: .cancel) { releasingLease = nil }
            } message: {
                if let lease = releasingLease {
                    Text("Releasing \"\(lease.resource)\" held by \(lease.ownerLabel) allows waiting work to claim it immediately.")
                }
            }
        }
    }

    private func memoryBadge(_ memory: CantripResourceMemoryStatus) -> some View {
        let color: Color = memory.admitsBuildSlot ? CantripHomeTheme.connectedGreen : CantripHomeTheme.workingAmber
        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text("RAM \(memory.pressureLevel.capitalized) · \(String(format: "%.1f", memory.availableGB)) GB")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(style == .familiar ? Color.white.opacity(0.08) : Color.secondary.opacity(0.14), in: Capsule())
    }

    private func leaseRow(_ lease: CantripResourceLease, now: Date) -> some View {
        let def = remote.homeLeaseDefinitions.first { $0.name == lease.resource }
        let capacityLabel = def.map { $0.capacity > 1 ? "slot (\($0.capacity) max)" : "exclusive" } ?? "exclusive"
        let remainingMinutes = max(0, Int((lease.expiresAt - now.timeIntervalSince1970) / 60))
        let isBusy = remote.homeLeaseChangingID == lease.id

        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(lease.resource)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(capacityLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("\(lease.ownerLabel) · \(remainingMinutes)m left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                releasingLease = lease
            } label: {
                Text("Release")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(
                        style == .familiar ? Color.white.opacity(0.10) : Color.secondary.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isBusy)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            style == .familiar ? Color.white.opacity(0.06) : Color.secondary.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .accessibilityIdentifier("autonomy.lease.\(lease.id)")
    }
}
