import Foundation

/// A transcript a cache was built from, with a test for "still the same messages" that
/// costs nothing per message.
///
/// The snapshot keeps its own reference to the array. Swift arrays copy on write, so while
/// that reference is alive any change to the model's copy moves it to new storage: a
/// transcript in the same storage, with the same count, holds the same messages. A
/// transcript that was merely replaced by an equal one reads as different, which only costs
/// a rebuild.
struct CantripTranscriptSnapshot {
    private let messages: [CantripRemoteMessage]

    init(_ messages: [CantripRemoteMessage]) {
        self.messages = messages
    }

    func holds(_ other: [CantripRemoteMessage]) -> Bool {
        guard messages.count == other.count else { return false }
        if messages.isEmpty { return true }
        return messages.withUnsafeBufferPointer { mine in
            other.withUnsafeBufferPointer { theirs in mine.baseAddress == theirs.baseAddress }
        }
    }
}

/// What a transcript build needs from the whole transcript, worked out once per transcript.
struct CantripTranscriptDerivations {
    typealias FoldedConsultations = (byOwner: [String: [CantripRemoteHandoffResult]], foldedIDs: Set<String>)

    let threadLines: [String: CantripThreadLine]
    let foldedConsultations: FoldedConsultations
    let latestBrowserReplyID: String?

    static var empty: CantripTranscriptDerivations {
        CantripTranscriptDerivations(
            threadLines: [:], foldedConsultations: (byOwner: [:], foldedIDs: []), latestBrowserReplyID: nil
        )
    }

    init(threadLines: [String: CantripThreadLine], foldedConsultations: FoldedConsultations,
         latestBrowserReplyID: String?) {
        self.threadLines = threadLines
        self.foldedConsultations = foldedConsultations
        self.latestBrowserReplyID = latestBrowserReplyID
    }

    init(of transcript: [CantripRemoteMessage]) {
        threadLines = CantripThreadLine.lines(in: transcript)
        foldedConsultations = CantripTurnActivityModel.foldConsultations(in: transcript)
        latestBrowserReplyID = CantripBrowserPreviewLogic.latestBrowserReplyID(in: transcript)
    }
}

/// Per-transcript lookups for the chat views, kept until the transcript they were built from
/// changes. Every read checks the transcript it is handed against the one it holds, so a
/// lookup never answers from an older transcript; a miss rebuilds in one pass.
@MainActor
final class ChatTranscriptCaches {
    private var index: (snapshot: CantripTranscriptSnapshot, inputs: Int, byTurn: [UUID: CantripRemoteMessage])?
    private var derivations: (snapshot: CantripTranscriptSnapshot, value: CantripTranscriptDerivations)?
    /// How many times each cache was rebuilt. Tests read these.
    private(set) var indexBuilds = 0
    private(set) var derivationBuilds = 0

    /// The transcript message shown by `turnID`, with only the handoff cards still its own to
    /// show: the last message in `transcript` that `messageIDs` maps to that turn, as a scan
    /// would find it. `inputs` changes whenever `messageIDs` or `reported` does.
    func message(for turnID: UUID, in transcript: [CantripRemoteMessage], messageIDs: [String: UUID],
                 reported: Set<String>, inputs: Int) -> CantripRemoteMessage? {
        if let index, index.inputs == inputs, index.snapshot.holds(transcript) {
            return index.byTurn[turnID]
        }
        var byTurn: [UUID: CantripRemoteMessage] = [:]
        byTurn.reserveCapacity(transcript.count)
        for message in transcript {
            // A later message for the same turn replaces an earlier one, like `last(where:)`.
            guard let id = messageIDs[message.id] else { continue }
            byTurn[id] = CantripHandoffCards.visible(message, reported: reported)
        }
        index = (CantripTranscriptSnapshot(transcript), inputs, byTurn)
        indexBuilds += 1
        return byTurn[turnID]
    }

    /// Thread lines, folded consultations and the latest browser reply for `transcript`.
    func derivations(of transcript: [CantripRemoteMessage]) -> CantripTranscriptDerivations {
        if let derivations, derivations.snapshot.holds(transcript) { return derivations.value }
        let value = CantripTranscriptDerivations(of: transcript)
        derivations = (CantripTranscriptSnapshot(transcript), value)
        derivationBuilds += 1
        return value
    }
}
