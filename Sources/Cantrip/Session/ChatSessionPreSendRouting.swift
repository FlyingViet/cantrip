import Foundation

/// Which backend a run starts on before anything is sent: a blocked backend (signed out, at its
/// limit, in outage, or used up by a usage read) or one whose context window is smaller than the
/// conversation is passed over while a fallback can run. Docs: BACKEND-ONBOARDING.md.
extension ChatSession.FailoverAttempt {
    /// A fixed category for telemetry: never the error's own text.
    static func category(_ kind: BackendFailureKind, end: TurnEnd) -> String {
        if end.code == ChatSession.emptyReplyCode || end.message.lowercased().contains("finished without an answer") { return "empty" }
        if end.code == ChatSession.watchdogCode { return "stall" }
        switch kind {
        case .usageLimit: return "usageLimit"
        case .modelUnavailable: return "modelUnavailable"
        case .providerOutage:
            return BackendFailoverClassifier.outageCooldown(for: end) != nil ? "unrecognised" : "outage"
        case .nonFailover: return "nonFailover"
        }
    }
}

@MainActor
extension ChatSession {
    /// The conversation's size in tokens: the root agent's context at the latest turn that
    /// reported it. nil when no backend has reported one yet.
    var conversationTokens: Int? {
        messages.lazy.reversed().compactMap { $0.promptUsage.flatMap { $0.latestContextTokens ?? $0.contextTokens } }.first
    }

    func fitsConversation(_ kind: BackendKind, _ model: String) -> Bool {
        BackendCapacity.fits(need: conversationTokens, kind, model: model, settings: settings)
    }

    /// Why the run shouldn't start on `kind`: it's blocked (signed out, limited, in outage), or
    /// its context window is smaller than the conversation. nil: start there.
    func preSendSkip(_ kind: BackendKind, model: String) -> (block: BackendLimitTracker.RoutingBlock?, tooSmall: Bool)? {
        if let block = BackendLimitTracker.shared.routingBlock(kind, model: model) { return (block, false) }
        return fitsConversation(kind, model) ? nil : (nil, true)
    }

    func contextSkipNotice(_ kind: BackendKind, model: String, nextLabel: String) -> String {
        let window = BackendCapacity.contextWindow(kind, model: model, settings: settings).map(BackendCapacity.tokenLabel) ?? "?"
        let need = conversationTokens.map(BackendCapacity.tokenLabel) ?? "?"
        let label = model.isEmpty ? kind.rawValue : "\(kind.rawValue) · \(settings.fallbackModelLabel(kind, model))"
        Log.write("routing: \(label) window \(window) < conversation \(need); starting on \(nextLabel)")
        return "\(label)'s \(window) context window is smaller than this conversation (about \(need) tokens). Using \(nextLabel)."
    }
}
