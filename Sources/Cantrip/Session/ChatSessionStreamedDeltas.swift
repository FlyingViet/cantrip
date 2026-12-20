import Foundation

/// What `ChatSession.handle` keeps between streamed deltas, so a delta costs the same at the end
/// of a long reply as at its start.
struct StreamedDeltaState {
    /// True while one text or thinking delta is applied. The transcript and status it changes
    /// reach paired clients' snapshots once, when the main queue's turn ends
    /// (`RemoteControlServer.noteSessionStreamed`); every other change reaches them at once.
    var coalescing = false
    var offset = StreamedTextOffset()
    var log = StreamedDeltaLog()
}

/// How many Characters a growing reply holds, without recounting it for every delta.
///
/// A delta's offset is the reply's Character count before it. Counting is a walk over the whole
/// reply, so this keeps the count and adds each delta to it. Appending never moves a boundary
/// inside the text already there (a grapheme break depends on what precedes it and on the one
/// scalar after it); only the last Character can grow, when the delta starts with something that
/// joins it (a combining mark, a ZWJ sequence, the second half of a flag, the LF of a CRLF). So
/// the new count is the old one, less the last Character, plus the count of that Character and the
/// delta together.
///
/// The kept count is used only while `revision` (the session's `remoteMessageRevision`, replaced
/// on every transcript change) is the one seen after the last delta; anything else that touched
/// the transcript means one fresh count.
struct StreamedTextOffset {
    private var messageID: UUID?
    private var revision: UUID?
    private var count = 0
    /// Whole-reply counts made: one when a reply starts or something else changed the transcript.
    private(set) var recounts = 0

    /// The Character count of `text`, the reply as it is before the next delta.
    mutating func offset(of text: String, messageID: UUID, revision: UUID) -> Int {
        if self.messageID == messageID, self.revision == revision { return count }
        self.messageID = messageID
        count = text.count
        recounts += 1
        return count
    }

    /// `delta` was appended to the reply whose count `offset(of:)` just returned; `last` is that
    /// reply's last Character before the append and `revision` the transcript's revision after it.
    mutating func appended(_ delta: String, after last: Character?, revision: UUID) {
        if let last {
            count += (String(last) + delta).count - 1
        } else {
            count += delta.count
        }
        self.revision = revision
    }
}

/// The log's `ui: textDelta` lines: the first delta at once, then at most one line a second that
/// says how many deltas and characters it stands for. A line per delta was a file write per token.
struct StreamedDeltaLog {
    static let interval: TimeInterval = 1

    private var deltas = 0
    private var characters = 0
    private var lastLine: TimeInterval?

    /// The line to write for this delta, if one is due.
    mutating func line(for delta: String, now: TimeInterval) -> String? {
        deltas += 1
        characters += delta.count
        if let lastLine, now - lastLine < Self.interval { return nil }
        lastLine = now
        return take()
    }

    /// The line for deltas not yet reported: written before any other event's line, so the log
    /// keeps the order things happened in.
    mutating func flush() -> String? {
        lastLine = nil
        return take()
    }

    private mutating func take() -> String? {
        guard deltas > 0 else { return nil }
        defer { deltas = 0; characters = 0 }
        return deltas == 1 ? "ui: textDelta(\(characters) chars)" : "ui: textDelta ×\(deltas) (\(characters) chars)"
    }
}

extension ChatSession {
    /// The transcript or status changed: paired clients' snapshots follow at once, or, for a
    /// streamed delta, when this main-queue turn ends.
    func noteRemoteMutation() {
        if deltaStream.coalescing {
            RemoteControlServer.noteSessionStreamed(self)
        } else {
            RemoteControlServer.notifySessionMutated(self)
        }
    }

    /// Appends a streamed delta to reply `index` and returns the offset it starts at.
    func appendStreamedText(_ delta: String, toMessageAt index: Int) -> Int {
        let offset = deltaStream.offset.offset(of: messages[index].text, messageID: messages[index].id,
                                               revision: remoteMessageRevision)
        let last = messages[index].text.last
        messages[index].text += delta
        deltaStream.offset.appended(delta, after: last, revision: remoteMessageRevision)
        return offset
    }
}
