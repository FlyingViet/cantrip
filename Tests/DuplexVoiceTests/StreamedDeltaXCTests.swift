import Foundation
import XCTest
@testable import Cantrip

/// A streamed delta must cost the same at the end of a long reply as at its start: no recount of
/// the reply, no rebuild of the tab's snapshot per delta, no log line per delta. What paired
/// clients read must stay exactly what it was.
final class StreamedDeltaXCTests: XCTestCase {
    /// xorshift64*: the same sequence for the same seed on every machine.
    private struct Seeded {
        var state: UInt64
        mutating func next() -> UInt64 {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            return state &* 2_685_821_657_736_338_717
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    /// Text whose Characters span several scalars, so a delta can end inside one.
    private static let pieces: [String] = [
        "plain words ", "e\u{301}", "\r\n", "\r", "\n", "🇺🇸", "🇯🇵🇫🇷", "👨‍👩‍👧‍👦", "👍🏽", "❤️", "क्‍ष", "한", "\u{1100}\u{1161}",
        "a\u{308}\u{323}", "🏳️‍🌈", "‼️", "1️⃣", " ", "```swift\nlet x = 1\n```", "ö", "\u{200D}", "\u{FE0F}", "🇩",
    ]

    /// DIFFERENTIAL: the kept count against `String.count`, for replies cut into deltas at every
    /// kind of scalar boundary (inside flags, ZWJ sequences, CRLF and combining marks).
    func testKeptOffsetMatchesAFullCountAtEveryDelta() {
        for seed in 1...300 {
            var random = Seeded(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15)
            let whole = (0..<(4 + random.below(40))).map { _ in Self.pieces[random.below(Self.pieces.count)] }.joined()
            let scalars = Array(whole.unicodeScalars)
            var deltas: [String] = []
            var start = 0
            while start < scalars.count {
                let length = 1 + random.below(6)
                let end = min(scalars.count, start + length)
                var view = String.UnicodeScalarView()
                view.append(contentsOf: scalars[start..<end])
                deltas.append(String(view))
                start = end
            }

            var kept = StreamedTextOffset()
            let message = UUID()
            var revision = UUID()
            var text = ""
            for (index, delta) in deltas.enumerated() {
                // Now and then something else changes the transcript between two deltas.
                if random.below(11) == 0 { revision = UUID() }
                let offset = kept.offset(of: text, messageID: message, revision: revision)
                XCTAssertEqual(offset, text.count, "seed \(seed), delta \(index)")
                let last = text.last
                text += delta
                revision = UUID()
                kept.appended(delta, after: last, revision: revision)
            }
            XCTAssertEqual(kept.offset(of: text, messageID: message, revision: revision), text.count, "seed \(seed), end")
            XCTAssertEqual(text, whole, "seed \(seed)")
        }
    }

    func testKeptOffsetCountsTheReplyOnceWhileOnlyDeltasChangeIt() {
        var kept = StreamedTextOffset()
        let message = UUID()
        var revision = UUID()
        var text = String(repeating: "A long reply already on screen. ", count: 200)
        for _ in 0..<500 {
            XCTAssertEqual(kept.offset(of: text, messageID: message, revision: revision), text.count)
            let last = text.last
            text += "more "
            revision = UUID()
            kept.appended("more ", after: last, revision: revision)
        }
        XCTAssertEqual(kept.recounts, 1, "500 deltas must not recount the reply")

        // Another reply, or a change the deltas didn't make, is counted afresh.
        XCTAssertEqual(kept.offset(of: "next", messageID: UUID(), revision: revision), 4)
        XCTAssertEqual(kept.recounts, 2)
    }

    func testDeltaLogWritesTheFirstDeltaThenOneLineASecond() {
        var log = StreamedDeltaLog()
        XCTAssertEqual(log.line(for: "Hello", now: 100), "ui: textDelta(5 chars)", "the first delta is logged as before")
        XCTAssertNil(log.line(for: " there", now: 100.2))
        XCTAssertNil(log.line(for: ",", now: 100.9))
        XCTAssertEqual(log.line(for: " world", now: 101.0), "ui: textDelta ×3 (13 chars)")
        XCTAssertNil(log.line(for: "!", now: 101.5))
        XCTAssertEqual(log.flush(), "ui: textDelta(1 chars)", "what is left is written before the next event's line")
        XCTAssertNil(log.flush())
        XCTAssertEqual(log.line(for: "Again", now: 101.6), "ui: textDelta(5 chars)", "after a flush the next delta is logged at once")

        // Nothing is lost: the lines account for every delta and character.
        var counted = StreamedDeltaLog()
        var deltas = 0
        var characters = 0
        func add(_ line: String?) {
            guard let line else { return }
            let numbers = line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            deltas += numbers.count == 2 ? numbers[0] : 1
            characters += numbers.last ?? 0
        }
        for step in 0..<1_000 { add(counted.line(for: "word ", now: 200 + Double(step) * 0.013)) }
        add(counted.flush())
        XCTAssertEqual(deltas, 1_000)
        XCTAssertEqual(characters, 5_000)
    }

    /// The real handler against a running server: deltas build no one-tab state, one publish ends
    /// the turn with the reply and its sequence number together, and a change that isn't a delta
    /// still shows at once.
    @MainActor
    func testDeltasThroughTheHandlerPublishOncePerTurnAndOtherChangesAtOnce() async throws {
        let manager = SessionManager()
        let chat = ChatSession()
        let reply = ChatMessage(role: .assistant, text: "")
        chat.messages = [ChatMessage(role: .user, text: "Write a long answer"), reply]
        manager.sessions.append(chat)
        let server = RemoteControlServer(manager: manager, sseBroker: RemoteSSEBroker())
        server.advertisesLANService = false
        server.start(port: Int.random(in: 22_000...44_000), token: UUID().uuidString, servesLAN: false)
        defer {
            chat.watchdog?.invalidate()
            server.stop()
        }
        func turn() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        }
        func published() -> RemoteMVCCSessionState? { server.mvccHub.currentSnapshot()?.sessionsByID[chat.id] }
        await turn()
        server.publishMVCCSnapshot()
        await turn()
        XCTAssertEqual(published()?.messages.last?.text, "")

        let deltas = ["Here", " is", " a flag: ", "\u{1F1FA}", "\u{1F1F8}", " and a family: 👨", "\u{200D}👩", "\u{200D}👧", ".\r", "\nDone e", "\u{301}."]
            + (0..<200).map { "word\($0) " }
        let builds = server.mvccSessionStateBuilds
        let publishes = server.mvccFullPublishes
        var expected = ""
        for delta in deltas {
            chat.handle(.textDelta(delta))
            expected += delta
        }
        XCTAssertEqual(chat.messages.last?.text, expected)
        XCTAssertEqual(server.mvccSessionStateBuilds, builds, "\(deltas.count) deltas must not each rebuild the tab's state")
        XCTAssertEqual(server.mvccFullPublishes, publishes, "the publish waits for the turn to end")
        XCTAssertEqual(chat.deltaStream.offset.recounts, 1, "the reply is counted once, not per delta")
        XCTAssertEqual(chat.deltaStream.offset.offset(of: expected, messageID: reply.id, revision: chat.remoteMessageRevision),
                       expected.count, "the kept offset is the reply's Character count")

        await turn()
        XCTAssertEqual(server.mvccFullPublishes, publishes + 1, "one publish for the whole turn")
        XCTAssertEqual(published()?.messages.last?.text, expected, "clients read the whole reply after the turn")
        XCTAssertEqual(published()?.latestSeq, chat.latestSeq, "with the sequence number of its last delta")

        // Thinking deltas take the same path.
        let thinkingBuilds = server.mvccSessionStateBuilds
        for step in 0..<50 { chat.handle(.thinkingDelta("thought \(step) ")) }
        XCTAssertEqual(server.mvccSessionStateBuilds, thinkingBuilds)
        await turn()
        XCTAssertEqual(published()?.messages.last?.thinking, chat.messages.last?.thinking)

        // Any other change is in the snapshot before the statement after it runs.
        let direct = server.mvccSessionStateBuilds
        chat.messages[1].text += " Edited."
        XCTAssertEqual(published()?.messages.last?.text, expected + " Edited.")
        chat.statusText = "Running tests"
        XCTAssertEqual(published()?.statusText, "Running tests")
        XCTAssertEqual(server.mvccSessionStateBuilds, direct + 2)
        chat.statusText = "Running tests"
        XCTAssertEqual(server.mvccSessionStateBuilds, direct + 2, "a status set to what it already is changes nothing")

        // A tab turned private leaves the hub at once, even from inside a delta.
        chat.isPrivate = true
        chat.handle(.textDelta("secret"))
        XCTAssertNil(published(), "a private tab's text must never wait in the hub")
    }
}
