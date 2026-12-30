import Foundation

/// A background Home run (a scheduled task, an incident) whose turn ends without a reply. Its reply
/// is the run's whole result, so an empty one is a failure, also after hours of tool calls: the run
/// is tried once more, on the next backend in the fallback order when there is one, and after that
/// it ends as failed.
@MainActor
extension ChatSession {
    /// `TurnEnd.code` of a background run's turn that finished without a reply.
    static let emptyReplyCode = "empty_reply"

    /// What this attempt of the run said: its last reply with any text. Every retry starts with a
    /// user message, so an earlier attempt's text doesn't count. Nil when it said nothing.
    var homeRunReply: String? {
        let start = messages.lastIndex { $0.role == .user } ?? messages.startIndex
        return messages[start...].last {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.text
    }

    /// Why a background run's turn that finished as `end` counts as failed; nil when it replied.
    /// Read before Home's blocks are taken out of the reply: one with only blocks is a reply.
    func emptyHomeReply(after end: TurnEnd) -> TurnEnd? {
        guard isCantripHomeRun, cantripHomeShadow == nil, cantripHomeCorrection == nil, currentRunID != nil,
              homeRunReply == nil else { return nil }
        let kind = runningBackendKind ?? currentRunBackend
        let model = kind.map { runModel(for: $0) } ?? ""
        let label = kind.map { model.isEmpty ? $0.rawValue : "\($0.rawValue) · \(settings.fallbackModelLabel($0, model))" }
            ?? "The backend"
        let start = messages.lastIndex { $0.role == .user } ?? messages.startIndex
        let steps = messages[start...].filter { $0.role == .assistant }.reduce(0) { $0 + $1.activities.count }
        var message = "\(label) ended with no reply" + (steps == 0 ? "." : " after \(steps) tool call\(steps == 1 ? "" : "s").")
        // The other reasons have a label of their own, and a backend's words could read as another failure.
        if end.reason == .denied, !end.message.isEmpty { message += " " + end.message }
        Log.write("home: empty reply: \(message.prefix(200))")
        return TurnEnd(reason: end.reason == .finished ? .unknown : end.reason, code: Self.emptyReplyCode, message: message)
    }

    /// Ends a background run whose one retry came back empty too. False: not that case, or the
    /// first empty reply, which goes on to the fallback order like any failure.
    func failAfterSecondEmptyReply(_ end: TurnEnd, showing message: ChatMessage) -> Bool {
        guard end.code == Self.emptyReplyCode else { return false }
        guard cantripHomeEmptyReplyRetried else {
            cantripHomeEmptyReplyRetried = true
            return false
        }
        Log.write("home: the retry ended with no reply too; the run failed")
        reportedUsageLimit = nil
        recordInterruption(end.message, end: end)
        appendRunMessage(message)
        completeRun(status: "failed", summary: end.message)
        finishStream()
        return true
    }
}

extension CantripHomeStore {
    /// The result of a run that ended without one.
    static let noReply = "The run ended with no reply."

    /// What to record for a run that ended as `status`: however it got there, nothing said is never a success.
    static func neverSilentSuccess(_ status: String, _ summary: String) -> (status: String, summary: String) {
        let silent = status == "succeeded" && summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return silent ? ("failed", noReply) : (status, summary)
    }
}
