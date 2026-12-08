import SwiftUI

/// Right-hand Inspector pane for a selected Specialist Agent on macOS (and iPad/Duo):
/// `Profile` | `Spaces` | `Comms` matching `cantrip-mac-agents.png`.
enum CantripAgentInspectorSegment: String, CaseIterable, Identifiable {
    case profile
    case spaces
    case comms

    var id: String { rawValue }
    var title: String {
        switch self {
        case .profile: return "Profile"
        case .spaces: return "Spaces"
        case .comms: return "Comms"
        }
    }
}

struct CantripAgentInspectorView: View {
    @ObservedObject var remote: CantripRemoteModel
    let agent: CantripSpecialistAgent
    @Binding var segment: CantripAgentInspectorSegment
    let onEditProfile: () -> Void
    let onOpenRuleLibrary: () -> Void
    let onOpenSpace: (String) -> Void
    let onSelectAgent: (String) -> Void
    let onClose: () -> Void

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

    var body: some View {
        VStack(spacing: 0) {
            segmentBar
            Divider().overlay(CantripHomeTheme.hairline)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch segment {
                    case .profile:
                        profileContent
                    case .spaces:
                        spacesContent
                    case .comms:
                        commsContent
                    }
                }
                .padding(14)
            }
        }
        .background(CantripHomeTheme.inspectorBackground)
        .task(id: agent.id) {
            _ = await remote.loadAgentDetail(id: agent.id)
        }
        .accessibilityIdentifier("agent.inspector.root")
    }

    private var segmentBar: some View {
        HStack(spacing: 4) {
            ForEach(CantripAgentInspectorSegment.allCases) { item in
                let selected = segment == item
                Button {
                    segment = item
                } label: {
                    Text(item.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .white : CantripHomeTheme.sectionHeaderText)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            selected ? Color.white.opacity(0.10) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("agent.inspector.tab.\(item.rawValue)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Profile Segment

    @ViewBuilder
    private var profileContent: some View {
        // Standing Rules card
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("STANDING RULES")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                Spacer()
                Button("Rule Library", action: onOpenRuleLibrary)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
            }
            let activeRules = resolvedRules.filter(\.effectivelyActive)
            if activeRules.isEmpty {
                Text("No active standing rules.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            } else {
                ForEach(activeRules) { rule in
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: rule.kind == .guardrail ? "shield.lefthalf.filled" : "circle.fill")
                            .font(.system(size: rule.kind == .guardrail ? 10 : 5))
                            .foregroundStyle(CantripAgentStyle.kindColor(rule.kind))
                            .padding(.top, rule.kind == .guardrail ? 2 : 5)
                        Text(rule.instruction)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.white.opacity(0.90))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

        // Allowed Tools & Data card
        VStack(alignment: .leading, spacing: 8) {
            Text("ALLOWED TOOLS & DATA")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if agent.allowedMCPServers.isEmpty {
                        dataPill("Personal Tools", tint: CantripHomeTheme.connectedGreen)
                    } else {
                        ForEach(agent.allowedMCPServers.prefix(3), id: \.self) { server in
                            dataPill(server, tint: CantripHomeTheme.connectedGreen)
                        }
                    }
                }
                HStack(spacing: 6) {
                    dataPill(
                        agent.canAccessCodingProjects ? "Coding Repos: On" : "Coding Repos: Off",
                        tint: agent.canAccessCodingProjects ? CantripHomeTheme.workingAmber : CantripHomeTheme.sectionHeaderText
                    )
                    dataPill("Notify: \(agent.notificationTarget.title)", tint: CantripHomeTheme.accentSky)
                }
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
