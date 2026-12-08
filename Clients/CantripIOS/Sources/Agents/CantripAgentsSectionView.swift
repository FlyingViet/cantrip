import SwiftUI

// MARK: - Shared Agent Styling & Badges

enum CantripAgentStyle {
    static let accentChoices: [(name: String, hex: String)] = [
        ("Sky", "#4C9DFF"),
        ("Emerald", "#26C281"),
        ("Violet", "#8B7CFF"),
        ("Rose", "#E05A8D"),
        ("Indigo", "#5B7CFA"),
        ("Amber", "#E0A84B"),
    ]

    static let iconChoices: [String] = [
        "airplane", "creditcard", "target", "heart.fill", "house",
        "sparkles", "cart", "calendar", "map", "briefcase", "leaf", "wrench.and.screwdriver",
    ]

    static func accentColor(_ hex: String?) -> Color {
        guard let raw = hex?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.hasPrefix("#"), raw.count == 7,
              let value = UInt64(raw.dropFirst(), radix: 16) else {
            return CantripHomeTheme.accentSky
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func categoryColor(_ category: String) -> Color {
        switch category.lowercased() {
        case "safety": return CantripHomeTheme.connectedGreen
        case "privacy": return Color(red: 0.88, green: 0.38, blue: 0.62)
        case "style": return Color(red: 0.56, green: 0.51, blue: 0.98)
        case "travel": return CantripHomeTheme.accentSky
        case "finance": return Color(red: 0.16, green: 0.78, blue: 0.54)
        case "career": return Color(red: 0.64, green: 0.48, blue: 0.96)
        case "health": return Color(red: 0.92, green: 0.42, blue: 0.55)
        default: return CantripHomeTheme.sectionHeaderText
        }
    }

    static func kindColor(_ kind: CantripAgentRuleKind) -> Color {
        switch kind {
        case .guardrail: return CantripHomeTheme.workingAmber
        case .guidance: return CantripHomeTheme.accentSky
        }
    }
}

struct CantripAgentBadgeIcon: View {
    let icon: String
    let accentHex: String
    var size: CGFloat = 28
    var cornerRadius: CGFloat = 8

    private var tint: Color { CantripAgentStyle.accentColor(accentHex) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(tint.opacity(0.18))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(tint.opacity(0.40), lineWidth: 1)
                )
            Image(systemName: icon.isEmpty ? "sparkles" : icon)
                .font(.system(size: size * 0.48, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

struct CantripRuleKindPill: View {
    let kind: CantripAgentRuleKind

    private var tint: Color { CantripAgentStyle.kindColor(kind) }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: kind == .guardrail ? "shield.lefthalf.filled" : "sparkles")
                .font(.system(size: 9.5, weight: .semibold))
            Text(kind.title)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(tint.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.28), lineWidth: 0.8))
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Collapsible Agents Section (Familiar, Cantrip iOS/Duo, Cantrip macOS)

/// Collapsible Agents section matching the approved mockups:
/// - Expanded by default in Familiar; collapsed by default above Projects in Cantrip iOS/Duo and macOS.
/// - Collapsed single-row bar shows active badge, mini agent avatars, and `+` New shortcut.
/// - Expanded state shows Rule Library + `+` shortcuts, inline filter when >5 agents,
///   and a `Show N more agents` cap above 4 agents.
struct CantripAgentsSectionView: View {
    let agents: [CantripSpecialistAgent]
    let agentSessions: [String: CantripRemoteSession]
    let selectedAgentID: String?
    let defaultExpanded: Bool
    let storageKey: String
    var compactCardChrome: Bool = true
    var showsRuleCountInSubtitle: Bool = true
    var showsSyncBadge: String? = nil
    /// Caps the expanded agent list height in a nested ScrollView so fixed sidebars (macOS) never
    /// inflate window minimum height or crush the Tabs list underneath.
    var maxListHeight: CGFloat? = nil
    let onSelectAgent: (String) -> Void
    var onEditAgent: ((CantripSpecialistAgent) -> Void)? = nil
    let onOpenRuleLibrary: () -> Void
    let onNewAgent: () -> Void

    @State private var isExpanded: Bool
    @State private var filterQuery = ""
    @State private var showingAll = false
    @State private var measuredRowsHeight: CGFloat = 0

    init(
        agents: [CantripSpecialistAgent],
        agentSessions: [String: CantripRemoteSession],
        selectedAgentID: String?,
        defaultExpanded: Bool,
        storageKey: String,
        compactCardChrome: Bool = true,
        showsRuleCountInSubtitle: Bool = true,
        showsSyncBadge: String? = nil,
        maxListHeight: CGFloat? = nil,
        onSelectAgent: @escaping (String) -> Void,
        onEditAgent: ((CantripSpecialistAgent) -> Void)? = nil,
        onOpenRuleLibrary: @escaping () -> Void,
        onNewAgent: @escaping () -> Void
    ) {
        self.agents = agents
        self.agentSessions = agentSessions
        self.selectedAgentID = selectedAgentID
        self.defaultExpanded = defaultExpanded
        self.storageKey = storageKey
        self.compactCardChrome = compactCardChrome
        self.showsRuleCountInSubtitle = showsRuleCountInSubtitle
        self.showsSyncBadge = showsSyncBadge
        self.maxListHeight = maxListHeight
        self.onSelectAgent = onSelectAgent
        self.onEditAgent = onEditAgent
        self.onOpenRuleLibrary = onOpenRuleLibrary
        self.onNewAgent = onNewAgent

        let defaults = UserDefaults.standard
        if defaults.object(forKey: storageKey) != nil {
            _isExpanded = State(initialValue: defaults.bool(forKey: storageKey))
        } else {
            _isExpanded = State(initialValue: defaultExpanded)
        }
    }

    private var activeAgents: [CantripSpecialistAgent] {
        CantripAgentsSectionLogic.activeAgents(in: agents, sessions: agentSessions)
    }

    private var visibleSplit: (shown: [CantripSpecialistAgent], hiddenCount: Int) {
        CantripAgentsSectionLogic.visibleAgents(agents, query: filterQuery, showingAll: showingAll)
    }

    private func setExpanded(_ next: Bool) {
        withAnimation(.easeInOut(duration: 0.18)) {
            isExpanded = next
        }
        UserDefaults.standard.set(next, forKey: storageKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded ? 6 : 0) {
            if isExpanded {
                expandedContent
            } else {
                collapsedBar
            }
        }
        .padding(compactCardChrome ? (isExpanded ? 8 : 0) : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if compactCardChrome {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.03))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                    )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.section")
    }

    // MARK: - Collapsed Single-Row Bar

    private var collapsedBar: some View {
        HStack(spacing: 6) {
            Button {
                setExpanded(true)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Text("AGENTS · \(agents.count)")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                    if !activeAgents.isEmpty {
                        Text("\(activeAgents.count) active")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(CantripHomeTheme.workingAmber.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(CantripHomeTheme.workingAmber.opacity(0.28), lineWidth: 0.7))
                    }
                    if !activeAgents.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(activeAgents.prefix(3)) { agent in
                                CantripAgentBadgeIcon(icon: agent.icon, accentHex: agent.accent, size: 20, cornerRadius: 5)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                }
                .padding(.leading, compactCardChrome ? 12 : 4)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, minHeight: compactCardChrome ? 40 : 34, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show specialist agents")
            .accessibilityLabel("Agents, \(agents.count), collapsed")
            .accessibilityHint("Expands the specialist agents list")
            .accessibilityIdentifier("agents.section.toggle")

            Button(action: onOpenRuleLibrary) {
                Image(systemName: "book.closed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .frame(width: 26, height: 26)
                    .background(CantripHomeTheme.accentSky.opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.24), lineWidth: 0.8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Shared Rule Library")
            .accessibilityLabel("Shared Rule Library")
            .accessibilityIdentifier("agents.section.rules")

            Button(action: onNewAgent) {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.84))
                    .frame(width: 26, height: 26)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 0.8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Create New Agent")
            .accessibilityLabel("New Agent")
            .accessibilityIdentifier("agents.section.new")
        }
        .padding(.trailing, compactCardChrome ? 8 : 4)
    }

    // MARK: - Expanded Section

    @ViewBuilder
    private var expandedContent: some View {
        HStack(spacing: 6) {
            Button {
                setExpanded(false)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Text("AGENTS · \(agents.count)")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .lineLimit(1)
                    if !activeAgents.isEmpty {
                        Text("\(activeAgents.count) active")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(CantripHomeTheme.workingAmber.opacity(0.14), in: Capsule())
                            .overlay(Capsule().strokeBorder(CantripHomeTheme.workingAmber.opacity(0.28), lineWidth: 0.7))
                    } else if let showsSyncBadge, !showsSyncBadge.isEmpty {
                        Text(showsSyncBadge)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(CantripHomeTheme.accentSky)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(CantripHomeTheme.accentSky.opacity(0.14), in: Capsule())
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Collapse specialist agents")
            .accessibilityLabel("Agents, \(agents.count), expanded")
            .accessibilityHint("Collapses the specialist agents list")
            .accessibilityIdentifier("agents.section.toggle")

            Button(action: onOpenRuleLibrary) {
                Image(systemName: "book.closed")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .frame(width: 26, height: 26)
                    .background(CantripHomeTheme.accentSky.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.28), lineWidth: 0.8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Shared Rule Library")
            .accessibilityLabel("Shared Rule Library")
            .accessibilityIdentifier("agents.section.rules")

            Button(action: onNewAgent) {
                Image(systemName: "plus")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.86))
                    .frame(width: 26, height: 26)
                    .background(CantripHomeTheme.accentBlue.opacity(0.22), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.32), lineWidth: 0.8))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Create New Agent")
            .accessibilityLabel("New Agent")
            .accessibilityIdentifier("agents.section.new")
        }
        .padding(.horizontal, 4)

        if CantripAgentsSectionLogic.showsFilterBar(totalCount: agents.count) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                TextField("Filter \(agents.count) agents…", text: $filterQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.white)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .accessibilityIdentifier("agents.section.filter")
                if !filterQuery.isEmpty {
                    Button { filterQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(CantripHomeTheme.timestampText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 0.8))
        }

        if agents.isEmpty {
            HStack(spacing: 8) {
                Text("No specialist agents yet.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                Spacer()
                Button("Create with AI", action: onNewAgent)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        } else {
            let split = visibleSplit
            if let maxListHeight {
                let estimatedHeight = CGFloat(split.shown.count) * 46
                let targetHeight = min(measuredRowsHeight > 0 ? measuredRowsHeight : estimatedHeight, maxListHeight)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 3) {
                        ForEach(split.shown) { agent in
                            agentRow(agent)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if height > 0, abs(height - measuredRowsHeight) > 0.5 {
                            measuredRowsHeight = height
                        }
                    }
                }
                .frame(height: targetHeight)
                showMoreToggle(hiddenCount: split.hiddenCount)
            } else {
                VStack(spacing: 3) {
                    ForEach(split.shown) { agent in
                        agentRow(agent)
                    }
                }
                showMoreToggle(hiddenCount: split.hiddenCount)
            }
        }
    }

    @ViewBuilder
    private func showMoreToggle(hiddenCount: Int) -> some View {
        if hiddenCount > 0 {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showingAll = true }
            } label: {
                HStack(spacing: 4) {
                    Spacer()
                    Text("Show \(hiddenCount) more agent\(hiddenCount == 1 ? "" : "s")")
                        .font(.system(size: 11.5, weight: .semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9.5, weight: .bold))
                    Spacer()
                }
                .foregroundStyle(CantripHomeTheme.accentSky)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agents.section.showMore")
        } else if showingAll && agents.count > CantripAgentsSectionLogic.defaultVisibleCap && filterQuery.isEmpty {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showingAll = false }
            } label: {
                HStack(spacing: 4) {
                    Spacer()
                    Text("Show fewer")
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .bold))
                    Spacer()
                }
                .foregroundStyle(CantripHomeTheme.timestampText)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func agentRow(_ agent: CantripSpecialistAgent) -> some View {
        let isSelected = selectedAgentID == agent.id
        let session = agentSessions[agent.id]
        let isStreaming = session?.isStreaming == true || agent.isStreaming == true
        let pendingInputs = session?.pendingInputCount ?? agent.pendingInputCount ?? 0
        let tint = CantripAgentStyle.accentColor(agent.accent)
        let ruleText = showsRuleCountInSubtitle && agent.effectiveTotalRuleCount > 0
            ? "\(agent.subtitle.isEmpty ? "Specialist" : agent.subtitle) · \(agent.effectiveTotalRuleCount) rules"
            : (agent.subtitle.isEmpty ? "Specialist agent" : agent.subtitle)

        return HStack(spacing: 4) {
            Button {
                onSelectAgent(agent.id)
            } label: {
                HStack(spacing: 9) {
                    CantripAgentBadgeIcon(icon: agent.icon, accentHex: agent.accent, size: 28, cornerRadius: 8)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(agent.name)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : Color.white.opacity(0.92))
                            .lineLimit(1)
                        Text(ruleText)
                            .font(.system(size: 11))
                            .foregroundStyle(CantripHomeTheme.timestampText)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    trailingIndicator(isStreaming: isStreaming, pendingInputs: pendingInputs, isSelected: isSelected, agent: agent)
                }
                .padding(.leading, 8)
                .padding(.trailing, onEditAgent == nil ? 8 : 4)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("agents.row.\(agent.id)")

            if let onEditAgent {
                Button {
                    onEditAgent(agent)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? tint : CantripHomeTheme.sectionHeaderText)
                        .frame(width: 24, height: 26)
                        .background(Color.white.opacity(isSelected ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 4)
                .help("View & edit \(agent.name) definition")
                .accessibilityLabel("Edit \(agent.name)")
                .accessibilityIdentifier("agents.row.edit.\(agent.id)")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isSelected ? tint.opacity(0.16) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isSelected ? tint.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contextMenu {
            Button {
                onSelectAgent(agent.id)
            } label: {
                Label("Open Agent Chat", systemImage: "bubble.left.and.bubble.right")
            }
            if let onEditAgent {
                Button {
                    onEditAgent(agent)
                } label: {
                    Label("View & Edit Definition…", systemImage: "slider.horizontal.3")
                }
            }
            Button(action: onOpenRuleLibrary) {
                Label("Shared Rule Library", systemImage: "book.closed")
            }
        }
    }

    @ViewBuilder
    private func trailingIndicator(
        isStreaming: Bool,
        pendingInputs: Int,
        isSelected: Bool,
        agent: CantripSpecialistAgent
    ) -> some View {
        if pendingInputs > 0 {
            Text("\(pendingInputs)")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(minWidth: 18, minHeight: 18)
                .padding(.horizontal, 4)
                .background(CantripHomeTheme.accentBlue, in: Capsule())
        } else if isStreaming {
            Text("now")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(CantripHomeTheme.workingAmber)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(CantripHomeTheme.workingAmber.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(CantripHomeTheme.workingAmber.opacity(0.32), lineWidth: 0.7))
        } else if isSelected {
            Text("active")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(CantripHomeTheme.connectedGreen)
        } else {
            let rel = CantripAgentDates.compactRelative(from: agent.lastActivityDate)
            if !rel.isEmpty {
                Text(rel)
                    .font(.system(size: 10.5))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .monospacedDigit()
            }
        }
    }
}

#if DEBUG
/// Generic, privacy-clean fixture agents and rules used exclusively by DEBUG UI screenshot tests.
enum CantripAgentsDemoFixtures {
    static let ruleSafetyID = "10000000-0000-0000-0000-000000000001"
    static let rulePrivacyID = "10000000-0000-0000-0000-000000000002"
    static let ruleStyleID = "10000000-0000-0000-0000-000000000003"
    static let ruleTravelID = "10000000-0000-0000-0000-000000000004"

    static let travelID = "20000000-0000-0000-0000-000000000001"
    static let financeID = "20000000-0000-0000-0000-000000000002"
    static let apartmentID = "20000000-0000-0000-0000-000000000003"
    static let careerID = "20000000-0000-0000-0000-000000000004"
    static let healthID = "20000000-0000-0000-0000-000000000005"
    static let shoppingID = "20000000-0000-0000-0000-000000000006"

    static func sampleRules() -> [CantripSharedRule] {
        [
            CantripSharedRule(
                id: ruleSafetyID,
                title: "Ask approval before spending, booking, or messaging anyone",
                instruction: "Always pause and ask for explicit confirmation before booking travel, modifying financial records, sending outbound messages, or deleting data.",
                kind: .guardrail,
                category: "safety",
                enabled: true,
                autoAttachToNewAgents: true,
                guardrailSpec: CantripAgentGuardrailSpec(preset: .approvalBeforeSpending),
                linkedAgentIDs: [travelID, financeID, apartmentID, careerID, shoppingID],
                activeAgentCount: 5
            ),
            CantripSharedRule(
                id: rulePrivacyID,
                title: "Never share raw account numbers, tokens, or private notes across agents",
                instruction: "Never expose raw account numbers, credentials, tokens, or private personal notes during agent-to-agent consults.",
                kind: .guardrail,
                category: "privacy",
                enabled: true,
                autoAttachToNewAgents: true,
                guardrailSpec: CantripAgentGuardrailSpec(preset: .readOnlyMCP),
                linkedAgentIDs: [travelID, financeID, healthID],
                activeAgentCount: 3
            ),
            CantripSharedRule(
                id: ruleStyleID,
                title: "Lead with one clear recommendation and concise bullet tradeoffs",
                instruction: "Lead with a concise top recommendation followed by a short bullet list of tradeoffs.",
                kind: .guidance,
                category: "style",
                enabled: true,
                autoAttachToNewAgents: true,
                linkedAgentIDs: [travelID, financeID, apartmentID, careerID, healthID, shoppingID],
                activeAgentCount: 6
            ),
            CantripSharedRule(
                id: ruleTravelID,
                title: "Cross-check calendar & schedules before suggesting trip dates",
                instruction: "Cross-check upcoming calendar events and interview windows before recommending departure or return dates.",
                kind: .guidance,
                category: "travel",
                enabled: false,
                autoAttachToNewAgents: false,
                linkedAgentIDs: [travelID, apartmentID],
                activeAgentCount: 0
            ),
        ]
    }

    static func sampleAgents() -> [CantripSpecialistAgent] {
        let now = ISO8601DateFormatter().string(from: Date())
        let fourMinAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-240))
        let oneDayAgo = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-86_400))
        return [
            CantripSpecialistAgent(
                id: travelID,
                name: "Travel Planner",
                subtitle: "Trip Hub · Flights & packing",
                icon: "airplane",
                accent: "#4C9DFF",
                expertise: "Handles flights, award seats, hotels, packing lists, airport transit, and itineraries. Main Feed routes trip requests here automatically.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: ruleSafetyID),
                    CantripAgentRuleLink(ruleID: rulePrivacyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [
                    CantripAgentCustomRule(instruction: "Prefer nonstop flights and compare award availability first", kind: .guidance, category: "travel", enabled: true),
                    CantripAgentCustomRule(instruction: "Consult @Career Coach before suggesting travel dates", kind: .guidance, category: "travel", enabled: true),
                ],
                allowedMCPServers: ["personal", "seats_aero", "kiwi"],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: true,
                allowedCollaborators: [financeID, careerID],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "standard",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar,
                lastActivityAt: now,
                activeRuleCount: 5,
                totalRuleCount: 5,
                isStreaming: true
            ),
            CantripSpecialistAgent(
                id: financeID,
                name: "Finance Coach",
                subtitle: "Budgets & recurring bills",
                icon: "creditcard",
                accent: "#26C281",
                expertise: "Tracks monthly budgets, recurring bills, and discretionary spend caps.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: ruleSafetyID),
                    CantripAgentRuleLink(ruleID: rulePrivacyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [
                    CantripAgentCustomRule(instruction: "Keep finance tools strictly read-only unless explicitly confirmed", kind: .guardrail, category: "finance", enabled: true, guardrailSpec: CantripAgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: ["homelab"])),
                ],
                allowedMCPServers: ["homelab", "personal"],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: true,
                allowedCollaborators: [travelID, apartmentID],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "standard",
                privacyMode: "localOnly",
                notificationTarget: .familiar,
                lastActivityAt: now,
                activeRuleCount: 4,
                totalRuleCount: 4,
                pendingInputCount: 1
            ),
            CantripSpecialistAgent(
                id: apartmentID,
                name: "Apartment Scout",
                subtitle: "Listings & lease comparisons",
                icon: "house",
                accent: "#5B7CFA",
                expertise: "Tracks apartment listings, neighborhood tradeoffs, and tour scheduling.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: ruleSafetyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [
                    CantripAgentCustomRule(instruction: "Prioritize in-unit laundry and skip broker-fee listings over budget", kind: .guidance, category: "general", enabled: true, origin: "ai"),
                ],
                allowedMCPServers: ["personal"],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: true,
                allowedCollaborators: [financeID, travelID],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "standard",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar,
                lastActivityAt: now,
                activeRuleCount: 3,
                totalRuleCount: 3,
                isStreaming: true
            ),
            CantripSpecialistAgent(
                id: careerID,
                name: "Career Coach",
                subtitle: "Interview prep & scheduling",
                icon: "target",
                accent: "#8B7CFF",
                expertise: "Coordinates interview prep, study plans, and schedule checks.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: ruleSafetyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [],
                allowedMCPServers: ["personal"],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: true,
                allowedCollaborators: [travelID],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "standard",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar,
                lastActivityAt: fourMinAgo,
                activeRuleCount: 2,
                totalRuleCount: 2
            ),
            CantripSpecialistAgent(
                id: healthID,
                name: "Health & Recovery",
                subtitle: "Sleep, workouts & habits",
                icon: "heart.fill",
                accent: "#E05A8D",
                expertise: "Tracks recovery metrics, workout consistency, and daily habits.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: rulePrivacyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [],
                allowedMCPServers: ["personal"],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: false,
                allowedCollaborators: [],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "fast",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar,
                lastActivityAt: oneDayAgo,
                activeRuleCount: 2,
                totalRuleCount: 2
            ),
            CantripSpecialistAgent(
                id: shoppingID,
                name: "Shopping & Deals",
                subtitle: "Price checks & wishlists",
                icon: "cart",
                accent: "#E0A84B",
                expertise: "Compares product specs, warranty policies, and price drops.",
                sharedRuleLinks: [
                    CantripAgentRuleLink(ruleID: ruleSafetyID),
                    CantripAgentRuleLink(ruleID: ruleStyleID),
                ],
                customRules: [],
                allowedMCPServers: [],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: true,
                allowedCollaborators: [financeID],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "fast",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar,
                lastActivityAt: oneDayAgo,
                activeRuleCount: 2,
                totalRuleCount: 2
            ),
        ]
    }
}
#endif
