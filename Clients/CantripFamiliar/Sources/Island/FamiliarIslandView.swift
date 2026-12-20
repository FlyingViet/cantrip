import SwiftUI

/// Per-bot villager looks and nicknames, stored on this device. A bot without a saved look gets the
/// cast look that matches its role, or a generated one (stable per bot) that the owner can edit.
@MainActor
final class IslandLookStore: ObservableObject {
    static let shared = IslandLookStore()
    private let defaults: UserDefaults
    @Published private(set) var revision = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(_ id: String) -> String { "familiar.island.look.\(id)" }

    func savedLook(_ id: String) -> IslandVillagerLook? {
        guard let data = defaults.data(forKey: key(id)) else { return nil }
        return try? JSONDecoder().decode(IslandVillagerLook.self, from: data)
    }

    func save(_ look: IslandVillagerLook, for id: String) {
        defaults.set(try? JSONEncoder().encode(look), forKey: key(id))
        revision += 1
    }

    func reset(_ id: String) {
        defaults.removeObject(forKey: key(id))
        revision += 1
    }

    /// Residents for the island: Pip first, then the bots shown in Familiar's bot switcher.
    func residents(agents: [CantripSpecialistAgent], pipName: String, pipOutfit: String) -> [IslandResident] {
        var pip = savedLook("pip") ?? IslandCast.presets["pip"]!
        if savedLook("pip") == nil {
            pip.hood = ["starryPlush": "starry", "pandaKitty": "panda"][pipOutfit] ?? "dino"
        }
        var out = [IslandResident(id: "pip", agentID: nil, name: pipName, look: pip)]
        var used = Set<String>()
        for agent in IslandLookStore.villagers(agents) {
            let look: IslandVillagerLook
            var role: String?
            if let preset = IslandCast.matchedPreset(name: agent.name, subtitle: agent.subtitle), !used.contains(preset) {
                used.insert(preset)
                role = preset
            }
            if let saved = savedLook(agent.id) {
                look = saved
            } else if let role {
                look = IslandCast.presets[role]!
            } else {
                look = IslandCast.generatedLook(seed: agent.id)
            }
            out.append(IslandResident(id: agent.id, agentID: agent.id, name: agent.name, look: look, preset: role))
        }
        return out
    }

    /// Buildings for the real group chats, and the island level from their message counts.
    static func town(rooms: [FamiliarTeamRoomModel], residents: [IslandResident], pipName: String, theme: IslandTheme = .village)
        -> (venues: [IslandVenue], progress: IslandTown.Progress) {
        let bots = residents.filter { !$0.isPip }.map { IslandTown.Bot(id: $0.id, name: $0.name, preset: $0.preset) }
        let groups = rooms.map {
            IslandTown.Room(id: $0.id, name: $0.name, memberAgentIDs: $0.memberAgentIDs,
                            isDirectMessage: $0.isDirectMessage, messageCount: $0.totalMessages)
        }
        let progress = IslandTown.progress(messages: rooms.reduce(0) { $0 + $1.totalMessages })
        return (IslandTown.venues(rooms: groups, villagers: bots, pipName: pipName, theme: theme), progress)
    }

    /// Same set as the bot switcher (coding consultants stay in Cantrip).
    static func villagers(_ agents: [CantripSpecialistAgent]) -> [CantripSpecialistAgent] {
        agents.filter { !$0.canAccessCodingProjects }
    }
}

/// Familiar's home screen: a cozy 3D island where Pip and the owner's bots live.
struct FamiliarIslandView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isVisible: Bool
    @ObservedObject private var looks = IslandLookStore.shared
    @AppStorage(CantripMascotName.storageKey) private var storedPipName = ""
    @AppStorage(CantripMascotOutfit.storageKey) private var pipOutfit = CantripMascotOutfit.dinoHoodie.rawValue
    @State private var now = Date()
    @State private var editing: IslandResident?
    @State private var hudWidth: CGFloat = 400
    @State private var hudFrames: [String: CGRect] = [:]
    @State private var showingSettings = false
    @AppStorage(IslandTheme.storageKey) private var themeRaw = IslandTheme.village.rawValue
    private var theme: IslandTheme { IslandTheme(rawValue: themeRaw) ?? .village }
    @Environment(\.scenePhase) private var scenePhase

    private var pipName: String { CantripMascotName.display(storedPipName) }

    /// QA/screenshot override: `-FamiliarIslandTime HH:mm`.
    private var clockOverride: Date? {
        IslandSky.overrideDate(UserDefaults.standard.string(forKey: "FamiliarIslandTime"), now: now)
    }

    private var residents: [IslandResident] {
        _ = looks.revision
        return looks.residents(agents: remote.agents, pipName: pipName, pipOutfit: pipOutfit)
    }

    var body: some View {
        let shownDate = clockOverride ?? now
        let sun = IslandSky.state(at: shownDate, place: IslandSceneHolder.shared.location.place)
        let people = residents
        let town = IslandLookStore.town(rooms: remote.familiarTeamRooms, residents: people, pipName: pipName, theme: theme)
        ZStack(alignment: .topLeading) {
            IslandRenderContainer(residents: people, isVisible: isVisible && scenePhase == .active,
                                  clockOverride: clockOverride, venues: town.venues, level: town.progress.level,
                                  onOpenVenue: { store.openRoomFromIsland($0) },
                                  onOpenPlot: { store.openNewRoomFromIsland() },
                                  avoidRects: hudFrames.values.sorted { $0.minY < $1.minY }, theme: theme) { resident, voice in
                store.openFromIsland(agentID: resident.agentID, voice: voice)
            }
            .ignoresSafeArea(edges: .bottom)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("island.view")

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    IslandStatusCard(title: theme.islandName(pip: pipName), date: shownDate, sun: sun) {
                        showingSettings = true
                    }
                    IslandLevelCard(progress: town.progress, buildings: town.venues.count)
                }
                .islandHUDFrame("status", into: $hudFrames)
                .padding(.leading, 12)
                .padding(.top, 10)
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 10) {
                    IslandRoster(residents: residents) { r in
                        store.openFromIsland(agentID: r.agentID)
                    } onEdit: { r in
                        editing = r
                    }
                    .islandHUDFrame("roster", into: $hudFrames)
                    Spacer(minLength: 0)
                    IslandTalkCard(name: pipName, night: sun.palette.phase == .night, compact: hudWidth < 560) {
                        store.openFromIsland(agentID: nil)
                    } onVoice: {
                        store.openFromIsland(agentID: nil, voice: true)
                    }
                    .islandHUDFrame("talk", into: $hudFrames)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .coordinateSpace(.named(IslandHUDFrameKey.space))
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { hudWidth = $0 }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { date in
            if isVisible { now = date }
        }
        .onAppear {
            now = Date()
            IslandSceneHolder.shared.location.refresh()
        }
        .sheet(isPresented: $showingSettings) {
            IslandSettingsSheet(themeRaw: $themeRaw, progress: town.progress, pipName: pipName,
                                remote: remote, residents: people)
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $editing) { r in
            IslandLookEditor(resident: r) { look in
                looks.save(look, for: r.id)
            } onReset: {
                looks.reset(r.id)
            }
            .presentationDetents([.medium, .large])
        }
    }
}

// MARK: - HUD pieces (stitched paper, warm brown type)

enum IslandHUDStyle {
    static let paper = Color(red: 1, green: 0.976, blue: 0.94)
    static let ink = Color(red: 0.42, green: 0.29, blue: 0.18)
    static let inkSoft = Color(red: 0.63, green: 0.5, blue: 0.38)
    static let leaf = Color(red: 0.42, green: 0.78, blue: 0.4)
}

private struct StitchedCard: ViewModifier {
    var fill: Color = IslandHUDStyle.paper
    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .foregroundStyle(IslandHUDStyle.inkSoft.opacity(0.35))
                    .padding(5)
            )
            .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
    }
}

enum IslandHUDFrameKey { static let space = "island.hud" }

extension View {
    /// Reports this HUD card's frame so the island's floating tags steer around it.
    func islandHUDFrame(_ key: String, into frames: Binding<[String: CGRect]>) -> some View {
        onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(IslandHUDFrameKey.space)) }) { rect in
            frames.wrappedValue[key] = rect
        }
    }

    func islandStitched(fill: Color = IslandHUDStyle.paper) -> some View { modifier(StitchedCard(fill: fill)) }
}

struct IslandStatusCard: View {
    let title: String
    let date: Date
    let sun: IslandSunState
    var onSettings: (() -> Void)? = nil

    private var subtitle: String {
        let day = date.formatted(.dateTime.weekday(.abbreviated))
        let time = date.formatted(date: .omitted, time: .shortened)
        let icon = sun.palette.phase == .night ? "☾" : "☀︎"
        var parts = ["\(day) \(time) \(icon)"]
        if sun.elevation > -0.833, let set = sun.sunset, set > date {
            parts.append("sunset \(set.formatted(date: .omitted, time: .shortened))")
        } else if let rise = sun.sunrise {
            parts.append(rise > date ? "sunrise \(rise.formatted(date: .omitted, time: .shortened))" : "lights on")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(.title3, design: .rounded).weight(.bold))
                    .foregroundStyle(IslandHUDStyle.ink)
                Text(subtitle)
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .foregroundStyle(IslandHUDStyle.inkSoft)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("island.status")
            if let onSettings {
                Button(action: onSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(.body, design: .rounded).weight(.semibold))
                        .foregroundStyle(IslandHUDStyle.inkSoft)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -8)
                .padding(.vertical, -8)
                .accessibilityLabel("Island settings")
                .accessibilityIdentifier("island.settings")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .islandStitched()
    }
}

/// Island settings: the art theme, who may get your attention, and Pip's round-ups.
struct IslandSettingsSheet: View {
    @Binding var themeRaw: String
    let progress: IslandTown.Progress
    let pipName: String
    let remote: CantripRemoteModel
    let residents: [IslandResident]
    @StateObject private var roundUps = IslandRoundUpsModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(IslandTheme.allCases) { theme in
                        Button {
                            themeRaw = theme.rawValue
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: theme.rawValue == themeRaw ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(theme.rawValue == themeRaw ? IslandHUDStyle.leaf : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(theme == .fest ? "\(pipName)’s Fest" : theme.title)
                                        .font(.system(.headline, design: .rounded))
                                        .foregroundStyle(.primary)
                                    Text(theme.blurb)
                                        .font(.system(.subheadline, design: .rounded))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(theme.rawValue == themeRaw ? .isSelected : [])
                        .accessibilityIdentifier("island.theme.\(theme.rawValue)")
                    }
                } header: {
                    Text("Theme")
                } footer: {
                    Text("Both themes show the same bots, group chats and level (now Level \(progress.level), \(progress.messages) messages). Only the art changes.")
                }
                IslandRoundUpsSection(model: roundUps, remote: remote, residents: residents, pipName: pipName)
            }
            .task { await roundUps.load(remote) }
            .navigationTitle("Island")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("island.settings.done")
                }
            }
        }
    }
}

/// Island level from real group-chat use, with where the number comes from.
struct IslandLevelCard: View {
    let progress: IslandTown.Progress
    let buildings: Int

    private var headline: String {
        "Level \(progress.level) · \(progress.messages) message\(progress.messages == 1 ? "" : "s")"
    }

    private var detail: String {
        if buildings == 0 { return "No group chats yet. Start one and it becomes a building." }
        if let more = progress.toNext { return "\(more) more to level \(progress.level + 1)" }
        return "Top level reached"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(headline)
                .font(.system(.subheadline, design: .rounded).weight(.bold))
                .foregroundStyle(IslandHUDStyle.ink)
            ProgressView(value: progress.fraction)
                .tint(IslandHUDStyle.leaf)
                .frame(width: 150)
            Text(detail)
                .font(.system(.caption, design: .rounded).weight(.semibold))
                .foregroundStyle(IslandHUDStyle.inkSoft)
            Text("From \(IslandTown.dataSource)")
                .font(.system(.caption2, design: .rounded))
                .foregroundStyle(IslandHUDStyle.inkSoft.opacity(0.85))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .islandStitched()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("island.level")
    }
}

struct IslandRoster: View {
    let residents: [IslandResident]
    let onOpen: (IslandResident) -> Void
    let onEdit: (IslandResident) -> Void

    var body: some View {
        // Hug the chips when they fit; scroll only when the roster is wider than the space.
        ViewThatFits(in: .horizontal) {
            chips.islandStitched()
            ScrollView(.horizontal, showsIndicators: false) { chips }
                .frame(maxWidth: 420)
                .islandStitched()
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(residents) { r in
                Button { onOpen(r) } label: {
                    IslandRosterChip(resident: r)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Open chat", systemImage: "bubble.left") { onOpen(r) }
                    Button("Edit look", systemImage: "tshirt") { onEdit(r) }
                }
                .accessibilityLabel("\(r.name). Opens chat.")
                .accessibilityIdentifier("island.roster.\(r.agentID ?? "pip")")
            }
        }
        .padding(8)
    }
}

/// Flat portrait: fur colour face with the outfit colour as a collar; enough to tell bots apart.
struct IslandRosterChip: View {
    let resident: IslandResident

    var body: some View {
        let look = resident.look
        let face = Color(UIColor(islandHex: look.hood.flatMap { IslandHood.all[$0]?.main } ?? look.fur))
        let collar = Color(UIColor(islandHex: look.topC ?? look.fur))
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(red: 0.86, green: 0.93, blue: 1))
            VStack(spacing: 0) {
                Circle().fill(face).frame(width: 26, height: 26)
                    .overlay(HStack(spacing: 6) { Circle().frame(width: 4, height: 5); Circle().frame(width: 4, height: 5) }.foregroundStyle(.black.opacity(0.75)))
                RoundedRectangle(cornerRadius: 5).fill(collar).frame(width: 22, height: 10)
            }
        }
        .frame(width: 40, height: 44)
        .overlay(alignment: .bottom) {
            Text(resident.name.split(separator: " ").first.map(String.init) ?? resident.name)
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .lineLimit(1)
                .foregroundStyle(IslandHUDStyle.ink)
                .padding(.horizontal, 2)
                .background(IslandHUDStyle.paper.opacity(0.9), in: Capsule())
                .offset(y: 5)
        }
    }
}

struct IslandTalkCard: View {
    let name: String
    let night: Bool
    var compact = false
    let onChat: () -> Void
    let onVoice: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onChat) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Talk to \(name)")
                        .font(.system(.headline, design: .rounded).weight(.bold))
                    if !compact {
                        Text("Tap \(name) or a bot anytime")
                            .font(.system(.caption, design: .rounded).weight(.semibold))
                            .opacity(0.85)
                    }
                }
                .foregroundStyle(.white)
                .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("island.talk")
            Button(action: onVoice) {
                Image(systemName: "mic.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(IslandHUDStyle.ink)
                    .frame(width: 44, height: 44)
                    .background(.white, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Voice chat with \(name)")
            .accessibilityIdentifier("island.voice")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .islandStitched(fill: IslandHUDStyle.leaf)
    }
}

/// Edit a villager's look (stored on this device).
struct IslandLookEditor: View {
    let resident: IslandResident
    let onSave: (IslandVillagerLook) -> Void
    let onReset: () -> Void
    @State private var look: IslandVillagerLook
    @Environment(\.dismiss) private var dismiss

    init(resident: IslandResident, onSave: @escaping (IslandVillagerLook) -> Void, onReset: @escaping () -> Void) {
        self.resident = resident
        self.onSave = onSave
        self.onReset = onReset
        _look = State(initialValue: resident.look)
    }

    private func optional(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "none" }, set: { value.wrappedValue = $0 == "none" ? nil : $0 })
    }

    var body: some View {
        NavigationStack {
            Form {
                if !resident.isPip {
                    Picker("Animal", selection: $look.species) {
                        ForEach(IslandVillagerLook.species, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                Picker("Hood", selection: optional($look.hood)) {
                    ForEach(IslandVillagerLook.hoods, id: \.self) { Text($0 == "none" ? "None" : IslandHood.all[$0]?.label ?? $0).tag($0) }
                }
                if !resident.isPip {
                    colorRow("Fur", $look.fur, IslandVillagerLook.furPalette)
                    Picker("Top", selection: optional($look.top)) {
                        ForEach(["none"] + IslandVillagerLook.tops, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    colorRow("Top colour", Binding(get: { look.topC ?? 0xF2EFE6 }, set: { look.topC = $0 }), IslandVillagerLook.clothPalette)
                    Picker("Hat", selection: optional($look.hat)) {
                        ForEach(IslandVillagerLook.hats, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                    Picker("Accessory", selection: optional($look.acc)) {
                        ForEach(IslandVillagerLook.accessories, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                Section {
                    Button("Use the suggested look", role: .destructive) { onReset(); dismiss() }
                }
            }
            .navigationTitle(resident.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(look); dismiss() }
                        .accessibilityIdentifier("island.look.save")
                }
            }
        }
    }

    private func colorRow(_ title: String, _ value: Binding<UInt32>, _ palette: [UInt32]) -> some View {
        VStack(alignment: .leading) {
            Text(title)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(palette, id: \.self) { c in
                        Button { value.wrappedValue = c } label: {
                            Circle().fill(Color(UIColor(islandHex: c))).frame(width: 30, height: 30)
                                .overlay(Circle().strokeBorder(Color.primary, lineWidth: value.wrappedValue == c ? 3 : 0))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(format: "#%06X", c))
                    }
                }
            }
        }
    }
}
