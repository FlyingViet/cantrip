import SwiftUI

/// Familiar's consumer-first Home screen: greeting + Scout status, "For You" proactive suggestions,
/// pinned interactive Spaces, pinned native Views, and quick Space creation.
struct FamiliarTodayView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.familiarUsesTopBar) private var usesTopBar

    @State private var quickSpaceText = ""
    @State private var openedNativeView: CantripHomeViewSummary?

    private let starterIdeas: [(title: String, icon: String, prompt: String)] = [
        ("Trip Planner", "airplane", "a trip planner with a day-by-day itinerary, packing checklist, and budget tracker"),
        ("Workout Log", "figure.run", "a quick workout logger with rest timer, sets/reps counter, and weekly streak"),
        ("Split Bill", "dollarsign.circle", "a dinner bill splitter with tip presets, custom shares, and item assignment"),
        ("Goal Board", "target", "a personal goals board with milestones, progress bars, and weekly check-ins"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerSection
                suggestionsSection
                CantripDecisionQueueSectionView(
                    remote: remote,
                    style: .familiar,
                    twoColumn: displayTraits.isUnfoldedDuo,
                    sourceLabel: "Familiar"
                )
                CantripGoalsSectionView(remote: remote, style: .familiar, twoColumn: displayTraits.isUnfoldedDuo)
                CantripLeasesSectionView(remote: remote, style: .familiar, twoColumn: displayTraits.isUnfoldedDuo)
                CantripTriggersSectionView(remote: remote, compact: !displayTraits.isUnfoldedDuo)
                pinnedSpacesSection
                if !remote.homeViews.isEmpty {
                    nativeViewsSection
                }
                quickCreatorSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await store.refreshAll(silent: false)
            await remote.refreshHomeViews()
            await remote.refreshHomeViewThumbnails()
        }
        .task(id: remote.homeViews.map(\.id)) {
            guard !remote.homeViews.isEmpty else { return }
            while !Task.isCancelled {
                await remote.refreshHomeViewThumbnails()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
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
            .preferredColorScheme(.dark)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Button {
                store.showingVoiceMode = true
            } label: {
                CantripMascotView(
                    mood: remote.isConnected ? .idle : .sleeping,
                    size: 46
                )
            }
            .buttonStyle(.plain)
            .disabled(!remote.isConfigured)
            .accessibilityLabel("Talk to \(remote.hostMascot.profile.name)")

            VStack(alignment: .leading, spacing: 4) {
                Text(greeting)
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                HStack(spacing: 6) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                    Text("\(remote.hostMascot.profile.name) · \(statusSubtitle)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            HStack(spacing: 8) {
                if !usesTopBar {
                    Button {
                        store.showingVoiceMode = true
                    } label: {
                        Image(systemName: "waveform")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.white.opacity(0.09), in: Circle())
                    }
                    .disabled(!remote.isConfigured)
                    .accessibilityLabel("Start voice conversation")
                    .accessibilityIdentifier("today.voice")
                }

                Button {
                    Task { await store.runScoutNow() }
                } label: {
                    Group {
                        if store.scoutRunning {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "sparkle.magnifyingglass")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(Color.white.opacity(0.09), in: Circle())
                }
                .disabled(store.scoutRunning || !remote.isConnected)
                .accessibilityLabel("Scan for proactive suggestions")
                .accessibilityIdentifier("today.scout")

                if !usesTopBar {
                    Button {
                        store.showingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Color.white.opacity(0.09), in: Circle())
                    }
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("today.settings")
                }
            }
        }
    }

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "Good morning" }
        if hour < 17 { return "Good afternoon" }
        return "Good evening"
    }

    private var connectionDotColor: Color {
        switch remote.connectionState {
        case .connected: return .green
        case .reconnecting: return .orange
        case .disconnected: return .gray
        }
    }

    private var statusSubtitle: String {
        if store.scoutRunning { return "Familiar is scanning for suggestions…" }
        let mac = remote.servers.selected?.name ?? "Cantrip Mac"
        switch remote.connectionState {
        case .connected:
            if store.suggestionConfig.enabled {
                return "\(mac) · Scout active"
            }
            return "\(mac) · Connected"
        case .reconnecting:
            return "Reconnecting to \(mac)…"
        case .disconnected:
            return remote.isConfigured ? "Offline" : "Pair your Mac to start"
        }
    }

    // MARK: - Proactive Suggestions ("For You")

    private var suggestionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("For You", systemImage: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                if store.snoozedCount > 0 {
                    Text("\(store.snoozedCount) snoozed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if store.suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("All clear right now.")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(store.suggestionConfig.enabled
                         ? "Familiar watches your trackers, schedule, and goals quietly and only surfaces items worth your time."
                         : "Turn on Proactive Scout in Settings or tap the scan button above to let Familiar check for helpful follow-ups and Space ideas.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button {
                            Task { await store.runScoutNow() }
                        } label: {
                            Label(store.scoutRunning ? "Scanning…" : "Check now", systemImage: "sparkle.magnifyingglass")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.96, green: 0.72, blue: 0.32))
                        .foregroundStyle(.black)
                        .disabled(store.scoutRunning || !remote.isConnected)

                        if !store.suggestionConfig.enabled {
                            Button("Configure Scout") {
                                store.showingSettings = true
                            }
                            .buttonStyle(.bordered)
                            .tint(.white.opacity(0.85))
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                        )
                )
                .accessibilityIdentifier("today.suggestions.empty")
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: displayTraits.isUnfoldedDuo ? 290 : 320), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(store.suggestions) { suggestion in
                        FamiliarSuggestionCard(
                            suggestion: suggestion,
                            onAccept: { Task { await store.acceptSuggestion(suggestion) } },
                            onSnooze: { hours in Task { await store.snoozeSuggestion(suggestion, hours: hours) } },
                            onDismiss: { mute in Task { await store.dismissSuggestion(suggestion, muteTopic: mute) } }
                        )
                    }
                }
            }
        }
    }

    // MARK: - Pinned Spaces

    private var pinnedSpacesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Spaces", systemImage: "square.grid.2x2")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
                Spacer()
                Button {
                    store.selectedTab = .spaces
                } label: {
                    Text(store.spaces.isEmpty ? "New" : "See all (\(store.spaces.count))")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
            }

            let shown = store.pinnedSpaces.isEmpty ? Array(store.spaces.prefix(4)) : Array(store.pinnedSpaces.prefix(6))
            if shown.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No Spaces yet")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("Ask Familiar to build any mini-app—a trip planner, habit tracker, calculator, or board—and it launches right here without updating this app.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        store.showingNewSpaceSheet = true
                    } label: {
                        Label("Create your first Space", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white.opacity(0.055))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.09), lineWidth: 1)
                        )
                )
            } else {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 148, maximum: 260), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(shown) { space in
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
    }

    // MARK: - Native Views (Cantrip Views hybrid with live thumbnail previews)

    private var nativeViewsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Live Dashboards", systemImage: "rectangle.3.group")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(remote.homeViews.prefix(8)) { view in
                        Button {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            openedNativeView = view
                        } label: {
                            CantripHomeViewThumbnail(
                                view: view,
                                detail: remote.homeViewThumbnails[view.id],
                                remote: remote,
                                height: 176
                            )
                            .frame(width: displayTraits.isFolded ? 220 : 252)
                        }
                        .buttonStyle(.plain)
                        .viewThumbnailAccessibility(view)
                        .accessibilityAction(named: view.pinned ? "Unpin" : "Pin") {
                            Task { _ = try? await remote.setHomeViewPinned(id: view.id, pinned: !view.pinned) }
                        }
                        .overlay(alignment: .topTrailing) {
                            Menu {
                                Button {
                                    Task { _ = try? await remote.setHomeViewPinned(id: view.id, pinned: !view.pinned) }
                                } label: {
                                    Label(view.pinned ? "Unpin" : "Pin", systemImage: view.pinned ? "pin.slash" : "pin")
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
                            .padding(2)
                            .accessibilityLabel("More for \(view.name)")
                        }
                    }
                }
            }
            .cantripSwipeExempt()
        }
    }

    // MARK: - Quick Space Builder

    private var quickCreatorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Build a Space", systemImage: "wand.and.stars")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))

            HStack(spacing: 8) {
                TextField("Describe an interactive view or mini-app…", text: $quickSpaceText)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.white)
                    .submitLabel(.go)
                    .onSubmit { submitQuickSpace() }

                Button {
                    submitQuickSpace()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 40, height: 40)
                        .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Circle())
                }
                .disabled(quickSpaceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Build Space")
            }
            .familiarKeepKeyboardOnTap()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(starterIdeas, id: \.title) { idea in
                        Button {
                            store.requestNewSpace(description: idea.prompt)
                        } label: {
                            Label(idea.title, systemImage: idea.icon)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .background(Color.white.opacity(0.07), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .cantripSwipeExempt()
        }
    }

    private func submitQuickSpace() {
        let text = quickSpaceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        quickSpaceText = ""
        FamiliarKeyboard.dismiss()
        store.requestNewSpace(description: text)
    }
}

/// Turns inline markdown links and bare web/mailto URLs into clickable hyperlinks for Today cards.
enum FamiliarLinkedText {
    static func attributed(_ text: String) -> AttributedString {
        let parsed = (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(text)
        var result = parsed

        var offset = 0
        for run in parsed.runs {
            let slice = String(parsed[run.range].characters)
            let length = slice.count
            if run.link != nil {
                let start = result.characters.index(result.startIndex, offsetBy: offset)
                let end = result.characters.index(start, offsetBy: length)
                result[start..<end].underlineStyle = .single
            } else {
                for item in CantripRichText.detectedWebLinks(in: slice) {
                    guard let range = Range(item.range, in: slice) else { continue }
                    let localStart = slice.distance(from: slice.startIndex, to: range.lowerBound)
                    let localLength = slice.distance(from: range.lowerBound, to: range.upperBound)
                    let start = result.characters.index(result.startIndex, offsetBy: offset + localStart)
                    let end = result.characters.index(start, offsetBy: localLength)
                    result[start..<end].link = item.url
                    result[start..<end].underlineStyle = .single
                }
            }
            offset += length
        }
        return result
    }
}

// MARK: - Suggestion Card

private struct FamiliarSuggestionCard: View {
    let suggestion: CantripSuggestion
    let onAccept: () -> Void
    let onSnooze: (Double) -> Void
    let onDismiss: (Bool) -> Void

    private var accentColor: Color {
        if suggestion.isHighUrgency { return Color(red: 1.0, green: 0.62, blue: 0.28) }
        switch suggestion.category {
        case "finance": return .green
        case "travel": return .cyan
        case "schedule": return .orange
        case "space": return Color(red: 0.72, green: 0.56, blue: 1.0)
        default: return Color(red: 0.42, green: 0.70, blue: 1.0)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: suggestion.categorySymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 34, height: 34)
                    .background(accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    if suggestion.isHighUrgency || suggestion.isPrivate {
                        HStack(spacing: 6) {
                            if suggestion.isHighUrgency {
                                Text("Urgent")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.24), in: Capsule())
                                    .foregroundStyle(.orange)
                            }
                            if suggestion.isPrivate {
                                Label("Private", systemImage: "lock.fill")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Text(suggestion.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(FamiliarLinkedText.attributed(suggestion.summary))
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.82))
                        .tint(accentColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                Menu {
                    Button {
                        onSnooze(3)
                    } label: {
                        Label("Snooze 3 hours", systemImage: "clock")
                    }
                    Button {
                        onSnooze(18)
                    } label: {
                        Label("Snooze until tomorrow", systemImage: "sunrise")
                    }
                    Divider()
                    Button {
                        onDismiss(false)
                    } label: {
                        Label("Dismiss", systemImage: "xmark")
                    }
                    Button(role: .destructive) {
                        onDismiss(true)
                    } label: {
                        Label("Don't suggest this topic", systemImage: "bell.slash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Suggestion options")
            }

            if let why = suggestion.whyNow, !why.isEmpty {
                Text(FamiliarLinkedText.attributed(why))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .tint(accentColor)
            }

            HStack(spacing: 10) {
                Button(action: onAccept) {
                    Text(suggestion.action.label)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.borderedProminent)
                .tint(accentColor)
                .foregroundStyle(.black)

                Button {
                    onDismiss(false)
                } label: {
                    Text("Not now")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
                .tint(.white.opacity(0.85))
            }
        }
        .padding(15)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(
                            suggestion.isHighUrgency ? accentColor.opacity(0.45) : Color.white.opacity(0.10),
                            lineWidth: 1
                        )
                )
        )
        .accessibilityIdentifier("suggestion.card.\(suggestion.topicKey)")
    }
}

// MARK: - Space Tile

struct FamiliarSpaceTile: View {
    let space: CantripSpaceSummary
    let onOpen: () -> Void
    let onTogglePin: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    private var tint: Color {
        Color(hex: space.accent) ?? Color(red: 0.36, green: 0.65, blue: 1.0)
    }

    var body: some View {
        Button {
            guard CantripSwipeTaps.allowsTap() else { return }
            onOpen()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    Image(systemName: space.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(width: 38, height: 38)
                        .background(tint.opacity(0.18), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    Spacer()
                    HStack(spacing: 4) {
                        if space.isPrivate {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if space.pinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2)
                                .foregroundStyle(tint.opacity(0.9))
                        }
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .leading, spacing: 3) {
                    Text(space.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let subtitle = space.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if let updated = space.updatedAt {
                        Text(updated.formatted(.relative(presentation: .named)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.14), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onOpen) {
                Label("Open Space", systemImage: "arrow.up.forward.app")
            }
            Button(action: onEdit) {
                Label("Edit with Familiar", systemImage: "wand.and.stars")
            }
            Button(action: onTogglePin) {
                Label(space.pinned ? "Unpin" : "Pin to Today", systemImage: space.pinned ? "pin.slash" : "pin")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Delete Space", systemImage: "trash")
            }
        }
        .accessibilityIdentifier("space.tile.\(space.id)")
    }
}
