import Foundation

// MARK: - Async Cantrip Home Delegation Bridge

/// Dispatches `delegate.request` events emitted by the duplex voice worker into Cantrip Home
/// asynchronously without blocking live audio frames, streaming `delegate.progress` and
/// `delegate.result` back to both the worker and the connected iOS client.
@MainActor
final class DuplexHomeDelegationBridge {
    static let maximumConcurrentDelegations = 3
    static let maximumPromptLength = 4_000

    struct Request: Sendable {
        let callID: String
        let prompt: String
        let kind: String
        let clientLocation: RemoteClientLocation?
        /// The chat the call belongs to ("familiar", "home" or "watch"); nil when unknown.
        let origin: String?
        /// What the model is told with the request and the chat doesn't show.
        let background: String?

        init(callID: String, prompt: String, kind: String, clientLocation: RemoteClientLocation? = nil, origin: String? = nil,
             background: String? = nil) {
            self.origin = origin
            self.background = background
            self.callID = callID
            self.prompt = prompt
            self.kind = kind
            self.clientLocation = clientLocation
        }
    }

    struct ResultPayload: Equatable, Sendable {
        let callID: String
        let ok: Bool
        let spoken: String
        let summary: String
        let error: String?
        /// The whole answer as it was written, for the screen. Never sent to a client as it is.
        var reply = ""
        var cards: [CardDocument] = []
        /// Cards the chat is still looking up once the words are ready.
        var lateCards: LateCards?
    }

    struct LateCards: Equatable, Sendable {
        let id = UUID()
        let load: @MainActor @Sendable () async -> [CardDocument]
        static func == (left: Self, right: Self) -> Bool { left.id == right.id }
    }

    /// What there is to show for a finished request: first the words, then again with late cards.
    struct Answer: Sendable {
        let callID: String
        let reply: String
        let cards: [CardDocument]
    }

    typealias Executor = @MainActor (
        _ request: Request,
        _ onProgress: @escaping @MainActor (String, String) -> Void
    ) async -> ResultPayload

    /// How long a map or forecast may take after the words. Tests shorten it.
    nonisolated(unsafe) static var lateCardLimit: TimeInterval = 20
    /// Tests replace how a request is sent to its chat.
    static var makeTurns: @MainActor () -> VoiceTurns = { VoiceTurns() }

    private var inFlight: [String: Task<Void, Never>] = [:]
    private var loadingCards: [String: Task<Void, Never>] = [:]
    private let executor: Executor

    init(executor: Executor? = nil) {
        self.executor = executor ?? Self.defaultHomeExecutor
    }

    func handle(
        _ request: Request,
        onAnswer: @escaping @Sendable (Answer) -> Void = { _ in },
        emit: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let trimmedCallID = request.callID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCallID.isEmpty, !trimmedPrompt.isEmpty, trimmedPrompt.count <= Self.maximumPromptLength else {
            emit([
                "type": "delegate.result",
                "callId": trimmedCallID,
                "ok": false,
                "spoken": "I couldn't send that request to Home.",
                "summary": "",
                "error": "Invalid delegation request.",
            ])
            return
        }
        guard inFlight[trimmedCallID] == nil else { return }
        guard inFlight.count < Self.maximumConcurrentDelegations else {
            emit([
                "type": "delegate.result",
                "callId": trimmedCallID,
                "ok": false,
                "spoken": "Home is already handling a few tasks right now. Try again in a moment.",
                "summary": "",
                "error": "Too many concurrent delegations.",
            ])
            return
        }

        let targetDisplay: String
        switch request.kind {
        case "watch": targetDisplay = "Watch Voice"
        case "familiar": targetDisplay = "Familiar"
        default: targetDisplay = "Cantrip Home"
        }

        emit([
            "type": "delegate.progress",
            "callId": trimmedCallID,
            "status": "queued",
            "detail": "Sent to \(targetDisplay)…",
        ])

        let normalized = Request(
            callID: trimmedCallID,
            prompt: trimmedPrompt,
            kind: request.kind,
            clientLocation: request.clientLocation,
            origin: request.origin,
            background: request.background
        )
        let exec = executor
        inFlight[trimmedCallID] = Task { @MainActor [weak self] in
            defer { self?.inFlight.removeValue(forKey: trimmedCallID) }
            let result = await exec(normalized) { status, detail in
                emit([
                    "type": "delegate.progress",
                    "callId": trimmedCallID,
                    "status": status,
                    "detail": detail,
                ])
            }
            guard !Task.isCancelled else { return }
            var payload: [String: Any] = [
                "type": "delegate.result",
                "callId": result.callID,
                "ok": result.ok,
                "spoken": result.spoken,
                "summary": result.summary,
            ]
            if let error = result.error { payload["error"] = error }
            // Before the result, so the screen is ready when the voice starts.
            if result.ok, !result.reply.isEmpty || !result.cards.isEmpty {
                onAnswer(Answer(callID: trimmedCallID, reply: result.reply, cards: result.cards))
            }
            emit(payload)
            guard result.ok, result.cards.isEmpty, let late = result.lateCards, let self else { return }
            self.loadingCards[trimmedCallID] = Task { @MainActor [weak self] in
                let cards = await late.load()
                self?.loadingCards.removeValue(forKey: trimmedCallID)
                guard !Task.isCancelled, !cards.isEmpty else { return }
                onAnswer(Answer(callID: trimmedCallID, reply: result.reply, cards: cards))
            }
        }
    }

    func cancelAll() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        for task in loadingCards.values { task.cancel() }
        loadingCards.removeAll()
    }

    /// Runs the prompt through Cantrip Home, Familiar, or the dedicated Watch Voice tab via
    /// `VoiceTurns` without blocking audio.
    static func defaultHomeExecutor(
        _ request: Request,
        _ onProgress: @escaping @MainActor (String, String) -> Void
    ) async -> ResultPayload {
        let targetName: String
        switch request.kind {
        case "watch": targetName = "Watch Voice"
        case "familiar": targetName = "Familiar"
        default: targetName = "Cantrip Home"
        }
        let turns = makeTurns()
        turns.chatName = targetName
        turns.home = {
            if let provided = DuplexVoiceGateway.shared.sessionProvider?(request.kind) {
                return provided
            }
            return request.kind == "home" ? VoiceTurns.shared.home() : nil
        }
        let turn: VoiceTurn
        do {
            let namedLocation = await request.clientLocation?.named()
            turn = try turns.start(request.prompt, client: RemoteClientMessage(location: namedLocation, background: request.background))
        } catch {
            return ResultPayload(
                callID: request.callID,
                ok: false,
                spoken: error.localizedDescription,
                summary: "",
                error: error.localizedDescription
            )
        }
        if request.origin == "familiar", request.kind != "familiar", let source = turns.home() {
            // On its own: the answer reaches the chat even when the call has ended or stopped waiting.
            Task { await FamiliarCallAnswers.deliver(turn, of: turns, from: source) }
        }
        onProgress("thinking", "Working in \(targetName)…")
        var lastStatus = turn.status
        var lastReplyLength = 0
        let deadline = Date().addingTimeInterval(min(VoiceTurns.replyLimit, 180))
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(350)) // check:allow-timer: follows the chat's turn, which posts no event
            guard let current = turns.refresh(turn.id) else {
                return ResultPayload(
                    callID: request.callID,
                    ok: false,
                    spoken: "The \(targetName) request was lost.",
                    summary: "",
                    error: "Voice turn disappeared."
                )
            }
            if current.status == .done {
                let spoken = VoiceSpeech.spokenText(current.reply, limit: 800)
                return ResultPayload(
                    callID: request.callID,
                    ok: true,
                    spoken: spoken.isEmpty ? "Done." : spoken,
                    summary: String(current.reply.prefix(1_200)),
                    error: nil,
                    reply: current.reply,
                    cards: turns.cards(for: turn.id),
                    lateCards: LateCards { await turns.waitForCards(turn.id, seconds: lateCardLimit) }
                )
            }
            if current.status == .failed {
                let err = current.error ?? "\(targetName) couldn't complete that request."
                return ResultPayload(
                    callID: request.callID,
                    ok: false,
                    spoken: err,
                    summary: "",
                    error: err
                )
            }
            if current.status != lastStatus || current.reply.count > lastReplyLength + 80 {
                lastStatus = current.status
                lastReplyLength = current.reply.count
                let snippet = current.reply.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = snippet.isEmpty ? "Working in \(targetName)…" : String(snippet.suffix(120))
                onProgress(current.status.rawValue, detail)
            }
        }
        return ResultPayload(
            callID: request.callID,
            ok: false,
            spoken: "\(targetName) is still working on that—I'll leave the full reply in your chat.",
            summary: "",
            error: "Timed out waiting for \(targetName)."
        )
    }
}
