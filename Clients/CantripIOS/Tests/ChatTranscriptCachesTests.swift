import Foundation
import XCTest
@testable import Hermes

/// The per-transcript lookups behind the chat views: built once per transcript, and never
/// answering from a transcript that has since changed.
@MainActor
final class ChatTranscriptCachesTests: XCTestCase {
    /// Small fixed-seed generator, so a failure replays.
    private struct Generator {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
    }

    private func message(_ id: String, role: String = "assistant", text: String = "Example reply") -> CantripRemoteMessage {
        CantripRemoteMessage(id: id, role: role, text: text, thinking: "", author: nil, activities: [], apps: nil)
    }

    private func homeTranscript() throws -> [CantripRemoteMessage] {
        try JSONDecoder().decode([CantripRemoteMessage].self, from: Data("""
        [{"id":"ask","role":"user","text":"Example request","thinking":"","activities":[]},
         {"id":"reply","role":"assistant","text":"A tab is taking it.","thinking":"","activities":[],
          "delegations":[{"id":"d1","tabID":"t","tabTitle":"Tab one","summary":"First job","status":"running"},
                         {"id":"d2","tabID":"u","tabTitle":"Tab two","summary":"Second job","status":"running"}]},
         {"id":"next","role":"user","text":"Another request","thinking":"","activities":[]},
         {"id":"card","role":"handoff","text":"Working in Tab one","thinking":"","activities":[],
          "handoffResult":{"delegationID":"d1","tabID":"t","tabTitle":"Tab one","summary":"First job",
                           "state":"working","startedAt":1000,"updatedAt":1100}}]
        """.utf8))
    }

    /// What `ChatViewModel.remoteMessage(for:)` did before the index: scan from the end.
    private func scan(_ turnID: UUID, _ transcript: [CantripRemoteMessage], _ messageIDs: [String: UUID],
                      _ reported: Set<String>) -> CantripRemoteMessage? {
        transcript.last { messageIDs[$0.id] == turnID }
            .map { CantripHandoffCards.visible($0, reported: reported) }
    }

    func testIndexAnswersLikeAScanThroughEveryKindOfChange() throws {
        for seed in UInt64(1)...40 {
            var generator = Generator(state: seed)
            let caches = ChatTranscriptCaches()
            var transcript = try homeTranscript()
            var messageIDs: [String: UUID] = [:]
            var reported = CantripHandoffCards.reportedIDs(in: transcript)
            var inputs = 0
            var added = 0
            for message in transcript { messageIDs[message.id] = UUID() }
            let unknown = UUID()

            for step in 0..<60 {
                switch generator.next(9) {
                case 0:
                    // A streamed delta: the text of a message changes and nothing else does.
                    transcript[generator.next(transcript.count)].text += " more"
                case 1:
                    added += 1
                    let id = "added-\(added)"
                    transcript.append(message(id))
                    // Sometimes the row for a new message doesn't exist yet.
                    if generator.next(3) > 0 { messageIDs[id] = UUID(); inputs += 1 }
                case 2:
                    if transcript.count > 2 { transcript.remove(at: generator.next(transcript.count)) }
                case 3:
                    // Two messages with one ID: the later one is the row's message.
                    let copy = transcript[generator.next(transcript.count)]
                    transcript.append(message(copy.id, role: copy.role, text: "Later copy \(step)"))
                case 4:
                    transcript.swapAt(generator.next(transcript.count), generator.next(transcript.count))
                case 5:
                    // A handoff reports back, or its result card leaves the loaded page.
                    reported = generator.next(2) == 0 ? [] : ["d\(1 + generator.next(2))"]
                    inputs += 1
                case 6:
                    // An equal transcript in new storage (a poll that found nothing new).
                    transcript = Array(transcript)
                case 7:
                    // Another tab: every row gets a new ID.
                    messageIDs = [:]
                    for message in transcript { messageIDs[message.id] = UUID() }
                    inputs += 1
                default:
                    break
                }
                for turnID in Array(messageIDs.values) + [unknown] {
                    let indexed = caches.message(for: turnID, in: transcript, messageIDs: messageIDs,
                                                 reported: reported, inputs: inputs)
                    XCTAssertEqual(indexed, scan(turnID, transcript, messageIDs, reported),
                                   "seed \(seed), step \(step)")
                }
            }
        }
    }

    func testIndexIsBuiltOncePerTranscriptAndAgainWhenAnyInputChanges() throws {
        let caches = ChatTranscriptCaches()
        var transcript = try homeTranscript()
        var messageIDs: [String: UUID] = [:]
        for message in transcript { messageIDs[message.id] = UUID() }
        let reply = try XCTUnwrap(messageIDs["reply"])
        func read(reported: Set<String> = ["d1"], inputs: Int = 0) -> CantripRemoteMessage? {
            caches.message(for: reply, in: transcript, messageIDs: messageIDs, reported: reported, inputs: inputs)
        }

        for _ in 0..<50 {
            for turnID in messageIDs.values {
                _ = caches.message(for: turnID, in: transcript, messageIDs: messageIDs, reported: ["d1"], inputs: 0)
            }
        }
        XCTAssertEqual(caches.indexBuilds, 1, "Reading every row fifty times builds the index once")
        XCTAssertEqual(read()?.delegations?.map(\.id), ["d2"], "A reported handoff's first card stays hidden")

        // The live reply's text grows in place, with nothing else to say it changed.
        transcript[1].text += " It is working now."
        XCTAssertEqual(read()?.text, "A tab is taking it. It is working now.")
        XCTAssertEqual(caches.indexBuilds, 2)

        XCTAssertEqual(read(reported: [], inputs: 1)?.delegations?.map(\.id), ["d1", "d2"],
                       "Once the result card is gone, the handoff's first card shows again")
        XCTAssertEqual(caches.indexBuilds, 3)

        transcript.removeAll()
        XCTAssertNil(read(reported: [], inputs: 1), "A cleared transcript has no message for the row")
    }

    func testDerivationsMatchTheDirectCallsAndAreWorkedOutOncePerTranscript() throws {
        let caches = ChatTranscriptCaches()
        var transcript = try JSONDecoder().decode([CantripRemoteMessage].self, from: Data("""
        [{"id":"q","role":"user","text":"Example request","thinking":"","activities":[]},
         {"id":"a","role":"assistant","text":"Looking.","thinking":"","activities":[],
          "thread":{"id":"th","prompt":"Earlier request"},"threadID":"th"},
         {"id":"b","role":"assistant","text":"Done.","thinking":"","activities":[],"threadID":"th"},
         {"id":"ask","role":"handoff","text":"Asked a specialist","thinking":"","activities":[],
          "handoffResult":{"delegationID":"d9","tabID":"t","tabTitle":"Specialist","summary":"Check",
                           "state":"completed","kind":"ask"}}]
        """.utf8))
        func check(_ line: UInt = #line) {
            let derived = caches.derivations(of: transcript)
            let folded = CantripTurnActivityModel.foldConsultations(in: transcript)
            XCTAssertEqual(derived.threadLines, CantripThreadLine.lines(in: transcript), line: line)
            XCTAssertEqual(derived.foldedConsultations.byOwner, folded.byOwner, line: line)
            XCTAssertEqual(derived.foldedConsultations.foldedIDs, folded.foldedIDs, line: line)
            XCTAssertEqual(derived.latestBrowserReplyID,
                           CantripBrowserPreviewLogic.latestBrowserReplyID(in: transcript), line: line)
        }

        for _ in 0..<20 { check() }
        XCTAssertEqual(caches.derivationBuilds, 1)
        XCTAssertEqual(caches.derivations(of: transcript).threadLines, ["a": .start, "b": .end])

        // The thread's last reply leaves it: the line has nowhere to end, so it goes.
        transcript[2].threadID = nil
        check()
        XCTAssertEqual(caches.derivationBuilds, 2)
        XCTAssertTrue(caches.derivations(of: transcript).threadLines.isEmpty)

        transcript.append(message("c"))
        check()
        XCTAssertEqual(caches.derivationBuilds, 3)
    }
}
