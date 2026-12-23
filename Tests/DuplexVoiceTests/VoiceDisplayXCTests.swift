import Foundation
import Network
import XCTest
@testable import Cantrip

/// What a voice session puts on screen: the brain's tag, the step being followed, forecasts and timers.
final class VoiceDisplayXCTests: XCTestCase {
    static let recipe = """
    Here's a quick garlic butter pasta.
    [[SHOW: steps | Garlic butter pasta | Serves 2
    ingredient: Spaghetti | 200 g
    ingredient: Butter | 3 tbsp
    step: Boil the spaghetti in salted water. | 10 minutes | Pasta
    step: Melt the butter with the garlic.
    step: Toss together and serve.
    ]]
    """

    /// Feeds a reply through the stream parser in small chunks, as a model writes it.
    private func write(_ text: String, to session: VoiceDisplaySession, chunk: Int = 7, sources: [String] = [])
        -> (spoken: [String], frames: [[String: Any]]) {
        var parser = DuplexVoiceStreamParser()
        var spoken: [String] = []
        var frames: [[String: Any]] = []
        func take(_ output: DuplexVoiceStreamParser.Output) {
            spoken += output.sentences
            let reply = session.apply(output.displayEvents, sources: sources)
            frames += reply.frames
            if let words = reply.spoken { spoken.append(words) }
        }
        var rest = Substring(text)
        while !rest.isEmpty { take(parser.append(String(rest.prefix(chunk)))); rest = rest.dropFirst(chunk) }
        take(parser.finish())
        return (spoken, frames)
    }

    private func reply(_ session: VoiceDisplaySession, _ words: String, now: Date = Date()) throws -> VoiceDisplaySession.Reply {
        guard case .reply(let reply) = session.handle(words, now: now) else {
            XCTFail("\"\(words)\" wasn't answered by the host")
            return .init()
        }
        return reply
    }

    func testRecipeShowsStepsAndNextAndGoBackMoveTheHighlight() throws {
        let session = VoiceDisplaySession()
        let written = write(Self.recipe, to: session)

        // The frame is up before any line is written, and the tag is never spoken.
        let first = try XCTUnwrap(written.frames.first?["display"] as? [String: Any])
        XCTAssertEqual(first["title"] as? String, "Garlic butter pasta")
        XCTAssertEqual(first["complete"] as? Bool, false)
        XCTAssertEqual((first["blocks"] as? [Any])?.count, 0)
        XCTAssertEqual(written.spoken.first, "Here's a quick garlic butter pasta.")
        XCTAssertFalse(written.spoken.joined().contains("[["))
        XCTAssertFalse(written.spoken.joined().contains("ingredient"))
        XCTAssertTrue(written.spoken.contains { $0.hasPrefix("Step 1. Boil the spaghetti") }, "\(written.spoken)")

        let last = try XCTUnwrap(written.frames.last?["display"] as? [String: Any])
        XCTAssertEqual(last["complete"] as? Bool, true)
        XCTAssertEqual(last["step"] as? Int, 0)
        let display = try XCTUnwrap(session.current)
        XCTAssertEqual(display.steps.count, 3)
        XCTAssertEqual(display.steps[0].seconds, 600)
        XCTAssertEqual(display.blocks.first?.title, "Ingredients")
        XCTAssertEqual(display.blocks.first?.items.map(\.trailing), ["200 g", "3 tbsp"])

        // "Next" is a small state update, not a new display.
        let next = try reply(session, "Next.")
        XCTAssertEqual(next.frames.first?["type"] as? String, "display.state")
        XCTAssertEqual(next.frames.first?["step"] as? Int, 1)
        XCTAssertEqual(next.spoken, "Step 2. Melt the butter with the garlic.")
        XCTAssertEqual(session.current?.step, 1)

        XCTAssertEqual(try reply(session, "go back").frames.first?["step"] as? Int, 0)
        XCTAssertEqual(try reply(session, "What is step three?").frames.first?["step"] as? Int, 2)
        XCTAssertEqual(try reply(session, "Repeat that").frames.first?["step"] as? Int, 2)
        XCTAssertEqual(try reply(session, "next").spoken, "That was the last step.")
        XCTAssertEqual(try reply(session, "What's step 9?").spoken, "There are only 3 steps.")

        // A tap moves it too, and says nothing.
        session.clientMoved(to: 0, id: display.id)
        XCTAssertEqual(try reply(session, "next").frames.first?["step"] as? Int, 1)
    }

    func testRewritingTheSameRecipeKeepsItsPlace() throws {
        let session = VoiceDisplaySession()
        _ = write(Self.recipe, to: session)
        let id = session.current?.id
        _ = try reply(session, "next")
        let again = write(Self.recipe.replacingOccurrences(of: "200 g", with: "400 g"), to: session)
        XCTAssertEqual(session.current?.id, id)
        XCTAssertEqual(session.current?.step, 1)
        XCTAssertEqual(session.current?.blocks.first?.items.first?.trailing, "400 g")
        XCTAssertFalse(again.spoken.contains { $0.hasPrefix("Step 1") })
    }

    func testOnlyWholeCommandsSkipTheBrain() {
        let session = VoiceDisplaySession()
        _ = write(Self.recipe, to: session)
        for words in ["What can I use instead of butter?", "next time can we make it spicy", "how do I know when step one is done cooking",
                      "Tell me about the weather satellites", "what's the weather going to do to my flight", "remind me to call the dentist",
                      "time to go home", "is it a good time to visit Japan", "how much butter is left in the recipe"] {
            guard case .pass = session.handle(words) else { XCTFail("\(words) should reach the brain"); continue }
        }
        // Without steps on screen, "next" isn't a step command.
        guard case .pass = VoiceDisplaySession().handle("next") else { return XCTFail("next with nothing on screen") }
    }

    func testWeatherQuestions() {
        func parse(_ words: String) -> VoiceWeatherQuestion? { VoiceCommands.weather(words) }
        XCTAssertEqual(parse("What's the weather?"), .init(place: nil, when: .now))
        XCTAssertEqual(parse("What's the weather like today?"), .init(place: nil, when: .today))
        XCTAssertEqual(parse("Hey, what's the weather in Portland, Oregon tomorrow?"), .init(place: "Portland, Oregon", when: .tomorrow))
        XCTAssertEqual(parse("What's the weather in Portland, Oregon?"), .init(place: "Portland, Oregon", when: .now))
        XCTAssertEqual(parse("what's the weather in portland oregon"), .init(place: "Portland Oregon", when: .now))
        XCTAssertEqual(parse("What's the weather going to be like this week"), .init(place: nil, when: .week))
        XCTAssertEqual(parse("Will it rain tomorrow?"), .init(place: nil, when: .tomorrow, asksRain: true))
        XCTAssertEqual(parse("Do I need an umbrella today?"), .init(place: nil, when: .today, asksRain: true))
        XCTAssertEqual(parse("How's the weather on Friday"), .init(place: nil, when: .weekday(6)))
        XCTAssertEqual(parse("What's the forecast for Seattle"), .init(place: "Seattle", when: .now))
        XCTAssertNil(parse("what about tomorrow"))
        XCTAssertEqual(VoiceCommands.weather("What about tomorrow?", onScreen: true), .init(place: nil, when: .tomorrow))
        XCTAssertEqual(VoiceCommands.weather("And in Seattle?", onScreen: true), .init(place: "Seattle", when: .now))
    }

    func testASavedSpaceOpensByName() throws {
        let session = VoiceDisplaySession()
        session.spaces = [.init(id: "s1", name: "Apartments: city", subtitle: "Weekly"), .init(id: "s2", name: "Reading list", subtitle: nil)]
        guard case .reply(let reply) = session.handle("Open my apartments space") else { return XCTFail("a Space opens without the brain") }
        let display = try XCTUnwrap(reply.frames.first?["display"] as? [String: Any])
        XCTAssertEqual(display["spaceId"] as? String, "s1")
        XCTAssertEqual(display["kind"] as? String, "space")
        XCTAssertFalse((display["blocks"] as? [[String: Any]] ?? []).isEmpty, "an older app still shows something")
        guard case .pass = session.handle("Open the garage door") else { return XCTFail("anything else reaches the brain") }
    }

    static func forecast(now: Date) -> WeatherForecast {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = calendar.timeZone
        day.dateFormat = "yyyy-MM-dd"
        return WeatherForecast(
            timeZone: "UTC",
            current: .init(temperature: 57, feelsLike: 55, code: 3, isDay: true, precipitationChance: 12),
            hours: (1...14).map { .init(time: now.addingTimeInterval(Double($0) * 3_600), temperature: 50 + $0, code: 61, isDay: true, precipitationChance: 5 * $0) },
            days: (0..<10).map { .init(date: day.string(from: now.addingTimeInterval(Double($0) * 86_400)), high: 61 + $0, low: 43 + $0, code: 61, precipitationChance: 24 + 7 * $0) },
            fetchedAt: now
        )
    }

    func testWeatherDisplayAndSpeechUseExactlyTheToolsNumbers() throws {
        let now = Date()
        let card = Self.forecast(now: now).card(place: "Portland, OR", note: nil, unit: "F", now: now)
        // What `cantrip weather` prints for this forecast.
        let tool = Set(VoiceDisplayGrounding.numbers(in: card.textSummary))
        for when in [VoiceWeatherQuestion.When.now, .tomorrow, .week, .weekend, .weekday(3)] {
            for rain in [false, true] {
                guard let spoken = VoiceWeatherAnswer.spoken(.init(place: nil, when: when, asksRain: rain), card: card, now: now) else { continue }
                XCTAssertTrue(VoiceDisplayGrounding.numbers(in: spoken).allSatisfy(tool.contains), spoken)
            }
        }
        // Each number is the right one, not just one from somewhere in the forecast.
        func said(_ when: VoiceWeatherQuestion.When) throws -> [Double] {
            VoiceDisplayGrounding.numbers(in: try XCTUnwrap(VoiceWeatherAnswer.spoken(.init(place: nil, when: when, asksRain: false), card: card, now: now)))
        }
        func figures(_ day: WeatherCard.Day) -> [Double] { [day.high, day.low].map(Double.init) + (day.precipitationChance.map { [Double($0)] } ?? []) }
        XCTAssertEqual(try said(.now), [Double(try XCTUnwrap(card.current).temperature)] + figures(card.days[0]))
        XCTAssertEqual(try said(.tomorrow), figures(card.days[1]))
        let session = VoiceDisplaySession()
        XCTAssertEqual((session.showWeatherLoading(place: "Portland")[0]["display"] as? [String: Any])?["complete"] as? Bool, false)
        let frame = try XCTUnwrap(session.showWeather(card, focus: "now").first?["display"] as? [String: Any])
        XCTAssertEqual(frame["complete"] as? Bool, true)
        let weather = try XCTUnwrap(frame["weather"] as? NSDictionary)
        XCTAssertEqual(weather, card.snapshot as NSDictionary)
        // The general blocks an older client would draw say the same.
        for block in try XCTUnwrap(frame["blocks"] as? [[String: Any]]) {
            let plain = try XCTUnwrap(block["plain"] as? String)
            XCTAssertTrue(VoiceDisplayGrounding.numbers(in: plain).allSatisfy(tool.contains), plain)
        }
        XCTAssertTrue(session.recent.isEmpty)
    }

    func testTimersStartPauseAddTimeAndFinishByVoice() throws {
        let session = VoiceDisplaySession()
        let start = Date(timeIntervalSince1970: 1_000)
        let started = try reply(session, "Start a ten minute timer", now: start)
        XCTAssertEqual(started.frames.first?["type"] as? String, "timer.command")
        XCTAssertEqual(started.frames.first?["op"] as? String, "start")
        XCTAssertEqual(started.frames.first?["seconds"] as? Int, 600)
        XCTAssertEqual((started.frames.last?["display"] as? [String: Any])?["kind"] as? String, "timer")
        XCTAssertEqual(started.spoken, "10 minutes, starting now.")

        XCTAssertEqual(try reply(session, "pause the timer", now: start.addingTimeInterval(60)).spoken, "Paused, with 9 minutes left.")
        XCTAssertEqual(try reply(session, "add 2 minutes", now: start.addingTimeInterval(90)).spoken, "Okay, 11 minutes left.")
        XCTAssertEqual(try reply(session, "resume it", now: start.addingTimeInterval(100)).frames.first?["op"] as? String, "resume")
        XCTAssertEqual(try reply(session, "How much time is left?", now: start.addingTimeInterval(160)).spoken, "10 minutes left.")

        // The brain knows about it for "that timer", and is told not to volunteer it.
        let note = try XCTUnwrap(session.contextNote(now: start))
        XCTAssertTrue(note.contains("10 minute timer") && note.contains("don't bring it up unless they ask"), note)

        // Several, by name.
        _ = try reply(session, "Set a sauce timer for 90 seconds", now: start)
        XCTAssertEqual(try reply(session, "pause the timer", now: start).spoken, "Which one: 10 minute timer, or sauce timer?")
        XCTAssertEqual(try reply(session, "Pause the sauce timer", now: start).spoken, "Paused, with 1 minute 30 seconds left.")

        let id = try XCTUnwrap(session.timers.entries.first { $0.name == "Sauce" }?.id)
        XCTAssertEqual(session.timerFinished(id: id, name: "Sauce", duration: 90), "Your sauce timer is done.")
        XCTAssertEqual(session.timers.entries.count, 1)
        _ = try reply(session, "cancel the timer", now: start)
        XCTAssertTrue(session.timers.entries.isEmpty)
        XCTAssertNil(session.current)
        XCTAssertEqual(try reply(session, "cancel the timer", now: start).spoken, "There's no timer running.")
    }

    func testTimerPhrases() {
        func start(_ words: String) -> VoiceTimerCommand? { VoiceCommands.timer(words) }
        XCTAssertEqual(start("Set a timer for 10 minutes for the pasta"), .start(seconds: 600, name: "Pasta"))
        XCTAssertEqual(start("start a 5 minute egg timer"), .start(seconds: 300, name: "Egg"))
        XCTAssertEqual(start("timer for an hour and a half"), .start(seconds: 5_400, name: nil))
        XCTAssertEqual(start("Can you start a twenty five minute timer please?"), .start(seconds: 1_500, name: nil))
        XCTAssertEqual(start("start a timer"), .start(seconds: nil, name: nil))
        XCTAssertEqual(start("take off one minute from the pasta timer"), .adjust(seconds: -60, "Pasta"))
        XCTAssertEqual(start("cancel all timers"), .cancelAll)
        XCTAssertEqual(start("restart the pasta timer"), .restart("Pasta"))
        XCTAssertNil(start("how long is the flight to Tokyo"))
        XCTAssertNil(start("stop"))
    }

    func testStepTimerIsOfferedAndRunsBesideTheRecipe() throws {
        let session = VoiceDisplaySession()
        let spoken = write(Self.recipe, to: session).spoken
        XCTAssertTrue(spoken.contains { $0.contains("Want a 10 minute timer?") }, "\(spoken)")
        let started = try reply(session, "yes")
        XCTAssertEqual(started.frames.count, 1)
        XCTAssertEqual(started.frames[0]["name"] as? String, "Pasta")
        XCTAssertEqual(session.current?.kind, "steps")
        XCTAssertEqual(try reply(session, "next").frames.first?["step"] as? Int, 1)
        // "Yes" later is not about the timer.
        guard case .pass = session.handle("yes") else { return XCTFail("a late yes") }
    }

    func testUnknownKindsAndLinesStillHaveSomethingToDraw() throws {
        let session = VoiceDisplaySession()
        let frames = write("""
        Here it is.
        [[SHOW: constellation | Orion | Winter sky
        star: Betelgeuse | red supergiant
        columns: Star | Type
        row: Rigel | blue
        button: Tell me more | Tell me more about Orion
        ]]
        """, to: session).frames
        let display = try XCTUnwrap(frames.last?["display"] as? [String: Any])
        XCTAssertEqual(display["kind"] as? String, "constellation")
        let blocks = try XCTUnwrap(display["blocks"] as? [[String: Any]])
        XCTAssertEqual(blocks.map { $0["type"] as? String }, ["text", "table", "buttons"])
        XCTAssertEqual(blocks[0]["text"] as? String, "star: Betelgeuse | red supergiant")
        XCTAssertTrue(blocks.dropLast().allSatisfy { !(($0["plain"] as? String) ?? "").isEmpty })
    }

    /// No code names a comparison: it comes from the general table. Its first heading is blank by nature.
    func testATwoOptionComparisonIsComposedFromGeneralBlocks() throws {
        let session = VoiceDisplaySession()
        _ = write(VoiceDisplaySimulatorHost.comparison, to: session)
        let display = try XCTUnwrap(session.current)
        XCTAssertEqual(display.kind, "compare")
        XCTAssertEqual(display.blocks.map(\.type), ["table"])
        XCTAssertEqual(display.blocks.first?.columns, ["", "Train", "Plane"])
        XCTAssertEqual(display.blocks.first?.rows, [["Time", "3 h 30 min", "55 min"], ["Arrives", "Downtown", "Airport"]])
    }

    func testFiguresThatAreNotInTheToolResultAreLeftOut() throws {
        let session = VoiceDisplaySession()
        _ = write("""
        [[SHOW: facts | Flight
        fact: Departs | 3:05 PM
        fact: Gate | 42
        fact: Fare | $199
        ]]
        """, to: session, sources: [#"{"departs":"2026-12-24T15:05","gate":"42"}"#])
        XCTAssertEqual(session.current?.blocks.first?.items.map(\.title), ["Departs", "Gate"])
    }

    func testRecentDisplaysStayReachable() throws {
        let session = VoiceDisplaySession()
        _ = write(Self.recipe, to: session)
        let now = Date()
        _ = session.showWeather(Self.forecast(now: now).card(place: "Portland, OR", note: nil, unit: "F", now: now), focus: "now")
        XCTAssertEqual(session.current?.kind, "weather")
        XCTAssertEqual(session.recent.map(\.kind), ["steps"])
        XCTAssertEqual(try reply(session, "go back to the recipe").spoken, "Here it is. You're on step 1.")
        XCTAssertEqual(try reply(session, "show the recipe").spoken, "It's on the screen. You're on step 1.", "Already up: no model call, nothing rewritten")
        XCTAssertEqual(session.current?.kind, "steps")
        XCTAssertEqual(session.recent.map(\.kind), ["weather"])
        for index in 0..<7 { _ = write("[[SHOW: list | List \(index)\nitem: a\n]]", to: session) }
        XCTAssertEqual(session.recent.count, VoiceDisplaySession.maximumRecent)
    }

    func testAnInterruptedDisplayStopsLoading() throws {
        let session = VoiceDisplaySession()
        var parser = DuplexVoiceStreamParser()
        _ = session.apply(parser.append("Sure.\n[[SHOW: list | Groceries\nitem: Milk\nitem: Eg").displayEvents, sources: [])
        XCTAssertEqual(session.current?.complete, false)
        XCTAssertEqual((session.endTurn().first?["display"] as? [String: Any])?["complete"] as? Bool, true)
        // One with nothing in it goes away, back to what was there.
        parser = DuplexVoiceStreamParser()
        _ = session.apply(parser.append("Sure.\n[[SHOW: list | Empty\n").displayEvents, sources: [])
        _ = session.endTurn()
        XCTAssertEqual(session.current?.title, "Groceries")
    }

    func testOnlyClientsThatDrawDisplaysGetTheInstructions() {
        var seed = DuplexVoiceBrainSeed(delegationKind: "familiar")
        XCTAssertFalse(CantripDuplexVoiceBrain.buildSystemPrompt(seed: seed).contains("[[SHOW"))
        seed.showsDisplays = true
        XCTAssertTrue(CantripDuplexVoiceBrain.buildSystemPrompt(seed: seed).contains("[[SHOW"))
    }
}
