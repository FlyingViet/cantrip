import Combine
import XCTest
@testable import Hermes

/// Transcript rows hold the model without observing it and read single values through
/// `CantripPublishedValue`: a row redraws for its own value, not for the model's other changes.
final class CantripPublishedValueTests: XCTestCase {
    private final class Source: ObservableObject {
        @Published var shown = 1
        @Published var other = 0
    }

    func testBoxFollowsItsValueAndIgnoresEverythingElse() {
        let source = Source()
        let box = CantripPublishedValueBox(source.$shown, initial: source.shown)
        var redraws = 0
        let watch = box.objectWillChange.sink { redraws += 1 }
        defer { watch.cancel() }

        source.other = 5
        source.other = 6
        source.shown = 1
        XCTAssertEqual(redraws, 0, "Another property, or the same value again, redraws nothing")
        XCTAssertEqual(box.value, 1)

        source.shown = 2
        XCTAssertEqual(box.value, 2)
        XCTAssertEqual(redraws, 1)
    }

    /// A box made after the value moved starts from the publisher's current value.
    func testBoxStartsFromThePublishersCurrentValue() {
        let source = Source()
        source.shown = 7
        XCTAssertEqual(CantripPublishedValueBox(source.$shown, initial: 1).value, 7)
    }

    /// The count a row shows comes from its builder, so the row needs nothing from the model.
    @MainActor
    func testThreadReplyCountsComeFromTheOpenTabOnly() {
        let remote = CantripRemoteModel(urlSession: URLSession(configuration: .ephemeral))
        XCTAssertTrue(TurnThreadReplies.counts(in: remote).isEmpty)
        let turn = ChatTurn(role: .user, text: "Example prompt")
        XCTAssertNotEqual(TurnView(turn: turn, remote: remote, threadReplyCount: 0),
                          TurnView(turn: turn, remote: remote, threadReplyCount: 2),
                          "A row redraws when its thread gains a reply")
    }
}
