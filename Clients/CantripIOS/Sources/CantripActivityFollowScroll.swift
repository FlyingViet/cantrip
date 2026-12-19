import SwiftUI

// MARK: - Step details policy (Reasoning & Steps / Inspector → Activity)

/// What a step row shows before the user opens it. Tool steps (`step`, `build`) keep their raw
/// INPUT / OUTPUT / LOG blocks behind a per-step "Details" disclosure; the title, kind chip, time,
/// duration, reasoning narrative and progress notes always show. Mirrored by the Mac panel
/// (`LauncherStepDetailPolicy`), the web app (`stepIOCollapses`) and Windows Gateway (`scrollFollow.ts`).
enum CantripStepDetailPolicy {
    /// Kinds whose raw input/output stays collapsed until the user opens that step.
    static func collapsesByDefault(kind: String) -> Bool {
        kind == "step" || kind == "build"
    }

    /// One-line summary of a failed step's error, shown without expanding.
    static func errorSummary(_ texts: String?..., maxLength: Int = 160) -> String? {
        for text in texts {
            guard let text else { continue }
            // Prefer the last line that reads like an error; else the last non-empty line (where tools print the failure).
            let lines = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "{" && $0 != "}" }
            guard !lines.isEmpty else { continue }
            let errorLine = lines.last { line in
                let lower = line.lowercased()
                return lower.contains("error") || lower.contains("fail") || lower.contains("fatal") || lower.contains("exception")
            }
            let line = errorLine ?? lines.last!
            return line.count > maxLength ? String(line.prefix(maxLength - 1)) + "…" : line
        }
        return nil
    }
}

// MARK: - Follow-the-newest-step scroll state

/// Decides when a Reasoning & Steps / Activity scroll view sticks to its newest step.
///
/// - Opens at the bottom (the newest step).
/// - While content grows (streaming steps, live text) it stays pinned to the bottom.
/// - When the user scrolls more than `threshold` away from the bottom it stops following and
///   `showsJumpToLatest` turns on; scrolling back near the bottom, or `jumpToLatest()`, re-pins.
/// - Opening or closing a step's details is the user's own layout change: it never yanks the view
///   to the bottom.
struct CantripScrollFollowState: Equatable {
    static let threshold: CGFloat = 48
    /// A pinned view this close to the bottom is left alone: correcting a sub-point gap with a
    /// scroll command re-triggers lazy height estimation and can loop forever.
    static let followSlack: CGFloat = 2

    private(set) var isFollowing = true
    private(set) var lastContentHeight: CGFloat? = nil
    private(set) var lastOffsetY: CGFloat? = nil
    private(set) var userIsScrolling = false
    private var userLayoutChangePending = false

    var showsJumpToLatest: Bool { !isFollowing }

    /// Feed every scroll-geometry change. Returns `true` when the caller should scroll to the bottom.
    mutating func geometryChanged(contentHeight: CGFloat, distanceFromBottom: CGFloat, offsetY: CGFloat? = nil) -> Bool {
        let prevOffsetY = lastOffsetY
        let contentChanged = lastContentHeight.map { abs($0 - contentHeight) > 0.5 } ?? true
        lastContentHeight = contentHeight
        if let offsetY { lastOffsetY = offsetY }
        if userIsScrolling {
            isFollowing = distanceFromBottom <= Self.threshold
            return false
        }
        if !contentChanged {
            if distanceFromBottom <= Self.threshold {
                isFollowing = true
                return false
            }
            // When `offsetY` is known, ignore pure viewport-height changes (e.g. initial mount
            // settling before `.bottom` lands); only unfollow when `offsetY` actually moved up.
            let movedUp = (offsetY != nil && prevOffsetY != nil) ? (offsetY! < prevOffsetY! - 0.5) : (offsetY == nil)
            if movedUp {
                isFollowing = false
                return false
            }
            return isFollowing && distanceFromBottom > Self.followSlack
        }
        if userLayoutChangePending {
            userLayoutChangePending = false
            isFollowing = distanceFromBottom <= Self.threshold
            return false
        }
        return isFollowing && distanceFromBottom > Self.followSlack
    }

    /// The scroll view's phase: a finger, trackpad or wheel is moving it (or it's coasting after one).
    mutating func setUserScrolling(_ scrolling: Bool) {
        userIsScrolling = scrolling
    }

    /// The user opened or closed a step's details; the next size change is theirs, not new content.
    mutating func noteUserLayoutChange() {
        userLayoutChangePending = true
    }

    /// "Jump to latest": re-pin and scroll to the bottom. Always returns `true`.
    @discardableResult
    mutating func jumpToLatest() -> Bool {
        isFollowing = true
        userLayoutChangePending = false
        return true
    }

    /// A different turn or tab is shown: start over at its newest step.
    mutating func reset() {
        self = CantripScrollFollowState()
    }
}

/// Lets a step row inside `CantripFollowingScrollView` say "I'm opening my details" so the view
/// doesn't jump to the bottom for that size change.
struct CantripFollowScrollLayoutAction {
    fileprivate var handler: () -> Void = {}
    func callAsFunction() { handler() }
}

private struct CantripFollowScrollLayoutActionKey: EnvironmentKey {
    static let defaultValue = CantripFollowScrollLayoutAction()
}

extension EnvironmentValues {
    var cantripFollowScrollUserLayoutChange: CantripFollowScrollLayoutAction {
        get { self[CantripFollowScrollLayoutActionKey.self] }
        set { self[CantripFollowScrollLayoutActionKey.self] = newValue }
    }
}

/// A plain button that tells an enclosing `CantripFollowingScrollView` its tap changes the layout
/// (opening/closing details), so the view keeps the user's place instead of following.
struct CantripFollowLayoutButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: () -> Label

    @Environment(\.cantripFollowScrollUserLayoutChange) private var noteUserLayoutChange

    var body: some View {
        Button {
            noteUserLayoutChange()
            action()
        } label: {
            label()
        }
        .buttonStyle(.plain)
    }
}

/// The tappable header of a collapsible step: tapping it (or its "Details" chevron) shows or hides
/// the step's raw input/output. A View of its own so it reads the follow-scroll environment where
/// it sits (inside the scroll view), not where the parent row builder was declared.
struct CantripStepDetailsToggle<Header: View>: View {
    let isOpen: Bool
    var closedLabel: String = "Details"
    var accessibilityID: String = ""
    let action: () -> Void
    @ViewBuilder var header: () -> Header

    @Environment(\.cantripFollowScrollUserLayoutChange) private var noteUserLayoutChange

    var body: some View {
        Button {
            noteUserLayoutChange()
            action()
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                header()
                HStack(spacing: 3) {
                    Text(isOpen ? "Hide" : closedLabel)
                        .font(.caption2.weight(.semibold))
                        .fixedSize()
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(.secondary)
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(isOpen ? "Hides this step's input and output" : "Shows this step's input and output")
        .accessibilityAddTraits(isOpen ? [.isSelected] : [])
        .accessibilityIdentifier(accessibilityID)
    }
}

private struct CantripFollowReading: Equatable {
    var contentHeight: CGFloat
    var distanceFromBottom: CGFloat
    var offsetY: CGFloat

    /// The content offset that shows the bottom edge right now.
    var bottomOffsetY: CGFloat { offsetY + distanceFromBottom }
}

/// Mutable scroll offsets held by reference so recording them on every scroll doesn't re-render.
private final class CantripFollowScrollOffsets {
    var bottomY: CGFloat?
    var programmaticY: CGFloat?
}

/// Vertical scroll view that opens on its newest (bottom) content, follows new steps while
/// streaming, stops following when the user scrolls up, and offers "Jump to latest".
/// Kept as its own struct (not a modifier chain on the caller) for the SwiftUI stack-safety guard.
struct CantripFollowingScrollView<Content: View>: View {
    var maxHeight: CGFloat? = nil
    /// Changing this (another turn, another tab) starts over at the bottom.
    var resetKey: String = ""
    var accessibilityPrefix: String = "activity.follow"
    @ViewBuilder var content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    @State private var follow = CantripScrollFollowState()
    // Never a standing `edge: .bottom` target: with a LazyVStack whose estimated height keeps
    // changing, SwiftUI re-resolves that edge on every layout pass and can spin the main thread
    // forever. Following scrolls to a concrete offset (the current bottom) instead.
    @State private var position = ScrollPosition()
    @State private var offsets = CantripFollowScrollOffsets()

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            content()
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        // While following, SwiftUI itself keeps the bottom in place as content grows. Issuing a
        // scroll command per streamed step instead makes a LazyVStack throw away its measured
        // heights and re-estimate them (4,800 pt -> 130,000 pt -> back), which stalls the main thread.
        .defaultScrollAnchor(follow.isFollowing ? .bottom : nil, for: .sizeChanges)
        .onScrollPhaseChange { _, phase in
            follow.setUserScrolling(phase == .interacting || phase == .tracking || phase == .decelerating)
        }
        .onScrollGeometryChange(for: CantripFollowReading.self) { geometry in
            CantripFollowReading(
                contentHeight: geometry.contentSize.height,
                distanceFromBottom: max(0, geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY),
                offsetY: geometry.contentOffset.y
            )
        } action: { _, reading in
            offsets.bottomY = reading.bottomOffsetY
            if position.isPositionedByUser {
                offsets.programmaticY = nil
            }
            let wasFollowing = follow.isFollowing
            if follow.geometryChanged(contentHeight: reading.contentHeight, distanceFromBottom: reading.distanceFromBottom, offsetY: reading.offsetY) {
                scrollToBottom()
            } else if (!follow.isFollowing || !wasFollowing), !follow.userIsScrolling, !position.isPositionedByUser,
                      offsets.programmaticY.map({ abs($0 - reading.offsetY) > 0.5 }) ?? true {
                // Moved without a drag (VoiceOver, keyboard, programmatic scroll): sync `position`
                // while unpinned (and on re-pin) so `.initialOffset` or a prior offset doesn't snap back.
                scrollToOffset(reading.offsetY)
            }
        }
        .onChange(of: resetKey) { _, _ in
            follow.reset()
            scrollToBottom()
        }
        .environment(\.cantripFollowScrollUserLayoutChange, CantripFollowScrollLayoutAction { follow.noteUserLayoutChange() })
        .overlay(alignment: .bottom) { jumpButton }
        .frame(maxHeight: maxHeight)
        .accessibilityIdentifier("\(accessibilityPrefix).scroll")
    }

    private func scrollToBottom() {
        // No geometry yet: the initial-offset anchor already opens at the bottom.
        guard let y = offsets.bottomY else { return }
        scrollToOffset(y)
    }

    private func scrollToOffset(_ y: CGFloat) {
        offsets.programmaticY = y
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            position.scrollTo(y: y)
        }
    }

    @ViewBuilder
    private var jumpButton: some View {
        if follow.showsJumpToLatest {
            Button {
                follow.jumpToLatest()
                scrollToBottom()
            } label: {
                Label("Jump to latest", systemImage: "arrow.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(CantripHomeTheme.accentSky, in: Capsule())
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
            .accessibilityIdentifier("\(accessibilityPrefix).jumpToLatest")
            .transition(.opacity)
        }
    }
}
