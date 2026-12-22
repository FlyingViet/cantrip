import Foundation

// MARK: - Watch Weather Fallback Bridge

/// Ensures Apple Watch full-duplex weather turns always push a verified Open-Meteo weather card
/// even when the voice brain forgets `[[WATCH_WEATHER: ...]]` after calling `cantrip weather` or
/// answering a repeat weather question from conversation context.
enum DuplexVoiceWeatherBridge {
    private static let weatherSummaryRegex = try? NSRegularExpression(
        pattern: #"(?m)^[ \t]*Weather for ([^:\n]+?)(?:,\s*from Open-Meteo\b|:\s*forecast unavailable\b)"#,
        options: []
    )
    private static let weatherQueryRegex = try? NSRegularExpression(
        pattern: #"\b(weather|forecast)\b"#,
        options: [.caseInsensitive]
    )
    private static let forecastReplyRegex = try? NSRegularExpression(
        pattern: #"\b(?:\d{1,3}\s*(?:°|degrees?\b)|(?:high|low)\s+(?:of|is|around|near)\s+\d{1,3}\b)"#,
        options: [.caseInsensitive]
    )
    private static let explicitPlaceRegex = try? NSRegularExpression(
        pattern: #"\b(?:weather|forecast)\s+(?:like\s+)?(?:(?:right\s+now|today|tomorrow|tonight|this\s+week|this\s+weekend|next\s+week)\s+)?(?:in|for)\s+([A-Za-z][A-Za-z\s.,'-]{1,60})"#,
        options: [.caseInsensitive]
    )
    private static let metaExclusions = [
        "weather card", "weather call", "bug", "fix", "broken",
        "why didn't", "why did", "dismiss", "close", "hide", "remove", "stop showing",
    ]
    private static let nonPlacePhrases: Set<String> = [
        "today", "tomorrow", "tonight", "now", "right now",
        "this week", "next week", "this weekend", "the week", "the weekend",
        "the day", "here", "my area", "my location", "current location", "me", "us",
    ]
    private static let trailingTimeSuffixes = [
        "right now", "this weekend", "this week", "next week", "the weekend", "the week",
        "today", "tomorrow", "tonight", "now", "please",
    ]

    /// Extracts the place from the most recent `cantrip weather` tool output (`textSummary` or `--json`),
    /// returning `""` when the output used the local device/Mac fallback place.
    static func extractPlace(fromToolOutputs outputs: [(name: String, output: String)]) -> String? {
        for entry in outputs.reversed() {
            let text = entry.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if text.hasPrefix("{"),
               let data = text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["attribution"] as? String) == WeatherCard.attribution,
               let place = obj["place"] as? String {
                return normalizePlace(place)
            }
            if let regex = weatherSummaryRegex {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                if let match = regex.matches(in: text, range: range).last,
                   let placeRange = Range(match.range(at: 1), in: text) {
                    return normalizePlace(String(text[placeRange]))
                }
            }
        }
        return nil
    }

    /// Fallback for Watch repeat weather turns answered from context without emitting a tag or tool call.
    /// Returns `""` for the local area, a place name when one is clearly targeted, or `nil` otherwise.
    static func fallbackPlace(utterance: String, reply: String, lastPlace: String?) -> String? {
        let trimmedUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUtterance.isEmpty, !trimmedReply.isEmpty else { return nil }

        let uLower = trimmedUtterance.lowercased()
        if metaExclusions.contains(where: { uLower.contains($0) }) { return nil }

        let uRange = NSRange(trimmedUtterance.startIndex..<trimmedUtterance.endIndex, in: trimmedUtterance)
        guard weatherQueryRegex?.firstMatch(in: trimmedUtterance, range: uRange) != nil else { return nil }

        let rRange = NSRange(trimmedReply.startIndex..<trimmedReply.endIndex, in: trimmedReply)
        guard forecastReplyRegex?.firstMatch(in: trimmedReply, range: rRange) != nil else { return nil }

        if let explicit = extractExplicitPlace(from: trimmedUtterance) {
            return explicit
        }

        if let last = lastPlace?.trimmingCharacters(in: .whitespacesAndNewlines), !last.isEmpty {
            let city = last.split(separator: ",").first.map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            } ?? ""
            if !city.isEmpty, trimmedReply.lowercased().contains(city) {
                return last
            }
        }
        return ""
    }

    private static func normalizePlace(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasSuffix(")"), let open = cleaned.range(of: " (", options: .backwards) {
            let note = cleaned[open.upperBound..<cleaned.index(before: cleaned.endIndex)].lowercased()
            if note.contains("location") {
                cleaned = String(cleaned[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let lower = cleaned.lowercased()
        if cleaned.isEmpty || lower == "your location" || lower == "the mac's location" || lower == "weather" {
            return ""
        }
        return cleaned
    }

    private static func extractExplicitPlace(from utterance: String) -> String? {
        guard let regex = explicitPlaceRegex else { return nil }
        let range = NSRange(utterance.startIndex..<utterance.endIndex, in: utterance)
        guard let match = regex.firstMatch(in: utterance, range: range),
              let group = Range(match.range(at: 1), in: utterance) else { return nil }
        var candidate = String(utterance[group])
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        var changed = true
        while changed {
            changed = false
            let lower = candidate.lowercased()
            for suffix in trailingTimeSuffixes {
                if lower == suffix {
                    return nil
                }
                if lower.hasSuffix(" " + suffix) {
                    candidate = String(candidate.dropLast(suffix.count + 1))
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                    changed = true
                    break
                }
            }
        }
        let normalized = candidate.lowercased()
        guard !normalized.isEmpty, !nonPlacePhrases.contains(normalized) else { return nil }
        return candidate
    }
}

extension DuplexVoiceRelaySession {
    @MainActor
    static func weatherContext(_ location: RemoteClientLocation?) async -> WeatherCardResolver.Context {
        let named = await location?.named()
        let device = named.map { loc in
            WeatherCardResolver.KnownPlace(label: loc.label,
                                           coordinate: .init(latitude: loc.latitude, longitude: loc.longitude),
                                           note: WeatherCardResolver.deviceNote(loc.device))
        }
        return .init(device: device, mac: WeatherCardResolver.macPlace(), unit: WeatherCardResolver.preferredUnit)
    }

    /// Fills the 10-minute forecast cache for where the user is, so "what's the weather" is instant.
    @MainActor
    static func prefetchForecast(at location: RemoteClientLocation?) {
        Task { @MainActor in
            _ = await WeatherCardResolver.shared.resolve(.init(place: nil), context: await weatherContext(location))
        }
    }
}
