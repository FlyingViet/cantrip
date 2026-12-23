import Foundation

/// An answer to work handed over in a Familiar call belongs in Familiar's chat too: whole, with its map,
/// whether or not the call is still on. Nothing leaves or enters a private chat.
@MainActor
enum FamiliarCallAnswers {
    static let author = "From your call"

    /// Follows one request in the chat that answers it (`source`), then posts the answer.
    static func deliver(_ turn: VoiceTurn, of turns: VoiceTurns, from source: ChatSession,
                        cardSeconds: TimeInterval = DuplexHomeDelegationBridge.lateCardLimit) async {
        while let current = turns.refresh(turn.id) {
            if current.status == .failed { return }
            if current.status == .done { break }
            try? await Task.sleep(for: .seconds(1)) // check:allow-timer: follows another chat's turn, which posts no event
        }
        _ = await turns.waitForCards(turn.id, seconds: cardSeconds)
        let answer = turns.answer(for: turn.id)
        guard let familiar = DuplexVoiceGateway.shared.sessionProvider?("familiar"), !answer.isEmpty else { return }
        // A reply being written stays the last message until it is done.
        let deadline = Date().addingTimeInterval(VoiceTurns.replyLimit)
        while familiar.isStreaming, Date() < deadline {
            try? await Task.sleep(for: .seconds(1)) // check:allow-timer: waits for the chat's own reply to end
        }
        guard !familiar.isStreaming else {
            Log.write("duplex-voice: a call's answer stayed in its own chat; Familiar was busy")
            return
        }
        post(answer, from: source, into: familiar)
    }

    /// Returns whether it was posted.
    @discardableResult
    static func post(_ answer: [ChatMessage], from source: ChatSession, into familiar: ChatSession) -> Bool {
        guard source.id != familiar.id, ![source, familiar].contains(where: { $0.isPrivate || $0.isLocalPrivate }) else { return false }
        let text = answer.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        guard !text.isEmpty else { return false }
        var message = ChatMessage(role: .assistant, text: text)
        message.author = author
        message.completedAt = Date()
        message.placeCard = answer.compactMap(\.placeCard).last
        message.weatherCard = answer.compactMap(\.weatherCard).last
        message.cards = answer.flatMap(\.cards)
        message.linkPreviews = answer.flatMap(\.linkPreviews)
        familiar.messages.append(message)
        familiar.persistTranscript(modifiedMessageID: message.id)
        RemoteControlServer.notifySessionMutated(familiar)
        RemoteSSEBroker.shared.publishMessageUpdated(sessionID: familiar.id, messageID: message.id,
                                                     isStreaming: false, queuedCount: familiar.queued.count)
        return true
    }
}
