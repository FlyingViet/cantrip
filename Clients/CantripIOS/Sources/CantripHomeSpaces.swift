import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// Home's Spaces tab and interactive Space runner for Cantrip Agent (iPhone, iPhone Duo, iPad)
// and Cantrip.app's Home window. Lists agent-built interactive Spaces from `/api/v1/home/spaces`,
// lets you build new Spaces via Cantrip Home Chat, and runs each Space inside an isolated offline
// `cantrip-space://` WKWebView with live state sync, confirmed actions, hot-reload, and Duo auto-scaling.

struct CantripHomeSpacesView: View {
    let remote: CantripRemoteModel
    let openChat: (String?) -> Void
    let sendToChat: (String) -> Void
    @Binding var launchedSpaceID: String?
    @Binding var isSpaceOpen: Bool
    /// Optional external full-screen presenter (used on iPhone Duo so opening/closing a Space
    /// glides over the stable shell without resizing the sidebar or Spaces grid underneath).
    var onOpenSpace: ((String) -> Void)? = nil

    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.cantripDuoTopBar) private var usesDuoTopBar
    @State private var spaces: [CantripSpaceSummary]
    @State private var spacesSupported: Bool
    @State private var spacesError: String?
    @State private var isLoading: Bool
    @State private var homeAvailable: Bool
    @State private var detailError: String?
    @State private var isConfigured: Bool
    @State private var searchText = ""
    @State private var openedSpaceID: String?
    @State private var showingNewSpaceSheet = false
    @State private var deletingSpace: CantripSpaceSummary?
    @State private var notice: String?
    @State private var publisherCount: Int?
    @State private var showingPublishers = false
    @State private var historySpace: CantripSpaceSummary?

    private let columns = [
        GridItem(.adaptive(minimum: 158, maximum: 300), spacing: 12, alignment: .top)
    ]

    private let starterIdeas: [(title: String, icon: String, accent: String, prompt: String)] = [
        ("Trip Planner", "airplane", "#4C9DFF",
         "a trip planner with a day-by-day itinerary, packing checklist, and budget tracker"),
        ("Workout Log", "figure.run", "#34C759",
         "a quick workout logger with rest timer, sets/reps counter, and weekly streak"),
        ("Bill Splitter", "dollarsign.circle", "#FF9F0A",
         "a dinner bill splitter with tip presets, custom shares, and item assignment"),
        ("Goal Board", "target", "#AF52DE",
         "a personal goals board with milestones, progress bars, and weekly check-ins"),
    ]

    init(
        remote: CantripRemoteModel,
        openChat: @escaping (String?) -> Void,
        sendToChat: @escaping (String) -> Void,
        launchedSpaceID: Binding<String?> = .constant(nil),
        isSpaceOpen: Binding<Bool> = .constant(false),
        onOpenSpace: ((String) -> Void)? = nil
    ) {
        self.remote = remote
        self.openChat = openChat
        self.sendToChat = sendToChat
        _launchedSpaceID = launchedSpaceID
        _isSpaceOpen = isSpaceOpen
        self.onOpenSpace = onOpenSpace
        _spaces = State(initialValue: remote.homeSpaces)
        _spacesSupported = State(initialValue: remote.homeSpacesSupported)
        _spacesError = State(initialValue: remote.homeSpacesError)
        _isLoading = State(initialValue: remote.isLoadingHomeSpaces)
        _publisherCount = State(initialValue: remote.homeSpacePublisherCount)
        _homeAvailable = State(initialValue: remote.selectedSession?.isCantripHome == true)
        _detailError = State(initialValue: remote.detailError)
        _isConfigured = State(initialValue: remote.isConfigured)
    }

    private var filteredSpaces: [CantripSpaceSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return spaces }
        return spaces.filter {
            $0.name.lowercased().contains(query) || ($0.subtitle?.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        spacesPlatformBody
            .sheet(isPresented: $showingNewSpaceSheet) {
                CantripNewSpaceSheet { description in
                    showingNewSpaceSheet = false
                    sendToChat(CantripSpaceKit.createPrompt(description: description))
                }
            }
            .sheet(isPresented: $showingPublishers) { CantripSpacePublishersSheet(remote: remote) }
            .sheet(item: $historySpace) { CantripSpaceHistorySheet(remote: remote, space: $0) }
            .confirmationDialog(
                deletingSpace.map { "Delete \($0.name)?" } ?? "",
                isPresented: Binding(get: { deletingSpace != nil }, set: { if !$0 { deletingSpace = nil } }),
                titleVisibility: .visible,
                presenting: deletingSpace
            ) { space in
                Button("Delete Space", role: .destructive) {
                    Task {
                        do {
                            try await remote.deleteHomeSpace(id: space.id)
                        } catch {
                            notice = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This removes the Space and its saved state from your Mac.")
            }
            .alert(
                "Spaces",
                isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })
            ) {
                Button("OK", role: .cancel) { notice = nil }
            } message: {
                Text(notice ?? "")
            }
            .task(id: homeAvailable) {
                if homeAvailable {
                    consumeLaunchedSpace()
                    await remote.refreshHomeSpaces()
                    consumeLaunchedSpace()
                }
            }
            .onAppear {
                remote.setHomeSpacesShown(true)
            }
            .onChange(of: launchedSpaceID, initial: true) { _, _ in
                if homeAvailable { consumeLaunchedSpace() }
            }
            .onChange(of: openedSpaceID, initial: true) { _, newValue in
                isSpaceOpen = (newValue != nil)
            }
            .onDisappear {
                remote.setHomeSpacesShown(false)
                if openedSpaceID == nil { isSpaceOpen = false }
            }
            .onReceive(remote.$homeSpaces.removeDuplicates()) { spaces = $0 }
            .onReceive(remote.$homeSpacesSupported.removeDuplicates()) { spacesSupported = $0 }
            .onReceive(remote.$homeSpacesError.removeDuplicates()) { spacesError = $0 }
            .onReceive(remote.$isLoadingHomeSpaces.removeDuplicates()) { isLoading = $0 }
            .onReceive(remote.$homeSpacePublisherCount.removeDuplicates()) { publisherCount = $0 }
            .onReceive(
                remote.$selectedSession
                    .map { $0?.isCantripHome == true }
                    .removeDuplicates()
            ) { homeAvailable = $0 }
            .onReceive(remote.$detailError.removeDuplicates()) { detailError = $0 }
            .onReceive(remote.$selectedServerID.removeDuplicates()) { _ in isConfigured = remote.isConfigured }
    }

    @ViewBuilder
    private var spacesPlatformBody: some View {
        #if os(macOS)
        if let id = openedSpaceID {
            CantripSpaceRunnerScreen(
                remote: remote,
                spaceID: id,
                initialSummary: spaces.first(where: { $0.id == id }),
                openChat: openChat,
                sendToChat: sendToChat,
                onBack: { openedSpaceID = nil }
            )
            .id(id)
        } else {
            spacesRootContent
        }
        #else
        spacesRootContent
            .background(CantripHomeTheme.canvasBackground)
            .navigationTitle("Spaces")
            .toolbar {
                if !displayTraits.hasDuoBar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showingNewSpaceSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .disabled(!homeAvailable || !spacesSupported)
                        .accessibilityLabel("New Space")
                        .accessibilityIdentifier("home.spaces.new")
                    }
                }
            }
            .navigationDestination(item: $openedSpaceID) { id in
                CantripSpaceRunnerScreen(
                    remote: remote,
                    spaceID: id,
                    initialSummary: spaces.first(where: { $0.id == id }),
                    openChat: openChat,
                    sendToChat: sendToChat
                )
                .id(id)
            }
            .refreshable { await remote.refreshHomeSpaces(force: true) }
        #endif
    }

    @ViewBuilder
    private var spacesRootContent: some View {
        if !homeAvailable, detailError == nil, isConfigured {
            ProgressView("Opening Cantrip Home…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !homeAvailable {
            ContentUnavailableView(
                "Cantrip Home unavailable",
                systemImage: "house.slash",
                description: Text(detailError
                    ?? "Enable Cantrip Home in the Mac app's settings.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !spacesSupported {
            ContentUnavailableView(
                "Update Cantrip on your Mac",
                systemImage: "sparkles.rectangle.stack",
                description: Text("Interactive Spaces require a newer Cantrip host on your Mac.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if spaces.isEmpty, isLoading {
            ProgressView("Loading Spaces…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if spaces.isEmpty {
            emptyState
        } else {
            spacesGrid
        }
    }

    private func consumeLaunchedSpace() {
        guard let target = launchedSpaceID, !target.isEmpty else { return }
        launchedSpaceID = nil
        if let onOpenSpace {
            onOpenSpace(target)
        } else {
            openedSpaceID = target
        }
    }

    private var spacesGrid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if displayTraits.hasDuoBar && !usesDuoTopBar {
                    HStack(alignment: .center) {
                        Text("Spaces")
                            .font(.title2.weight(.bold))
                        Spacer()
                        Button {
                            showingNewSpaceSheet = true
                        } label: {
                            Label("New Space", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Color.accentColor, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(!homeAvailable || !spacesSupported)
                        .accessibilityIdentifier("home.spaces.new")
                    }
                }

                if let error = spacesError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                #if os(macOS)
                HStack(spacing: 10) {
                    if spaces.count >= 4 || !searchText.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("Search Spaces", text: $searchText)
                                .textFieldStyle(.plain)
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear search")
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    } else {
                        Spacer(minLength: 0)
                    }
                    Button {
                        showingNewSpaceSheet = true
                    } label: {
                        Label("New Space", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(!homeAvailable || !spacesSupported)
                    .accessibilityLabel("New Space")
                    .accessibilityIdentifier("home.spaces.new")
                }
                #else
                if spaces.count >= 4 || !searchText.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Search Spaces", text: $searchText)
                            .textFieldStyle(.plain)
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(CantripHomeTheme.composerSurface, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                    )
                }
                #endif

                if filteredSpaces.isEmpty {
                    ContentUnavailableView(
                        "No matching Spaces",
                        systemImage: "magnifyingglass",
                        description: Text("Try a different search or create a new Space.")
                    )
                    .padding(.top, 24)
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(filteredSpaces) { space in
                            spaceCard(space)
                        }
                    }
                    .accessibilityIdentifier("home.spaces.grid")
                }
                publishersRow
            }
            .padding()
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var emptyState: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "sparkles.rectangle.stack")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 24)

                VStack(spacing: 6) {
                    Text("Built-in Interactive Spaces")
                        .font(.title3.weight(.semibold))
                    Text("Ask Cantrip to build custom mini-apps—trackers, planners, calculators, or live dashboards—that launch directly inside Cantrip.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }

                Button {
                    showingNewSpaceSheet = true
                } label: {
                    Label("New Space", systemImage: "wand.and.stars")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("home.spaces.emptyNew")

                VStack(alignment: .leading, spacing: 10) {
                    Text("STARTER IDEAS")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(starterIdeas, id: \.title) { idea in
                            Button {
                                sendToChat(CantripSpaceKit.createPrompt(description: idea.prompt))
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: idea.icon)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Color(cantripSpaceHex: idea.accent) ?? .accentColor)
                                        .frame(width: 34, height: 34)
                                        .background(
                                            (Color(cantripSpaceHex: idea.accent) ?? .accentColor).opacity(0.16),
                                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        )
                                    Text(idea.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(12)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.top, 8)
                publishersRow
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
            .padding()
        }
    }

    /// Which tabs may publish: below the Spaces, and absent on a Mac that doesn't have it.
    @ViewBuilder
    private var publishersRow: some View {
        if let publisherCount {
            CantripSpacePublishersRow(count: publisherCount) { showingPublishers = true }
        }
    }

    private func spaceCard(_ space: CantripSpaceSummary) -> some View {
        let accent = Color(cantripSpaceHex: space.accent) ?? .accentColor
        return Button {
            #if os(iOS)
            guard CantripSwipeTaps.allowsTap() else { return }
            #endif
            if let onOpenSpace {
                onOpenSpace(space.id)
            } else {
                openedSpaceID = space.id
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: space.symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 36, height: 36)
                        .background(accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    Spacer(minLength: 4)
                    if space.pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(45))
                    }
                    if space.isPrivate {
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.trailing, 24)

                VStack(alignment: .leading, spacing: 3) {
                    Text(space.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let detail = space.detailLine {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }

                Spacer(minLength: 0)

                if space.refreshing {
                    Label("Refreshing…", systemImage: "arrow.clockwise")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if let problem = space.problems.first {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if !space.sources.isEmpty {
                    Text(space.sources.prefix(2).joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(accent.opacity(0.24), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(space.spokenLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home.space.\(space.id)")
        .overlay(alignment: .topTrailing) {
            Menu {
                Button {
                    Task {
                        do {
                            _ = try await remote.setHomeSpacePinned(id: space.id, pinned: !space.pinned)
                        } catch {
                            notice = error.localizedDescription
                        }
                    }
                } label: {
                    Label(space.pinned ? "Unpin" : "Pin", systemImage: space.pinned ? "pin.slash" : "pin")
                }

                Button {
                    openChat("Update my Space “\(space.name)” (\(space.id)): ")
                } label: {
                    Label("Edit with Cantrip", systemImage: "wand.and.stars")
                }

                if publisherCount != nil {
                    Button {
                        historySpace = space
                    } label: {
                        Label("History", systemImage: "clock.arrow.circlepath")
                    }
                }

                Divider()

                Button(role: .destructive) {
                    deletingSpace = space
                } label: {
                    Label("Delete Space", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .padding(4)
            .accessibilityLabel("More for \(space.name)")
            .accessibilityIdentifier("home.space.menu.\(space.id)")
        }
    }
}

// MARK: - New Space Sheet

struct CantripNewSpaceSheet: View {
    let onBuild: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var promptText = ""

    private let sheetBackground = Color(red: 0.07, green: 0.078, blue: 0.115)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Describe the interactive mini-app you want Cantrip to build. It runs directly inside Cantrip without an app update and adapts across iPhone, iPhone Duo, iPad, and Mac.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ZStack(alignment: .topLeading) {
                        if promptText.isEmpty {
                            Text("e.g. A Tokyo trip planner with checklist, budget tracker, and Yen converter…")
                                .font(.body)
                                .foregroundStyle(.secondary.opacity(0.65))
                                .padding(.horizontal, 15)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $promptText)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                    }
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    )
                    .accessibilityIdentifier("home.spaces.newEditor")

                    VStack(alignment: .leading, spacing: 10) {
                        Text("EXAMPLES")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach([
                            "Weekend Tokyo itinerary with checkboxes, map notes, and Yen-to-USD converter",
                            "Weekly grocery & meal planner synced to state so I can check items off while shopping",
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
                                    .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(Color.primary.opacity(0.11), lineWidth: 1)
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
            #if os(iOS)
            .background(sheetBackground.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(sheetBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            #endif
            .navigationTitle("New Space")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Build") {
                        let text = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        onBuild(text)
                    }
                    .disabled(promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("home.spaces.buildButton")
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.page)
        #else
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}

// MARK: - Interactive Space Runner Screen

struct CantripSpaceRunnerScreen: View {
    @ObservedObject var remote: CantripRemoteModel
    let spaceID: String
    let initialSummary: CantripSpaceSummary?
    let openChat: (String?) -> Void
    let sendToChat: (String) -> Void
    var embeddedInInspector: Bool = false
    var onBack: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.cantripDuoTopBar) private var usesDuoTopBar
    @Environment(\.cantripDuoSpaceLeadingInset) private var duoLeadingInset
    @Environment(\.cantripDuoSpaceTrailingInset) private var duoTrailingInset

    @State private var detail: CantripSpaceDetail?
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var isWebViewReady = false
    @State private var isRefreshingData = false
    @State private var showingEditSheet = false
    @State private var showingDeleteConfirm = false
    @State private var editRequestText = ""
    @State private var toastMessage: String?
    @State private var pendingAction: PendingSpaceAction?
    @State private var pendingChatAsk: PendingChatAsk?
    @State private var bridgeEvents = CantripSpaceBridgeCoordinator()
    @State private var swrTask: Task<Void, Never>?

    private struct PendingSpaceAction: Identifiable {
        let id = UUID()
        let action: CantripSpaceAction
        let input: String
        let requestID: String
    }

    private struct PendingChatAsk: Identifiable {
        let id = UUID()
        let prompt: String
        let requestID: String
    }

    private var summary: CantripSpaceSummary? {
        detail?.space ?? remote.homeSpaces.first(where: { $0.id == spaceID }) ?? initialSummary
    }

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            if !embeddedInInspector {
                macInlineHeaderBar
                Divider().overlay(Color.white.opacity(0.08))
            }
            #else
            if (usesDuoTopBar || onBack != nil) && !embeddedInInspector {
                duoInlineHeaderBar
                Divider().overlay(CantripHomeTheme.hairline)
            }
            #endif
            ZStack(alignment: .bottom) {
                Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea()

                if let detail {
                GeometryReader { geo in
                    #if os(macOS)
                    let viewport = CantripSpaceViewport.resolve(
                        size: geo.size,
                        safeArea: EdgeInsets(),
                        traits: displayTraits,
                        isMac: true
                    )
                    #else
                    let isPad = UIDevice.current.userInterfaceIdiom == .pad
                    // SwiftUI already insets top/leading/trailing (including the Duo's 84 pt vertical bar),
                    // so only the bottom home-indicator inset is passed into the WebView's CSS padding.
                    let webSafeArea = EdgeInsets(top: 0, leading: 0, bottom: geo.safeAreaInsets.bottom, trailing: 0)
                    let viewport = CantripSpaceViewport.resolve(
                        size: geo.size,
                        safeArea: webSafeArea,
                        traits: displayTraits,
                        hinge: displayTraits.isFolded ? .closed : (displayTraits.isUnfoldedDuo ? .open : .none),
                        isPad: isPad
                    )
                    #endif
                    CantripSpaceWebView(
                        detail: detail,
                        viewport: viewport,
                        bridge: bridgeEvents,
                        onStatePatch: { reqID, patch in
                            Task { await handleStateMutation(reqID: reqID, patch: patch, replace: nil) }
                        },
                        onStateReplace: { reqID, next in
                            Task { await handleStateMutation(reqID: reqID, patch: nil, replace: next) }
                        },
                        onDataRefresh: { reqID in
                            Task { await handleDataRefresh(reqID: reqID) }
                        },
                        onActionRequest: { reqID, actionID, input in
                            guard let action = detail.actions.first(where: { $0.id == actionID }) else {
                                bridgeEvents.resolve(reqID, ok: false, value: "Unknown action \(actionID)")
                                return
                            }
                            pendingAction = PendingSpaceAction(action: action, input: input, requestID: reqID)
                        },
                        onChatAsk: { reqID, prompt in
                            pendingChatAsk = PendingChatAsk(prompt: prompt, requestID: reqID)
                        },
                        onToast: { msg in
                            showToast(msg)
                        },
                        onDidFinishLoad: {
                            isWebViewReady = true
                        }
                    )
                }
                #if os(iOS)
                .ignoresSafeArea(.container, edges: .bottom)
                #endif
                .overlay {
                    if !isWebViewReady {
                        VStack(spacing: 12) {
                            ProgressView().tint(.white)
                            Text("Launching Space…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(red: 0.05, green: 0.055, blue: 0.08))
                        .allowsHitTesting(false)
                    }
                }
            } else if isLoading {
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Launching Space…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Couldn't load Space", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError ?? "This Space could not be loaded from your Mac.")
                } actions: {
                    Button("Retry") {
                        Task { await loadSpace(silent: false) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            if let toast = toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    .padding(.bottom, 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toastMessage)
        #if os(iOS)
        .navigationTitle(embeddedInInspector ? "" : (summary?.name ?? "Space"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar((usesDuoTopBar || onBack != nil || embeddedInInspector) ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            if !usesDuoTopBar && onBack == nil && !embeddedInInspector {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editRequestText = ""
                        showingEditSheet = true
                    } label: {
                        Image(systemName: "wand.and.stars")
                    }
                    .accessibilityLabel("Edit Space with Cantrip")
                    .accessibilityIdentifier("home.space.edit")
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        spaceOptionsMenuContent
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Space options")
                    .accessibilityIdentifier("home.space.options")
                }
            }
        }
        #endif
        .task(id: spaceID) {
            defer {
                swrTask?.cancel()
                swrTask = nil
            }
            await loadSpace(silent: false, revalidate: true)
            while !Task.isCancelled {
                let seconds = max(5, detail?.refreshAfter ?? 15)
                try? await Task.sleep(for: .seconds(seconds))
                if Task.isCancelled { break }
                await loadSpace(silent: true, revalidate: false)
            }
        }
        .sheet(isPresented: $showingEditSheet) {
            editSpaceSheet
        }
        .alert(
            pendingAction?.action.confirmTitle ?? "Confirm action?",
            isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { cancelPendingAction() } })
        ) {
            Button(pendingAction?.action.label ?? "Run") { approvePendingAction() }
            Button("Cancel", role: .cancel) { cancelPendingAction() }
        } message: {
            Text(pendingAction?.action.confirmMessage ?? "")
        }
        .alert(
            "Ask Cantrip from \(summary?.name ?? "this Space")?",
            isPresented: Binding(get: { pendingChatAsk != nil }, set: { if !$0 { cancelPendingChatAsk() } })
        ) {
            Button("Send to Chat") { approvePendingChatAsk() }
            Button("Cancel", role: .cancel) { cancelPendingChatAsk() }
        } message: {
            Text(pendingChatAsk?.prompt ?? "")
        }
        .confirmationDialog(
            "Delete \(summary?.name ?? "this Space")?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Space", role: .destructive) {
                Task {
                    do {
                        try await remote.deleteHomeSpace(id: spaceID)
                        closeSpace()
                    } catch {
                        showToast(error.localizedDescription)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the Space and its saved state from your Mac.")
        }
    }

    private func closeSpace() {
        if let onBack {
            onBack()
        } else {
            dismiss()
        }
    }

    #if os(macOS)
    /// Compact inline Space header bar on macOS so opening a Space from the sidebar Spaces grid
    /// always provides a top-left Back button and Space actions without colliding with the window toolbar.
    private var macInlineHeaderBar: some View {
        HStack(spacing: 10) {
            Button {
                closeSpace()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Spaces")
                        .font(.system(size: 12.5, weight: .medium))
                }
                .foregroundStyle(CantripHomeTheme.accentSky)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Back to Spaces")
            .accessibilityLabel("Back to Spaces")
            .accessibilityIdentifier("home.space.back")

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if let summary {
                    Image(systemName: summary.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(cantripSpaceHex: summary.accent) ?? .accentColor)
                    Text(summary.name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if summary.isPrivate {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                    if let subtitle = summary.subtitle, !subtitle.isEmpty {
                        Text("· \(subtitle)")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.62))
                            .lineLimit(1)
                    }
                } else {
                    Text("Space")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Button {
                    editRequestText = ""
                    showingEditSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 28, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Edit Space with Cantrip")
                .accessibilityLabel("Edit Space with Cantrip")
                .accessibilityIdentifier("home.space.edit")

                Button {
                    Task { await handleDataRefresh(reqID: nil) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isRefreshingData ? Color.white.opacity(0.35) : Color.white.opacity(0.78))
                        .frame(width: 28, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingData)
                .help("Refresh Space data")
                .accessibilityLabel("Refresh Space data")
                .accessibilityIdentifier("home.space.refresh")

                Menu {
                    spaceOptionsMenuContent
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                        .frame(width: 28, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("Space options")
                .accessibilityLabel("Space options")
                .accessibilityIdentifier("home.space.options")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color(red: 0.05, green: 0.055, blue: 0.08))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.space.macHeader")
    }
    #endif

    /// Inline top header bar used when a Space runs on iPhone Duo (matching desktop & Familiar):
    /// top-left `< Back`, centered Space title/icon, and right-aligned Edit / Refresh / More actions
    /// seamlessly blended with `#1B1C1F` and clamped clear of every hardware corner and camera cutout.
    private var duoInlineHeaderBar: some View {
        let compact = displayTraits.isFolded
        let buttonSize: CGFloat = compact ? 28 : 32
        let iconSize: CGFloat = compact ? 13 : 14
        return HStack(spacing: compact ? 6 : 10) {
            Button {
                closeSpace()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: compact ? 13 : 14, weight: .semibold))
                    Text("Back")
                        .font(.system(size: compact ? 13.5 : 14.5, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, compact ? 8 : 10)
                .frame(height: compact ? 30 : 32)
                .background(CantripHomeTheme.toolbarPillFill(for: .dark), in: Capsule())
                .overlay(Capsule().strokeBorder(CantripHomeTheme.toolbarPillBorder(for: .dark), lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("home.space.back")

            Spacer(minLength: 4)

            VStack(spacing: 1) {
                HStack(spacing: 5) {
                    if let summary {
                        Image(systemName: summary.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(cantripSpaceHex: summary.accent) ?? .accentColor)
                        Text(summary.name)
                            .font(.system(size: compact ? 13.5 : 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if summary.isPrivate {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Space")
                            .font(.system(size: compact ? 13.5 : 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                if let subtitle = summary?.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .layoutPriority(-1)

            Spacer(minLength: 4)

            HStack(spacing: compact ? 1 : 2) {
                Button {
                    editRequestText = ""
                    showingEditSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit Space with Cantrip")
                .accessibilityIdentifier("home.space.edit")

                Button {
                    Task { await handleDataRefresh(reqID: nil) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(isRefreshingData ? Color.secondary : Color.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingData)
                .accessibilityLabel("Refresh Space data")
                .accessibilityIdentifier("home.space.refresh")

                Menu {
                    spaceOptionsMenuContent
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Space options")
                .accessibilityIdentifier("home.space.options")
            }
            .padding(.horizontal, compact ? 3 : 4)
            .padding(.vertical, 2)
            .background(CantripHomeTheme.toolbarPillFill(for: .dark), in: Capsule())
            .overlay(Capsule().strokeBorder(CantripHomeTheme.toolbarPillBorder(for: .dark), lineWidth: 1))
        }
        .padding(.leading, max(12, duoLeadingInset))
        .padding(.trailing, max(12, duoTrailingInset))
        .padding(.vertical, 6)
        .background(CantripHomeTheme.canvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home.space.duoHeader")
    }

    @ViewBuilder
    private var spaceOptionsMenuContent: some View {
        Button {
            Task { await handleDataRefresh(reqID: nil) }
        } label: {
            Label(isRefreshingData ? "Refreshing…" : "Refresh Data", systemImage: "arrow.clockwise")
        }
        .disabled(isRefreshingData)

        Button {
            Task { await togglePin() }
        } label: {
            Label(
                summary?.pinned == true ? "Unpin" : "Pin",
                systemImage: summary?.pinned == true ? "pin.slash" : "pin"
            )
        }

        Divider()

        Button(role: .destructive) {
            showingDeleteConfirm = true
        } label: {
            Label("Delete Space", systemImage: "trash")
        }
    }

    private var editSpaceSheet: some View {
        let sheetBackground = Color(red: 0.07, green: 0.078, blue: 0.115)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Tell Cantrip what to add or change in **\(summary?.name ?? "this Space")**. It updates live without rebuilding the app.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ZStack(alignment: .topLeading) {
                        if editRequestText.isEmpty {
                            Text("e.g. Add a dark chart for weekly totals or a quick filter bar…")
                                .font(.body)
                                .foregroundStyle(.secondary.opacity(0.65))
                                .padding(.horizontal, 15)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $editRequestText)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                    }
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .background(sheetBackground.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(sheetBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            #endif
            .navigationTitle("Edit Space")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingEditSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Update") {
                        let req = editRequestText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !req.isEmpty else { return }
                        showingEditSheet = false
                        let name = summary?.name ?? "this Space"
                        sendToChat("Update my Space “\(name)” (\(spaceID)): \(req)")
                    }
                    .disabled(editRequestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationSizing(.page)
        #else
        .frame(minWidth: 440, minHeight: 320)
        #endif
    }

    private func loadSpace(silent: Bool, revalidate: Bool = false) async {
        if !silent {
            isLoading = true
            loadError = nil
        }
        defer { if !silent { isLoading = false } }
        do {
            let knownBundle = detail?.space.id == spaceID ? detail?.bundle : nil
            let loaded = try await remote.fetchHomeSpace(id: spaceID, knownBundle: knownBundle, revalidate: revalidate)
            detail = loaded
            loadError = nil
            if !silent && loaded.needsImmediateRevalidate() {
                scheduleImmediateRevalidate(bundle: loaded.bundle)
            }
        } catch {
            if !silent { loadError = error.localizedDescription }
        }
    }

    private func scheduleImmediateRevalidate(bundle: CantripSpaceBundle) {
        swrTask?.cancel()
        let targetID = spaceID
        swrTask = Task {
            guard !Task.isCancelled else { return }
            do {
                let refreshed = try await remote.refreshHomeSpace(id: targetID, knownBundle: bundle)
                guard !Task.isCancelled, targetID == spaceID else { return }
                detail = refreshed
            } catch {
                // Silent stale-while-revalidate: cached Space data is already visible.
            }
        }
    }

    private func handleStateMutation(reqID: String, patch: [String: CantripAnyJSON]?, replace: [String: CantripAnyJSON]?) async {
        do {
            let res = try await remote.saveHomeSpaceState(
                id: spaceID,
                patch: patch,
                replace: replace,
                stateRevision: detail?.stateRevision
            )
            if var current = detail {
                current.state = res.state
                current.stateRevision = res.stateRevision
                detail = current
            }
            bridgeEvents.resolve(reqID, ok: true, value: res.state.mapValues(\.any))
        } catch {
            bridgeEvents.resolve(reqID, ok: false, value: error.localizedDescription)
        }
    }

    private func handleDataRefresh(reqID: String?) async {
        isRefreshingData = true
        defer { isRefreshingData = false }
        do {
            let knownBundle = detail?.space.id == spaceID ? detail?.bundle : nil
            let refreshed = try await remote.refreshHomeSpace(id: spaceID, knownBundle: knownBundle)
            let dataMap = refreshed.data.mapValues(\.any)
            bridgeEvents.pushData(refreshed.data)
            detail = refreshed
            if let reqID { bridgeEvents.resolve(reqID, ok: true, value: dataMap) }
        } catch {
            if let reqID {
                bridgeEvents.resolve(reqID, ok: false, value: error.localizedDescription)
            } else {
                showToast(error.localizedDescription)
            }
        }
    }

    private func togglePin() async {
        let next = !(summary?.pinned ?? false)
        do {
            let updated = try await remote.setHomeSpacePinned(id: spaceID, pinned: next)
            if var current = detail {
                current.space = updated
                detail = current
            }
            showToast(next ? "Pinned Space" : "Unpinned Space")
        } catch {
            showToast(error.localizedDescription)
        }
    }

    private func approvePendingAction() {
        guard let pending = pendingAction else { return }
        pendingAction = nil
        Task {
            do {
                let res = try await remote.runHomeSpaceAction(
                    spaceID: spaceID,
                    actionID: pending.action.id,
                    input: pending.input,
                    target: "home"
                )
                if res.result == "open", let raw = res.url, let url = URL(string: raw),
                   CantripLinkPreview.isSafeWebURL(url) {
                    #if os(iOS)
                    await UIApplication.shared.open(url)
                    #elseif os(macOS)
                    NSWorkspace.shared.open(url)
                    #endif
                }
                bridgeEvents.resolve(pending.requestID, ok: true, value: ["result": res.result, "message": res.message ?? ""])
                if let message = res.message, !message.isEmpty { showToast(message) }
            } catch {
                bridgeEvents.resolve(pending.requestID, ok: false, value: error.localizedDescription)
                showToast(error.localizedDescription)
            }
        }
    }

    private func cancelPendingAction() {
        guard let pending = pendingAction else { return }
        pendingAction = nil
        bridgeEvents.resolve(pending.requestID, ok: false, value: "Cancelled by user")
    }

    private func approvePendingChatAsk() {
        guard let pending = pendingChatAsk else { return }
        pendingChatAsk = nil
        bridgeEvents.resolve(pending.requestID, ok: true, value: ["sent": true])
        sendToChat(pending.prompt)
    }

    private func cancelPendingChatAsk() {
        guard let pending = pendingChatAsk else { return }
        pendingChatAsk = nil
        bridgeEvents.resolve(pending.requestID, ok: false, value: "Cancelled by user")
    }

    private func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if toastMessage == message { toastMessage = nil }
        }
    }
}

// MARK: - Inline Chat Space Launch Cards

struct CantripLiveChatSpaceLaunchCards: View {
    let messageText: String
    let remote: CantripRemoteModel
    let onOpenSpace: (String) -> Void

    var body: some View {
        CantripPublishedValue(remote.$homeSpaces, initial: remote.homeSpaces) { spaces in
            let matched = CantripSpaceSummary.mentioned(in: messageText, spaces: spaces)
            if !matched.isEmpty {
                CantripChatSpaceLaunchCards(spaces: matched, onOpenSpace: onOpenSpace)
            }
        }
    }
}

struct CantripChatSpaceLaunchCards: View {
    let spaces: [CantripSpaceSummary]
    let onOpenSpace: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(spaces) { space in
                let accent = Color(cantripSpaceHex: space.accent) ?? .accentColor
                Button {
                    #if os(iOS)
                    guard CantripSwipeTaps.allowsTap() else { return }
                    #endif
                    onOpenSpace(space.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: space.symbol)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(accent)
                            .frame(width: 34, height: 34)
                            .background(accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Open \(space.name)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Launch interactive Space")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.forward.app")
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(accent.opacity(0.24), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.spaceLaunch.\(space.id)")
            }
        }
    }
}
