import SwiftUI

/// Conversational AI-assisted Agent Creator matching `agent-creator-ai.png`:
/// - Left pane: AI Rule & Profile Builder chat with quick starter templates and refinement prompt.
/// - Right pane: Live editable Agent draft with expertise, tool/collaborator scopes, and live
///   Rule Set supporting toggle, inline edit, delete, attach from Shared Rule Library, and promote.
struct CantripAgentCreatorView: View {
    @ObservedObject var remote: CantripRemoteModel
    var onOpenRuleLibrary: (() -> Void)? = nil
    var onCreated: ((CantripSpecialistAgent) -> Void)? = nil
    var onDismiss: () -> Void

    @State private var draft: CantripAgentDraft = .empty
    @State private var turns: [CantripAgentDraftTurn] = []
    @State private var promptInput = ""
    @State private var isDrafting = false
    @State private var isSaving = false
    @State private var errorText: String?
    @State private var hasAIDraft = false
    @State private var compactPane = 0 // 0 = Builder, 1 = Draft on narrow screens

    @State private var editingRuleID: String?
    @State private var editingRuleText = ""
    @State private var editingRuleKind: CantripAgentRuleKind = .guidance
    @State private var showingLibraryPicker = false
    @State private var editingExpertise = false
    @State private var editingScopes = false

    private let starterPrompts: [(label: String, prompt: String)] = [
        ("Apartment Scout", "Make an agent for my apartment search. Track listings, keep my rent cap strict, and coordinate with my Finance and Travel agents when planning visits."),
        ("Finance Coach", "Make a Finance Coach agent to monitor recurring bills, compare monthly budgets, keep finance MCP tools read-only, and ask approval before any spending."),
        ("Travel Planner", "Make a Travel Planner agent for flights, award seats, hotels, packing lists, and itineraries, asking approval before any booking."),
        ("Career Coach", "Make a Career Coach agent for interview prep, study schedules, and calendar conflict checks."),
    ]

    init(
        remote: CantripRemoteModel,
        initialDraft: CantripAgentDraft? = nil,
        initialTurns: [CantripAgentDraftTurn] = [],
        onOpenRuleLibrary: (() -> Void)? = nil,
        onCreated: ((CantripSpecialistAgent) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.remote = remote
        self.onOpenRuleLibrary = onOpenRuleLibrary
        self.onCreated = onCreated
        self.onDismiss = onDismiss
        if let initialDraft {
            _draft = State(initialValue: initialDraft)
            _hasAIDraft = State(initialValue: true)
        } else {
            var empty = CantripAgentDraft.empty
            empty.sharedRuleLinks = remote.sharedRules
                .filter(\.autoAttachToNewAgents)
                .map { CantripAgentRuleLink(ruleID: $0.id, paused: false) }
            _draft = State(initialValue: empty)
        }
        _turns = State(initialValue: initialTurns)
    }

    private var activeRuleCount: Int {
        let sharedActive = draft.sharedRuleLinks.filter { link in
            !link.paused && (remote.sharedRules.first(where: { $0.id == link.ruleID })?.enabled ?? true)
        }.count
        let customActive = draft.customRules.filter(\.enabled).count
        return sharedActive + customActive
    }

    private var offRuleCount: Int {
        (draft.sharedRuleLinks.count + draft.customRules.count) - activeRuleCount
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(CantripHomeTheme.hairline)
            if let errorText {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.white)
                    Spacer()
                    Button("Dismiss") { self.errorText = nil }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(CantripHomeTheme.accentSky)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(CantripHomeTheme.workingAmber.opacity(0.14))
            }
            GeometryReader { geo in
                if geo.size.width >= 680 {
                    HStack(spacing: 0) {
                        builderPane
                            .frame(width: max(280, geo.size.width * 0.37))
                        Rectangle().fill(CantripHomeTheme.hairline).frame(width: 1)
                        draftPane
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        Picker("", selection: $compactPane) {
                            Text("AI Builder").tag(0)
                            Text("Draft (\(draft.sharedRuleLinks.count + draft.customRules.count) rules)").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        if compactPane == 0 {
                            builderPane
                        } else {
                            draftPane
                        }
                    }
                }
            }
        }
        .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingLibraryPicker) {
            attachFromLibrarySheet
        }
        #if os(macOS)
        .frame(minWidth: 820, minHeight: 580)
        #endif
        .accessibilityIdentifier("agent.creator.root")
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CantripHomeTheme.accentSky.opacity(0.16))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.32), lineWidth: 1))
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text("Create New Agent")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                Text("Describe what you want — draft the profile, scopes & editable rule set")
                    .font(.system(size: 11.5))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if let onOpenRuleLibrary {
                Button(action: onOpenRuleLibrary) {
                    Label("Rule Library (\(remote.sharedRules.count))", systemImage: "book.closed")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
                }
                .buttonStyle(.plain)
            }

            Button("Cancel", action: onDismiss)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.84))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .buttonStyle(.plain)

            Button {
                Task { await createAgent() }
            } label: {
                HStack(spacing: 5) {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11.5, weight: .bold))
                    }
                    Text("Create Agent")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(
                    draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? CantripHomeTheme.accentBlue.opacity(0.35)
                        : CantripHomeTheme.accentBlue,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(isSaving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("agent.creator.submit")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Left Pane: AI Builder

    private var builderPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Label("AI RULE & PROFILE BUILDER", systemImage: "sparkles")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.accentSky)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(starterPrompts, id: \.label) { item in
                            Button {
                                Task { await sendDraftPrompt(item.prompt) }
                            } label: {
                                Text(item.label)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.9))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.06), in: Capsule())
                                    .overlay(Capsule().strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 0.9))
                            }
                            .buttonStyle(.plain)
                            .disabled(isDrafting)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if turns.isEmpty {
                        Text("Describe your specialist agent's domain, standing rules, or collaborators — or tap a template above to start a live draft.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        ForEach(turns) { turn in
                            builderTurnBubble(turn)
                        }
                    }
                    if isDrafting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Drafting profile & rules…")
                                .font(.caption)
                                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        }
                        .padding(.horizontal, 8)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }

            Divider().overlay(CantripHomeTheme.hairline)

            HStack(spacing: 8) {
                TextField("Refine rules or ask to tighten constraints…", text: $promptInput, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(.white)
                    .onSubmit {
                        let text = promptInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { Task { await sendDraftPrompt(text) } }
                    }
                    .accessibilityIdentifier("agent.creator.prompt")

                Button {
                    let text = promptInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { Task { await sendDraftPrompt(text) } }
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 28, height: 28)
                        .background(CantripHomeTheme.accentBlue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isDrafting || promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("agent.creator.sendPrompt")
            }
            .padding(10)
            .background(CantripHomeTheme.composerSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
            .padding(12)
        }
        .background(CantripHomeTheme.sidebarBackground)
    }

    @ViewBuilder
    private func builderTurnBubble(_ turn: CantripAgentDraftTurn) -> some View {
        if turn.role == "user" {
            Text(turn.text)
                .font(.system(size: 12.5))
                .foregroundStyle(.white)
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CantripHomeTheme.userBubbleSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.userBubbleBorder, lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(turn.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.white.opacity(0.92))
                if !turn.badges.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(turn.badges, id: \.self) { badge in
                                Text(badge)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(CantripHomeTheme.accentSky)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(CantripHomeTheme.accentSky.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 0.9))
        }
    }

    // MARK: - Right Pane: Live Editable Draft

    private var draftPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                identityCard
                scopeAndExpertiseRow
                ruleSetCard
            }
            .padding(16)
        }
    }

    private var identityCard: some View {
        HStack(spacing: 12) {
            CantripAgentBadgeIcon(icon: draft.icon, accentHex: draft.accent, size: 42, cornerRadius: 11)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    TextField("Agent Name", text: $draft.name)
                        .textFieldStyle(.plain)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("agent.creator.name")
                    if hasAIDraft {
                        Text("AI Drafted")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(red: 0.68, green: 0.58, blue: 0.98))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color(red: 0.56, green: 0.44, blue: 0.96).opacity(0.18), in: Capsule())
                    }
                    Text(draft.showInCantrip ? "Familiar + Cantrip" : "Familiar Only")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
                TextField("Short specialty summary…", text: $draft.subtitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            }
            Menu {
                ForEach(["fast", "standard", "deep", "local"], id: \.self) { tier in
                    Button(tier.capitalized) { draft.modelTier = tier }
                }
            } label: {
                Text(draft.modelTier.capitalized + " ▾")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.connectedGreen)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(CantripHomeTheme.connectedGreen.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(CantripHomeTheme.connectedGreen.opacity(0.32), lineWidth: 0.9))
            }
            .menuStyle(.borderlessButton)
        }
        .padding(14)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    private var scopeAndExpertiseRow: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("EXPERTISE & MAIN FEED ROUTING")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Spacer()
                    Button(editingExpertise ? "DONE" : "EDIT") { editingExpertise.toggle() }
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .buttonStyle(.plain)
                }
                if editingExpertise {
                    TextEditor(text: $draft.expertise)
                        .font(.system(size: 12))
                        .frame(minHeight: 62)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Text(draft.expertise.isEmpty ? "Describe what requests Main Feed should route here automatically." : draft.expertise)
                        .font(.system(size: 12.5))
                        .foregroundStyle(draft.expertise.isEmpty ? CantripHomeTheme.timestampText : Color.white.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("SCOPED TOOLS & COLLABORATORS")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Spacer()
                    Button(editingScopes ? "DONE" : "EDIT") { editingScopes.toggle() }
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .buttonStyle(.plain)
                }
                if editingScopes {
                    scopeEditorChips
                } else {
                    scopeSummaryChips
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    private var scopeSummaryChips: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                ForEach(draft.allowedMCPServers.prefix(3), id: \.self) { server in
                    scopeChip(server, tint: CantripHomeTheme.accentSky)
                }
                if draft.allowedMCPServers.isEmpty {
                    scopeChip("Personal Tools", tint: CantripHomeTheme.accentSky)
                }
            }
            HStack(spacing: 5) {
                ForEach(draft.allowedCollaborators.prefix(2), id: \.self) { id in
                    if let collab = remote.agents.first(where: { $0.id == id }) {
                        scopeChip("↔ @\(collab.shortPillLabel)", tint: CantripHomeTheme.connectedGreen)
                    }
                }
                scopeChip(draft.canAccessCodingProjects ? "Coding: On" : "Coding: Off",
                          tint: draft.canAccessCodingProjects ? CantripHomeTheme.workingAmber : CantripHomeTheme.sectionHeaderText)
            }
        }
    }

    private var scopeEditorChips: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !remote.agents.isEmpty {
                Text("Collaborators")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(remote.agents) { agent in
                            let on = draft.allowedCollaborators.contains(agent.id)
                            Button {
                                if on { draft.allowedCollaborators.removeAll { $0 == agent.id } }
                                else { draft.allowedCollaborators.append(agent.id) }
                            } label: {
                                scopeChip((on ? "✓ " : "+ ") + "@\(agent.shortPillLabel)",
                                          tint: on ? CantripHomeTheme.connectedGreen : CantripHomeTheme.sectionHeaderText)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Toggle("Access Coding Projects", isOn: $draft.canAccessCodingProjects)
                .font(.caption)
                .toggleStyle(.switch)
        }
    }

    private func scopeChip(_ title: String, tint: Color) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.30), lineWidth: 0.8))
            .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: - Live Rule Set Card

    private var ruleSetCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Rule Set")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                Text("\(activeRuleCount) active · \(offRuleCount) off")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.05), in: Capsule())
                Spacer()
                Button {
                    showingLibraryPicker = true
                } label: {
                    Label("+ From Library", systemImage: "book.closed")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(CantripHomeTheme.accentSky.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    let rule = CantripAgentCustomRule(
                        instruction: "New standing rule",
                        kind: .guidance,
                        category: "general",
                        enabled: true,
                        origin: "user"
                    )
                    draft.customRules.append(rule)
                    editingRuleID = rule.id
                    editingRuleText = rule.instruction
                    editingRuleKind = rule.kind
                } label: {
                    Text("+ Custom Rule")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if draft.sharedRuleLinks.isEmpty && draft.customRules.isEmpty {
                Text("No rules attached yet. Add from your Shared Rule Library, add a custom rule, or ask the AI builder.")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .padding(.vertical, 8)
            }

            ForEach(draft.sharedRuleLinks, id: \.ruleID) { link in
                if let rule = remote.sharedRules.first(where: { $0.id == link.ruleID }) {
                    sharedRuleDraftRow(rule: rule, link: link)
                }
            }

            ForEach(draft.customRules) { custom in
                customRuleDraftRow(custom)
            }
        }
        .padding(14)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    private func sharedRuleDraftRow(rule: CantripSharedRule, link: CantripAgentRuleLink) -> some View {
        let isOn = !link.paused && rule.enabled
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { !link.paused },
                set: { newVal in
                    if let idx = draft.sharedRuleLinks.firstIndex(where: { $0.ruleID == link.ruleID }) {
                        draft.sharedRuleLinks[idx].paused = !newVal
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 5) {
                Text(rule.instruction)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isOn ? .white : CantripHomeTheme.timestampText)
                    .strikethrough(!isOn)
                HStack(spacing: 6) {
                    CantripRuleKindPill(kind: rule.kind)
                    Text("Shared Library · \(rule.categoryDisplayTitle)")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(CantripAgentStyle.categoryColor(rule.category))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(CantripAgentStyle.categoryColor(rule.category).opacity(0.14), in: Capsule())
                    Text(link.paused ? "Paused locally" : "Synced with \(max(1, rule.linkedCount)) agents")
                        .font(.system(size: 10.5))
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                draft.sharedRuleLinks.removeAll { $0.ruleID == link.ruleID }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.red.opacity(0.8))
                    .frame(width: 28, height: 28)
                    .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unlink rule")
        }
        .padding(10)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 0.9))
    }

    private func customRuleDraftRow(_ custom: CantripAgentCustomRule) -> some View {
        let isEditing = editingRuleID == custom.id
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { custom.enabled },
                set: { enabled in
                    if let idx = draft.customRules.firstIndex(where: { $0.id == custom.id }) {
                        draft.customRules[idx].enabled = enabled
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                if isEditing {
                    HStack(spacing: 8) {
                        TextField("Rule instruction", text: $editingRuleText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.45), lineWidth: 1))
                        Button("Done") {
                            if let idx = draft.customRules.firstIndex(where: { $0.id == custom.id }) {
                                let trimmed = editingRuleText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { draft.customRules[idx].instruction = trimmed }
                                draft.customRules[idx].kind = editingRuleKind
                            }
                            editingRuleID = nil
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(CantripHomeTheme.accentBlue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .buttonStyle(.plain)
                    }
                    Picker("Kind", selection: $editingRuleKind) {
                        Text("Guidance (Prompt)").tag(CantripAgentRuleKind.guidance)
                        Text("Guardrail (Policy Gate)").tag(CantripAgentRuleKind.guardrail)
                    }
                    .pickerStyle(.segmented)
                } else {
                    Text(custom.instruction)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(custom.enabled ? .white : CantripHomeTheme.timestampText)
                        .strikethrough(!custom.enabled)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        CantripRuleKindPill(kind: custom.kind)
                        Text(custom.origin == "ai" ? "New from AI" : "Agent-only · \(custom.category.capitalized)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(custom.origin == "ai" ? CantripHomeTheme.workingAmber : CantripHomeTheme.accentSky)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((custom.origin == "ai" ? CantripHomeTheme.workingAmber : CantripHomeTheme.accentSky).opacity(0.14), in: Capsule())
                            .fixedSize(horizontal: true, vertical: false)

                        if !custom.enabled {
                            Text("Paused (toggled off)")
                                .font(.system(size: 10.5))
                                .lineLimit(1)
                                .foregroundStyle(CantripHomeTheme.timestampText)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            Button {
                                Task { await promoteDraftCustomRule(custom) }
                            } label: {
                                Label("Save to Library", systemImage: "square.and.arrow.up")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(CantripHomeTheme.accentSky)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(CantripHomeTheme.accentSky.opacity(0.12), in: Capsule())
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                Button {
                    editingRuleID = custom.id
                    editingRuleText = custom.instruction
                    editingRuleKind = custom.kind
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    draft.customRules.removeAll { $0.id == custom.id }
                    if editingRuleID == custom.id { editingRuleID = nil }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.red.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color.white.opacity(isEditing ? 0.055 : 0.03), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isEditing ? CantripHomeTheme.accentSky.opacity(0.45) : CantripHomeTheme.cardBorder, lineWidth: 1)
        )
    }

    private var attachFromLibrarySheet: some View {
        NavigationStack {
            List {
                ForEach(remote.sharedRules) { rule in
                    let attached = draft.sharedRuleLinks.contains { $0.ruleID == rule.id }
                    Button {
                        if attached {
                            draft.sharedRuleLinks.removeAll { $0.ruleID == rule.id }
                        } else {
                            draft.sharedRuleLinks.append(CantripAgentRuleLink(ruleID: rule.id, paused: false))
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: attached ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(attached ? CantripHomeTheme.connectedGreen : CantripHomeTheme.sectionHeaderText)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rule.instruction)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                HStack(spacing: 6) {
                                    CantripRuleKindPill(kind: rule.kind)
                                    Text(rule.categoryDisplayTitle)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Attach Shared Rules")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingLibraryPicker = false }
                }
            }
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 380)
        #endif
    }

    // MARK: - Actions

    private func sendDraftPrompt(_ text: String) async {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        promptInput = ""
        errorText = nil
        turns.append(CantripAgentDraftTurn(role: "user", text: cleaned))
        isDrafting = true
        defer { isDrafting = false }
        do {
            let response = try await remote.draftAgent(
                prompt: cleaned,
                currentDraft: hasAIDraft ? draft : nil,
                history: turns
            )
            draft = response.draft
            hasAIDraft = true
            turns.append(CantripAgentDraftTurn(
                role: "assistant",
                text: response.assistantMessage,
                badges: response.badges
            ))
        } catch {
            errorText = "Could not draft agent: \(error.localizedDescription)"
        }
    }

    private func promoteDraftCustomRule(_ custom: CantripAgentCustomRule) async {
        do {
            let payload = CantripRuleUpsertBody(
                instruction: custom.instruction,
                kind: custom.kind,
                category: custom.category,
                enabled: true,
                autoAttachToNewAgents: false,
                guardrailSpec: custom.guardrailSpec
            )
            if let created = try await remote.createSharedRule(payload) {
                draft.customRules.removeAll { $0.id == custom.id }
                draft.sharedRuleLinks.insert(CantripAgentRuleLink(ruleID: created.id, paused: !custom.enabled), at: 0)
            }
        } catch {
            errorText = "Could not save rule to library: \(error.localizedDescription)"
        }
    }

    private func createAgent() async {
        isSaving = true
        errorText = nil
        defer { isSaving = false }
        do {
            let created = try await remote.createAgent(draft)
            onCreated?(created)
            onDismiss()
        } catch {
            errorText = "Could not create agent: \(error.localizedDescription)"
        }
    }
}
