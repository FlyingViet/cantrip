import Foundation

// What a full-duplex voice session shows while it talks.
//
// One general mechanism: a display is a title and a list of general blocks any topic can use, plus
// an optional native payload (weather, timers, a card) for the few kinds with behaviour of their
// own. Every block also carries its plain text, so a client that doesn't know a kind or a block
// still draws something readable. The host owns the display and its current step; clients draw
// full snapshots (`display.show`) and small moves (`display.state`).

struct VoiceDisplayBlock: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        var title: String
        var trailing: String?
        var detail: String?
        /// steps: how long the step takes, when the answer gave a time (offers a timer).
        var seconds: Int?
        /// steps: the timer's name.
        var timerName: String?
        /// A short mark: "#1 most liked".
        var badge: String?
        /// A photo cached on this Mac, and where it came from (never sent to clients).
        var imageID: String?
        var imageURL: String?
        /// What tapping the row says, and the word on its button.
        var say: String?
        var action: String?
        /// A public web page the row opens.
        var link: String?

        var json: [String: Any] {
            var object: [String: Any] = ["title": title]
            object["trailing"] = trailing
            object["detail"] = detail
            object["seconds"] = seconds
            object["timerName"] = timerName
            object["badge"] = badge
            object["imageId"] = imageID
            object["say"] = say
            object["action"] = action
            object["link"] = link
            return object
        }

        var plain: String { [title, trailing, detail].compactMap { $0 }.joined(separator: ", ") }
    }

    struct Button: Equatable, Sendable {
        var label: String
        /// Sent back as if the user had said it, so a button can do nothing a voice request can't.
        var say: String
        var json: [String: Any] { ["label": label, "say": say] }
    }

    /// heading, text, list, checklist, steps, facts, table, stat, progress or buttons.
    var type: String
    var title: String?
    var text: String?
    var detail: String?
    var items: [Item] = []
    var columns: [String] = []
    var rows: [[String]] = []
    var fraction: Double?
    var buttons: [Button] = []

    init(_ type: String, title: String? = nil, text: String? = nil, detail: String? = nil) {
        self.type = type
        self.title = title
        self.text = text
        self.detail = detail
    }

    /// The block as text: what a client draws when it doesn't know the block.
    var plain: String {
        var lines: [String] = []
        if let title { lines.append(title) }
        if let text { lines.append(text) }
        if let detail { lines.append(detail) }
        for (index, item) in items.enumerated() {
            lines.append((type == "steps" ? "\(index + 1). " : "• ") + item.plain)
        }
        if !columns.isEmpty { lines.append(columns.joined(separator: " | ")) }
        lines += rows.map { $0.joined(separator: " | ") }
        return lines.joined(separator: "\n")
    }

    var json: [String: Any] {
        var object: [String: Any] = ["type": type, "plain": plain]
        object["title"] = title
        object["text"] = text
        object["detail"] = detail
        object["fraction"] = fraction
        if !items.isEmpty { object["items"] = items.map(\.json) }
        if !columns.isEmpty { object["columns"] = columns }
        if !rows.isEmpty { object["rows"] = rows }
        if !buttons.isEmpty { object["buttons"] = buttons.map(\.json) }
        return object
    }
}

struct VoiceDisplay: Equatable, Sendable {
    var id: String
    /// "steps", "weather", "timer", "list", "facts", "compare", … A client that doesn't know a kind draws the blocks.
    var kind: String
    var title: String
    var subtitle: String?
    /// False while it is still being filled in.
    var complete = false
    /// The step being followed, for a display with a steps block.
    var step: Int?
    var blocks: [VoiceDisplayBlock] = []
    /// `WeatherCard.snapshot`, for kind "weather", and which part was asked about.
    var weather: WeatherCard?
    var focus: String?
    /// A verified card (Uber Eats, …) drawn with the client's card renderer.
    var card: CardDocument?
    /// Verified cards drawn after the blocks: the map for a list of places. An app that doesn't know
    /// them still draws the blocks.
    var cards: [CardDocument] = []
    /// A saved Cantrip Space, opened by the client's own Space screen (kind "space").
    var spaceID: String?

    var steps: [VoiceDisplayBlock.Item] { blocks.first { $0.type == "steps" }?.items ?? [] }

    var json: [String: Any] {
        var object: [String: Any] = [
            "id": id, "kind": kind, "title": title, "complete": complete, "blocks": blocks.map(\.json),
        ]
        object["subtitle"] = subtitle
        object["step"] = step
        object["focus"] = focus
        if let weather { object["weather"] = weather.snapshot }
        if let card { object["card"] = card.snapshot }
        if !cards.isEmpty { object["cards"] = cards.map(\.snapshot) }
        object["spaceId"] = spaceID
        return object
    }
}

// MARK: - The brain's tag

/// `[[SHOW: kind | Title | subtitle` followed by one line per piece of content and `]]`. It is lines,
/// not JSON, so the frame can be shown as soon as the tag opens and each line as soon as it is written.
enum VoiceDisplayTagEvent: Equatable, Sendable {
    case open(String)
    case line(String)
    case close
}

/// Splits a tag's characters into those events. `append` returns true once the tag closed.
struct VoiceDisplayTagReader: Sendable {
    private var buffer = ""
    private var opened = false

    mutating func append(_ character: Character, into events: inout [VoiceDisplayTagEvent]) -> Bool {
        if character.isNewline {
            flush(into: &events)
            return false
        }
        buffer.append(character)
        guard buffer.hasSuffix("]]") else { return false }
        buffer.removeLast(2)
        finish(into: &events)
        return true
    }

    mutating func finish(into events: inout [VoiceDisplayTagEvent]) {
        flush(into: &events)
        if opened { events.append(.close) }
    }

    private mutating func flush(into events: inout [VoiceDisplayTagEvent]) {
        let line = buffer.trimmingCharacters(in: .whitespaces)
        buffer = ""
        if !opened {
            // The header may start on the line after the marker.
            guard !line.isEmpty else { return }
            opened = true
            events.append(.open(line))
        } else if !line.isEmpty {
            events.append(.line(line))
        }
    }
}

/// Builds a display from the tag's lines.
enum VoiceDisplayGrammar {
    static let maximumLines = 80
    static let maximumText = 400

    static func fields(_ raw: String) -> [String] {
        raw.split(separator: "|", omittingEmptySubsequences: false)
            .map { clean(String($0)) }
    }

    static func clean(_ raw: String) -> String {
        let plain = raw.replacingOccurrences(of: #"[*_`#]+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(plain.prefix(maximumText))
    }

    static func header(_ raw: String) -> (kind: String, title: String, subtitle: String?) {
        let parts = fields(raw)
        guard parts.count > 1 else { return ("text", parts.first.flatMap { $0.isEmpty ? nil : $0 } ?? "", nil) }
        let kind = parts[0].lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return (kind.isEmpty ? "text" : kind, parts[1], parts.count > 2 ? value(parts, 2) : nil)
    }

    /// A row's web page, written as its own last field. Kept only when a tool returned that address;
    /// the row stays either way.
    static func takeLink(from raw: String, sources: [String]) -> (line: String, link: String?) {
        guard let match = raw.range(of: #"\s*\|\s*(https?://\S+)\s*$"#, options: .regularExpression) else { return (raw, nil) }
        let url = raw[match].trimmingCharacters(in: CharacterSet(charactersIn: "| \t"))
        let isKnown = sources.contains { source in
            // The whole address: "example.com/a" isn't in "example.com/about".
            var rest = source[...]
            while let found = rest.range(of: url) {
                let next = source[found.upperBound...].first
                if next == nil || !(next!.isLetter || next!.isNumber || "/-_%?=&#~+".contains(next!)) { return true }
                rest = source[found.upperBound...]
            }
            return false
        }
        return (String(raw[..<match.lowerBound]), isKnown ? AnswerDisplay.safeLink(url) : nil)
    }

    /// Adds one line to `blocks`. An unknown key is kept as text rather than dropped.
    static func apply(_ raw: String, link: String? = nil, to blocks: inout [VoiceDisplayBlock]) {
        guard let colon = raw.firstIndex(of: ":") else {
            let text = clean(raw)
            if !text.isEmpty { blocks.append(VoiceDisplayBlock("text", text: text)) }
            return
        }
        let key = raw[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let rest = String(raw[raw.index(after: colon)...])
        let parts = fields(rest)
        // A comparison's first heading is usually blank: "columns: | Train | Plane".
        let isTable = key == "columns" || (key == "row" && blocks.last?.type == "table")
        guard let first = parts.first, !first.isEmpty || (isTable && parts.contains { !$0.isEmpty }) else { return }

        func addItem(_ item: VoiceDisplayBlock.Item, to type: String) {
            if let last = blocks.indices.last, blocks[last].type == type { blocks[last].items.append(item) } else {
                var block = VoiceDisplayBlock(type)
                block.items = [item]
                blocks.append(block)
            }
        }

        switch key {
        case "heading": blocks.append(VoiceDisplayBlock("heading", text: first))
        case "text", "note": blocks.append(VoiceDisplayBlock("text", text: first))
        case "list", "checklist": blocks.append(VoiceDisplayBlock(key, title: first))
        case "facts": blocks.append(VoiceDisplayBlock("facts", title: first))
        case "item":
            var item = VoiceDisplayBlock.Item(title: first, trailing: value(parts, 1), detail: value(parts, 2))
            item.link = link
            addItem(item, to: blocks.last?.type == "checklist" ? "checklist" : "list")
        case "ingredient", "material":
            // The same block whatever came between, titled so the screen can say what it is.
            let title = key == "ingredient" ? "Ingredients" : "What you need"
            let item = VoiceDisplayBlock.Item(title: first, trailing: value(parts, 1))
            if let index = blocks.firstIndex(where: { $0.type == "checklist" && $0.title == title }) {
                blocks[index].items.append(item)
            } else {
                var block = VoiceDisplayBlock("checklist", title: title)
                block.items = [item]
                blocks.append(block)
            }
        case "step":
            let seconds = value(parts, 1).flatMap(VoiceDuration.seconds(in:)) ?? VoiceDuration.onlySeconds(in: first)
            let item = VoiceDisplayBlock.Item(title: first, seconds: seconds, timerName: seconds == nil ? nil : value(parts, 2))
            // One steps block per display, so "step 4" always means one thing.
            if let index = blocks.firstIndex(where: { $0.type == "steps" }) {
                blocks[index].items.append(item)
            } else {
                var block = VoiceDisplayBlock("steps", title: "Steps")
                block.items = [item]
                blocks.append(block)
            }
        case "fact":
            guard parts.count > 1 else { return blocks.append(VoiceDisplayBlock("text", text: first)) }
            addItem(.init(title: first, trailing: value(parts, 1), detail: value(parts, 2)), to: "facts")
        case "columns":
            var block = VoiceDisplayBlock("table")
            block.columns = Array(parts.prefix(5))
            blocks.append(block)
        case "row":
            if let last = blocks.indices.last, blocks[last].type == "table" {
                let width = blocks[last].columns.count
                let cells = Array(parts.prefix(width))
                blocks[last].rows.append(cells + Array(repeating: "", count: max(0, width - cells.count)))
            } else {
                addItem(.init(title: first, trailing: value(parts, 1), detail: value(parts, 2)), to: "list")
            }
        case "stat": blocks.append(VoiceDisplayBlock("stat", title: value(parts, 1), text: first, detail: value(parts, 2)))
        case "progress":
            var block = VoiceDisplayBlock("progress", title: first, detail: value(parts, 1))
            if let percent = value(parts, 1)?.replacingOccurrences(of: "%", with: ""), let number = Double(percent) {
                block.fraction = min(1, max(0, number / 100))
            }
            blocks.append(block)
        case "button":
            let button = VoiceDisplayBlock.Button(label: String(first.prefix(40)), say: value(parts, 1) ?? first)
            if let last = blocks.indices.last, blocks[last].type == "buttons" { blocks[last].buttons.append(button) } else {
                var block = VoiceDisplayBlock("buttons")
                block.buttons = [button]
                blocks.append(block)
            }
        default:
            let text = clean(raw)
            if !text.isEmpty { blocks.append(VoiceDisplayBlock("text", text: text)) }
        }
    }

    private static func value(_ parts: [String], _ index: Int) -> String? {
        guard parts.indices.contains(index), !parts[index].isEmpty else { return nil }
        return parts[index]
    }
}

/// Every figure a display shows must come from the answer. When tools ran, a line of data whose
/// numbers are in neither their output, what was said, nor what the user asked is left out. (A
/// recipe's own lines are the answer itself and stay: dropping an ingredient would be worse.)
enum VoiceDisplayGrounding {
    static let checkedKeys: Set<String> = ["item", "fact", "row", "stat", "progress"]

    static func isGrounded(_ line: String, sources: [String]) -> Bool {
        guard let colon = line.firstIndex(of: ":"),
              checkedKeys.contains(line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()) else { return true }
        let tokens = numbers(in: String(line[line.index(after: colon)...]))
        guard !tokens.isEmpty else { return true }
        let known = known(in: sources)
        return tokens.allSatisfy(known.contains)
    }

    /// The sources' numbers, each also rounded, and their 24-hour times as a 12-hour clock says them.
    static func known(in sources: [String]) -> Set<Double> {
        var known = Set<Double>()
        for source in sources {
            for value in numbers(in: source) { known.formUnion([value, value.rounded()]) }
            guard let clock = try? NSRegularExpression(pattern: #"(?<!\d)([01]?\d|2[0-3]):([0-5]\d)"#) else { continue }
            for match in clock.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                if let hour = Range(match.range(at: 1), in: source).flatMap({ Int(source[$0]) }) {
                    known.insert(Double(hour % 12 == 0 ? 12 : hour % 12))
                }
            }
        }
        return known
    }

    static func numbers(in text: String) -> [Double] {
        let plain = text.replacingOccurrences(of: #"(?<=\d),(?=\d{3})"#, with: "", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?"#) else { return [] }
        return regex.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).compactMap { match in
            Range(match.range, in: plain).flatMap { Double(plain[$0]) }
        }
    }
}

// MARK: - Durations

/// Spoken and written lengths of time: "10 minutes", "an hour and a half", "90 seconds", "ten minute".
enum VoiceDuration {
    static let maximum = 24 * 3_600
    private static let unitPattern = #"hours?|hrs?|minutes?|mins?|seconds?|secs?"#

    static func seconds(in raw: String) -> Int? {
        let text = VoiceNumber.digits(in: raw.lowercased().replacingOccurrences(of: "-", with: " "))
            .replacingOccurrences(of: #"\bhalf an? hour\b"#, with: "30 minutes", options: .regularExpression)
            .replacingOccurrences(of: #"\bhalf an? minute\b"#, with: "30 seconds", options: .regularExpression)
            .replacingOccurrences(of: #"(\d+) and an? half (hour|minute)"#, with: "$1.5 $2", options: .regularExpression)
            .replacingOccurrences(of: #"\ban? (hour|minute|second)\b"#, with: "1 $1", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(\#(unitPattern))\b(\s+and\s+a\s+half)?"#) else { return nil }
        var total = 0.0
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let number = Range(match.range(at: 1), in: text).flatMap({ Double(text[$0]) }),
                  let unit = Range(match.range(at: 2), in: text).map({ text[$0] }) else { continue }
            let scale: Double = unit.hasPrefix("h") ? 3_600 : (unit.hasPrefix("m") ? 60 : 1)
            total += (number + (match.range(at: 3).location == NSNotFound ? 0 : 0.5)) * scale
        }
        let seconds = Int(total.rounded())
        return (1...maximum).contains(seconds) ? seconds : nil
    }

    /// A step's own time, only when it names exactly one ("simmer for 10 minutes", not "8 to 10
    /// minutes, then 2 more").
    static func onlySeconds(in raw: String) -> Int? {
        let text = VoiceNumber.digits(in: raw.lowercased())
        guard let regex = try? NSRegularExpression(pattern: #"(\d+(?:\.\d+)?\s*(?:to|-|–|or)\s*)?\d+(?:\.\d+)?\s*(?:\#(unitPattern))\b"#) else { return nil }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard matches.count == 1, matches[0].range(at: 1).location == NSNotFound,
              let range = Range(matches[0].range, in: text) else { return nil }
        return seconds(in: String(text[range]))
    }

    /// "10 minutes", "1 hour 5 minutes", "45 seconds".
    static func spoken(_ seconds: Int) -> String {
        let parts = [(seconds / 3_600, "hour"), (seconds % 3_600 / 60, "minute"), (seconds % 60, "second")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return parts.isEmpty ? "0 seconds" : parts.joined(separator: " ")
    }

    /// "10 minute", for "10 minute timer".
    static func adjective(_ seconds: Int) -> String {
        spoken(seconds).replacingOccurrences(of: #"(hour|minute|second)s"#, with: "$1", options: .regularExpression)
    }
}

/// Speech recognition writes "four" or "4"; commands read digits.
enum VoiceNumber {
    private static let ones = ["zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
                               "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13,
                               "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
                               "eighty": 80, "ninety": 90]
    private static let ordinals = ["first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6,
                                   "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10]

    static func digits(in text: String) -> String {
        var output: [String] = []
        var pendingTens: Int?
        for word in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            if let value = tens[word] {
                if let pending = pendingTens { output.append(String(pending)) }
                pendingTens = value
                continue
            }
            if let value = ones[word] {
                if let pending = pendingTens, (1...9).contains(value) {
                    output.append(String(pending + value))
                    pendingTens = nil
                    continue
                }
                if let pending = pendingTens { output.append(String(pending)); pendingTens = nil }
                output.append(String(value))
                continue
            }
            if let pending = pendingTens { output.append(String(pending)); pendingTens = nil }
            output.append(word)
        }
        if let pending = pendingTens { output.append(String(pending)) }
        return output.joined(separator: " ")
    }

    static func ordinal(_ word: String) -> Int? { ordinals[word] }
}
