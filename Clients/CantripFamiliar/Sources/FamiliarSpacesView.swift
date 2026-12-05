import SwiftUI

/// Dedicated launcher for all agent-built interactive Spaces and Cantrip native Views.
struct FamiliarSpacesView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.chatDisplayTraits) private var displayTraits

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
                header
                searchField

                if filteredSpaces.isEmpty && filteredViews.isEmpty {
                    emptyState
                } else {
                    if !filteredSpaces.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Interactive Spaces")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 148, maximum: 260), spacing: 10)],
                                spacing: 10
                            ) {
                                ForEach(filteredSpaces) { space in
                                    FamiliarSpaceTile(space: space) {
                                        store.openSpace(id: space.id)
                                    } onTogglePin: {
                                        Task { await store.togglePinSpace(id: space.id) }
                                    } onEdit: {
                                        store.askFamiliarInChat("Update my Space “\(space.name)” (\(space.id)): ")
                                    } onDelete: {
                                        Task { await store.deleteSpace(id: space.id) }
                                    }
                                }
                            }
                        }
                    }

                    if !filteredViews.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Cantrip Native Views")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: 152, maximum: 280), spacing: 10)],
                                spacing: 10
                            ) {
                                ForEach(filteredViews) { view in
                                    Button {
                                        openedNativeView = view
                                    } label: {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack {
                                                Image(systemName: view.symbol)
                                                    .font(.system(size: 16, weight: .semibold))
                                                    .foregroundStyle(.blue)
                                                Spacer()
                                                if view.isPrivate {
                                                    Image(systemName: "lock.fill")
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Text(view.name)
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                            if let detail = view.detailLine {
                                                Text(detail)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                        .padding(14)
                                        .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading)
                                        .background(
                                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                .fill(Color.white.opacity(0.055))
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                        .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                                                )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await store.refreshAll(silent: false)
            await remote.refreshHomeViews()
        }
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
        .sheet(item: $openedNativeView) { summary in
            NavigationStack {
                CantripHomeViewScreen(remote: remote, summary: summary) {
                    openedNativeView = nil
                    store.selectedTab = .chat
                }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { openedNativeView = nil }
                    }
                }
            }
            .preferredColorScheme(.dark)
        }
    }

    private var header: some View {
        HStack {
            Text("Spaces")
                .font(.system(size: 28, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Spacer()
            if !displayTraits.hasDuoBar {
                Button {
                    store.showingNewSpaceSheet = true
                } label: {
                    Label("New Space", systemImage: "plus")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                }
                .accessibilityIdentifier("spaces.new")
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search Spaces and dashboards", text: $searchText)
                .textFieldStyle(.plain)
                .foregroundStyle(.white)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .familiarKeepKeyboardOnTap()
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 36))
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
            Text(searchText.isEmpty ? "Your personal mini-apps live here" : "No matching Spaces")
                .font(.headline)
                .foregroundStyle(.white)
            Text(searchText.isEmpty
                 ? "Describe any tracker, planner, calculator, or board and Familiar builds it on your Mac and launches it instantly."
                 : "Try another search or create a new Space.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button {
                store.showingNewSpaceSheet = true
            } label: {
                Label("Create Space", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.96, green: 0.76, blue: 0.42))
            .foregroundStyle(.black)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
    }
}

/// Shared modal sheet for requesting a new interactive Space from any tab or the Duo rail.
struct FamiliarNewSpaceSheet: View {
    @ObservedObject var store: FamiliarStore
    @State private var promptText = ""

    private let sheetBackground = Color(red: 0.07, green: 0.078, blue: 0.115)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Describe the interactive mini-app you want Familiar to build. It runs directly inside Familiar without any app update and auto-scales across iPhone and iPhone Duo.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)

                    ZStack(alignment: .topLeading) {
                        if promptText.isEmpty {
                            Text("e.g. A Tokyo trip planner with checklist, budget tracker, and Yen converter…")
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.35))
                                .padding(.horizontal, 15)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $promptText)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                            .foregroundStyle(.white)
                    }
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .accessibilityIdentifier("familiar.newSpace.editor")

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Examples")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.65))
                            .textCase(.uppercase)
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
                                    .foregroundStyle(.white.opacity(0.92))
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 11)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                                    )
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
            .background(sheetBackground.ignoresSafeArea())
            .navigationTitle("New Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(sheetBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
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
        .preferredColorScheme(.dark)
        .familiarDismissKeyboardOnTap()
    }
}
