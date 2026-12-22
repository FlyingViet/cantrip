import Foundation

/// The spoken half of a weather display. Every figure is read off the same `WeatherCard` the screen
/// draws, so what is said and what is shown can't differ.
enum VoiceWeatherAnswer {
    /// Nil when this forecast doesn't cover what was asked (the voice brain answers instead).
    static func spoken(_ question: VoiceWeatherQuestion, card: WeatherCard, now: Date = Date()) -> String? {
        guard card.isAvailable, let current = card.current, let today = card.days.first else { return nil }
        let place = shortPlace(card.place)
        let zone = card.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone

        if question.asksRain {
            let day: WeatherCard.Day
            let name: String
            switch question.when {
            case .now, .today: (day, name) = (today, "today")
            case .tomorrow:
                guard card.days.count > 1 else { return nil }
                (day, name) = (card.days[1], "tomorrow")
            case .weekday(let weekday):
                guard let found = self.day(weekday, in: card, calendar: calendar, now: now) else { return nil }
                (day, name) = (found, "on " + calendar.weekdaySymbols[weekday - 1])
            case .week:
                guard let likely = wettest(card) else { return nil }
                return likely.chance >= 20
                    ? "In \(place), rain is most likely \(likely.name), at \(likely.chance) percent."
                    : "It looks dry in \(place) this week. The highest chance of rain is \(likely.chance) percent."
            case .tonight, .weekend: return nil
            }
            guard let chance = day.precipitationChance else { return nil }
            let verdict = chance >= 50 ? "Yes, probably." : (chance >= 20 ? "Maybe." : "Probably not.")
            return "\(verdict) There's a \(chance) percent chance of rain \(name) in \(place)."
        }

        switch question.when {
        case .now, .today:
            return "It's \(current.temperature) degrees and \(condition(current.code)) in \(place). "
                + "Today's high is \(today.high) and the low is \(today.low)\(chance(today))."
        case .tomorrow:
            guard card.days.count > 1 else { return nil }
            return sentence(card.days[1], name: "Tomorrow", place: place)
        case .weekday(let weekday):
            guard let day = day(weekday, in: card, calendar: calendar, now: now) else { return nil }
            return sentence(day, name: calendar.weekdaySymbols[weekday - 1], place: place)
        case .weekend:
            let days = [7, 1].compactMap { day($0, in: card, calendar: calendar, now: now) }
            guard days.count == 2 else { return nil }
            return "This weekend in \(place), Saturday is \(condition(days[0].code)) with a high of \(days[0].high), "
                + "and Sunday is \(condition(days[1].code)) with a high of \(days[1].high)."
        case .week:
            let days = card.days.prefix(7)
            guard days.count > 2, let coolest = days.map(\.high).min(), let warmest = days.map(\.high).max() else { return nil }
            var text = coolest == warmest
                ? "This week in \(place), highs stay around \(warmest)."
                : "This week in \(place), highs run from \(coolest) to \(warmest)."
            if let likely = wettest(card), likely.chance >= 20 {
                text += " Rain is most likely \(likely.name), at \(likely.chance) percent."
            }
            return text
        case .tonight:
            let hours = card.hours.filter { [18, 19, 20, 21, 22, 23, 0, 1, 2, 3, 4, 5].contains(calendar.component(.hour, from: $0.time)) }
            guard hours.count >= 3, let low = hours.min(by: { $0.temperature < $1.temperature }) else { return nil }
            let wet = hours.compactMap(\.precipitationChance).max() ?? 0
            return "Tonight in \(place) it's \(condition(hours[hours.count / 2].code)), down to about \(low.temperature)"
                + (wet >= 10 ? ", with up to a \(wet) percent chance of rain." : ".")
        }
    }

    static func focus(_ question: VoiceWeatherQuestion) -> String {
        switch question.when {
        case .now, .today, .tonight: return "now"
        case .tomorrow: return "tomorrow"
        case .week, .weekend, .weekday: return "week"
        }
    }

    private static func sentence(_ day: WeatherCard.Day, name: String, place: String) -> String {
        "\(name) in \(place) looks \(condition(day.code)), with a high of \(day.high) and a low of \(day.low)\(chance(day))."
    }

    private static func chance(_ day: WeatherCard.Day) -> String {
        guard let value = day.precipitationChance, value >= 10 else { return "" }
        return ", with a \(value) percent chance of " + ((71...77).contains(day.code) || (85...86).contains(day.code) ? "snow" : "rain")
    }

    /// Said as an adjective: "light rain" stays a noun ("with"), so it is worded as weather one can be "in".
    private static func condition(_ code: Int) -> String {
        switch code {
        case 45, 48: return "foggy"
        case 51, 53, 55, 56, 57: return "drizzly"
        case 61, 63, 65, 66, 67, 80, 81, 82: return "rainy"
        case 71, 73, 75, 77, 85, 86: return "snowy"
        case 95, 96, 99: return "stormy"
        default: return WeatherCondition.text(code).lowercased()
        }
    }

    private static func shortPlace(_ place: String) -> String {
        if place == "Your location" || place == "The Mac's location" { return "your area" }
        return place.split(separator: ",").first.map(String.init) ?? place
    }

    private static func parser(_ card: WeatherCard) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = card.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
        format.dateFormat = "yyyy-MM-dd"
        return format
    }

    /// The next such weekday, today included only when it is the last chance to mean it.
    private static func day(_ weekday: Int, in card: WeatherCard, calendar: Calendar, now: Date) -> WeatherCard.Day? {
        let format = parser(card)
        return card.days.first { item in
            format.date(from: item.date).map { calendar.component(.weekday, from: $0) == weekday } ?? false
        }
    }

    private static func wettest(_ card: WeatherCard) -> (name: String, chance: Int)? {
        let days = Array(card.days.prefix(7))
        guard let index = days.indices.filter({ days[$0].precipitationChance != nil })
            .max(by: { days[$0].precipitationChance! < days[$1].precipitationChance! }) else { return nil }
        let format = parser(card)
        guard let date = format.date(from: days[index].date) else { return nil }
        let name = DateFormatter()
        name.locale = Locale(identifier: "en_US")
        name.timeZone = format.timeZone
        name.dateFormat = "EEEE"
        return (index == 0 ? "today" : (index == 1 ? "tomorrow" : name.string(from: date)), days[index].precipitationChance!)
    }
}
