import SwiftUI
import XCTest
@testable import Hermes
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A reply that is being revealed used to replace the text view's whole contents for every frame.
/// These tests hold the new path to the old result: only the end of the text storage is edited,
/// and the text measures and draws exactly as a text view given the same text whole.
@MainActor
final class CantripStreamAppendTests: XCTestCase {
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
        #if canImport(UIKit)
        typealias EditActions = NSTextStorage.EditActions
        #else
        typealias EditActions = NSTextStorageEditActions
        #endif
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

    // MARK: The real text view

    /// `CantripSelectableText` in a hosting view of a fixed width, as a transcript row holds it.
    private final class Hosted {
        static let width: CGFloat = 320
        #if canImport(UIKit)
        let controller: UIHostingController<CantripSelectableText>
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: Hosted.width, height: 2_000))

        init(_ text: NSAttributedString) {
            controller = UIHostingController(rootView: CantripSelectableText(text: text))
            controller.safeAreaRegions = []
            window.rootViewController = controller
            window.isHidden = false
            settle()
        }

        func show(_ text: NSAttributedString) {
            controller.rootView = CantripSelectableText(text: text)
            settle()
        }

        private func settle() {
            let height = ceil(controller.sizeThatFits(in: CGSize(width: Hosted.width, height: 100_000)).height)
            controller.view.frame = CGRect(x: 0, y: 0, width: Hosted.width, height: max(height, 1))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
        }

        var textView: UITextView? { Hosted.find(controller.view) }
        var storage: NSTextStorage? { textView?.textStorage }
        var height: CGFloat { controller.view.frame.height }

        private static func find(_ view: UIView) -> UITextView? {
            if let found = view as? UITextView { return found }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }

        var pixels: Data {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            let image = UIGraphicsImageRenderer(bounds: controller.view.bounds, format: format).image { context in
                controller.view.layer.render(in: context.cgContext)
            }
            return image.pngData() ?? Data()
        }
        #else
        let host: NSHostingView<CantripSelectableText>
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Hosted.width, height: 2_000),
                              styleMask: [.borderless], backing: .buffered, defer: false)

        init(_ text: NSAttributedString) {
            host = NSHostingView(rootView: CantripSelectableText(text: text))
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView?.addSubview(host)
            settle()
        }

        func show(_ text: NSAttributedString) {
            host.rootView = CantripSelectableText(text: text)
            settle()
        }

        private func settle() {
            host.frame = NSRect(x: 0, y: 0, width: Hosted.width, height: 100_000)
            host.layoutSubtreeIfNeeded()
            let height = ceil(host.fittingSize.height)
            host.frame = NSRect(x: 0, y: 0, width: Hosted.width, height: max(height, 1))
            host.layoutSubtreeIfNeeded()
        }

        var textView: NSTextView? { Hosted.find(host) }
        var storage: NSTextStorage? { textView?.textStorage }
        var height: CGFloat { host.frame.height }

        private static func find(_ view: NSView) -> NSTextView? {
            if let found = view as? NSTextView { return found }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }

        var pixels: Data {
            host.displayIfNeeded()
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return Data() }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            return bitmap.representation(using: .png, properties: [:]) ?? Data()
        }
        #endif
    }

    /// The view itself, frame by frame against a view given each text whole: height and pixels are
    /// the same at every frame compared. On the Mac the storage is only edited at its end; on
    /// iPhone the view takes each text whole, as it always did (appending measured worse there).
    func testTheTextViewAppendsAndDrawsLikeAFreshOne() throws {
        let text = CantripRichText.attributed(markdown, style: style)
        let lengths = frames(of: text, step: 23)
        let streamed = Hosted(prefix(text, lengths[0]))
        let storage = try XCTUnwrap(streamed.storage, "no text view in the hosted row")
        let edits = Edits()
        storage.delegate = edits

        var compared = 0
        var drawn: Set<Data> = []
        for (index, length) in lengths.enumerated().dropFirst() {
            let next = prefix(text, length)
            streamed.show(next)
            XCTAssertTrue(storage.isEqual(to: next) || storage.string == next.string, "frame \(index)")
            guard index % 6 == 0 || length == text.length else { continue }
            let fresh = Hosted(next)
            XCTAssertEqual(streamed.height, fresh.height, "height at \(length) of \(text.length)")
            let ours = streamed.pixels, theirs = fresh.pixels
            XCTAssertFalse(ours.isEmpty)
            XCTAssertEqual(ours, theirs, "the appended text draws differently at \(length) of \(text.length)")
            drawn.insert(ours)
            compared += 1
        }
        XCTAssertGreaterThan(compared, 4)
        XCTAssertEqual(drawn.count, compared, "the pictures compared don't show the text: two frames drew the same")
        XCTAssertGreaterThan(streamed.height, 200, "the reply never drew")

        #if canImport(UIKit)
        XCTAssertTrue(edits.ranges.allSatisfy { $0.location == 0 }, "the iPhone view takes each text whole")
        #else
        XCTAssertEqual(edits.ranges.count, lengths.count - 1, "a frame didn't reach the text view")
        var length = lengths[0]
        for (range, delta) in zip(edits.ranges, edits.deltas) {
            XCTAssertEqual(range.location, length, "the text view's whole contents were replaced")
            length += delta
        }
        XCTAssertEqual(length, text.length)
        #endif

        // A reply parsed again (its formatting changed) still replaces the text, as before.
        let reparsed = CantripRichText.attributed(markdown.replacingOccurrences(of: "**north bed**", with: "north bed"), style: style)
        streamed.show(reparsed)
        XCTAssertEqual(edits.ranges.last?.location, 0)
        XCTAssertFalse(edits.ranges.isEmpty)
        XCTAssertEqual(streamed.pixels, Hosted(reparsed).pixels)
    }

    /// For the record: what a frame of a reveal costs to measure with a fresh layout and with the
    /// kept one. Nothing is asserted about the times.
    func testWhatMeasuringARevealCosts() {
        let long = (0..<12).map { _ in markdown }.joined(separator: "\n\n")
        let text = CantripRichText.attributed(long, style: style)
        let lengths = frames(of: text, step: 12).suffix(200)
        let clock = ContinuousClock()
        let fresh = clock.measure {
            for length in lengths { _ = CantripRichText.measure(prefix(text, length), width: 320) }
        }
        let measurer = CantripTextMeasurer()
        _ = measurer.measure(prefix(text, lengths.first ?? 0), width: 320)
        let kept = clock.measure {
            for length in lengths { _ = measurer.measure(prefix(text, length), width: 320) }
        }
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        print(String(
            format: "stream-append: %d UTF-16 units, %d frames, fresh layout %.2f ms a frame, kept layout %.2f ms a frame",
            text.length, lengths.count, ms(fresh) / Double(lengths.count), ms(kept) / Double(lengths.count)
        ))
        XCTAssertEqual(measurer.appended, lengths.count - 1)
    }

    /// For the record: what a frame of a reveal costs in the text view itself, replacing its whole
    /// contents and appending. Nothing is asserted about the times. The Mac view appends; the
    /// iPhone view doesn't, and its numbers here are why (with the smoothness probe).
    func testWhatARevealFrameCostsInTheTextView() {
        let long = (0..<12).map { _ in markdown }.joined(separator: "\n\n")
        let text = CantripRichText.attributed(long, style: style)
        let lengths = Array(frames(of: text, step: 12).suffix(200))
        let clock = ContinuousClock()
        #if canImport(UIKit)
        func makeView() -> UITextView {
            // At the width it is measured at, as in a transcript row.
            let view = CantripTextView(frame: CGRect(x: 0, y: 0, width: 320, height: 100), textContainer: nil)
            view.isEditable = false
            view.isScrollEnabled = false
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            return view
        }
        func lay(_ view: UITextView) { _ = view.sizeThatFits(CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)) }
        let whole = makeView()
        let replaced = clock.measure {
            for length in lengths {
                whole.attributedText = prefix(text, length)
                lay(whole)
            }
        }
        let grown = makeView()
        var shown = prefix(text, lengths[0])
        grown.attributedText = shown
        lay(grown)
        let appended = clock.measure {
            for length in lengths.dropFirst() {
                let next = prefix(text, length)
                XCTAssertTrue(CantripRichText.appendTail(of: next, after: shown, to: grown.textStorage))
                shown = next
                lay(grown)
            }
        }
        XCTAssertEqual(grown.sizeThatFits(CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)),
                       whole.sizeThatFits(CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)))
        #else
        func makeView() -> NSTextView {
            let view = CantripTextView(usingTextLayoutManager: false)
            view.frame = NSRect(x: 0, y: 0, width: 320, height: 100)
            view.textContainerInset = .zero
            view.textContainer?.lineFragmentPadding = 0
            view.textContainer?.widthTracksTextView = true
            return view
        }
        func lay(_ view: NSTextView) {
            guard let container = view.textContainer else { return }
            view.layoutManager?.ensureLayout(for: container)
        }
        let whole = makeView()
        let replaced = clock.measure {
            for length in lengths {
                whole.textStorage?.setAttributedString(prefix(text, length))
                lay(whole)
            }
        }
        let grown = makeView()
        var shown = prefix(text, lengths[0])
        grown.textStorage?.setAttributedString(shown)
        lay(grown)
        let appended = clock.measure {
            for length in lengths.dropFirst() {
                let next = prefix(text, length)
                XCTAssertTrue(CantripRichText.appendTail(of: next, after: shown, to: grown.textStorage))
                shown = next
                lay(grown)
            }
        }
        XCTAssertEqual(grown.layoutManager?.usedRect(for: grown.textContainer!), whole.layoutManager?.usedRect(for: whole.textContainer!))
        #endif
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        print(String(
            format: "stream-append-view: %d UTF-16 units, whole text %.2f ms a frame, appended %.2f ms a frame",
            text.length, ms(replaced) / Double(lengths.count), ms(appended) / Double(lengths.count - 1)
        ))
    }
}
