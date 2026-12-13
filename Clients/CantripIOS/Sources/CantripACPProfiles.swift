import SwiftUI

/// One configured ACP (Agent Client Protocol) coding CLI profile returned by `GET /api/v1/acp/profiles`.
/// Wire keys match `ACPAgentProfile.remoteSnapshot(resolvedExecutable:)` on the Mac host.
/// Secret env var values are never echoed back from the Mac — only their key names (`envKeys`).
struct CantripACPProfile: Decodable, Equatable, Identifiable {
    let id: String
    var name: String
    var executable: String
    var arguments: [String]
    var workingDirectory: String?
    var envKeys: [String]
    var presetID: String?
    var enabled: Bool?
    var available: Bool
    var resolvedExecutable: String?
    var commandSummary: String?

    var commandPreview: String {
        if let commandSummary, !commandSummary.isEmpty { return commandSummary }
        return ([executable] + arguments).joined(separator: " ")
    }
}

/// Built-in ACP CLI preset discovered or suggested by the Mac (`GET /api/v1/acp/profiles`).
/// Wire keys match `RemoteACPRoutes.swift`.
struct CantripACPPreset: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    var executable: String?
    let arguments: [String]
    let installHint: String
    let installed: Bool
    let resolvedExecutable: String?

    var commandPreview: String {
        let bin = executable ?? id
        return ([bin] + arguments).joined(separator: " ")
    }
}

struct CantripACPProfilesSnapshot: Decodable, Equatable {
    var defaultProfileID: String
    var profiles: [CantripACPProfile]
    var presets: [CantripACPPreset]
    var message: String?
}

/// Wire request body for `POST /api/v1/acp/profiles` (exact match to `RemoteACPRoutes.swift`).
struct CantripACPProfileMutation: Encodable, Equatable {
    struct UpsertProfile: Encodable, Equatable {
        var id: String? = nil
        var name: String
        var executable: String
        var arguments: [String]
        var workingDirectory: String? = nil
        var environment: [String: String]? = nil
        var removeEnvKeys: [String]? = nil
        var presetID: String? = nil
        var enabled: Bool? = nil
    }

    let action: String
    var id: String? = nil
    var profile: UpsertProfile? = nil
    var setDefault: Bool? = nil
}

extension CantripRemoteAPI {
    func acpProfiles() async throws -> CantripACPProfilesSnapshot {
        try await request(path: "/api/v1/acp/profiles")
    }

    func mutateACPProfiles(_ mutation: CantripACPProfileMutation) async throws -> CantripACPProfilesSnapshot {
        let body = try JSONEncoder().encode(mutation)
        return try await request(path: "/api/v1/acp/profiles", method: "POST", body: body)
    }
}

extension CantripRemoteModel {
    func acpProfiles() async throws -> CantripACPProfilesSnapshot {
        try await performHistoryRead { try await $0.acpProfiles() }
    }

    func mutateACPProfiles(_ mutation: CantripACPProfileMutation) async throws -> CantripACPProfilesSnapshot {
        try await performIndependentWrite { try await $0.mutateACPProfiles(mutation) }
    }
}

@MainActor
final class CantripACPProfilesStore: ObservableObject {
    @Published private(set) var snapshot: CantripACPProfilesSnapshot?
    @Published private(set) var loading = false
    @Published private(set) var busy = false
    @Published private(set) var unsupportedHost = false
    @Published var error: String?
    @Published var notice: String?

    private weak var remote: CantripRemoteModel?

    init(remote: CantripRemoteModel) {
        self.remote = remote
    }

    func load() async {
        guard let remote, remote.isConfigured else { return }
        loading = true
        defer { loading = false }
        do {
            snapshot = try await remote.acpProfiles()
            unsupportedHost = false
            error = nil
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            unsupportedHost = true
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    @discardableResult
    func run(_ mutation: CantripACPProfileMutation) async -> Bool {
        guard let remote, remote.isConfigured else { return false }
        busy = true
        defer { busy = false }
        do {
            let updated = try await remote.mutateACPProfiles(mutation)
            snapshot = updated
            unsupportedHost = false
            error = nil
            notice = updated.message
            return true
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            unsupportedHost = true
            error = nil
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// Settings › Models › ACP Agents: manage generic Agent Client Protocol (JSON-RPC 2.0 stdio)
/// coding CLI profiles on the paired Mac across iOS, iPad, iPhone Duo, and macOS Home Window.
struct CantripACPProfilesView: View {
    @ObservedObject var remote: CantripRemoteModel
    @StateObject private var store: CantripACPProfilesStore
    @State private var editorDraft: ACPProfileEditorDraft?
    @State private var pendingDelete: CantripACPProfile?

    init(remote: CantripRemoteModel) {
        self.remote = remote
        _store = StateObject(wrappedValue: CantripACPProfilesStore(remote: remote))
    }

    var body: some View {
        Form {
            Section { SettingsScopeLabel.allTabs(on: remote.macName) }
            if store.unsupportedHost {
                Section {
                    Label("Update Cantrip on your Mac to manage ACP agents.", systemImage: "arrow.down.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                statusBannerSection
                profilesSection
                presetsSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("ACP Agents")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    editorDraft = ACPProfileEditorDraft()
                } label: {
                    Label("Add ACP Agent", systemImage: "plus")
                }
                .disabled(!remote.isConfigured || store.busy || store.unsupportedHost)
                .accessibilityIdentifier("acp.add")
            }
        }
        .sheet(item: $editorDraft) { draft in
            ACPProfileEditorSheet(initial: draft, busy: store.busy) { mutation in
                let saved = await store.run(mutation)
                if saved { editorDraft = nil }
            }
        }
        .confirmationDialog(
            pendingDelete.map { "Remove “\($0.name)”?" } ?? "Remove ACP Agent?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let target = pendingDelete {
                Button("Remove “\(target.name)”", role: .destructive) {
                    pendingDelete = nil
                    Task { await store.run(CantripACPProfileMutation(action: "delete", id: target.id)) }
                }
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            if let target = pendingDelete {
                let isDefault = store.snapshot?.defaultProfileID == target.id
                Text(isDefault
                     ? "Deletes this saved ACP agent profile from your Mac. Because “\(target.name)” is your default ACP agent, new ACP tabs will return to Automatic."
                     : "Deletes this saved ACP agent profile from your Mac.")
            }
        }
        .task { await store.load() }
        .refreshable { await store.load() }
        .onChange(of: remote.settingsRevision) { _, _ in
            Task { await store.load() }
        }
    }

    @ViewBuilder
    private var statusBannerSection: some View {
        if let error = store.error {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } else if let notice = store.notice, !notice.isEmpty {
            Section {
                Label(notice, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var profilesSection: some View {
        Section {
            if let profiles = store.snapshot?.profiles, !profiles.isEmpty {
                ForEach(profiles) { profile in
                    ACPProfileRowView(
                        profile: profile,
                        isDefault: store.snapshot?.defaultProfileID == profile.id,
                        busy: store.busy,
                        onEdit: { editorDraft = ACPProfileEditorDraft(profile: profile) },
                        onSetDefault: {
                            Task { await store.run(CantripACPProfileMutation(action: "setDefault", id: profile.id)) }
                        },
                        onRequestDelete: { pendingDelete = profile }
                    )
                }
            } else if store.loading {
                ProgressView("Loading ACP profiles…")
            } else {
                Text("No ACP agent profiles configured yet. Auto-detect installed CLIs below or tap + to add a custom stdio ACP agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await store.run(CantripACPProfileMutation(action: "detect")) }
            } label: {
                Label("Auto-Detect Installed Presets", systemImage: "magnifyingglass")
            }
            .disabled(!remote.isConfigured || store.busy)
            .accessibilityIdentifier("acp.detect")
        } header: {
            Text("Configured ACP Agents")
        } footer: {
            Text("Any Agent Client Protocol (JSON-RPC 2.0 over stdio) agent can run inside Cantrip tabs with policy, sandbox, approvals, and mid-chat backend switching.")
        }
    }

    @ViewBuilder
    private var presetsSection: some View {
        if let presets = store.snapshot?.presets, !presets.isEmpty {
            Section {
                ForEach(presets) { preset in
                    ACPPresetRowView(preset: preset, busy: store.busy) {
                        editorDraft = ACPProfileEditorDraft(preset: preset)
                    }
                }
            } header: {
                Text("Known Presets")
            } footer: {
                Text("Tap a preset to review or customize its executable, arguments, and environment before saving.")
            }
        }
    }
}

private struct ACPProfileRowView: View {
    let profile: CantripACPProfile
    let isDefault: Bool
    let busy: Bool
    let onEdit: () -> Void
    let onSetDefault: () -> Void
    let onRequestDelete: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: onEdit) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(profile.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        if isDefault {
                            Text("Default")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                    }

                    Text(profile.commandPreview)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Label(profile.available ? "Ready" : "Not found",
                              systemImage: profile.available ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(profile.available ? .green : .orange)
                        if !profile.envKeys.isEmpty {
                            Text("Env: \(profile.envKeys.joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Edit \(profile.name)")
            .accessibilityIdentifier("acp.profile.\(profile.id).edit")

            Menu {
                Button("Edit…", systemImage: "pencil", action: onEdit)
                if !isDefault {
                    Button("Set as Default", systemImage: "checkmark.circle", action: onSetDefault)
                }
                Divider()
                Button("Remove…", systemImage: "trash", role: .destructive, action: onRequestDelete)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Actions for \(profile.name)")
            .accessibilityIdentifier("acp.profile.\(profile.id).actions")
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("acp.profile.\(profile.id)")
    }
}

private struct ACPPresetRowView: View {
    let preset: CantripACPPreset
    let busy: Bool
    let onAdd: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(preset.name).font(.body.weight(.medium))
                    if preset.installed {
                        Text("Detected")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }
                Text(preset.commandPreview)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Text(preset.installHint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button("Use…", action: onAdd)
                .buttonStyle(.bordered)
                .frame(minHeight: 44)
                .disabled(busy)
                .accessibilityLabel("Use \(preset.name) preset")
                .accessibilityIdentifier("acp.preset.\(preset.id)")
        }
        .padding(.vertical, 2)
    }
}

struct ACPProfileEditorDraft: Identifiable, Equatable {
    let id = UUID()
    var profileID: String?
    var presetID: String?
    var name: String
    var executable: String
    var argsText: String
    var workdir: String
    var existingEnvKeys: [String]
    var removedEnvKeys: Set<String>
    var newEnvLines: String
    var setAsDefault: Bool

    init() {
        self.profileID = nil
        self.presetID = nil
        self.name = ""
        self.executable = ""
        self.argsText = ""
        self.workdir = ""
        self.existingEnvKeys = []
        self.removedEnvKeys = []
        self.newEnvLines = ""
        self.setAsDefault = false
    }

    init(profile: CantripACPProfile) {
        self.profileID = profile.id
        self.presetID = profile.presetID
        self.name = profile.name
        self.executable = profile.executable
        self.argsText = profile.arguments.joined(separator: " ")
        self.workdir = profile.workingDirectory ?? ""
        self.existingEnvKeys = profile.envKeys
        self.removedEnvKeys = []
        self.newEnvLines = ""
        self.setAsDefault = false
    }

    init(preset: CantripACPPreset) {
        self.profileID = preset.id
        self.presetID = preset.id
        self.name = preset.name
        self.executable = preset.resolvedExecutable ?? preset.executable ?? preset.id
        self.argsText = preset.arguments.joined(separator: " ")
        self.workdir = ""
        self.existingEnvKeys = []
        self.removedEnvKeys = []
        self.newEnvLines = ""
        self.setAsDefault = false
    }

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !executable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && envParseError == nil
    }

    var envParseError: String? {
        for rawLine in newEnvLines.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else {
                return "Environment lines must use KEY=VALUE format."
            }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            if key.isEmpty { return "Environment variable key cannot be empty." }
        }
        return nil
    }

    func buildMutation() -> CantripACPProfileMutation {
        let parsedArgs = argsText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        var envDict: [String: String] = [:]
        for rawLine in newEnvLines.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: eq)...])
            if !key.isEmpty { envDict[key] = value }
        }
        let trimmedWorkdir = workdir.trimmingCharacters(in: .whitespacesAndNewlines)
        return CantripACPProfileMutation(
            action: "upsert",
            profile: CantripACPProfileMutation.UpsertProfile(
                id: profileID,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                executable: executable.trimmingCharacters(in: .whitespacesAndNewlines),
                arguments: parsedArgs,
                workingDirectory: trimmedWorkdir.isEmpty ? nil : trimmedWorkdir,
                environment: envDict.isEmpty ? nil : envDict,
                removeEnvKeys: removedEnvKeys.isEmpty ? nil : Array(removedEnvKeys).sorted(),
                presetID: presetID,
                enabled: true
            ),
            setDefault: setAsDefault ? true : nil
        )
    }
}

private struct ACPProfileEditorSheet: View {
    @State private var draft: ACPProfileEditorDraft
    let busy: Bool
    let onSave: (CantripACPProfileMutation) async -> Void
    @Environment(\.dismiss) private var dismiss

    init(initial: ACPProfileEditorDraft, busy: Bool, onSave: @escaping (CantripACPProfileMutation) async -> Void) {
        _draft = State(initialValue: initial)
        self.busy = busy
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Agent") {
                    TextField("Display Name (e.g. OpenCode)", text: $draft.name)
                        .accessibilityIdentifier("acp.editor.name")
                    TextField("Executable (e.g. opencode or /usr/local/bin/agent)", text: $draft.executable)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .accessibilityIdentifier("acp.editor.executable")
                    TextField("Arguments (e.g. acp)", text: $draft.argsText)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .accessibilityIdentifier("acp.editor.args")
                    TextField("Working Directory (optional; project folder)", text: $draft.workdir)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .accessibilityIdentifier("acp.editor.workdir")
                    Toggle("Make default ACP agent", isOn: $draft.setAsDefault)
                        .accessibilityIdentifier("acp.editor.default")
                }

                if !draft.existingEnvKeys.isEmpty {
                    Section {
                        ForEach(draft.existingEnvKeys, id: \.self) { key in
                            Toggle(isOn: Binding(
                                get: { !draft.removedEnvKeys.contains(key) },
                                set: { keep in
                                    if keep { draft.removedEnvKeys.remove(key) }
                                    else { draft.removedEnvKeys.insert(key) }
                                }
                            )) {
                                HStack {
                                    Text(key).font(.caption.monospaced())
                                    Spacer()
                                    Text(draft.removedEnvKeys.contains(key) ? "Will remove" : "Saved")
                                        .font(.caption2)
                                        .foregroundStyle(draft.removedEnvKeys.contains(key) ? .red : .secondary)
                                }
                            }
                        }
                    } header: {
                        Text("Saved Environment Variables")
                    } footer: {
                        Text("Changing the executable or arguments clears saved hidden variables for security.")
                    }
                }

                Section {
                    TextEditor(text: $draft.newEnvLines)
                        .font(.caption.monospaced())
                        .frame(minHeight: 72)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .accessibilityLabel("Add or replace environment variables")
                        .accessibilityHint("Enter one KEY=VALUE pair per line.")
                        .accessibilityIdentifier("acp.editor.env")
                    if let error = draft.envParseError {
                        Text(error).font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    Text("Add or Replace Environment Variables")
                } footer: {
                    Text("One KEY=VALUE per line. Only explicitly configured variables are passed to the ACP subprocess; unrelated host secrets are never forwarded.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(draft.profileID == nil ? "Add ACP Agent" : "Edit ACP Agent")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await onSave(draft.buildMutation()) }
                    }
                    .disabled(busy || !draft.isValid)
                    .accessibilityIdentifier("acp.editor.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }
}
