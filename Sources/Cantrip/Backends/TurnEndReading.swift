import Foundation

// How a turn's reason is read from what a backend gave. Apart from `TurnEnd` itself, which the run
// journal and the stream parser build without the failover classifier.

extension TurnEnd {
    /// `known` is what the backend's own code means. Without one, `message` speaks if it says it in
    /// words Cantrip knows, then the HTTP status, then what Cantrip saw itself (`otherwise`).
    static func stated(_ known: Reason?, httpStatus: Int? = nil, otherwise: Reason = .unknown,
                       code: String? = nil, message: String) -> TurnEnd {
        let said = known ?? BackendFailoverClassifier.reason(statedIn: message)
        let reason = said == .unknown ? Self.reason(httpStatus: httpStatus) ?? otherwise : said
        return TurnEnd(reason: reason, code: code ?? httpStatus.map { "http/\($0)" }, message: message)
    }

    /// The process or stream ended by itself, or never started; its last words may say why.
    static func crashed(code: String? = nil, _ message: String) -> TurnEnd {
        .stated(nil, otherwise: .crashed, code: code, message: message)
    }
}

/// Holds a turn's `turnEnd` until its terminal event. A source that sent none (a test's stub, an
/// adapter outside the contract) is read from its message alone.
struct PendingTurnEnd {
    private var end: TurnEnd?

    mutating func note(_ end: TurnEnd) { self.end = end }

    mutating func finish() -> TurnEnd {
        defer { end = nil }
        return end ?? .finished
    }

    mutating func fail(_ message: String) -> TurnEnd {
        defer { end = nil }
        if let end, end.reason != .finished { return end }
        return .stated(nil, message: message)
    }
}

extension BackendEvent {
    /// The terminal event with its reason before it, the only way a backend should end a turn.
    static func ending(_ end: TurnEnd, failure: String? = nil) -> [BackendEvent] {
        [.turnEnd(end), failure.map(BackendEvent.failure) ?? .done]
    }
}
