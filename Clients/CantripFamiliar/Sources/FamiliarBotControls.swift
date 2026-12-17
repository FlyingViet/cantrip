import SwiftUI

extension CantripRemoteModel {
    func familiarBotPanel(_ id: String, change: FamiliarBotChange? = nil) async throws -> FamiliarBotPanel {
        let path = "/api/v1/agents/\(try CantripRemoteAPI.pathComponent(id))/bot"
        let body = try change.map { try JSONEncoder().encode($0) }
        let panel: FamiliarBotPanel = try await performAuthenticated(allowFallback: false) {
            try await $0.request(path: path, method: body == nil ? "GET" : "POST", body: body)
        }
        guard panel.id == UUID(uuidString: id) else {
            throw CantripRemoteError.rejected("Unexpected bot response. Reload before continuing.")
        }
        return panel
    }

    func createFamiliarBot(_ draft: CantripAgentDraft) async throws -> CantripSpecialistAgent {
        let body = try JSONEncoder().encode(draft)
        let result: CantripAgentDetailResponse
        do {
            result = try await performAuthenticated(allowFallback: false) {
                try await $0.request(path: "/api/v1/agents/bots", method: "POST", body: body)
            }
        } catch CantripRemoteError.http(404, _) {
            throw CantripRemoteError.rejected("Update Cantrip on your Mac to create a private bot.")
        }
        guard result.agent.isFamiliarBot == true else { throw CantripRemoteError.invalidResponse }
        agents.removeAll { $0.id == result.agent.id }
        agents.append(result.agent)
        if let session = result.session { agentSessions[result.agent.id] = session }
        return result.agent
    }
}

private enum BotEditor: Identifiable {
    case memory, routine, handoff(UUID, String), skill(FamiliarBotPanel.Resource?), page(FamiliarBotPanel.Resource)
    var id: String {
        switch self {
        case .memory: return "Memory"
        case .routine: return "New routine"
        case .handoff(_, let name): return "Hand off to \(name)"
        case .skill(let skill): return skill?.name ?? "New skill"
        case .page(let page): return "Share \(page.name)"
        }
    }
}

private struct FamiliarBotEditor: View {
    let item: BotEditor
    let panel: FamiliarBotPanel
    let peers: [CantripSpecialistAgent]
    let save: (FamiliarBotChange) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text = ""
    @State private var readers: Set<UUID> = []
    @State private var cadence = "Daily"
    @State private var time = Date()
    @State private var threshold = 20
    @State private var saving = false
    @State private var error: String?
    @State private var confirmDelete = false

    private var primary: FamiliarBotChange? {
        switch item {
        case .memory: return .init(action: .memory, revision: panel.revision, text: text)
        case .routine:
            if cadence == "Low disk space" { return .init(action: .watch, name: name, diskThresholdGB: threshold) }
            let components = Calendar.current.dateComponents([.hour, .minute], from: time)
            return .init(action: .schedule, name: name, text: text, hour: components.hour, minute: components.minute,
                         timeZone: TimeZone.current.identifier, weekdaysOnly: cadence == "Weekdays")
        case .handoff(let id, _): return .init(action: .handoff, id: id, text: text)
        case .skill(let skill):
            guard skill?.owned != false else { return nil }
            return .init(action: .skill, revision: panel.revision, id: skill?.id, name: name, text: text, readers: readers)
        case .page(let page): return .init(action: .sharePage, revision: panel.revision, id: page.id, readers: readers)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                fields
                if let error { Text(error).foregroundStyle(.red) }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .navigationTitle(item.id)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if let primary {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(primary.action == .handoff ? "Send brief" : "Save") { submit(primary) }
                            .disabled(saving)
                            .accessibilityIdentifier("bot.editor.save")
                    }
                }
            }
            .onAppear {
                switch item {
                case .memory: text = panel.memory
                case .skill(let skill):
                    name = skill?.name ?? ""
                    text = skill?.instructions ?? ""
                    readers = skill?.readers ?? []
                case .page(let page): readers = page.readers
                default: break
                }
            }
        }
    }

    @ViewBuilder private var fields: some View {
        switch item {
        case .memory:
            Section {
                TextField("What should this bot remember?", text: $text, axis: .vertical)
                    .lineLimit(6...18).accessibilityIdentifier("bot.memory.text")
            } footer: {
                Text("Only this bot and its routines receive these notes. Clear and save to forget them on future turns. Keep credentials in Keychain.")
            }
        case .routine:
            TextField("Routine name", text: $name)
            Picker("When", selection: $cadence) {
                ForEach(["Daily", "Weekdays", "Low disk space"], id: \.self) { Text($0) }
            }
            if cadence == "Low disk space" {
                Stepper("Below \(threshold) GB free on Mac", value: $threshold, in: 1...500)
            } else {
                DatePicker("Run at", selection: $time, displayedComponents: .hourAndMinute)
                TextField("What should the bot do?", text: $text, axis: .vertical).lineLimit(3...10)
            }
            Text("Runs on your paired Mac while Cantrip is running. Results appear in this conversation.")
                .font(.footnote).foregroundStyle(.secondary)
        case .handoff:
            TextField("Write a brief", text: $text, axis: .vertical).lineLimit(4...12)
            Text("Only the text above is sent to the other bot.").font(.footnote).foregroundStyle(.secondary)
        case .skill(let skill):
            if skill?.owned != false {
                TextField("Skill name", text: $name)
                TextField("Reusable instructions", text: $text, axis: .vertical).lineLimit(4...12)
                sharing
            } else {
                Text(text)
            }
            if let skill {
                Button("Run saved skill") { submit(.init(action: .runSkill, id: skill.id)) }
                if skill.owned {
                    Button("Delete skill", role: .destructive) { confirmDelete = true }
                        .confirmationDialog("Delete this skill for all bots?", isPresented: $confirmDelete, titleVisibility: .visible) {
                            Button("Delete", role: .destructive) {
                                submit(.init(action: .removeSkill, revision: panel.revision, id: skill.id))
                            }
                        }
                }
            }
        case .page:
            Text("Selected bots can read this Page's saved state, not its owner's conversation or other Pages.")
            sharing
        }
    }

    private var sharing: some View {
        Section("Share with") {
            if peers.isEmpty { Text("No other bots yet.").foregroundStyle(.secondary) }
            ForEach(peers) { peer in
                if let id = UUID(uuidString: peer.id) {
                    Toggle(peer.name, isOn: Binding(get: { readers.contains(id) }, set: { value in
                        if value { readers.insert(id) } else { readers.remove(id) }
                    }))
                }
            }
        }
    }

    private func submit(_ change: FamiliarBotChange) {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do { try await save(change); dismiss() }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct FamiliarBotIdentityView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let agent: CantripSpecialistAgent?
    @Environment(\.dismiss) private var dismiss
    @State private var draft = CantripAgentDraft.empty
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name).accessibilityIdentifier("bot.name")
                TextField("Focus", text: $draft.subtitle).accessibilityIdentifier("bot.focus")
                Picker("Companion", selection: $draft.mascotID) {
                    ForEach(FamiliarMascotSpec.allPresets) { preset in
                        Label {
                            Text(preset.name)
                        } icon: {
                            FamiliarMascotAvatar(mascotID: preset.id, size: 24)
                        }
                        .tag(Optional(preset.id))
                    }
                }
            }
            Section {
                TextField("How should this bot work?", text: $draft.expertise, axis: .vertical)
                    .lineLimit(4...12)
                    .accessibilityIdentifier("bot.instructions")
            } header: {
                Text("Instructions")
            } footer: {
                Text("Do not include passwords or payment details. New bots start without app access.")
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle(agent == nil ? "New bot" : "Edit bot")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(saving)
        .onAppear {
            draft.name = agent?.name ?? ""
            draft.subtitle = agent?.subtitle ?? ""
            draft.expertise = agent?.expertise ?? ""
            draft.mascotID = agent?.mascotID ?? "fox"
        }
        .toolbar {
            if agent == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(agent == nil ? "Create" : "Save") { Task { await save() } }
                    .disabled(saving || draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || draft.name.count > 60 || draft.subtitle.count > 120 || draft.expertise.count > 2_000)
                    .accessibilityIdentifier("bot.save")
            }
        }
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            if let agent {
                try await remote.updateAgent(id: agent.id, patch: .init(name: draft.name, subtitle: draft.subtitle,
                                                                       expertise: draft.expertise, mascotID: draft.mascotID))
            } else {
                draft.icon = "bubble.left"
                let created = try await remote.createFamiliarBot(draft)
                store.selectAgent(created.id)
            }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct FamiliarBotControls: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let agent: CantripSpecialistAgent
    @Environment(\.dismiss) private var dismiss
    @State private var panel: FamiliarBotPanel?
    @State private var busy = false
    @State private var error: String?
    @State private var editor: BotEditor?
    @State private var pendingRemoval: FamiliarBotChange?
    @State private var deletingBot = false

    private var current: CantripSpecialistAgent { remote.agents.first { $0.id == agent.id } ?? agent }
    private var peers: [CantripSpecialistAgent] {
        remote.agents.filter { $0.isFamiliarBot == true && $0.id != agent.id }
    }

    var body: some View {
        NavigationStack {
            List {
                NavigationLink {
                    FamiliarBotIdentityView(store: store, remote: remote, agent: current)
                } label: {
                    HStack {
                        FamiliarCompanionAvatar(agent: current, size: 38)
                        VStack(alignment: .leading) {
                            Text(current.name).font(.headline)
                            if !current.subtitle.isEmpty { Text(current.subtitle).font(.subheadline).foregroundStyle(.secondary) }
                        }
                    }
                }
                if let panel {
                    Button { editor = .memory } label: {
                        HStack {
                            Text("Memory")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("bot.memory")
                    routines(panel)
                    connections
                    collaboration(panel)
                    resources(panel)
                    Section {
                        Button("Delete bot", role: .destructive) { deletingBot = true }
                    }
                } else if busy {
                    ProgressView()
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                    Button("Reload") { Task { await perform() } }
                }
            }
            .disabled(busy)
            .navigationTitle("Bot settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .task {
                await perform()
                await remote.refreshFamiliarConnect()
            }
            .sheet(item: $editor) { item in
                if let panel {
                    FamiliarBotEditor(item: item, panel: panel, peers: peers) { change in
                        try await update(change)
                    }
                }
            }
            .confirmationDialog("Remove this item?", isPresented: Binding(
                get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
            ), presenting: pendingRemoval) { change in
                Button("Remove", role: .destructive) { Task { await perform(change) } }
            }
            .confirmationDialog("Delete \(current.name) and its memory?", isPresented: $deletingBot, titleVisibility: .visible) {
                Button("Delete bot", role: .destructive) { Task { await deleteBot() } }
            }
        }
    }

    private func routines(_ panel: FamiliarBotPanel) -> some View {
        DisclosureGroup("Routines") {
            if !panel.schedulerEnabled { Text("Enable Home on your Mac for scheduled runs.").foregroundStyle(.secondary) }
            ForEach(panel.routines) { routine in
                Toggle(isOn: Binding(get: { routine.enabled }, set: { enabled in
                    Task { await perform(.init(action: routine.event ? .toggleWatch : .toggleSchedule, id: routine.id, enabled: enabled)) }
                })) {
                    VStack(alignment: .leading) {
                        Text(routine.name)
                        Text(routine.detail).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button("Remove", role: .destructive) {
                        pendingRemoval = .init(action: routine.event ? .removeWatch : .removeSchedule, id: routine.id)
                    }
                }
            }
            Button("Add routine") { editor = .routine }
        }
    }

    private var connections: some View {
        DisclosureGroup("Connections & Vault") {
            Text("Accounts are authorized on the Mac. Sign-in details stay in Keychain. The bot cannot open your password vault.")
                .font(.footnote).foregroundStyle(.secondary)
            NavigationLink("Authorize an app") {
                ConnectorsView(remote: remote, tabID: nil)
                    .onDisappear { Task { await remote.refreshFamiliarConnect() } }
            }
            ForEach((remote.familiarConnect?.servers ?? []).filter { $0.supportsBots == true }) { server in
                if server.authorizedBots?.contains(agent.id) != true {
                    LabeledContent(server.displayName, value: "Not authorized")
                } else {
                    Picker(server.displayName, selection: Binding(get: {
                        FamiliarConnectMode(rawValue: server.agentPermissions[agent.id] ?? "off") ?? .off
                    }, set: { mode in
                        Task { await setPermission(server.name, mode: mode) }
                    })) {
                        ForEach(FamiliarConnectMode.allCases) { mode in
                            Text(mode.title).tag(mode).disabled(mode == .askBeforeActing && server.accountReadOnly == true)
                        }
                    }
                }
            }
        }
    }

    private func collaboration(_ panel: FamiliarBotPanel) -> some View {
        DisclosureGroup("Collaboration") {
            Text("Link bots to hand off a written brief. Private chats and memory stay separate.")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(peers) { peer in
                if let id = UUID(uuidString: peer.id) {
                    Toggle(peer.name, isOn: Binding(get: { panel.collaborators.contains(id) }, set: { value in
                        Task { await perform(.init(action: .link, id: id, enabled: value)) }
                    }))
                    if panel.collaborators.contains(id) {
                        Button("Hand off to \(peer.name)") { editor = .handoff(id, peer.name) }
                    }
                }
            }
            Button("Open Team rooms") { dismiss(); store.selectedTab = .team }
        }
    }

    @ViewBuilder
    private func resources(_ panel: FamiliarBotPanel) -> some View {
        DisclosureGroup("Pages") {
            ForEach(panel.pages) { page in
                Button(page.name) { dismiss(); store.openSpace(id: page.id.uuidString) }
                if page.owned {
                    Button("Share \(page.name)") { editor = .page(page) }
                }
            }
            Button("Create a Page") { dismiss(); store.showingNewSpaceSheet = true }
        }
        DisclosureGroup("Skills") {
            ForEach(panel.skills) { skill in
                Button(skill.name) { editor = .skill(skill) }
            }
            Button("New skill") { editor = .skill(nil) }
        }
        if !panel.files.isEmpty {
            DisclosureGroup("Files") {
                ForEach(panel.files) { file in
                    NavigationLink(file.title) {
                        ScrollView {
                            Text(verbatim: file.text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding()
                        }
                        .navigationTitle(file.title)
                        .toolbar { ShareLink(item: file.text) }
                    }
                }
            }
        }
    }

    private func update(_ change: FamiliarBotChange?) async throws {
        guard !busy else { throw CantripRemoteError.rejected("A change is still in progress.") }
        busy = true
        defer { busy = false }
        error = nil
        panel = try await remote.familiarBotPanel(agent.id, change: change)
        if change?.action == .runSkill || change?.action == .handoff {
            let target = change?.action == .handoff ? change?.id?.uuidString : agent.id
            dismiss()
            store.selectAgent(target)
            await remote.refreshNow()
        }
    }

    private func perform(_ change: FamiliarBotChange? = nil) async {
        do { try await update(change) }
        catch { self.error = error.localizedDescription }
    }

    private func setPermission(_ server: String, mode: FamiliarConnectMode) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            remote.familiarConnect = try await remote.performAuthenticated(allowFallback: false) {
                try await $0.setFamiliarConnectPermission(agentID: agent.id, server: server, mode: mode)
            }
            await remote.refreshAgentsAndRules(silent: true)
        } catch { self.error = error.localizedDescription }
    }

    private func deleteBot() async {
        do {
            try await remote.deleteAgent(id: agent.id)
            if store.activeAgentID == agent.id { store.selectAgent(nil) }
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
