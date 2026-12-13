import SwiftUI

/// Pure geometry snapshot for Familiar's chat transcript scroll view.
/// Computes exact bottom-edge anchoring and detects both lag above the bottom
/// and overscroll past the bottom (blank screen underneath the latest message).
struct FamiliarTranscriptScrollMetrics: Equatable {
    var contentHeight: CGFloat
    var containerWidth: CGFloat
    var containerHeight: CGFloat
    var contentOffsetY: CGFloat
    var topInset: CGFloat
    var bottomInset: CGFloat

    init(
        contentHeight: CGFloat,
        containerWidth: CGFloat,
        containerHeight: CGFloat,
        contentOffsetY: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0
    ) {
        self.contentHeight = contentHeight
        self.containerWidth = containerWidth
        self.containerHeight = containerHeight
        self.contentOffsetY = contentOffsetY
        self.topInset = topInset
        self.bottomInset = bottomInset
    }

    init(_ geometry: ScrollGeometry) {
        self.init(
            contentHeight: geometry.contentSize.height,
            containerWidth: geometry.containerSize.width,
            containerHeight: geometry.containerSize.height,
            contentOffsetY: geometry.visibleRect.minY,
            topInset: geometry.contentInsets.top,
            bottomInset: geometry.contentInsets.bottom
        )
    }

    /// Resting top offset (`-topInset`).
    var minOffsetY: CGFloat { -topInset }

    /// Bottom offset where the last pixel of content sits flush at the bottom of the viewport.
    /// Clamps to `minOffsetY` when content fits within the viewport.
    var maxOffsetY: CGFloat {
        max(minOffsetY, contentHeight + bottomInset - containerHeight)
    }

    /// Positive when scrolled above the bottom; negative when overscrolled past the bottom.
    var distanceFromBottom: CGFloat {
        maxOffsetY - contentOffsetY
    }

    /// True when the reader is within `threshold` points of the bottom (or past it).
    func isNearBottom(threshold: CGFloat = 72) -> Bool {
        distanceFromBottom < threshold
    }

    /// True when the viewport sits past the real end of content, leaving blank space below.
    var isOverscrolledPastBottom: Bool {
        contentOffsetY > maxOffsetY + 1
    }

    /// True when content fits entirely within the viewport.
    var fitsInViewport: Bool {
        contentHeight + topInset + bottomInset <= containerHeight + 1
    }

    /// True when the viewport is not aligned with `maxOffsetY` (either lagging above OR overscrolled past).
    var needsBottomCorrection: Bool {
        abs(contentOffsetY - maxOffsetY) > 1
    }

    /// Target Y coordinate for `ScrollPosition.scrollTo(y:)` (measured from `-topInset`).
    var bottomScrollTargetY: CGFloat {
        max(0, maxOffsetY + topInset)
    }
}

/// Equates only on layout dimensions (not `contentOffsetY`) so normal user scrolling never triggers
/// layout-driven re-anchoring, while content growth/shrinkage, keyboard resizes, composer/queue
/// changes, and Duo fold/unfold/rotation all fire immediately with fresh offset metrics.
struct FamiliarTranscriptLayoutSample: Equatable {
    let metrics: FamiliarTranscriptScrollMetrics

    init(_ geometry: ScrollGeometry) {
        self.metrics = FamiliarTranscriptScrollMetrics(geometry)
    }

    init(_ metrics: FamiliarTranscriptScrollMetrics) {
        self.metrics = metrics
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.metrics.contentHeight == rhs.metrics.contentHeight
            && lhs.metrics.containerWidth == rhs.metrics.containerWidth
            && lhs.metrics.containerHeight == rhs.metrics.containerHeight
            && lhs.metrics.topInset == rhs.metrics.topInset
            && lhs.metrics.bottomInset == rhs.metrics.bottomInset
    }
}

/// Pure decision policy for whether Familiar's transcript should re-anchor to the bottom.
enum FamiliarTranscriptScrollPolicy {
    enum Action: Equatable {
        case none
        case anchorToBottom
    }

    /// Action to take when content or viewport dimensions change.
    static func actionOnLayoutChange(
        metrics: FamiliarTranscriptScrollMetrics,
        followsBottom: Bool,
        userIsScrolling: Bool,
        isRestoringPrepend: Bool
    ) -> Action {
        guard !userIsScrolling, !isRestoringPrepend else { return .none }
        if followsBottom, metrics.needsBottomCorrection {
            return .anchorToBottom
        }
        // Even if the user previously scrolled up, never strand them in blank space past the end
        // when content collapses or the keyboard dismisses.
        if metrics.isOverscrolledPastBottom {
            return .anchorToBottom
        }
        return .none
    }

    /// Action to take when scroll phase transitions to `.idle`.
    static func actionOnScrollIdle(
        metrics: FamiliarTranscriptScrollMetrics,
        followsBottom: Bool,
        endedUserScroll: Bool,
        isRestoringPrepend: Bool
    ) -> Action {
        guard !isRestoringPrepend else { return .none }
        if metrics.isOverscrolledPastBottom {
            return .anchorToBottom
        }
        // Don't rubber-band a small user nudge up within the near-bottom threshold; only settle
        // programmatic/animation endings while following.
        if !endedUserScroll, followsBottom, metrics.needsBottomCorrection {
            return .anchorToBottom
        }
        return .none
    }
}

/// Measured (non-lazy) transcript scroll container for Familiar Chat.
/// Replaces `LazyVStack` + animated `scrollTo` to eliminate height re-estimation drift and blank
/// overscroll across launch, tab switching, streaming updates, work-note folding, queued messages,
/// keyboard show/dismiss, and iPhone Duo fold/unfold transitions.
struct FamiliarTranscriptScrollView<Content: View>: View {
    /// Increment to force-follow and jump to the latest message (user send, push notification, Ask Familiar).
    var scrollRequest = 0
    var sendPromptNonce = 0
    var sendPromptAnchorID: AnyHashable? = nil
    var sendPromptWasEmpty = false
    /// Increment when Chat becomes visible again (tab switch, Space close) to settle at bottom ONLY if following.
    var settleIfFollowingRequest = 0
    var scrollToMessageID: String? = nil
    var scrollToMessageNonce = 0
    var prependRevision = 0
    var hasPrependAnchor = false
    var maxContentWidth: CGFloat? = nil
    var loadOlder: () -> Void = {}
    @ViewBuilder var content: () -> Content

    @Environment(\.cantripTranscriptWidthFreeze) private var widthFreeze
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var followsBottom = true
    @State private var userIsScrolling = false
    @State private var scrollPhase = ScrollPhase.idle
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var prependAnchorState = HistoryPrependAnchor()
    @State private var sendStage = TranscriptSendStageState()
    @State private var tracker = FamiliarTranscriptFollowTracker()
    @State private var layoutState = CantripAdaptiveTranscriptState()

    static var endID: String { "familiar.chat.transcript.end" }

    var body: some View {
        ScrollViewReader { proxy in
            transcript(proxy)
        }
    }

    private func transcript(_ proxy: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                // Measure every row in a non-lazy adaptive stack so variable-height UITextView Markdown,
                // folding work notes, cards, and Space launchers never drift into blank space, while
                // side-by-side Duo sidebar slides reflow only the visible rows live at 120Hz.
                CantripAdaptiveTranscriptStack(
                    spacing: ChatTranscriptLayout.rowSpacing,
                    padding: EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16),
                    maxContentWidth: maxContentWidth,
                    state: layoutState,
                    content: content
                )
                if sendStage.spacerHeight > 0 {
                    Color.clear
                        .frame(height: sendStage.spacerHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                Color.clear
                    .frame(height: 1)
                    .id(Self.endID)
            }
        }
        .onAppear {
            layoutState.onOffscreenHeightDelta = { delta in
                guard !followsBottom, !userIsScrolling, scrollPhase == .idle, !prependAnchorState.isRestoring else { return }
                let rawTargetY = layoutState.visibleRect.minY + layoutState.topInset + delta
                let maxTargetY = tracker.latestMetrics?.bottomScrollTargetY ?? 0
                let clamped = maxTargetY > 0 ? min(max(0, rawTargetY), maxTargetY) : max(0, rawTargetY)
                layoutState.visibleRect.origin.y = clamped - layoutState.topInset
                var instant = Transaction(animation: nil)
                instant.disablesAnimations = true
                withTransaction(instant) {
                    position.scrollTo(y: clamped)
                }
            }
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(
            sendStage.isHoldingPromptAtTop ? .top : (followsBottom ? .bottom : .top),
            for: .sizeChanges
        )
        .defaultScrollAnchor(.top, for: .alignment)
        .scrollDismissesKeyboard(.interactively)
        .onUpwardHistoryScroll(prependRevision: prependRevision, perform: loadOlder)
        .onScrollGeometryChange(for: FamiliarTranscriptScrollMetrics.self) {
            FamiliarTranscriptScrollMetrics($0)
        } action: { _, metrics in
            let previousOffsetY = tracker.lastOffsetY
            tracker.lastOffsetY = metrics.contentOffsetY
            tracker.latestMetrics = metrics
            let realContentHeight = max(0, metrics.contentHeight - sendStage.spacerHeight - 1)
            let viewportHeight = max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
            let visibleMaxY = metrics.contentOffsetY + metrics.containerHeight
            tracker.lastRealContentHeight = realContentHeight
            tracker.lastViewportHeight = viewportHeight
            layoutState.visibleRect = CGRect(
                x: 0,
                y: metrics.contentOffsetY,
                width: metrics.containerWidth,
                height: metrics.containerHeight
            )
            layoutState.topInset = metrics.topInset

            if let pending = tracker.pendingSendScroll,
               sendStage.isActive, !sendStage.userScrolledAway, !userIsScrolling,
               metrics.contentHeight >= sendStage.baselineContentHeight + sendStage.spacerHeight - 1 {
                tracker.pendingSendScroll = nil
                performSendPromptScroll(proxy, anchor: pending.anchor, animated: pending.animated)
            }

            if userIsScrolling {
                let movedUp = previousOffsetY.map { metrics.contentOffsetY < $0 - 1 } ?? false
                if sendStage.isActive,
                   movedUp || metrics.distanceFromBottom > TranscriptFollowPolicy.upwardDisengageDistance {
                    var nextStage = sendStage
                    nextStage.handleUserScroll(visibleMaxY: visibleMaxY, realContentHeight: realContentHeight)
                    applySendStageWithoutAnimation(nextStage)
                }
                let next = TranscriptFollowPolicy.followsBottomWhileScrolling(
                    currentFollows: followsBottom,
                    previousOffsetY: previousOffsetY,
                    currentOffsetY: metrics.contentOffsetY,
                    distanceFromBottom: metrics.distanceFromBottom
                )
                if next != followsBottom {
                    followsBottom = next
                }
                return
            }

            if sendStage.isActive {
                var nextStage = sendStage
                nextStage.updateLayout(
                    realContentHeight: realContentHeight,
                    viewportHeight: viewportHeight,
                    visibleMaxY: visibleMaxY
                )
                if abs(nextStage.spacerHeight - sendStage.spacerHeight) > 0.5
                    || nextStage.isActive != sendStage.isActive
                    || nextStage.userScrolledAway != sendStage.userScrolledAway {
                    applySendStageWithoutAnimation(nextStage)
                }
            }
        }
        .onScrollPhaseChange { oldPhase, newPhase, context in
            let endedUserScroll = newPhase == .idle
                && (oldPhase == .tracking
                    || oldPhase == .interacting
                    || oldPhase == .decelerating)
            userIsScrolling = newPhase == .tracking
                || newPhase == .interacting
                || newPhase == .decelerating
            if userIsScrolling {
                tracker.userInteracted = true
                if tracker.pendingSendScroll != nil {
                    tracker.pendingSendScroll = nil
                    tracker.sendScrollGeneration += 1
                }
            }
            scrollPhase = newPhase

            let metrics = FamiliarTranscriptScrollMetrics(context.geometry)
            tracker.latestMetrics = metrics

            if newPhase == .idle, hasPrependAnchor,
               let target = prependAnchorState.target(
                   previous: HistoryScrollGeometry(context.geometry, prependRevision: prependRevision),
                   current: HistoryScrollGeometry(context.geometry, prependRevision: prependRevision),
                   userIsScrolling: false
               ) {
                position.scrollTo(y: target)
            }

            if endedUserScroll {
                if sendStage.userScrolledAway {
                    let realHeight = max(0, metrics.contentHeight - sendStage.spacerHeight - 1)
                    let viewportHeight = max(0, metrics.containerHeight - metrics.topInset - metrics.bottomInset)
                    var nextStage = sendStage
                    nextStage.updateLayout(
                        realContentHeight: realHeight,
                        viewportHeight: viewportHeight,
                        visibleMaxY: metrics.contentOffsetY + metrics.containerHeight
                    )
                    if nextStage != sendStage {
                        applySendStageWithoutAnimation(nextStage)
                    }
                }
                followsBottom = TranscriptFollowPolicy.followsBottomAfterScrollEnded(
                    currentFollows: followsBottom,
                    distanceFromBottom: metrics.distanceFromBottom
                )
            }

            if newPhase == .idle, !sendStage.isHoldingPromptAtTop,
               FamiliarTranscriptScrollPolicy.actionOnScrollIdle(
                   metrics: metrics,
                   followsBottom: followsBottom,
                   endedUserScroll: endedUserScroll,
                   isRestoringPrepend: prependAnchorState.isRestoring
               ) == .anchorToBottom {
                toLatest(proxy, metrics: metrics)
            }
        }
        .onScrollGeometryChange(for: FamiliarTranscriptLayoutSample.self) {
            FamiliarTranscriptLayoutSample($0)
        } action: { _, sample in
            tracker.latestMetrics = sample.metrics
            guard widthFreeze?.isFrozen != true, !sendStage.isHoldingPromptAtTop else { return }
            if FamiliarTranscriptScrollPolicy.actionOnLayoutChange(
                metrics: sample.metrics,
                followsBottom: followsBottom,
                userIsScrolling: userIsScrolling,
                isRestoringPrepend: prependAnchorState.isRestoring
            ) == .anchorToBottom {
                followToLatest(proxy, metrics: sample.metrics)
            }
        }
        .onScrollGeometryChange(for: HistoryScrollGeometry.self) { geometry in
            HistoryScrollGeometry(geometry, prependRevision: prependRevision)
        } action: { previous, current in
            guard hasPrependAnchor,
                  let target = prependAnchorState.target(
                      previous: previous,
                      current: current,
                      userIsScrolling: scrollPhase.isFingerDriven,
                      momentum: scrollPhase.isMomentum
                  ) else { return }
            followsBottom = false
            position.scrollTo(y: target)
        }
        .onChange(of: scrollRequest) { _, _ in
            scrollToLatest(proxy)
        }
        .onChange(of: sendPromptNonce) { _, _ in
            beginSendPromptTransition(proxy)
        }
        .onChange(of: scrollToMessageNonce) { _, _ in
            guard let target = scrollToMessageID else { return }
            applySendStageWithoutAnimation(TranscriptSendStageState())
            followsBottom = false
            if reduceMotion {
                proxy.scrollTo(target, anchor: .center)
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .onChange(of: settleIfFollowingRequest) { _, _ in
            guard !sendStage.isHoldingPromptAtTop else { return }
            if canFollow {
                followToLatest(proxy, metrics: tracker.latestMetrics)
            } else if !userIsScrolling, !prependAnchorState.isRestoring,
                      let metrics = tracker.latestMetrics, metrics.isOverscrolledPastBottom {
                toLatest(proxy, metrics: metrics)
            }
        }
        .task {
            // Re-check a few times as cold-launch transcripts, UITextViews, and cards finish layout
            // without ever disturbing a user who has already scrolled up.
            for delay in [150, 400, 900] {
                guard (try? await Task.sleep(for: .milliseconds(delay))) != nil else { return }
                guard canFollow, !sendStage.isActive, !tracker.userInteracted,
                      let metrics = tracker.latestMetrics, metrics.needsBottomCorrection else { continue }
                toLatest(proxy, metrics: metrics)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !followsBottom {
                Button {
                    scrollToLatest(proxy)
                } label: {
                    Label("Latest", systemImage: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .padding(14)
                .accessibilityLabel("Scroll to latest message")
                .accessibilityIdentifier("familiar.chat.latest")
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(.easeOut(duration: 0.16), value: followsBottom)
    }

    private var canFollow: Bool {
        followsBottom && !userIsScrolling && !prependAnchorState.isRestoring
    }

    private func applySendStageWithoutAnimation(_ next: TranscriptSendStageState) {
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            sendStage = next
        }
    }

    private func beginSendPromptTransition(_ proxy: ScrollViewProxy) {
        followsBottom = true
        tracker.userInteracted = true
        tracker.generation += 1
        tracker.sendScrollGeneration += 1

        var nextStage = TranscriptSendStageState()
        nextStage.beginSend(
            priorRealContentHeight: tracker.lastRealContentHeight,
            viewportHeight: tracker.lastViewportHeight,
            wasEmpty: sendPromptWasEmpty,
            anchorID: sendPromptAnchorID
        )
        applySendStageWithoutAnimation(nextStage)

        let generation = tracker.sendScrollGeneration
        let anchor = sendPromptAnchorID
        let shouldAnimate = !reduceMotion
        tracker.pendingSendScroll = (generation: generation, anchor: anchor, animated: shouldAnimate)

        Task { @MainActor in
            await Task.yield()
            guard generation == tracker.sendScrollGeneration,
                  let pending = tracker.pendingSendScroll,
                  pending.generation == generation,
                  !userIsScrolling, !sendStage.userScrolledAway else { return }
            if sendStage.spacerHeight == 0 {
                tracker.pendingSendScroll = nil
                performSendPromptScroll(proxy, anchor: pending.anchor, animated: pending.animated)
            }
        }
    }

    private func performSendPromptScroll(
        _ proxy: ScrollViewProxy,
        anchor: AnyHashable?,
        animated: Bool
    ) {
        let perform = {
            if let anchor {
                proxy.scrollTo(anchor, anchor: .top)
            } else {
                let targetY = max(0, sendStage.baselineContentHeight - TranscriptSendStagePolicy.topMargin)
                position.scrollTo(y: targetY)
            }
        }
        if let animation = TranscriptSendStagePolicy.scrollAnimation(reduceMotion: !animated) {
            withAnimation(animation) {
                perform()
            }
        } else {
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                perform()
            }
        }
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy) {
        tracker.pendingSendScroll = nil
        tracker.sendScrollGeneration += 1
        if sendStage.isActive || sendStage.spacerHeight > 0 {
            applySendStageWithoutAnimation(TranscriptSendStageState())
        }
        followsBottom = true
        followToLatest(proxy, metrics: tracker.latestMetrics)
    }

    private func toLatest(_ proxy: ScrollViewProxy, metrics: FamiliarTranscriptScrollMetrics? = nil) {
        let resolved = metrics ?? tracker.latestMetrics
        if let resolved, resolved.fitsInViewport {
            if resolved.isOverscrolledPastBottom {
                position.scrollTo(edge: .top)
            }
            return
        }
        // When `position.edge` already reads `.bottom`, `position.scrollTo(edge: .bottom)` can
        // coalesce as a no-op; `proxy.scrollTo` on the measured end sentinel always moves cleanly.
        if position.edge == .bottom {
            proxy.scrollTo(Self.endID, anchor: .bottom)
        } else {
            position.scrollTo(edge: .bottom)
        }
    }

    /// Re-applies anchoring briefly after layout transitions (tab switch, keyboard dismiss,
    /// Duo fold/unfold, or late-measuring Markdown/cards) in case an in-flight scroll was dropped.
    private func followToLatest(_ proxy: ScrollViewProxy, metrics: FamiliarTranscriptScrollMetrics? = nil) {
        toLatest(proxy, metrics: metrics)
        tracker.generation += 1
        let generation = tracker.generation
        Task { @MainActor in
            for delay in [80, 200, 450] {
                guard (try? await Task.sleep(for: .milliseconds(delay))) != nil,
                      generation == tracker.generation,
                      !userIsScrolling,
                      !sendStage.isHoldingPromptAtTop,
                      !prependAnchorState.isRestoring,
                      let current = tracker.latestMetrics else { return }
                let shouldCorrect = (followsBottom && current.needsBottomCorrection) || current.isOverscrolledPastBottom
                guard shouldCorrect else { return }
                toLatest(proxy, metrics: current)
            }
        }
    }
}

/// Mutable scroll bookkeeping kept outside `@State` so per-frame geometry updates don't re-render the transcript.
@MainActor
private final class FamiliarTranscriptFollowTracker {
    var latestMetrics: FamiliarTranscriptScrollMetrics?
    var lastOffsetY: CGFloat?
    var lastRealContentHeight: CGFloat = 0
    var lastViewportHeight: CGFloat = 0
    var userInteracted = false
    var generation = 0
    var sendScrollGeneration = 0
    var pendingSendScroll: (generation: Int, anchor: AnyHashable?, animated: Bool)?
}
