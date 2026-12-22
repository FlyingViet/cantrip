import Foundation

// Spoken commands the host answers itself, without a model call: moving through steps, timers and
// plain weather questions. Only a whole utterance that means exactly one thing matches; anything
// else goes to the voice brain.

enum VoiceStepCommand: Equatable, Sendable {
    case next, back, `repeat`, first, last
    /// 1-based, as spoken.
    case go(Int)
    case count
}

enum VoiceTimerCommand: Equatable, Sendable {
    case start(seconds: Int?, name: String?)
    /// "Start the timer": the current step's, when it has one.
    case startStep
    case pause(String?), resume(String?), cancel(String?), restart(String?)
    case adjust(seconds: Int, String?)
    case remaining(String?)
    case cancelAll
}

struct VoiceWeatherQuestion: Equatable, Sendable {
    enum When: Equatable, Sendable {
        case now, today, tonight, tomorrow, week, weekend
        /// `Calendar` weekday, 1 = Sunday.
        case weekday(Int)
    }
    /// Nil for where the user is.
    var place: String?
    var when: When
    /// "Will it rain", "do I need an umbrella".
    var asksRain = false
}

enum VoiceScreenCommand: Equatable, Sendable {
    case clear
    /// "Go back to the recipe", "show the timers": words to find a recent display by.
    case show(String)
}

enum VoiceCommands {
    /// Lowercased words only, without the greeting or politeness around a command.
    static func normalized(_ raw: String) -> String {
        var text = raw.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"[^a-z0-9':\s.-]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\.(?!\d)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let leading = #"^(?:hey|hi|ok|okay|alright|all right|so|um|uh|and then|now|please|can you|could you|would you|will you|can we|let's|i want to|i'd like to|just)\s+"#
        let trailing = #"\s+(?:please|thanks|thank you|for me|now please)$"#
        var changed = true
        while changed {
            changed = false
            for pattern in [leading, trailing] {
                let next = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
                if next != text, !next.isEmpty { text = next; changed = true }
            }
        }
        return text
    }

    static func groups(_ pattern: String, _ text: String) -> [String?]? {
        guard let regex = try? NSRegularExpression(pattern: "^(?:\(pattern))$", options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<max(1, match.numberOfRanges)).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }

    static func matches(_ pattern: String, _ text: String) -> Bool { groups(pattern, text) != nil }

    // MARK: Steps

    static func step(_ raw: String) -> VoiceStepCommand? {
        let text = normalized(raw)
        if matches(#"(?:go to |go on to |move to |read )?(?:the )?next(?: step| one)?|what's next|what is next|next up|continue|go on|keep going|move on|(?:i'm |that's |it's )?done(?: with (?:that|this)(?: step)?)?(?:,? next)?|got it next|then what"#, text) {
            return .next
        }
        if matches(#"(?:go |step |move )?back(?: a step| one step| one)?|(?:go to |go back to )?(?:the )?previous(?: step| one)?|(?:go to )?the step before(?: that| this)?"#, text) { return .back }
        if matches(#"repeat(?: that| this| the step| that step| this step| it)?|say (?:that|it) again|(?:read )?(?:that|it) again|again|what was that|what(?:'s| is) (?:this|the current) step|what step am i on|where (?:was i|am i|were we)"#, text) {
            return .repeat
        }
        if matches(#"start over|(?:go )?(?:back )?to the (?:beginning|start|first step)|from the (?:top|beginning|start)|(?:the )?first step"#, text) { return .first }
        if matches(#"(?:go to |skip to |jump to |what's |what is )?the last step"#, text) { return .last }
        if matches(#"how many steps(?: are there| are left| left)?"#, text) { return .count }
        let digits = VoiceNumber.digits(in: text)
        if let found = groups(#"(?:what's |what is |what was |go to |go back to |skip to |jump to |read |read me |show me |repeat |back to )?step (?:number )?(\d{1,2})(?: again)?"#, digits),
           let number = found.first??.description, let value = Int(number) { return .go(value) }
        if let found = groups(#"(?:what's |what is |go to |skip to |jump to |read |repeat )?the ([a-z]+) step(?: again)?"#, text),
           let word = found.first ?? nil, let value = VoiceNumber.ordinal(word) { return .go(value) }
        return nil
    }

    // MARK: Timers

    private static let length = #"(?:\d+(?:\.\d+)?|an?|half an?)(?: and an? half)? ?(?:hours?|hrs?|minutes?|mins?|seconds?|secs?)(?: and an? half)?(?:(?: and)? \d+ ?(?:minutes?|mins?|seconds?|secs?))?"#

    static func timer(_ raw: String) -> VoiceTimerCommand? {
        let text = VoiceNumber.digits(in: normalized(raw)).replacingOccurrences(of: "-", with: " ")
        let verb = #"(?:start|set|make|create|begin|run|give me|add|put on|do)"#
        let name = #"([a-z][a-z' ]{0,28}?)"#
        // "start a 10 minute (pasta) timer (for the pasta)"
        if let g = groups(#"(?:\#(verb) )?(?:up )?(?:me )?(?:an? |another |the )?(\#(length))(?: \#(name))? timer(?: (?:for|called|named) (?:the |my )?\#(name))?"#, text),
           let seconds = g[0].flatMap(VoiceDuration.seconds(in:)) {
            return .start(seconds: seconds, name: cleanName(g[1] ?? g[2]))
        }
        // "set a pasta timer for 10 minutes", "timer for 10 minutes (for the pasta)", "start a timer called pasta for 5 minutes"
        if let g = groups(#"(?:\#(verb) )?(?:an? |another |the )?(?:\#(name) )?timer(?: (?:called|named) \#(name))? (?:for|of|to) (\#(length))(?: (?:for|called|named) (?:the |my )?\#(name))?"#, text),
           let seconds = g[2].flatMap(VoiceDuration.seconds(in:)) {
            return .start(seconds: seconds, name: cleanName(g[0] ?? g[1] ?? g[3]))
        }
        if let g = groups(#"(?:count ?down|time) (?:from |for )?(\#(length))"#, text), let seconds = g[0].flatMap(VoiceDuration.seconds(in:)) {
            return .start(seconds: seconds, name: nil)
        }
        if matches(#"(?:start|set|begin|run) (?:the|that|this) timer(?: for (?:that|this|this step|that step))?|(?:start|set) (?:a|the) timer for (?:that|this|this step|that step)"#, text) { return .startStep }
        if let g = groups(#"\#(verb) (?:an? |another )(?:\#(name) )?timer(?: (?:for|called|named) (?:the |my )?\#(name))?"#, text) {
            return .start(seconds: nil, name: cleanName(g[0] ?? g[1]))
        }

        let target = #"(?:(?:the |my |that |this )?(?:\#(name) )?timers?|it)"#
        if matches(#"(?:cancel|stop|clear|delete|remove|end) (?:all|every|all of) ?(?:the |my )?timers?"#, text) { return .cancelAll }
        if let g = groups(#"(?:pause|hold|freeze) \#(target)"#, text) { return .pause(cleanName(g[0])) }
        if let g = groups(#"(?:resume|unpause|continue|restart from where it was|un-pause) \#(target)"#, text) { return .resume(cleanName(g[0])) }
        if let g = groups(#"(?:cancel|stop|end|delete|clear|remove|turn off|dismiss|kill) \#(target)"#, text) { return .cancel(cleanName(g[0])) }
        if let g = groups(#"(?:restart|reset|start over) \#(target)|\#(target) again"#, text) { return .restart(cleanName(g[0])) }
        if let g = groups(#"(add|give (?:me|it)|take off|take away|take|remove|subtract)(?: another| an extra)? (\#(length))(?: more| off| from)?(?: (?:to|on|from|off|for)? ?\#(target))?"#, text),
           let verb = g[0], let seconds = g[1].flatMap(VoiceDuration.seconds(in:)) {
            let removes = ["take off", "take away", "take", "remove", "subtract"].contains(verb)
            return .adjust(seconds: removes ? -seconds : seconds, cleanName(g[2]))
        }
        if let g = groups(#"(\#(length)) (more|less)(?: (?:on|for|to) \#(target))?"#, text), let seconds = g[0].flatMap(VoiceDuration.seconds(in:)) {
            return .adjust(seconds: g[1] == "less" ? -seconds : seconds, cleanName(g[2]))
        }
        if let g = groups(#"how (?:much (?:time|longer)|long|many minutes)(?: is| are| do i have)?(?: left)?(?: (?:on|for|in) \#(target))?|(?:what's|what is) (?:left|the time left)(?: on \#(target))?|check \#(target)|how(?:'s| is) \#(target)(?: doing)?"#, text),
           text.contains("timer") || text.contains("left") || text.contains("much") {
            return .remaining(cleanName(g.compactMap { $0 }.first))
        }
        return nil
    }

    /// A length of time on its own, answering "For how long?".
    static func bareDuration(_ raw: String) -> Int? {
        let text = VoiceNumber.digits(in: normalized(raw)).replacingOccurrences(of: "-", with: " ")
        guard matches(#"(?:for |make it |about )?\#(length)"#, text) else { return nil }
        return VoiceDuration.seconds(in: text)
    }

    static func isYes(_ raw: String) -> Bool {
        matches(#"(?:yes|yeah|yep|yup|sure|do it|go ahead|sounds good|start it|yes start it|yeah start it|yes do it|yeah do it|yes go ahead)"#, normalized(raw))
    }

    private static func cleanName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let name = raw.replacingOccurrences(of: #"^(?:the|my|a|an|new|quick)\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !["the", "my", "a", "an", "new", "that", "this", "another", "quick", "all"].contains(name) else { return nil }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    // MARK: Weather

    private static let when = #"(right now|now|outside|today|tonight|tomorrow|this week|for the week|the week|this weekend|the weekend|(?:on |this )?(?:sunday|monday|tuesday|wednesday|thursday|friday|saturday))"#

    /// `onScreen`: a forecast is already shown, so "what about tomorrow" or "and in Seattle" is about weather.
    static func weather(_ raw: String, onScreen: Bool = false) -> VoiceWeatherQuestion? {
        let text = normalized(raw)
        let lead = #"(?:what's|what is|whats|how's|how is|show me|tell me|give me|check|get|pull up|what will|what'll)"#
        let place = #"(?:in|for|at|over in) ([a-z][a-z .'-]{1,48}?)"#
        let trail = #"(?: (?:be|look|looking|looks|like|going to be|gonna be|today's|outside))*"#
        if let g = groups(#"(?:\#(lead) )?(?:the |today's |tomorrow's )?(?:weather|forecast|weather forecast|weather report)\#(trail)(?: (?:for )?\#(when))?(?: \#(place))?(?: (?:for )?\#(when))?"#, text) {
            // "Forecast" and "this week" alone are the week; "tomorrow's weather" names its day up front.
            var day = parseWhen(g[0] ?? g[2])
            if day == nil, text.contains("tomorrow's") { day = .tomorrow }
            return question(place: g[1], when: day ?? .now, raw: raw)
        }
        if let g = groups(#"(?:what's|what is|what will|how) (?:the )?(?:temperature|temp|hot|cold|warm)(?: is it| will it be| be| going to be| like)*(?: \#(when))?(?: \#(place))?(?: \#(when))?"#, text) {
            return question(place: g[1], when: parseWhen(g[0] ?? g[2]) ?? .now, raw: raw)
        }
        let rain = #"(?:is it|will it|is it going to|is it gonna|it's going to|does it look like|do you think it will|chance of|any)(?: going to)? (?:rain|raining|be raining|be rainy|rainy|shower|showers)"#
        if let g = groups(#"\#(rain)(?: \#(when))?(?: \#(place))?(?: \#(when))?|(?:do|will|should) i (?:need|take|bring|want) (?:an |my )?umbrella(?: \#(when))?"#, text) {
            return question(place: g[1], when: parseWhen(g[0] ?? g[2] ?? g[3]) ?? .today, raw: raw, rain: true)
        }
        if onScreen {
            if let g = groups(#"(?:and |what about |how about |and what about |what's |show me )?(?:for )?\#(when)"#, text), let day = parseWhen(g[0]) {
                return VoiceWeatherQuestion(place: nil, when: day)
            }
            if let g = groups(#"(?:and |what about |how about |and what about )\#(place)(?: \#(when))?"#, text) {
                return question(place: g[0], when: parseWhen(g[1]) ?? .now, raw: raw)
            }
        }
        return nil
    }

    private static func question(place: String?, when: VoiceWeatherQuestion.When, raw: String, rain: Bool = false) -> VoiceWeatherQuestion? {
        var named = place?.trimmingCharacters(in: .whitespaces)
        if let value = named, ["here", "my area", "me", "us", "my location", "the area", "the day", "the moment", "home"].contains(value) { named = nil }
        // The name as it was said ("Portland, Oregon"), not the matching copy without punctuation.
        if let value = named {
            let words = value.split(separator: " ").map { NSRegularExpression.escapedPattern(for: String($0)) }
            if let range = raw.range(of: words.joined(separator: #"[\s,.]+"#), options: [.regularExpression, .caseInsensitive]) {
                named = String(raw[range])
            }
            // Speech recognition sometimes writes no capitals at all.
            if let spoken = named, spoken == spoken.lowercased() { named = spoken.capitalized }
            // A clause, not a place ("in case I go running").
            guard value.split(separator: " ").count <= 5, value.range(of: #"\b(?:i|we|my|our|if|when|case|trip|the)\b"#, options: .regularExpression) == nil else { return nil }
        }
        return VoiceWeatherQuestion(place: named, when: when, asksRain: rain)
    }

    private static func parseWhen(_ raw: String?) -> VoiceWeatherQuestion.When? {
        guard let raw else { return nil }
        let text = raw.replacingOccurrences(of: #"^(?:on|this) (?=[a-z]+day$)"#, with: "", options: .regularExpression)
        switch text {
        case "right now", "now", "outside": return .now
        case "today": return .today
        case "tonight": return .tonight
        case "tomorrow": return .tomorrow
        case "this week", "for the week", "the week": return .week
        case "this weekend", "the weekend": return .weekend
        default:
            return ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]
                .firstIndex(of: text).map { .weekday($0 + 1) }
        }
    }

    // MARK: The screen

    static func screen(_ raw: String) -> VoiceScreenCommand? {
        let text = normalized(raw)
        if matches(#"(?:clear|close|hide|dismiss) (?:the |that|this|it)? ?(?:screen|display|card|that|this|it)?|take (?:that|it) down"#, text),
           !text.contains("timer") { return .clear }
        if let g = groups(#"(?:go |take me |switch |bring me )?back to (?:the |my )?([a-z' ]{3,40})|(?:show|show me|bring back|bring up|pull up|open) (?:the |my )?([a-z' ]{3,40}?)(?: again)?"#, text),
           let words = g.compactMap({ $0 }).first {
            return .show(words)
        }
        return nil
    }
}
