import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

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

/// Renders Specialist Agent delegation results and read-only consult cards:
/// collapsed by default to a crisp status row (`Working` / `Complete` / `Failed` / `Stopped`),
/// expandable inline with formatted Markdown, and backed by a full formatted modal reader
/// (`CantripAgentOutputSheet`) so long agent responses are never cut off.
struct CantripAgentResultCard: View {
    let result: CantripRemoteHandoffResult
    var onOpenAgent: ((String) -> Void)? = nil

    @State private var isExpanded: Bool
    @State private var showingFullModal = false

    init(result: CantripRemoteHandoffResult, onOpenAgent: ((String) -> Void)? = nil) {
        self.result = result
        self.onOpenAgent = onOpenAgent
        let expandable = !result.formattedOutput.isEmpty
            || !result.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (result.consultedAgents?.isEmpty == false)
        _isExpanded = State(initialValue: result.state == .needsInput && expandable)
    }

    private var tint: Color { CantripAgentStyle.accentColor(result.agentAccent) }
    private var formattedOutput: String { result.formattedOutput }
    private var hasOutput: Bool { !formattedOutput.isEmpty }
    private var trimmedSummary: String { result.summary.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canExpand: Bool {
        hasOutput || !trimmedSummary.isEmpty || (result.consultedAgents?.isEmpty == false)
    }
    private var canOpenModal: Bool { hasOutput && result.state != .working }
    private var canOpenChat: Bool { !result.isAsk && onOpenAgent != nil && !result.tabID.isEmpty }
    private var agentDisplayName: String {
        result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle
    }
    private var headerTitle: String {
        result.isAsk ? "Consulted @\(agentDisplayName)" : agentDisplayName
    }

    static func badgeTitle(for state: CantripRemoteHandoffResult.State) -> String {
        switch state {
        case .working: return "Working"
        case .needsInput: return "Needs Input"
        case .completed: return "Complete"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .other: return "Updated"
        }
    }

    private var badgeTitle: String { Self.badgeTitle(for: result.state) }

    private var badgeColor: Color {
        switch result.state {
        case .completed: return CantripHomeTheme.connectedGreen
        case .working, .needsInput: return CantripHomeTheme.workingAmber
        case .failed: return Color(red: 1.0, green: 0.45, blue: 0.45)
        case .cancelled, .other: return CantripHomeTheme.sectionHeaderText
        }
    }

    private var actionLabelColor: Color {
        CantripHomeTheme.accentSky
    }

    private func staticTimeLabel() -> String {
        if let finished = result.finishedAt {
            let clock = Date(timeIntervalSince1970: finished).formatted(date: .omitted, time: .shortened)
            guard let started = result.startedAt else { return "Finished \(clock)" }
            let took = CantripSubagentFormat.elapsedLabel(startedAt: started, finishedAt: finished, now: Date())
            return "Finished \(clock) · \(took)"
        }
        return result.updatedAt.map {
            "Updated \(Date(timeIntervalSince1970: $0).formatted(date: .omitted, time: .shortened))"
        } ?? ""
    }

    private var headerAccessibilityLabel: String {
        var parts = [headerTitle, badgeTitle]
        if !trimmedSummary.isEmpty { parts.append(trimmedSummary) }
        let time = staticTimeLabel()
        if !time.isEmpty { parts.append(time) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded ? 10 : 0) {
            headerRow
            if isExpanded {
                expandedContent
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
        }
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(tint.opacity(0.32), lineWidth: 1)
        )
        .onChange(of: result.state) { _, newState in
            if newState == .needsInput && canExpand { isExpanded = true }
        }
        .sheet(isPresented: $showingFullModal) {
            CantripAgentOutputSheet(
                result: result,
                onOpenAgent: onOpenAgent.map { open in
                    { id in
                        showingFullModal = false
                        open(id)
                    }
                }
            )
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            if canExpand {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    headerLabel
                        .padding(.leading, 12)
                        .padding(.trailing, trailingActionVisible ? 4 : 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(headerAccessibilityLabel)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityHint(isExpanded ? "Collapses output" : "Expands formatted output")
            } else {
                headerLabel
                    .padding(.leading, 12)
                    .padding(.trailing, trailingActionVisible ? 4 : 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(headerAccessibilityLabel)
            }

            if !isExpanded && canOpenModal {
                Button {
                    showingFullModal = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                        Text("Read")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(actionLabelColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(actionLabelColor.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(actionLabelColor.opacity(0.32), lineWidth: 0.8))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 10)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Read full output from \(agentDisplayName)")
            } else if !isExpanded && canOpenChat, let onOpenAgent {
                Button {
                    onOpenAgent(result.tabID)
                } label: {
                    Text("Open chat")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(actionLabelColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(actionLabelColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(actionLabelColor.opacity(0.32), lineWidth: 0.8))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 10)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Open \(agentDisplayName) chat")
            }
        }
    }

    private var trailingActionVisible: Bool {
        !isExpanded && (canOpenModal || canOpenChat)
    }

    private var headerLabel: some View {
        HStack(alignment: .center, spacing: 8) {
            headerIcon
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(0)
                    statusPill
                        .layoutPriority(1)
                }
                if !isExpanded {
                    collapsedSubtitle
                }
            }
            Spacer(minLength: 4)
            if canExpand {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var headerIcon: some View {
        if result.isAsk {
            Image(systemName: "arrow.left.arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(CantripHomeTheme.connectedGreen)
                .frame(width: 24, height: 24)
                .background(CantripHomeTheme.connectedGreen.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            CantripAgentBadgeIcon(
                icon: result.agentIcon ?? "sparkles",
                accentHex: result.agentAccent ?? "#4C9DFF",
                size: 24,
                cornerRadius: 6
            )
        }
    }

    private var statusPill: some View {
        HStack(spacing: 4) {
            if result.state == .working {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
            } else if result.state == .completed {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.bold))
            }
            Text(badgeTitle)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(badgeColor)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(badgeColor.opacity(0.15), in: Capsule())
        .overlay(Capsule().strokeBorder(badgeColor.opacity(0.30), lineWidth: 0.8))
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var collapsedSubtitle: some View {
        HStack(spacing: 4) {
            timeView
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if !trimmedSummary.isEmpty {
                if hasTimeText {
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(trimmedSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var hasTimeText: Bool {
        (result.state == .working && result.finishedAt == nil && result.startedAt != nil)
            || !staticTimeLabel().isEmpty
    }

    @ViewBuilder
    private var timeView: some View {
        if result.state == .working, result.finishedAt == nil, let started = result.startedAt {
            TimelineView(.periodic(from: Date(timeIntervalSince1970: started), by: 1)) { timeline in
                Text(CantripSubagentFormat.elapsedLabel(startedAt: started, finishedAt: nil, now: timeline.date))
            }
        } else {
            let label = staticTimeLabel()
            if !label.isEmpty {
                Text(label)
            }
        }
    }

    @ViewBuilder
    private var expandedContent: some View {
        Divider().overlay(tint.opacity(0.20))

        if let consulted = result.consultedAgents, !consulted.isEmpty {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption2.weight(.semibold))
                    .padding(.top, 2)
                Text("Consulted \(consulted.map { "@\($0)" }.joined(separator: ", ")) (read-only)")
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(CantripHomeTheme.connectedGreen)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(CantripHomeTheme.connectedGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }

        if !trimmedSummary.isEmpty {
            Text(result.isAsk ? "“\(trimmedSummary)”" : trimmedSummary)
                .font(.caption.weight(result.isAsk ? .regular : .semibold))
                .italic(result.isAsk)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }

        if hasOutput {
            CantripAgentMarkdownView(markdown: formattedOutput, size: .small)
                .padding(.top, 2)
        }

        expandedFooter
    }

    private var expandedFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if hasTimeText {
                timeView
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if canOpenModal || canOpenChat {
                HStack(spacing: 14) {
                    if canOpenModal {
                        Button {
                            showingFullModal = true
                        } label: {
                            Label("Open full view", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(actionLabelColor)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 8)
                    if canOpenChat, let onOpenAgent {
                        Button {
                            onOpenAgent(result.tabID)
                        } label: {
                            Text("Open chat →")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(actionLabelColor)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(agentDisplayName) chat")
                    }
                }
            }
        }
    }
}

// MARK: - Safe Formatted Markdown Renderer for Agent Output

/// Renders Specialist Agent Markdown with full headings, lists, bold/italic, code blocks, and
/// tables using `CantripRichText`, without fetching remote URLs for images.
struct CantripAgentMarkdownView: View {
    let markdown: String
    var size: CantripRichText.Size = .body
    @Environment(\.openURL) private var openURL

    var body: some View {
        let cleaned = CantripTabMentions.markdown(markdown) { _ in false }
        VStack(alignment: .leading, spacing: size == .body ? 10 : 7) {
            ForEach(Array(CantripRichText.displaySegments(cleaned).enumerated()), id: \.offset) { _, segment in
                segmentView(segment)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func segmentView(_ segment: CantripRichText.Segment) -> some View {
        switch segment {
        case .prose(let prose):
            CantripMarkdownText(markdown: prose, size: size, secondary: false) { url in
                openSafe(url)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .code(let code, _):
            CantripCodeBlockText(code: code, size: size, secondary: false)
        case .table(let table):
            CantripMarkdownTable(markdown: table, size: size, secondary: false) { url in
                openSafe(url)
            }
        case .image(let line):
            Label(ChatMarkdownImages.unloadedLabel(line), systemImage: "photo")
                .font(size == .body ? .callout : .caption)
                .foregroundStyle(.secondary)
        }
    }

    private func openSafe(_ url: URL) {
        guard CantripSwipeTaps.allowsTap() else { return }
        guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
        openURL(url)
    }
}

// MARK: - Full Formatted Agent Output Modal

/// Modal sheet displaying a Specialist Agent's complete, formatted Markdown response.
struct CantripAgentOutputSheet: View {
    let result: CantripRemoteHandoffResult
    var onOpenAgent: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?

    private var agentDisplayName: String {
        result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle
    }
    private var badgeTitle: String { CantripAgentResultCard.badgeTitle(for: result.state) }
    private var badgeColor: Color {
        switch result.state {
        case .completed: return CantripHomeTheme.connectedGreen
        case .working, .needsInput: return CantripHomeTheme.workingAmber
        case .failed: return Color(red: 1.0, green: 0.45, blue: 0.45)
        case .cancelled, .other: return CantripHomeTheme.sectionHeaderText
        }
    }
    private var timeSummary: String {
        if let finished = result.finishedAt {
            let clock = Date(timeIntervalSince1970: finished).formatted(date: .abbreviated, time: .shortened)
            guard let started = result.startedAt else { return "Finished \(clock)" }
            let took = CantripSubagentFormat.elapsedLabel(startedAt: started, finishedAt: finished, now: Date())
            return "Finished \(clock) · took \(took)"
        }
        return result.updatedAt.map {
            "Updated \(Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened))"
        } ?? ""
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    metadataHeader
                    Divider().overlay(CantripHomeTheme.hairline)
                    CantripAgentMarkdownView(markdown: result.formattedOutput, size: .body)
                }
                .padding(18)
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle(agentDisplayName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        copyOutput()
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityLabel(copied ? "Copied full output" : "Copy full output")
                }
            }
        }
        .preferredColorScheme(.dark)
        .onDisappear { copyResetTask?.cancel() }
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 680, minHeight: 540, idealHeight: 680)
        #endif
        .accessibilityIdentifier("agent.output.modal")
    }

    private var metadataHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                CantripAgentBadgeIcon(
                    icon: result.agentIcon ?? "sparkles",
                    accentHex: result.agentAccent ?? "#4C9DFF",
                    size: 28,
                    cornerRadius: 7
                )
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(result.isAsk ? "Read-only Consult · @\(agentDisplayName)" : agentDisplayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(badgeTitle)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(badgeColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(badgeColor.opacity(0.15), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if !timeSummary.isEmpty {
                        Text(timeSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if !result.isAsk, let onOpenAgent, !result.tabID.isEmpty {
                    Button {
                        onOpenAgent(result.tabID)
                    } label: {
                        Text("Open chat →")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(CantripHomeTheme.accentSky)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(CantripHomeTheme.accentSky.opacity(0.14), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            if !result.summary.isEmpty {
                Text(result.isAsk ? "“\(result.summary)”" : result.summary)
                    .font(.callout.weight(result.isAsk ? .regular : .medium))
                    .italic(result.isAsk)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let consulted = result.consultedAgents, !consulted.isEmpty {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.caption2.weight(.semibold))
                        .padding(.top, 2)
                    Text("Consulted \(consulted.map { "@\($0)" }.joined(separator: ", ")) (read-only)")
                        .font(.caption.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(CantripHomeTheme.connectedGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(CantripHomeTheme.connectedGreen.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    private func copyOutput() {
        #if os(iOS)
        UIPasteboard.general.string = result.formattedOutput
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.formattedOutput, forType: .string)
        #endif
        copied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000) // check:allow-timer: brief copy confirmation badge reset
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}
