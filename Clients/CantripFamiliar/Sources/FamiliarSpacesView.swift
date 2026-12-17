import SwiftUI

/// Dedicated launcher for all Live Widget Spaces, Duo 60/40 Split launches,
/// Connected Capabilities summary, and Cantrip native Views.
struct FamiliarSpacesView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    var isUnfoldedWide: Bool = false
    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.colorScheme) private var colorScheme

    @State private var searchText = ""
    @State private var openedNativeView: CantripHomeViewSummary?

    private var filteredSpaces: [CantripSpaceSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.spaces }
        return store.spaces.filter {
            $0.name.lowercased().contains(query) || ($0.subtitle?.lowercased().contains(query) ?? false)
        }
    }

    private var filteredViews: [CantripHomeViewSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return remote.homeViews }
        return remote.homeViews.filter {
            $0.name.lowercased().contains(query) || ($0.subtitle?.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    searchField
                    Button {
                        store.showingNewSpaceSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("New Space")
                    .accessibilityIdentifier("spaces.new")
                }

                if filteredSpaces.isEmpty && filteredViews.isEmpty {
                    emptyState
                } else {
                    if !filteredSpaces.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            LazyVGrid(
                                columns: isUnfoldedWide
                                    ? [GridItem(.adaptive(minimum: 165, maximum: 240), spacing: 10)]
                                    : [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                                spacing: 10
                            ) {
                                ForEach(filteredSpaces) { space in
                                    FamiliarLiveSpaceTile(
                                        space: space,
                                        isPinnedToPane: store.duoRightPane == .space(id: space.id),
                                        onOpen: {
                                            if isUnfoldedWide {
                                                store.openSpaceBesideChat(id: space.id)
                                            } else {
                                                store.openSpace(id: space.id)
                                            }
                                        },
                                        onOpenBeside: isUnfoldedWide ? { store.openSpaceBesideChat(id: space.id) } : nil,
                                        onTogglePin: { Task { await store.togglePinSpace(id: space.id) } }
                                    )
                                }
                            }
                        }
                    }

                    connectedSummaryStrip

                    if !filteredViews.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("LIVE VIEWS")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                            CantripHomeViewGridView(views: filteredViews, remote: remote) { viewID in
                                openedNativeView = remote.homeViews.first(where: { $0.id == viewID })
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .task {
            if remote.isConfigured && remote.homeViews.isEmpty {
                await remote.refreshHomeViews()
            }
            await remote.refreshFamiliarConnect()
        }
        .refreshable {
            await store.refreshAll(silent: false)
            await remote.refreshHomeViews()
            await remote.refreshHomeViewThumbnails()
        }
        .background(Color.clear)
        .sheet(item: $openedNativeView) { summary in
            NavigationStack {
                CantripHomeViewScreen(remote: remote, summary: summary) {
                    openedNativeView = nil
                    store.selectedTab = .home
                    store.requestChatScrollToLatest()
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { openedNativeView = nil }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var connectedSummaryStrip: some View {
        if let connect = remote.familiarConnect {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("CONNECTED CAPABILITIES")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                    Spacer()
                    Button("\(connect.servers.filter(\.enabled).count) active ›") {
                        store.selectedTab = .connect
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                    .buttonStyle(.plain)
                }

                VStack(spacing: 8) {
                    ForEach(connect.servers.prefix(3)) { server in
                        Button {
                            store.selectedTab = .connect
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: server.remote ? "globe" : "cpu")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(FamiliarAtmosphereTheme.toneColor(server.health))
                                    .frame(width: 28, height: 28)
                                    .background(FamiliarAtmosphereTheme.toneColor(server.health).opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(server.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                    Text(server.healthDetail)
                                        .font(.caption2)
                                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                }
                                Spacer()
                                Circle()
                                    .fill(FamiliarAtmosphereTheme.toneColor(server.health))
                                    .frame(width: 7, height: 7)
                            }
                            .padding(11)
                            .familiarGlassCard(cornerRadius: 14, elevated: false)
                        }
                        .buttonStyle(.plain)
                    }
                    FamiliarCodingHubCard(status: connect.codingHub) {
                        store.selectedTab = .connect
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
            TextField("Search Spaces", text: $searchText)
                .textFieldStyle(.plain)
                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .familiarGlassCard(cornerRadius: 12, elevated: false)
        .familiarKeepKeyboardOnTap()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 36))
                .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
            Text(searchText.isEmpty ? "Your personal mini-apps live here" : "No matching Spaces")
                .font(.headline)
                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
            Text(searchText.isEmpty
                 ? "Describe any tracker, planner, calculator, or board and Familiar builds it on your Mac and launches it instantly."
                 : "Try another search or create a new Space.")
                .font(.subheadline)
                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button {
                store.showingNewSpaceSheet = true
            } label: {
                Label("Create Space", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(FamiliarAtmosphereTheme.userBubbleGradient, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}

/// Shared modal sheet for requesting a new interactive Space.
struct FamiliarNewSpaceSheet: View {
    @ObservedObject var store: FamiliarStore
    @State private var promptText = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("What would you like your Space to do?")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    ZStack(alignment: .topLeading) {
                        if promptText.isEmpty {
                            Text("A trip planner with a packing list and budget…")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $promptText)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                            .accessibilityLabel("Describe your Space")
                    }
                    .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("familiar.newSpace.editor")

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Examples")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach([
                            "Weekend Tokyo itinerary with checkboxes, map notes, and Yen-to-USD converter",
                            "Weekly grocery & meal planner synced to state so you can add items while I shop",
                            "Subscription & bills countdown board using my Home bills tracker",
                        ], id: \.self) { example in
                            Button {
                                promptText = example
                            } label: {
                                Text(example)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 11)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("New Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { store.showingNewSpaceSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Build") {
                        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        store.showingNewSpaceSheet = false
                        store.requestNewSpace(description: text)
                    }
                    .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .familiarDismissKeyboardOnTap()
    }
}
