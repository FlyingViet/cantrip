import Foundation

/// Home blocks a finished run asked for and Cantrip did not save. A run's result is its
/// "Summary:" section, which the model wrote before it knew, so what wasn't saved is kept apart
/// and put in front of it (CantripHomeStore.complete).
enum CantripHomeUnsavedBlocks {
    private static let reasonLimit = 400

    /// "Record changes were not saved: <reason>", one line per block; nil when everything was saved.
    static func summary(_ failures: [CantripHomeBlockFailure]) -> String? {
        var lines: [String] = []
        for failure in failures {
            let item = failure.kind.item
            let verb = failure.kind == .records ? "were" : "was"
            let reason = failure.message.replacingOccurrences(of: "\n", with: " ")
            let line = "\(item.prefix(1).uppercased())\(item.dropFirst()) \(verb) not saved: "
                + (reason.count > reasonLimit ? "\(reason.prefix(reasonLimit))…" : reason)
            if !lines.contains(line) { lines.append(line) }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The refusals a correction reply left as they were: blocks it didn't send again, and record
    /// changes missing from a records block it did (`refused` are the corrected blocks Cantrip
    /// refused too, which report themselves).
    static func unanswered(_ held: [CantripHomeBlockFailure], by blocks: [CantripHomeBlock],
                           refused: [CantripHomeBlockFailure]) -> [CantripHomeBlockFailure] {
        var open = blocks
        return held.compactMap { failure in
            let batch = records(failure.kind, failure.payload)
            let matches = open.indices.filter { index in
                guard open[index].kind == failure.kind else { return false }
                guard let batch, let sent = records(.records, open[index].payload) else { return true }
                return sent.taskID == batch.taskID
            }
            guard let first = matches.first else { return failure }
            // A refused records block may come back split into several for the same task.
            let answers = batch == nil ? [open[first]] : matches.map { open[$0] }
            for index in (batch == nil ? [first] : matches).reversed() { open.remove(at: index) }
            guard let batch, !answers.contains(where: { answer in
                refused.contains { $0.kind == .records && $0.payload == answer.payload }
            }) else { return nil }
            let sent = answers.reduce(0) { $0 + (records(.records, $1.payload)?.changes.count ?? 0) }
            guard sent < batch.changes.count else { return nil }
            let message = "\(batch.changes.count - sent) of \(batch.changes.count) changes were left out of the "
                + "corrected block. \(failure.message)"
            return .init(kind: .records, payload: failure.payload, message: message,
                         notice: "Could not save all record changes: \(message)")
        }
    }

    private static func records(_ kind: CantripHomeBlock.Kind, _ payload: String) -> CantripHomeTaskRecordBatch? {
        guard kind == .records else { return nil }
        return try? CantripHomeProtocol.decode(CantripHomeTaskRecordBatch.self, from: payload)
    }
}

extension CantripHomeTaskWorkspace {
    /// Names every missing record. A model that copied an ID wrong usually kept its first group,
    /// so the one record that shares it is named too; it is never used in the ID's place.
    func recordsNotFound(_ ids: [UUID]) -> CantripHomeError {
        let lines = ids.map { id in
            let near = records.filter { $0.id.uuidString.prefix(8) == id.uuidString.prefix(8) }
            return "Task record \(id.uuidString) not found."
                + (near.count == 1 ? " The closest existing ID is \(near[0].id.uuidString)." : "")
        }
        return CantripHomeError(404, lines.joined(separator: " "))
    }
}

extension ChatSession {
    /// Tells the reply, and the run's saved result, that these blocks were not saved.
    func reportUnsavedHomeBlocks(_ failures: [CantripHomeBlockFailure]) {
        cantripHomeNotices += failures.map(\.notice)
        cantripHomeUnsaved += failures
    }

    /// What this run did not save, also when it was stopped while Cantrip waited for a correction.
    var cantripHomeUnsavedSummary: String? {
        CantripHomeUnsavedBlocks.summary(cantripHomeUnsaved + cantripHomeHeldFailures)
    }

    /// A finished background run's notification was written before its last blocks were read.
    func markCompletionUnsaved() {
        guard isCantripHomeRun, !cantripHomeUnsaved.isEmpty, let sent = remoteCompletion else { return }
        remoteCompletion = RemoteCompletion(
            id: sent.id, sessionID: sent.sessionID, title: sent.title,
            summary: "Some changes were not saved. \(sent.summary)", completedAt: sent.completedAt,
            kind: sent.kind, expiresAt: sent.expiresAt, homeRun: sent.homeRun, topic: sent.topic
        )
    }
}
