import SwiftUI

/// Right-hand Inspector pane for a selected Specialist Agent on macOS (and iPad/Duo):
/// `Activity` (merged reasoning + tools) | `Profile` | `Spaces` | `Comms`.
enum CantripAgentInspectorSegment: String, CaseIterable, Identifiable {
    case activity
    case profile
    case spaces
    case comms
    /// Approvals waiting on this Mac, from any tab; listed only while there are some.
    case live

    var id: String { rawValue }
    var title: String {
        switch self {
        case .activity: return "Activity"
        case .profile: return "Profile"
        case .spaces: return "Spaces"
        case .comms: return "Comms"
        case .live: return "Live"
        }
    }

    static func listed(hasApprovals: Bool, selected: Self) -> [Self] {
        allCases.filter { $0 != .live || hasApprovals || selected == .live }
    }
}

struct CantripAgentInspectorView: View {
    @ObservedObject var remote: CantripRemoteModel
    let agent: CantripSpecialistAgent
    @Binding var segment: CantripAgentInspectorSegment
    var inspectedActivityMessageID: Binding<String?> = .constant(nil)
    let onEditProfile: () -> Void
    let onOpenRuleLibrary: () -> Void
    let onOpenSpace: (String) -> Void
    let onSelectAgent: (String) -> Void
    let onClose: () -> Void
    /// True when presented in a sheet on compact iPhone/folded Duo (adds a Done button).
    var showsCloseButton: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var detail: CantripAgentDetailResponse? {
        remote.agentDetails[agent.id]
    }

    private var resolvedRules: [CantripResolvedAgentRule] {
        detail?.resolvedRules ?? agent.resolvedRules ?? fallbackResolvedRules
    }

    private var fallbackResolvedRules: [CantripResolvedAgentRule] {
        var list: [CantripResolvedAgentRule] = []
        for link in agent.sharedRuleLinks {
            if let shared = remote.sharedRules.first(where: { $0.id == link.ruleID }) {
                list.append(CantripResolvedAgentRule(
                    id: shared.id,
                    source: "shared",
                    sharedRuleID: shared.id,
                    title: shared.title,
                    instruction: shared.instruction,
                    kind: shared.kind,
                    category: shared.category,
                    guardrailSpec: shared.guardrailSpec,
                    globallyEnabled: shared.enabled,
                    locallyPaused: link.paused,
                    effectivelyActive: shared.enabled && !link.paused,
                    syncedAgentCount: shared.linkedCount,
                    origin: "library"
                ))
            }
        }
        for custom in agent.customRules {
            list.append(CantripResolvedAgentRule(
                id: custom.id,
                source: "custom",
                sharedRuleID: nil,
                title: custom.instruction,
                instruction: custom.instruction,
                kind: custom.kind,
                category: custom.category,
                guardrailSpec: custom.guardrailSpec,
                globallyEnabled: custom.enabled,
                locallyPaused: !custom.enabled,
                effectivelyActive: custom.enabled,
                syncedAgentCount: 1,
                origin: custom.origin
            ))
        }
        return list
    }

    private var ownedSpaces: [CantripSpaceSummary] {
        if let fromDetail = detail?.spaces, !fromDetail.isEmpty { return fromDetail }
        return remote.homeSpaces.filter { agent.ownedSpaceIDs.contains($0.id) }
    }

    private var comms: [CantripAgentCommsEvent] {
        detail?.comms ?? []
    }

    private var segments: [CantripAgentInspectorSegment] {
        CantripAgentInspectorSegment.listed(hasApprovals: !remote.shownApprovals.isEmpty || !remote.openPrompts.isEmpty, selected: segment)
    }

    var body: some View {
        VStack(spacing: 0) {
            segmentBar
            Divider().overlay(CantripHomeTheme.hairline)
            if segment == .activity {
                CantripActivityInspectorSegmentView(
                    remote: remote,
                    selectedMessageID: inspectedActivityMessageID,
                    onOpenTab: onSelectAgent
                )
            } else {
                CantripApprovalsScroll(remote: remote) {
                    VStack(alignment: .leading, spacing: 12) {
                        switch segment {
                        case .activity:
                            EmptyView()
                        case .profile:
                            profileContent
                        case .spaces:
                            spacesContent
                        case .comms:
                            commsContent
                        case .live:
                            CantripApprovalsSection(remote: remote, saysWhenEmpty: true)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .background(CantripHomeTheme.inspectorBackground(for: colorScheme))
        .onAppear { remote.setHomeInspectorShown(true) }
        .onDisappear { remote.setHomeInspectorShown(false) }
        .task(id: agent.id) {
            _ = await remote.loadAgentDetail(id: agent.id)
        }
        .accessibilityIdentifier("agent.inspector.root")
    }

    private var segmentBar: some View {
        HStack(spacing: 6) {
            if dynamicTypeSize.isAccessibilitySize {
                Menu {
                    ForEach(segments) { item in
                        Button {
                            segment = item
                        } label: {
                            if segment == item {
                                Label(item.title, systemImage: "checkmark")
                            } else {
                                Text(item.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if segment == .activity, remote.selectedSession?.isStreaming == true {
                            Circle()
                                .fill(CantripHomeTheme.workingAmber)
                                .frame(width: 7, height: 7)
                        }
                        Text(segment.title)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(CantripHomeTheme.elevatedSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Agent inspector section: \(segment.title)")
                .accessibilityIdentifier("agent.inspector.segment.picker")
            } else {
                ViewThatFits(in: .horizontal) {
                    agentSegmentPills(equalWidth: true)
                    ScrollViewReader { proxy in
                        let hasLeadingOverflow = segment != segments.first
                        let hasTrailingOverflow = segment != segments.last
                        ScrollView(.horizontal, showsIndicators: false) {
                            agentSegmentPills(equalWidth: false)
                                .padding(.trailing, hasTrailingOverflow ? 16 : 0)
                        }
                        .mask(
                            HStack(spacing: 0) {
                                if hasLeadingOverflow {
                                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: 18)
                                }
                                Color.black
                                if hasTrailingOverflow {
                                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: 22)
                                }
                            }
                        )
                        .onAppear { proxy.scrollTo(segment, anchor: .center) }
                        .onChange(of: segment) { _, next in
                            withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(next, anchor: .center) }
                        }
                    }
                }
            }
            if showsCloseButton {
                Button("Done", action: onClose)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .padding(.leading, 4)
                    .accessibilityIdentifier("agent.inspector.close")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func agentSegmentPills(equalWidth: Bool) -> some View {
        HStack(spacing: 3) {
            ForEach(segments) { item in
                let selected = segment == item
                Button {
                    segment = item
                } label: {
                    HStack(spacing: 3) {
                        if item == .activity, remote.selectedSession?.isStreaming == true {
                            Circle()
                                .fill(CantripHomeTheme.workingAmber)
                                .frame(width: 5, height: 5)
                        }
                        Text(item.title)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(selected ? (colorScheme == .dark ? Color.white : Color.primary) : Color.primary.opacity(0.65))
                    .padding(.horizontal, equalWidth ? 5 : 6)
                    .padding(.vertical, 7)
                    .frame(maxWidth: equalWidth ? .infinity : nil)
                    .background(
                        selected ? CantripHomeTheme.elevatedSurface(for: colorScheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(item)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("agent.inspector.tab.\(item.rawValue)")
            }
        }
    }

    // MARK: - Profile Segment

    @ViewBuilder
    private var profileContent: some View {
        let tint = CantripAgentStyle.accentColor(agent.accent)
        // Identity & Expertise Definition card
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                CantripAgentBadgeIcon(icon: agent.icon, accentHex: agent.accent, size: 36, cornerRadius: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if !agent.subtitle.isEmpty {
                        Text(agent.subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onEditProfile) {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Edit")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(tint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(tint.opacity(0.16), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.36), lineWidth: 0.9))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent.inspector.edit")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("EXPERTISE & DELEGATION TRIGGER")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                Text(agent.expertise.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                     ? "No expertise prompt configured yet."
                     : agent.expertise)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.white.opacity(0.88))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        // Standing Rules card
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("STANDING RULES (\(resolvedRules.filter(\.effectivelyActive).count)/\(resolvedRules.count))")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                Spacer()
                Button("Rule Library", action: onOpenRuleLibrary)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
            }
            let activeRules = resolvedRules.filter(\.effectivelyActive)
            let inactiveRules = resolvedRules.filter { !$0.effectivelyActive }
            if resolvedRules.isEmpty {
                Text("No standing rules attached yet.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            } else {
                ForEach(activeRules) { rule in
                    inspectorRuleRow(rule, active: true)
                }
                if !inactiveRules.isEmpty {
                    Divider().overlay(CantripHomeTheme.hairline).padding(.vertical, 2)
                    Text("PAUSED OR DISABLED (\(inactiveRules.count))")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.timestampText)
                    ForEach(inactiveRules) { rule in
                        inspectorRuleRow(rule, active: false)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        // Allowed Tools, Model & Runtime card
        VStack(alignment: .leading, spacing: 8) {
            Text("TOOLS, MODEL & PRIVACY")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            CantripAgentChipFlow(spacing: 6) {
                if agent.allowedMCPServers.isEmpty {
                    dataPill("Personal Tools", tint: CantripHomeTheme.connectedGreen)
                } else {
                    ForEach(agent.allowedMCPServers, id: \.self) { server in
                        dataPill(server, tint: CantripHomeTheme.connectedGreen)
                    }
                }
                dataPill("Tier: \(agent.modelTier.capitalized)", tint: CantripHomeTheme.accentSky)
                dataPill(
                    agent.privacyMode == "localOnly" ? "Local Only" : "Cloud Allowed",
                    tint: agent.privacyMode == "localOnly" ? Color(red: 0.88, green: 0.38, blue: 0.62) : CantripHomeTheme.sectionHeaderText
                )
                dataPill(
                    agent.canAccessCodingProjects ? "Coding Repos: On" : "Coding Repos: Off",
                    tint: agent.canAccessCodingProjects ? CantripHomeTheme.workingAmber : CantripHomeTheme.sectionHeaderText
                )
                dataPill("Notify: \(agent.notificationTarget.title)", tint: CantripHomeTheme.accentSky)
                dataPill(
                    agent.showInCantrip ? "Cantrip + Familiar" : "Familiar Only",
                    tint: CantripHomeTheme.sectionHeaderText
                )
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        // Recent Agent-to-Agent Activity
        VStack(alignment: .leading, spacing: 8) {
            Text("RECENT AGENT-TO-AGENT ACTIVITY")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            if comms.isEmpty {
                Text("No consults or delegations logged yet.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            } else {
                ForEach(comms.prefix(4)) { event in
                    commsRow(event)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        // Linked Spaces preview card
        if let firstSpace = ownedSpaces.first {
            linkedSpaceCard(firstSpace)
        }
    }

    // MARK: - Spaces Segment

    @ViewBuilder
    private var spacesContent: some View {
        Text("OWNED & LINKED SPACES")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
        if ownedSpaces.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("No Spaces owned by \(agent.name) yet.")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                Text("Link an existing Space in Edit Profile or ask \(agent.name) to build one.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                Button("Edit Profile", action: onEditProfile)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
                    .padding(.top, 4)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        } else {
            ForEach(ownedSpaces) { space in
                linkedSpaceCard(space)
            }
        }

        if let tasks = detail?.tasks, !tasks.isEmpty {
            Text("OWNED SCHEDULED TASKS")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                .padding(.top, 6)
            ForEach(tasks) { task in
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(task.schedule) · Inherits \(agent.name)'s rules")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
            }
        }
    }

    // MARK: - Comms Segment

    @ViewBuilder
    private var commsContent: some View {
        let collaborators = agent.allowedCollaborators.compactMap { id in remote.agents.first { $0.id == id } }
        VStack(alignment: .leading, spacing: 8) {
            Text("LINKED COLLABORATORS (MAX HOP DEPTH 1)")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            if collaborators.isEmpty {
                Text("No collaborator agents linked. Enable collaborators in Edit Profile to permit read-only consults.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            } else {
                ForEach(collaborators) { collab in
                    Button {
                        onSelectAgent(collab.id)
                    } label: {
                        HStack(spacing: 9) {
                            CantripAgentBadgeIcon(icon: collab.icon, accentHex: collab.accent, size: 26, cornerRadius: 7)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("@\(collab.name)")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(collab.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(CantripHomeTheme.timestampText)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.right")
                                .font(.caption2)
                                .foregroundStyle(CantripHomeTheme.accentSky)
                        }
                        .padding(8)
                        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        Text("INTER-AGENT LOG")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            .padding(.top, 4)
        if comms.isEmpty {
            Text("No agent-to-agent consults or handoffs yet.")
                .font(.caption)
                .foregroundStyle(CantripHomeTheme.timestampText)
        } else {
            ForEach(comms) { event in
                commsRow(event)
            }
        }
    }

    // MARK: - Subviews

    private func inspectorRuleRow(_ rule: CantripResolvedAgentRule, active: Bool) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: rule.kind == .guardrail ? "shield.lefthalf.filled" : "circle.fill")
                .font(.system(size: rule.kind == .guardrail ? 10 : 5))
                .foregroundStyle(active ? CantripAgentStyle.kindColor(rule.kind) : CantripHomeTheme.timestampText)
                .padding(.top, rule.kind == .guardrail ? 2 : 5)
            VStack(alignment: .leading, spacing: 3) {
                if !rule.title.isEmpty && rule.title != rule.instruction {
                    Text(rule.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(active ? .white : CantripHomeTheme.timestampText)
                        .strikethrough(!active)
                }
                Text(rule.instruction)
                    .font(.system(size: 12))
                    .foregroundStyle(active ? Color.white.opacity(0.86) : CantripHomeTheme.timestampText)
                    .strikethrough(!active)
                    .fixedSize(horizontal: false, vertical: true)
                CantripAgentChipFlow(spacing: 6) {
                    CantripRuleKindPill(kind: rule.kind)
                    Text(rule.isShared ? "Shared" : "Agent-only")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .fixedSize(horizontal: true, vertical: false)
                    if let preset = rule.guardrailSpec?.preset {
                        Text(preset.title)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !active {
                        Text(rule.globallyEnabled ? "Paused here" : "Paused globally")
                            .font(.caption2)
                            .foregroundStyle(CantripHomeTheme.timestampText)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
        }
    }

    private func dataPill(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.8))
    }

    private func commsRow(_ event: CantripAgentCommsEvent) -> some View {
        let labelColor: Color = event.kind == "consult"
            ? CantripHomeTheme.accentSky
            : event.kind == "handoff" ? CantripHomeTheme.connectedGreen : Color(red: 0.68, green: 0.58, blue: 0.98)
        let title = "\(event.fromLabel) → \(event.kind.capitalized)"
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(labelColor)
                Spacer()
                Text(CantripAgentDates.compactRelative(from: event.date))
                    .font(.caption2)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            }
            Text(event.summary)
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.84))
                .lineLimit(2)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func linkedSpaceCard(_ space: CantripSpaceSummary) -> some View {
        let tint = CantripAgentStyle.accentColor(space.accent)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(space.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Text(space.subtitle ?? "Linked Space")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                onOpenSpace(space.id)
            } label: {
                Text("Open →")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.connectedGreen)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.32), lineWidth: 1))
    }
}

/// Simple wrapping horizontal chip flow layout so MCP servers and runtime badges wrap cleanly
/// without clipping in narrow inspector panes or profile editors.
struct CantripAgentChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: min(usedWidth, maxWidth), height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var lineHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += lineHeight + spacing
                lineHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            lineHeight = max(lineHeight, size.height)
            x += size.width + spacing
        }
    }
}
