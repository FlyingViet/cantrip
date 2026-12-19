import SwiftUI

// Mac panel copy of the Reasoning & Steps rules in Clients/CantripIOS/Sources/CantripActivityFollowScroll.swift
// (the host doesn't compile the client sources). Keep the two in step; web and Windows Gateway mirror them too.

/// Tool steps keep their raw input/output/log behind a per-step "Details" disclosure.
enum LauncherStepDetailPolicy {
    static func collapsesByDefault(_ kind: TurnActivityEvent.Kind) -> Bool {
        kind == .step || kind == .build
    }

    /// One-line summary of a failed step's error, shown without expanding.
    static func errorSummary(_ texts: String?..., maxLength: Int = 160) -> String? {
        for text in texts {
            guard let text else { continue }
            let lines = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != "{" && $0 != "}" }
            guard let fallback = lines.last else { continue }
            let line = lines.last { line in
                let lower = line.lowercased()
                return lower.contains("error") || lower.contains("fail") || lower.contains("fatal") || lower.contains("exception")
            } ?? fallback
            return line.count > maxLength ? String(line.prefix(maxLength - 1)) + "…" : line
        }
        return nil
    }
}

/// Opens on the newest step, follows new content unless the user scrolled more than `threshold`
/// away from the bottom, and re-pins on "Jump to latest" or when scrolled back down.
struct LauncherScrollFollowState: Equatable {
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

    /// Returns `true` when the caller should scroll to the bottom.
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

    mutating func setUserScrolling(_ scrolling: Bool) { userIsScrolling = scrolling }
    mutating func noteUserLayoutChange() { userLayoutChangePending = true }

    @discardableResult
    mutating func jumpToLatest() -> Bool {
        isFollowing = true
        userLayoutChangePending = false
        return true
    }

    mutating func reset() { self = LauncherScrollFollowState() }
}

struct LauncherFollowLayoutAction {
    fileprivate var handler: () -> Void = {}
    func callAsFunction() { handler() }
}

private struct LauncherFollowLayoutActionKey: EnvironmentKey {
    static let defaultValue = LauncherFollowLayoutAction()
}

extension EnvironmentValues {
    var launcherFollowUserLayoutChange: LauncherFollowLayoutAction {
        get { self[LauncherFollowLayoutActionKey.self] }
        set { self[LauncherFollowLayoutActionKey.self] = newValue }
    }
}

/// Borderless button that tells an enclosing `LauncherFollowingScrollView` its tap opens or
/// closes details, so the view keeps the user's place.
struct LauncherFollowLayoutButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: () -> Label
    @Environment(\.launcherFollowUserLayoutChange) private var noteUserLayoutChange

    var body: some View {
        Button {
            noteUserLayoutChange()
            action()
        } label: {
            label()
        }
        .buttonStyle(.borderless)
    }
}

/// Vertical scroll view that opens on the newest step and follows it (macOS 15+ scroll geometry);
/// macOS 14 opens at the bottom without live following.
struct LauncherFollowingScrollView<Content: View>: View {
    var maxHeight: CGFloat? = nil
    var resetKey: String = ""
    var accessibilityPrefix: String = "launcher.activity.follow"
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 15.0, *) {
            LauncherFollowingScrollViewModern(
                maxHeight: maxHeight,
                resetKey: resetKey,
                accessibilityPrefix: accessibilityPrefix,
                content: content
            )
        } else {
            ScrollView(.vertical) { content() }
                .defaultScrollAnchor(.bottom)
                .frame(maxHeight: maxHeight)
        }
    }
}

private struct LauncherFollowReading: Equatable {
    var contentHeight: CGFloat
    var distanceFromBottom: CGFloat
    var offsetY: CGFloat

    /// The content offset that shows the bottom edge right now.
    var bottomOffsetY: CGFloat { offsetY + distanceFromBottom }
}

/// Mutable scroll offsets held by reference so recording them on every scroll doesn't re-render.
private final class LauncherFollowScrollOffsets {
    var bottomY: CGFloat?
    var programmaticY: CGFloat?
}

@available(macOS 15.0, *)
private struct LauncherFollowingScrollViewModern<Content: View>: View {
    let maxHeight: CGFloat?
    let resetKey: String
    let accessibilityPrefix: String
    @ViewBuilder var content: () -> Content

    @State private var follow = LauncherScrollFollowState()
    // Never a standing `edge: .bottom` target: with a LazyVStack whose estimated height keeps
    // changing, SwiftUI re-resolves that edge on every layout pass and can spin the main thread
    // forever. Following scrolls to a concrete offset (the current bottom) instead.
    @State private var position = ScrollPosition()
    @State private var offsets = LauncherFollowScrollOffsets()

    var body: some View {
        ScrollView(.vertical) {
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
        .onScrollGeometryChange(for: LauncherFollowReading.self) { geometry in
            LauncherFollowReading(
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
        .environment(\.launcherFollowUserLayoutChange, LauncherFollowLayoutAction { follow.noteUserLayoutChange() })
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
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.accentColor, in: Capsule())
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
            .help("Scroll to the newest step and keep following it")
            .accessibilityIdentifier("\(accessibilityPrefix).jumpToLatest")
        }
    }
}
