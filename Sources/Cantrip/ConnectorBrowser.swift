import SwiftUI

/// The launcher also works with Remote turned off. The Mac Home window shares the iOS directory.
struct ConnectorBrowser: View {
    @ObservedObject var hub: MCPServerHub
    @Environment(\.dismiss) private var dismiss
    @State private var section = "Discover"
    @State private var search = ""
    @State private var selection: ConnectorListing?
    @State private var editing: String?
    @State private var account = ""
    @State private var title = ""
    @State private var endpoint = ""
    @State private var readOnly = true
    @State private var home = true
    @State private var tabs = false
    @State private var agents = Set<UUID>()
    @State private var key = ""
    @State private var error: String?
    @State private var busy = false
    @State private var disconnect: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if selection != nil {
                    Button { selection = nil } label: { Label("Back", systemImage: "chevron.left") }
                }
                Text("Connectors").font(.title2.bold())
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red) }
            if let selection {
                review(selection)
            } else {
                Picker("View", selection: $section) {
                    ForEach(["Discover", "Connected", "Custom Connector"], id: \.self) { Text($0) }
                }.labelsHidden().pickerStyle(.segmented)
                if section != "Custom Connector" {
                    TextField("Search apps and accounts", text: $search).textFieldStyle(.roundedBorder)
                }
                if section == "Discover" { discover }
                else if section == "Connected" { connected }
                else {
                    Form {
                        Section("Connect a trusted HTTPS service") {
                            TextField("App name", text: $title)
                            TextField("Service URL", text: $endpoint, prompt: Text("https://…"))
                            Text("Use the service’s public endpoint, never a key or sign-in link. Local tools stay under Advanced · MCP Servers.")
                            Button("Review Access") {
                                choose(.init(id: "custom", provider: "custom", title: title, summary: "Custom service",
                                             category: "Custom", symbol: "link", endpoint: endpoint))
                            }.disabled(title.isEmpty || endpoint.isEmpty)
                        }
                    }.formStyle(.grouped)
                }
            }
        }
        .padding(20).frame(minWidth: 480, idealWidth: 560, minHeight: 520, idealHeight: 620)
        .disabled(busy)
        .confirmationDialog("Disconnect this account?", isPresented: Binding(
            get: { disconnect != nil }, set: { if !$0 { disconnect = nil } }
        ), presenting: disconnect) { name in
            Button("Disconnect", role: .destructive) { perform(.init(action: "disconnectConnector", name: name)) }
        } message: { _ in Text("Cantrip will remove access for every tab and agent using this account.") }
    }

    private var discover: some View {
        let matches = hub.directory.filter {
            search.isEmpty || [$0.title, $0.category, $0.summary, $0.provider].joined(separator: " ").localizedCaseInsensitiveContains(search)
        }
        let groups = Dictionary(grouping: matches) { $0.recommended ? "Recommended" : $0.category }
        return List {
            if matches.isEmpty { Text("No apps found. Try a different name or load more apps.").foregroundStyle(.secondary) }
            ForEach(groups.keys.sorted { ($0 == "Recommended" ? "" : $0) < ($1 == "Recommended" ? "" : $1) }, id: \.self) { category in
                Section(category) {
                    ForEach(groups[category] ?? []) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.symbol).font(.title2).foregroundStyle(.tint).frame(width: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.headline)
                                Text(item.summary).foregroundStyle(.secondary).lineLimit(2)
                                Text(item.provider == "composio" ? "Via Composio" : URL(string: item.endpoint)?.host ?? item.provider)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Connect") { choose(item) }.accessibilityLabel("Connect \(item.title)")
                        }.padding(.vertical, 5)
                    }
                }
            }
            Button("Load More Apps") { perform(.init(action: "refreshDirectory", name: "registry")) }
            Section("Composio · Optional") {
                Text("Use Composio to manage selected accounts. Usage may count toward your plan. Existing connections stay where they are.")
                if hub.composio.configured {
                    Button("Load Composio Apps") { perform(.init(action: "refreshDirectory", name: "composio")) }
                    Button("Remove Key", role: .destructive) { saveKey("") }
                        .disabled(hub.snapshot.servers.contains { $0.connector?.isManaged == true })
                } else {
                    HStack {
                        SecureField("Composio project API key", text: $key)
                        Button("Save in Keychain") { saveKey(key) }.disabled(key.isEmpty)
                    }
                }
            }
        }.listStyle(.inset)
    }

    private var connected: some View {
        let servers = hub.snapshot.servers.filter {
            search.isEmpty || [$0.name, $0.connector?.listing.title ?? "", $0.connector?.account ?? ""]
                .joined(separator: " ").localizedCaseInsensitiveContains(search)
        }
        return List {
            if servers.isEmpty { Text("No matching accounts. Open Discover to connect an app.").foregroundStyle(.secondary) }
            ForEach(servers) { server in
                VStack(alignment: .leading, spacing: 8) {
                    if let grant = server.connector {
                        HStack {
                            Label(grant.account, systemImage: grant.listing.symbol).font(.headline)
                            Text(grant.readOnly ? "Read only" : "Ask before changes").foregroundStyle(.secondary)
                            Spacer()
                            Button("Access") { choose(grant.listing, server: server) }
                            Button("Disconnect", role: .destructive) { disconnect = server.name }
                        }
                    }
                    MCPServerRow(server: server, state: hub.states[server.name],
                                 backends: [.copilot, .claudeCode, .codex, .antigravity], hub: hub)
                }.padding(.vertical, 6)
            }
        }
    }

    private func choose(_ item: ConnectorListing, server: MCPServer? = nil) {
        editing = server?.name
        account = server?.connector?.account ?? "Personal"
        readOnly = server?.connector?.readOnly ?? (item.readOnlyEndpoint != nil || item.provider == "composio")
        agents = Set(server?.connector?.agentIDs ?? [])
        home = true
        tabs = false
        selection = item
        error = nil
    }

    private func review(_ item: ConnectorListing) -> some View {
        Form {
            Section("Review access") {
                Label(item.title, systemImage: item.symbol).font(.headline)
                Text(readOnly ? item.readOnlyEndpoint ?? item.endpoint : item.endpoint).textSelection(.enabled)
                Text("Only connect services you trust. Listing in a directory is not verification. Tool arguments go to this provider.")
                TextField("Account label", text: $account).disabled(editing != nil)
                if item.readOnlyEndpoint != nil || item.provider == "composio" { Toggle("Read only in Cantrip", isOn: $readOnly) }
                if item.provider == "composio" {
                    Text("Composio may request broader access. Review permissions in your Mac browser. To allow changes later, disconnect and reconnect.")
                }
                Text(readOnly ? "Changes are blocked." : "This service can change data. Cantrip asks before changes.")
            }
            if editing == nil {
                Section("Use in") {
                    Toggle("Home", isOn: $home)
                    Toggle("Project tabs", isOn: $tabs)
                }
            }
            Section("Agents · existing restrictions still apply") {
                ForEach(SpecialistAgentStore.shared.agents) { agent in
                    Toggle(agent.name, isOn: Binding(get: { agents.contains(agent.id) }, set: { on in
                        if on { agents.insert(agent.id) } else { agents.remove(agent.id) }
                    }))
                }
            }
            if hub.snapshot.importedAt == nil { Text("First choose Share with Every Backend in the launcher.") }
            Button(editing == nil ? "Approve & Connect" : "Save Access") {
                perform(.init(action: editing == nil ? "addConnector" : "editConnector", name: editing ?? item.id,
                              account: account, title: item.title, endpoint: item.endpoint, readOnly: readOnly,
                              roles: (home ? ["home"] : []) + (tabs ? ["tabs"] : []), agentIDs: Array(agents), approved: true))
            }.buttonStyle(.borderedProminent).disabled(hub.snapshot.importedAt == nil || account.isEmpty)
        }.formStyle(.grouped)
    }

    private func saveKey(_ value: String) {
        defer { key = "" }
        do {
            try hub.composio.configure(value)
            hub.directory.removeAll { $0.provider == "composio" }
            error = nil
        } catch { self.error = "Could not update Composio. Check the key and unlock your Mac Keychain." }
    }

    private func perform(_ change: ConnectorAction) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await hub.perform(change)
                if change.action != "refreshDirectory" {
                    selection = nil
                    section = "Connected"
                    search = ""
                }
            } catch let failure as CantripHomeError { error = failure.message }
            catch { self.error = "Could not update Connectors. Check the service and try again." }
        }
    }
}
