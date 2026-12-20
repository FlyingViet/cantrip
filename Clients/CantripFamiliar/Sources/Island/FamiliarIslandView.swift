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
            if let saved = savedLook(agent.id) {
                look = saved
            } else if let preset = IslandCast.matchedPreset(name: agent.name, subtitle: agent.subtitle), !used.contains(preset) {
                used.insert(preset)
                look = IslandCast.presets[preset]!
            } else {
                look = IslandCast.generatedLook(seed: agent.id)
            }
            out.append(IslandResident(id: agent.id, agentID: agent.id, name: agent.name, look: look))
        }
        return out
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
        ZStack(alignment: .topLeading) {
            IslandRenderContainer(residents: residents, isVisible: isVisible && scenePhase == .active,
                                  clockOverride: clockOverride) { resident, voice in
                store.openFromIsland(agentID: resident.agentID, voice: voice)
            }
            .ignoresSafeArea(edges: .bottom)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("island.view")

            VStack(alignment: .leading, spacing: 0) {
                IslandStatusCard(title: "\(pipName)’s Isle", date: shownDate, sun: sun)
                    .padding(.leading, 12)
                    .padding(.top, 10)
                Spacer(minLength: 0)
                HStack(alignment: .bottom, spacing: 10) {
                    IslandRoster(residents: residents) { r in
                        store.openFromIsland(agentID: r.agentID)
                    } onEdit: { r in
                        editing = r
                    }
                    Spacer(minLength: 0)
                    IslandTalkCard(name: pipName, night: sun.palette.phase == .night, compact: hudWidth < 560) {
                        store.openFromIsland(agentID: nil)
                    } onVoice: {
                        store.openFromIsland(agentID: nil, voice: true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { hudWidth = $0 }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { date in
            if isVisible { now = date }
        }
        .onAppear {
            now = Date()
            IslandSceneHolder.shared.location.refresh()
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

extension View {
    func islandStitched(fill: Color = IslandHUDStyle.paper) -> some View { modifier(StitchedCard(fill: fill)) }
}

struct IslandStatusCard: View {
    let title: String
    let date: Date
    let sun: IslandSunState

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
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(.title3, design: .rounded).weight(.bold))
                .foregroundStyle(IslandHUDStyle.ink)
            Text(subtitle)
                .font(.system(.footnote, design: .rounded).weight(.semibold))
                .foregroundStyle(IslandHUDStyle.inkSoft)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .islandStitched()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("island.status")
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
