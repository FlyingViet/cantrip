import Foundation
import XCTest
@testable import Cantrip

/// Which catch-up a reconnect gets: the in-memory ring only replays when it holds every frame
/// after the client's cursor; otherwise durable rows or a `resync`, never a gapped sequence.
final class RemoteSSECatchUpPlanXCTests: XCTestCase {
    func testRingReplaysOnlyWhenItHoldsEverythingAfterTheCursor() {
        let broker = RemoteSSEBroker()
        broker.maxReplayFramesPerSession = 8
        let session = UUID()
        let message = UUID()
        var seqs: [UInt64] = []
        for i in 0..<20 {
            seqs.append(broker.publishTextDelta(sessionID: session, messageID: message, delta: "\(i)", offset: i))
        }
        XCTAssertEqual(broker.replayCount(for: session), 8)
        // The ring holds the last 8 frames: a cursor inside it replays exactly what follows.
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[13]), .replay(Array(seqs[14...])))
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[11]), .replay(Array(seqs[12...])))
        // One frame earlier was trimmed off the ring and never stored: resync, not a gapped replay.
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[10]),
                       .resync(reason: "truncated", latestSeq: seqs[19]))
        // Too far behind: resync regardless.
        broker.maxReplaySeqGap = 4
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[13]),
                       .resync(reason: "gap", latestSeq: seqs[19]))
        broker.maxReplaySeqGap = 128
        // A replay larger than the subscriber's budget becomes a resync too.
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[11], frameBudget: 3),
                       .resync(reason: "budget", latestSeq: seqs[19]))
        // Caught up: nothing to send.
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[19]), .replay([]))
        // Ahead of the tab, which went on from an older copy: it doesn't have everything.
        XCTAssertEqual(broker.catchUpPreview(sessionID: session, afterSeq: seqs[19] + 1), .resync(reason: "ahead", latestSeq: seqs[19]))
    }
}
