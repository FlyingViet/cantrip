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
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isTwoPane: Bool
    let showsInlineClockAndBattery: Bool

    private var openSection: FamiliarSection? { isTwoPane ? nil : store.section }

    var body: some View {
        HStack(spacing: 6) {
            if openSection != nil {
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
                FamiliarCompanionAvatar(agent: nil, size: 28)
                    .padding(.leading, 8)
            }
            if showsInlineClockAndBattery {
                FamiliarClockAndBattery().padding(.trailing, 6)
            }
            Text(openSection?.title ?? "Familiar")
                .font(.headline)
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("familiar.header.title")
            Spacer(minLength: 0)
            if isTwoPane || openSection == .companion || openSection == nil {
                Button {
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Talk to Familiar")
                .accessibilityIdentifier("familiar.voice")
            }
            if openSection != .companion {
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
        .foregroundStyle(.primary)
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
                .opacity(store.section == .companion ? 1 : 0)
                .allowsHitTesting(store.section == .companion)
                .accessibilityHidden(store.section != .companion)
            switch store.section {
            case nil:
                FamiliarHomeScreen(store: store, remote: remote)
                    .background(Color(uiColor: .systemBackground))
            case .suggestions:
                page { FamiliarSuggestionsSection(store: store) }
            case .dashboard:
                page { FamiliarDashboardSection(store: store, remote: remote) }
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
        .background(Color(uiColor: .systemBackground))
        .cantripSpaceSwipeBack { store.section = nil }
    }
}

/// The iPhone home screen: the three parts, each with what's waiting in it.
struct FamiliarHomeScreen: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel

    private var suggestionsLine: String {
        switch store.suggestions.count {
        case 0: return store.scoutRunning ? "Looking for things worth doing…" : "Nothing waiting for approval"
        case 1: return "1 waiting for your approval"
        default: return "\(store.suggestions.count) waiting for your approval"
        }
    }

    private var dashboardLine: String {
        guard store.dashboardTasks != nil else { return store.dashboardError ?? "Reading your Mac…" }
        return FamiliarDashboard.statusLine(store.dashboardTiles)
    }

    private var companionLine: String {
        let last = remote.selectedSession?.transcript.last { $0.isAssistantReply }
        let text = last?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if remote.selectedSession?.isStreaming == true { return "Working on it…" }
        return text.isEmpty ? "Talk or type to Familiar" : FamiliarRedaction.preview(text)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                card(.suggestions, line: suggestionsLine,
                     preview: store.suggestions.first.map { FamiliarRedaction.redact($0.title) }, badge: store.suggestions.count)
                card(.dashboard, line: dashboardLine, preview: nil, badge: 0)
                card(.companion, line: companionLine, preview: nil, badge: 0)
            }
            .padding(16)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await store.refreshAll(silent: false) }
        .accessibilityIdentifier("familiar.home")
    }

    private func card(_ section: FamiliarSection, line: String, preview: String?, badge: Int) -> some View {
        Button {
            guard CantripSwipeTaps.allowsTap() else { return }
            store.section = section
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: section.symbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(section.title).font(.headline)
                        if badge > 0 {
                            Text("\(badge)")
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.25), in: Capsule())
                        }
                    }
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if let preview {
                        Text(preview)
                            .font(.footnote.weight(.medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 4)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("familiar.home.\(section.rawValue)")
    }
}

/// The unfolded Duo: Suggestions and Dashboard left of the fold, the Companion right of it.
struct FamiliarTwoPane: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel

    var body: some View {
        GeometryReader { geo in
            let split = FamiliarDuoLayoutMetrics.splitWidths(width: geo.size.width, fold: FamiliarDivisionReader.activeFold(in: geo))
            let leftWidth = split.gap > 0 ? split.left : floor(geo.size.width * 0.5)
            let rightWidth = split.gap > 0 ? split.right : geo.size.width - leftWidth
            HStack(spacing: split.gap) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        sectionTitle(.suggestions)
                        FamiliarSuggestionsSection(store: store)
                        sectionTitle(.dashboard).padding(.top, 6)
                        FamiliarDashboardSection(store: store, remote: remote, columns: leftWidth > 520 ? 3 : 2)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                .refreshable { await store.refreshAll(silent: false) }
                .frame(width: leftWidth)
                .accessibilityIdentifier("familiar.duo.left")

                VStack(spacing: 0) {
                    FamiliarChatView(store: store, remote: remote)
                }
                .background(Color(uiColor: .secondarySystemBackground).opacity(0.5),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding([.trailing, .bottom], 6)
                .frame(width: rightWidth)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("familiar.duo.companion")
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func sectionTitle(_ section: FamiliarSection) -> some View {
        Label(section.title, systemImage: section.symbol)
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}
