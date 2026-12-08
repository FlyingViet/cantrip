import SwiftUI

/// Shared Rule Library screen matching `shared-rule-library.png`:
/// - One UI showing both soft Guidance (prompt-injected) and hard Guardrail (AgentPolicy gate) rules.
/// - Search bar, category chips, global enable toggle, autoAttachToNewAgents badge, linked agent
///   mini-avatars, and Edit Shared Rule editor with AI Tighten/Polish and per-agent assignment.
struct CantripSharedRuleLibraryView: View {
    @ObservedObject var remote: CantripRemoteModel
    var onDismiss: () -> Void

    @State private var searchQuery = ""
    @State private var selectedCategory = "all"
    @State private var editingRule: CantripSharedRule?
    @State private var creatingNewRule = false
    @State private var errorText: String?

    private let categories = ["all", "safety", "privacy", "style", "travel", "finance", "career", "health", "general"]

    private var filteredRules: [CantripSharedRule] {
        remote.sharedRules.filter { rule in
            let matchesCategory = selectedCategory == "all" || rule.category.lowercased() == selectedCategory
            let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchesQuery = q.isEmpty
                || rule.instruction.lowercased().contains(q)
                || rule.title.lowercased().contains(q)
                || rule.category.lowercased().contains(q)
            return matchesCategory && matchesQuery
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchAndCategories
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                }
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if filteredRules.isEmpty {
                            emptyState
                        } else {
                            ForEach(filteredRules) { rule in
                                ruleCard(rule)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
            }
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle("Rule Library")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Agents", action: onDismiss)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        creatingNewRule = true
                    } label: {
                        Label("New", systemImage: "plus")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .accessibilityIdentifier("rules.library.new")
                }
            }
            .sheet(item: $editingRule) { rule in
                CantripEditSharedRuleView(remote: remote, existingRule: rule) {
                    editingRule = nil
                }
            }
            .sheet(isPresented: $creatingNewRule) {
                CantripEditSharedRuleView(remote: remote, existingRule: nil) {
                    creatingNewRule = false
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await remote.refreshAgentsAndRules(silent: true) }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
        .accessibilityIdentifier("rules.library.root")
    }

    private var searchAndCategories: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(CantripHomeTheme.timestampText)
                TextField("Search \(remote.sharedRules.count) shared rules…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("rules.library.search")
                if !searchQuery.isEmpty {
                    Button { searchQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(CantripHomeTheme.timestampText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
            .padding(.horizontal, 16)
            .padding(.top, 10)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    ForEach(categories, id: \.self) { cat in
                        let selected = selectedCategory == cat
                        let label = cat == "all" ? "All (\(remote.sharedRules.count))" : cat.capitalized
                        Button {
                            selectedCategory = cat
                        } label: {
                            Text(label)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? .white : CantripHomeTheme.sectionHeaderText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? CantripHomeTheme.accentBlue.opacity(0.24) : Color.white.opacity(0.04),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? CantripHomeTheme.accentSky.opacity(0.45) : CantripHomeTheme.cardBorder,
                                        lineWidth: 1
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 6)
        }
    }

    private func ruleCard(_ rule: CantripSharedRule) -> some View {
        let linkedAgents = remote.agents.filter { (rule.linkedAgentIDs ?? []).contains($0.id) }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Text(rule.instruction)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(rule.enabled ? .white : CantripHomeTheme.timestampText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Toggle("", isOn: Binding(
                    get: { rule.enabled },
                    set: { enabled in
                        Task {
                            do {
                                _ = try await remote.updateSharedRule(
                                    id: rule.id,
                                    payload: CantripRuleUpsertBody(enabled: enabled)
                                )
                            } catch {
                                errorText = error.localizedDescription
                            }
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            HStack(spacing: 6) {
                Text(rule.categoryDisplayTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(CantripAgentStyle.categoryColor(rule.category))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(CantripAgentStyle.categoryColor(rule.category).opacity(0.15), in: Capsule())

                CantripRuleKindPill(kind: rule.kind)

                if rule.autoAttachToNewAgents {
                    Text("Default for new agents")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(CantripHomeTheme.accentSky.opacity(0.14), in: Capsule())
                }
                if !rule.enabled {
                    Text("Paused globally")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
            }

            HStack(spacing: 6) {
                if !linkedAgents.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(linkedAgents.prefix(4)) { agent in
                            CantripAgentBadgeIcon(icon: agent.icon, accentHex: agent.accent, size: 22, cornerRadius: 6)
                        }
                    }
                    if linkedAgents.count > 4 {
                        Text("+\(linkedAgents.count - 4) more")
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.timestampText)
                    } else if !remote.agents.isEmpty && linkedAgents.count == remote.agents.count {
                        Text("Used by all \(linkedAgents.count) agents")
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.timestampText)
                    } else {
                        Text("\(linkedAgents.count) agent\(linkedAgents.count == 1 ? "" : "s")")
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.timestampText)
                    }
                } else {
                    Text("Not assigned to any agent")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                Spacer()
                Button {
                    editingRule = rule
                } label: {
                    HStack(spacing: 3) {
                        Text("Edit")
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("rules.library.edit.\(rule.id)")
            }
        }
        .padding(14)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(rule.autoAttachToNewAgents ? CantripHomeTheme.accentSky.opacity(0.30) : CantripHomeTheme.cardBorder, lineWidth: 1)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "book.closed")
                .font(.system(size: 28))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            Text("No shared rules match")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Create reusable Guidance or Guardrail rules once and sync them across every Specialist Agent.")
                .font(.caption)
                .foregroundStyle(CantripHomeTheme.timestampText)
                .multilineTextAlignment(.center)
            Button("Create Shared Rule") { creatingNewRule = true }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(CantripHomeTheme.accentBlue, in: Capsule())
                .buttonStyle(.plain)
        }
        .padding(28)
    }
}

// MARK: - Edit / Create Shared Rule Sheet

struct CantripEditSharedRuleView: View {
    @ObservedObject var remote: CantripRemoteModel
    let existingRule: CantripSharedRule?
    var onDismiss: () -> Void

    @State private var instruction: String
    @State private var kind: CantripAgentRuleKind
    @State private var category: String
    @State private var enabled: Bool
    @State private var autoAttach: Bool
    @State private var preset: CantripAgentGuardrailSpec.Preset
    @State private var assignedAgentIDs: Set<String>
    @State private var isPolishing = false
    @State private var polishNote: String?
    @State private var isSaving = false
    @State private var errorText: String?

    private let categories = ["safety", "privacy", "style", "travel", "finance", "career", "health", "general"]

    init(remote: CantripRemoteModel, existingRule: CantripSharedRule?, onDismiss: @escaping () -> Void) {
        self.remote = remote
        self.existingRule = existingRule
        self.onDismiss = onDismiss
        _instruction = State(initialValue: existingRule?.instruction ?? "")
        _kind = State(initialValue: existingRule?.kind ?? .guidance)
        _category = State(initialValue: existingRule?.category ?? "safety")
        _enabled = State(initialValue: existingRule?.enabled ?? true)
        _autoAttach = State(initialValue: existingRule?.autoAttachToNewAgents ?? false)
        _preset = State(initialValue: existingRule?.guardrailSpec?.preset ?? .approvalBeforeSpending)
        _assignedAgentIDs = State(initialValue: Set(existingRule?.linkedAgentIDs ?? []))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    instructionCard
                    kindAndGuardrailCard
                    globalTogglesCard
                    assignedAgentsCard
                    if let existingRule {
                        Button(role: .destructive) {
                            Task { await deleteRule(existingRule.id) }
                        } label: {
                            Label(
                                "Delete Shared Rule (Unlinks \(assignedAgentIDs.count) Agent\(assignedAgentIDs.count == 1 ? "" : "s"))",
                                systemImage: "trash"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.96, green: 0.45, blue: 0.48))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.red.opacity(0.30), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .disabled(isSaving)
                    }
                }
                .padding(16)
            }
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
            .navigationTitle(existingRule == nil ? "New Shared Rule" : "Edit Shared Rule")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onDismiss)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await saveRule() } }
                        .disabled(isSaving || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 540)
        #endif
    }

    private var instructionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RULE INSTRUCTION")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $instruction)
                    .font(.system(size: 14))
                    .foregroundStyle(.white)
                    .frame(minHeight: 88)
                    .scrollContentBackground(.hidden)
                    .accessibilityIdentifier("rules.edit.instruction")

                HStack {
                    Menu {
                        ForEach(categories, id: \.self) { cat in
                            Button(cat.capitalized) { category = cat }
                        }
                    } label: {
                        Text(category.capitalized + " ▾")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(CantripAgentStyle.categoryColor(category))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(CantripAgentStyle.categoryColor(category).opacity(0.15), in: Capsule())
                    }
                    .menuStyle(.borderlessButton)

                    Spacer()

                    Button {
                        Task { await tightenWithAI() }
                    } label: {
                        HStack(spacing: 5) {
                            if isPolishing {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            Text("Tighten with AI")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(CantripHomeTheme.accentBlue.opacity(0.18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.accentSky.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(isPolishing || instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("rules.edit.polish")
                }

                if let polishNote {
                    Text(polishNote)
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.connectedGreen)
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                }
            }
            .padding(12)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    private var kindAndGuardrailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ENFORCEMENT KIND")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            VStack(alignment: .leading, spacing: 10) {
                Picker("Rule Kind", selection: $kind) {
                    Text("Guidance (Soft Prompt)").tag(CantripAgentRuleKind.guidance)
                    Text("Guardrail (Hard Gate)").tag(CantripAgentRuleKind.guardrail)
                }
                .pickerStyle(.segmented)

                Text(kind.subtitle)
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)

                if kind == .guardrail {
                    Picker("Guardrail Gate", selection: $preset) {
                        ForEach(CantripAgentGuardrailSpec.Preset.allCases.filter { $0 != .custom }) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
            .padding(12)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    private var globalTogglesCard: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enabled Globally")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Turning off pauses this rule on all linked agents")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                Spacer()
                Toggle("", isOn: $enabled).labelsHidden().toggleStyle(.switch)
            }
            .padding(12)
            Divider().overlay(CantripHomeTheme.hairline)
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Auto-attach to New Agents")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Included automatically in AI drafts")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                }
                Spacer()
                Toggle("", isOn: $autoAttach).labelsHidden().toggleStyle(.switch)
            }
            .padding(12)
        }
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    private var assignedAgentsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("APPLIED TO AGENTS (\(assignedAgentIDs.count) OF \(remote.agents.count))")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            VStack(spacing: 0) {
                if remote.agents.isEmpty {
                    Text("No specialist agents created yet.")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(remote.agents.enumerated()), id: \.element.id) { index, agent in
                        let assigned = assignedAgentIDs.contains(agent.id)
                        let locallyPaused = existingRule?.pausedAgentIDs?.contains(agent.id) == true
                        HStack(spacing: 10) {
                            CantripAgentBadgeIcon(icon: agent.icon, accentHex: agent.accent, size: 28, cornerRadius: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(agent.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text(assigned ? (locallyPaused ? "Paused locally" : "Active · inherited") : "Not assigned")
                                    .font(.caption)
                                    .foregroundStyle(assigned && !locallyPaused ? CantripHomeTheme.connectedGreen : CantripHomeTheme.timestampText)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { assigned },
                                set: { on in
                                    if on { assignedAgentIDs.insert(agent.id) } else { assignedAgentIDs.remove(agent.id) }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        if index < remote.agents.count - 1 {
                            Divider().overlay(CantripHomeTheme.hairline)
                        }
                    }
                }
            }
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
        }
    }

    private func tightenWithAI() async {
        isPolishing = true
        errorText = nil
        polishNote = nil
        defer { isPolishing = false }
        do {
            let result = try await remote.polishSharedRule(
                instruction: instruction,
                kind: kind,
                category: category
            )
            instruction = result.instruction
            kind = result.kind
            category = result.category
            if let spec = result.guardrailSpec { preset = spec.preset }
            polishNote = result.summary
        } catch {
            errorText = "Could not polish rule: \(error.localizedDescription)"
        }
    }

    private func saveRule() async {
        isSaving = true
        errorText = nil
        defer { isSaving = false }
        let spec: CantripAgentGuardrailSpec? = kind == .guardrail ? CantripAgentGuardrailSpec(preset: preset) : nil
        let payload = CantripRuleUpsertBody(
            instruction: instruction,
            kind: kind,
            category: category,
            enabled: enabled,
            autoAttachToNewAgents: autoAttach,
            guardrailSpec: spec,
            clearGuardrailSpec: kind == .guidance ? true : nil,
            assignedAgentIDs: Array(assignedAgentIDs)
        )
        do {
            if let existingRule {
                _ = try await remote.updateSharedRule(id: existingRule.id, payload: payload)
            } else {
                _ = try await remote.createSharedRule(payload)
            }
            onDismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func deleteRule(_ id: String) async {
        isSaving = true
        defer { isSaving = false }
        do {
            _ = try await remote.deleteSharedRule(id: id)
            onDismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
