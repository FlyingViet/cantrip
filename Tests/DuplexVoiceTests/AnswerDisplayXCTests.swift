import CoreLocation
import XCTest
@testable import Cantrip

/// A finished answer drawn beside a call from general blocks, whatever kind of answer it is.
final class AnswerDisplayXCTests: XCTestCase {
    /// A real answer about a weekend, as Cantrip Home wrote it.
    static let weekend = """
    Here are the best picks for Toronto this weekend. Times come from event listings, so check before you head out.

    **Saturday, December 26**
    - **[Distillery Winter Village](https://www.thedistillerywintervillage.com):** the big Christmas market in the Distillery District, open from 10 AM. Entry is $16 after 4 PM and free before; kids 9 and under are free.
    - **Boxing Day market at STACKT:** a free indoor makers market. I couldn't find its hours.

    **Sunday, December 27**
    - **[Polar Bear Skate at The Bentway](https://nowtoronto.com/news/toronto-bentway-polar-bear-skate-2026/):** people skate in their underwear under the Gardiner. It's free, starts around 1 PM, and you should arrive by noon.
    - **[The Nutcracker](https://nowtoronto.com/event/the-nutcracker-the-national-ballet-of-canada-2/):** the National Ballet at the Four Seasons Centre, at 1 PM and 5:30 PM.
    - **Toronto Marlies vs. Belleville Senators:** at Scotiabank Arena, from about $32. I couldn't find the start time.

    **Either day**
    - **[Cirque du Soleil's 'Twas the Night Before…](https://nowtoronto.com/event/twas-the-night-before-by-cirque-du-soleil-2026-27/):** at Meridian Hall. Its regular weekend shows are noon and 4 PM, plus 8 PM Saturday, but holiday-week times may differ.
    - **ROM for the Holidays:** dinosaur activities and live performances at the Royal Ontario Museum.

    There's more in this [December 25 to 27 weekend guide](https://onestowatch.com/live/toronto-christmas-weekend-events/) and this [Toronto in December list](https://www.todocanada.ca/toronto-events-december/).
    """

    static let map: PlaceCard = {
        func pin(_ id: String, _ name: String, _ latitude: Double, _ longitude: Double, _ category: String, _ symbol: String, _ address: String) -> PlacePin {
            PlacePin(id: id, name: name, latitude: latitude, longitude: longitude, category: category, address: address, symbol: symbol)
        }
        return PlaceCard(query: "", centerLatitude: 43.65260085, centerLongitude: -79.38294965, latitudeDelta: 0.0498, longitudeDelta: 0.0764, places: [
            pin("p1", "Distillery Winter Village", 43.6507724, -79.359795, "Christmas market", "cart.fill", "Distillery District, Toronto"),
            pin("p2", "STACKT Market", 43.6408955, -79.4017715, "Market", "cart.fill", "28 Bathurst St, Toronto"),
            pin("p3", "The Bentway", 43.6375104, -79.4061043, "Skating trail", "tree.fill", "250 Fort York Blvd, Toronto"),
            pin("p4", "Four Seasons Centre", 43.6507945, -79.3860721, "Ballet", "theatermasks.fill", "145 Queen St W, Toronto"),
            pin("p5", "Scotiabank Arena", 43.6434255, -79.379166, "Arena", "sportscourt.fill", "40 Bay St, Toronto"),
            pin("p6", "Meridian Hall", 43.646538, -79.376053, "Theatre", "theatermasks.fill", "1 Front St E, Toronto"),
            pin("p7", "Royal Ontario Museum", 43.6676913, -79.3947464, "Museum", "building.columns.fill", "100 Queen's Park, Toronto"),
        ], attribution: "Apple Maps · © OpenStreetMap")
    }()

    func testRecommendationsAreGroupedByDayWithTheirLinks() throws {
        let display = try XCTUnwrap(AnswerDisplay.compose(Self.weekend, id: "a", cards: [Self.map.document]))
        XCTAssertEqual(display.title, "Best picks for Toronto this weekend")
        XCTAssertEqual(display.blocks.first?.text, "Times come from event listings, so check before you head out.")
        let groups = display.blocks.filter { $0.type == "list" }
        XCTAssertEqual(groups.map(\.title), ["Saturday, December 26", "Sunday, December 27", "Either day", nil])
        XCTAssertEqual(groups.map(\.items.count), [2, 3, 2, 2])
        let market = groups[0].items[0]
        XCTAssertEqual(market.title, "Distillery Winter Village")
        XCTAssertEqual(market.link, "https://www.thedistillerywintervillage.com")
        XCTAssertEqual(market.detail, "The big Christmas market in the Distillery District, open from 10 AM. Entry is $16 after 4 PM and free before; kids 9 and under are free.")
        XCTAssertNil(groups[0].items[1].link)
        XCTAssertEqual(groups[1].items[2].title, "Toronto Marlies vs. Belleville Senators")
        XCTAssertEqual(groups[3].items.map(\.title), ["December 25 to 27 weekend guide", "Toronto in December list"])

        let json = display.json
        let card = try XCTUnwrap((json["cards"] as? [[String: Any]])?.first)
        XCTAssertEqual(((card["blocks"] as? [[String: Any]])?.first?["pins"] as? [Any])?.count, 7)
        XCTAssertFalse(display.blocks.map(\.plain).joined().contains("**"), "Markdown marks are never shown")
    }

    /// Every word and number on the screen is the answer's: composing adds nothing.
    func testADisplaySaysOnlyWhatTheAnswerSaid() throws {
        for answer in [Self.weekend, Self.comparison] {
            let display = try XCTUnwrap(AnswerDisplay.compose(answer, id: "a"))
            func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
            let said = Set(words(answer))
            let shown = words(([display.title] + display.blocks.map(\.plain)).joined(separator: " "))
            XCTAssertEqual(shown.filter { !said.contains($0) }, [])
            // And it leaves out nothing but the lead's "Here are the".
            let missing = words(answer.replacingOccurrences(of: #"\]\([^)]*\)"#, with: "]", options: .regularExpression)).filter { !shown.contains($0) }
            XCTAssertEqual(Set(missing).subtracting(["here", "are", "s"]), [])
        }
    }

    static let comparison = """
    Here's the ferry against the bridge.

    | | Ferry | Bridge |
    | --- | --- | --- |
    | Time | 35 min | 20 min |
    | Cost | $9.85 | $0 |

    **Why the ferry**
    - No parking to find
    - A view

    **Good to know**
    - **Last boat:** 11:15 PM
    - **Bikes:** allowed
    """

    /// No code anywhere knows about comparisons of two options: tables, lists and facts are enough.
    func testATwoOptionComparisonDrawsFromGeneralBlocks() throws {
        let display = try XCTUnwrap(AnswerDisplay.compose(Self.comparison, id: "c"))
        XCTAssertEqual(display.kind, AnswerDisplay.kind)
        XCTAssertEqual(display.title, "Ferry against the bridge")
        XCTAssertEqual(display.blocks.map(\.type), ["table", "list", "facts"])
        XCTAssertEqual(display.blocks[0].columns, ["", "Ferry", "Bridge"])
        XCTAssertEqual(display.blocks[0].rows, [["Time", "35 min", "20 min"], ["Cost", "$9.85", "$0"]])
        XCTAssertEqual(display.blocks[1].title, "Why the ferry")
        XCTAssertEqual(display.blocks[1].items.map(\.title), ["No parking to find", "A view"])
        XCTAssertEqual(display.blocks[2].items.map(\.trailing), ["11:15 PM", "Allowed"])
    }

    func testAMinusSignIsNotASeparator() throws {
        let display = try XCTUnwrap(AnswerDisplay.compose("""
        - **Low:** -5°C
        - **Change** - down 2%
        - **Balance:** -$40
        - **High** – 3°C
        """, id: "m"))
        XCTAssertEqual(display.blocks[0].type, "facts")
        XCTAssertEqual(display.blocks[0].items.map(\.trailing), ["-5°C", "Down 2%", "-$40", "3°C"])
    }

    func testStructureTheAnswerHasIsKept() throws {
        let display = try XCTUnwrap(AnswerDisplay.compose("""
        # Packing list
        Bring these:
        1. Coat
           - the warm one
        2. Boots

        ```places
        {"near":"Toronto","places":[{"name":"X"}]}
        ```
        ```
        track 9
        ```
        > Leave by 8.
        """, id: "p"))
        XCTAssertEqual(display.title, "Packing list")
        XCTAssertEqual(display.blocks.map(\.type), ["list", "text", "text"])
        XCTAssertEqual(display.blocks[0].title, "Bring these")
        XCTAssertEqual(display.blocks[0].items.map(\.title), ["1. Coat", "2. Boots"])
        XCTAssertEqual(display.blocks[0].items[0].detail, "• the warm one")
        XCTAssertEqual(display.blocks[1].text, "track 9")
        XCTAssertEqual(display.blocks[2].text, "Leave by 8.")
    }

    func testAShortAnswerIsOnlySaidAndPrivateLinksAreText() throws {
        XCTAssertNil(AnswerDisplay.compose("The order is ten minutes away.", id: "s"))
        XCTAssertNil(AnswerDisplay.compose("", id: "s"))
        XCTAssertNotNil(AnswerDisplay.compose("It's at the Bentway.", id: "s", cards: [Self.map.document]))
        let display = try XCTUnwrap(AnswerDisplay.compose("""
        - [NAS](http://nas.local/x)
        - [Router](http://127.0.0.1/)
        - [Script](javascript:alert)
        - [Page](https://example.com/a_b_(c)?q=1)
        """, id: "s"))
        XCTAssertEqual(display.blocks[0].items.map(\.link), [nil, nil, nil, "https://example.com/a_b_(c)?q=1"])
        XCTAssertEqual(display.blocks[0].items.first?.title, "NAS")
    }

    // MARK: What the voice brain writes itself

    private static let tool = #"{"results":[{"name":"Lantern walk","url":"https://example.com/lanterns","when":"6 PM","price":"$12"}]}"#

    private func draft(_ lines: [String], sources: [String]) throws -> (display: VoiceDisplay, places: PlaceBlockProposal?) {
        let session = VoiceDisplaySession()
        let reply = session.apply([.open("events | Tonight")] + lines.map { .line($0) } + [.close], sources: sources)
        return (try XCTUnwrap(session.current), reply.places?.proposal)
    }

    func testARowsLinkMustComeFromATool() throws {
        let lines = ["item: Lantern walk | $12 | 6 PM | https://example.com/lanterns", "item: Market | free | all day | https://example.com/lan"]
        let known = try draft(lines, sources: [Self.tool]).display.blocks[0].items
        XCTAssertEqual(known.map(\.link), ["https://example.com/lanterns", nil], "Part of an address isn't the address")
        XCTAssertEqual(known.map(\.title), ["Lantern walk", "Market"], "A row stays without its link")
        XCTAssertEqual(known.map(\.detail), ["6 PM", "all day"])
        XCTAssertEqual(try draft(lines, sources: []).display.blocks[0].items.map(\.link), [nil, nil], "No tool ran, so no address is known")
    }

    func testPlacesBecomeAMapRequestAndNoneIsLost() throws {
        let made = try draft(["map: Toronto, ON", "item: The Bentway | free", "place: The Bentway | The Bentway Toronto | park", "place: Meridian Hall"], sources: [])
        XCTAssertEqual(made.places, PlaceBlockProposal(near: "Toronto, ON", places: [
            .init(name: "The Bentway", query: "The Bentway Toronto", category: "park"), .init(name: "Meridian Hall")]))
        XCTAssertEqual(made.display.blocks.flatMap(\.items).map(\.title), ["The Bentway", "Meridian Hall"])
        XCTAssertNil(try draft(["item: Tea | $3"], sources: []).places)
    }

    // MARK: Cards in a chat reply

    private func proposal(_ json: String) throws -> ModelCards.Proposal { try XCTUnwrap(ModelCards.decode(json)) }

    func testACardThatNamesNoToolIsCheckedAgainstTheWholeTurn() throws {
        let ran = [ToolActivity(id: "a", title: "x", toolName: "web_search", state: .succeeded, input: nil, output: Self.tool, fileChanges: [])]
        let card = #"{"title":"Lanterns or a film","blocks":[{"type":"table","columns":[{"title":""},{"title":"Lanterns"},{"title":"Film"}],"tableRows":[{"cells":[{"text":"Cost"},{"text":"$12"},{"text":"$18"}]}]}]}"#
        let both = try proposal(card)
        XCTAssertNotNil(ModelCards.grounded(both, activities: ran, said: "Is the $18 film better than the lantern walk?"))
        XCTAssertNil(ModelCards.grounded(both, activities: ran, said: "Which is better?"), "$18 came from nowhere")
        XCTAssertNil(ModelCards.grounded(both, activities: [], said: "$12 or $18?"), "Nothing was looked up")
        let cited = try proposal(#"{"cite":{"tool":"other"},"# + card.dropFirst())
        XCTAssertNil(ModelCards.grounded(cited, activities: ran, said: "$18"), "A cited tool is the only one that counts")
        XCTAssertEqual(both.card.markdownText, """
        **Lanterns or a film**

        |  | Lanterns | Film |
        | --- | --- | --- |
        | Cost | $12 | $18 |
        """, "An unchecked card is still shown, as formatted text")
    }

    // MARK: Into Familiar's chat

    @MainActor
    func testACallsAnswerIsPostedWholeAndNeverToOrFromAPrivateChat() {
        let home = ChatSession(), familiar = ChatSession()
        var answer = ChatMessage(role: .assistant, text: Self.weekend)
        answer.placeCard = Self.map
        XCTAssertTrue(FamiliarCallAnswers.post([answer], from: home, into: familiar))
        XCTAssertEqual(familiar.messages.last?.text, Self.weekend)
        XCTAssertEqual(familiar.messages.last?.placeCard?.places.count, 7)
        XCTAssertEqual(familiar.messages.last?.role, .assistant)
        XCTAssertFalse(FamiliarCallAnswers.post([answer], from: familiar, into: familiar), "It's already there")
        home.isPrivate = true
        XCTAssertFalse(FamiliarCallAnswers.post([answer], from: home, into: familiar))
        home.isPrivate = false
        familiar.isPrivate = true
        XCTAssertFalse(FamiliarCallAnswers.post([answer], from: home, into: familiar))
        XCTAssertEqual(familiar.messages.count, 1)
    }

    /// The real hand-over: the question goes to Home, the words come back at once, the map when it is found,
    /// and the whole answer lands in Familiar's chat though the call ended first.
    @MainActor
    func testAHandedOverQuestionComesBackWithItsWordsThenItsMapAndReachesTheChat() async throws {
        let home = ChatSession(), familiar = ChatSession()
        let gateway = DuplexVoiceGateway.shared
        gateway.resetForTests()
        gateway.sessionProvider = { $0 == "familiar" ? familiar : home }
        DuplexHomeDelegationBridge.makeTurns = {
            let turns = VoiceTurns()
            turns.submit = { session, text in
                session.messages += [ChatMessage(role: .user, text: text), ChatMessage(role: .assistant, text: Self.weekend)]
            }
            return turns
        }
        defer {
            gateway.resetForTests()
            DuplexHomeDelegationBridge.makeTurns = { VoiceTurns() }
        }
        final class Seen: @unchecked Sendable { var answers: [DuplexHomeDelegationBridge.Answer] = []; var results: [[String: Any]] = [] }
        let seen = Seen()
        let bridge = DuplexHomeDelegationBridge()
        bridge.handle(.init(callID: "c1", prompt: "Things to do in Toronto", kind: "home", origin: "familiar"),
                      onAnswer: { answer in MainActor.assumeIsolated { seen.answers.append(answer) } },
                      emit: { event in MainActor.assumeIsolated { if event["type"] as? String == "delegate.result" { seen.results.append(event) } } })
        try await until { !seen.results.isEmpty }
        XCTAssertEqual(seen.answers.map(\.reply), [Self.weekend])
        XCTAssertEqual(seen.answers.first?.cards.count, 0)
        XCTAssertEqual(Set(try XCTUnwrap(seen.results.first).keys), ["type", "callId", "ok", "spoken", "summary"], "The raw answer isn't sent to the app")
        home.messages[1].placeCard = Self.map
        try await until { seen.answers.count == 2 }
        XCTAssertEqual(seen.answers.last?.cards.first?.type, "places")
        bridge.cancelAll()
        try await until { !familiar.messages.isEmpty }
        XCTAssertEqual(familiar.messages.map(\.text), [Self.weekend])
        XCTAssertEqual(familiar.messages.first?.placeCard?.places.count, 7)
    }

    @MainActor
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<100 where !done() { try await Task.sleep(for: .milliseconds(100)) } // check:allow-timer: bounds a test's wait
        XCTAssertTrue(done())
    }
}
