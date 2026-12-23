import SwiftUI

struct FamiliarCompanionAvatar: View {
    let agent: CantripSpecialistAgent?
    let size: CGFloat

    var body: some View {
        let spec = FamiliarMascotSpec.resolve(mascotID: agent?.mascotID, agentName: agent?.name, accentHex: agent?.accent)
        FamiliarMascotAvatar(mascotID: spec.id, accentHex: spec.accentHex, size: size)
            .accessibilityHidden(true)
    }
}

/// One header for every layout: Back at the top left while a section is open (compact layouts),
/// the section's name, then voice, refresh and settings.
struct FamiliarHeader: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.familiarMascotName) private var mascotName
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isTwoPane: Bool
    let showsInlineClockAndBattery: Bool

    private var openSection: FamiliarSection? { isTwoPane ? nil : store.section }

    private var title: String {
        if store.showingVoiceMode || openSection == .companion { return mascotName }
        return openSection?.title ?? "Familiar"
    }

    var body: some View {
        HStack(spacing: 6) {
            if store.showingVoiceMode {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingVoiceMode = false
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("End voice and go back")
                .accessibilityIdentifier("familiar.voice.close")
            } else if openSection != nil {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.section = nil
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Back")
                .accessibilityIdentifier("familiar.back")
            } else {
                FamiliarMascot(remote: remote, size: 32, isLive: false)
                    .padding(.leading, 8)
            }
            if showsInlineClockAndBattery {
                FamiliarClockAndBattery().padding(.trailing, 6)
            }
            Text(title)
                .font(FamiliarType.rounded(18, .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("familiar.header.title")
            Spacer(minLength: 0)
            if !store.showingVoiceMode, isTwoPane || openSection == .companion || openSection == nil {
                Button {
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Talk to \(mascotName)")
                .accessibilityIdentifier("familiar.voice")
            }
            if !store.showingVoiceMode, openSection != .companion {
                Button {
                    Task { await store.refreshAll(silent: false) }
                } label: {
                    Group {
                        if store.isRefreshing { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Refresh")
                .accessibilityIdentifier("familiar.refresh")
            }
            Button {
                store.showingSettings = true
            } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("familiar.settings")
        }
        .font(.body.weight(.medium))
        .dynamicTypeSize(...(showsInlineClockAndBattery ? DynamicTypeSize.xxxLarge : .accessibility5))
        .buttonStyle(.plain)
        .foregroundStyle(FamiliarPalette.of(colorScheme).ink)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.top.bar")
    }
}

/// iPhone and the folded Duo: the home screen, or one section at a time. The companion stays
/// mounted underneath so its scroll position and draft survive going back and forth.
struct FamiliarCompactPages: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel

    var body: some View {
        ZStack {
            FamiliarChatView(store: store, remote: remote)
                // During a call the edge swipe is the call's own.
                .cantripSpaceSwipeBack(isEnabled: store.section == .companion && !store.showingVoiceMode) { store.section = nil }
                .opacity(store.section == .companion ? 1 : 0)
                .allowsHitTesting(store.section == .companion)
                .accessibilityHidden(store.section != .companion)
            switch store.section {
            case nil:
                FamiliarHomeScreen(store: store, remote: remote)
                    .background(FamiliarDaylightSky())
            case .suggestions:
                page { FamiliarSuggestionsSection(store: store) }
            case .dashboard:
                page { FamiliarDashboardSection(store: store, remote: remote, showsWeek: false) }
            case .companion:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            content()
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
        }
        .refreshable { await store.refreshAll(silent: false) }
        .background(FamiliarDaylightSky())
        .cantripSpaceSwipeBack { store.section = nil }
    }
}

/// The iPhone home screen: a sentence about the day, then the three parts with what's waiting in each.
struct FamiliarHomeScreen: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.familiarMascotName) private var mascotName

    private var suggestionsLine: String {
        if let first = store.suggestions.first { return FamiliarRedaction.redact(first.title) }
        return store.scoutRunning ? "Looking for things worth doing…" : "Nothing waiting for approval"
    }

    private var dashboardLine: String {
        guard store.dashboardTasks != nil else { return store.dashboardError ?? "Reading your Mac…" }
        return FamiliarDashboard.statusLine(store.dashboardTiles)
    }

    private var companionLine: String {
        if remote.selectedSession?.isStreaming == true { return "Working on it…" }
        let last = remote.selectedSession?.transcript.last { $0.isAssistantReply }
        let text = last?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? "Talk or type to \(mascotName)" : FamiliarRedaction.preview(text)
    }

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                FamiliarDaylightSentence(next: store.nextWeekItem,
                                         waiting: store.suggestions.count, palette: p)
                    .padding(.top, 8)
                HStack(alignment: .top, spacing: 12) {
                    tile(.suggestions, title: "Needs a yes", value: "\(store.suggestions.count)", line: suggestionsLine, p)
                    tile(.dashboard, title: "Your day", value: nil, line: dashboardLine, p)
                }
                Button { open(.companion) } label: {
                    HStack(spacing: 14) {
                        FamiliarMascot(remote: remote, size: 64, isLive: !store.showingVoiceMode)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Talk to \(mascotName)").font(FamiliarType.rounded(18, .semibold)).foregroundStyle(p.ink)
                            Text(companionLine).font(FamiliarType.rounded(14)).foregroundStyle(p.secondary)
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        Spacer(minLength: 0)
                        chevron(p)
                    }
                    .familiarGlass()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("familiar.home.companion")
                FamiliarWeekAhead(store: store)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await store.refreshAll(silent: false) }
        .accessibilityIdentifier("familiar.home")
    }

    private func open(_ section: FamiliarSection) {
        guard CantripSwipeTaps.allowsTap() else { return }
        store.section = section
    }

    private func chevron(_ p: FamiliarPalette) -> some View {
        Image(systemName: "chevron.forward").font(.system(size: 13, weight: .semibold)).foregroundStyle(p.secondary)
            .accessibilityHidden(true)
    }

    private func tile(_ section: FamiliarSection, title: String, value: String?, line: String, _ p: FamiliarPalette) -> some View {
        Button { open(section) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    FamiliarGlyph(symbol: section.symbol, tint: p.accent)
                    Spacer()
                    chevron(p)
                }
                Text(title).font(FamiliarType.rounded(14, .semibold)).foregroundStyle(p.secondary)
                if let value { Text(value).font(FamiliarType.rounded(40, .semibold)).foregroundStyle(p.ink) }
                Text(line).font(FamiliarType.rounded(15, .medium)).foregroundStyle(p.ink)
                    .lineLimit(value == nil ? 5 : 3).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
            .familiarGlass()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("familiar.home.\(section.rawValue)")
    }
}

/// The header above the companion: its mascot, name and connection.
struct FamiliarCompanionBand: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.familiarMascotName) private var mascotName

    var body: some View {
        FamiliarPaneHeader(
            title: mascotName,
            subtitle: FamiliarChatPresentation.headerStatusSubtitle(
                session: remote.selectedSession, isConnected: remote.isConnected,
                serverName: remote.servers.selected?.name, connectionState: remote.connectionState)
        ) {
            FamiliarMascot(remote: remote, size: 38, isLive: store.isCompanionVisible && !store.showingVoiceMode)
        }
    }
}

/// The unfolded Duo: Suggestions and Dashboard left of the fold, the Companion right of it. Both
/// halves are built the same way (same inset from the screen edge and from the fold, a header of
/// the same height at the same top, the same bottom), so neither side looks heavier.
struct FamiliarTwoPane: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.colorScheme) private var colorScheme

    /// Space between each half's content and the screen edge or the fold.
    static let inset: CGFloat = 8

    /// Column widths: split at a vertical fold when the system reports one, else in half.
    static func columns(width: CGFloat, fold: CGRect?) -> (left: CGFloat, gap: CGFloat, right: CGFloat) {
        let split = FamiliarDuoLayoutMetrics.splitWidths(width: width, fold: fold)
        if split.gap > 0 { return split }
        let left = floor(width / 2)
        return (left, 0, width - left)
    }

    var body: some View {
        GeometryReader { geo in
            let split = Self.columns(width: geo.size.width, fold: FamiliarDivisionReader.activeFold(in: geo))
            let p = FamiliarPalette.of(colorScheme)
            HStack(spacing: split.gap) {
                VStack(spacing: 0) {
                    FamiliarPaneHeader(title: "Today", subtitle: Date().formatted(.dateTime.weekday(.wide).month(.wide).day())) {
                        FamiliarGlyph(symbol: "sun.max", tint: p.attention, size: 38)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            FamiliarSuggestionsSection(store: store)
                            FamiliarDashboardSection(store: store, remote: remote,
                                                     columns: split.left > 560 ? 3 : 2, showsSentence: false)
                                .padding(.top, 8)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                    }
                    .refreshable { await store.refreshAll(silent: false) }
                }
                .padding(.horizontal, Self.inset)
                .frame(width: split.left)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("familiar.duo.left")

                FamiliarChatView(store: store, remote: remote)
                    .padding(.horizontal, Self.inset)
                    .frame(width: split.right)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("familiar.duo.companion")
            }
            .overlay {
                // No hardware fold reported: a hairline marks the middle instead.
                if split.gap == 0 {
                    Rectangle().fill(p.rule).frame(width: 1).padding(.vertical, 12)
                        .position(x: split.left, y: geo.size.height / 2)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}
