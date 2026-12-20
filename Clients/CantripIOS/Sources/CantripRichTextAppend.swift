import Foundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// A reply that is still arriving grows at its end: the reveal clock shows a longer prefix up to
/// thirty times a second, and a code fence gains lines. The Mac text view used to take each new
/// text whole, so TextKit threw away its layout and built all of it again, and the text was laid
/// out once more from its first line to be measured. Here the part that was added is appended,
/// and only the last paragraph is laid out again.
///
/// The iPhone text view still takes each text whole: appending measured worse there.
///
/// Keep this file identical in Sources/Cantrip (the Mac panel) and Clients/CantripIOS/Sources
/// (iPhone, iPad, Gateway Mac and the Home window), like `CantripRichText.swift`.
extension CantripRichText {
    /// What `next` has after `current`, when `next` is `current` (same characters, same
    /// attributes) with more text after it. Nil for anything else: a first text, a shorter one, a
    /// prefix whose formatting changed, or an end inside a composed character.
    static func appendedTail(from current: NSAttributedString?, to next: NSAttributedString) -> NSAttributedString? {
        guard let current else { return nil }
        let length = current.length
        guard length > 0, next.length > length else { return nil }
        let characters = next.string as NSString
        guard characters.rangeOfComposedCharacterSequence(at: length).location == length,
              next.attributedSubstring(from: NSRange(location: 0, length: length)).isEqual(to: current) else {
            return nil
        }
        return next.attributedSubstring(from: NSRange(location: length, length: next.length - length))
    }

    /// Appends what `next` adds to `storage`, which shows `current`. False when `next` isn't
    /// `current` with more after it: the caller then sets the whole text as before.
    static func appendTail(of next: NSAttributedString, after current: NSAttributedString?,
                           to storage: NSTextStorage?) -> Bool {
        guard let storage, storage.length == current?.length,
              let tail = appendedTail(from: current, to: next) else { return false }
        storage.beginEditing()
        storage.append(tail)
        storage.endEditing()
        return true
    }
}

/// A code fence's attributed text, kept by the view that draws it: a finished fence is built once
/// and the text view sees the same object again, so it has nothing to compare.
final class CantripCodeMemo {
    private var code: String?
    private var style: CantripRichText.Style?
    private var value: NSAttributedString?
    private(set) var builds = 0

    func attributed(_ code: String, style: CantripRichText.Style) -> NSAttributedString {
        if let value, self.style == style, self.code == code { return value }
        let built = CantripRichText.attributedCode(code, style: style)
        builds += 1
        self.code = code
        self.style = style
        value = built
        return built
    }
}

/// Sizes text off screen like `CantripRichText.measure`, with the same private TextKit stack, but
/// keeps a few stacks between calls. A text that is the last one with more after it is appended to
/// its stack, so a reply that is being revealed is not laid out from its first line for every frame.
@MainActor
final class CantripTextMeasurer {
    static let shared = CantripTextMeasurer()
    /// The live text at the width it is drawn at and at its ideal width, with room for a reparse.
    static let keptStacks = 4
    /// Longer texts (UTF-16 units) are measured once and not kept.
    static let keptLength = 65_536

    private final class Stack {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude))
        var text: NSAttributedString?
        var width: CGFloat?
        var used = 0

        init() {
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
        }
    }

    private var stacks: [Stack] = []
    private var clock = 0
    /// How texts reached a stack, for tests: unchanged, appended to, or laid out from the start.
    private(set) var reused = 0
    private(set) var appended = 0
    private(set) var replaced = 0

    func measure(_ text: NSAttributedString, width: CGFloat?) -> CGSize {
        guard text.length <= Self.keptLength else { return CantripRichText.measure(text, width: width) }
        clock += 1
        let stack = stack(for: text, width: width)
        stack.used = clock
        stack.layout.ensureLayout(for: stack.container)
        let used = stack.layout.usedRect(for: stack.container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }

    private func stack(for text: NSAttributedString, width: CGFloat?) -> Stack {
        let sameWidth = stacks.filter { $0.width == width }
        if let stack = sameWidth.first(where: { $0.text === text }) {
            reused += 1
            return stack
        }
        // The longest text this one continues.
        for stack in sameWidth.sorted(by: { ($0.text?.length ?? 0) > ($1.text?.length ?? 0) })
        where CantripRichText.appendTail(of: text, after: stack.text, to: stack.storage) {
            stack.text = text
            appended += 1
            return stack
        }
        let stack: Stack
        if stacks.count < Self.keptStacks {
            stack = Stack()
            stacks.append(stack)
        } else {
            stack = stacks.min { $0.used < $1.used }!
        }
        if stack.width != width {
            stack.container.size = CGSize(width: width ?? 100_000, height: .greatestFiniteMagnitude)
            stack.width = width
        }
        stack.storage.setAttributedString(text)
        stack.text = text
        replaced += 1
        return stack
    }

    func removeAll() {
        stacks.removeAll()
    }
}
