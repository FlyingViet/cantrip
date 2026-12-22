import Foundation

/// One voice turn's stages in milliseconds after the transcript arrived, logged once per turn so a
/// slow reply shows which stage was slow. Times only: never what was said.
struct VoiceTurnTiming {
    enum Stage: String, CaseIterable {
        case brainFirstText, firstSentence, toolStart, toolResult, firstAudio, displayFrame, displayReady, displayDrawn
    }

    /// "brain", "weather", "step", "timer": who answered.
    var route = "brain"
    private let startedAt: Date
    /// The worker's own times before the transcript: silence it waited out, then transcription.
    private let endpointMs: Int?
    private let sttMs: Int?
    private var marks: [Stage: Int] = [:]
    private var isLogged = false

    init(final: [String: Any] = [:], now: Date = Date()) {
        startedAt = now
        endpointMs = (final["endpointMs"] as? NSNumber)?.intValue
        sttMs = (final["sttMs"] as? NSNumber)?.intValue
    }

    /// Keeps the first time a stage is reached.
    mutating func mark(_ stage: Stage, now: Date = Date()) {
        guard marks[stage] == nil else { return }
        marks[stage] = max(0, Int((now.timeIntervalSince(startedAt) * 1_000).rounded()))
    }

    subscript(stage: Stage) -> Int? { marks[stage] }

    /// The log line, once; nil for a turn that never got anywhere.
    mutating func line() -> String? {
        guard !isLogged, !marks.isEmpty else { return nil }
        isLogged = true
        var parts = ["route=\(route)"]
        if let endpointMs { parts.append("endpoint=\(endpointMs)") }
        if let sttMs { parts.append("stt=\(sttMs)") }
        parts += Stage.allCases.compactMap { stage in marks[stage].map { "\(stage.rawValue)=\($0)" } }
        return parts.joined(separator: " ")
    }
}
