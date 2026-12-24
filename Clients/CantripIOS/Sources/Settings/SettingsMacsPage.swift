import SwiftUI

/// Settings › Macs: the Macs this device is paired with, like a linked-devices list. Each row
/// shows whether it's the active Mac and when this device last reached it; its page switches to
/// it, re-enters its pairing token or removes it. Hermes gateways show below while a Hermes
/// backend is in the picker.
struct SettingsMacsPage<ManifestContent: View>: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    var canChangeGateway = true
    var navigationTitleText = "Macs"
    /// Above the paired Macs: a cluster's join requests.
    var leading: AnyView? = nil
    let hasCustomManifest: Bool
    let manifestContent: ManifestContent
    @ObservedObject private var servers: ServerProfiles
    @State private var pairing = false

    init(
        env: HermesEnv,
        remote: CantripRemoteModel,
        canChangeGateway: Bool = true,
        navigationTitleText: String = "Macs",
        leading: AnyView? = nil,
        @ViewBuilder manifestContent: () -> ManifestContent
    ) {
        self.env = env
        self.remote = remote
        self.canChangeGateway = canChangeGateway
        self.navigationTitleText = navigationTitleText
        self.leading = leading
        self.hasCustomManifest = true
        self.manifestContent = manifestContent()
        _servers = ObservedObject(wrappedValue: remote.servers)
    }

    init(
        env: HermesEnv,
        remote: CantripRemoteModel,
        canChangeGateway: Bool = true,
        navigationTitleText: String = "Macs"
    ) where ManifestContent == EmptyView {
        self.env = env
        self.remote = remote
        self.canChangeGateway = canChangeGateway
        self.navigationTitleText = navigationTitleText
        self.hasCustomManifest = false
        self.manifestContent = EmptyView()
        _servers = ObservedObject(wrappedValue: remote.servers)
    }

    /// Why these Macs can't be reached. While connected the model's error is about something else (Home turned off,
    /// say) and comes and goes with every poll, which moved the rows below under a finger.
    static func issue(load: String?, connected: Bool, error: String?) -> String? {
        load ?? (connected ? nil : error)
    }

    var body: some View {
        Form {
            if let leading { leading }
            Section {
                if servers.servers.isEmpty {
                    Text("No Mac paired yet.").foregroundStyle(.secondary)
                }
                ForEach(servers.servers) { mac in
                    NavigationLink {
                        SettingsMacDetail(remote: remote, macID: mac.id, canChange: canChangeGateway)
                            .settingsBack(to: navigationTitleText)
                    } label: {
                        SettingsMacRow(
                            mac: mac,
                            isActive: servers.selectedID == mac.id,
                            isLocal: remote.localServerID == mac.id,
                            status: status(of: mac)
                        )
                    }
                    .accessibilityIdentifier("settings.mac.\(mac.name)")
                }
                Button {
                    pairing = true
                } label: {
                    Label("Pair a Mac", systemImage: "plus.circle")
                }
                .disabled(!canChangeGateway || servers.loadIssue != nil)
                .accessibilityIdentifier("settings.pairMac")
            } header: {
                SettingsScopedSectionHeader(title: "Paired Macs", scope: .thisDevice, macName: remote.macName)
            } footer: {
                Text("This device works with one Mac at a time. Tap a Mac to switch to it, re-enter its pairing token, or remove it. Pairing tokens stay in this device's Keychain.")
            }
            if let issue = Self.issue(load: servers.loadIssue, connected: remote.isConnected, error: remote.errorMessage) {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            if hasCustomManifest {
                manifestContent
            } else {
                SettingsManifestSections(page: "macs")
            }
            if env.hermesLanesShown {
                ServerSettingsSections(
                    servers: env.servers,
                    canChangeSelection: canChangeGateway,
                    add: { try env.addServer($0) },
                    select: {
                        try env.selectServer($0)
                        _ = await env.refreshGateway()
                    },
                    remove: env.removeServer,
                    reenter: {
                        try env.reenterCredential($1, for: $0)
                        _ = await env.refreshGateway()
                    }
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle(navigationTitleText)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            servers.refreshCredentialStatus()
            await remote.refreshServerReachability(force: true)
        }
        .sheet(isPresented: $pairing) {
            SettingsPairMacSheet(remote: remote)
        }
    }

    private func status(of mac: SavedServer) -> SettingsMacRow.Status {
        if servers.missingCredentialIDs.contains(mac.id) { return .missingToken }
        if servers.selectedID == mac.id { return remote.isConnected ? .connected(remote.routeLabel) : .connecting(remote.connectionLabel) }
        if case .online(let route) = remote.serverReachability[mac.id] { return .online(route) }
        return mac.lastConnectedAt.map(SettingsMacRow.Status.lastSeen) ?? .neverConnected
    }
}

/// A Mac's row: its name, an Active badge for the one in use, and how it's doing.
struct SettingsMacRow: View {
    enum Status: Equatable {
        case connected(String)
        case online(String?)
        case connecting(String)
        case lastSeen(Date)
        case neverConnected
        case missingToken

        var text: String {
            switch self {
            case .connected(let route): return "Connected · \(route)"
            case .online(let route):
                if let route, !route.isEmpty { return "Online · \(route)" }
                return "Online"
            case .connecting(let label): return label
            case .lastSeen(let date): return "Last seen \(date.formatted(.relative(presentation: .named)))"
            case .neverConnected: return "Not connected yet"
            case .missingToken: return "Pairing token missing on this device"
            }
        }

        var color: Color {
            switch self {
            case .connected, .online: return .green
            case .missingToken: return .orange
            default: return .secondary
            }
        }

        var dotColor: Color {
            switch self {
            case .connected, .online: return CantripHomeTheme.connectedGreen
            case .connecting(let label) where label.lowercased().contains("reconnect"):
                return CantripHomeTheme.workingAmber
            case .missingToken: return .orange
            default: return CantripHomeTheme.idleDot
            }
        }
    }

    let mac: SavedServer
    let isActive: Bool
    /// The Cantrip running on this device (Cantrip.app's Home window).
    var isLocal = false
    let status: Status

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(mac.name)
                    if isActive {
                        Text("Active")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.2), in: Capsule())
                            .foregroundStyle(.tint)
                    }
                }
                HStack(spacing: 5) {
                    Circle()
                        .fill(status.dotColor)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(isLocal ? "Cantrip on this Mac · \(status.text)" : status.text)
                        .font(.caption)
                        .foregroundStyle(status.color)
                }
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}

/// One Mac: switch to it, re-enter its pairing token, its addresses under Advanced, and Remove.
struct SettingsMacDetail: View {
    @ObservedObject var remote: CantripRemoteModel
    let macID: UUID
    var canChange = true
    @ObservedObject private var servers: ServerProfiles
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var error: String?
    @State private var reentering = false
    @State private var token = ""
    @State private var editingFallback = false
    @State private var confirmingRemove = false

    init(remote: CantripRemoteModel, macID: UUID, canChange: Bool = true) {
        self.remote = remote
        self.macID = macID
        self.canChange = canChange
        _servers = ObservedObject(wrappedValue: remote.servers)
    }

    private var mac: SavedServer? { servers.servers.first { $0.id == macID } }
    private var isActive: Bool { servers.selectedID == macID }
    private var missingToken: Bool { servers.missingCredentialIDs.contains(macID) }
    private var isLocal: Bool { remote.localServerID == macID }

    var body: some View {
        Form {
            if let mac {
                Section {
                    LabeledContent("Name", value: mac.name)
                    LabeledContent("Status", value: statusText(mac))
                    if !isActive {
                        Button("Use This Mac", systemImage: "checkmark.circle") { use(mac) }
                            .disabled(!canChange || working || missingToken)
                            .accessibilityIdentifier("settings.mac.use")
                    }
                } footer: {
                    Text(isLocal
                         ? "The Cantrip running on this Mac. Its address and token come from Cantrip itself."
                         : isActive
                         ? "This device uses this Mac now."
                         : "Switching moves this device's tabs, Home and settings to this Mac.")
                }
                if !isLocal {
                    Section {
                        Button("Re-enter Pairing Token", systemImage: "key") {
                            token = ""
                            reentering = true
                        }
                        .disabled(!canChange || working)
                        .accessibilityIdentifier("settings.mac.reenter")
                    } footer: {
                        Text(missingToken
                             ? "This Mac's pairing token isn't on this device, for example after moving to a new one. Enter it to connect again."
                             : "Use this when the Mac's pairing token changed. It replaces the saved one and reconnects.")
                    }
                    Section {
                        LabeledContent("Address", value: mac.url.isEmpty ? "Local network discovery" : mac.url)
                        LabeledContent("Fallback HTTPS", value: mac.fallbackURL ?? "None")
                        LabeledContent("Access Service Token",
                                       value: servers.hasStoredAccessToken(for: mac) ? "Saved in Keychain" : "None")
                        LabeledContent("Direct address", value: mac.directAddress ?? "None")
                        LabeledContent("Tailscale only", value: mac.tailscaleOnly ? "On" : "Off")
                        Button("Edit Fallback Remote & Access…", systemImage: "network.badge.shield.half.filled") {
                            editingFallback = true
                        }
                        .disabled(!canChange || working)
                        .accessibilityIdentifier("settings.mac.editFallback")
                    } header: {
                        Text("Routing & Fallback")
                    } footer: {
                        Text("Cantrip automatically routes Home LAN → Primary Remote → Fallback HTTPS and fails back when a higher-priority route recovers. Access Service Token headers stay in Keychain and are sent only to the exact configured HTTPS host.")
                    }
                    Section {
                        Button("Remove Mac…", systemImage: "trash", role: .destructive) { confirmingRemove = true }
                            .disabled(!canChange || working)
                            .accessibilityIdentifier("settings.mac.remove")
                    } footer: {
                        Text("Removes this pairing and its token from this device. Nothing on the Mac is deleted.")
                    }
                }
                if working { ProgressView() }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(mac?.name ?? "Mac")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !isActive {
                await remote.refreshServerReachability(serverIDs: [macID], force: true)
            }
        }
        .alert("Re-enter Pairing Token", isPresented: $reentering) {
            SecureField("Pairing token", text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save and Connect") { saveToken() }
            Button("Cancel", role: .cancel) { token = "" }
        } message: {
            Text("Find it in Cantrip's Settings › Remote control on the Mac. It stays in this device's Keychain.")
        }
        .sheet(isPresented: $editingFallback) {
            if let mac {
                SettingsFallbackRemoteSheet(remote: remote, mac: mac)
            }
        }
        .confirmationDialog("Remove \(mac?.name ?? "this Mac")?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This device forgets the pairing and its token. If it's the Mac in use, this device disconnects.")
        }
    }

    private func statusText(_ mac: SavedServer) -> String {
        if missingToken { return "Pairing token missing" }
        if isActive { return remote.isConnected ? "Connected · \(remote.routeLabel)" : remote.connectionLabel }
        if case .online(let route) = remote.serverReachability[mac.id] {
            return route.isEmpty ? "Online" : "Online · \(route)"
        }
        return mac.lastConnectedAt.map { "Last seen \($0.formatted(.relative(presentation: .named)))" } ?? "Not connected yet"
    }

    private func use(_ mac: SavedServer) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await remote.selectServer(mac) } catch { self.error = error.localizedDescription }
        }
    }

    private func saveToken() {
        guard let mac else { return }
        let entered = token
        token = ""
        working = true
        error = nil
        Task {
            defer { working = false }
            do { try await remote.reenterCredential(entered, for: mac) } catch { self.error = error.localizedDescription }
        }
    }

    private func remove() {
        guard let mac else { return }
        do {
            try remote.removeServer(mac)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Pair a Mac, step by step: where to find the token on the Mac, the token, then the optional
/// addresses under Advanced. The first Mac paired becomes the active one.
struct SettingsPairMacSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = ServerFormModel()
    @State private var showsAdvanced = false
    @State private var paired: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("On your Mac, open Cantrip, then Settings › Remote control. Turn it on and copy the pairing token. A pairing link from `cantrip pair` opened on this device fills this in for you.")
                        .font(.callout)
                } header: {
                    Text("1. On your Mac")
                }
                Section {
                    TextField("Name, for example Studio (optional)", text: $form.draft.name)
                    SecureField("Pairing token", text: $form.draft.credential)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("pair.token")
                    TextField("Tailscale address (optional)", text: $form.draft.url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } header: {
                    Text("2. Enter the token")
                } footer: {
                    Text("With a Tailscale address this device reaches the Mac from anywhere; without one, only on the same network. Tokens stay in this device's Keychain.")
                }
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                        TextField("Fallback HTTPS URL, e.g. https://cantrip.example.com", text: $form.draft.fallbackURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .accessibilityIdentifier("pair.fallbackURL")
                        TextField("Access Client ID (optional)", text: $form.draft.accessClientID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("pair.accessClientID")
                        SecureField("Access Client Secret (optional)", text: $form.draft.accessClientSecret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("pair.accessClientSecret")
                        TextField("Direct address, e.g. \(CantripDirectAddress.example)", text: $form.draft.directAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.numbersAndPunctuation)
                            .accessibilityHint("The Mac's IP address and direct port from its Remote control settings")
                        Toggle("Tailscale only (skip the local network)", isOn: $form.draft.tailscaleOnly)
                    }
                } footer: {
                    Text("Fallback HTTPS (such as a Cloudflare Tunnel with an Access Service Token) takes over automatically when LAN and Tailscale are blocked. Access credentials stay in Keychain and are sent only to that HTTPS host.")
                }
                Section {
                    Button("Pair", systemImage: "checkmark.circle", action: pair)
                        .disabled(form.saving || form.draft.credential.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("pair.save")
                    if form.saving { ProgressView("Pairing…") }
                    if let paired {
                        Label(paired, systemImage: "checkmark.circle").foregroundStyle(.green)
                    }
                    if let error = form.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                } header: {
                    Text("3. Pair")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Pair a Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(paired == nil ? "Cancel" : "Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    private func pair() {
        let before = Set(remote.servers.servers.map(\.id))
        Task {
            await form.save { try remote.addServer($0) }
            guard let added = remote.servers.servers.first(where: { !before.contains($0.id) }) else { return }
            // The first Mac becomes the active one; another waits until you switch to it.
            if remote.servers.selectedID == nil {
                do {
                    try await remote.selectServer(added)
                    paired = "Paired with \(added.name)."
                } catch {
                    paired = "Saved \(added.name), but it didn't connect: \(error.localizedDescription)"
                }
            } else {
                paired = "Saved \(added.name). Open it in Macs to switch to it."
            }
        }
    }
}

/// Edits a saved Mac's optional HTTPS Fallback Remote URL and Keychain Cloudflare Access Service
/// Token in place without unpairing or clearing history, Saved copy, or Outbox.
struct SettingsFallbackRemoteSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let mac: SavedServer
    @Environment(\.dismiss) private var dismiss
    @State private var fallbackURL: String
    @State private var accessClientID = ""
    @State private var accessClientSecret = ""
    @State private var clearAccessToken = false
    @State private var saving = false
    @State private var error: String?

    private var hasExistingToken: Bool {
        remote.servers.hasStoredAccessToken(for: mac)
    }

    init(remote: CantripRemoteModel, mac: SavedServer) {
        self.remote = remote
        self.mac = mac
        _fallbackURL = State(initialValue: mac.fallbackURL ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://cantrip.example.com", text: $fallbackURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("fallback.url")
                } header: {
                    Text("Fallback Remote URL (HTTPS)")
                } footer: {
                    Text("Used automatically when Home LAN and Primary Remote are unavailable (for example on restrictive Wi-Fi). Leave blank to disable fallback.")
                }

                Section {
                    if hasExistingToken && !clearAccessToken {
                        LabeledContent("Current token", value: "Saved in Keychain")
                        Button("Remove Saved Access Token", role: .destructive) {
                            clearAccessToken = true
                            accessClientID = ""
                            accessClientSecret = ""
                        }
                        .accessibilityIdentifier("fallback.clearToken")
                    }
                    if !clearAccessToken {
                        TextField(
                            hasExistingToken ? "New Access Client ID (leave blank to keep)" : "Access Client ID (CF-Access-Client-Id)",
                            text: $accessClientID
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("fallback.clientID")
                        SecureField(
                            hasExistingToken ? "New Access Client Secret (leave blank to keep)" : "Access Client Secret (CF-Access-Client-Secret)",
                            text: $accessClientSecret
                        )
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("fallback.clientSecret")
                    } else {
                        Label("Saved Access Service Token will be removed on Save.", systemImage: "key.slash")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Keep Saved Access Token") {
                            clearAccessToken = false
                        }
                    }
                } header: {
                    Text("Cloudflare Access Service Token (Optional)")
                } footer: {
                    Text("Stored only in this device's Keychain (never synced or exported) and attached strictly to requests matching the exact HTTPS fallback host above. Changing or clearing the fallback host removes a previously saved token unless you enter a new one.")
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Fallback Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving)
                        .accessibilityIdentifier("fallback.save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }

    private func save() {
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do {
                try await remote.updateServerFallback(
                    for: mac,
                    fallbackURL: fallbackURL,
                    accessClientID: accessClientID,
                    accessClientSecret: accessClientSecret,
                    clearAccessToken: clearAccessToken
                )
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
