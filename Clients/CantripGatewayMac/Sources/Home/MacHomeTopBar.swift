import AppKit
import Combine
import SwiftUI

/// Where the top bar's title may draw, and how much room its buttons have. A SwiftUI toolbar item
/// always takes its ideal width, and once the toolbar has moved an item into its ">>" overflow
/// menu it stays there until the window is resized, so a long tab title or folder used to replace
/// Background, Inspector, Terminal and More with ">>". The title's item is therefore a narrow
/// anchor that never competes for room; the text draws from it up to the buttons and truncates
/// there (`MacHomeTopBarTitle`). Only the title and the buttons observe this, so resizing the
/// window doesn't redraw Home.
@MainActor
final class MacHomeTopBarMetrics: ObservableObject {
    @Published private(set) var titleMaxWidth: CGFloat = 0
    /// The room for the buttons right of the title's anchor; unlimited until the window is laid out.
    @Published private(set) var buttonsMaxWidth: CGFloat = .infinity

    /// The detail column (chat and Inspector) in window coordinates.
    private var detailFrame: CGRect = .zero
    /// The title anchor's left edge in window coordinates, once the toolbar has placed it.
    private var titleMinX: CGFloat?
    /// The buttons group's left edge in window coordinates, once the toolbar has placed it.
    private var actionsMinX: CGFloat?

    /// The width the toolbar sees for the title, whatever its text. The toolbar centers anything
    /// narrower in a slot this wide, which would move the text to the right.
    static let anchorWidth: CGFloat = 36
    /// Background, Inspector, Terminal and More with the bar's right margin; used until the
    /// group has been placed.
    static let defaultActionsWidth: CGFloat = 308
    /// The anchor's inset in the detail column, until the toolbar has placed it.
    static let defaultLeadingInset: CGFloat = 8
    /// With the sidebar hidden the title starts after the window buttons and the sidebar button.
    static let windowControlsWidth: CGFloat = 132
    /// Kept clear between the end of the text and the buttons.
    static let gap: CGFloat = 14
    /// Around the buttons: the item spacing on both sides of the flexible space and the bar's
    /// right margin.
    static let buttonsMargin: CGFloat = 28

    func setDetailFrame(_ frame: CGRect) {
        guard frame != detailFrame else { return }
        detailFrame = frame
        update()
    }

    func setTitleMinX(_ x: CGFloat) {
        guard titleMinX.map({ abs($0 - x) >= 0.5 }) ?? true else { return }
        titleMinX = x
        update()
    }

    func setActionsMinX(_ x: CGFloat) {
        guard actionsMinX.map({ abs($0 - x) >= 0.5 }) ?? true else { return }
        actionsMinX = x
        update()
    }

    private func update() {
        let width = Self.titleMaxWidth(detailFrame: detailFrame, titleMinX: titleMinX, actionsMinX: actionsMinX)
        if abs(width - titleMaxWidth) >= 0.5 { titleMaxWidth = width }
        let room = Self.buttonsMaxWidth(detailFrame: detailFrame, titleMinX: titleMinX)
        if room != buttonsMaxWidth { buttonsMaxWidth = room }
    }

    /// Where the title's anchor starts: where the toolbar placed it, else the usual place.
    private static func titleStart(detailFrame: CGRect, titleMinX: CGFloat?) -> CGFloat {
        titleMinX.flatMap { $0 >= detailFrame.minX && $0 < detailFrame.maxX ? $0 : nil }
            ?? max(detailFrame.minX + defaultLeadingInset, windowControlsWidth)
    }

    /// The room right of the title's anchor that the buttons may fill before the toolbar would
    /// move them into its overflow menu.
    static func buttonsMaxWidth(detailFrame: CGRect, titleMinX: CGFloat?) -> CGFloat {
        guard detailFrame.width > 0 else { return .infinity }
        let start = titleStart(detailFrame: detailFrame, titleMinX: titleMinX)
        return max(0, (detailFrame.maxX - start - anchorWidth - buttonsMargin).rounded(.down))
    }

    /// The room from the title's left edge to the buttons, less the gap; zero until the window
    /// has been laid out. Positions left over from another layout (a title placed outside the
    /// detail column, buttons left of the title) fall back to the usual ones.
    static func titleMaxWidth(detailFrame: CGRect, titleMinX: CGFloat?, actionsMinX: CGFloat?) -> CGFloat {
        guard detailFrame.width > 0 else { return 0 }
        let start = titleStart(detailFrame: detailFrame, titleMinX: titleMinX)
        let defaultEnd = detailFrame.maxX - defaultActionsWidth
        let end = actionsMinX.flatMap { $0 > start && $0 <= detailFrame.maxX ? $0 : nil } ?? defaultEnd
        return max(0, (end - gap - start).rounded(.down))
    }
}

/// The top bar's single line: the title, its state badge and a quieter detail (a tab's folder, or
/// what the agent is doing), drawn from a narrow anchor in the toolbar up to the buttons. The
/// detail shows only while it has room, and is cut in the middle before the title is cut at all;
/// when even the title doesn't fit, its end is cut.
struct MacHomeTopBarTitle<Badge: View>: View {
    @ObservedObject var metrics: MacHomeTopBarMetrics
    let title: String
    let detail: String
    @ViewBuilder var badge: Badge

    /// The least room worth giving the detail; with less it is left out.
    private static var minimumDetailWidth: CGFloat { 96 }
    /// With less room than this (a very narrow window full of buttons) the title is left out.
    private static var minimumTitleWidth: CGFloat { 48 }

    var body: some View {
        Color.clear
            .frame(width: MacHomeTopBarMetrics.anchorWidth, height: 22)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { metrics.setTitleMinX($0) }
            .overlay(alignment: .leading) {
                if metrics.titleMaxWidth >= Self.minimumTitleWidth {
                    MacHomeTopBarWidthCap(maxWidth: metrics.titleMaxWidth) {
                        ViewThatFits(in: .horizontal) {
                            if !detail.isEmpty {
                                line(showsDetail: true, fixedTitle: true)
                            }
                            line(showsDetail: false, fixedTitle: true)
                            line(showsDetail: false, fixedTitle: false)
                        }
                        .padding(.leading, 4)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("home.header.title")
    }

    private func line(showsDetail: Bool, fixedTitle: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: fixedTitle, vertical: false)
            badge
                .fixedSize()
            if showsDetail {
                Text(detail)
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(idealWidth: Self.minimumDetailWidth, alignment: .leading)
                    .accessibilityIdentifier("home.header.detail")
            }
        }
    }
}

/// The top bar's buttons. When they don't all fit beside the title's anchor (a narrow window and
/// a working tab's Steer, Pause and Stop), the labelled ones show only their icons
/// (`MacHomeTopBarButtonTitle`) instead of the whole group moving into the ">>" overflow menu.
struct MacHomeTopBarButtons<Content: View>: View {
    @ObservedObject var metrics: MacHomeTopBarMetrics
    @ViewBuilder var content: Content

    var body: some View {
        MacHomeTopBarWidthCap(maxWidth: metrics.buttonsMaxWidth) {
            ViewThatFits(in: .horizontal) {
                content.environment(\.macHomeTopBarIconsOnly, false)
                content.environment(\.macHomeTopBarIconsOnly, true)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { metrics.setActionsMinX($0) }
    }
}

/// A top bar button's text beside its icon; left out while the buttons are short of room.
struct MacHomeTopBarButtonTitle: View {
    let title: String
    @Environment(\.macHomeTopBarIconsOnly) private var iconsOnly

    init(_ title: String) { self.title = title }

    var body: some View {
        if !iconsOnly {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
    }
}

private struct MacHomeTopBarIconsOnlyKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var macHomeTopBarIconsOnly: Bool {
        get { self[MacHomeTopBarIconsOnlyKey.self] }
        set { self[MacHomeTopBarIconsOnlyKey.self] = newValue }
    }
}

/// Brings the buttons back out of the toolbar's ">>" overflow menu once they fit again. The
/// toolbar decides what overflows when the window resizes, with the sizes its items have at that
/// moment: a window that jumps narrower is laid out before the buttons have switched to their
/// icons, and nothing looks again when an item gets narrower afterwards (the buttons change, a
/// tab stops working). This asks the toolbar for another layout whenever the bar's room or the
/// tabs change while something is in the overflow menu.
struct MacHomeTopBarOverflowGuard: NSViewRepresentable {
    let metrics: MacHomeTopBarMetrics
    let remote: CantripRemoteModel
    let navigation: MacHomeNavigation

    func makeNSView(context: Context) -> GuardView {
        let view = GuardView()
        view.observe(
            metrics.objectWillChange
                .merge(with: remote.objectWillChange, navigation.objectWillChange)
                .eraseToAnyPublisher()
        )
        return view
    }

    func updateNSView(_ view: GuardView, context: Context) {}

    /// Lays the toolbar out again when one of its items is in the overflow menu.
    @MainActor
    static func restoreOverflowedItems(in window: NSWindow) {
        guard let toolbar = window.toolbar, let visible = toolbar.visibleItems,
              visible.count < toolbar.items.count else { return }
        // Up from an item that is on the bar to the toolbar's own view.
        var view = visible.lazy.compactMap(\.view).first { $0.window != nil }
        while let current = view {
            current.needsLayout = true
            if NSStringFromClass(type(of: current)).contains("ToolbarView") { break }
            view = current.superview
        }
    }

    final class GuardView: NSView {
        private var changes: AnyCancellable?

        func observe(_ publisher: AnyPublisher<Void, Never>) {
            // After the change has reached the views: the items then report their new sizes.
            changes = publisher.receive(on: DispatchQueue.main).sink { [weak self] in
                MainActor.assumeIsolated {
                    guard let window = self?.window else { return }
                    MacHomeTopBarOverflowGuard.restoreOverflowedItems(in: window)
                }
            }
        }
    }
}

/// Lays its content out `maxWidth` wide at most, whatever room it is offered itself (the toolbar
/// offers none, the title's anchor a few points), and takes the size the content then needs.
private struct MacHomeTopBarWidthCap: Layout {
    var maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        return content.sizeThatFits(ProposedViewSize(width: maxWidth, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // The same offer as when it was measured: offered only the width it took, `ViewThatFits`
        // would choose again and drop a detail that is narrower than the room it asks for.
        subviews.first?.place(
            at: bounds.origin, proposal: ProposedViewSize(width: maxWidth, height: bounds.height)
        )
    }
}
