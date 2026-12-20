import SwiftUI

/// The 3D inside of a group chat's building: its members sit around the table and the newest
/// speaker gestures. Shown beside the chat on the unfolded Duo, above it on iPhone.
struct IslandRoomPanel: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let roomID: String
    let isVisible: Bool
    @ObservedObject private var looks = IslandLookStore.shared
    @AppStorage(CantripMascotName.storageKey) private var storedPipName = ""
    @AppStorage(CantripMascotOutfit.storageKey) private var pipOutfit = CantripMascotOutfit.dinoHoodie.rawValue
    @Environment(\.scenePhase) private var scenePhase
    @State private var hudFrames: [String: CGRect] = [:]
    @AppStorage(IslandTheme.storageKey) private var themeRaw = IslandTheme.village.rawValue

    private var pipName: String { CantripMascotName.display(storedPipName) }

    var body: some View {
        _ = looks.revision
        let residents = looks.residents(agents: remote.agents, pipName: pipName, pipOutfit: pipOutfit)
        let theme = IslandTheme(rawValue: themeRaw) ?? .village
        let town = IslandLookStore.town(rooms: remote.familiarTeamRooms, residents: residents, pipName: pipName, theme: theme)
        let room = remote.familiarTeamRooms.first { $0.id == roomID }
        return Group {
            if let venue = town.venues.first(where: { $0.id == roomID }), let room {
                let members = residents.filter { $0.isPip || venue.memberAgentIDs.contains($0.id) }
                let last = room.messages.last.map { (id: $0.id, speakerID: $0.senderAgentID) }
                // The sign sits on the floor edge (bottom-left), clear of the seated guests' name tags.
                ZStack(alignment: .bottomLeading) {
                    IslandRenderContainer(
                        residents: residents, isVisible: isVisible && scenePhase == .active,
                        clockOverride: IslandSky.overrideDate(UserDefaults.standard.string(forKey: "FamiliarIslandTime"), now: Date()),
                        venues: town.venues, level: town.progress.level,
                        interior: (venue, members), lastMessage: last,
                        avoidRects: Array(hudFrames.values), theme: theme
                    ) { _, _ in }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("island.room")

                    VStack(alignment: .leading, spacing: 2) {
                        Text(venue.name)
                            .font(.system(.headline, design: .rounded).weight(.bold))
                            .foregroundStyle(IslandHUDStyle.ink)
                        Text("\(venue.memberCount) member\(venue.memberCount == 1 ? "" : "s") · \(venue.messageCount) message\(venue.messageCount == 1 ? "" : "s")")
                            .font(.system(.caption, design: .rounded).weight(.semibold))
                            .foregroundStyle(IslandHUDStyle.inkSoft)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .islandStitched()
                    .islandHUDFrame("sign", into: $hudFrames)
                    .padding(10)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("island.room.sign")
                }
                .coordinateSpace(.named(IslandHUDFrameKey.space))
            } else {
                Text(room?.isDirectMessage == true ? "One-to-one chats don't have a building." : "This chat isn't on the island yet.")
                    .font(.system(.subheadline, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
