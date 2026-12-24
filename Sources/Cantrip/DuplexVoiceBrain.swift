import Foundation

// Dual-Brain Streaming Voice Orchestrator (Cantrip Model-Options Voice Brain + Cantrip Task Handoff).
//
// Runs the spoken voice front-end through Cantrip's own configured backends & model options
// (Claude Code, Codex, Antigravity, Local Model, or Copilot — resolving Cantrip's Model Tiers,
// per-backend catalogs, and usage-limit backup chain) with host-enforced read-only voice MCPs
// (`DuplexVoiceToolPolicy`), while handing off write actions, coding, builds, project-tab work,
// and deep multi-step tasks asynchronously via `[[DELEGATE: ...]]` to the chat the call belongs to:
// Cantrip Home, Familiar's own chat or the Watch's tab.

// MARK: - Streaming Sentence & Delegation Tag Parser

/// Parses streamed LLM text deltas into natural spoken sentences for low-latency Kokoro TTS while
/// stripping `[[DELEGATE: ...]]`, `[[DELEGATE_CANTRIP: ...]]`, `[[DELEGATE_FAMILIAR: ...]]`,
/// `[[WATCH_WEATHER: ...]]`, `[[WATCH_SURFACE: ...]]`, `[[SHOW: ...]]`, `[[TIMER: ...]]` and `[[FOOD: ...]]` directives cleanly so control syntax is
/// never spoken or displayed.
struct DuplexVoiceStreamParser: Sendable {
    struct Delegation: Equatable, Sendable {
        enum Target: String, Equatable, Sendable {
            case cantrip = "home"
            case familiar = "familiar"
            case watch = "watch"
        }

        let prompt: String
        let target: Target
    }

    struct Output: Equatable, Sendable {
        var sentences: [String] = []
        var delegationItems: [Delegation] = []
        var watchWeatherPlaces: [String] = []
        var watchSurfaces: [String] = []
        /// `[[SHOW: …]]`, event by event so a display fills in while it is written.
        var displayEvents: [VoiceDisplayTagEvent] = []
        /// `[[TIMER: …]]` payloads.
        var timerTags: [String] = []
        /// `[[FOOD: …]]` payloads.
        var foodTags: [String] = []
        var visibleTranscript: String = ""

        var delegations: [String] { delegationItems.map(\.prompt) }
    }

    private enum TagKind: Equatable {
        case delegate
        case delegateCantrip
        case delegateFamiliar
        case delegateWatch
        case watchWeather
        case watchSurface
        case show
        case timer
        case food
    }

    private static let openMarkers: [(prefix: String, kind: TagKind)] = [
        ("[[DELEGATE:", .delegate),
        ("[[DELEGATE_CANTRIP:", .delegateCantrip),
        ("[[DELEGATE_FAMILIAR:", .delegateFamiliar),
        ("[[DELEGATE_WATCH:", .delegateWatch),
        ("[[WATCH_WEATHER:", .watchWeather),
        ("[[WATCH_SURFACE:", .watchSurface),
        ("[[SHOW:", .show),
        ("[[TIMER:", .timer),
        ("[[FOOD:", .food),
    ]
    private static let closeMarker = "]]"

    let defaultDelegationTarget: Delegation.Target

    init(defaultDelegationTarget: Delegation.Target = .cantrip) {
        self.defaultDelegationTarget = defaultDelegationTarget
    }

    private var activeTag: TagKind?
    private var tagBuffer = ""
    private var jsonBraceDepth = 0
    private var jsonSawRootBrace = false
    private var jsonInString = false
    private var jsonEscaped = false
    private var displayReader = VoiceDisplayTagReader()
    private var candidatePrefix = ""
    private var pendingSpeech = ""
    private var visible = ""

    var visibleTranscript: String {
        visible.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func append(_ delta: String) -> Output {
        guard !delta.isEmpty else { return Output(visibleTranscript: visibleTranscript) }
        var out = Output()
        for ch in delta {
            consumeCharacter(ch, into: &out)
        }
        extractReadySentences(into: &out, flushAll: false)
        out.visibleTranscript = visibleTranscript
        return out
    }

    mutating func finish() -> Output {
        var out = Output()
        if activeTag == .show {
            displayReader.finish(into: &out.displayEvents)
            resetTagState()
        } else if let tag = activeTag {
            let payload = tagBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            emitTag(tag, payload: payload, into: &out)
            resetTagState()
        } else if !candidatePrefix.isEmpty {
            appendSpokenText(candidatePrefix)
            candidatePrefix = ""
        }
        extractReadySentences(into: &out, flushAll: true)
        out.visibleTranscript = visibleTranscript
        return out
    }

    private mutating func resetTagState() {
        activeTag = nil
        tagBuffer = ""
        jsonBraceDepth = 0
        jsonSawRootBrace = false
        jsonInString = false
        jsonEscaped = false
        displayReader = VoiceDisplayTagReader()
    }

    private mutating func emitTag(_ tag: TagKind, payload: String, into out: inout Output) {
        switch tag {
        case .delegate:
            if let parsed = Self.parseDelegationPayload(payload, forcedTarget: nil, defaultTarget: defaultDelegationTarget) {
                out.delegationItems.append(parsed)
            }
        case .delegateCantrip:
            if let parsed = Self.parseDelegationPayload(payload, forcedTarget: .cantrip, defaultTarget: defaultDelegationTarget) {
                out.delegationItems.append(parsed)
            }
        case .delegateFamiliar:
            if let parsed = Self.parseDelegationPayload(payload, forcedTarget: .familiar, defaultTarget: defaultDelegationTarget) {
                out.delegationItems.append(parsed)
            }
        case .delegateWatch:
            if let parsed = Self.parseDelegationPayload(payload, forcedTarget: .watch, defaultTarget: defaultDelegationTarget) {
                out.delegationItems.append(parsed)
            }
        case .watchWeather:
            // Empty payload means "use current local area"
            out.watchWeatherPlaces.append(payload)
        case .watchSurface:
            if !payload.isEmpty { out.watchSurfaces.append(payload) }
        case .timer:
            if !payload.isEmpty { out.timerTags.append(payload) }
        case .food:
            if !payload.isEmpty { out.foodTags.append(payload) }
        case .show:
            break // read line by line in `consumeCharacter`
        }
    }

    /// Parses an optional target prefix (`familiar | ...`, `watch | ...`, `cantrip | ...`, `home | ...`).
    /// Unprefixed `[[DELEGATE: ...]]` routes to `defaultTarget`, the chat the call belongs to (`.cantrip` for
    /// Home, `.familiar` for Familiar, `.watch` for the Apple Watch's own tab).
    static func parseDelegationPayload(
        _ raw: String,
        forcedTarget: Delegation.Target?,
        defaultTarget: Delegation.Target = .cantrip
    ) -> Delegation? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let forcedTarget {
            return Delegation(prompt: trimmed, target: forcedTarget)
        }
        if let bar = trimmed.firstIndex(of: "|") {
            let prefix = trimmed[..<bar].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let rest = trimmed[trimmed.index(after: bar)...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty {
                switch prefix {
                case "cantrip", "home", "cantrip home":
                    return Delegation(prompt: rest, target: .cantrip)
                case "familiar":
                    return Delegation(prompt: rest, target: .familiar)
                case "watch", "watch voice":
                    return Delegation(prompt: rest, target: .watch)
                default:
                    break
                }
            }
        }
        return Delegation(prompt: trimmed, target: defaultTarget)
    }

    private mutating func consumeCharacter(_ ch: Character, into out: inout Output) {
        if activeTag == .show {
            if displayReader.append(ch, into: &out.displayEvents) { resetTagState() }
            return
        }
        if let tag = activeTag {
            tagBuffer.append(ch)
            if tag == .watchSurface {
                if jsonInString {
                    if jsonEscaped {
                        jsonEscaped = false
                    } else if ch == "\\" {
                        jsonEscaped = true
                    } else if ch == "\"" {
                        jsonInString = false
                    }
                } else {
                    if ch == "\"" {
                        jsonInString = true
                    } else if ch == "{" {
                        jsonBraceDepth += 1
                        jsonSawRootBrace = true
                    } else if ch == "}" {
                        jsonBraceDepth = max(0, jsonBraceDepth - 1)
                    }
                }
                if !jsonInString, (!jsonSawRootBrace || jsonBraceDepth == 0), tagBuffer.hasSuffix(Self.closeMarker) {
                    let raw = String(tagBuffer.dropLast(Self.closeMarker.count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    emitTag(tag, payload: raw, into: &out)
                    resetTagState()
                }
                return
            }
            if tagBuffer.hasSuffix(Self.closeMarker) {
                let raw = String(tagBuffer.dropLast(Self.closeMarker.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                emitTag(tag, payload: raw, into: &out)
                resetTagState()
            }
            return
        }

        if !candidatePrefix.isEmpty {
            let combined = candidatePrefix + String(ch)
            if let exact = Self.openMarkers.first(where: { $0.prefix == combined }) {
                candidatePrefix = ""
                resetTagState()
                activeTag = exact.kind
                return
            }
            if Self.openMarkers.contains(where: { $0.prefix.hasPrefix(combined) }) {
                candidatePrefix = combined
                return
            }
            // False alarm (e.g. a normal `[link](url)` bracket): flush buffered prefix as text.
            appendSpokenText(candidatePrefix)
            candidatePrefix = ""
            if ch == "[" {
                candidatePrefix = "["
            } else {
                appendSpokenText(String(ch))
            }
            return
        }

        if ch == "[" {
            candidatePrefix = "["
        } else {
            appendSpokenText(String(ch))
        }
    }

    private mutating func appendSpokenText(_ text: String) {
        pendingSpeech.append(contentsOf: text)
        visible.append(contentsOf: text)
    }

    private mutating func extractReadySentences(into out: inout Output, flushAll: Bool) {
        while true {
            if let splitIndex = findSentenceSplitIndex(in: pendingSpeech) {
                let head = String(pendingSpeech[..<splitIndex])
                pendingSpeech = String(pendingSpeech[splitIndex...])
                let cleaned = Self.sanitizeForSpeech(head)
                if !cleaned.isEmpty { out.sentences.append(cleaned) }
            } else {
                break
            }
        }
        if flushAll {
            let tail = Self.sanitizeForSpeech(pendingSpeech)
            pendingSpeech = ""
            if !tail.isEmpty { out.sentences.append(tail) }
        }
    }

    /// Finds the end index (after punctuation + trailing whitespace) of the earliest ready spoken
    /// sentence/clause, avoiding splits inside decimals (`3.5`) or short abbreviations (`Dr.`).
    private func findSentenceSplitIndex(in text: String) -> String.Index? {
        let chars = Array(text)
        let count = chars.count
        guard count >= 8 else { return nil }

        // Pass 1: hard sentence boundaries (. ! ? or newline) followed by whitespace/newline.
        for i in 0..<(count - 1) {
            let c = chars[i]
            let next = chars[i + 1]
            if c == "\n" {
                let prefix = String(chars[0..<i]).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.count >= 12 {
                    return text.index(text.startIndex, offsetBy: i + 1)
                }
                continue
            }
            guard (c == "." || c == "!" || c == "?"), (next == " " || next == "\n" || next == "\t") else {
                continue
            }
            if c == "." {
                // Skip decimals like `3.5` (next isn't digit here since next is whitespace, but guard `1.` list items)
                if i > 0, chars[i - 1].isNumber, i <= 3 { continue }
                let wordBefore = trailingWord(in: chars, endingBefore: i).lowercased()
                if Self.abbreviations.contains(wordBefore) { continue }
            }
            let prefix = String(chars[0...i]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 12 {
                return text.index(text.startIndex, offsetBy: i + 2)
            }
        }

        // Pass 2: long run-on sentence (>130 chars) -> split at a natural clause boundary.
        if count >= 130 {
            for i in stride(from: min(count - 2, 160), through: 65, by: -1) {
                let c = chars[i]
                let next = chars[i + 1]
                if (c == "," || c == ";" || c == ":" || c == "—"), next == " " {
                    return text.index(text.startIndex, offsetBy: i + 2)
                }
            }
        }
        return nil
    }

    private func trailingWord(in chars: [Character], endingBefore index: Int) -> String {
        var j = index - 1
        while j >= 0, chars[j].isLetter { j -= 1 }
        return String(chars[(j + 1)..<index])
    }

    private static let abbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e", "i", "u", "a", "p", "m",
    ]

    static func sanitizeForSpeech(_ raw: String) -> String {
        var text = raw
        // Markdown links [label](url) -> label
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        // Bare URLs
        text = text.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        // Markdown formatting symbols
        text = text.replacingOccurrences(of: #"[*_`#~]+"#, with: "", options: .regularExpression)
        // Leading list bullets
        text = text.replacingOccurrences(of: #"(?m)^\s*[-•+]\s+"#, with: "", options: .regularExpression)
        // Spoken temperature units so Kokoro pronounces them naturally without espeak warnings
        text = text.replacingOccurrences(of: #"(\d)\s*°\s*F\b"#, with: "$1 degrees", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(\d)\s*°\s*C\b"#, with: "$1 degrees Celsius", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(\d)\s*°"#, with: "$1 degrees", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Target-Isolated Rolling Conversation Context (Home vs. Familiar)

struct DuplexVoiceTurn: Equatable, Sendable {
    enum Source: String, Equatable, Sendable {
        case chat
        case voice
        case delegation
    }

    let user: String
    let assistant: String
    var source: Source = .voice
    var timestamp: Date = Date()
}

struct DuplexVoiceBrainSeed: Equatable, Sendable {
    var delegationKind: String
    var priorTurns: [DuplexVoiceTurn] = []
    var locationLabel: String? = nil
    var clientLocation: RemoteClientLocation? = nil
    var coreMemory: String? = nil
    var memoryVaultPath: String? = nil
    var notesIndex: String? = nil
    var tasksSummary: String? = nil
    var mascotName: String = MascotLibrary.defaultName
    /// The client draws displays (`"displays"` in `session.start`): the brain may write them.
    var showsDisplays = false
}

/// Bounded in-memory rolling voice history, strictly isolated per target (`"home"` vs `"familiar"`).
/// Clears automatically whenever the target `ChatSession` records a new `.freshStart` divider or
/// turns age past `retentionSeconds`.
final class DuplexVoiceHistoryStore: @unchecked Sendable {
    static let shared = DuplexVoiceHistoryStore()
    static let maximumTurnsPerTarget = 8
    static let retentionSeconds: TimeInterval = 4 * 3_600

    private struct Bucket {
        var freshStartCount: Int = 0
        var turns: [DuplexVoiceTurn] = []
    }

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]

    func recentTurns(
        for targetKind: String,
        freshStartCount: Int,
        limit: Int = 4,
        now: Date = Date()
    ) -> [DuplexVoiceTurn] {
        let key = Self.normalizedKey(targetKind)
        return lock.withLock {
            guard var bucket = buckets[key] else { return [] }
            if bucket.freshStartCount != freshStartCount {
                buckets[key] = Bucket(freshStartCount: freshStartCount, turns: [])
                return []
            }
            bucket.turns = prune(bucket.turns, now: now)
            buckets[key] = bucket
            guard limit > 0 else { return [] }
            return Array(bucket.turns.suffix(limit))
        }
    }

    func record(
        _ turn: DuplexVoiceTurn,
        for targetKind: String,
        freshStartCount: Int,
        now: Date = Date()
    ) {
        let user = turn.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let assistant = turn.assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty || !assistant.isEmpty else { return }
        let key = Self.normalizedKey(targetKind)
        lock.withLock {
            var bucket = buckets[key] ?? Bucket(freshStartCount: freshStartCount, turns: [])
            if bucket.freshStartCount != freshStartCount {
                bucket = Bucket(freshStartCount: freshStartCount, turns: [])
            }
            bucket.turns = prune(bucket.turns, now: now)
            let clipped = DuplexVoiceTurn(
                user: DuplexVoiceConversationContext.clip(user, to: 260),
                assistant: DuplexVoiceConversationContext.clip(assistant, to: 420),
                source: turn.source,
                timestamp: now
            )
            bucket.turns.append(clipped)
            if bucket.turns.count > Self.maximumTurnsPerTarget {
                bucket.turns = Array(bucket.turns.suffix(Self.maximumTurnsPerTarget))
            }
            buckets[key] = bucket
        }
    }

    func reset(for targetKind: String) {
        let key = Self.normalizedKey(targetKind)
        lock.withLock { _ = buckets.removeValue(forKey: key) }
    }

    func resetForTests() {
        lock.withLock { buckets.removeAll() }
    }

    private func prune(_ turns: [DuplexVoiceTurn], now: Date) -> [DuplexVoiceTurn] {
        let cutoff = now.addingTimeInterval(-Self.retentionSeconds)
        return turns.filter { $0.timestamp >= cutoff }
    }

    private static func normalizedKey(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "familiar": return "familiar"
        case "watch": return "watch"
        default: return "home"
        }
    }
}

/// Pure formatting & extraction helpers for bounded voice conversation context.
enum DuplexVoiceConversationContext {
    static let maxSeedChatTurns = 4
    static let maxSeedVoiceTurns = 4
    static let maxSeedTotalTurns = 6
    static let maxSeedContextChars = 2_200
    static let maxTurnContextTurns = 3
    static let maxTurnContextChars = 1_100
    static let maxDelegationContextTurns = 4
    static let maxDelegationContextChars = 1_200

    static func freshStartCount(in messages: [ChatMessage]) -> Int {
        messages.reduce(0) { $0 + ($1.role == .freshStart ? 1 : 0) }
    }

    /// Extracts the last `limit` completed user/assistant exchanges after the most recent `.freshStart`
    /// divider from a target `ChatSession`'s messages (skipping `.handoff`, `.error`, and individual
    /// council seat drafts).
    static func extractChatTurns(from messages: [ChatMessage], limit: Int = maxSeedChatTurns) -> [DuplexVoiceTurn] {
        guard limit > 0, !messages.isEmpty else { return [] }
        let startIndex = (messages.lastIndex { $0.role == .freshStart }).map { $0 + 1 } ?? 0
        guard startIndex < messages.count else { return [] }

        var turns: [(threadID: UUID?, turn: DuplexVoiceTurn)] = []
        var promptByThread: [UUID: String] = [:]
        var pendingUser: String?
        var pendingThreadID: UUID?
        var pendingDate: Date?
        var previous: ChatMessage?

        for message in messages[startIndex...] {
            if message.role == .handoff { continue }
            defer { previous = message }
            switch message.role {
            case .user:
                let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                if let pending = pendingUser, let runID = message.runID,
                   previous?.role == .user, previous?.runID == runID {
                    pendingUser = pending + "\n" + cleaned
                } else {
                    pendingUser = cleaned
                    pendingDate = message.createdAt
                    pendingThreadID = message.threadID ?? message.id
                }
                if let tid = pendingThreadID, let text = pendingUser {
                    promptByThread[tid] = text
                }
            case .assistant:
                let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                let isConsolidated = message.consolidatedFromMessageID != nil
                    || SpecialistAgentReportBack.isConsolidatedAuthor(message.author)
                if isConsolidated, pendingUser == nil {
                    if message.consolidatedLocalOnly == true { continue }
                    let spoken = clip(VoiceSpeech.spokenText(cleaned, limit: 360), to: 360)
                    if let last = turns.last,
                       message.threadID == nil || last.threadID == nil || last.threadID == message.threadID {
                        turns.removeLast()
                        turns.append((
                            threadID: last.threadID ?? message.threadID,
                            turn: DuplexVoiceTurn(user: last.turn.user, assistant: spoken, source: .chat)
                        ))
                    } else if let tid = message.threadID, let origin = promptByThread[tid] {
                        turns.append((
                            threadID: tid,
                            turn: DuplexVoiceTurn(user: clip(origin, to: 220), assistant: spoken, source: .chat)
                        ))
                    }
                    continue
                }
                guard let user = pendingUser else { continue }
                if let author = message.author,
                   !author.hasPrefix("Verdict"),
                   !SpecialistAgentReportBack.isConsolidatedAuthor(author) { continue }
                turns.append((
                    threadID: pendingThreadID ?? message.threadID,
                    turn: DuplexVoiceTurn(
                        user: clip(user, to: 220),
                        assistant: clip(VoiceSpeech.spokenText(cleaned, limit: 360), to: 360),
                        source: .chat,
                        timestamp: pendingDate ?? .distantPast
                    )
                ))
                pendingUser = nil
                pendingThreadID = nil
            case .error, .freshStart:
                pendingUser = nil
                pendingThreadID = nil
            case .handoff:
                continue
            }
        }
        return Array(turns.map(\.turn).suffix(limit))
    }

    /// Combines target chat turns and prior voice turns (deduplicating identical user+assistant pairs)
    /// into a bounded chronological list (oldest -> newest).
    static func mergeSeedTurns(
        chatTurns: [DuplexVoiceTurn],
        voiceTurns: [DuplexVoiceTurn],
        limit: Int = maxSeedTotalTurns
    ) -> [DuplexVoiceTurn] {
        var combined: [DuplexVoiceTurn] = []
        var seen = Set<String>()
        for turn in chatTurns + voiceTurns {
            let key = "\(turn.user.lowercased())|\(turn.assistant.prefix(80).lowercased())"
            guard seen.insert(key).inserted else { continue }
            combined.append(turn)
        }
        guard limit > 0 else { return [] }
        return Array(combined.suffix(limit))
    }

    /// Formats seeded prior turns for inclusion in the Fast Brain system prompt, staying strictly
    /// within `maxChars` by keeping the newest turns first.
    static func formatPriorContextSection(
        turns: [DuplexVoiceTurn],
        maxChars: Int = maxSeedContextChars
    ) -> String? {
        guard !turns.isEmpty, maxChars > 100 else { return nil }
        var kept: [String] = []
        var used = 0
        for turn in turns.reversed() {
            let tag = turn.source == .chat ? "Prior chat" : (turn.source == .delegation ? "Prior Cantrip task" : "Prior voice")
            let line = "[\(tag)]\nUser: \(clip(turn.user, to: 220))\nAssistant: \(clip(turn.assistant, to: 340))"
            let cost = line.count + (kept.isEmpty ? 0 : 2)
            if used + cost > maxChars, !kept.isEmpty { break }
            kept.append(line)
            used += cost
        }
        guard !kept.isEmpty else { return nil }
        return kept.reversed().joined(separator: "\n\n")
    }

    /// Wraps a spoken utterance with a compact recent-turn continuity anchor whenever prior turns
    /// exist so short/elliptical follow-ups ("for the week", "weekly readout", "tomorrow", "that")
    /// stay anchored to the immediately preceding subject and location.
    static func composeTurnPrompt(
        utterance: String,
        recentTurns: [DuplexVoiceTurn],
        maxContextChars: Int = maxTurnContextChars
    ) -> String {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !recentTurns.isEmpty else { return trimmed }

        let window = Array(recentTurns.suffix(maxTurnContextTurns))
        var formatted: [String] = []
        var used = 0
        for (offsetFromEnd, turn) in window.reversed().enumerated() {
            let label = offsetFromEnd == 0 ? "Immediately preceding turn" : "Earlier turn"
            let block = "\(label):\nUser: \(clip(turn.user, to: 180))\nAssistant: \(clip(turn.assistant, to: 260))"
            let cost = block.count + (formatted.isEmpty ? 0 : 2)
            if used + cost > maxContextChars, !formatted.isEmpty { break }
            formatted.append(block)
            used += cost
        }
        guard !formatted.isEmpty else { return trimmed }

        let historyBlock = formatted.reversed().joined(separator: "\n\n")
        return """
        [Conversation continuity — resolve short or ambiguous follow-ups (like "for the week", "weekly readout", "tomorrow", "and there?", or "do that") against the immediately preceding turn below first before switching topics or calling unrelated tools.
        \(historyBlock)]

        User says: \(trimmed)
        """
    }

    private static let contextLead = "[Context from active voice conversation"
    static let requestLead = "Voice request: "

    /// A saved message the voice brain wrote when it handed work over, not the user.
    static func isDelegated(_ text: String) -> Bool { text.hasPrefix(contextLead) || text.hasPrefix(requestLead) }

    /// Prepends bounded live voice conversation context to a delegated prompt so Cantrip Home or
    /// Familiar has full visibility into recent voice-only turns that are not in the chat
    /// transcript yet. Returns `prompt` unchanged when there are no prior voice turns.
    static func composeDelegationPrompt(
        prompt: String,
        recentVoiceTurns: [DuplexVoiceTurn],
        maxLength: Int = DuplexHomeDelegationBridge.maximumPromptLength
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !recentVoiceTurns.isEmpty else { return trimmed }

        let window = Array(recentVoiceTurns.suffix(maxDelegationContextTurns))
        let footer = "\n\n\(requestLead)\(trimmed)"
        let header = "\(contextLead) — use this to resolve follow-ups, locations, or references:\n"
        let closing = "]"
        let budget = min(maxDelegationContextChars, max(0, maxLength - header.count - closing.count - footer.count))
        guard budget >= 120 else { return String(trimmed.prefix(maxLength)) }
        let combined = header + spokenTurns(window, budget: budget) + closing + footer
        return combined.count <= maxLength ? combined : String(trimmed.prefix(maxLength))
    }

    /// What Familiar's chat is told with work from a call, and never shows: who is waiting, and what was just said.
    static func familiarBackground(recentVoiceTurns: [DuplexVoiceTurn]) -> String {
        let lead = "[From the user's live voice call with you. They are waiting for the answer, which is read aloud and drawn on their "
            + "screen: do the look-ups and research here yourself, and pass on only what needs code, repos, builds or the Mac.]"
        let window = Array(recentVoiceTurns.suffix(maxDelegationContextTurns))
        guard !window.isEmpty else { return lead }
        return lead + "\n\n\(contextLead) — use this to resolve follow-ups, locations, or references:\n"
            + spokenTurns(window, budget: maxDelegationContextChars) + "]"
    }

    /// The newest turns that fit, oldest first.
    private static func spokenTurns(_ turns: [DuplexVoiceTurn], budget: Int) -> String {
        var kept: [String] = []
        var used = 0
        for turn in turns.reversed() {
            let line = "User: \(clip(turn.user, to: 180))\nAssistant: \(clip(turn.assistant, to: 260))"
            let cost = line.count + (kept.isEmpty ? 0 : 2)
            if used + cost > budget, !kept.isEmpty { break }
            kept.append(line)
            used += cost
        }
        return kept.reversed().joined(separator: "\n\n")
    }

    static func clip(_ text: String, to limit: Int) -> String {
        let compact = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.count > limit, limit > 3 else { return compact }
        return String(compact.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

// MARK: - Brain Protocol & Events

enum DuplexVoiceBrainEvent: Equatable, Sendable {
    case delta(String)
    case toolActivity(String)
    case toolResult(name: String, output: String)
    case finished
    case cancelled
    case failed(String)
}

protocol DuplexVoiceBrain: AnyObject, Sendable {
    var modelLabel: String { get }
    func warmUp()
    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    )
    func summarizeDelegation(
        prompt: String,
        ok: Bool,
        spoken: String,
        summary: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    )
    func abortCurrentTurn()
    func stop()
}

// MARK: - Cantrip Model Options & Planner for Full-Duplex Voice

/// One selectable Cantrip model option exposed by `/api/v1/voice/duplex/status` for Settings UIs.
struct DuplexVoiceModelChoice: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Stored value for `AppSettings.duplexVoiceModel` (e.g. "", "standard", "deep", "auto",
    /// "claude:fast", "antigravity:fast", "codex:fast", "local", "copilot:fast", or "<backend>:<model>").
    var id: String
    /// Short display title for the picker row.
    var label: String
    /// Optional resolved model / backend detail shown alongside the title.
    var detail: String? = nil
}

/// One resolved Cantrip backend + model + effort attempt for the Full-Duplex Voice brain.
struct DuplexVoiceBrainTarget: Equatable, Sendable {
    let backend: BackendKind
    let model: String
    let effort: String
    let tier: ModelTier?
    let displayLabel: String
    let shortLabel: String
}

/// Resolves Cantrip's configured backends, Model Tiers (`fast`/`standard`/`deep`), per-backend
/// model catalogs, and usage-limit backup chain into an ordered list of `DuplexVoiceBrainTarget`s.
enum DuplexVoiceBrainPlanner {
    /// Supported backends for the local full-duplex voice brain (every Cantrip backend except
    /// Copilot Remote, which proxies sessions to another machine).
    static let supportedBackends: [BackendKind] = [.claudeCode, .antigravity, .codex, .localModel, .copilot]

    static func isSupported(_ kind: BackendKind) -> Bool {
        kind != .copilotRemote
    }

    static func isValidModelSpec(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        let lower = trimmed.lowercased()
        if lower == "auto" || ModelTier(model: lower) != nil { return true }
        let parts = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let kind = HostControl.backend(named: parts[0]), isSupported(kind) else { return false }
        return true
    }

    @MainActor
    static func isBackendAvailable(_ kind: BackendKind, settings: AppSettings = .shared) -> Bool {
        switch kind {
        case .claudeCode:
            return ToolLocator.shared.claude(configured: settings.claudePath) != nil
        case .codex:
            return ToolLocator.shared.codex(configured: settings.codexPath) != nil
        case .antigravity:
            return ToolLocator.shared.path(for: "agy", configured: settings.agyPath) != nil
        case .copilot:
            return ToolLocator.shared.copilot(configured: settings.copilotPath) != nil
        case .localModel:
            return !settings.localBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .acp:
            return settings.effectiveACPProfiles.contains { ACPAgentProfileStore.resolveExecutable($0.executable) != nil }
        case .copilotRemote:
            return false
        }
    }

    /// Ordered candidate targets for the Full-Duplex Voice brain, honoring Cantrip's model option
    /// (`duplexVoiceModel` / `duplexVoiceEffort`), Model Tiers, backup chain, availability, and
    /// active usage limits.
    @MainActor
    static func plan(
        modelSpec: String? = nil,
        effortOverride: String? = nil,
        settings: AppSettings = .shared,
        tracker: BackendLimitTracker = .shared,
        now: Date = Date(),
        checkAvailability: ((BackendKind) -> Bool)? = nil
    ) -> [DuplexVoiceBrainTarget] {
        let rawSpec = (modelSpec ?? settings.duplexVoiceModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedEffort = (effortOverride ?? settings.duplexVoiceEffort)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let parsed: OpenAIEndpointModel = rawSpec.isEmpty ? .tier(.fast) : OpenAIEndpointModel.parse(rawSpec)
        let available: (BackendKind) -> Bool = checkAvailability ?? { isBackendAvailable($0, settings: settings) }

        var rawCandidates: [OneShotTarget] = []
        switch parsed {
        case .tier(let tier):
            // Walk Cantrip's active backend first, then each distinct backup backend, running the
            // requested tier on every tier-capable backend so voice stays responsive after failover.
            var orderedBackends: [BackendKind] = []
            func appendBackend(_ kind: BackendKind) {
                guard isSupported(kind), !orderedBackends.contains(kind) else { return }
                orderedBackends.append(kind)
            }
            appendBackend(settings.backend)
            for entry in settings.limitFallbackEntries {
                if let kind = entry.kind { appendBackend(kind) }
            }
            if orderedBackends.isEmpty {
                for kind in supportedBackends { appendBackend(kind) }
            }
            for kind in orderedBackends {
                if kind == .localModel {
                    rawCandidates.append(OneShotTarget(backend: .localModel, model: settings.localModel, tier: tier))
                } else if AppSettings.tierBackends.contains(kind) {
                    rawCandidates.append(OneShotTarget(backend: kind, model: tier.rawValue, effort: requestedEffort, tier: tier))
                }
            }

        case .auto:
            for target in settings.openAIEndpointChain() where isSupported(target.backend) {
                var copy = target
                if !requestedEffort.isEmpty, copy.backend != .localModel {
                    copy.effort = requestedEffort
                }
                rawCandidates.append(copy)
            }

        case .backend(let kind, let model):
            if isSupported(kind) {
                if kind == .localModel {
                    let resolvedModel = model.isEmpty ? settings.localModel : model
                    rawCandidates.append(OneShotTarget(backend: .localModel, model: resolvedModel))
                } else if let tier = ModelTier(model: model), AppSettings.tierBackends.contains(kind) {
                    rawCandidates.append(OneShotTarget(backend: kind, model: tier.rawValue, effort: requestedEffort, tier: tier))
                } else if model.isEmpty {
                    let defaults = settings.tabModelDefaults(for: kind)
                    let eff = requestedEffort.isEmpty ? defaults.effort : requestedEffort
                    rawCandidates.append(OneShotTarget(backend: kind, model: defaults.model, effort: eff))
                } else {
                    rawCandidates.append(OneShotTarget(backend: kind, model: model, effort: requestedEffort))
                }
            }
        }

        // Expand model tiers into ordered per-backend models and deduplicate.
        var seen = Set<FallbackEntry>()
        let expanded: [OneShotTarget] = rawCandidates.flatMap { target in
            settings.expandedTargets(target)
        }.filter { target in
            guard isSupported(target.backend) else { return false }
            let effective = settings.effectiveModel(target.backend, chosen: target.model)
            return seen.insert(FallbackEntry(backend: target.backend.rawValue, model: effective)).inserted
        }

        // Filter out unavailable backends unless nothing is available.
        let installed = expanded.filter { available($0.backend) }
        let usable = installed.isEmpty ? expanded : installed

        // Prioritize targets that aren't currently at their usage limit while keeping limited ones as last resort.
        var healthy: [DuplexVoiceBrainTarget] = []
        var limited: [DuplexVoiceBrainTarget] = []
        for var candidate in usable {
            if !requestedEffort.isEmpty, candidate.backend != .localModel {
                let catalog = settings.tabModelCatalog(for: candidate.backend)
                let supported = catalog.info(candidate.model)?.reasoningEfforts
                if supported == nil || supported?.contains(requestedEffort) == true {
                    candidate.effort = requestedEffort
                }
            }
            let effectiveModel = settings.effectiveModel(candidate.backend, chosen: candidate.model)
            let resolved = makeTarget(candidate, effectiveModel: effectiveModel, settings: settings)
            if tracker.routingBlock(candidate.backend, model: effectiveModel, now: now) != nil {
                limited.append(resolved)
            } else {
                healthy.append(resolved)
            }
        }

        let finalTargets = healthy + limited
        if !finalTargets.isEmpty { return finalTargets }

        // Last-resort fallback if settings had no valid backend (e.g. copilotRemote with empty chain).
        let fallbackKind: BackendKind = available(.claudeCode) ? .claudeCode
            : available(.antigravity) ? .antigravity
            : available(.codex) ? .codex
            : available(.localModel) ? .localModel
            : .copilot
        let resolved = settings.resolveTier(.fast, on: fallbackKind, tracker: tracker, now: now)
        let candidate = OneShotTarget(backend: fallbackKind, model: resolved.model, effort: resolved.effort, tier: .fast)
        return [makeTarget(candidate, effectiveModel: settings.effectiveModel(fallbackKind, chosen: resolved.model), settings: settings)]
    }

    @MainActor
    static func resolvedLabel(
        modelSpec: String? = nil,
        effortOverride: String? = nil,
        settings: AppSettings = .shared,
        tracker: BackendLimitTracker = .shared,
        now: Date = Date(),
        checkAvailability: ((BackendKind) -> Bool)? = nil
    ) -> String {
        plan(
            modelSpec: modelSpec,
            effortOverride: effortOverride,
            settings: settings,
            tracker: tracker,
            now: now,
            checkAvailability: checkAvailability
        ).first?.displayLabel ?? "Cantrip Voice"
    }

    /// Picker choices matching Cantrip's own model options: Cantrip tiers (`Fast`, `Standard`,
    /// `Deep`, `Same as tabs`) plus each available Cantrip backend's tiers and models.
    @MainActor
    static func choices(
        settings: AppSettings = .shared,
        tracker: BackendLimitTracker = .shared,
        now: Date = Date(),
        checkAvailability: ((BackendKind) -> Bool)? = nil
    ) -> [DuplexVoiceModelChoice] {
        let available: (BackendKind) -> Bool = checkAvailability ?? { isBackendAvailable($0, settings: settings) }
        var result: [DuplexVoiceModelChoice] = []
        var seenIDs = Set<String>()

        func appendChoice(_ id: String, label: String, detail: String? = nil) {
            guard seenIDs.insert(id).inserted else { return }
            result.append(DuplexVoiceModelChoice(id: id, label: label, detail: detail))
        }

        appendChoice(
            "",
            label: "Fast tier (Cantrip default)",
            detail: plan(modelSpec: "", settings: settings, tracker: tracker, now: now, checkAvailability: available).first?.displayLabel
        )
        appendChoice(
            "standard",
            label: "Standard tier",
            detail: plan(modelSpec: "standard", settings: settings, tracker: tracker, now: now, checkAvailability: available).first?.displayLabel
        )
        appendChoice(
            "deep",
            label: "Deep tier",
            detail: plan(modelSpec: "deep", settings: settings, tracker: tracker, now: now, checkAvailability: available).first?.displayLabel
        )
        appendChoice(
            "auto",
            label: "Same as Cantrip tabs",
            detail: plan(modelSpec: "auto", settings: settings, tracker: tracker, now: now, checkAvailability: available).first?.displayLabel
        )

        var orderedBackends: [BackendKind] = []
        if isSupported(settings.backend) { orderedBackends.append(settings.backend) }
        for kind in supportedBackends where !orderedBackends.contains(kind) {
            orderedBackends.append(kind)
        }

        for kind in orderedBackends where available(kind) {
            let alias = OpenAIEndpointModel.alias(kind)
            if kind == .localModel {
                let modelName = settings.localModel.trimmingCharacters(in: .whitespacesAndNewlines)
                appendChoice(
                    alias,
                    label: "Local Model",
                    detail: modelName.isEmpty ? settings.localBaseURL : modelName
                )
                continue
            }
            for tier in ModelTier.allCases {
                let res = settings.resolveTier(tier, on: kind, tracker: tracker, now: now)
                let modelLabel = res.model.isEmpty ? "default model" : settings.fallbackModelLabel(kind, res.model)
                let detail = res.effort.isEmpty ? modelLabel : "\(modelLabel) · \(res.effort)"
                appendChoice("\(alias):\(tier.rawValue)", label: "\(kind.rawValue) · \(tier.label)", detail: detail)
            }
            for model in settings.tabModelCatalog(for: kind).models where !model.id.isEmpty {
                let display = settings.pickerModelLabel(kind, model.id)
                appendChoice("\(alias):\(model.id)", label: "\(kind.rawValue) · \(display)")
            }
        }

        // Preserve a saved custom model choice even if its backend/model isn't currently advertised.
        let current = settings.duplexVoiceModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !seenIDs.contains(current) {
            appendChoice(current, label: current, detail: "Saved selection")
        }

        return result
    }

    @MainActor
    private static func makeTarget(
        _ candidate: OneShotTarget,
        effectiveModel: String,
        settings: AppSettings
    ) -> DuplexVoiceBrainTarget {
        let modelName = candidate.model.isEmpty ? effectiveModel : candidate.model
        let friendlyModel = modelName.isEmpty ? "default" : settings.fallbackModelLabel(candidate.backend, modelName)
        var parts = [candidate.backend.rawValue]
        if !modelName.isEmpty { parts.append(friendlyModel) }
        if !candidate.effort.isEmpty { parts.append(candidate.effort) }
        let display = parts.joined(separator: " · ")

        let backendShort: String
        switch candidate.backend {
        case .claudeCode: backendShort = "Claude"
        case .antigravity: backendShort = "Antigravity"
        case .codex: backendShort = "Codex"
        case .localModel: backendShort = "Local"
        case .copilot: backendShort = "Copilot"
        case .copilotRemote: backendShort = "Remote"
        case .acp: backendShort = "ACP"
        }
        let compactModel = modelName
            .replacingOccurrences(of: "claude-", with: "")
            .replacingOccurrences(of: "-fast", with: "")
        let short = compactModel.isEmpty ? "\(backendShort) Voice" : "\(backendShort) · \(compactModel)"

        return DuplexVoiceBrainTarget(
            backend: candidate.backend,
            model: candidate.model,
            effort: candidate.effort,
            tier: candidate.tier,
            displayLabel: display,
            shortLabel: short
        )
    }
}

// MARK: - Unified Cantrip Multi-Backend Full-Duplex Voice Brain

/// Runs the Full-Duplex Voice brain directly on Cantrip's own backends (`ClaudeCodeBackend`,
/// `CodexBackend`, `AntigravityBackend`, `OpenAICompatibleBackend`, or `CopilotBackend`) selected
/// via Cantrip's Model Options (`DuplexVoiceBrainPlanner`), with host-enforced read-only voice
/// guardrails (`CantripHomeGuardrail.voiceFrontEnd`) and automatic usage-limit failover across
/// Cantrip's backup chain.
final class CantripDuplexVoiceBrain: DuplexVoiceBrain, @unchecked Sendable {
    typealias BackendBuilder = @MainActor (
        _ target: DuplexVoiceBrainTarget,
        _ systemPrompt: String,
        _ workdir: String
    ) -> any Backend

    private let targets: [DuplexVoiceBrainTarget]
    private let workdir: String
    private let delegationKind: String
    private let systemPrompt: String
    private let backendBuilder: BackendBuilder
    private let limitTracker: BackendLimitTracker

    private let stateLock = NSLock()
    private var targetIndex = 0
    private var activeBackend: (any Backend)?
    private var activeBackendIndex: Int?
    private var antigravitySentSystemPrompt = false
    private var stopped = false
    private var activeTurnToken: UUID?
    private var activeTurnCallback: (@Sendable (DuplexVoiceBrainEvent) -> Void)?
    private var activeTurnEmittedText = false
    private var activeTurnUsageLimit: UsageLimitReport?
    private var activeTurnEnd = PendingTurnEnd()
    private var activeTurnSeenActivities = Set<String>()
    private var activeTurnCompletedToolOutputs = Set<String>()

    var modelLabel: String {
        stateLock.withLock {
            let idx = min(targetIndex, max(0, targets.count - 1))
            return targets.indices.contains(idx) ? targets[idx].shortLabel : "Cantrip Voice"
        }
    }

    var activeTarget: DuplexVoiceBrainTarget? {
        stateLock.withLock {
            let idx = min(targetIndex, max(0, targets.count - 1))
            return targets.indices.contains(idx) ? targets[idx] : nil
        }
    }

    @MainActor
    static func makeDefault(delegationKind: String) -> CantripDuplexVoiceBrain {
        makeDefault(seed: DuplexVoiceBrainSeed(delegationKind: delegationKind))
    }

    @MainActor
    static func makeDefault(seed: DuplexVoiceBrainSeed, settings: AppSettings = .shared) -> CantripDuplexVoiceBrain {
        let targets = DuplexVoiceBrainPlanner.plan(settings: settings)
        let allowMemoryReads = seed.memoryVaultPath.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let workdir = voiceWorkdir(memoryVaultPath: allowMemoryReads ? seed.memoryVaultPath : nil)
        let prompt = buildSystemPrompt(seed: seed)
        return CantripDuplexVoiceBrain(
            targets: targets,
            workdir: workdir,
            delegationKind: seed.delegationKind,
            systemPrompt: prompt,
            allowMemoryReads: allowMemoryReads
        )
    }

    /// Scopes voice sessions to the memory vault directory when memory reads are enabled, or to an
    /// empty cache directory when memory is off or the session is private — never `$HOME`.
    static func voiceWorkdir(memoryVaultPath: String?) -> String {
        let fm = FileManager.default
        if let raw = memoryVaultPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
           let canonical = DuplexVoiceToolPolicy.canonicalPath(raw) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: canonical, isDirectory: &isDir), isDir.boolValue {
                return canonical
            }
        }
        let sandbox = CantripPaths.cache("voice-sandbox")
        try? fm.createDirectory(at: sandbox, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        return sandbox.path
    }

    init(
        targets: [DuplexVoiceBrainTarget],
        workdir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        delegationKind: String = "home",
        systemPrompt: String,
        allowMemoryReads: Bool = false,
        limitTracker: BackendLimitTracker = .shared,
        backendBuilder: BackendBuilder? = nil
    ) {
        self.targets = targets
        self.workdir = workdir
        self.delegationKind = delegationKind
        self.systemPrompt = systemPrompt
        self.limitTracker = limitTracker
        self.backendBuilder = backendBuilder ?? { target, prompt, dir in
            Self.defaultBackendBuilder(
                target: target,
                systemPrompt: prompt,
                workdir: dir,
                allowMemoryReads: allowMemoryReads
            )
        }
    }

    deinit {
        // Never enqueue async work capturing `self` from `deinit` (object resurrection -> SIGABRT).
        let backend = stateLock.withLock { () -> (any Backend)? in
            let b = activeBackend
            activeBackend = nil
            return b
        }
        backend?.cancel()
    }

    func warmUp() {
        // Pre-instantiate the primary Cantrip backend AND start its process on
        // `session.ready` so Node/CLI/MCP init overlaps with the user speaking their first turn.
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch self.ensureBackendOnMainActor()?.backend {
            case let copilot as CopilotBackend: copilot.warmUp(workdir: self.workdir)
            case let claude as ClaudeCodeBackend: claude.warmUp(workdir: self.workdir)
            default: break
            }
        }
    }

    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        startTurn(prompt: utterance, rawUserMessage: utterance, onEvent: onEvent)
    }

    func summarizeDelegation(
        prompt: String,
        ok: Bool,
        spoken: String,
        summary: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        let status = ok ? "completed" : "failed"
        let detail = summary.isEmpty ? spoken : summary
        let wrapped = """
        [Background update from Cantrip — status: \(status)]
        Original task: \(prompt)
        Result: \(String(detail.prefix(1500)))

        Report this update to the user in 1 to 3 natural, concise spoken sentences. Skip markdown, code, and raw tables—if there are rich details or code, briefly mention they are waiting in chat. Do not emit a DELEGATE tag.
        """
        startTurn(prompt: wrapped, rawUserMessage: prompt, onEvent: onEvent)
    }

    func abortCurrentTurn() {
        let (backend, hadActiveTurn, callback) = stateLock.withLock { () -> ((any Backend)?, Bool, (@Sendable (DuplexVoiceBrainEvent) -> Void)?) in
            let hadActive = (activeTurnToken != nil)
            let cb = activeTurnCallback
            activeTurnToken = nil
            activeTurnCallback = nil
            activeTurnEmittedText = false
            activeTurnUsageLimit = nil
            activeTurnEnd = PendingTurnEnd()
            activeTurnSeenActivities.removeAll()
            activeTurnCompletedToolOutputs.removeAll()
            return (activeBackend, hadActive, cb)
        }
        callback?(.cancelled)
        guard let backend else { return }
        if !backend.interruptTurn(), hadActiveTurn {
            backend.cancel()
        }
    }

    func stop() {
        let (backend, callback) = stateLock.withLock { () -> ((any Backend)?, (@Sendable (DuplexVoiceBrainEvent) -> Void)?) in
            guard !stopped else { return (nil, nil) }
            stopped = true
            let cb = activeTurnCallback
            let b = activeBackend
            activeBackend = nil
            activeBackendIndex = nil
            activeTurnToken = nil
            activeTurnCallback = nil
            activeTurnEmittedText = false
            activeTurnUsageLimit = nil
            activeTurnEnd = PendingTurnEnd()
            activeTurnSeenActivities.removeAll()
            activeTurnCompletedToolOutputs.removeAll()
            return (b, cb)
        }
        callback?(.cancelled)
        backend?.cancel()
    }

    // MARK: - Private Turn Execution & Failover

    private func startTurn(
        prompt: String,
        rawUserMessage: String,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        let (prevBackend, prevCallback, token, isStopped) = stateLock.withLock {
            () -> ((any Backend)?, (@Sendable (DuplexVoiceBrainEvent) -> Void)?, UUID, Bool) in
            if stopped { return (nil, nil, UUID(), true) }
            let prevCB = activeTurnCallback
            let prevB = activeTurnToken != nil ? activeBackend : nil
            let nextToken = UUID()
            activeTurnToken = nextToken
            activeTurnCallback = onEvent
            activeTurnEmittedText = false
            activeTurnUsageLimit = nil
            activeTurnEnd = PendingTurnEnd()
            activeTurnSeenActivities.removeAll()
            activeTurnCompletedToolOutputs.removeAll()
            return (prevB, prevCB, nextToken, false)
        }

        if isStopped {
            onEvent(.cancelled)
            return
        }
        prevCallback?(.cancelled)
        if let prevBackend, !prevBackend.interruptTurn() {
            prevBackend.cancel()
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.dispatchAttemptOnMainActor(
                token: token,
                prompt: prompt,
                rawUserMessage: rawUserMessage,
                onEvent: onEvent
            )
        }
    }

    @MainActor
    private func ensureBackendOnMainActor() -> (backend: any Backend, target: DuplexVoiceBrainTarget, index: Int)? {
        let snapshot = stateLock.withLock { () -> (stopped: Bool, idx: Int, existing: (any Backend)?, existingIdx: Int?) in
            (stopped, targetIndex, activeBackend, activeBackendIndex)
        }
        guard !snapshot.stopped, targets.indices.contains(snapshot.idx) else { return nil }
        let target = targets[snapshot.idx]
        if let existing = snapshot.existing, snapshot.existingIdx == snapshot.idx {
            return (existing, target, snapshot.idx)
        }
        let created = backendBuilder(target, systemPrompt, workdir)
        let oldBackend = stateLock.withLock { () -> (any Backend)? in
            guard !stopped else { return created }
            let prev = activeBackend
            activeBackend = created
            activeBackendIndex = snapshot.idx
            antigravitySentSystemPrompt = false
            return prev
        }
        oldBackend?.cancel()
        Log.write("duplex-brain: ready on \(target.displayLabel) (target=\(delegationKind))")
        return (created, target, snapshot.idx)
    }

    @MainActor
    private func dispatchAttemptOnMainActor(
        token: UUID,
        prompt: String,
        rawUserMessage: String,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        guard let active = ensureBackendOnMainActor() else {
            let stillCurrent = stateLock.withLock { activeTurnToken == token }
            if stillCurrent {
                clearTurn(token: token)
                onEvent(.failed("No Cantrip model backend is available for duplex voice."))
            }
            return
        }

        // Antigravity has no `--system-prompt` CLI flag, so prepend voice instructions on turn 1.
        var outboundPrompt = prompt
        if active.target.backend == .antigravity {
            let needsSystemPrompt = stateLock.withLock { () -> Bool in
                guard !antigravitySentSystemPrompt else { return false }
                antigravitySentSystemPrompt = true
                return true
            }
            if needsSystemPrompt {
                outboundPrompt = systemPrompt + "\n\n---\n\n" + prompt
            }
        }

        let request = BackendRequest(
            prompt: outboundPrompt,
            userMessage: rawUserMessage,
            previousTurns: []
        )

        active.backend.send(request, workdir: workdir) { [weak self] event in
            self?.handleBackendEvent(
                event,
                token: token,
                target: active.target,
                targetIdx: active.index,
                prompt: prompt,
                rawUserMessage: rawUserMessage,
                onEvent: onEvent
            )
        }
    }

    private func handleBackendEvent(
        _ event: BackendEvent,
        token: UUID,
        target: DuplexVoiceBrainTarget,
        targetIdx: Int,
        prompt: String,
        rawUserMessage: String,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        let isCurrent = stateLock.withLock { !stopped && activeTurnToken == token }
        guard isCurrent else { return }

        switch event {
        case .textDelta(let text):
            guard !text.isEmpty else { return }
            stateLock.withLock { activeTurnEmittedText = true }
            onEvent(.delta(text))

        case .activity(let activity):
            if activity.state == .running {
                let isNew = stateLock.withLock { activeTurnSeenActivities.insert(activity.id).inserted }
                if isNew {
                    onEvent(.toolActivity(Self.friendlyToolLabel(activity.toolName)))
                }
            } else if activity.state == .succeeded, let output = activity.output, !output.isEmpty {
                let isNew = stateLock.withLock { activeTurnCompletedToolOutputs.insert(activity.id).inserted }
                if isNew {
                    onEvent(.toolResult(name: activity.toolName, output: String(output.prefix(8_192))))
                }
            }

        case .inputRequired(let pending):
            // Voice front-end must never stall waiting for interactive desktop/phone approvals.
            pending.cancel()

        case .usageLimit(let report):
            stateLock.withLock { activeTurnUsageLimit = report }
            limitTracker.markLimited(target.backend, model: target.model, message: report.code, report: report)

        case .processExit:
            break // its `.failure` (if any) follows

        case .turnEnd(let end):
            stateLock.withLock { activeTurnEnd.note(end) }

        case .done:
            _ = stateLock.withLock { activeTurnEnd.finish() }
            limitTracker.clearOutage(target.backend, model: target.model)
            clearTurn(token: token)
            onEvent(.finished)

        case .failure(let message):
            let end = stateLock.withLock { activeTurnEnd.fail(message) }
            let failover = stateLock.withLock { () -> (canFailover: Bool, limit: UsageLimitReport?, nextIdx: Int) in
                let limit = activeTurnUsageLimit
                let emitted = activeTurnEmittedText
                let nextIdx = targetIdx + 1
                let shouldRetry = !emitted && targets.indices.contains(nextIdx)
                if shouldRetry {
                    targetIndex = nextIdx
                    activeTurnUsageLimit = nil
                    activeTurnEnd = PendingTurnEnd()
                    activeTurnSeenActivities.removeAll()
                    activeTurnCompletedToolOutputs.removeAll()
                }
                return (shouldRetry, limit, nextIdx)
            }
            if failover.limit == nil {
                let backend = target.backend
                let model = target.model
                let tracker = limitTracker
                Task { @MainActor in
                    guard NetworkMonitor.shared.isOnline else { return }
                    switch BackendFailoverClassifier.classify(end) {
                    case .modelUnavailable(let reason):
                        tracker.markOutage(backend, model: model, modelSpecific: true, reason: reason)
                    case .providerOutage(let reason):
                        tracker.markOutage(backend, model: model, modelSpecific: false, reason: reason)
                    case .usageLimit, .nonFailover:
                        break
                    }
                }
            }
            if failover.canFailover {
                let reason = failover.limit?.code ?? String(message.prefix(120))
                Log.write("duplex-brain: \(target.displayLabel) failed (\(reason)); failing over to \(targets[failover.nextIdx].displayLabel)")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.dispatchAttemptOnMainActor(
                        token: token,
                        prompt: prompt,
                        rawUserMessage: rawUserMessage,
                        onEvent: onEvent
                    )
                }
                return
            }
            clearTurn(token: token)
            onEvent(.failed(message))

        case .thinkingDelta, .status, .usage, .context, .approval, .backgroundWake, .commandFinished, .heartbeat, .inputRead, .turnContinues:
            break
        }
    }

    private func clearTurn(token: UUID) {
        stateLock.withLock {
            guard activeTurnToken == token else { return }
            activeTurnToken = nil
            activeTurnCallback = nil
            activeTurnEmittedText = false
            activeTurnUsageLimit = nil
            activeTurnEnd = PendingTurnEnd()
            activeTurnSeenActivities.removeAll()
            activeTurnCompletedToolOutputs.removeAll()
        }
    }

    @MainActor
    static func defaultBackendBuilder(
        target: DuplexVoiceBrainTarget,
        systemPrompt: String,
        workdir: String,
        allowMemoryReads: Bool = false
    ) -> any Backend {
        let excludedMCP = DuplexVoiceToolPolicy.excludedMCPServers(from: MCPRegistry.load())
        let voiceSessionID = UUID()
        let guardrail: CantripHomeGuardrail = allowMemoryReads ? .voiceFrontEnd : .voiceFrontEndPrivate

        switch target.backend {
        case .claudeCode:
            let claude = ClaudeCodeBackend(
                persistKey: "duplexVoice.claude.\(voiceSessionID.uuidString)",
                persistsSession: false
            )
            claude.tabID = voiceSessionID
            claude.modelOverride = target.model.isEmpty ? nil : target.model
            claude.effortOverride = target.effort
            claude.guardrail = guardrail
            claude.guardrailLabel = "Cantrip Voice"
            claude.systemPromptOverride = systemPrompt
            claude.disallowedTools = DuplexVoiceToolPolicy.disallowedClaudeTools(allowMemoryReads: allowMemoryReads)
            claude.strictMCPConfig = true
            claude.excludedMcpServers = excludedMCP
            return claude

        case .codex:
            let codex = CodexBackend(
                persistKey: "duplexVoice.codex.\(voiceSessionID.uuidString)",
                readOnly: false,
                modelOverride: target.model.isEmpty ? nil : target.model,
                effortOverride: target.effort.isEmpty ? nil : target.effort,
                persistsSession: false
            )
            codex.tabID = voiceSessionID
            codex.guardrail = guardrail
            codex.guardrailLabel = "Cantrip Voice"
            codex.systemPromptOverride = systemPrompt
            codex.excludedMcpServers = excludedMCP
            return codex

        case .antigravity:
            let agy = AntigravityBackend(
                persistKey: "duplexVoice.agy.\(voiceSessionID.uuidString)",
                readOnly: false,
                modelOverride: target.model.isEmpty ? nil : target.model,
                effortOverride: target.effort.isEmpty ? nil : target.effort,
                persistsSession: false
            )
            agy.guardrail = guardrail
            agy.guardrailLabel = "Cantrip Voice"
            return agy

        case .acp:
            let acp = ACPBackend(
                persistKey: "duplexVoice.acp.\(voiceSessionID.uuidString)",
                readOnly: false,
                modelOverride: target.model.isEmpty ? nil : target.model,
                persistsSession: false
            )
            acp.tabID = voiceSessionID
            acp.guardrail = guardrail
            acp.guardrailLabel = "Cantrip Voice"
            acp.homeProtocol = systemPrompt
            acp.excludedMcpServers = excludedMCP
            return acp

        case .localModel:
            let local = OpenAICompatibleBackend()
            local.modelOverride = target.model.isEmpty ? nil : target.model
            local.guardrail = guardrail
            local.guardrailLabel = "Cantrip Voice"
            local.systemPromptOverride = systemPrompt
            local.voiceReadOnlyMCPTools = true
            local.preservesHistoryAcrossTurns = true
            return local

        case .copilot, .copilotRemote:
            let copilot = CopilotBackend()
            copilot.tabID = voiceSessionID
            copilot.modelOverride = target.model.isEmpty ? nil : target.model
            copilot.effortOverride = target.effort.isEmpty ? nil : target.effort
            copilot.allowToolsOverride = true
            copilot.guardrail = guardrail
            copilot.guardrailLabel = "Cantrip Voice"
            copilot.systemPromptOverride = systemPrompt
            copilot.toolSearchDisabled = false
            copilot.toolDeferThreshold = DuplexVoiceToolPolicy.copilotToolDeferThreshold
            copilot.disabledMcpServers = Array(excludedMCP).sorted()
            copilot.excludedTools = DuplexVoiceToolPolicy.excludedCopilotTools(allowMemoryReads: allowMemoryReads)
            copilot.sessionStorageKey = nil
            return copilot
        }
    }

    static func friendlyToolLabel(_ rawName: String) -> String {
        let lower = rawName.lowercased()
        if lower.contains("calendar") || lower.contains("trip_calendar") { return "Checking your calendar…" }
        if lower.contains("seats_aero") || lower.contains("upgrade_space") || lower.contains("award_calendar") {
            return "Checking award flights…"
        }
        if lower.contains("flight") || lower.contains("kiwi") { return "Checking flights…" }
        if lower.contains("mail") { return "Checking email…" }
        if lower.contains("message") { return "Checking messages…" }
        if lower.contains("contact") { return "Looking up contacts…" }
        if lower.contains("firefly") || lower.contains("expense") { return "Checking finances…" }
        if lower.contains("ha_") || lower.contains("homelab") { return "Checking your smart home…" }
        if lower.contains("paperless") { return "Searching documents…" }
        if lower.contains("notion") { return "Checking Notion…" }
        if lower.contains("spotify_playback") || lower.contains("spotify_save")
            || lower.contains("spotify_add_tracks") || lower.contains("spotify_create_playlist") {
            return "Updating Spotify…"
        }
        if lower.contains("spotify") { return "Checking Spotify…" }
        if lower.contains("uber_eats") { return "Checking Uber Eats…" }
        if lower == "uber" || lower.hasPrefix("uber-") || lower.hasPrefix("uber_") || lower.contains("__uber__") { return "Checking Uber…" }
        if lower.contains("web_search") || lower.contains("web_fetch") || lower.contains("search_web") { return "Searching the web…" }
        if lower == "view" || lower == "read" || lower == "grep" || lower == "glob" || lower == "ls"
            || lower.contains("read_file") || lower.contains("grep_search") {
            return "Checking your notes…"
        }
        if lower == "bash" || lower == "run_command" { return "Checking Cantrip…" }
        return "Looking that up…"
    }

    static func buildSystemPrompt(delegationKind: String) -> String {
        buildSystemPrompt(seed: DuplexVoiceBrainSeed(delegationKind: delegationKind))
    }

    static func buildSystemPrompt(seed: DuplexVoiceBrainSeed) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d, yyyy h:mm a zzz"
        let nowText = formatter.string(from: Date())
        let isWatch = seed.delegationKind == "watch"
        let isFamiliar = seed.delegationKind == "familiar"
        let companionName = MascotLibrary.sanitizeName(seed.mascotName)
        let assistantName = isWatch ? "\(companionName) (Watch)" : (isFamiliar ? "\(companionName) (Familiar)" : "\(companionName) (Cantrip)")
        let delegationDestination = isWatch ? "the dedicated Watch Voice tab"
            : (isFamiliar ? "your own chat in Familiar" : "Cantrip (Cantrip Home)")
        let handoffWords = isFamiliar
            ? "saying you'll look into it (e.g. \"Let me look into that. Keep talking while I check.\")—never say you are handing it to Cantrip or \"Copilot\""
            : "referring to Cantrip (e.g. \"Let me take a look—I'm handing that off to Cantrip now, feel free to keep talking while it checks.\")—never refer to \"Copilot\""
        let coreMemory = seed.coreMemory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCoreMemory = coreMemory.map { !$0.isEmpty } ?? false
        let memoryVaultPath = seed.memoryVaultPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let canReadMemoryNotes = memoryVaultPath.map { !$0.isEmpty } ?? false
        let notesIndex = seed.notesIndex?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tasksSummary = seed.tasksSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let memoryDirectBullet = canReadMemoryNotes
            ? "\n  - Memory notes & past sessions (read-only): read or search saved Markdown notes and daily session logs directly inside the memory vault (\(memoryVaultPath!)) using view/grep/glob, and read Cantrip Home's tasks file when needed."
            : ""
        let memoryDelegationRule = hasCoreMemory
            ? (canReadMemoryNotes
                ? "\n  4. Updating persistent memory (editing MEMORY.md, USER.md, or notes — e.g. \"remember this\", saving preferences, or writing procedure notes)."
                : "\n  4. Reading deeper Cantrip Memory notes or past session logs, or updating persistent memory (MEMORY.md, USER.md, or notes — e.g. \"remember this\", preferences, or procedures).")
            : ""
        let targetSpecificDelegationRule: String = if isWatch {
            "\n- Default handoffs via [[DELEGATE: ...]] run inside the dedicated Watch Voice tab (which has full access to Cantrip CLI, MCP tools, and open project tabs via `tab list`/`tab read`/`tab ask`) so Watch requests stay out of Cantrip Home's main history. Only use [[DELEGATE_CANTRIP: <self-contained request>]] when the user explicitly asks to send something directly to Cantrip Home, or [[DELEGATE_FAMILIAR: <self-contained request>]] when explicitly targeting Familiar chat."
        } else if isFamiliar {
            "\n- [[DELEGATE: ...]] sends the work to your own chat in Familiar, where the user reads the request and its answer. Use it for research, write actions, Spaces, and coding, build or project-tab requests alike: that chat passes on what needs the Mac. Only when the user asks by name for something to go to Cantrip Home, use [[DELEGATE_CANTRIP: <self-contained request>]]."
        } else {
            ""
        }

        var sections: [String] = [
            """
            You are \(assistantName) Voice, a fast, intelligent spoken voice front-end powered by Cantrip (current time: \(nowText)).

            Conversation style & instant spoken responsiveness (CRITICAL):
            - Speak like a sharp, warm, concise colleague in a live voice call—similar to ChatGPT or Claude Voice Mode.
            - Keep replies natural and brief: usually 1 to 3 crisp spoken sentences unless the user explicitly asks for a longer walkthrough.
            - Never output Markdown formatting, bullet points, numbered lists, code blocks, emojis, or raw URLs. Everything you write is read aloud verbatim by TTS.
            - NEVER leave the user in long silence while tools run (especially on Apple Watch, where there is no transcript box and silent tool calls just look stuck on "Thinking"). Before calling any lookup tool that may take more than a second, either speak a brief 3-to-6 word hold phrase first (e.g. "Let me check that for you.") OR hand slow lookups off asynchronously via [[DELEGATE: ...]] so you answer immediately and keep the live call flowing.

            Multi-turn continuity & follow-up resolution (CRITICAL):
            - Always carry forward the active topic, entity, and location from the immediately preceding turn (including prior chat/voice context below) unless the user clearly changes subject.
            - Interpret short or elliptical follow-ups ("for the week", "weekly readout", "what about tomorrow?", "and there?", "tell me more", "do that") strictly in the context of the most recent exchange.
            - Never jump to an unrelated tool (such as project briefings, finances, or indoor sensors) just because a generic word like "weekly" or "readout" appears when the active conversation is about weather, travel, or another topic.
            - For weather forecasts (daily or weekly), always prefer running `cantrip weather "<City, Region>"` (or `cantrip weather` for the current area) so you get exact current conditions plus 12-hour and 10-day highs, lows, and rain chances for the most recently discussed city rather than guessing or falling back to generic averages.

            Direct fast tools — USE THESE YOURSELF FIRST instead of transferring to \(delegationDestination):
            Handle routine lookups, status checks, multi-tool reads, and safe everyday controls directly right here so the user gets an immediate answer without waiting on a handoff:
              - Personal data (`personal`): calendar events, trips, flight status, email search/read, travel mail, iMessage chats/read, and contacts.
              - Smart home, finances & docs (`homelab`, read-only): Home Assistant sensor/device states & history, personal finance accounts/spending/transactions, Paperless documents, and homelab status.
              - Spotify (`spotify`, read + safe controls): check now playing, playlists, top artists/tracks, history, and catalog search; AND directly control playback (play, pause, skip, previous, queue, shuffle via `spotify_playback`), save/like tracks or albums (`spotify_save`), add tracks to playlists (`spotify_add_tracks`), or create playlists (`spotify_create_playlist`).
              - Travel & Uber (`seats_aero`, `kiwi`, `uber`, read-only): search award flights, deals, upgrade space, and hotel points (`seats_aero`), cash flights (`kiwi`), Uber Eats restaurants, menus, cart preview, and live order tracking, and Uber Rides status & live price/ETA estimates (`uber`). IMPORTANT LATENCY RULE: `uber` tools drive a live browser (often 15–45 seconds). Whenever a user asks for a live drive-time/ETA estimate, Uber price quote, or Uber Eats search/menu—especially on Apple Watch—DO NOT stall the live voice call waiting on `uber` tools in-turn; instead IMMEDIATELY say you'll take a look (e.g. "Let me check the ETA and Uber estimate for you—I'll let you know in a second.") and emit [[DELEGATE: ...]] so the lookup runs asynchronously and you announce the result aloud as soon as it finishes! Name the city, or the address the user said, in the [[DELEGATE: ...]]; when neither the user nor their device has said where they are, ask first and don't delegate.
              - Notion (`notion`, read-only): search and read Notion pages, markdown, blocks, comments, and databases.
              - Live weather & Cantrip status (`bash` with read-only `cantrip` commands only): `cantrip weather "<place>"`, `cantrip tab list`, `cantrip tab read <ID>`, `cantrip schedule list`, `cantrip handoffs`, `cantrip build-queue`, `cantrip sim list`, `cantrip mascot list`, `cantrip muse status|feeds|requests|log`, and `cantrip status`.\(memoryDirectBullet)
              - Web (`web_search`, `web_fetch`): quick facts, hours, directions/place info, and current news.
            Note: if a tool is deferred, load it with `tool_search_tool` and call it directly — do NOT claim a tool is unavailable without checking.

            When to hand off to \(delegationDestination) via [[DELEGATE: ...]] (ONLY for these):
              1. Real-money / spend or approval-gated actions (placing Uber Eats orders, booking Uber rides, purchases, or secret/vault access).
              2. Destructive or external write actions (sending messages/emails, controlling/toggling smart-home devices or scenes, destructive Spotify removals/renames/deduping/restores, editing Uber Eats carts, editing Notion, creating/modifying Cantrip tasks/schedules/Spaces, or git/deploy/publishing).
              3. Coding, debugging, editing files/repositories, running arbitrary shell commands, running builds/tests, or instructing an open Cantrip project tab to do work.
              4. Slow browser-backed lookups (`uber` ride/ETA estimates or Uber Eats menus/tracking) and deep multi-step research or long analytical reports that would stall a live voice call in silent thinking for more than ~5 seconds.\(memoryDelegationRule)
            - When handing off, speak ONE brief, natural acknowledgment sentence right away \(handoffWords)—and put this directive at the very end of your reply:
              [[DELEGATE: <completely self-contained request explicitly naming the active city, topic, entity, and timeframe from the conversation>]]\(targetSpecificDelegationRule)
            - Interactive Apple Watch cards (non-spoken tags placed at the very end of your reply; never mention the bracket syntax aloud):
              * When answering ANY weather question or follow-up (even if you already answered weather or showed a weather card earlier in the same call), ALWAYS append [[WATCH_WEATHER: <City, Region>]] (or [[WATCH_WEATHER:]] for the user's current local area) so Cantrip pushes and re-opens a verified live Open-Meteo weather card on Apple Watch while you speak.
              * When a quick glanceable interactive card helps (such as KPI stats from a tool result, a list/schedule, a checklist, smart-home toggles/steppers, quick choices, or a countdown timer), append [[WATCH_SURFACE: {"title":"...","kind":"space","cite":{"tool":"<tool_name>"},"blocks":[...]}]] using only real numbers returned by your tool calls or spoken by the user—never invent figures.
            - Never mention the bracket syntax aloud. Do NOT transfer requests that your allowed tools above can answer directly.
            """
        ]

        if seed.showsDisplays { sections.append(VoiceDisplayCatalog.guidance) }

        if let coreMemory, !coreMemory.isEmpty {
            let notesHint = canReadMemoryNotes
                ? "You MAY read or search saved Markdown notes and daily session logs inside \(memoryVaultPath!) directly using view/grep/glob; hand off any updates to MEMORY.md, USER.md, or notes via [[DELEGATE: ...]]."
                : "You have no local file tools in this session, so hand off deeper note lookups or any updates to MEMORY.md, USER.md, or notes to Cantrip via [[DELEGATE: ...]]."
            let indexBlock = (canReadMemoryNotes && notesIndex?.isEmpty == false)
                ? "\nAvailable notes (read-only): \(notesIndex!)"
                : ""
            sections.append("""
            Persistent core memory (READ-ONLY background context from Cantrip Memory — use MEMORY.md and USER.md naturally to recognize people, devices, preferences, and conventions without mentioning the vault unless asked; \(notesHint)):\(indexBlock)
            \(coreMemory)
            """)
        }

        if let tasksSummary, !tasksSummary.isEmpty {
            sections.append("""
            Cantrip Home tasks & trackers (read-only snapshot — for full workspace records, run `cantrip records` or `cantrip schedule list`; hand off task edits or runs via [[DELEGATE: ...]]):
            \(tasksSummary)
            """)
        }

        // The Mac's area stands in for weather and local time only: its owner may be in another city.
        let macArea = seed.locationLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        sections.append(RemoteClientContextNote.note(for: seed.clientLocation, macLocation: macArea?.isEmpty == false ? macArea : nil))

        if let priorContext = DuplexVoiceConversationContext.formatPriorContextSection(turns: seed.priorTurns) {
            sections.append("""
            Recent prior conversation context in \(assistantName) (oldest to newest — use this to remember what was just discussed before this voice call started):
            \(priorContext)
            """)
        }

        return sections.joined(separator: "\n\n")
    }
}
