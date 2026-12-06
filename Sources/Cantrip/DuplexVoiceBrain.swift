import Foundation

// Dual-Brain Streaming Voice Orchestrator (Fast Copilot Voice Brain + Main Copilot Delegation).
//
// Keeps a single warm GitHub Copilot SDK session on Cantrip's `.fast` model tier (e.g.
// `claude-haiku-5.5` low effort) for fluid ~1 s spoken turns and direct read-only MCP tool lookups
// (`homelab`, `personal`, `spotify` read-only, `kiwi`, `web_search`/`web_fetch`), while delegating
// write actions, coding, builds, and deep multi-step requests asynchronously to the main Cantrip
// Home or Familiar Copilot session via `[[DELEGATE: ...]]`.

// MARK: - Streaming Sentence & Delegation Tag Parser

/// Parses streamed LLM text deltas into natural spoken sentences for low-latency Kokoro TTS while
/// stripping `[[DELEGATE: ...]]`, `[[WATCH_WEATHER: ...]]`, and `[[WATCH_SURFACE: ...]]` directives
/// cleanly so control syntax is never spoken or displayed.
struct DuplexVoiceStreamParser: Sendable {
    struct Output: Equatable, Sendable {
        var sentences: [String] = []
        var delegations: [String] = []
        var watchWeatherPlaces: [String] = []
        var watchSurfaces: [String] = []
        var visibleTranscript: String = ""
    }

    private enum TagKind: Equatable {
        case delegate
        case watchWeather
        case watchSurface
    }

    private static let openMarkers: [(prefix: String, kind: TagKind)] = [
        ("[[DELEGATE:", .delegate),
        ("[[WATCH_WEATHER:", .watchWeather),
        ("[[WATCH_SURFACE:", .watchSurface),
    ]
    private static let closeMarker = "]]"

    private var activeTag: TagKind?
    private var tagBuffer = ""
    private var jsonBraceDepth = 0
    private var jsonSawRootBrace = false
    private var jsonInString = false
    private var jsonEscaped = false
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
        if let tag = activeTag {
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
    }

    private mutating func emitTag(_ tag: TagKind, payload: String, into out: inout Output) {
        switch tag {
        case .delegate:
            if !payload.isEmpty { out.delegations.append(payload) }
        case .watchWeather:
            // Empty payload means "use current local area"
            out.watchWeatherPlaces.append(payload)
        case .watchSurface:
            if !payload.isEmpty { out.watchSurfaces.append(payload) }
        }
    }

    private mutating func consumeCharacter(_ ch: Character, into out: inout Output) {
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
    var coreMemory: String? = nil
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
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "familiar" ? "familiar" : "home"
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

        var turns: [DuplexVoiceTurn] = []
        var pendingUser: String?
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
                }
            case .assistant:
                guard let user = pendingUser else { continue }
                let cleaned = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                if let author = message.author, !author.hasPrefix("Verdict") { continue }
                turns.append(
                    DuplexVoiceTurn(
                        user: clip(user, to: 220),
                        assistant: clip(VoiceSpeech.spokenText(cleaned, limit: 360), to: 360),
                        source: .chat
                    )
                )
                pendingUser = nil
            case .error, .freshStart:
                pendingUser = nil
            case .handoff:
                continue
            }
        }
        return Array(turns.suffix(limit))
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
            let tag = turn.source == .chat ? "Prior chat" : (turn.source == .delegation ? "Prior Copilot task" : "Prior voice")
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

    /// Prepends bounded live voice conversation context to a delegated prompt so main Copilot in
    /// Cantrip Home or Familiar has full visibility into recent voice-only turns that are not in
    /// the chat transcript yet. Returns `prompt` unchanged when there are no prior voice turns.
    static func composeDelegationPrompt(
        prompt: String,
        recentVoiceTurns: [DuplexVoiceTurn],
        maxLength: Int = DuplexHomeDelegationBridge.maximumPromptLength
    ) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !recentVoiceTurns.isEmpty else { return trimmed }

        let window = Array(recentVoiceTurns.suffix(maxDelegationContextTurns))
        let footer = "\n\nVoice request: \(trimmed)"
        let header = "[Context from active voice conversation — use this to resolve follow-ups, locations, or references:\n"
        let closing = "]"
        let budget = min(maxDelegationContextChars, max(0, maxLength - header.count - closing.count - footer.count))
        guard budget >= 120 else { return String(trimmed.prefix(maxLength)) }

        var kept: [String] = []
        var used = 0
        for turn in window.reversed() {
            let line = "User: \(clip(turn.user, to: 180))\nAssistant: \(clip(turn.assistant, to: 260))"
            let cost = line.count + (kept.isEmpty ? 0 : 2)
            if used + cost > budget, !kept.isEmpty { break }
            kept.append(line)
            used += cost
        }
        guard !kept.isEmpty else { return String(trimmed.prefix(maxLength)) }
        let combined = header + kept.reversed().joined(separator: "\n\n") + closing + footer
        return combined.count <= maxLength ? combined : String(trimmed.prefix(maxLength))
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

// MARK: - Persistent Warm Fast Copilot Voice Brain

/// Keeps a warm persistent GitHub Copilot SDK session running on Cantrip's `.fast` model tier
/// (`claude-haiku-5.5` low effort by default) with fast read-only MCPs enabled and write/coding
/// tasks delegated cleanly to the main Cantrip Home / Familiar Copilot session.
final class CopilotDuplexVoiceBrain: DuplexVoiceBrain, @unchecked Sendable {
    struct Configuration: Sendable {
        var copilotCommand: String
        var workdir: String
        var model: String
        var effort: String
        var delegationKind: String
        var systemPrompt: String
    }

    private let config: Configuration
    private let queue = DispatchQueue(label: "com.cantrip.duplex-brain")
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var readBuffer = Data()
    private var stopped = false
    private var warmed = false
    private var activeTurnID: String?
    private var activeCallback: (@Sendable (DuplexVoiceBrainEvent) -> Void)?

    var modelLabel: String {
        let short = config.model
            .replacingOccurrences(of: "claude-", with: "")
            .replacingOccurrences(of: "-fast", with: "")
        return short.isEmpty ? "Copilot Voice" : "Copilot · \(short)"
    }

    @MainActor
    static func makeDefault(delegationKind: String) -> CopilotDuplexVoiceBrain {
        makeDefault(seed: DuplexVoiceBrainSeed(delegationKind: delegationKind))
    }

    @MainActor
    static func makeDefault(seed: DuplexVoiceBrainSeed) -> CopilotDuplexVoiceBrain {
        let settings = AppSettings.shared
        let resolved = settings.resolveTier(.fast, on: .copilot)
        let model = resolved.model.isEmpty ? "claude-haiku-5.5" : resolved.model
        let effort = resolved.effort.isEmpty ? "low" : resolved.effort
        let command = ToolLocator.shared.copilotCommand(configured: settings.copilotPath)
        let workdir = FileManager.default.homeDirectoryForCurrentUser.path
        let prompt = buildSystemPrompt(seed: seed)
        return CopilotDuplexVoiceBrain(
            config: Configuration(
                copilotCommand: command,
                workdir: workdir,
                model: model,
                effort: effort,
                delegationKind: seed.delegationKind,
                systemPrompt: prompt
            )
        )
    }

    init(config: Configuration) {
        self.config = config
    }

    deinit {
        // Never enqueue async work capturing `self` from `deinit` (object resurrection -> SIGABRT).
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdinHandle?.closeFile()
        if let proc = process, proc.isRunning {
            proc.terminate()
        }
    }

    func warmUp() {
        queue.async { [self] in
            guard !stopped, !warmed else { return }
            do {
                try ensureProcessLocked()
                try sendBridgeCommandLocked([
                    "kind": "warm",
                    "config": bridgeConfigJSON(),
                ])
                warmed = true
            } catch {
                Log.write("duplex-brain: warmUp failed: \(error.localizedDescription)")
            }
        }
    }

    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        sendTurn(prompt: utterance, onEvent: onEvent)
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
        [Background update from main Copilot — status: \(status)]
        Original task: \(prompt)
        Result: \(String(detail.prefix(1500)))

        Report this update to the user in 1 to 3 natural, concise spoken sentences. Skip markdown, code, and raw tables—if there are rich details or code, briefly mention they are waiting in chat. Do not emit a DELEGATE tag.
        """
        sendTurn(prompt: wrapped, onEvent: onEvent)
    }

    func abortCurrentTurn() {
        queue.async { [self] in
            guard let turnID = activeTurnID else { return }
            let cb = activeCallback
            activeTurnID = nil
            activeCallback = nil
            cb?(.cancelled)
            _ = try? sendBridgeCommandLocked(["kind": "abort", "turnID": turnID])
        }
    }

    func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            let cb = activeCallback
            activeTurnID = nil
            activeCallback = nil
            cb?(.cancelled)
            _ = try? sendBridgeCommandLocked(["kind": "stop"])
            stdoutHandle?.readabilityHandler = nil
            stdoutHandle = nil
            stderrHandle?.readabilityHandler = nil
            stderrHandle = nil
            stdinHandle?.closeFile()
            stdinHandle = nil
            if let proc = process {
                if proc.isRunning { proc.terminate() }
                process = nil
            }
        }
    }

    // MARK: - Private Bridge Management

    private func sendTurn(prompt: String, onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
        queue.async { [self] in
            guard !stopped else {
                onEvent(.cancelled)
                return
            }
            if let prevID = activeTurnID {
                let prevCB = activeCallback
                activeTurnID = nil
                activeCallback = nil
                prevCB?(.cancelled)
                _ = try? sendBridgeCommandLocked(["kind": "abort", "turnID": prevID])
            }
            let turnID = UUID().uuidString
            activeTurnID = turnID
            activeCallback = onEvent
            do {
                try ensureProcessLocked()
                try sendBridgeCommandLocked([
                    "kind": "turn",
                    "turnID": turnID,
                    "config": bridgeConfigJSON(),
                    "prompt": prompt,
                ])
                warmed = true
            } catch {
                activeTurnID = nil
                activeCallback = nil
                onEvent(.failed("Voice brain failed to start: \(error.localizedDescription)"))
            }
        }
    }

    private func bridgeConfigJSON() -> [String: Any] {
        [
            "command": config.copilotCommand,
            "workdir": config.workdir,
            "model": config.model,
            "effort": config.effort,
            "systemPrompt": config.systemPrompt,
            "disabledMcpServers": Self.disabledMCPServers,
            "excludedTools": Self.excludedTools,
        ]
    }

    private func ensureProcessLocked() throws {
        if let proc = process, proc.isRunning { return }
        guard let node = ToolLocator.shared.path(for: "node") else {
            throw NSError(domain: "CopilotDuplexVoiceBrain", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Node.js runtime not found for Copilot voice brain.",
            ])
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: node)
        proc.arguments = ["--input-type=module", "-e", Self.bridgeScript]
        proc.currentDirectoryURL = URL(fileURLWithPath: config.workdir)
        proc.environment = ToolPath.environment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.queue.async { [weak self] in
                self?.consumeStdoutLocked(chunk)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                Log.write("duplex-brain stderr: \(String(text.prefix(400)))")
            }
        }
        proc.terminationHandler = { [weak self] terminated in
            self?.queue.async { [weak self] in
                guard let self, self.process === terminated else { return }
                self.process = nil
                self.stdinHandle = nil
                self.stdoutHandle?.readabilityHandler = nil
                self.stdoutHandle = nil
                self.stderrHandle?.readabilityHandler = nil
                self.stderrHandle = nil
                self.warmed = false
                if let cb = self.activeCallback {
                    self.activeTurnID = nil
                    self.activeCallback = nil
                    cb(.failed("Voice brain runtime exited unexpectedly."))
                }
            }
        }

        try proc.run()
        self.process = proc
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.stderrHandle = errPipe.fileHandleForReading
    }

    private func sendBridgeCommandLocked(_ obj: [String: Any]) throws {
        guard let stdinHandle else {
            throw NSError(domain: "CopilotDuplexVoiceBrain", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Voice brain stdin unavailable.",
            ])
        }
        var data = try JSONSerialization.data(withJSONObject: obj)
        data.append(0x0A)
        try stdinHandle.write(contentsOf: data)
    }

    private func consumeStdoutLocked(_ chunk: Data) {
        readBuffer.append(chunk)
        while let newline = readBuffer.firstIndex(of: 0x0A) {
            let line = Data(readBuffer[..<newline])
            readBuffer.removeSubrange(...newline)
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let kind = obj["kind"] as? String else { continue }
            handleBridgeMessageLocked(kind: kind, obj: obj)
        }
    }

    private func handleBridgeMessageLocked(kind: String, obj: [String: Any]) {
        if kind == "ready" {
            let ms = obj["ms"] as? Int ?? 0
            Log.write("duplex-brain: warm Copilot session ready (\(config.model), \(ms)ms)")
            return
        }
        if kind == "log", let msg = obj["message"] as? String {
            Log.write("duplex-brain: \(msg)")
            return
        }
        guard let turnID = obj["turnID"] as? String, turnID == activeTurnID,
              let cb = activeCallback else { return }

        switch kind {
        case "delta":
            if let text = obj["text"] as? String, !text.isEmpty {
                cb(.delta(text))
            }
        case "tool":
            if let name = obj["name"] as? String {
                cb(.toolActivity(Self.friendlyToolLabel(name)))
            }
        case "tool_result":
            if let name = obj["name"] as? String, let output = obj["output"] as? String, !output.isEmpty {
                cb(.toolResult(name: name, output: output))
            }
        case "done":
            activeTurnID = nil
            activeCallback = nil
            cb(.finished)
        case "cancelled":
            activeTurnID = nil
            activeCallback = nil
            cb(.cancelled)
        case "error":
            activeTurnID = nil
            activeCallback = nil
            cb(.failed((obj["message"] as? String) ?? "Voice brain error."))
        default:
            break
        }
    }

    static func friendlyToolLabel(_ rawName: String) -> String {
        let lower = rawName.lowercased()
        if lower.contains("calendar") || lower.contains("trip_calendar") { return "Checking your calendar…" }
        if lower.contains("flight") || lower.contains("kiwi") { return "Checking flights…" }
        if lower.contains("mail") { return "Checking email…" }
        if lower.contains("message") { return "Checking messages…" }
        if lower.contains("contact") { return "Looking up contacts…" }
        if lower.contains("firefly") || lower.contains("expense") { return "Checking finances…" }
        if lower.contains("ha_") || lower.contains("homelab") { return "Checking your smart home…" }
        if lower.contains("paperless") { return "Searching documents…" }
        if lower.contains("spotify") { return "Checking Spotify…" }
        if lower.contains("web_search") || lower.contains("web_fetch") { return "Searching the web…" }
        return "Looking that up…"
    }

    static func buildSystemPrompt(delegationKind: String) -> String {
        buildSystemPrompt(seed: DuplexVoiceBrainSeed(delegationKind: delegationKind))
    }

    static func buildSystemPrompt(seed: DuplexVoiceBrainSeed) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, MMM d, yyyy h:mm a zzz"
        let nowText = formatter.string(from: Date())
        let assistantName = seed.delegationKind == "familiar" ? "Familiar" : "Cantrip"
        let mainName = seed.delegationKind == "familiar" ? "Familiar's main Copilot agent" : "Cantrip Home's main Copilot agent"
        let coreMemory = seed.coreMemory?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCoreMemory = coreMemory.map { !$0.isEmpty } ?? false
        let memoryDelegationRule = hasCoreMemory
            ? "\n  4. Reading deeper Cantrip Memory notes (~/Cantrip Memory/*.md) or past session logs, or updating persistent memory (MEMORY.md, USER.md, or notes — e.g. \"remember this\", preferences, or procedures)."
            : ""

        var sections: [String] = [
            """
            You are \(assistantName) Voice, a fast, intelligent spoken voice front-end (current time: \(nowText)).

            Conversation style:
            - Speak like a sharp, warm, concise colleague in a live voice call—similar to ChatGPT or Claude Voice Mode.
            - Keep replies natural and brief: usually 1 to 3 crisp spoken sentences unless the user explicitly asks for a longer walkthrough.
            - Never output Markdown formatting, bullet points, numbered lists, code blocks, emojis, or raw URLs. Everything you write is read aloud verbatim by TTS.

            Multi-turn continuity & follow-up resolution (CRITICAL):
            - Always carry forward the active topic, entity, and location from the immediately preceding turn (including prior chat/voice context below) unless the user clearly changes subject.
            - Interpret short or elliptical follow-ups ("for the week", "weekly readout", "what about tomorrow?", "and there?", "tell me more", "do that") strictly in the context of the most recent exchange.
            - Never jump to an unrelated tool (such as project briefings, finances, or indoor sensors) just because a generic word like "weekly" or "readout" appears when the active conversation is about weather, travel, or another topic.
            - For weather forecasts (daily or weekly), always look up the most recently discussed city/location and fetch concrete day-by-day highs, lows, and conditions (e.g. a 7-day daily forecast for that exact city) rather than falling back to an earlier location or generic monthly averages.

            Direct fast tools vs. delegating to \(mainName):
            - Use your built-in fast read-only tools directly for quick lookups: calendar, flights, mail/messages search, contacts, smart-home status, personal finances, documents, music status, and web search.
            - Delegate to \(mainName) whenever the user asks for:
              1. Any write or state-changing action (controlling smart-home devices/scenes, music playback or playlist edits, sending messages, scheduling tasks, git/deploy/publishing).
              2. Coding, debugging, reading/editing repositories, running commands, or checking builds/CI.
              3. Deep multi-step research, detailed financial/system breakdowns, or creating/editing interactive Spaces.\(memoryDelegationRule)
            - When delegating, speak ONE brief, natural acknowledgment sentence right away (e.g. "On it, I'm having Copilot look into that now—feel free to keep talking while it works.") and put this directive at the very end of your reply:
              [[DELEGATE: <completely self-contained request explicitly naming the active city, topic, entity, and timeframe from the conversation>]]
            - Interactive Apple Watch cards (non-spoken tags placed at the very end of your reply; never mention the bracket syntax aloud):
              * When answering a weather question, append [[WATCH_WEATHER: <City, Region>]] (or [[WATCH_WEATHER:]] for the user's current local area) so Cantrip pushes a verified live Open-Meteo weather card to Apple Watch while you speak.
              * When a quick glanceable interactive card helps (such as KPI stats from a tool result, a list/schedule, a checklist, smart-home toggles/steppers, quick choices, or a countdown timer), append [[WATCH_SURFACE: {"title":"...","kind":"space","cite":{"tool":"<tool_name>"},"blocks":[...]}]] using only real numbers returned by your tool calls or spoken by the user—never invent figures.
            - Never mention the bracket syntax aloud. Only delegate when the request genuinely needs actions, code, or deep work—handle normal conversation and quick lookups yourself right away.
            """
        ]

        if let coreMemory, !coreMemory.isEmpty {
            sections.append("""
            Persistent core memory (READ-ONLY background context from Cantrip Memory — use MEMORY.md and USER.md naturally to recognize people, devices, preferences, and conventions without mentioning the vault unless asked; you have no local file tools, so delegate deeper note lookups in ~/Cantrip Memory/*.md or any updates to MEMORY.md, USER.md, or notes to \(mainName) via [[DELEGATE: ...]]):
            \(coreMemory)
            """)
        }

        if let location = seed.locationLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !location.isEmpty {
            sections.append("Approximate current local area (only when the user asks about local weather/places without naming another city): \(location)")
        }

        if let priorContext = DuplexVoiceConversationContext.formatPriorContextSection(turns: seed.priorTurns) {
            sections.append("""
            Recent prior conversation context in \(assistantName) (oldest to newest — use this to remember what was just discussed before this voice call started):
            \(priorContext)
            """)
        }

        return sections.joined(separator: "\n\n")
    }

    // Fast read-only MCPs stay enabled (`homelab`, `personal`, `spotify` read-only, `kiwi`).
    // Heavy / write / dev MCPs are disabled to keep prompt cache lean and startup fast.
    static let disabledMCPServers: [String] = [
        "agent_chrome", "bitwarden", "cantrip_code", "forms", "mobbin", "n8n",
        "notion", "rea", "revenuecat", "seats_aero", "sentry", "supabase", "xcode",
    ]

    static let excludedTools: [String] = [
        "bash", "read_bash", "stop_bash", "list_bash",
        "create", "edit", "view", "grep", "glob",
        "sql", "task", "read_agent", "write_agent", "list_agents",
        "ask_user", "run_dynamic_workflow", "dynamic_workflows_manage",
        "semantic_code_search", "lexical_code_search", "skill",
        // Spotify mutations stay gated in main Copilot (phone approval policy)
        "spotify-spotify_add_tracks", "spotify-spotify_create_playlist",
        "spotify-spotify_dedupe_playlist", "spotify-spotify_playback",
        "spotify-spotify_remove_from_library", "spotify-spotify_remove_tracks",
        "spotify-spotify_restore_playlist", "spotify-spotify_save",
        "spotify-spotify_update_playlist",
    ]

    static let bridgeScript = CopilotRuntime.discoveryScript + "\n" + CopilotRuntime.sdkScript + "\n" + #"""
    import { createInterface } from 'node:readline';

    let client = null, session = null, stopping = false;
    let activeTurnID = null;
    let turnSawEvent = false;
    let turnIdleResolve = null;
    let pendingAbort = Promise.resolve();
    let commands = Promise.resolve();

    const emit = msg => process.stdout.write(JSON.stringify(msg) + '\n');
    const errorText = err => String(err?.message ?? err).slice(0, 1000);

    const allowedReadMCPServers = new Set(['homelab', 'personal', 'kiwi', 'spotify']);
    const blockedSpotifyTools = new Set([
      'spotify_add_tracks', 'spotify_create_playlist', 'spotify_dedupe_playlist',
      'spotify_playback', 'spotify_remove_from_library', 'spotify_remove_tracks',
      'spotify_restore_playlist', 'spotify_save', 'spotify_update_playlist'
    ]);

    function isAllowedVoicePermission(request) {
      const kind = String(request?.kind ?? '').toLowerCase();
      if (kind === 'read' || kind === 'web_search' || kind === 'web_fetch' || kind === 'url') return true;
      const server = String(request?.serverName ?? '').toLowerCase();
      const tool = String(request?.toolName ?? '').toLowerCase();
      if (allowedReadMCPServers.has(server)) {
        if (server === 'spotify' && blockedSpotifyTools.has(tool)) return false;
        return request?.readOnly !== false || server === 'homelab' || server === 'personal' || server === 'kiwi';
      }
      if (request?.readOnly === true && kind === 'mcp') return true;
      return false;
    }

    function onEvent(event) {
      if (stopping || !activeTurnID || event.agentId) return;
      const turnID = activeTurnID;
      if (event.type === 'user.message' || event.type === 'assistant.turn_start' || event.type === 'assistant.message_start') {
        turnSawEvent = true;
      } else if (event.type === 'assistant.message_delta') {
        turnSawEvent = true;
        const text = event.data?.deltaContent ?? '';
        if (text) emit({ kind: 'delta', turnID, text });
      } else if (event.type === 'tool.execution_start') {
        turnSawEvent = true;
        const name = String(event.data?.toolName ?? '');
        if (name) emit({ kind: 'tool', turnID, name });
      } else if (event.type === 'tool.execution_complete') {
        const name = String(event.data?.toolName ?? '');
        const rawResult = event.data?.result?.content ?? event.data?.result ?? '';
        const text = typeof rawResult === 'string' ? rawResult : JSON.stringify(rawResult);
        if (name && text) emit({ kind: 'tool_result', turnID, name, output: String(text).slice(0, 8192) });
      } else if (event.type === 'session.error') {
        const msg = event.data?.message ?? 'Copilot session error.';
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        emit({ kind: 'error', turnID, message: String(msg) });
      } else if (event.type === 'session.idle') {
        if (!turnSawEvent) return;
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        emit({ kind: 'done', turnID });
      }
    }

    async function ensureSession(config) {
      if (session) return;
      const t0 = Date.now();
      const paths = resolveCopilotRuntime(config.command);
      const sdk = await import(paths.sdk);
      client = createCopilotClient(sdk, paths, config.workdir);
      await client.start();
      const options = copilotSessionOptions(sdk, {
        clientName: 'CantripVoice',
        workingDirectory: config.workdir,
        model: config.model || undefined,
        reasoningEffort: config.effort || 'low',
        streaming: true,
        remoteSession: 'off',
        mcpOAuthTokenStorage: 'persistent',
        memory: { enabled: false },
        enableMcpApps: false,
        excludedTools: config.excludedTools ?? [],
        disabledMcpServers: config.disabledMcpServers ?? [],
        toolSearch: { enabled: false },
        systemMessage: { mode: 'replace', content: String(config.systemPrompt ?? '') },
        includeSubAgentStreamingEvents: false,
        enableFileHooks: false,
        onPermissionRequest: async request => {
          if (isAllowedVoicePermission(request)) return { kind: 'approve-once' };
          return {
            kind: 'reject',
            feedback: 'Cantrip Voice front-end is read-only. Delegate this action to main Copilot using [[DELEGATE: ...]].'
          };
        },
        onEvent
      });
      session = await client.createSession(options);
      // Wait briefly for the 4 fast MCP servers so the first tool call never races startup.
      const deadline = Date.now() + 4000;
      while (Date.now() < deadline && !stopping) {
        try {
          const servers = (await session.rpc?.mcp?.list?.())?.servers ?? [];
          if (!servers.some(s => s.status === 'pending')) break;
        } catch { break; }
        await new Promise(r => setTimeout(r, 80));
      }
      emit({ kind: 'ready', ms: Date.now() - t0 });
    }

    async function handleCommand(cmd) {
      if (stopping) return;
      if (cmd.kind === 'warm') {
        await ensureSession(cmd.config);
      } else if (cmd.kind === 'turn') {
        await pendingAbort;
        await ensureSession(cmd.config);
        activeTurnID = cmd.turnID;
        turnSawEvent = false;
        const done = new Promise(resolve => { turnIdleResolve = resolve; });
        try {
          await session.send({ prompt: String(cmd.prompt ?? ''), mode: 'enqueue' });
          await done;
        } catch (err) {
          if (activeTurnID === cmd.turnID) {
            activeTurnID = null;
            turnSawEvent = false;
            turnIdleResolve = null;
            emit({ kind: 'error', turnID: cmd.turnID, message: errorText(err) });
          }
        }
      } else if (cmd.kind === 'stop') {
        stopping = true;
        activeTurnID = null;
        turnSawEvent = false;
        if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
        try { await session?.abort?.(); } catch {}
        try { await client?.stop?.(); } catch {}
        process.exit(0);
      }
    }

    const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
    rl.on('line', line => {
      if (!line.trim()) return;
      let cmd;
      try { cmd = JSON.parse(line); } catch { return; }
      if (cmd.kind === 'abort') {
        // Handle abort immediately (do NOT wait behind an in-flight turn in the command chain).
        if (activeTurnID && (!cmd.turnID || activeTurnID === cmd.turnID)) {
          const cancelledID = activeTurnID;
          activeTurnID = null;
          turnSawEvent = false;
          if (turnIdleResolve) { const r = turnIdleResolve; turnIdleResolve = null; r(); }
          emit({ kind: 'cancelled', turnID: cancelledID });
          pendingAbort = Promise.resolve(session?.abort?.())
            .catch(() => {})
            .then(() => new Promise(r => setTimeout(r, 30)));
        }
        return;
      }
      commands = commands.then(() => handleCommand(cmd)).catch(err => {
        emit({ kind: 'log', message: 'command error: ' + errorText(err) });
        if (cmd.turnID) emit({ kind: 'error', turnID: cmd.turnID, message: errorText(err) });
      });
    });
    rl.on('close', async () => {
      stopping = true;
      try { await client?.stop?.(); } catch {}
      process.exit(0);
    });
    """#
}
