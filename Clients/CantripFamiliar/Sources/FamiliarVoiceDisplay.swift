import Foundation

// What Familiar's voice mode has on screen. The Mac owns each display and sends it whole
// (`display.show`) or moves its step (`display.state`); a tap moves the screen at once and tells the Mac.

struct FamiliarVoiceDisplay: Equatable, Identifiable {
    struct Item: Equatable {
        var title: String
        var trailing: String?
        var detail: String?
        var seconds: Int?
        var timerName: String?
        var imageID: String?
        /// A short mark, and what the row's button says in the call.
        var badge: String?
        var say: String?
        var action: String?
        /// A web page the row opens.
        var link: URL?
    }

    struct Button: Equatable {
        let label: String
        let say: String
    }

    struct Block: Equatable {
        var type: String
        var title: String?
        var text: String?
        var detail: String?
        var plain: String = ""
        var items: [Item] = []
        var columns: [String] = []
        var rows: [[String]] = []
        var fraction: Double?
        var buttons: [Button] = []
        var imageID: String?

        /// How to draw it. A block this app doesn't know becomes the closest one it does, by what it
        /// carries, and its plain text when it carries nothing else: never raw data, never nothing.
        var drawnType: String {
            switch type {
            case "heading", "text": if text?.isEmpty == false { return type }
            case "list", "checklist", "steps", "facts": if !items.isEmpty { return type }
            case "table": if !rows.isEmpty { return type }
            case "stat": if text?.isEmpty == false { return type }
            case "progress": if fraction != nil { return type }
            case "buttons": if !buttons.isEmpty { return type }
            case "image": if imageID != nil { return type }
            default: break
            }
            if !items.isEmpty { return "list" }
            if !rows.isEmpty { return "table" }
            if !buttons.isEmpty { return "buttons" }
            return "plain"
        }
    }

    var id: String
    var kind: String
    var title: String
    var subtitle: String?
    var complete = true
    var step: Int?
    var focus: String?
    var blocks: [Block] = []
    var weather: CantripWeatherCard?
    var card: CantripCard?
    /// Checked cards under the blocks: the map for a list of places.
    var cards: [CantripCard] = []
    /// A saved Cantrip Space to open here.
    var spaceID: String?

    static let timersID = "timers"

    var steps: [Item] { blocks.first { $0.type == "steps" }?.items ?? [] }
    var isTimers: Bool { kind == "timer" }
    /// Nothing to draw yet: only its title has arrived.
    var isLoading: Bool { !complete && blocks.isEmpty && weather == nil && card == nil && cards.isEmpty }

    var symbol: String {
        switch kind {
        case "steps": return "list.number"
        case "menu": return "fork.knife"
        case "cart": return "cart"
        case "choice": return "questionmark.circle"
        case "weather": return weather?.current?.symbol ?? "cloud.sun"
        case "timer": return "timer"
        case "compare": return "rectangle.split.2x1"
        case "facts": return "info.circle"
        case "schedule": return "calendar"
        case "space": return "square.grid.2x2"
        case "answer": return cards.contains { $0.type == "places" } ? "map" : "text.bubble"
        default: return card != nil ? "square.text.square" : "list.bullet"
        }
    }

    init(id: String, kind: String, title: String, complete: Bool = true) {
        self.id = id
        self.kind = kind
        self.title = title
        self.complete = complete
    }

    init?(_ object: [String: Any]) {
        guard let id = object["id"] as? String, !id.isEmpty else { return nil }
        self.id = id
        kind = object["kind"] as? String ?? "list"
        title = Self.text(object["title"]) ?? kind.capitalized
        subtitle = Self.text(object["subtitle"])
        complete = object["complete"] as? Bool ?? true
        step = object["step"] as? Int
        focus = object["focus"] as? String
        blocks = (object["blocks"] as? [[String: Any]] ?? []).map(Self.block)
        weather = Self.decode(object["weather"])
        card = Self.decode(object["card"])
        cards = (object["cards"] as? [Any] ?? []).compactMap { Self.decode($0) }
        spaceID = Self.text(object["spaceId"])
    }

    private static func block(_ object: [String: Any]) -> Block {
        var block = Block(type: object["type"] as? String ?? "")
        block.title = text(object["title"])
        block.text = text(object["text"])
        block.detail = text(object["detail"])
        block.plain = text(object["plain"]) ?? [block.title, block.text, block.detail].compactMap { $0 }.joined(separator: "\n")
        block.items = (object["items"] as? [[String: Any]] ?? []).compactMap { item in
            guard let title = text(item["title"]) else { return nil }
            return Item(title: title, trailing: text(item["trailing"]), detail: text(item["detail"]),
                        seconds: (item["seconds"] as? Int).flatMap { $0 > 0 ? $0 : nil },
                        timerName: text(item["timerName"]), imageID: text(item["imageId"]),
                        badge: text(item["badge"]), say: text(item["say"]), action: text(item["action"]),
                        link: text(item["link"]).flatMap(webPage))
        }
        block.columns = object["columns"] as? [String] ?? []
        block.rows = object["rows"] as? [[String]] ?? []
        block.fraction = (object["fraction"] as? NSNumber).map { min(1, max(0, $0.doubleValue)) }
        block.buttons = (object["buttons"] as? [[String: Any]] ?? []).compactMap { button in
            guard let label = text(button["label"]), let say = text(button["say"]) else { return nil }
            return Button(label: label, say: say)
        }
        block.imageID = text(object["imageId"])
        return block
    }

    /// The Mac sends public pages only; anything else isn't opened here either.
    private static func webPage(_ raw: String) -> URL? {
        guard let url = URL(string: raw), ["https", "http"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
        return url
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    private static func decode<T: Decodable>(_ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

/// The voice screen's displays: what is up now, and the last few to go back to.
@MainActor
final class FamiliarVoiceDisplays: ObservableObject {
    static let maximumRecent = 4

    @Published private(set) var current: FamiliarVoiceDisplay?
    /// Newest first, without the current one.
    @Published private(set) var recent: [FamiliarVoiceDisplay] = []

    /// Messages for the Mac.
    var send: ([String: Any]) -> Void = { _ in }
    let timers: FamiliarTimers

    init(timers: FamiliarTimers) {
        self.timers = timers
    }

    func handle(_ json: String) {
        guard let event = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "display.show":
            guard let display = (event["display"] as? [String: Any]).flatMap(FamiliarVoiceDisplay.init) else { return }
            show(display)
        case "display.state":
            guard let id = event["id"] as? String, let step = event["step"] as? Int else { return }
            if current?.id != id, let known = recent.first(where: { $0.id == id }) { show(known) }
            setStep(step, id: id)
        case "display.clear":
            retire()
            current = nil
        case "timer.command":
            timers.run(event)
        default:
            break
        }
    }

    /// A tap on a step: the screen moves now, the Mac follows.
    func tapStep(_ step: Int) {
        guard let current, step != current.step, current.steps.indices.contains(step) else { return }
        setStep(step, id: current.id)
        send(["type": "display.step", "id": current.id, "step": step])
    }

    func open(_ id: String) {
        guard let display = recent.first(where: { $0.id == id }) else { return }
        show(display)
        send(["type": "display.focus", "id": id])
    }

    func openTimers() {
        guard current?.isTimers != true else { return }
        show(recent.first { $0.isTimers } ?? FamiliarVoiceDisplay(id: FamiliarVoiceDisplay.timersID, kind: "timer", title: "Timers"))
        send(["type": "display.focus", "id": FamiliarVoiceDisplay.timersID])
    }

    /// Drawn on screen, for the Mac's turn timing.
    func drawn() { send(["type": "display.drawn"]) }

    private func setStep(_ step: Int, id: String) {
        guard current?.id == id, current?.steps.indices.contains(step) == true else { return }
        current?.step = step
    }

    private func show(_ display: FamiliarVoiceDisplay) {
        // Out of the list first, so swapping it with the current one pushes nothing off the end.
        recent.removeAll { $0.id == display.id }
        if current?.id != display.id { retire() }
        current = display
    }

    private func retire() {
        guard let old = current, !old.isLoading, old.kind != "choice" else { return }
        recent.removeAll { $0.id == old.id }
        recent.insert(old, at: 0)
        recent = Array(recent.prefix(Self.maximumRecent))
    }
}
