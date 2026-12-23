import Foundation

/// What one voice session has on screen, and the commands that change it. Owned by the relay session
/// and only used on its queue. Pure state: it returns the frames to send and the words to say.
final class VoiceDisplaySession {
    struct Reply {
        var spoken: String?
        var frames: [[String: Any]] = []
        /// Kept in the call's history (a forecast, a timer), or too small to matter (the next step).
        var isRecorded = false
        /// Places the brain put on a display's map, to be looked up.
        var places: (id: String, proposal: PlaceBlockProposal)?
    }

    enum Outcome {
        /// Not a command: the voice brain answers.
        case pass
        case reply(Reply)
        case weather(VoiceWeatherQuestion)
        case food(VoiceFood.Step)
    }

    private struct PendingTimer { var name: String? }

    /// A saved Cantrip Space that can be opened by name.
    struct Space: Equatable, Sendable {
        var id: String
        var name: String
        var subtitle: String?
    }

    static let maximumRecent = 4
    static let timersID = "timers"

    private(set) var current: VoiceDisplay?
    /// Newest first, without the current one.
    private(set) var recent: [VoiceDisplay] = []
    private(set) var timers = VoiceTimerMirror()
    /// The Spaces on this Mac, set by the relay when the call starts.
    var spaces: [Space] = []
    let food = VoiceFood()
    private var counter = 0
    /// "Start a timer" without a time: the next answer is how long.
    private var pendingTimer: PendingTimer?
    /// The step just read offered a timer, so "yes" starts it.
    private var offeredStepTimer = false

    // The display the brain is writing.
    private var isDrafting = false
    private var draftIsUpdate = false
    private var draftLines = 0
    private var spokeFirstStep = false
    private var previousID: String?
    private var draftPlaces = PlaceBlockProposal(places: [])

    // MARK: What the user said

    func handle(_ utterance: String, now: Date = Date()) -> Outcome {
        let pending = pendingTimer
        pendingTimer = nil
        let offered = offeredStepTimer
        offeredStepTimer = false

        if let pending, let seconds = VoiceCommands.bareDuration(utterance) {
            return .reply(startTimer(seconds: seconds, name: pending.name, now: now))
        }
        if offered, VoiceCommands.isYes(utterance) { return .reply(startStepTimer(now: now)) }
        if let command = VoiceCommands.timer(utterance), let reply = run(command, said: utterance, now: now) { return .reply(reply) }
        if let command = VoiceCommands.step(utterance), let reply = run(command, said: utterance) { return .reply(reply) }
        if let step = food.handle(utterance, onScreen: current?.id) { return .food(step) }
        if let question = VoiceCommands.weather(utterance) { return .weather(question) }
        if current?.kind == "weather", var question = VoiceCommands.weather(utterance, onScreen: true) {
            // "What about tomorrow" keeps the place on screen.
            if question.place == nil, current?.weather?.placeNote == nil { question.place = current?.weather?.place }
            return .weather(question)
        }
        if let command = VoiceCommands.screen(utterance), let reply = run(command) { return .reply(reply) }
        return .pass
    }

    // MARK: Steps

    private func run(_ command: VoiceStepCommand, said: String) -> Reply? {
        // A recipe left behind for a forecast or a timer still answers when a step is named.
        if current?.steps.isEmpty != false {
            guard said.lowercased().contains("step"), let index = recent.firstIndex(where: { !$0.steps.isEmpty }) else { return nil }
            _ = focus(recent[index].id)
        }
        guard let display = current, !display.steps.isEmpty else { return nil }
        let count = display.steps.count
        let step = display.step ?? 0
        switch command {
        case .next:
            guard step + 1 < count else {
                return Reply(spoken: display.complete ? "That was the last step." : "I'm still writing the next step. One moment.")
            }
            return move(to: step + 1)
        case .back:
            guard step > 0 else { return Reply(spoken: "You're on the first step.") }
            return move(to: step - 1)
        case .repeat: return move(to: step)
        case .first: return move(to: 0)
        case .last: return move(to: count - 1)
        case .go(let number):
            guard (1...count).contains(number) else {
                return Reply(spoken: "There \(count == 1 ? "is only 1 step" : "are only \(count) steps").")
            }
            return move(to: number - 1)
        case .count:
            return Reply(spoken: "There \(count == 1 ? "is 1 step" : "are \(count) steps"). You're on step \(step + 1).")
        }
    }

    private func move(to index: Int) -> Reply {
        guard var display = current, display.steps.indices.contains(index) else { return Reply() }
        display.step = index
        current = display
        return Reply(spoken: speech(forStep: index, of: display), frames: [state(display)])
    }

    private func speech(forStep index: Int, of display: VoiceDisplay) -> String {
        let step = display.steps[index]
        var text = "Step \(index + 1). " + (step.title.hasSuffix(".") || step.title.hasSuffix("!") ? step.title : step.title + ".")
        if let seconds = step.seconds {
            offeredStepTimer = true
            text += " Want a \(VoiceDuration.adjective(seconds)) timer?"
        }
        return text
    }

    /// A tap on a step or a recent display: the screen already moved, nothing is said.
    func clientMoved(to step: Int, id: String) {
        guard var display = current, display.id == id, display.steps.indices.contains(step) else { return }
        display.step = step
        current = display
        offeredStepTimer = false
    }

    @discardableResult
    func focus(_ id: String) -> [[String: Any]] {
        guard let index = recent.firstIndex(where: { $0.id == id }) else { return [] }
        let display = recent.remove(at: index)
        show(display)
        return [showFrame(display)]
    }

    private func run(_ command: VoiceScreenCommand) -> Reply? {
        switch command {
        case .clear:
            guard current != nil else { return nil }
            retire()
            current = nil
            return Reply(spoken: "Okay.", frames: [["type": "display.clear"]])
        case .show(let words):
            let wanted = Set(words.split(separator: " ").map { Self.singular(String($0)) })
                .subtracting(["the", "my", "a", "display", "screen", "card", "please"])
            guard !wanted.isEmpty else { return nil }
            func isMatch(_ display: VoiceDisplay) -> Bool {
                var names = Set(display.title.lowercased().split { !$0.isLetter }.map { Self.singular(String($0)) })
                names.formUnion([display.kind] + (display.steps.isEmpty ? [] : ["recipe", "step", "instruction"])
                    + (display.kind == "weather" ? ["forecast"] : [])
                    + (display.id == VoiceFood.searchID ? ["restaurant", "place"] : []))
                return wanted.isSubset(of: names)
            }
            func place(_ display: VoiceDisplay) -> String { display.step.map { display.steps.isEmpty ? "" : " You're on step \($0 + 1)." } ?? "" }
            if let current, isMatch(current) { return Reply(spoken: "It's on the screen.\(place(current))", frames: [showFrame(current)]) }
            guard let match = recent.first(where: isMatch) else { return openSpace(wanted) }
            let step = place(match)
            return Reply(spoken: "Here it is.\(step)", frames: focus(match.id))
        }
    }

    /// "Open my apartments Space": the saved Space whose name has every word that was said.
    private func openSpace(_ wanted: Set<String>) -> Reply? {
        let words = wanted.subtracting(["space"])
        guard !words.isEmpty, let space = spaces.first(where: { space in
            words.isSubset(of: Set(space.name.lowercased().split { !$0.isLetter && !$0.isNumber }.map { Self.singular(String($0)) }))
        }) else { return nil }
        var display = VoiceDisplay(id: "space-\(space.id)", kind: "space", title: space.name, subtitle: space.subtitle, complete: true)
        display.spaceID = space.id
        display.blocks = [VoiceDisplayBlock("text", text: "Open \(space.name) from Spaces in Cantrip.")]
        recent.removeAll { $0.id == display.id }
        show(display)
        return Reply(spoken: "Here's \(space.name).", frames: [showFrame(display)], isRecorded: true)
    }

    private static func singular(_ word: String) -> String { word.count > 3 && word.hasSuffix("s") ? String(word.dropLast()) : word }

    // MARK: Timers

    private func run(_ command: VoiceTimerCommand, said: String, now: Date) -> Reply? {
        let namesTimer = said.lowercased().contains("timer")
        func target(_ name: String?, _ body: (VoiceTimerMirror.Entry) -> Reply) -> Reply? {
            switch timers.find(name) {
            case .one(let entry): return body(entry)
            case .several(let entries):
                return Reply(spoken: "Which one: " + entries.map(\.spokenName).joined(separator: ", or ") + "?")
            case .none:
                // "Pause it" with nothing counting isn't about a timer.
                guard namesTimer else { return nil }
                return Reply(spoken: timers.entries.isEmpty ? "There's no timer running."
                    : "I don't see that one. You have " + timers.entries.map { "a " + $0.spokenName }.joined(separator: " and ") + ".")
            }
        }
        switch command {
        case .start(let seconds?, let name): return startTimer(seconds: seconds, name: name, now: now)
        case .start(nil, let name):
            pendingTimer = PendingTimer(name: name)
            return Reply(spoken: "For how long?")
        case .startStep: return startStepTimer(now: now)
        case .cancelAll:
            guard !timers.entries.isEmpty else { return Reply(spoken: "There's no timer running.") }
            timers.removeAll()
            return Reply(spoken: "All timers cancelled.", frames: [["type": "timer.command", "op": "cancelAll"]] + leaveTimers(), isRecorded: true)
        case .pause(let name):
            return target(name) { entry in
                guard !entry.isPaused else { return Reply(spoken: "The \(entry.spokenName) is already paused.") }
                var next = entry
                next.remaining = entry.left(now)
                next.endsAt = nil
                timers.upsert(next)
                return Reply(spoken: "Paused, with \(VoiceDuration.spoken(next.remaining)) left.", frames: [frame("pause", entry)], isRecorded: true)
            }
        case .resume(let name):
            return target(name) { entry in
                guard entry.isPaused else { return Reply(spoken: "The \(entry.spokenName) is already running.") }
                var next = entry
                next.endsAt = now.addingTimeInterval(TimeInterval(entry.remaining))
                timers.upsert(next)
                return Reply(spoken: "Resumed. \(VoiceDuration.spoken(entry.remaining)) left.", frames: [frame("resume", entry)], isRecorded: true)
            }
        case .cancel(let name):
            return target(name) { entry in
                timers.remove(entry.id)
                return Reply(spoken: "The \(entry.spokenName) is cancelled.",
                             frames: [frame("cancel", entry)] + (timers.entries.isEmpty ? leaveTimers() : []), isRecorded: true)
            }
        case .restart(let name):
            return target(name) { entry in
                var next = entry
                next.remaining = entry.duration
                next.endsAt = now.addingTimeInterval(TimeInterval(entry.duration))
                timers.upsert(next)
                return Reply(spoken: "Restarted at \(VoiceDuration.spoken(entry.duration)).", frames: [frame("restart", entry)], isRecorded: true)
            }
        case .adjust(let seconds, let name):
            return target(name) { entry in
                let left = entry.left(now) + seconds
                guard left > 0 else { return Reply(spoken: "There's only \(VoiceDuration.spoken(entry.left(now))) left.") }
                var next = entry
                next.remaining = min(left, VoiceDuration.maximum)
                if !entry.isPaused { next.endsAt = now.addingTimeInterval(TimeInterval(next.remaining)) }
                timers.upsert(next)
                var message = frame("adjust", entry)
                message["seconds"] = seconds
                return Reply(spoken: "Okay, \(VoiceDuration.spoken(next.remaining)) left.", frames: [message], isRecorded: true)
            }
        case .remaining(let name):
            if name == nil, timers.entries.count > 1 {
                return Reply(spoken: timers.entries.map { "The \($0.spokenName) has \(VoiceDuration.spoken($0.left(now)))" }.joined(separator: ". ") + ".")
            }
            return target(name) { entry in
                Reply(spoken: "\(VoiceDuration.spoken(entry.left(now))) left" + (entry.isPaused ? ", and it's paused." : "."))
            }
        }
    }

    private func startStepTimer(now: Date) -> Reply {
        guard let display = current, let step = display.step, display.steps.indices.contains(step),
              let seconds = display.steps[step].seconds else {
            pendingTimer = PendingTimer(name: nil)
            return Reply(spoken: "For how long?")
        }
        return startTimer(seconds: seconds, name: display.steps[step].timerName ?? "Step \(step + 1)", now: now)
    }

    func startTimer(seconds: Int, name: String?, now: Date) -> Reply {
        guard timers.entries.count < VoiceTimerMirror.maximum else {
            return Reply(spoken: "You already have \(VoiceTimerMirror.maximum) timers. Cancel one first.")
        }
        counter += 1
        let entry = VoiceTimerMirror.Entry(id: "t\(counter)-\(Int(now.timeIntervalSince1970))", name: name, duration: seconds,
                                           endsAt: now.addingTimeInterval(TimeInterval(seconds)), remaining: seconds)
        timers.upsert(entry)
        var frames: [[String: Any]] = [frame("start", entry)]
        // A recipe being followed stays; the timer runs beside it.
        if current?.steps.isEmpty != false { frames.append(showTimers()) }
        let spoken = name.map { "\($0) timer, \(VoiceDuration.spoken(seconds)), starting now." } ?? "\(VoiceDuration.spoken(seconds)), starting now."
        return Reply(spoken: spoken, frames: frames, isRecorded: true)
    }

    private func frame(_ op: String, _ entry: VoiceTimerMirror.Entry) -> [String: Any] {
        var object: [String: Any] = ["type": "timer.command", "op": op, "id": entry.id, "seconds": entry.duration]
        object["name"] = entry.name
        return object
    }

    private func showTimers() -> [String: Any] {
        var display = VoiceDisplay(id: Self.timersID, kind: "timer", title: timers.entries.count == 1 ? "Timer" : "Timers", complete: true)
        var facts = VoiceDisplayBlock("facts")
        facts.items = timers.entries.map { .init(title: $0.name ?? "Timer", trailing: VoiceDuration.spoken($0.duration)) }
        display.blocks = [facts]
        recent.removeAll { $0.id == Self.timersID }
        show(display)
        return showFrame(display)
    }

    /// Nothing is counting any more: back to what the timers replaced.
    private func leaveTimers() -> [[String: Any]] {
        recent.removeAll { $0.id == Self.timersID }
        guard current?.id == Self.timersID else { return [] }
        current = nil
        guard let last = recent.first else { return [["type": "display.clear"]] }
        return focus(last.id)
    }

    /// The device's timers changed there (a tap, a finish, another call's timers).
    func updateTimers(_ raw: [[String: Any]], now: Date = Date()) {
        timers.replace(with: raw, now: now)
    }

    /// The device says a timer ran out; returns what to say.
    func timerFinished(id: String, name: String?, duration: Int?) -> String {
        timers.remove(id)
        if let name, !name.isEmpty { return "Your \(name.lowercased()) timer is done." }
        if let duration, duration > 0 { return "Your \(VoiceDuration.adjective(duration)) timer is done." }
        return "Your timer is done."
    }

    /// `[[TIMER: start | 10 minutes | Pasta]]`: the brain understood a request the commands above didn't.
    func runTimerTag(_ raw: String, now: Date = Date()) -> [[String: Any]] {
        let parts = VoiceDisplayGrammar.fields(raw)
        let op = parts.first?.lowercased() ?? ""
        let seconds = parts.count > 1 ? VoiceDuration.seconds(in: parts[1]) : nil
        let name = parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil
        let namedOnly = seconds == nil && parts.count > 1 && !parts[1].isEmpty ? parts[1] : name
        let command: VoiceTimerCommand
        switch op {
        case "start":
            guard let seconds else { return [] }
            command = .start(seconds: seconds, name: name)
        case "pause": command = .pause(namedOnly)
        case "resume": command = .resume(namedOnly)
        case "cancel", "stop": command = .cancel(namedOnly)
        case "restart": command = .restart(namedOnly)
        case "add": command = .adjust(seconds: seconds ?? 0, name)
        case "remove", "subtract": command = .adjust(seconds: -(seconds ?? 0), name)
        default: return []
        }
        return run(command, said: "timer", now: now)?.frames ?? []
    }

    // MARK: What the brain wrote

    /// Applies tag events from one chunk of the reply. `sources` is what the numbers may come from
    /// when tools ran; empty when the answer is the model's own.
    func apply(_ events: [VoiceDisplayTagEvent], sources: [String]) -> Reply {
        var reply = Reply()
        var spoken: [String] = []
        var changed = false
        for event in events {
            switch event {
            case .open(let raw):
                let header = VoiceDisplayGrammar.header(raw)
                guard !header.title.isEmpty else { continue }
                open(kind: header.kind, title: header.title, subtitle: header.subtitle)
                changed = true
            case .line(let raw):
                guard isDrafting, var display = current, draftLines < VoiceDisplayGrammar.maximumLines else { continue }
                draftLines += 1
                if takePlace(raw) { continue }
                let (line, link) = VoiceDisplayGrammar.takeLink(from: raw, sources: sources)
                guard sources.isEmpty || VoiceDisplayGrounding.isGrounded(line, sources: sources) else {
                    Log.write("voice-display: left out a line whose numbers aren't in the answer's sources")
                    continue
                }
                VoiceDisplayGrammar.apply(line, link: link, to: &display.blocks)
                if display.step == nil, !display.steps.isEmpty { display.step = 0 }
                current = display
                changed = true
                if !spokeFirstStep, !draftIsUpdate, !display.steps.isEmpty {
                    spokeFirstStep = true
                    spoken.append(speech(forStep: 0, of: display))
                }
            case .close:
                let steps = current?.steps.count ?? 0
                let offersNext = isDrafting && !draftIsUpdate && steps > 1 && !offeredStepTimer
                if isDrafting, let id = listDraftPlaces() { reply.places = (id, draftPlaces) }
                changed = finishDraft() || changed
                if offersNext { spoken.append("Say next when you're ready.") }
            }
        }
        if changed {
            if let display = current { reply.frames.append(showFrame(display)) } else { reply.frames.append(["type": "display.clear"]) }
        }
        if !spoken.isEmpty { reply.spoken = spoken.joined(separator: " ") }
        return reply
    }

    /// `map: Toronto, ON` and `place: The Bentway | The Bentway Toronto | park`: pins, found by the Mac.
    private func takePlace(_ raw: String) -> Bool {
        guard let colon = raw.firstIndex(of: ":") else { return false }
        let parts = VoiceDisplayGrammar.fields(String(raw[raw.index(after: colon)...])).map { $0.isEmpty ? nil : $0 }
        switch raw[..<colon].trimmingCharacters(in: .whitespaces).lowercased() {
        case "map": draftPlaces.near = parts[0]
        case "place":
            guard let name = parts[0], draftPlaces.places.count < 8 else { return true }
            draftPlaces.places.append(.init(name: name, query: parts.count > 1 ? parts[1] : nil, category: parts.count > 2 ? parts[2] : nil))
        default: return false
        }
        return true
    }

    /// A place no row names gets a row, so nothing is lost if the map can't find it.
    private func listDraftPlaces() -> String? {
        guard var display = current, !draftPlaces.places.isEmpty else { return nil }
        let named = display.blocks.map(\.plain).joined(separator: "\n").lowercased()
        var list = VoiceDisplayBlock("list")
        list.items = draftPlaces.places.filter { !named.contains($0.name.lowercased()) }.map { .init(title: $0.name, detail: $0.category) }
        if !list.items.isEmpty { display.blocks.append(list) }
        current = display
        return display.id
    }

    private func open(kind: String, title: String, subtitle: String?) {
        _ = finishDraft()
        draftPlaces = PlaceBlockProposal(places: [])
        previousID = current?.id
        isDrafting = true
        draftLines = 0
        spokeFirstStep = false
        // The same thing written again (a change to the recipe) keeps its place.
        if var display = current, display.kind == kind, display.title.caseInsensitiveCompare(title) == .orderedSame {
            draftIsUpdate = true
            display.subtitle = subtitle ?? display.subtitle
            display.blocks = []
            display.cards = []
            display.complete = false
            current = display
            return
        }
        draftIsUpdate = false
        counter += 1
        show(VoiceDisplay(id: "d\(counter)", kind: kind, title: title, subtitle: subtitle))
    }

    /// The turn ended or was interrupted: what is there is what there is. Returns whether it changed.
    func finishDraft() -> Bool {
        guard isDrafting, var display = current else { isDrafting = false; return false }
        isDrafting = false
        guard !display.blocks.isEmpty else {
            current = nil
            if let previousID { _ = focus(previousID) }
            return true
        }
        display.complete = true
        if !display.steps.isEmpty { display.step = min(display.step ?? 0, display.steps.count - 1) }
        current = display
        return true
    }

    /// The turn was cut off; returns the frame that stops the loading state.
    func endTurn() -> [[String: Any]] {
        guard finishDraft() else { return [] }
        return [current.map(showFrame) ?? ["type": "display.clear"]]
    }

    // MARK: Weather and cards

    /// The forecast's frame while it loads.
    func showWeatherLoading(place: String?) -> [[String: Any]] {
        counter += 1
        let display = VoiceDisplay(id: "d\(counter)", kind: "weather", title: place ?? "Weather")
        show(display)
        return [showFrame(display)]
    }

    func showWeather(_ card: WeatherCard, focus: String) -> [[String: Any]] {
        recent.removeAll { $0.kind == "weather" && ($0.weather == nil || $0.weather?.place == card.place) }
        var display: VoiceDisplay
        if let loading = current, loading.kind == "weather", loading.weather == nil || loading.weather?.place == card.place {
            display = loading
        } else {
            counter += 1
            display = VoiceDisplay(id: "d\(counter)", kind: "weather", title: card.place)
        }
        display.title = card.place
        display.weather = card
        display.focus = focus
        display.complete = true
        display.blocks = Self.weatherBlocks(card)
        if current?.id == display.id { current = display } else { show(display) }
        return [showFrame(display)]
    }

    // MARK: Answers

    /// A finished answer from Cantrip, whole.
    func showAnswer(_ display: VoiceDisplay) -> [[String: Any]] {
        recent.removeAll { $0.id == display.id }
        if current?.id == display.id { current = display } else { show(display) }
        return [showFrame(display)]
    }

    func has(_ id: String) -> Bool { current?.id == id || recent.contains { $0.id == id } }

    /// Cards found after their display was shown (a map takes a moment). A display the user has left
    /// keeps them for when it comes back.
    func attachCards(_ cards: [CardDocument], to id: String) -> [[String: Any]] {
        guard !cards.isEmpty else { return [] }
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index].cards = cards }
        guard var display = current, display.id == id, display.cards != cards else { return [] }
        display.cards = cards
        current = display
        return [showFrame(display)]
    }

    // MARK: Food

    func showFood(_ display: VoiceDisplay) -> [[String: Any]] {
        recent.removeAll { $0.id == display.id }
        if current?.id == display.id { current = display } else { show(display) }
        return [showFrame(display)]
    }

    /// Photos on a display that have no cached copy yet, in the order they are seen.
    func pendingImages(_ id: String, limit: Int = 24) -> [String] {
        guard let display = ([current].compactMap { $0 } + recent).first(where: { $0.id == id }) else { return [] }
        var seen = Set<String>()
        return Array(display.blocks.flatMap(\.items).compactMap { $0.imageID == nil ? $0.imageURL : nil }.filter { seen.insert($0).inserted }.prefix(limit))
    }

    /// Photos arrive after the words they belong to.
    func fillImages(_ images: [String: String], in id: String) -> [[String: Any]] {
        func filled(_ display: VoiceDisplay) -> VoiceDisplay {
            var display = display
            for block in display.blocks.indices {
                for item in display.blocks[block].items.indices {
                    if let url = display.blocks[block].items[item].imageURL, let image = images[url] { display.blocks[block].items[item].imageID = image }
                }
            }
            return display
        }
        food.fill(filled, id: id)
        if let index = recent.firstIndex(where: { $0.id == id }) { recent[index] = filled(recent[index]) }
        guard let display = current, display.id == id else { return [] }
        let next = filled(display)
        guard next != display else { return [] }
        current = next
        return [showFrame(next)]
    }

    /// A lookup that failed leaves no empty frame behind. Food keeps loading across turns, so it is
    /// dropped only by its own answer.
    func dropLoading(food isFood: Bool = false) -> [[String: Any]] {
        guard let display = current, !display.complete, !isDrafting, display.id.hasPrefix("food-") == isFood else { return [] }
        current = nil
        guard let last = recent.first else { return [["type": "display.clear"]] }
        return focus(last.id)
    }

    private static func weatherBlocks(_ card: WeatherCard) -> [VoiceDisplayBlock] {
        guard card.isAvailable, let current = card.current else {
            return [VoiceDisplayBlock("text", text: card.unavailable ?? "Forecast unavailable.")]
        }
        let presented = WeatherPresentation(card)
        var days = VoiceDisplayBlock("facts", title: "Next days")
        days.items = presented.days.map { day in
            .init(title: day.label, trailing: "\(day.high)° / \(day.low)°",
                  detail: [day.condition, day.precipitationChance.map { "\($0)%" }].compactMap { $0 }.joined(separator: ", "))
        }
        return [VoiceDisplayBlock("stat", title: presented.condition, text: "\(current.temperature)°\(card.unit)"), days]
    }

    // MARK: Showing

    private func show(_ display: VoiceDisplay) {
        if current?.id != display.id { retire() }
        current = display
        offeredStepTimer = false
    }

    private func retire() {
        // An answered question isn't worth going back to.
        guard let old = current, old.kind != "choice", old.complete || !old.blocks.isEmpty else { return }
        recent.removeAll { $0.id == old.id }
        recent.insert(old, at: 0)
        if recent.count > Self.maximumRecent { recent.removeLast(recent.count - Self.maximumRecent) }
    }

    private func showFrame(_ display: VoiceDisplay) -> [String: Any] {
        ["type": "display.show", "display": display.json]
    }

    private func state(_ display: VoiceDisplay) -> [String: Any] {
        ["type": "display.state", "id": display.id, "step": display.step ?? 0]
    }

    // MARK: For the brain

    /// What the user is looking at, added to the next message so "that" and "this step" mean something.
    func contextNote(now: Date = Date()) -> String? {
        var parts: [String] = []
        if let display = current {
            var text = "\(display.kind) display \"\(display.title)\""
            if let step = display.step, display.steps.indices.contains(step) {
                text += ", on step \(step + 1) of \(display.steps.count): \"\(display.steps[step].title)\""
            }
            parts.append(text)
            if let note = food.contextNote(onScreen: display.id) { parts.append(note) }
        }
        parts += timers.entries.map { "\($0.spokenName), \(VoiceDuration.spoken($0.left(now))) left\($0.isPaused ? " (paused)" : "")" }
        return parts.isEmpty ? nil : "[On the user's screen now, for reference only; they can see it, so don't bring it up unless they ask about it: "
            + parts.joined(separator: "; ") + "]"
    }
}
