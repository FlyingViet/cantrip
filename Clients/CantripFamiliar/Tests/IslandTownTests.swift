import XCTest
@testable import Hermes

final class IslandTownTests: XCTestCase {
    private func room(_ id: String, members: [String], messages: Int, dm: Bool = false) -> IslandTown.Room {
        IslandTown.Room(id: id, name: "Room \(id)", memberAgentIDs: members, isDirectMessage: dm, messageCount: messages)
    }

    func testLevelComesFromMessageTotals() {
        XCTAssertEqual(IslandTown.progress(messages: 0).level, 1)
        XCTAssertEqual(IslandTown.progress(messages: 0).toNext, 10)
        XCTAssertEqual(IslandTown.progress(messages: 9).level, 1)
        let two = IslandTown.progress(messages: 22)
        XCTAssertEqual(two.level, 2)
        XCTAssertEqual(two.toNext, 8)
        XCTAssertEqual(two.fraction, 12.0 / 20.0, accuracy: 0.0001)
        let top = IslandTown.progress(messages: 10_000)
        XCTAssertEqual(top.level, IslandTown.levelThresholds.count + 1)
        XCTAssertNil(top.toNext)
        XCTAssertEqual(top.fraction, 1)
    }

    func testOnlyGroupChatsBecomeBuildingsOnTheLotThatSuitsTheirLead() {
        let bots = [IslandTown.Bot(id: "a", name: "Ledger", preset: "penny"),
                    IslandTown.Bot(id: "b", name: "Tinker", preset: "bolt")]
        let venues = IslandTown.venues(rooms: [room("dm", members: ["a"], messages: 50, dm: true),
                                               room("money", members: ["a", "b"], messages: 20),
                                               room("fix", members: ["b"], messages: 2)],
                                       villagers: bots, pipName: "Pip")
        XCTAssertEqual(venues.map(\.id), ["money", "fix"], "1:1 chats stay off the island")
        XCTAssertEqual(venues[0].kind, .countingHouse)
        XCTAssertEqual(IslandTown.lots[venues[0].lot].suits, .countingHouse)
        XCTAssertEqual(venues[0].memberCount, 2)
        XCTAssertTrue(venues[0].isBuilt)
        XCTAssertEqual(venues[1].kind, .workshop)
        XCTAssertFalse(venues[1].isBuilt, "Under 5 messages it's still a building site")
        XCTAssertEqual(venues[1].percentBuilt, 40)
        XCTAssertEqual(Set(venues.map(\.lot)).count, venues.count, "No two buildings share a lot")
    }

    func testPlaceNamesFollowRenames() {
        let room = room("money", members: ["a"], messages: 20)
        let before = IslandTown.venues(rooms: [room], villagers: [.init(id: "a", name: "Ledger", preset: "penny")], pipName: "Pip")
        let after = IslandTown.venues(rooms: [room], villagers: [.init(id: "a", name: "Coinsworth", preset: "penny")], pipName: "Pip")
        XCTAssertEqual(before[0].name, "Ledger's Counting House")
        XCTAssertEqual(after[0].name, "Coinsworth's Counting House")
        XCTAssertEqual(before[0].template, after[0].template, "The stored template stays the same; only the name fills in")
        XCTAssertEqual(before[0].lot, after[0].lot, "Renaming doesn't move the building")
    }

    func testRoomWithoutVillagersIsLedByPip() {
        let venues = IslandTown.venues(rooms: [room("r", members: [], messages: 0)], villagers: [], pipName: "Pip")
        XCTAssertEqual(venues.first?.name, "Pip's Clubhouse")
        XCTAssertEqual(venues.first?.memberCount, 0)
    }

    func testOpenLotsGrowWithLevel() {
        XCTAssertEqual(IslandTown.openLots(level: 1), 2)
        XCTAssertEqual(IslandTown.openLots(level: 3), 4)
        XCTAssertEqual(IslandTown.openLots(level: 99), IslandTown.lots.count)
    }

    func testTeamRoomTotalNeverUndercountsStoredMessages() throws {
        let json = #"{"id":"r","name":"R","subtitle":"","icon":"","accent":"","memberAgentIDs":[],"speakingAgentIDs":[],"mutedAgentIDs":[],"isDirectMessage":false,"maxHops":2,"messages":[]}"#
        var model = try JSONDecoder().decode(FamiliarTeamRoomModel.self, from: Data(json.utf8))
        XCTAssertEqual(model.totalMessages, 0, "Older Macs without a running count fall back to stored messages")
        model.messageTotal = 140
        XCTAssertEqual(model.totalMessages, 140, "The Mac's running count survives the 120-message trim")
    }

    // MARK: themes

    func testSwitchingThemeKeepsLevelBuildingsAndLots() {
        let bots = [IslandTown.Bot(id: "a", name: "Ledger", preset: "penny"), IslandTown.Bot(id: "b", name: "Tinker", preset: "bolt")]
        let rooms = [room("money", members: ["a", "b"], messages: 20), room("fix", members: ["b"], messages: 2)]
        let village = IslandTown.venues(rooms: rooms, villagers: bots, pipName: "Pip", theme: .village)
        let fest = IslandTown.venues(rooms: rooms, villagers: bots, pipName: "Pip", theme: .fest)
        XCTAssertEqual(village.map(\.id), fest.map(\.id))
        XCTAssertEqual(village.map(\.lot), fest.map(\.lot), "Buildings keep their lots")
        XCTAssertEqual(village.map(\.isBuilt), fest.map(\.isBuilt))
        XCTAssertEqual(village.map(\.memberCount), fest.map(\.memberCount))
        // The level is computed from messages only; the theme is not an input.
        let total = rooms.reduce(0) { $0 + $1.messageCount }
        XCTAssertEqual(IslandTown.progress(messages: total).level, 2)
        XCTAssertEqual(village.map(\.name), ["Ledger's Counting House", "Tinker's Workshop"])
        XCTAssertEqual(fest.map(\.name), ["Ledger's Token Booth", "Tinker's Bunker"])
    }

    func testFestNamesFollowRenamesToo() {
        let r = room("trip", members: ["a"], messages: 9)
        let before = IslandTown.venues(rooms: [r], villagers: [.init(id: "a", name: "Wayfarer", preset: "atlas")], pipName: "Pip", theme: .fest)
        let after = IslandTown.venues(rooms: [r], villagers: [.init(id: "a", name: "Compass", preset: "atlas")], pipName: "Pip", theme: .fest)
        XCTAssertEqual(before.first?.name, "Camp Wayfarer")
        XCTAssertEqual(after.first?.name, "Camp Compass")
        XCTAssertEqual(IslandTheme.fest.islandName(pip: "Pip"), "Pip’s Fest")
        XCTAssertEqual(IslandTheme.village.islandName(pip: "Nova"), "Nova’s Isle")
    }

    func testEveryKindHasAFestName() {
        for kind in IslandVenueKind.allCases {
            let name = IslandTown.fill(kind.template(.fest).replacingOccurrences(of: "{lead}", with: "{x}"), names: ["x": "Bo"])
            XCTAssertTrue(name.contains("Bo"), "\(kind) → \(name)")
            XCTAssertFalse(name.contains("{"), "\(kind) → \(name)")
        }
    }

    func testQuietHoursRunFromTenPMToEightAM() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        func at(_ h: Int, _ m: Int = 0) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: h, minute: m))! }
        XCTAssertFalse(IslandTheme.isQuietHours(at(13), calendar: cal))
        XCTAssertFalse(IslandTheme.isQuietHours(at(21, 59), calendar: cal))
        XCTAssertTrue(IslandTheme.isQuietHours(at(22), calendar: cal))
        XCTAssertTrue(IslandTheme.isQuietHours(at(23), calendar: cal))
        XCTAssertTrue(IslandTheme.isQuietHours(at(3), calendar: cal))
        XCTAssertTrue(IslandTheme.isQuietHours(at(7, 59), calendar: cal))
        XCTAssertFalse(IslandTheme.isQuietHours(at(8), calendar: cal))
    }
}
