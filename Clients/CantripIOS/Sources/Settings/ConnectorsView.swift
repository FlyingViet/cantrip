import SwiftUI

struct ConnectorsLink: View {
    let remote: CantripRemoteModel
    let tabID: String?

    var body: some View {
        NavigationLink {
            ConnectorsView(remote: remote, tabID: tabID)
                .settingsBack(to: tabID == nil ? SettingsDestination.tools.title : "MCP Servers")
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connectors").font(.headline)
                    Text("Discover apps, connect accounts and choose who can use them.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "square.grid.2x2.fill").foregroundStyle(.teal)
            }
            .frame(minHeight: 44)
        }
        .disabled(!remote.isConfigured)
        .accessibilityIdentifier("settings.connectors")
    }
}

struct ConnectorsView: View {
    @StateObject private var store: ConnectorsStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var connected = false
    @State private var query = ""
    @State private var category: String?
    @State private var review: ConnectorReviewTarget?

    init(remote: CantripRemoteModel, tabID: String?) {
        _store = StateObject(wrappedValue: ConnectorsStore(remote: remote, tabID: tabID))
    }

    #if DEBUG
    init(preview: CantripMCPSnapshot) {
        _store = StateObject(wrappedValue: ConnectorsStore(preview: preview))
    }
    #endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ConnectorFeedback(store: store)
                if let snapshot = store.snapshot {
                    if snapshot.supportsConnectors == true {
                        if snapshot.sharingEnabled != true {
                            Label("To connect an account, turn on sharing in MCP Servers on your Mac.", systemImage: "info.circle")
                                .font(.callout)
                        }
                        controls
                        if connected {
                            accounts(snapshot)
                        } else {
                            discover(snapshot)
                        }
                    } else {
                        ContentUnavailableView("Update Cantrip on your Mac", systemImage: "desktopcomputer",
                                               description: Text("You can still manage existing MCP servers in Tools & Integrations."))
                    }
                } else if store.error == nil {
                    ProgressView("Loading connectors…").frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: 840, alignment: .leading)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Connectors")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .refreshable { await store.load() }
        .sheet(item: $review) { target in
            ConnectorReview(store: store, target: target)
        }
    }

    @ViewBuilder private var controls: some View {
        let picker = Picker("Connectors", selection: $connected) {
            Text("Discover").tag(false)
            Text("Connected").tag(true)
        }
        if typeSize.isAccessibilitySize {
            picker.pickerStyle(.menu).frame(minHeight: 44)
        } else {
            picker.pickerStyle(.segmented)
        }
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(connected ? "Search accounts" : "Search apps and categories", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .accessibilityIdentifier("connectors.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 46)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
        .onChange(of: connected) { _, _ in query = ""; category = nil }

        CantripChildFlowLayout(spacing: 14, lineSpacing: 4) {
            if !connected {
                Menu {
                    Button("All Categories") { category = nil }
                    let categories = Set((store.snapshot?.directory ?? []).map(\.category))
                    ForEach(categories.sorted(), id: \.self) { name in
                        Button(name) { category = name }
                    }
                } label: {
                    Label(category ?? "All Categories", systemImage: "line.3.horizontal.decrease.circle")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("connectors.category")
            }
            Button { review = .custom } label: {
                Label("Custom Connector", systemImage: "plus.circle").frame(minHeight: 44)
            }
            .disabled(store.snapshot?.canConnect != true)
            .accessibilityIdentifier("connectors.custom")
        }
        .font(.subheadline.weight(.medium))
    }

    private var columns: [GridItem] {
        [typeSize.isAccessibilitySize ? GridItem(.flexible()) : GridItem(.adaptive(minimum: 298), spacing: 12)]
    }

    @ViewBuilder
    private func discover(_ snapshot: CantripMCPSnapshot) -> some View {
        let matches = (snapshot.directory ?? []).filter { $0.matches(query, category: category) }
        if let issue = snapshot.directoryError {
            Label(issue, systemImage: "exclamationmark.triangle").font(.callout)
        }
        if matches.isEmpty {
            if snapshot.directory?.isEmpty != false {
                ContentUnavailableView("No apps loaded", systemImage: "square.grid.2x2",
                                       description: Text("Load a directory below to discover apps."))
            } else {
                ContentUnavailableView.search(text: query.isEmpty ? category ?? "" : query)
                Button("Clear Filters") { query = ""; category = nil }.buttonStyle(.bordered)
            }
        } else {
            listings("Recommended", matches.filter(\.recommended), snapshot: snapshot)
            listings("More apps", matches.filter { !$0.recommended }, snapshot: snapshot)
        }
        Divider()
        Text("Directories").font(.headline).accessibilityAddTraits(.isHeader)
        Text("Search stays on this device. Your Mac loads public listings without sharing your search or conversations.")
            .font(.subheadline).foregroundStyle(.secondary)
        directoryButton("MCP Registry", provider: "registry")
        if snapshot.composioConfigured == true {
            directoryButton("Composio", provider: "composio")
        } else {
            Label("To browse Composio, set up your key securely on the Mac in Launcher Settings › Connectors.",
                  systemImage: "key").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func directoryButton(_ name: String, provider: String) -> some View {
        Button {
            store.perform(["action": "refreshDirectory", "name": provider])
        } label: {
            Label("Load \(name)", systemImage: "arrow.clockwise").frame(minHeight: 44)
        }
        .disabled(store.working)
        .accessibilityIdentifier("connectors.load.\(provider)")
    }

    @ViewBuilder
    private func listings(_ title: String, _ listings: [ConnectorListing], snapshot: CantripMCPSnapshot) -> some View {
        if !listings.isEmpty {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(listings) { listing in
                    let count = snapshot.accounts.filter { $0.connector?.listing.id == listing.id }.count
                    ConnectorRow(listing: listing, action: count == 0 ? "Connect" : "Add account",
                                 detail: listing.summary, status: count > 0 ? "\(count) saved" : nil) {
                        review = .add(listing)
                    }
                    .accessibilityIdentifier("connectors.add.\(listing.id)")
                }
            }
        }
    }

    @ViewBuilder
    private func accounts(_ snapshot: CantripMCPSnapshot) -> some View {
        let results = snapshot.accounts.filter {
            guard let grant = $0.connector else { return false }
            return grant.account.localizedStandardContains(query) || grant.listing.matches(query, category: nil)
        }
        if results.isEmpty {
            if snapshot.accounts.isEmpty {
                ContentUnavailableView("No accounts yet", systemImage: "person.crop.circle.badge.plus",
                                       description: Text("Connect an app to choose what Home, tabs and agents can access."))
                Button("Discover Apps") { connected = false }.buttonStyle(.borderedProminent)
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(results) { server in
                if let grant = server.connector {
                    ConnectorRow(listing: grant.listing, action: "Manage",
                                 detail: "\(grant.account) · \(grant.accessLabel)",
                                 status: CantripMCPServersView.status(server)) { review = .account(server) }
                        .accessibilityIdentifier("connectors.manage.\(server.name)")
                }
            }
        }
        Button("Refresh Status") { Task { await store.load() } }.frame(minHeight: 44)
    }
}

struct ConnectorIcon: View {
    let listing: ConnectorListing

    var body: some View {
        let tint: Color = switch listing.category {
        case "Projects": .indigo
        case "Design": .pink
        case "Knowledge": .teal
        default: .blue
        }
        Image(systemName: listing.symbol.isEmpty ? "puzzlepiece.extension.fill" : listing.symbol)
            .font(.title2.weight(.semibold))
            .foregroundStyle(tint)
            .frame(minWidth: 46, minHeight: 46)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 13))
            .accessibilityHidden(true)
    }
}

private struct ConnectorRow: View {
    let listing: ConnectorListing
    let action: String
    let detail: String
    let status: String?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    ConnectorIcon(listing: listing)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(listing.title).font(.headline)
                        Text("\(listing.category) · \(listing.source)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                CantripChildFlowLayout(spacing: 12, lineSpacing: 6) {
                    Label(action, systemImage: "chevron.forward").font(.subheadline.bold()).foregroundStyle(.tint)
                    if let status { Text(status).font(.caption.weight(.medium)) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}
