import Foundation

/// Why an agent's turn ended, in one form for every backend. A backend sends it as
/// `BackendEvent.turnEnd` right before its terminal event, so the app, the queue, failover and the
/// clients act on `reason` instead of reading an error's wording.
///
/// `reason` is only ever what the backend stated (its code, status or exit) or what Cantrip itself
/// did. Anything else is `unknown`, with the backend's own words in `message`.
struct TurnEnd: Codable, Equatable, Sendable {
    /// Raw values are on the wire and in saved transcripts: add, never rename. A value this build
    /// doesn't know reads as `unknown`.
    enum Reason: String, Codable, CaseIterable, Sendable {
        /// The agent finished its turn.
        case finished
        /// The plan, quota, spend limit or its rate limit is used up for now.
        case usageLimit
        /// The model or its provider's safety policy declined to answer.
        case refusal
        /// Someone stopped the turn.
        case cancelled
        /// The provider, the CLI or Cantrip's watchdog gave up waiting.
        case timedOut
        /// A permission, a hook or Cantrip's policy ended the turn (a denied tool alone doesn't).
        case denied
        /// The agent's process or stream ended mid-turn, or never started.
        case crashed
        /// The conversation no longer fits the model's context window.
        case contextFull
        /// The reply was cut at the model's output limit.
        case outputLimit
        /// The turn used up its allowed steps or budget.
        case turnLimit
        /// Signed out, or the account isn't allowed to do this.
        case unauthorized
        /// The chosen model doesn't exist or isn't available to this account.
        case modelUnavailable
        /// The provider's server failed or was too busy.
        case serverError
        /// The connection to the provider couldn't be made or was lost.
        case network
        /// The backend didn't say why, or said something Cantrip doesn't recognise.
        case unknown

        init(from decoder: Decoder) throws {
            self = Reason(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }

        /// What every client shows; nil when the backend's own message is all there is to say.
        var label: String? {
            switch self {
            case .finished, .unknown: nil
            case .usageLimit: "Usage limit reached"
            case .refusal: "The model declined to answer"
            case .cancelled: "Stopped"
            case .timedOut: "Timed out"
            case .denied: "Blocked by a permission or policy"
            case .crashed: "The agent stopped unexpectedly or couldn't start"
            case .contextFull: "The conversation is too long for this model"
            case .outputLimit: "Cut off at the model's reply limit"
            case .turnLimit: "Reached the limit for one turn"
            case .unauthorized: "Signed out or not allowed"
            case .modelUnavailable: "Model not available"
            case .serverError: "The provider's server failed or was too busy"
            case .network: "Connection problem"
            }
        }
    }

    let reason: Reason
    /// The backend's own code for it ("usageLimitExceeded", "http/503", "print_timeout"); nil when
    /// it gave none and the reason comes from its message or from Cantrip.
    var code: String? = nil
    /// The backend's own message, unchanged; empty when it sent none.
    var message: String = ""

    static let finished = TurnEnd(reason: .finished)

    /// What clients get next to a message; nil for a normal finish.
    var snapshot: [String: Any]? {
        guard reason != .finished else { return nil }
        var result: [String: Any] = ["reason": reason.rawValue]
        result["label"] = reason.label
        result["code"] = code
        return result
    }

    /// What an HTTP status says by itself; nil when it doesn't say why (400, 404, ...).
    static func reason(httpStatus: Int?) -> Reason? {
        switch httpStatus {
        case 401, 403: .unauthorized
        case 408, 504: .timedOut
        case 429: .serverError
        case let status? where (500...599).contains(status): .serverError
        default: nil
        }
    }

    /// What a failed connection says.
    static func reason(_ error: Error) -> Reason? {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain else { return nil }
        switch error.code {
        case NSURLErrorTimedOut: return .timedOut
        case NSURLErrorCancelled: return .cancelled
        case NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
             NSURLErrorDNSLookupFailed, NSURLErrorNetworkConnectionLost, NSURLErrorSecureConnectionFailed:
            return .network
        default: return nil
        }
    }

    /// What the `finish_reason` of a model's last reply says (OpenAI's names, which Copilot uses too).
    static func finished(_ finishReason: String?) -> TurnEnd {
        switch finishReason {
        case nil, "", "stop", "tool_calls", "function_call", "end_turn": .finished
        case "length": TurnEnd(reason: .outputLimit, code: finishReason)
        case "content_filter": TurnEnd(reason: .refusal, code: finishReason)
        case "abort": TurnEnd(reason: .cancelled, code: finishReason)
        default: TurnEnd(reason: .unknown, code: finishReason)
        }
    }

    /// What ACP's `stopReason` says.
    static func finished(acpStopReason: String?) -> TurnEnd {
        switch acpStopReason?.lowercased() {
        case nil, "", "end_turn", "endturn", "completed": .finished
        case "cancelled": TurnEnd(reason: .cancelled, code: acpStopReason)
        case "refusal": TurnEnd(reason: .refusal, code: acpStopReason)
        case "max_tokens": TurnEnd(reason: .outputLimit, code: acpStopReason)
        case "max_turn_requests": TurnEnd(reason: .turnLimit, code: acpStopReason)
        default: TurnEnd(reason: .unknown, code: acpStopReason)
        }
    }
}
