import SwiftUI

struct ConnectorReview: View {
    @ObservedObject var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss
    @State private var listing: ConnectorListing?
    @State private var editing: CantripMCPServer?
    @State private var permissions: ConnectorPermissions
    @State private var confirm = false
    @State private var disconnect = false
    @State private var changeScope: ScopeChange?
    @AccessibilityFocusState private var statusFocused: Bool

    private struct ScopeChange: Identifiable {
        let id: String
        let title: String
        let enabled: Bool
    }

    init(store: ConnectorsStore, target: ConnectorReviewTarget, role: String? = nil, needsWrites: Bool = false) {
        self.store = store
        _listing = State(initialValue: target.listing)
        var initial = ConnectorPermissions()
        if case .account(let server) = target, let grant = server.connector {
            _editing = State(initialValue: server)
            initial.account = grant.account
            initial.readOnly = grant.readOnly
            initial.agentIDs = Set(grant.agentIDs)
        } else {
            initial.home = role == "home"
            initial.tabs = role == "tabs"
            initial.readOnly = !needsWrites && target.listing?.supportsReadOnly == true
        }
        _permissions = State(initialValue: initial)
    }

    private var current: CantripMCPServer? {
        store.snapshot?.accounts.first { $0.name == editing?.name }
    }

    private var active: Bool { current?.state?.isActive == true }
    private var title: String { listing?.title ?? "Custom Connector" }
    private var changed: Bool {
        guard let grant = editing?.connector else { return true }
        return permissions.readOnly != grant.readOnly || permissions.agentIDs != Set(grant.agentIDs)
    }

    var body: some View {
        NavigationStack {
            Form {
                ConnectorFeedback(store: store)
                if let snapshot = store.snapshot {
                    if let editing, editing.connector != current?.connector {
                        Text("This account changed on the Mac. Close this review and open it again.")
                    } else {
                        overview
                        if let server = current {
                            signIn(server)
                        } else {
                            newAccount
                        }
                        access
                        assignments(snapshot)
                        consent(snapshot)
                        if let server = current {
                            manage(server)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .id(editing?.name)
            .disabled(store.working)
            .navigationTitle(editing == nil ? "Review Connection" : "Manage Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing == nil ? "Cancel" : "Done") { dismiss() }
                        .disabled(store.working)
                }
            }
            .interactiveDismissDisabled(store.working)
            .task(id: active) { await store.observeSignIn() }
            .onChange(of: current?.state?.phase) { _, _ in
                if let server = current {
                    statusFocused = true
                    CantripAccessibility.announce(CantripMCPServersView.status(server))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 510, minHeight: 460, idealHeight: 650)
        #endif
    }

    @ViewBuilder private var overview: some View {
        Section {
            if let listing {
                HStack(spacing: 12) {
                    ConnectorIcon(listing: listing)
                    VStack(alignment: .leading) {
                        Text(listing.title).font(.headline)
                        Text(listing.source).font(.caption).foregroundStyle(.secondary)
                    }
                }.accessibilityElement(children: .combine)
                Text(listing.summary)
                Text(verbatim: permissions.readOnly ? listing.readOnlyEndpoint ?? listing.endpoint : listing.endpoint)
                    .font(.footnote.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if listing.provider == "composio" {
                    Text("Composio brokers this connection. Tool requests and results pass through Composio.")
                        .font(.callout)
                }
            } else {
                Label("Custom Connector", systemImage: "puzzlepiece.extension").font(.headline)
                TextField("Connector name", text: $permissions.title)
                TextField("https://…/mcp", text: $permissions.endpoint, axis: .vertical)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never).keyboardType(.URL)
                    #endif
                    .accessibilityLabel("Public HTTPS endpoint")
                Text("Use a trusted public HTTPS endpoint. Don’t include credentials, keys, query parameters or fragments.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var newAccount: some View {
        Section("Account on your Mac") {
            TextField("Account label, e.g. Work", text: $permissions.account)
                .autocorrectionDisabled()
                .accessibilityIdentifier("connectors.account")
            Text("Use a short local label like Work or Personal, up to 64 characters. Don’t enter an email address or a secret.")
                .font(.footnote).foregroundStyle(.secondary)
            Label(ConnectorGrant.signInDirections, systemImage: "desktopcomputer").font(.callout)
        }
    }

    private func signIn(_ server: CantripMCPServer) -> some View {
        Section(permissions.account) {
            Label(CantripMCPServersView.status(server), systemImage: server.connectorReady ? "checkmark.circle" : "info.circle")
                .accessibilityFocused($statusFocused)
            if let state = server.state, ["failed", "locked"].contains(state.phase), let message = state.message {
                Text(message).font(.callout)
            }
            if active {
                Text(ConnectorGrant.signInDirections).font(.callout)
                Button("Cancel Sign-In", role: .cancel) { store.perform(["action": "cancel", "name": server.name]) }
            } else if !server.enabled {
                Button("Enable Account") { store.perform(["action": "setEnabled", "name": server.name, "enabled": true]) }
            } else if server.oauth {
                Button("Reconnect on Mac") { store.perform(["action": "connect", "name": server.name]) }
            }
            Button("Refresh Status") { Task { await store.load() } }
        }
        .disabled(store.working)
    }

    private var access: some View {
        Section("Permissions") {
            if listing?.supportsReadOnly == true {
                Toggle(listing?.provider == "composio" ? "Read-only · Cantrip-enforced" : "Read-only", isOn: $permissions.readOnly)
                    .accessibilityIdentifier("connectors.readOnly")
                    .disabled(active)
                if listing?.provider == "composio", permissions.readOnly {
                    Text("The provider may grant broader access. Cantrip allows only tools marked read-only in the Composio catalog. Changing access requires reconnecting.")
                        .font(.callout)
                }
            } else {
                Label("Read-only isn’t available for this connector.", systemImage: "info.circle").font(.callout)
            }
            Text(permissions.readOnly
                 ? "Cantrip can request data from this account, but can’t use write tools."
                 : "Tools may read, create, change or delete data within the permissions you grant at sign-in.")
                .font(.callout)
            Text("Tool inputs go to the service. Results may be shared with your selected AI backend. Review the provider’s permissions before approving sign-in.")
                .font(.footnote).foregroundStyle(.secondary)
            if let grant = editing?.connector, permissions.readOnly != grant.readOnly,
               listing?.provider != "composio" || !permissions.readOnly {
                Label("Changing access requires reconnecting on the Mac.", systemImage: "arrow.clockwise")
            }
        }
    }

    private func assignments(_ snapshot: CantripMCPSnapshot) -> some View {
        Section("Use in") {
            if let server = current {
                scopeSwitch("Home", id: "home", enabled: server.isEnabled(forRole: "home"))
                scopeSwitch("Project tabs", id: "tabs", enabled: server.isEnabled(forRole: "tabs"))
                if store.tabID != nil {
                    scopeSwitch("This tab", id: "tab", enabled: snapshot.tabDisabled?.contains(server.name) != true)
                }
            } else {
                Toggle("Home", isOn: $permissions.home)
                Toggle("Project tabs", isOn: $permissions.tabs)
            }
            Text("Agents").font(.headline).accessibilityAddTraits(.isHeader)
            Text("Only selected agents can use this account. Each agent’s own tool policy still applies.")
                .font(.footnote).foregroundStyle(.secondary)
            let agents = snapshot.connectorAgents ?? []
            if agents.isEmpty { Text("No agents on this Mac.").foregroundStyle(.secondary) }
            ForEach(agents) { agent in
                Toggle(agent.name, isOn: Binding(
                    get: { permissions.agentIDs.contains(agent.id) },
                    set: { if $0 { permissions.agentIDs.insert(agent.id) } else { permissions.agentIDs.remove(agent.id) } }
                )).accessibilityIdentifier("connectors.agent.\(agent.id)")
            }
            let validIDs = Set(agents.map(\.id))
            if !permissions.agentIDs.isSubset(of: validIDs) {
                Button("Remove unavailable agents") { permissions.agentIDs.formIntersection(validIDs) }
            }
        }
        .disabled(store.working || active)
    }

    private func scopeSwitch(_ title: String, id: String, enabled: Bool) -> some View {
        Toggle(title, isOn: Binding(get: { enabled }, set: {
            changeScope = ScopeChange(id: id, title: title, enabled: $0)
        }))
    }

    @ViewBuilder
    private func consent(_ snapshot: CantripMCPSnapshot) -> some View {
        if editing == nil || changed {
            Section {
                if editing == nil, !snapshot.canConnect {
                    Text("Turn on MCP sharing on your Mac before connecting.")
                } else if editing == nil, permissions.roles.isEmpty && permissions.agentIDs.isEmpty {
                    Text("Choose Home, project tabs or at least one agent.")
                } else if editing == nil, !ConnectorPermissions.validLabel(permissions.label) {
                    Text("Enter a valid account label.")
                } else if listing == nil, !permissions.validAddress || !ConnectorPermissions.validLabel(permissions.customTitle) {
                    Text("Enter a valid name and HTTPS endpoint.")
                }
                Button(editing == nil ? "Review & Connect" : "Review Changes") { confirm = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.working || active || permissions.request(
                        listing: listing, editing: editing, snapshot: snapshot, approved: true
                    ) == nil)
                    .accessibilityIdentifier("connectors.review")
                    .confirmationDialog("Allow \(permissions.readOnly ? "read-only" : "full") access to \(listing?.title ?? permissions.customTitle) · \(permissions.label)?",
                                        isPresented: $confirm, titleVisibility: .visible) {
                        Button(editing == nil ? "Allow & Connect" : "Allow Changes") { save() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Access for: \(recipients(snapshot)).")
                    }
            }
        }
    }

    private func recipients(_ snapshot: CantripMCPSnapshot) -> String {
        let agents = (snapshot.connectorAgents ?? []).filter { permissions.agentIDs.contains($0.id) }.map(\.name)
        var names = [String]()
        if current?.isEnabled(forRole: "home") ?? permissions.home { names.append("Home") }
        if current?.isEnabled(forRole: "tabs") ?? permissions.tabs { names.append("Project tabs") }
        names.append(contentsOf: agents)
        return names.isEmpty ? "No one" : names.formatted()
    }

    private func save() {
        guard let snapshot = store.snapshot, let body = permissions.request(
            listing: listing, editing: editing, snapshot: snapshot, approved: true
        ) else { return }
        let oldNames = Set(snapshot.servers.map(\.name))
        let name = editing?.name
        store.perform(body) { update in
            let saved = update.accounts.first { server in
                if let name { return server.name == name }
                return !oldNames.contains(server.name) && server.connector?.account == permissions.label
            }
            guard let saved, let grant = saved.connector else { dismiss(); return }
            listing = grant.listing
            editing = saved
            permissions.account = grant.account
            permissions.readOnly = grant.readOnly
            permissions.agentIDs = Set(grant.agentIDs)
            statusFocused = true
        }
    }

    private func manage(_ server: CantripMCPServer) -> some View {
        Section {
            Text("For individual backend switches, open Advanced · MCP Servers in Tools & Integrations.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Disconnect Account", role: .destructive) { disconnect = true }
                .disabled(store.working)
                .confirmationDialog("Disconnect \(title) · \(permissions.account)?", isPresented: $disconnect, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) {
                        store.perform(["action": "disconnectConnector", "name": server.name]) { _ in dismiss() }
                    }
                } message: {
                    Text("Home, project tabs and agents will lose access to this account. Other accounts won’t change.")
                }
        }
        .confirmationDialog("Change access for \(permissions.account)?", isPresented: Binding(
            get: { changeScope != nil }, set: { if !$0 { changeScope = nil } }
        ), titleVisibility: .visible, presenting: changeScope) { scope in
            Button("\(scope.enabled ? "Allow" : "Remove") access for \(scope.title)") {
                if scope.id == "tab", let tab = store.tabID {
                    store.perform(["action": "setTab", "name": server.name, "tab": tab, "enabled": scope.enabled]) { _ in
                        Task { await store.load() }
                    }
                } else {
                    store.perform(["action": "setRole", "name": server.name, "role": scope.id, "enabled": scope.enabled])
                }
            }
        }
    }
}
