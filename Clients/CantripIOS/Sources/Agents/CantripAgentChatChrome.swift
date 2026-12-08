import SwiftUI

// MARK: - iPhone Agent Switcher Strip (Familiar iPhone mockup)

/// Compact horizontal pill switcher shown in Familiar iPhone chat:
/// `Main`, `Travel`, `Finance`, `Career`, `Health` with active dot & icon badges.
struct CantripAgentSwitcherStrip: View {
    let agents: [CantripSpecialistAgent]
    let agentSessions: [String: CantripRemoteSession]
    let selectedAgentID: String?
    let onSelectMain: () -> Void
    let onSelectAgent: (String) -> Void
    var onEditAgent: ((CantripSpecialistAgent) -> Void)? = nil
    let onNewAgent: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                pillButton(
                    title: "Main",
                    icon: "sparkles",
                    accent: CantripHomeTheme.connectedGreen,
                    isSelected: selectedAgentID == nil,
                    isBusy: false,
                    action: onSelectMain
                )
                .accessibilityIdentifier("familiar.switcher.main")

                ForEach(agents) { agent in
                    let isSelected = selectedAgentID == agent.id
                    let session = agentSessions[agent.id]
                    let busy = session?.isStreaming == true || agent.isStreaming == true
                        || (session?.pendingInputCount ?? agent.pendingInputCount ?? 0) > 0
                    pillButton(
                        title: agent.shortPillLabel,
                        icon: agent.icon,
                        accent: CantripAgentStyle.accentColor(agent.accent),
                        isSelected: isSelected,
                        isBusy: busy
                    ) {
                        onSelectAgent(agent.id)
                    }
                    .contextMenu {
                        Button {
                            onSelectAgent(agent.id)
                        } label: {
                            Label("Open \(agent.name)", systemImage: "bubble.left.and.bubble.right")
                        }
                        if let onEditAgent {
                            Button {
                                onEditAgent(agent)
                            } label: {
                                Label("View & Edit Definition…", systemImage: "slider.horizontal.3")
                            }
                        }
                    }
                    .accessibilityIdentifier("familiar.switcher.agent.\(agent.id)")
                }

                Button(action: onNewAgent) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .frame(width: 28, height: 28)
                        .background(CantripHomeTheme.accentSky.opacity(0.12), in: Circle())
                        .overlay(Circle().strokeBorder(CantripHomeTheme.accentSky.opacity(0.30), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Create New Agent")
                .accessibilityIdentifier("familiar.switcher.new")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }

    private func pillButton(
        title: String,
        icon: String,
        accent: Color,
        isSelected: Bool,
        isBusy: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? accent : CantripHomeTheme.sectionHeaderText)
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .white : Color.white.opacity(0.80))
                if isBusy {
                    Circle()
                        .fill(accent)
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                isSelected ? accent.opacity(0.18) : Color.white.opacity(0.045),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    isSelected ? accent.opacity(0.50) : CantripHomeTheme.cardBorder,
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Synced Agent Thread Scope Banner (macOS & iPhone)

struct CantripAgentScopeBanner: View {
    let agent: CantripSpecialistAgent
    var onEditProfile: (() -> Void)? = nil

    private var tint: Color { CantripAgentStyle.accentColor(agent.accent) }

    private var scopeText: String {
        let tools = agent.allowedMCPServers.isEmpty ? "Personal tools" : agent.allowedMCPServers.joined(separator: " · ")
        let repoNote = agent.canAccessCodingProjects ? "coding repos enabled" : "no coding repo access"
        return "Scoped to \(tools) (\(repoNote))"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Synced Agent Thread")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text("· \(scopeText)")
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.76))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !agent.allowedCollaborators.isEmpty {
                Text("↔ Linked with \(agent.allowedCollaborators.count) agent\(agent.allowedCollaborators.count == 1 ? "" : "s")")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(tint.opacity(0.16), in: Capsule())
            }
            if let onEditProfile {
                Button(action: onEditProfile) {
                    HStack(spacing: 4) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Edit")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(tint.opacity(0.24), in: Capsule())
                    .overlay(Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 0.9))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(agent.name) Profile")
                .accessibilityIdentifier("agent.banner.edit")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.32), lineWidth: 1))
    }
}

// MARK: - Specialist Agent Delegation & Consult Result Card

/// Renders Specialist Agent delegation results and read-only consult cards matching
/// `familiar-duo-agents.png` and `familiar-iphone-agent-profile.png`.
struct CantripAgentResultCard: View {
    let result: CantripRemoteHandoffResult
    var onOpenAgent: ((String) -> Void)? = nil

    private var tint: Color { CantripAgentStyle.accentColor(result.agentAccent) }

    private var badgeTitle: String {
        if result.isAsk { return "Read-only" }
        switch result.state {
        case .working: return "Working…"
        case .needsInput: return "Needs Input"
        case .completed: return "Summary"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .other: return "Updated"
        }
    }

    private var badgeColor: Color {
        if result.isAsk { return CantripHomeTheme.connectedGreen }
        switch result.state {
        case .completed: return CantripHomeTheme.connectedGreen
        case .working, .needsInput: return CantripHomeTheme.workingAmber
        case .failed: return Color.red
        case .cancelled, .other: return CantripHomeTheme.sectionHeaderText
        }
    }

    private var timeLabel: String {
        if let finished = result.finishedAt {
            let clock = Date(timeIntervalSince1970: finished).formatted(date: .omitted, time: .shortened)
            guard let started = result.startedAt else { return "Finished \(clock)" }
            let took = CantripSubagentFormat.elapsedLabel(startedAt: started, finishedAt: finished, now: Date())
            return "Finished \(clock) · took \(took)"
        }
        return result.updatedAt.map {
            "Updated \(Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened))"
        } ?? ""
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if result.isAsk {
                    Label("Consulted @\(result.tabTitle)", systemImage: "arrow.left.arrow.right")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(CantripHomeTheme.connectedGreen)
                } else {
                    CantripAgentBadgeIcon(
                        icon: result.agentIcon ?? "sparkles",
                        accentHex: result.agentAccent ?? "#4C9DFF",
                        size: 24,
                        cornerRadius: 6
                    )
                    Text(result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle)
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Text(badgeTitle)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.15), in: Capsule())
                    .overlay(Capsule().strokeBorder(badgeColor.opacity(0.30), lineWidth: 0.8))
            }

            if let consulted = result.consultedAgents, !consulted.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Consulted \(consulted.map { "@\($0)" }.joined(separator: ", ")) (read-only)")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(CantripHomeTheme.connectedGreen)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(CantripHomeTheme.connectedGreen.opacity(0.12), in: Capsule())
            }

            if !result.summary.isEmpty {
                if result.isAsk {
                    Text("“\(result.summary)”")
                        .font(.system(size: 12))
                        .italic()
                        .foregroundStyle(.secondary)
                } else {
                    Text(result.summary)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }

            if !result.detail.isEmpty {
                Text(verbatim: result.detail)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !result.isAsk && (!timeLabel.isEmpty || (onOpenAgent != nil && !result.tabID.isEmpty)) {
                HStack(spacing: 8) {
                    if !timeLabel.isEmpty {
                        Text(timeLabel)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let onOpenAgent, !result.tabID.isEmpty {
                        Button {
                            onOpenAgent(result.tabID)
                        } label: {
                            Text("Open chat →")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(tint)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(result.tabTitle) chat")
                    }
                }
            }
        }
        .padding(12)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: 1)
        )
    }
}
