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

    @State private var expandedGoalIDs: Set<String> = []
    @State private var cancellingGoal: CantripGoal?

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
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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

    private func milestoneRow(_ milestone: CantripGoalMilestone) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: milestoneIcon(for: milestone.status))
                    .font(.caption)
                    .foregroundStyle(statusIconColor(for: milestone.status))
                Text(milestone.title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 4)
                Text(milestone.status.capitalized)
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
        case "ready": return "play.circle"
        case "blocked", "failed": return "exclamationmark.circle.fill"
        case "cancelled": return "minus.circle"
        default: return "circle.dotted"
        }
    }

    private func statusIconColor(for status: String) -> Color {
        switch status {
        case "active", "running": return CantripHomeTheme.accentSky
        case "passed", "completed": return CantripHomeTheme.connectedGreen
        case "paused", "blocked": return CantripHomeTheme.workingAmber
        case "failed": return .red
        default: return .secondary
        }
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
        if remote.homeLeasesSupported && (!remote.homeLeases.isEmpty || remote.homeLeaseMemory != nil || remote.homeLeasesError != nil) {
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
