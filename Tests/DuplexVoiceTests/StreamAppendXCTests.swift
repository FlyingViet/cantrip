import AppKit
import XCTest
@testable import Cantrip

/// The Mac panel draws replies with the same `CantripRichText.swift` as the clients. A reply that
/// is being revealed used to replace the text view's whole contents and be laid out from its first
/// line for every frame; these hold the appending path to the result of the old one.
/// (The clients run the same checks, and the real text view's pixels, in CantripStreamAppendTests.)
@MainActor
final class StreamAppendXCTests: XCTestCase {
    private let style = CantripRichText.Style(size: 15, secondary: false)

    private let markdown = """
    # Plan for the garden beds

    The **north bed** gets the tomatoes this year, and the _south bed_ rests. Water twice a week, \
    more in a heat wave: the soil there drains fast and the seedlings wilt by the afternoon. 🌱🍅

    - Turn the compost before the first frost, then cover it.
    - Order seed: `basil`, `chard` and two kinds of bean.
      - The climbing bean needs the tall frame.
    - 土を耕して、苗を植える前に一晩おく。

    1. Measure the beds.
    2. Cut the boards to length and [check the list](https://example.com/list) twice.

    > A wet spring means slugs. Put the copper tape down early.

    Last, clean the tools and hang them where they dry. Café tables go out in May, naïve as that is.
    """

    /// Lengths (UTF-16) a reveal passes through: every few characters, never inside one.
    private func frames(of text: NSAttributedString, step: Int = 9) -> [Int] {
        let string = text.string
        var lengths: [Int] = []
        var count = 0, offset = 0
        for character in string {
            offset += character.utf16.count
            count += 1
            if count % step == 0 { lengths.append(offset) }
        }
        if lengths.last != text.length { lengths.append(text.length) }
        return lengths
    }

    private func prefix(_ text: NSAttributedString, _ length: Int) -> NSAttributedString {
        length == text.length ? text : text.attributedSubstring(from: NSRange(location: 0, length: length))
    }

    private final class Edits: NSObject, NSTextStorageDelegate {
        typealias EditActions = NSTextStorageEditActions
        var ranges: [NSRange] = []
        var deltas: [Int] = []

        func textStorage(_ storage: NSTextStorage, didProcessEditing mask: EditActions,
                         range: NSRange, changeInLength delta: Int) {
            guard mask.contains(.editedCharacters) else { return }
            ranges.append(range)
            deltas.append(delta)
        }
    }

    func testOnlyTheSameTextWithMoreAfterItIsATail() {
        let plain: [NSAttributedString.Key: Any] = [.font: CantripRichText.PlatformFont.systemFont(ofSize: 15)]
        let bold: [NSAttributedString.Key: Any] = [.font: CantripRichText.PlatformFont.boldSystemFont(ofSize: 15)]
        let shown = NSAttributedString(string: "Water the beds", attributes: plain)
        let longer = NSMutableAttributedString(attributedString: shown)
        longer.append(NSAttributedString(string: " twice", attributes: bold))

        let tail = CantripRichText.appendedTail(from: shown, to: longer)
        XCTAssertEqual(tail?.string, " twice")
        XCTAssertTrue(tail?.isEqual(to: NSAttributedString(string: " twice", attributes: bold)) == true)

        XCTAssertNil(CantripRichText.appendedTail(from: nil, to: longer), "a first text")
        XCTAssertNil(CantripRichText.appendedTail(from: NSAttributedString(), to: longer), "after nothing")
        XCTAssertNil(CantripRichText.appendedTail(from: longer, to: longer), "the same text")
        XCTAssertNil(CantripRichText.appendedTail(from: longer, to: shown), "a shorter text")
        XCTAssertNil(CantripRichText.appendedTail(
            from: NSAttributedString(string: "Water the pots", attributes: plain), to: longer
        ), "other characters")
        // The same characters, formatted another way once the reply was parsed again.
        XCTAssertNil(CantripRichText.appendedTail(
            from: NSAttributedString(string: "Water the beds", attributes: bold), to: longer
        ), "a prefix whose formatting changed")
        // Never half of a composed character: the accent belongs to the letter already shown.
        XCTAssertNil(CantripRichText.appendedTail(
            from: NSAttributedString(string: "Cafe", attributes: plain),
            to: NSAttributedString(string: "Cafe\u{301} tables", attributes: plain)
        ), "an end inside a composed character")
    }

    func testARevealEditsOnlyTheEndOfTheStorage() {
        let text = CantripRichText.attributed(markdown, style: style)
        let storage = NSTextStorage()
        let edits = Edits()
        storage.delegate = edits
        var shown: NSAttributedString?
        var wholeTexts = 0
        for length in frames(of: text) {
            let next = prefix(text, length)
            if !CantripRichText.appendTail(of: next, after: shown, to: storage) {
                storage.setAttributedString(next)
                wholeTexts += 1
            }
            shown = next
        }
        XCTAssertEqual(wholeTexts, 1, "only the first frame sets the whole text")
        // A storage substitutes fonts for characters its font lacks (emoji, kana), so it is compared
        // with a storage given the reply whole: the same characters and the same attributes.
        let whole = NSTextStorage()
        whole.setAttributedString(text)
        for each in [storage, whole] { each.ensureAttributesAreFixed(in: NSRange(location: 0, length: each.length)) }
        XCTAssertEqual(storage.string, text.string)
        XCTAssertTrue(NSAttributedString(attributedString: storage).isEqual(to: NSAttributedString(attributedString: whole)),
                      "the appended storage differs from one given the reply whole")
        XCTAssertGreaterThan(edits.ranges.count, 40)
        var length = 0
        for (range, delta) in zip(edits.ranges, edits.deltas) {
            XCTAssertEqual(range.location, length, "an edit reached back into text already shown")
            XCTAssertEqual(range.length, delta)
            length += delta
        }
        XCTAssertEqual(length, text.length)

        // A storage that doesn't hold what the caller thinks it shows is never appended to.
        storage.setAttributedString(NSAttributedString(string: "something else"))
        XCTAssertFalse(CantripRichText.appendTail(of: text, after: prefix(text, 40), to: storage))
    }

    /// The kept measuring stacks give the sizes a fresh layout gives, for every frame of a reveal
    /// at the drawn width and the ideal one, and lay the text out from its start only once each.
    func testKeptMeasuringGivesTheSizesOfAFreshLayout() {
        let fence = (0..<400).map { "    let row\($0) = table.rows[\($0)].map { $0.trimmed } // 行 \($0)" }.joined(separator: "\n")
        for (name, text) in [
            ("prose", CantripRichText.attributed(markdown, style: style)),
            ("code", CantripRichText.attributedCode(fence, style: style)),
        ] {
            let measurer = CantripTextMeasurer()
            let lengths = frames(of: text, step: name == "code" ? 173 : 9)
            for length in lengths {
                let next = prefix(text, length)
                for width in [CGFloat?.none, 320, 201.5] {
                    XCTAssertEqual(measurer.measure(next, width: width), CantripRichText.measure(next, width: width),
                                   "\(name) at \(length) of \(text.length), width \(String(describing: width))")
                }
            }
            XCTAssertEqual(measurer.replaced, 3, "\(name): each width lays the text out from its start once")
            XCTAssertEqual(measurer.appended, (lengths.count - 1) * 3, "\(name)")

            // The same text again costs nothing, and a text that isn't a continuation starts over.
            let last = prefix(text, text.length)
            _ = measurer.measure(last, width: 320)
            XCTAssertEqual(measurer.reused, 1)
            let other = CantripRichText.attributed("Another reply altogether.", style: style)
            XCTAssertEqual(measurer.measure(other, width: 320), CantripRichText.measure(other, width: 320))
            XCTAssertEqual(measurer.replaced, 4)
        }

        // A very long text is measured as before and not kept.
        let long = CantripRichText.attributedCode(String(repeating: "0123456789abcdef\n", count: 5_000), style: style)
        let measurer = CantripTextMeasurer()
        XCTAssertEqual(measurer.measure(long, width: 320), CantripRichText.measure(long, width: 320))
        XCTAssertEqual([measurer.replaced, measurer.appended, measurer.reused], [0, 0, 0])
    }

    func testAFinishedFenceIsBuiltOnce() {
        let memo = CantripCodeMemo()
        let first = memo.attributed("let a = 1\nlet b = 2", style: style)
        XCTAssertTrue(first.isEqual(to: CantripRichText.attributedCode("let a = 1\nlet b = 2", style: style)))
        XCTAssertTrue(memo.attributed("let a = 1\n" + "let b = 2", style: style) === first)
        XCTAssertEqual(memo.builds, 1)

        let grown = memo.attributed("let a = 1\nlet b = 2\nlet c = 3", style: style)
        XCTAssertEqual(grown.string, "let a = 1\nlet b = 2\nlet c = 3")
        let small = CantripRichText.Style(size: 13, secondary: true)
        XCTAssertTrue(memo.attributed("let a = 1\nlet b = 2\nlet c = 3", style: small)
            .isEqual(to: CantripRichText.attributedCode("let a = 1\nlet b = 2\nlet c = 3", style: small)))
        XCTAssertEqual(memo.builds, 3)
    }
}
