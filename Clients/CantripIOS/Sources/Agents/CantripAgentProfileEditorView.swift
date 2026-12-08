import SwiftUI

/// Edit Agent profile, standing rules, tool/Space scopes, collaborators, visibility, firewall,
/// notification target, and model/privacy tier — matching `familiar-iphone-agent-profile.png`.
struct CantripAgentProfileEditorView: View {
    @ObservedObject var remote: CantripRemoteModel
    let agent: CantripSpecialistAgent
    var onOpenRuleLibrary: (() -> Void)? = nil
    var onDeleted: (() -> Void)? = nil
    var onDismiss: () -> Void

    @State private var name: String
    @State private var subtitle: String
    @State private var icon: String
    @State private var accent: String
    @State private var expertise: String
    @State private var sharedRuleLinks: [CantripAgentRuleLink]
    @State private var customRules: [CantripAgentCustomRule]
    @State private var allowedMCPServers: Set<String>
    @State private var ownedSpaceIDs: Set<String>
    @State private var ownedTaskIDs: Set<String>
    @State private var collaborateWithAgents: Bool
    @State private var allowedCollaborators: Set<String>
    @State private var showInCantrip: Bool
    @State private var canAccessCodingProjects: Bool
    @State private var modelTier: String
    @State private var privacyMode: String
    @State private var notificationTarget: CantripAgentNotificationTarget

    @State private var editingCustomRuleID: String?
    @State private var editingCustomText = ""
    @State private var editingCustomKind: CantripAgentRuleKind = .guidance
    @State private var editingCustomPreset: CantripAgentGuardrailSpec.Preset = .approvalBeforeSpending
    @State private var showingAttachLibrary = false
    @State private var confirmingDelete = false
    @State private var isSaving = false
    @State private var errorText: String?

    init(
        remote: CantripRemoteModel,
        agent: CantripSpecialistAgent,
        onOpenRuleLibrary: (() -> Void)? = nil,
        onDeleted: (() -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.remote = remote
        self.agent = agent
        self.onOpenRuleLibrary = onOpenRuleLibrary
        self.onDeleted = onDeleted
        self.onDismiss = onDismiss
        _name = State(initialValue: agent.name)
        _subtitle = State(initialValue: agent.subtitle)
        _icon = State(initialValue: agent.icon)
        _accent = State(initialValue: agent.accent)
        _expertise = State(initialValue: agent.expertise)
        _sharedRuleLinks = State(initialValue: agent.sharedRuleLinks)
        _customRules = State(initialValue: agent.customRules)
        _allowedMCPServers = State(initialValue: Set(agent.allowedMCPServers))
        _ownedSpaceIDs = State(initialValue: Set(agent.ownedSpaceIDs))
        _ownedTaskIDs = State(initialValue: Set(agent.ownedTaskIDs))
        _collaborateWithAgents = State(initialValue: agent.collaborateWithAgents)
        _allowedCollaborators = State(initialValue: Set(agent.allowedCollaborators))
        _showInCantrip = State(initialValue: agent.showInCantrip)
        _canAccessCodingProjects = State(initialValue: agent.canAccessCodingProjects)
        _modelTier = State(initialValue: agent.modelTier)
        _privacyMode = State(initialValue: agent.privacyMode)
        _notificationTarget = State(initialValue: agent.notificationTarget)
    }

    private var accentName: String {
        CantripAgentStyle.accentChoices.first { $0.hex.caseInsensitiveCompare(accent) == .orderedSame }?.name ?? "Sky"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                    }
                    identitySection
                    expertiseSection
                    standingRulesSection
                    scopesSection
                    togglesAndPrivacySection
                    deleteButton
                }
                .padding(16)
            }
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("Edit Agent")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDismiss)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .sheet(isPresented: $showingAttachLibrary) {
                attachLibrarySheet
            }
            .confirmationDialog("Delete \(agent.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete Agent", role: .destructive) { Task { await deleteAgent() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes the agent and its isolated conversation. Linked Spaces and Shared Rules remain intact.")
            }
        }
        .preferredColorScheme(.dark)
        .task(id: agent.id) {
            await loadEditorMetadata()
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 620)
        #endif
        .accessibilityIdentifier("agent.profile.editor")
    }

    private func loadEditorMetadata() async {
        async let detailLoad: Void = { _ = await remote.loadAgentDetail(id: agent.id) }()
        async let rulesLoad: Void = {
            if remote.sharedRules.isEmpty || remote.availableAgentMCPServers.isEmpty {
                await remote.refreshAgentsAndRules(silent: true)
            }
        }()
        async let spacesLoad: Void = {
            if remote.homeSpaces.isEmpty {
                await remote.refreshHomeSpaces()
            }
        }()
        _ = await (detailLoad, rulesLoad, spacesLoad)
    }

    // MARK: - Identity

    private var identitySection: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(CantripAgentStyle.iconChoices, id: \.self) { symbol in
                    Button {
                        icon = symbol
                    } label: {
                        Label(symbol, systemImage: symbol)
                    }
                }
            } label: {
                CantripAgentBadgeIcon(icon: icon, accentHex: accent, size: 46, cornerRadius: 12)
            }
            .menuStyle(.borderlessButton)

            VStack(alignment: .leading, spacing: 4) {
                TextField("Agent Name", text: $name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                TextField("Specialty subtitle…", text: $subtitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            }

            Menu {
                ForEach(CantripAgentStyle.accentChoices, id: \.hex) { choice in
                    Button(choice.name) { accent = choice.hex }
                }
            } label: {
                Text(accentName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(CantripAgentStyle.accentColor(accent))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(CantripAgentStyle.accentColor(accent).opacity(0.16), in: Capsule())
            }
            .menuStyle(.borderlessButton)
        }
        .padding(13)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    // MARK: - Expertise

    private var expertiseSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("EXPERTISE & DELEGATION TRIGGER")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            TextEditor(text: $expertise)
                .font(.system(size: 13.5))
                .foregroundStyle(.white)
                .frame(minHeight: 104)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    // MARK: - Standing Rules

    private var standingRulesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("STANDING RULES (INJECTED EVERY TURN)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                Spacer()
                if let onOpenRuleLibrary {
                    Button("Library", action: onOpenRuleLibrary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        .buttonStyle(.plain)
                }
                Button("+ Attach") { showingAttachLibrary = true }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .buttonStyle(.plain)
                Button("+ Custom") {
                    let rule = CantripAgentCustomRule(instruction: "New rule", kind: .guidance, category: "general", enabled: true)
                    customRules.append(rule)
                    editingCustomRuleID = rule.id
                    editingCustomText = rule.instruction
                    editingCustomKind = rule.kind
                    editingCustomPreset = rule.guardrailSpec?.preset ?? .approvalBeforeSpending
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .buttonStyle(.plain)
            }

            VStack(spacing: 0) {
                ForEach(sharedRuleLinks, id: \.ruleID) { link in
                    if let shared = remote.sharedRules.first(where: { $0.id == link.ruleID }) {
                        sharedLinkRow(
                            title: shared.title,
                            instruction: shared.instruction,
                            kind: shared.kind,
                            globallyEnabled: shared.enabled,
                            guardrailPreset: shared.guardrailSpec?.preset,
                            link: link
                        )
                        Divider().overlay(CantripHomeTheme.hairline)
                    } else if let resolved = (remote.agentDetails[agent.id]?.resolvedRules ?? agent.resolvedRules)?
                        .first(where: { $0.sharedRuleID == link.ruleID }) {
                        sharedLinkRow(
                            title: resolved.title,
                            instruction: resolved.instruction,
                            kind: resolved.kind,
                            globallyEnabled: resolved.globallyEnabled,
                            guardrailPreset: resolved.guardrailSpec?.preset,
                            link: link
                        )
                        Divider().overlay(CantripHomeTheme.hairline)
                    }
                }
                ForEach(customRules) { custom in
                    customRuleRow(custom)
                    Divider().overlay(CantripHomeTheme.hairline)
                }
                if sharedRuleLinks.isEmpty && customRules.isEmpty {
                    Text("No standing rules yet. Attach from Rule Library or add an agent-only rule.")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    private func sharedLinkRow(
        title: String,
        instruction: String,
        kind: CantripAgentRuleKind,
        globallyEnabled: Bool,
        guardrailPreset: CantripAgentGuardrailSpec.Preset?,
        link: CantripAgentRuleLink
    ) -> some View {
        let active = globallyEnabled && !link.paused
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { !link.paused },
                set: { on in
                    if let idx = sharedRuleLinks.firstIndex(where: { $0.ruleID == link.ruleID }) {
                        sharedRuleLinks[idx].paused = !on
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 4) {
                if !title.isEmpty && title != instruction {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(active ? .white : CantripHomeTheme.timestampText)
                        .strikethrough(!active)
                }
                Text(instruction)
                    .font(.system(size: 12.5))
                    .foregroundStyle(active ? Color.white.opacity(0.86) : CantripHomeTheme.timestampText)
                    .strikethrough(!active)
                CantripAgentChipFlow(spacing: 6) {
                    CantripRuleKindPill(kind: kind)
                    if let guardrailPreset {
                        Text(guardrailPreset.title)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Text(globallyEnabled ? (link.paused ? "Paused on this agent" : "Shared Library") : "Paused globally")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                sharedRuleLinks.removeAll { $0.ruleID == link.ruleID }
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(CantripHomeTheme.timestampText)
            }
            .buttonStyle(.plain)
            .help("Unlink shared rule from this agent")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func customRuleRow(_ custom: CantripAgentCustomRule) -> some View {
        let isEditing = editingCustomRuleID == custom.id
        return HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { custom.enabled },
                set: { on in
                    if let idx = customRules.firstIndex(where: { $0.id == custom.id }) {
                        customRules[idx].enabled = on
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 5) {
                if isEditing {
                    HStack(spacing: 6) {
                        TextField("Rule", text: $editingCustomText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Button("Done") {
                            if let idx = customRules.firstIndex(where: { $0.id == custom.id }) {
                                let trimmed = editingCustomText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !trimmed.isEmpty { customRules[idx].instruction = trimmed }
                                customRules[idx].kind = editingCustomKind
                                if editingCustomKind == .guardrail {
                                    var spec = customRules[idx].guardrailSpec ?? CantripAgentGuardrailSpec(preset: editingCustomPreset)
                                    spec.preset = editingCustomPreset
                                    customRules[idx].guardrailSpec = spec
                                } else {
                                    customRules[idx].guardrailSpec = nil
                                }
                            }
                            editingCustomRuleID = nil
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .buttonStyle(.plain)
                    }
                    Picker("Kind", selection: $editingCustomKind) {
                        Text("Guidance").tag(CantripAgentRuleKind.guidance)
                        Text("Guardrail").tag(CantripAgentRuleKind.guardrail)
                    }
                    .pickerStyle(.segmented)
                    if editingCustomKind == .guardrail {
                        Picker("Guardrail Gate", selection: $editingCustomPreset) {
                            ForEach(CantripAgentGuardrailSpec.Preset.allCases.filter { $0 != .custom }) { preset in
                                Text(preset.title).tag(preset)
                            }
                        }
                        .pickerStyle(.menu)
                        .font(.caption)
                    }
                } else {
                    Text(custom.instruction)
                        .font(.system(size: 13))
                        .foregroundStyle(custom.enabled ? .white : CantripHomeTheme.timestampText)
                        .strikethrough(!custom.enabled)
                }
                CantripAgentChipFlow(spacing: 6) {
                    CantripRuleKindPill(kind: custom.kind)
                    if let preset = custom.guardrailSpec?.preset {
                        Text(preset.title)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(CantripHomeTheme.workingAmber)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Text("Agent-only")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .fixedSize(horizontal: true, vertical: false)
                    Button {
                        Task { await promote(custom) }
                    } label: {
                        Text("↑ Promote")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(CantripHomeTheme.accentSky)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                Button {
                    editingCustomRuleID = custom.id
                    editingCustomText = custom.instruction
                    editingCustomKind = custom.kind
                    editingCustomPreset = custom.guardrailSpec?.preset ?? .approvalBeforeSpending
                } label: {
                    Image(systemName: "pencil")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                }
                .buttonStyle(.plain)
                Button {
                    customRules.removeAll { $0.id == custom.id }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(Color.red.opacity(0.8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: - Scoped Tools, Spaces & Collaborators

    private var scopesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SCOPED TOOLS, SPACES & TASKS")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)

            let servers = Array(Set(remote.availableAgentMCPServers + Array(allowedMCPServers))).sorted()
            if !servers.isEmpty {
                Text("ALLOWED MCP SERVERS")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(servers, id: \.self) { server in
                            let on = allowedMCPServers.contains(server)
                            toggleChip(title: server, active: on, tint: CantripHomeTheme.accentSky) {
                                if on { allowedMCPServers.remove(server) } else { allowedMCPServers.insert(server) }
                            }
                        }
                    }
                }
            }

            if !remote.homeSpaces.isEmpty {
                Text("OWNED SPACES")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .padding(.top, 2)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(remote.homeSpaces) { space in
                            let on = ownedSpaceIDs.contains(space.id)
                            toggleChip(title: space.name, active: on, tint: CantripHomeTheme.connectedGreen) {
                                if on { ownedSpaceIDs.remove(space.id) } else { ownedSpaceIDs.insert(space.id) }
                            }
                        }
                    }
                }
            }

            let availableTasks = selectableTasks
            if !availableTasks.isEmpty {
                Text("OWNED SCHEDULED TASKS")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .padding(.top, 2)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(availableTasks, id: \.id) { task in
                            let on = ownedTaskIDs.contains(task.id)
                            toggleChip(title: task.title, active: on, tint: CantripHomeTheme.workingAmber) {
                                if on { ownedTaskIDs.remove(task.id) } else { ownedTaskIDs.insert(task.id) }
                            }
                        }
                    }
                }
            }

            let otherAgents = remote.agents.filter { $0.id != agent.id }
            if collaborateWithAgents && !otherAgents.isEmpty {
                Text("ALLOWED COLLABORATORS (HOP DEPTH 1 · READ-ONLY MCP)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .padding(.top, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(otherAgents) { other in
                            let on = allowedCollaborators.contains(other.id)
                            toggleChip(title: "@\(other.name)", active: on, tint: CantripAgentStyle.accentColor(other.accent)) {
                                if on { allowedCollaborators.remove(other.id) } else { allowedCollaborators.insert(other.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var selectableTasks: [(id: String, title: String)] {
        var seen = Set<String>()
        var result: [(id: String, title: String)] = []
        for task in remote.homeTasks {
            if seen.insert(task.id.uuidString).inserted {
                result.append((task.id.uuidString, task.title))
            }
        }
        for task in remote.agentDetails[agent.id]?.tasks ?? [] {
            if seen.insert(task.id).inserted {
                result.append((task.id, task.title))
            }
        }
        return result
    }

    private func toggleChip(title: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: active ? "checkmark" : "plus")
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(active ? tint : CantripHomeTheme.sectionHeaderText)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(active ? tint.opacity(0.16) : Color.white.opacity(0.04), in: Capsule())
            .overlay(Capsule().strokeBorder(active ? tint.opacity(0.40) : CantripHomeTheme.cardBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Toggles, Notifications & Privacy

    private var togglesAndPrivacySection: some View {
        VStack(spacing: 0) {
            toggleRow(
                title: "Collaborate with other Agents",
                subtitle: "Read-only consults with max hop depth 1",
                isOn: $collaborateWithAgents
            )
            Divider().overlay(CantripHomeTheme.hairline)
            toggleRow(
                title: "Show in Cantrip (Mac & iOS)",
                subtitle: "Visible under collapsible Agents section",
                isOn: $showInCantrip
            )
            Divider().overlay(CantripHomeTheme.hairline)
            toggleRow(
                title: "Access Cantrip Coding Projects",
                subtitle: "Keep personal agents isolated from dev repos",
                isOn: $canAccessCodingProjects
            )
            Divider().overlay(CantripHomeTheme.hairline)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Notifications")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(notificationTarget.detail)
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                Spacer()
                Picker("", selection: $notificationTarget) {
                    ForEach(CantripAgentNotificationTarget.allCases) { target in
                        Text(target.title).tag(target)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            .padding(12)
            Divider().overlay(CantripHomeTheme.hairline)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Model & Privacy")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Tier: \(modelTier.capitalized) · \(privacyMode == "localOnly" ? "Local only" : "Cloud allowed")")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                Spacer()
                Menu {
                    Section("Model Tier") {
                        ForEach(["fast", "standard", "deep", "local"], id: \.self) { tier in
                            Button(tier.capitalized) { modelTier = tier }
                        }
                    }
                    Section("Privacy") {
                        Button("Cloud allowed") { privacyMode = "cloudAllowed" }
                        Button("Local only") { privacyMode = "localOnly" }
                    }
                } label: {
                    Text(modelTier.capitalized + " ▾")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
                .menuStyle(.borderlessButton)
            }
            .padding(12)
        }
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    private func toggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
            }
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch)
        }
        .padding(12)
    }

    private var deleteButton: some View {
        Button(role: .destructive) {
            confirmingDelete = true
        } label: {
            Label("Delete Agent", systemImage: "trash")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(red: 0.96, green: 0.45, blue: 0.48))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.red.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.red.opacity(0.28), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var attachLibrarySheet: some View {
        NavigationStack {
            List {
                ForEach(remote.sharedRules) { rule in
                    let attached = sharedRuleLinks.contains { $0.ruleID == rule.id }
                    Button {
                        if attached { sharedRuleLinks.removeAll { $0.ruleID == rule.id } }
                        else { sharedRuleLinks.append(CantripAgentRuleLink(ruleID: rule.id, paused: false)) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: attached ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(attached ? CantripHomeTheme.connectedGreen : CantripHomeTheme.sectionHeaderText)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rule.instruction).font(.subheadline)
                                CantripRuleKindPill(kind: rule.kind)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Attach Shared Rules")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingAttachLibrary = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Actions

    private func promote(_ custom: CantripAgentCustomRule) async {
        do {
            let response = try await remote.promoteCustomRule(agentID: agent.id, customRuleID: custom.id)
            customRules = response.agent.agent.customRules
            sharedRuleLinks = response.agent.agent.sharedRuleLinks
        } catch {
            errorText = "Could not promote rule: \(error.localizedDescription)"
        }
    }

    private func save() async {
        isSaving = true
        errorText = nil
        defer { isSaving = false }
        let patch = CantripAgentPatchBody(
            name: name,
            subtitle: subtitle,
            icon: icon,
            accent: accent,
            expertise: expertise,
            sharedRuleLinks: sharedRuleLinks,
            customRules: customRules,
            allowedMCPServers: Array(allowedMCPServers).sorted(),
            ownedSpaceIDs: Array(ownedSpaceIDs),
            ownedTaskIDs: Array(ownedTaskIDs),
            collaborateWithAgents: collaborateWithAgents,
            allowedCollaborators: Array(allowedCollaborators),
            showInCantrip: showInCantrip,
            canAccessCodingProjects: canAccessCodingProjects,
            modelTier: modelTier,
            privacyMode: privacyMode,
            notificationTarget: notificationTarget
        )
        do {
            _ = try await remote.updateAgent(id: agent.id, patch: patch)
            onDismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteAgent() async {
        isSaving = true
        defer { isSaving = false }
        do {
            try await remote.deleteAgent(id: agent.id)
            onDeleted?()
            onDismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
