import SwiftUI

/// `GET/POST /api/v1/mcp`: the MCP servers Cantrip shares with every backend, and their sign-ins.
/// Tokens never leave the Mac; a sign-in waiting for approval comes with a picture of the page.
struct CantripMCPSnapshot: Decodable, Equatable {
    var servers: [CantripMCPServer]
    var tabDisabled: [String]?
    var supportsConnectors: Bool?
    var directory: [ConnectorListing]?
    var connectorAgents: [ConnectorAgent]?
    var composioConfigured: Bool?
    var sharingEnabled: Bool?
    var directoryError: String?
}

struct CantripMCPServer: Decodable, Equatable, Identifiable {
    var id: String { name }
    var settingsRowID: String { "shared.\(name)" }
    var name: String
    var remote: Bool
    var oauth: Bool
    var relayed: Bool
    var enabled: Bool
    var disabledBackends: [String]
    /// Session roles (`"home"`, `"agents"`, `"tabs"`) where this server is disabled; absent from older Macs.
    var disabledRoles: [String]?
    var address: String?
    /// Its credentials (headers or environment values) are in the Mac's keychain; absent from Macs
    /// before 1.1.13. Never the values themselves.
    var credentials: Bool?
    var state: CantripMCPState?
    var connector: ConnectorGrant?

    func isEnabled(forRole role: String) -> Bool {
        !(disabledRoles ?? []).contains(role)
    }
}

struct CantripMCPState: Decodable, Equatable {
    var phase: String
    var message: String?
    var screenshot: String?
    var expiresAt: String?
    var page: Page?

    struct Page: Decodable, Equatable {
        var title: String
        var host: String
    }

    var isActive: Bool { ["connecting", "awaitingApproval", "needsLogin"].contains(phase) }

    var expiry: Date? { expiresAt.flatMap { ISO8601DateFormatter().date(from: $0) } }
}

/// Settings for shared MCP servers: connect remote ones (the page opens in the Mac's agent
/// Chrome), approve the consent page from here, and switch servers per backend or per tab.
typealias CantripMCPServersView = CantripMCPServersContainerView<EmptyView, EmptyView>

struct CantripMCPServersContainerView<Leading: View, Extra: View>: View {
    @ObservedObject var remote: CantripRemoteModel
    /// The tab the sheet was opened from, for its own switches.
    let tabID: String?
    /// A page inside Settings, without its own navigation and Done: one row per server that
    /// opens its sign-in and switches.
    var embedded = false
    /// More sections at the end (the Mac Home window's local model tools).
    let extra: Extra
    /// Sections before the servers (Settings' GitHub sign-in).
    let leading: Leading
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: CantripMCPSnapshot?
    @State private var error: String?
    @State private var working: String?
    static var backends: [String] { ["Copilot", "Claude Code", "Codex", "Antigravity"] }
    static var roles: [(id: String, label: String)] {
        [
            ("home", "Home"),
            ("agents", "Agents"),
            ("tabs", "Project Tabs"),
        ]
    }

    init(
        remote: CantripRemoteModel,
        tabID: String?,
        embedded: Bool = false,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder extra: () -> Extra
    ) {
        self.remote = remote
        self.tabID = tabID
        self.embedded = embedded
        self.leading = leading()
        self.extra = extra()
    }

    init(remote: CantripRemoteModel, tabID: String?, embedded: Bool = false) where Leading == EmptyView, Extra == EmptyView {
        self.init(remote: remote, tabID: tabID, embedded: embedded, leading: { EmptyView() }, extra: { EmptyView() })
    }

    var body: some View {
        CantripSheetStack(embedded: embedded) {
            List {
                leading
                if !embedded {
                    Section { ConnectorsLink(remote: remote, tabID: tabID) }
                }
                Section {
                    Text("Every backend on your Mac shares these servers. Review connector sign-ins in your Mac browser. Other MCP sign-ins can be approved here.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if let snapshot, snapshot.servers.isEmpty {
                    Section { Text("Cantrip isn't sharing MCP servers yet. Turn it on in Cantrip's Settings > MCP Servers on the Mac.") }
                }
                if embedded {
                    if let servers = snapshot?.servers, !servers.isEmpty {
                        Section {
                            // Not keyed by bare name: the Mac Home window's local tools below list the same names.
                            ForEach(servers, id: \.settingsRowID) { server in
                                #if os(macOS)
                                macRow(server)
                                #else
                                NavigationLink { detail(server.name) } label: { summary(server) }
                                    .accessibilityIdentifier("mcp.server.\(server.name)")
                                #endif
                            }
                            #if os(macOS)
                            // macOS draws a section footer on one line; in the section it wraps.
                            Text("The switches choose which backends use each server, the same as on the Mac.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            #endif
                        } header: {
                            Text("Advanced · MCP Servers")
                        } footer: {
                            #if os(iOS)
                            Text("Tap a server to sign in or out and choose which backends and tabs use it.")
                            #endif
                        }
                    }
                } else {
                    ForEach(snapshot?.servers ?? []) { server in
                        Section {
                            serverContent(server)
                        } header: {
                            Text(server.name)
                        }
                    }
                }
                extra
            }
            .navigationTitle(embedded ? SettingsDestination.tools.title : "MCP Servers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
            .task { await poll() }
            .refreshable { await load() }
        }
    }

    @ViewBuilder
    private func serverContent(_ server: CantripMCPServer) -> some View {
        row(server)
        if let state = server.state, state.isActive || ["failed", "locked"].contains(state.phase) {
            signInPage(server, state)
        }
        switches(server)
    }

    /// One server's page in Settings: its sign-in and switches, kept current while it polls.
    private func detail(_ name: String) -> some View {
        List {
            if let server = snapshot?.servers.first(where: { $0.name == name }) {
                Section { serverContent(server) }
            }
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
    }

    /// A server's row in Settings: its name, state and which backends use it, and Connect (or
    /// Retry) when it needs a sign-in.
    private func summary(_ server: CantripMCPServer) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                Text(Self.status(server)).font(.caption).foregroundStyle(statusColor(server))
                Text(Self.kindAndBackends(server)).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            if server.oauth, server.enabled, server.state?.phase != "ready", server.state?.isActive != true {
                connectButton(server)
                    .buttonStyle(.borderless)
                    .fixedSize()
            }
        }
    }

    #if os(macOS)
    /// The Mac Home window's row, as Cantrip's own Settings shows it: the server's switch, its state and
    /// sign-in, and a switch per backend (and for the tab the sheet was opened from).
    private func macRow(_ server: CantripMCPServer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Toggle(isOn: binding(server.enabled) { act(["action": "setEnabled", "name": server.name, "enabled": $0]) }) {
                    Text(server.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityIdentifier("mcp.enabled.\(server.name)")
                Text(Self.kind(server)).font(.caption).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 8)
                Text(Self.status(server)).font(.caption).foregroundStyle(statusColor(server))
                    .multilineTextAlignment(.trailing)
                signInButton(server).fixedSize()
            }
            if let state = server.state, state.isActive || ["failed", "locked"].contains(state.phase) {
                signInPage(server, state).padding(.leading, 20)
            }
            if server.enabled {
                CantripChildFlowLayout(spacing: 12, lineSpacing: 4) {
                    ForEach(Self.backends, id: \.self) { backend in
                        Toggle(backend, isOn: binding(!server.disabledBackends.contains(backend)) {
                            act(["action": "setBackend", "name": server.name, "backend": backend, "enabled": $0])
                        })
                        .accessibilityIdentifier("mcp.backend.\(server.name).\(backend)")
                    }
                    if let tabID {
                        Toggle("This tab", isOn: binding(!(snapshot?.tabDisabled ?? []).contains(server.name)) {
                            act(["action": "setTab", "name": server.name, "tab": tabID, "enabled": $0])
                        })
                    }
                }
                .font(.caption)
                .padding(.leading, 20)
                CantripChildFlowLayout(spacing: 12, lineSpacing: 4) {
                    Text("Use in:").foregroundStyle(.secondary)
                    ForEach(Self.roles, id: \.id) { role in
                        Toggle(role.label, isOn: binding(server.isEnabled(forRole: role.id)) {
                            act(["action": "setRole", "name": server.name, "role": role.id, "enabled": $0])
                        })
                        .accessibilityLabel("Use \(server.name) in \(role.label)")
                        .accessibilityIdentifier("mcp.role.\(server.name).\(role.id)")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Use \(server.name) in")
                .font(.caption)
                .padding(.leading, 20)
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 4)
        .disabled(working != nil)
    }
    #endif

    /// Connect, or Retry after a sign-in failed (the Mac's reason shows with the server).
    private func connectButton(_ server: CantripMCPServer) -> some View {
        Button(Self.connectLabel(server)) { act(["action": "connect", "name": server.name]) }
            .disabled(working != nil)
            .accessibilityIdentifier("mcp.connect.\(server.name)")
    }

    @ViewBuilder
    private func signInButton(_ server: CantripMCPServer) -> some View {
        if server.oauth, server.enabled {
            if server.state?.isActive == true {
                Button("Cancel") { act(["action": "cancel", "name": server.name]) }
            } else if server.state?.phase == "ready" {
                Button("Sign Out") { act(["action": "signOut", "name": server.name]) }
            } else {
                connectButton(server)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private func row(_ server: CantripMCPServer) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.status(server)).font(.subheadline).foregroundStyle(statusColor(server))
                Text(Self.kind(server)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            signInButton(server).fixedSize()
        }
        .disabled(working != nil)
    }

    @ViewBuilder
    private func signInPage(_ server: CantripMCPServer, _ state: CantripMCPState) -> some View {
        if server.connector != nil {
            Text(state.isActive ? ConnectorGrant.signInDirections : state.message ?? Self.status(server))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let page = state.page {
                    Text("\(page.title) · \(page.host)").font(.headline)
                }
                if let message = state.message {
                    Text(message).font(.footnote)
                        .foregroundStyle(["failed", "locked"].contains(state.phase) ? .orange : .secondary)
                }
                if let image = state.screenshot.flatMap({ Data(base64Encoded: $0) }).flatMap(UIImage.init(data:)) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 320)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .accessibilityLabel("The sign-in page for \(server.name)\(state.page.map { " on \($0.host)" } ?? "")")
                }
                if state.phase == "awaitingApproval" {
                    CantripChildFlowLayout(spacing: 12, lineSpacing: 8) {
                        Button("Decline", role: .cancel) { act(["action": "decline", "name": server.name]) }
                            .buttonStyle(.bordered)
                        Button("Approve") { act(["action": "approve", "name": server.name]) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("mcp.approve.\(server.name)")
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func switches(_ server: CantripMCPServer) -> some View {
        Toggle("On", isOn: binding(server.enabled) { act(["action": "setEnabled", "name": server.name, "enabled": $0]) })
            .accessibilityIdentifier("mcp.enabled.\(server.name)")
        if server.enabled {
            ForEach(Self.backends, id: \.self) { backend in
                Toggle(backend, isOn: binding(!server.disabledBackends.contains(backend)) {
                    act(["action": "setBackend", "name": server.name, "backend": backend, "enabled": $0])
                })
                .accessibilityIdentifier("mcp.backend.\(server.name).\(backend)")
            }
            roleSwitches(server)
            if let tabID {
                Toggle("This tab", isOn: binding(!(snapshot?.tabDisabled ?? []).contains(server.name)) {
                    act(["action": "setTab", "name": server.name, "tab": tabID, "enabled": $0])
                })
                .accessibilityIdentifier("mcp.tab.\(server.name)")
            }
        }
    }

    @ViewBuilder
    private func roleSwitches(_ server: CantripMCPServer) -> some View {
        Group {
            ForEach(Self.roles, id: \.id) { role in
                Toggle("Use in \(role.label)", isOn: binding(server.isEnabled(forRole: role.id)) {
                    act(["action": "setRole", "name": server.name, "role": role.id, "enabled": $0])
                })
                .accessibilityLabel("Use \(server.name) in \(role.label)")
                .accessibilityIdentifier("mcp.role.\(server.name).\(role.id)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Use \(server.name) in")
    }

    private func binding(_ value: Bool, set: @escaping (Bool) -> Void) -> Binding<Bool> {
        Binding(get: { value }, set: set)
    }

    /// What a server's sign-in is doing, in the words Cantrip's own Settings uses.
    static func status(_ server: CantripMCPServer) -> String {
        guard server.enabled else { return "Off" }
        guard server.oauth else { return server.credentials == true ? "Credentials in Mac keychain" : "Ready" }
        switch server.state?.phase {
        case "ready":
            return server.state?.expiry.map { "Signed in · token until \($0.formatted(date: .omitted, time: .shortened))" } ?? "Signed in"
        case "connecting": return "Signing in…"
        case "awaitingApproval": return server.connector == nil ? "Waiting for your OK" : "Review permissions on Mac"
        case "needsLogin": return server.connector == nil ? "Log in to finish" : "Finish sign-in on Mac"
        case "locked": return "Mac keychain locked"
        case "failed": return "Sign-in failed"
        default: return "Not signed in"
        }
    }

    static func connectLabel(_ server: CantripMCPServer) -> String {
        server.state?.phase == "failed" ? "Retry" : "Connect"
    }

    static func kind(_ server: CantripMCPServer) -> String {
        [server.remote ? "Remote" : "Local", server.relayed ? "via Cantrip" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    /// "Local · All backends", or the backends and role exclusions that apply.
    static func kindAndBackends(_ server: CantripMCPServer) -> String {
        guard server.enabled else { return kind(server) }
        let on = backends.filter { !server.disabledBackends.contains($0) }
        let which = on.count == backends.count ? "All backends" : on.isEmpty ? "No backends" : on.joined(separator: ", ")
        let offRoles = roles.filter { !server.isEnabled(forRole: $0.id) }.map(\.label)
        let scope = offRoles.isEmpty ? "" : " · Off in \(offRoles.joined(separator: ", "))"
        return "\(kind(server)) · \(which)\(scope)"
    }

    private func statusColor(_ server: CantripMCPServer) -> Color {
        switch server.state?.phase {
        case "awaitingApproval", "needsLogin": return .accentColor
        case "failed", "locked": return .orange
        case "ready": return .secondary
        default: return server.oauth && server.enabled ? .orange : .secondary
        }
    }

    private func act(_ body: [String: Any]) {
        working = body["action"] as? String
        Task {
            defer { working = nil }
            if let updated = await remote.mcpAction(body) {
                snapshot = updated
                error = nil
            } else {
                error = remote.errorMessage ?? "That didn't go through."
            }
            try? await Task.sleep(for: .milliseconds(600))
            await load()
        }
    }

    private func load() async {
        do {
            snapshot = try await remote.mcpServers(tab: tabID)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Fast while a sign-in is moving, slow otherwise.
    private func poll() async {
        while !Task.isCancelled {
            await load()
            let active = snapshot?.servers.contains { $0.state?.isActive == true } == true
            try? await Task.sleep(for: .seconds(active ? 1.5 : 8))
        }
    }
}
