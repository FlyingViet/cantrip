import Foundation

/// Where the user of a voice call is: the city or address they said, or else their phone's shared location.
/// Neither known means asking them. The Mac's own city never stands in for food, rides or places near them.
/// In memory for the call only. Used on the relay session's queue.
final class VoiceWhereabouts {
    /// A place said this long before the call still counts as this conversation's.
    static let conversationWindow: TimeInterval = 6 * 3_600

    /// The user's words. They win over everything until another place is said.
    var stated: String?
    /// The phone's shared location, "Toronto, ON, Canada (43.65, -79.38)"; nil while sharing is off.
    private(set) var phone: String?

    var place: String? { stated ?? phone }

    func usePhone(_ location: RemoteClientLocation?) {
        phone = location.map { location in
            [location.label, "(\(location.coordinates))"].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// False while the turn came from a button: the model wrote its words, so a place in them wasn't said.
    var isSpeech = true

    /// Takes a place from what the user said. Returns whether they said one.
    @discardableResult
    func hear(_ words: String) -> Bool {
        guard isSpeech else { return false }
        if VoiceStatedPlace.wantsPhoneLocation(words) {
            stated = nil
            return false
        }
        guard let place = VoiceStatedPlace.find(in: words) else { return false }
        stated = place
        return true
    }

    /// What the conversation already said before this call, oldest first.
    func hear(earlier turns: [DuplexVoiceTurn], now: Date = Date()) {
        guard stated == nil else { return }
        for turn in turns where turn.source != .delegation && now.timeIntervalSince(turn.timestamp) < Self.conversationWindow {
            // Handed-over work and button taps are kept as the user's messages, in the model's words.
            guard !DuplexVoiceConversationContext.isDelegated(turn.user), !turn.user.hasPrefix(Self.tappedPrefix) else { continue }
            hear(turn.user)
        }
    }

    private static let tappedPrefix = "(Tapped"

    /// What the call remembers of a turn: a tap says it was one.
    func remembered(_ words: String) -> String {
        isSpeech || words.hasPrefix(Self.tappedPrefix) ? words : "\(Self.tappedPrefix): \(words))"
    }

    /// For the voice brain and for work handed to Cantrip: the place that was said, so it reaches the search
    /// even when the turn that said it is no longer among the recent ones.
    var note: String? {
        stated.map {
            "[The user said where they are or want delivery to: \"\($0)\". Use it for food delivery (as uber_eats_search's `address`), "
                + "rides, weather and places near them, instead of their device's location, the Mac's or a saved address, "
                + "and name it in any request you hand on.]"
        }
    }
}

/// Finds the place in "I'm in Toronto", "deliver to 100 Queen Street West, Toronto" or "Thai food in San Jose".
enum VoiceStatedPlace {
    private static let filler = #"(?:actually|currently|now|right now|still|really|staying|visiting|here|over|out|back|just|down|up)"#
    private static let lead = [
        #"\b(?:i'm|i am|im|we're|we are) (?:\#(filler) )*(?:in|at|near|visiting) "#,
        #"\b(?:my|our|the) (?:delivery |current |hotel |hotel's )?(?:address|location|city) (?:is|should be) (?:in |at |near )?"#,
        #"\b(?:change|set|switch|update) (?:it|(?:the|my) (?:delivery )?(?:address|location|city)) to "#,
        #"\bdeliver(?:ed|y|ing)? (?:it |that |this |food )?(?:to|in|near|at) "#,
    ]
    /// Only in words about food, rides or places: "in Toronto" alone can be about anything.
    private static let near = #"\b(?:in|near|around) "#
    private static let topic = #"\b(?:uber ?eats|food|restaurants?|delivery|takeout|eat|pizza|sushi|ramen|burgers?|tacos?|thai|indian|chinese|coffee|cafes?|dinner|lunch|breakfast)\b"#

    /// Lowercase words that end a place's name. ", ON" is Ontario, "on uber eats" isn't.
    private static let end = #"[,]?\s+(?:and|but|so|not|now|right|today|tonight|tomorrow|for|on|from|which|where|because|if|can|could|would|what|find|show|get|is|are|please|this|next|until|with|using|instead|rather|that|since|at the moment|currently|actually|look|looking|search|order|thanks|thank)\b.*$"#
    private static let notPlaces: Set<String> = [
        "the", "a", "an", "my", "our", "your", "his", "her", "their", "this", "that", "it", "here", "there", "home", "work", "bed", "me", "us", "mood", "front",
        "charge", "town", "class", "between", "love", "trouble", "pain", "line", "case", "general", "person", "touch", "need", "about", "least", "all", "some",
        "school", "traffic", "meetings", "uber", "advance", "season", "stock", "fact", "order", "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "english", "spanish",
        "no", "nope", "not", "never", "thanks", "thank", "forget", "stop", "more", "way", "ones", "something", "anything", "somewhere",
        "thai", "indian", "chinese", "japanese", "korean", "mexican", "italian", "greek", "vietnamese", "french", "american", "pizza", "sushi", "ramen", "burgers",
        "tacos", "coffee", "nearby", "wrong", "saved", "different", "same", "one", "two", "five", "ten", "half", "bulk", "total", "which", "what", "where",
    ]
    private static let options: String.CompareOptions = [.regularExpression, .caseInsensitive]

    static func find(in raw: String) -> String? {
        let text = tidy(raw)
        var found: (at: String.Index, place: String)?
        func look(_ pattern: String) {
            var from = text.startIndex
            while let match = text.range(of: pattern, options: options, range: from..<text.endIndex) {
                from = match.upperBound
                // "When I'm in Paris" isn't now.
                let before = text[..<match.lowerBound].lowercased()
                guard before.range(of: #"\b(?:when|if|once|until|before|after|whenever|tomorrow|next \w+),? $"#, options: .regularExpression) == nil,
                      before.range(of: #"\bnot $"#, options: .regularExpression) == nil,
                      let place = name(String(text[match.upperBound...]), of: text) else { continue }
                if found == nil || match.lowerBound >= found!.at { found = (match.lowerBound, place) }
            }
        }
        lead.forEach(look)
        if found == nil, text.range(of: topic, options: options) != nil,
           text.range(of: #"\b(?:weather|forecast|temperature)\b"#, options: options) == nil { look(near) }
        return found?.place
    }

    /// The whole answer to "Where should it be delivered?".
    static func answer(_ raw: String) -> String? {
        if let place = find(in: raw) { return place }
        let text = tidy(raw).replacingOccurrences(of: #"^(?:(?:it's|it is|to|in|at|near|try|use|uh|um|no|okay|ok|so|let's say|say|deliver to|how about|what about)[, ]+)+"#, with: "", options: options)
        guard text.range(of: #"^(?:what|how|who|when|why|where|is|are|do|does|can|show|play|set|start|tell|open|never|nothing|call|send|next|pause|yes|yeah|yep|sure|turn|i|i'm|find|add|cancel|stop|thanks?|hello|hey)\b"#, options: options) == nil,
              text.range(of: #"\b(?:i|you|it|location|sharing)\b"#, options: options) == nil else { return nil }
        return name(text, of: text)
    }

    /// "No, Toronto", "what about in San Jose", "try Toronto instead", with restaurants on screen.
    static func correction(_ raw: String) -> String? {
        let text = tidy(raw)
        for lead in [#"^(?:(?:no|nope|sorry|wait|actually|not \w+(?: \w+)?)[,.]? )*(?:(?:what|how) about |try |search |look |check |do |show me |and )?(?:in|near|around) "#,
                     #"^(?:no|nope|sorry|wrong (?:city|place|address)|i meant|i said)[,.]? (?:(?:it's|i meant|i said|try|use) )?"#] {
            if let match = text.range(of: lead, options: options), let place = name(String(text[match.upperBound...]), of: text) { return place }
        }
        return nil
    }

    /// "Use my location", "where I am": the phone's place again.
    static func wantsPhoneLocation(_ raw: String) -> Bool {
        tidy(raw).range(of: #"\b(?:use|near|at|to|around) (?:my (?:current |phone's |phone )?location|where i am)\b|\bi (?:turned|switched) (?:it|(?:my |the )?(?:share )?location(?: sharing)?) on\b|\bi (?:turned|switched) on (?:it|(?:my |the )?(?:share )?location(?: sharing)?)\b"#, options: options) != nil
    }

    /// The text without the place, so a city never becomes a search word.
    static func removing(_ place: String, from raw: String) -> String {
        let pattern = #"\s*\b(?:(?:i'm|i am|im|we're|we are)\s+)?(?:in|near|around|at|to)?\s*"# + place.split { !$0.isLetter && !$0.isNumber }
            .map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"[^\p{L}\p{N}]+"#) + #"\b"#
        return tidy(raw).replacingOccurrences(of: pattern, with: " ", options: options)
    }

    private static func tidy(_ raw: String) -> String {
        raw.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func name(_ rest: String, of whole: String) -> String? {
        var text = rest
        // A sentence's end, but not the dot of "St. Louis".
        if let stop = text.range(of: #"[?!;:]|(?<!\b(?:St|Ste|Ft|Mt|Ave|Dr|Rd|W|E|N|S))\.(?:\s|$)"#, options: options) { text = String(text[..<stop.lowerBound]) }
        text = text.replacingOccurrences(of: end, with: "", options: .regularExpression)
        // "100 Queen Street in Toronto".
        text = text.replacingOccurrences(of: #",? in (?=\S)"#, with: ", ", options: .regularExpression)
        // Speech recognition capitalises names, so where it wrote capitals, a name has one.
        let hasCapitals = whole.dropFirst().contains { $0.isUppercase } || whole.first?.isUppercase == true
        var parts: [String] = []
        for part in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
            let isName = part.first?.isNumber == true || part.first?.isUppercase == true
            if parts.isEmpty { guard isName || !hasCapitals else { return nil } } else if !isName { break }
            parts.append(part)
        }
        let place = parts.prefix(5).joined(separator: ", ").trimmingCharacters(in: CharacterSet(charactersIn: " .,'-"))
        let words = place.split(separator: " ")
        guard let first = words.first, (1...10).contains(words.count), place.count <= 100,
              !notPlaces.contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)),
              place.allSatisfy({ $0.isLetter || $0.isNumber || " ,.'-#/".contains($0) }) else { return nil }
        // "At 5 PM", "in 10 minutes": a number starts a street address or a ZIP code.
        if first.first?.isNumber == true {
            guard place.range(of: #"^\d+[A-Za-z]?(?:-\d+)? (?!(?:am|pm|a\.m|p\.m|minutes?|hours?|days?|weeks?|months?|years?|o'clock|seconds?|dollars?|miles?|blocks?|percent)\b)[\p{L}\p{N}]|^\d+(?:st|nd|rd|th) |^\d{5}$"#, options: options) != nil else { return nil }
        }
        return place
    }
}
