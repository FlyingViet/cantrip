import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

// Shared interactive finger-tracking pan gesture, zero-relayout motion state, & spring settle
// helpers for all left menus (CantripTabDrawer on iPhone/folded Duo, plus overlay and side-by-side
// persistent sidebars on unfolded Duo in both Cantrip Agent and Familiar).

extension CantripDrawerGesture {
    static let minimumSwipeDistance: CGFloat = 50
    static let completionProgressThreshold: CGFloat = 0.35
    static let flickVelocityThreshold: CGFloat = 400
    static let defaultSettleDuration: TimeInterval = 0.24
    static let minimumSettleDuration: TimeInterval = 0.12
    static let springResponseDuration: TimeInterval = 0.24
    static let maximumNormalizedSpringVelocity: CGFloat = 12

    /// True when a pan should begin interactively tracking the left menu in or away.
    /// `signedTranslationX` and `signedVelocityX` are positive toward open (right in LTR)
    /// and negative toward close (left in LTR).
    static func shouldBeginTracking(
        isOpen: Bool,
        signedTranslationX: CGFloat,
        translationY: CGFloat,
        signedVelocityX: CGFloat,
        velocityY: CGFloat
    ) -> Bool {
        let absX = abs(signedTranslationX)
        let absY = abs(translationY)
        let absVX = abs(signedVelocityX)
        let absVY = abs(velocityY)
        // Clearly more horizontal than vertical so vertical transcript / tab-list scrolling stays untouched.
        let horizontalByDistance = absX > 0 && absX > absY * 1.6
        let horizontalByVelocity = absVX > 40 && absVX > absVY * 1.6
        guard horizontalByDistance || horizontalByVelocity else { return false }

        if isOpen {
            return signedTranslationX < 0 || (signedTranslationX <= 0 && signedVelocityX < -40)
        } else {
            return signedTranslationX > 0 || (signedTranslationX >= 0 && signedVelocityX > 40)
        }
    }

    /// Maps a finger translation delta onto clamped `[0, 1]` menu openness progress.
    static func progress(
        startProgress: CGFloat,
        signedTranslationX: CGFloat,
        panelWidth: CGFloat
    ) -> CGFloat {
        guard panelWidth > 0 else { return startProgress }
        return min(max(startProgress + (signedTranslationX / panelWidth), 0), 1)
    }

    /// Decides whether releasing an interactive drag should finish open (`true`) or closed (`false`).
    /// Honors both quick flicks (including short 50–100pt thumb swipes) and slow drags past 35%.
    static func shouldSettleOpen(
        startedOpen: Bool,
        progress: CGFloat,
        signedTranslationX: CGFloat,
        signedVelocityX: CGFloat,
        panelWidth: CGFloat
    ) -> Bool {
        let clamped = min(max(progress, 0), 1)
        if signedVelocityX >= flickVelocityThreshold { return true }
        if signedVelocityX <= -flickVelocityThreshold { return false }

        let projected = panelWidth > 0
            ? min(max(clamped + (signedVelocityX * 0.18) / panelWidth, 0), 1)
            : clamped

        if startedOpen {
            let closedFraction = 1 - clamped
            if closedFraction >= completionProgressThreshold { return false }
            if -signedTranslationX >= minimumSwipeDistance && projected <= 0.55 { return false }
            return true
        } else {
            if clamped >= completionProgressThreshold { return true }
            if signedTranslationX >= minimumSwipeDistance && projected >= 0.45 { return true }
            return false
        }
    }

    /// Velocity-matched settle duration so fast flicks feel crisp and gentle releases glide smoothly.
    static func settleDuration(
        from progress: CGFloat,
        to target: CGFloat,
        signedVelocityX: CGFloat,
        panelWidth: CGFloat
    ) -> TimeInterval {
        let delta = abs(target - progress)
        guard delta > 0.005 else { return minimumSettleDuration }
        let remaining = delta * max(panelWidth, 1)
        let movingTowardTarget = (target > progress && signedVelocityX > 0)
            || (target < progress && signedVelocityX < 0)
        let byDistance = defaultSettleDuration * Double(delta)
        let byVelocity = movingTowardTarget ? Double(remaining / max(abs(signedVelocityX), 1)) : .infinity
        return min(max(min(byDistance, byVelocity), minimumSettleDuration), defaultSettleDuration)
    }

    /// Converts a finger release velocity (pt/s) into SwiftUI's normalized `initialVelocity`
    /// (displacement-units/s toward `target`) for `.interpolatingSpring(duration:bounce:initialVelocity:)`.
    /// Positive values carry momentum toward `target`; negative values smoothly reverse a gentle pullback.
    static func normalizedSpringVelocity(
        from progress: CGFloat,
        to target: CGFloat,
        signedVelocityX: CGFloat,
        panelWidth: CGFloat
    ) -> CGFloat {
        let remainingSigned = (target - progress) * max(panelWidth, 1)
        guard abs(remainingSigned) >= 4 else { return 0 }
        let raw = signedVelocityX / remainingSigned
        return min(max(raw, -maximumNormalizedSpringVelocity), maximumNormalizedSpringVelocity)
    }
}

/// Runs a velocity-matched, critically-damped spring settle animation and invokes `completion`
/// as soon as the motion visually reaches rest (`.logicallyComplete`), handling Reduce Motion cleanly
/// without timer/sleep workarounds.
@MainActor
func cantripRunDrawerSettleAnimation(
    duration: TimeInterval = CantripDrawerGesture.springResponseDuration,
    initialVelocity: CGFloat = 0,
    reduceMotion: Bool,
    changes: @escaping () -> Void,
    completion: @escaping () -> Void
) {
    if reduceMotion {
        changes()
        completion()
    } else {
        let springDuration = min(max(duration, 0.16), 0.28)
        withAnimation(
            .interpolatingSpring(
                duration: springDuration,
                bounce: 0,
                initialVelocity: Double(initialVelocity)
            ),
            completionCriteria: .logicallyComplete
        ) {
            changes()
        } completion: {
            completion()
        }
    }
}

// MARK: - Isolated Motion State & Zero-Relayout Transcript Freeze

/// Holds a side-by-side layout freeze flag so heavy eager transcript scroll views keep their
/// settled layout width while the sidebar slides, preventing 120Hz TextKit `sizeThatFits` passes.
@MainActor
@Observable
final class CantripTranscriptWidthFreeze {
    var isFrozen: Bool = false
}

extension EnvironmentValues {
    /// Active width freeze supplied by `DuoShellColumns` / `FamiliarDuoShellColumns` while a
    /// side-by-side sidebar slide is in progress; nil in overlay modes and on macOS.
    @Entry var cantripTranscriptWidthFreeze: CantripTranscriptWidthFreeze? = nil
}

struct CantripTranscriptViewport: Equatable {
    let visibleRect: CGRect
    let topInset: CGFloat
}

/// Holds cached per-row transcript geometry and the current visible viewport band inside
/// `CantripAdaptiveTranscriptLayout` without triggering SwiftUI `@State` mutations during scroll
/// or 120Hz layout passes.
final class CantripAdaptiveTranscriptState {
    /// Latest ScrollView visible rect in content coordinates (updated via `onScrollGeometryChange`).
    var visibleRect: CGRect = .zero
    /// Top content inset of the enclosing ScrollView (for exact scrolled-up offset compensation).
    var topInset: CGFloat = 0
    /// Last settled inner content width (while not sliding).
    var settledWidth: CGFloat = 0
    /// Last settled size of every row in the transcript (`0..<subviews.count`).
    var cachedSizes: [CGSize] = []
    /// Last settled Y origin of every row in content coordinates (including top padding).
    var cachedOriginsY: [CGFloat] = []
    /// True while a side-by-side slide is currently active.
    var wasSliding: Bool = false
    /// Subset of row indices intersecting the visible viewport (+ vertical safety buffer) that
    /// reflow live at 120Hz while off-screen rows stay O(1) cached until the slide settles.
    var liveIndices: Set<Int> = []
    /// Per-row sizes measured during the active slide for `liveIndices`.
    var slideSizes: [Int: CGSize] = [:]
    /// The `contentWidth` at which `slideSizes` were measured.
    var slideMeasuredWidth: CGFloat = 0
    /// First live row index (all rows `< liveAnchorIndex` stay frozen off-screen during the slide).
    var liveAnchorIndex: Int? = nil
    /// Combined height of rows `< liveAnchorIndex` before the slide began.
    var frozenAboveHeight: CGFloat = 0
    /// Called once after a slide finishes if off-screen rows above the viewport changed height.
    var onOffscreenHeightDelta: ((CGFloat) -> Void)?

    /// Computes which row indices intersect `visibleRect` (expanded by `buffer`) so only visible
    /// rows run TextKit measurement during a slide.
    static func visibleRowIndices(
        originsY: [CGFloat],
        sizes: [CGSize],
        visibleRect: CGRect,
        fallbackTailCount: Int = 8
    ) -> Set<Int> {
        let count = min(originsY.count, sizes.count)
        guard count > 0 else { return [] }
        guard visibleRect.height > 1 else {
            let start = max(0, count - fallbackTailCount)
            return Set(start..<count)
        }
        let buffer = max(220, visibleRect.height * 0.45)
        let bandMinY = visibleRect.minY - buffer
        let bandMaxY = visibleRect.maxY + buffer
        var indices = Set<Int>()
        for i in 0..<count {
            let rowMinY = originsY[i]
            let rowMaxY = rowMinY + sizes[i].height
            if rowMaxY >= bandMinY && rowMinY <= bandMaxY {
                indices.insert(i)
            }
        }
        if indices.isEmpty {
            let start = max(0, count - fallbackTailCount)
            return Set(start..<count)
        }
        return indices
    }

    /// Height delta of rows strictly above the first visible row when existing rows resize in place
    /// (for example, a streaming assistant reply growing above a rendered child-tab card that the
    /// reader has scrolled to). Returns `nil` when row count changed, the viewport is at row 0, or
    /// the delta is sub-pixel.
    static func offscreenHeightDelta(
        previousOriginsY: [CGFloat],
        previousSizes: [CGSize],
        newOriginsY: [CGFloat],
        visibleRect: CGRect
    ) -> CGFloat? {
        let count = previousOriginsY.count
        guard count > 1,
              previousSizes.count == count,
              newOriginsY.count == count,
              visibleRect.height > 1 else {
            return nil
        }
        guard let anchor = (0..<count).first(where: {
            previousOriginsY[$0] + previousSizes[$0].height > visibleRect.minY + 1
        }), anchor > 0 else {
            return nil
        }
        let delta = newOriginsY[anchor] - previousOriginsY[anchor]
        return abs(delta) > 0.5 ? delta : nil
    }
}

/// Viewport-aware vertical transcript stack:
/// - While idle (`isSliding == false`), measures every row cleanly like a non-lazy `VStack` and
///   caches each row's height and Y origin.
/// - During a side-by-side sidebar slide (`isSliding == true`), reflows ONLY the ~3–8 rows
///   intersecting the visible viewport live on every drag/spring frame (so visible text, cards, and
///   bubbles adapt fluidly to the exact live width with zero empty space on the right and zero
///   post-swipe snap), while keeping off-screen rows O(1) cached until the slide settles.
struct CantripAdaptiveTranscriptLayout: Layout {
    let spacing: CGFloat
    let padding: EdgeInsets
    let maxContentWidth: CGFloat?
    let isSliding: Bool
    let state: CantripAdaptiveTranscriptState

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let count = subviews.count
        let proposedWidth = proposal.width
        let availableWidth: CGFloat
        if let proposedWidth, proposedWidth.isFinite, proposedWidth > 0 {
            availableWidth = proposedWidth
        } else if state.settledWidth > 0 {
            availableWidth = state.settledWidth + padding.leading + padding.trailing
        } else {
            availableWidth = 0
        }
        let rawContentWidth = max(0, availableWidth - padding.leading - padding.trailing)
        let contentWidth = maxContentWidth.map { min(rawContentWidth, $0) } ?? rawContentWidth

        guard count > 0 else {
            if !isSliding {
                state.settledWidth = contentWidth
                state.cachedSizes = []
                state.cachedOriginsY = []
                state.wasSliding = false
                state.liveIndices.removeAll()
                state.slideSizes.removeAll()
            }
            return CGSize(width: availableWidth, height: padding.top + padding.bottom)
        }

        let canUsePartialReflow = isSliding
            && state.settledWidth > 0
            && state.cachedSizes.count == count
            && state.cachedOriginsY.count == count

        if canUsePartialReflow {
            if !state.wasSliding {
                state.wasSliding = true
                let live = CantripAdaptiveTranscriptState.visibleRowIndices(
                    originsY: state.cachedOriginsY,
                    sizes: state.cachedSizes,
                    visibleRect: state.visibleRect
                )
                state.liveIndices = live
                state.slideSizes.removeAll(keepingCapacity: true)
                let anchor = live.min()
                state.liveAnchorIndex = anchor
                if let anchor, anchor > 0 {
                    state.frozenAboveHeight = (0..<anchor).reduce(0) { $0 + state.cachedSizes[$1].height }
                } else {
                    state.frozenAboveHeight = 0
                }
            }

            var totalHeight = padding.top + padding.bottom
            state.slideMeasuredWidth = contentWidth
            for i in 0..<count {
                if state.liveIndices.contains(i) {
                    let measured = subviews[i].sizeThatFits(
                        ProposedViewSize(width: contentWidth, height: nil)
                    )
                    let rowSize = CGSize(width: contentWidth, height: measured.height)
                    state.slideSizes[i] = rowSize
                    totalHeight += rowSize.height
                } else {
                    totalHeight += state.cachedSizes[i].height
                }
                if i + 1 < count { totalHeight += spacing }
            }
            return CGSize(width: availableWidth, height: totalHeight)
        }

        // Settled full pass (normal rendering, or the single unlock pass right after a slide ends).
        let justFinishedSlide = state.wasSliding && !isSliding
        let previousAnchor = justFinishedSlide ? state.liveAnchorIndex : nil
        let previousAboveHeight = justFinishedSlide ? state.frozenAboveHeight : 0
        let previousWidth = state.settledWidth
        let previousSizes = state.cachedSizes
        let previousOriginsY = state.cachedOriginsY

        var sizes = Array(repeating: CGSize.zero, count: count)
        var originsY = Array(repeating: CGFloat.zero, count: count)
        var y = padding.top
        for i in 0..<count {
            let measured = subviews[i].sizeThatFits(
                ProposedViewSize(width: contentWidth, height: nil)
            )
            let rowSize = CGSize(width: contentWidth, height: measured.height)
            sizes[i] = rowSize
            originsY[i] = y
            y += rowSize.height
            if i + 1 < count { y += spacing }
        }

        state.settledWidth = contentWidth
        state.cachedSizes = sizes
        state.cachedOriginsY = originsY
        if !isSliding {
            state.wasSliding = false
            state.liveIndices.removeAll(keepingCapacity: true)
            state.slideSizes.removeAll(keepingCapacity: true)
            state.slideMeasuredWidth = 0
            state.liveAnchorIndex = nil
            state.frozenAboveHeight = 0
        }

        if let anchor = previousAnchor, anchor > 0, anchor <= count {
            let newAboveHeight = (0..<anchor).reduce(0) { $0 + sizes[$1].height }
            let delta = newAboveHeight - previousAboveHeight
            if abs(delta) > 0.5, let notify = state.onOffscreenHeightDelta {
                DispatchQueue.main.async {
                    notify(delta)
                }
            }
        } else if !isSliding, !justFinishedSlide,
                  abs(previousWidth - contentWidth) <= 0.5,
                  let delta = CantripAdaptiveTranscriptState.offscreenHeightDelta(
                      previousOriginsY: previousOriginsY,
                      previousSizes: previousSizes,
                      newOriginsY: originsY,
                      visibleRect: state.visibleRect
                  ),
                  let notify = state.onOffscreenHeightDelta {
            DispatchQueue.main.async {
                notify(delta)
            }
        }

        return CGSize(width: availableWidth, height: y + padding.bottom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let count = subviews.count
        guard count > 0 else { return }
        let rawContentWidth = max(0, bounds.width - padding.leading - padding.trailing)
        let contentWidth = maxContentWidth.map { min(rawContentWidth, $0) } ?? rawContentWidth
        let leadingX = bounds.minX + padding.leading + max(0, (rawContentWidth - contentWidth) / 2)

        let usingPartialReflow = isSliding
            && state.wasSliding
            && state.settledWidth > 0
            && state.cachedSizes.count == count

        let widthMatchesSlide = abs(contentWidth - state.slideMeasuredWidth) <= 0.5
        let widthMatchesSettled = abs(contentWidth - state.settledWidth) <= 0.5

        var y = bounds.minY + padding.top
        for i in 0..<count {
            if usingPartialReflow {
                if state.liveIndices.contains(i) {
                    let rowSize: CGSize
                    if widthMatchesSlide, let cached = state.slideSizes[i] {
                        rowSize = cached
                    } else {
                        let measured = subviews[i].sizeThatFits(ProposedViewSize(width: contentWidth, height: nil))
                        rowSize = CGSize(width: contentWidth, height: measured.height)
                    }
                    subviews[i].place(
                        at: CGPoint(x: leadingX, y: y),
                        anchor: .topLeading,
                        proposal: ProposedViewSize(width: contentWidth, height: rowSize.height)
                    )
                    y += rowSize.height
                } else {
                    let cached = state.cachedSizes[i]
                    subviews[i].place(
                        at: CGPoint(x: leadingX, y: y),
                        anchor: .topLeading,
                        proposal: ProposedViewSize(width: state.settledWidth, height: cached.height)
                    )
                    y += cached.height
                }
            } else {
                let rowSize: CGSize
                if widthMatchesSettled, i < state.cachedSizes.count {
                    rowSize = state.cachedSizes[i]
                } else {
                    let measured = subviews[i].sizeThatFits(ProposedViewSize(width: contentWidth, height: nil))
                    rowSize = CGSize(width: contentWidth, height: measured.height)
                }
                subviews[i].place(
                    at: CGPoint(x: leadingX, y: y),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: contentWidth, height: rowSize.height)
                )
                y += rowSize.height
            }
            if i + 1 < count { y += spacing }
        }
    }
}

/// Drop-in transcript stack container combining `CantripAdaptiveTranscriptLayout` with the
/// environment's active side-by-side slide signal.
struct CantripAdaptiveTranscriptStack<Content: View>: View {
    @Environment(\.cantripTranscriptWidthFreeze) private var freeze
    let spacing: CGFloat
    let padding: EdgeInsets
    var maxContentWidth: CGFloat? = nil
    let state: CantripAdaptiveTranscriptState
    @ViewBuilder let content: () -> Content

    var body: some View {
        CantripAdaptiveTranscriptLayout(
            spacing: spacing,
            padding: padding,
            maxContentWidth: maxContentWidth,
            isSliding: freeze?.isFrozen == true,
            state: state
        ) {
            content()
        }
    }
}

/// Isolated per-frame interactive left-menu motion state.
///
/// Storing `progress` in an `@Observable` reference object (instead of `@State` on the outer shell)
/// ensures 120Hz touch-move updates only invalidate the tiny transform/clip leaf modifiers that read
/// `progress` — never re-evaluating `CantripDuoSidebar`, `ChatView`, `FamiliarSidebarView`, or
/// `CantripDrawerPanInstaller.updateUIView` during a drag or settle.
@MainActor
@Observable
final class CantripDrawerMotion {
    /// Openness progress `[0, 1]`. Read ONLY by leaf slide/backdrop/reveal modifiers.
    var progress: CGFloat
    /// True while a finger drag or spring slide animation is actively driving `progress`.
    var isInteracting: Bool = false
    /// True while the sidebar/drawer panel must be mounted in the hierarchy.
    var isMounted: Bool
    /// True while a post-release or programmatic spring settle is running.
    var isSettling: Bool = false

    @ObservationIgnored let widthFreeze = CantripTranscriptWidthFreeze()
    @ObservationIgnored private var isDragging: Bool = false
    @ObservationIgnored private var dragStartProgress: CGFloat = 0
    @ObservationIgnored private var animationGeneration: Int = 0

    init(isOpen: Bool = false) {
        self.progress = isOpen ? 1 : 0
        self.isMounted = isOpen
    }

    func reset(toOpen isOpen: Bool) {
        animationGeneration += 1
        isDragging = false
        isSettling = false
        isInteracting = false
        widthFreeze.isFrozen = false
        isMounted = isOpen
        progress = isOpen ? 1 : 0
    }

    func beginDrag(
        currentlyOpen: Bool,
        signedTranslationX: CGFloat,
        panelWidth: CGFloat,
        freezesTranscriptWidth: Bool = false
    ) {
        animationGeneration += 1
        isDragging = true
        isSettling = false
        let start: CGFloat = isInteracting ? progress : (currentlyOpen ? 1 : 0)
        dragStartProgress = start
        if freezesTranscriptWidth {
            widthFreeze.isFrozen = true
        }
        isInteracting = true
        isMounted = true
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            progress = CantripDrawerGesture.progress(
                startProgress: start,
                signedTranslationX: signedTranslationX,
                panelWidth: panelWidth
            )
        }
    }

    func updateDrag(signedTranslationX: CGFloat, panelWidth: CGFloat) {
        guard isDragging, !isSettling else { return }
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            progress = CantripDrawerGesture.progress(
                startProgress: dragStartProgress,
                signedTranslationX: signedTranslationX,
                panelWidth: panelWidth
            )
        }
    }

    func endDrag(
        startedOpen: Bool,
        signedTranslationX: CGFloat,
        signedVelocityX: CGFloat,
        panelWidth: CGFloat,
        reduceMotion: Bool,
        commitOpen: @escaping (Bool) -> Void
    ) {
        isDragging = false
        let current = CantripDrawerGesture.progress(
            startProgress: dragStartProgress,
            signedTranslationX: signedTranslationX,
            panelWidth: panelWidth
        )
        let shouldOpen = CantripDrawerGesture.shouldSettleOpen(
            startedOpen: startedOpen,
            progress: current,
            signedTranslationX: signedTranslationX,
            signedVelocityX: signedVelocityX,
            panelWidth: panelWidth
        )
        settle(
            toOpen: shouldOpen,
            from: current,
            signedVelocityX: signedVelocityX,
            panelWidth: panelWidth,
            reduceMotion: reduceMotion,
            commitOpen: commitOpen
        )
    }

    func cancelDrag(
        startedOpen: Bool,
        panelWidth: CGFloat,
        reduceMotion: Bool,
        commitOpen: @escaping (Bool) -> Void
    ) {
        guard isDragging else { return }
        isDragging = false
        settle(
            toOpen: startedOpen,
            from: progress,
            signedVelocityX: 0,
            panelWidth: panelWidth,
            reduceMotion: reduceMotion,
            commitOpen: commitOpen
        )
    }

    /// Animates a programmatic open/close toggle (e.g. tapping the sidebar/tabs button or picking
    /// a tab in overlay mode) through the same smooth, layout-frozen spring pipeline as swipes.
    /// Retargets cleanly if toggled again mid-animation so rapid taps never desync `isMounted`.
    func animateProgrammatic(
        toOpen: Bool,
        reduceMotion: Bool,
        freezesTranscriptWidth: Bool = false
    ) {
        let target: CGFloat = toOpen ? 1 : 0
        guard !isDragging else { return }
        if !isSettling, abs(progress - target) < 0.001, isMounted == toOpen {
            return
        }
        animationGeneration += 1
        let gen = animationGeneration
        let wasMounted = isMounted

        if reduceMotion {
            isSettling = false
            isInteracting = false
            widthFreeze.isFrozen = false
            isMounted = toOpen
            progress = target
            return
        }

        if freezesTranscriptWidth {
            widthFreeze.isFrozen = true
        }
        isInteracting = true
        isSettling = true

        let runSpring: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.animationGeneration == gen else { return }
            cantripRunDrawerSettleAnimation(
                duration: CantripDrawerGesture.springResponseDuration,
                initialVelocity: 0,
                reduceMotion: false
            ) {
                self.progress = target
            } completion: { [weak self] in
                guard let self, self.animationGeneration == gen else { return }
                self.isSettling = false
                var instant = Transaction(animation: nil)
                instant.disablesAnimations = true
                withTransaction(instant) {
                    self.isMounted = toOpen
                    self.isInteracting = false
                    self.widthFreeze.isFrozen = false
                }
            }
        }

        if !wasMounted && toOpen {
            // Mount at progress 0 first so the spring animates smoothly from 0 -> 1 on the next frame
            // rather than popping straight to 1 in the mounting transaction.
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                progress = 0
                isMounted = true
            }
            DispatchQueue.main.async(execute: runSpring)
        } else {
            runSpring()
        }
    }

    private func settle(
        toOpen: Bool,
        from current: CGFloat,
        signedVelocityX: CGFloat,
        panelWidth: CGFloat,
        reduceMotion: Bool,
        commitOpen: @escaping (Bool) -> Void
    ) {
        let target: CGFloat = toOpen ? 1 : 0
        animationGeneration += 1
        let gen = animationGeneration
        isSettling = true

        let finish = { [weak self] in
            guard let self, self.animationGeneration == gen else { return }
            self.isSettling = false
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                // Commit external state only after the visual glide finishes so UserDefaults writes,
                // ChatView rebuilds, and Home snapshots never stall finger lift.
                commitOpen(toOpen)
                self.isMounted = toOpen
                self.isInteracting = false
                self.widthFreeze.isFrozen = false
            }
        }

        if reduceMotion || abs(target - current) < 0.001 {
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                progress = target
            }
            finish()
            return
        }

        let velocity = CantripDrawerGesture.normalizedSpringVelocity(
            from: current,
            to: target,
            signedVelocityX: signedVelocityX,
            panelWidth: panelWidth
        )
        cantripRunDrawerSettleAnimation(
            duration: CantripDrawerGesture.springResponseDuration,
            initialVelocity: velocity,
            reduceMotion: false
        ) {
            self.progress = target
        } completion: {
            finish()
        }
    }
}

// MARK: - Leaf Visual Modifiers (Only These Re-evaluate at 120Hz)

/// Leaf backdrop opacity driver reading `motion.progress` without invalidating parent or sidebar views.
struct CantripDrawerBackdropModifier: ViewModifier {
    let motion: CantripDrawerMotion
    let maxOpacity: Double

    func body(content: Content) -> some View {
        content.opacity(maxOpacity * Double(motion.progress))
    }
}

/// Leaf GPU-only horizontal slide driver reading `motion.progress` without invalidating panel contents.
struct CantripDrawerSlideModifier: ViewModifier {
    let motion: CantripDrawerMotion
    let travel: CGFloat
    let directionSign: CGFloat

    func body(content: Content) -> some View {
        content.offset(x: -directionSign * travel * (1 - motion.progress))
    }
}

/// Leaf side-by-side clip reveal reading `motion.progress` without rebuilding the sidebar or main shell.
struct CantripSideBySideRevealModifier: ViewModifier {
    let motion: CantripDrawerMotion
    let totalWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(width: max(0, totalWidth * motion.progress), alignment: .trailing)
            .clipped()
    }
}

/// Zero-offscreen-pass gradient edge shadow for overlay drawers and sidebars (replaces dynamic
/// `.shadow(radius: 14)` which forces per-frame alpha-mask offscreen rendering on complex scroll trees).
struct CantripDrawerEdgeShadow: View {
    let motion: CantripDrawerMotion
    let isRightToLeft: Bool

    static let width: CGFloat = 18

    var body: some View {
        LinearGradient(
            colors: [Color.black.opacity(0.32), Color.black.opacity(0.10), .clear],
            startPoint: isRightToLeft ? .trailing : .leading,
            endPoint: isRightToLeft ? .leading : .trailing
        )
        .frame(width: Self.width)
        .opacity(Double(motion.progress))
        .ignoresSafeArea(.container, edges: .vertical)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if os(iOS)
/// Window-attached UIKit pan recognizer that tracks horizontal left-menu swipes 1:1 with the finger.
/// Uses `cancelsTouchesInView = true` so links, buttons, cards, and vertical scroll views underneath
/// never fire accidental taps or wobble vertically once a menu swipe begins.
final class CantripDrawerPanRecognizer: UIPanGestureRecognizer {
    weak var anchorView: UIView?
    var isMenuOpen: Bool = false
    var canOpen: Bool = false
    var canClose: Bool = false
    /// When `isMenuOpen` and `closeStripWidth > 0`, close swipes only start within that leading strip
    /// (used for side-by-side persistent sidebars so swiping left on the main content stays free for
    /// trailing swipe actions). When `nil`, close swipes work anywhere inside `anchorView` (overlay mode).
    var closeStripWidth: CGFloat? = nil
    var isRightToLeft: Bool = false
    private(set) var touchStartGlobal: CGPoint = .zero

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        maximumNumberOfTouches = 1
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let anchor = anchorView,
              !anchor.isHidden,
              anchor.alpha > 0.01,
              let window = anchor.window,
              !CantripSpaceEdgePanRecognizer.hasModalAbove(anchor, in: window),
              !Self.hasActiveMenuOrDrag(in: window),
              let touch = touches.first else {
            state = .failed
            return
        }

        let eligible = isMenuOpen ? canClose : canOpen
        guard eligible else {
            state = .failed
            return
        }

        // Leave native sliders and switches alone.
        if let hitView = touch.view, Self.isInteractiveControlToIgnore(hitView) {
            state = .failed
            return
        }

        let local = touch.location(in: anchor)
        guard anchor.bounds.contains(local) else {
            state = .failed
            return
        }

        let global = touch.location(in: window)
        touchStartGlobal = global

        if isMenuOpen {
            if let strip = closeStripWidth, strip > 0 {
                let distanceFromLeading = isRightToLeft
                    ? (anchor.bounds.maxX - local.x)
                    : (local.x - anchor.bounds.minX)
                if distanceFromLeading > strip {
                    state = .failed
                    return
                }
            }
        } else if CantripSwipeZones.isExempt(global) {
            state = .failed
            return
        }
    }

    private static func isInteractiveControlToIgnore(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v is UISlider || v is UISwitch { return true }
            current = v.superview
        }
        return false
    }

    /// True while a context menu or active drag-and-drop preview is on screen.
    static func hasActiveMenuOrDrag(in window: UIWindow) -> Bool {
        func scan(_ view: UIView, depth: Int) -> Bool {
            let name = String(describing: type(of: view))
            if name.contains("ContextMenu") || name.contains("UIDragPreview") {
                return true
            }
            return depth < 3 && view.subviews.contains { scan($0, depth: depth + 1) }
        }
        return window.subviews.contains { scan($0, depth: 0) }
    }
}

/// Installs a `CantripDrawerPanRecognizer` on the enclosing `UIWindow`, anchored to a stationary
/// background view outside any sliding `.offset(x:)` so coordinates stay jitter-free.
struct CantripDrawerPanInstaller: UIViewRepresentable {
    let isMenuOpen: Bool
    let canOpen: Bool
    let canClose: Bool
    let closeStripWidth: CGFloat?
    let isRightToLeft: Bool
    let onBegan: (_ signedTranslationX: CGFloat) -> Void
    let onChanged: (_ signedTranslationX: CGFloat) -> Void
    let onEnded: (_ signedTranslationX: CGFloat, _ signedVelocityX: CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            isMenuOpen: isMenuOpen,
            canOpen: canOpen,
            canClose: canClose,
            closeStripWidth: closeStripWidth,
            isRightToLeft: isRightToLeft,
            onBegan: onBegan,
            onChanged: onChanged,
            onEnded: onEnded,
            onCancelled: onCancelled
        )
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onWindowChange = { [weak coordinator = context.coordinator, weak view] window in
            coordinator?.attach(anchor: view, to: window)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        let c = context.coordinator
        c.isMenuOpen = isMenuOpen
        c.canOpen = canOpen
        c.canClose = canClose
        c.closeStripWidth = closeStripWidth
        c.isRightToLeft = isRightToLeft
        c.onBegan = onBegan
        c.onChanged = onChanged
        c.onEnded = onEnded
        c.onCancelled = onCancelled
        c.syncRecognizer()
        if uiView.window !== c.attachedWindow {
            c.attach(anchor: uiView, to: uiView.window)
        }
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isMenuOpen: Bool
        var canOpen: Bool
        var canClose: Bool
        var closeStripWidth: CGFloat?
        var isRightToLeft: Bool
        var onBegan: (CGFloat) -> Void
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        var onCancelled: () -> Void

        weak var attachedWindow: UIWindow?
        weak var anchorView: UIView?
        private var recognizer: CantripDrawerPanRecognizer?

        init(
            isMenuOpen: Bool,
            canOpen: Bool,
            canClose: Bool,
            closeStripWidth: CGFloat?,
            isRightToLeft: Bool,
            onBegan: @escaping (CGFloat) -> Void,
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.isMenuOpen = isMenuOpen
            self.canOpen = canOpen
            self.canClose = canClose
            self.closeStripWidth = closeStripWidth
            self.isRightToLeft = isRightToLeft
            self.onBegan = onBegan
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func attach(anchor: UIView?, to window: UIWindow?) {
            if attachedWindow === window, anchorView === anchor, recognizer != nil {
                syncRecognizer()
                return
            }
            detach()
            guard let anchor, let window else { return }
            let pan = CantripDrawerPanRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.anchorView = anchor
            pan.delegate = self
            window.addGestureRecognizer(pan)
            self.anchorView = anchor
            self.attachedWindow = window
            self.recognizer = pan
            syncRecognizer()
        }

        func syncRecognizer() {
            guard let pan = recognizer else { return }
            pan.isMenuOpen = isMenuOpen
            pan.canOpen = canOpen
            pan.canClose = canClose
            pan.closeStripWidth = closeStripWidth
            pan.isRightToLeft = isRightToLeft
            let enabled = isMenuOpen ? canClose : canOpen
            if pan.isEnabled != enabled {
                pan.isEnabled = enabled
            }
        }

        func detach() {
            if let pan = recognizer {
                pan.view?.removeGestureRecognizer(pan)
            }
            recognizer = nil
            attachedWindow = nil
            anchorView = nil
        }

        private var directionSign: CGFloat { isRightToLeft ? -1 : 1 }

        @objc private func handlePan(_ pan: CantripDrawerPanRecognizer) {
            guard let anchor = pan.anchorView else { return }
            let rawTX = pan.translation(in: anchor).x
            let rawVX = pan.velocity(in: anchor).x
            let signedTX = rawTX * directionSign
            let signedVX = rawVX * directionSign
            switch pan.state {
            case .began:
                CantripSwipeTaps.moved(CGSize(width: rawTX == 0 ? CantripSwipeTaps.slop * directionSign : rawTX, height: 0))
                if !isMenuOpen {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
                onBegan(signedTX)
            case .changed:
                CantripSwipeTaps.moved(CGSize(width: abs(rawTX) >= CantripSwipeTaps.slop ? rawTX : CantripSwipeTaps.slop * directionSign, height: 0))
                onChanged(signedTX)
            case .ended:
                CantripSwipeTaps.ended()
                onEnded(signedTX, signedVX)
            case .cancelled, .failed:
                CantripSwipeTaps.ended()
                onCancelled()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? CantripDrawerPanRecognizer,
                  let anchor = pan.anchorView,
                  let window = anchor.window,
                  !CantripSpaceEdgePanRecognizer.hasModalAbove(anchor, in: window),
                  !CantripDrawerPanRecognizer.hasActiveMenuOrDrag(in: window) else {
                return false
            }
            let eligible = isMenuOpen ? canClose : canOpen
            guard eligible else { return false }
            if !isMenuOpen && CantripSwipeZones.isExempt(pan.touchStartGlobal) {
                return false
            }
            let translation = pan.translation(in: anchor)
            let velocity = pan.velocity(in: anchor)
            return CantripDrawerGesture.shouldBeginTracking(
                isOpen: isMenuOpen,
                signedTranslationX: translation.x * directionSign,
                translationY: translation.y,
                signedVelocityX: velocity.x * directionSign,
                velocityY: velocity.y
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let typeName = String(describing: type(of: otherGestureRecognizer))
            // Allow system gesture gates and SwiftUI's hosting responder multiplexer
            // (`UIKitResponderGestureRecognizer` enters `.began` on touch-down in iOS 26/27)
            // so they never block this pan, while keeping `UIScrollView` pans exclusive
            // (zero vertical scroll wobble while dragging the menu).
            return typeName.hasPrefix("_UISystem")
                || typeName.contains("SystemGesture")
                || typeName.contains("UIKitResponderGestureRecognizer")
                || typeName.contains("UIKitGestureRecognizer")
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Let a NavigationStack's native interactive pop win when a sub-view is pushed.
            guard let edgePan = otherGestureRecognizer as? UIScreenEdgePanGestureRecognizer,
                  edgePan.isEnabled,
                  let nav = Self.owningNavigationController(of: edgePan) else {
                return false
            }
            return nav.viewControllers.count > 1
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === recognizer,
                  otherGestureRecognizer !== gestureRecognizer else {
                return false
            }
            // Only make vertical-only UIScrollView pans yield so horizontal menu drags stay locked
            // without vertical scroll wobble, while leaving horizontal scrollers, long-press context
            // menus, drag-and-drop tab reordering, and system gestures completely untouched.
            if let scrollView = otherGestureRecognizer.view as? UIScrollView,
               otherGestureRecognizer === scrollView.panGestureRecognizer {
                let scrollsHorizontally = scrollView.contentSize.width > scrollView.bounds.width + 2
                return !scrollsHorizontally
            }
            return false
        }

        private static func owningNavigationController(of gesture: UIGestureRecognizer) -> UINavigationController? {
            var responder: UIResponder? = gesture.view
            while let current = responder {
                if let nav = current as? UINavigationController { return nav }
                responder = current.next
            }
            return nil
        }
    }
}
#endif
