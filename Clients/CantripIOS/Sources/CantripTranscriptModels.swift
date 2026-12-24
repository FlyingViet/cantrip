import SwiftUI

// MARK: - Cross-Platform Transcript Row, Prefetch Policy, Height Cache & Prepend Math

/// Type-erased `Equatable` render key so `CantripTranscriptRow` compares exact SwiftUI model state
/// (cards, images, replies, automated notices, equal-length tool outputs, Familiar Spaces, etc.)
/// without ever dropping a visible cell update due to partial manual hashing.
struct CantripTranscriptRenderKey: Equatable {
    private let value: Any
    private let equals: (Any) -> Bool

    init<T: Equatable>(_ value: T) {
        self.value = value
        self.equals = { other in
            guard let rhs = other as? T else { return false }
            return value == rhs
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.equals(rhs.value)
    }
}

/// Complete Equatable render key for Cantrip `ChatView` turns.
struct CantripTurnRowRenderKey: Equatable {
    let turn: ChatTurn
    let remoteMessage: CantripRemoteMessage?
    let foldedConsultations: [CantripRemoteHandoffResult]
    let threadLine: CantripThreadLine?
    let isActivityInspected: Bool
    let isReasoningInspected: Bool
    let isLatestBrowserReply: Bool
    let canReply: Bool
    let canInspectPage: Bool
    let threadReplyCount: Int
}

/// Complete Equatable render key for Familiar `FamiliarChatView` messages.
struct CantripFamiliarRowRenderKey: Equatable {
    let message: CantripRemoteMessage
    let isLive: Bool
    let threadLine: CantripThreadLine?
    let canReply: Bool
    let canPinToDuoPane: Bool
    let spaces: [CantripSpaceSummary]
}

/// Lightweight, lazily-rendered row descriptor for `CantripTranscriptCollectionView`.
/// Off-screen rows never instantiate their SwiftUI view trees until `UICollectionView` dequeues
/// them, giving true cell virtualization while keeping exact Equatable diffing for live updates.
struct CantripTranscriptRow: Identifiable {
    let id: AnyHashable
    let revision: Int
    let renderKey: CantripTranscriptRenderKey?
    let estimatedHeight: CGFloat
    let isChrome: Bool
    let makeView: () -> AnyView

    init<V: View>(
        id: AnyHashable,
        revision: Int,
        renderKey: CantripTranscriptRenderKey? = nil,
        estimatedHeight: CGFloat = 88,
        isChrome: Bool = false,
        @ViewBuilder content: @escaping () -> V
    ) {
        self.id = id
        self.revision = revision
        self.renderKey = renderKey
        self.estimatedHeight = max(24, estimatedHeight)
        self.isChrome = isChrome
        self.makeView = { AnyView(content()) }
    }

    func hasSameContent(as other: CantripTranscriptRow) -> Bool {
        guard id == other.id else { return false }
        if let lhs = renderKey, let rhs = other.renderKey {
            return lhs == rhs
        }
        return revision == other.revision
    }

    static func estimateHeight(forTurn turn: ChatTurn, remoteMessage: CantripRemoteMessage?) -> CGFloat {
        if turn.role == .freshStart { return 44 }
        if remoteMessage?.childResult != nil { return 180 }
        if remoteMessage?.actionCard != nil || remoteMessage?.museRequest != nil { return 170 }
        if remoteMessage?.handoffResult != nil { return 120 }
        let charCount = turn.text.count
        let newlineCount = turn.text.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        if turn.role == .user {
            let lines = max(1, min(14, (charCount / 36) + newlineCount + 1))
            let imageBonus: CGFloat = (turn.images?.isEmpty == false) ? 180 : 0
            return CGFloat(lines) * 21 + 40 + imageBonus
        }
        let lines = max(1, min(28, (charCount / 46) + newlineCount + 1))
        var height = CGFloat(lines) * 21 + 56
        if let cards = remoteMessage?.cards ?? turn.cards, !cards.isEmpty { height += 140 }
        if remoteMessage?.weatherCard != nil || remoteMessage?.placeCard != nil { height += 180 }
        if remoteMessage?.checkpoint != nil { height += 44 }
        if let activities = remoteMessage?.activities, !activities.isEmpty { height += 52 }
        else if let reasoning = remoteMessage?.reasoning, !reasoning.isEmpty { height += 52 }
        return min(820, max(64, height))
    }

    static func estimateHeight(forMessage message: CantripRemoteMessage) -> CGFloat {
        if message.isFreshStart { return 44 }
        let text = message.presentedText
        let charCount = text.count
        let newlineCount = text.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        if message.role == "user" {
            let lines = max(1, min(14, (charCount / 36) + newlineCount + 1))
            let imageBonus: CGFloat = (message.images?.isEmpty == false) ? 180 : 0
            return CGFloat(lines) * 21 + 40 + imageBonus
        }
        let lines = max(1, min(28, (charCount / 46) + newlineCount + 1))
        var height = CGFloat(lines) * 21 + 56
        if let cards = message.cards, !cards.isEmpty { height += 140 }
        if message.weatherCard != nil || message.placeCard != nil { height += 180 }
        return min(820, max(64, height))
    }

    static func revision(
        forTurn turn: ChatTurn,
        remoteMessage: CantripRemoteMessage?,
        foldedConsultations: [CantripRemoteHandoffResult],
        threadLine: CantripThreadLine?,
        isActivityInspected: Bool,
        isReasoningInspected: Bool,
        isLatestBrowserReply: Bool,
        canReply: Bool,
        canInspectPage: Bool,
        threadReplyCount: Int
    ) -> Int {
        var h = Hasher()
        h.combine(turn.id)
        h.combine(turn.text)
        h.combine(turn.streaming)
        h.combine(turn.error)
        h.combine(turn.thinking)
        h.combine(turn.author)
        h.combine(turn.tools.count)
        for tool in turn.tools {
            h.combine(tool.id)
            h.combine(tool.done)
            h.combine(tool.output?.count ?? -1)
        }
        h.combine(turn.actions.count)
        h.combine(turn.approval?.command)
        h.combine(turn.approval?.choices)
        h.combine(turn.images?.count ?? 0)
        h.combine(isActivityInspected)
        h.combine(isReasoningInspected)
        h.combine(isLatestBrowserReply)
        h.combine(canReply)
        h.combine(canInspectPage)
        h.combine(threadReplyCount)
        switch threadLine {
        case .none: h.combine(0)
        case .start: h.combine(1)
        case .through: h.combine(2)
        case .end: h.combine(3)
        }
        h.combine(foldedConsultations.count)
        for c in foldedConsultations {
            h.combine(c.delegationID)
            h.combine(c.state.rawValue)
            h.combine(c.summary.count)
            h.combine(c.updatedAt)
        }
        if let m = remoteMessage {
            hashRemoteMessage(m, into: &h)
        }
        return h.finalize()
    }

    static func revision(
        forFamiliarMessage message: CantripRemoteMessage,
        isLive: Bool,
        threadLine: CantripThreadLine?,
        canReply: Bool,
        canPinToDuoPane: Bool,
        spacesCount: Int
    ) -> Int {
        var h = Hasher()
        h.combine(isLive)
        h.combine(canReply)
        h.combine(canPinToDuoPane)
        h.combine(spacesCount)
        switch threadLine {
        case .none: h.combine(0)
        case .start: h.combine(1)
        case .through: h.combine(2)
        case .end: h.combine(3)
        }
        hashRemoteMessage(message, into: &h)
        return h.finalize()
    }

    private static func hashRemoteMessage(_ m: CantripRemoteMessage, into h: inout Hasher) {
        h.combine(m.turnEnd?.reason)
        h.combine(m.turnEnd?.label)
        h.combine(m.id)
        h.combine(m.role)
        h.combine(m.presentedText)
        h.combine(m.thinking)
        h.combine(m.isPreview)
        h.combine(m.reasoningBytes)
        h.combine(m.completedAt)
        h.combine(m.work?.notes)
        h.combine(m.work?.noteBlocks)
        h.combine(m.work?.steps)
        h.combine(m.work?.hasAnswer)
        h.combine(m.reasoning?.count ?? 0)
        if let lastR = m.reasoning?.last {
            h.combine(lastR.number)
            h.combine(lastR.title)
            h.combine(lastR.text.count)
        }
        h.combine(m.activities.count)
        for act in m.activities {
            h.combine(act.id)
            h.combine(act.state)
            h.combine(act.title)
            h.combine(act.detailBytes)
            h.combine(act.output?.count ?? -1)
        }
        h.combine(m.activityTimeline?.count ?? 0)
        if let tl = m.activityTimeline {
            for ev in tl {
                h.combine(ev.id)
                h.combine(ev.state)
                h.combine(ev.title)
                h.combine(ev.detail?.count ?? -1)
                h.combine(ev.logText?.count ?? -1)
                h.combine(ev.detailBytes)
                h.combine(ev.finishedAt)
            }
        }
        h.combine(m.builds?.count ?? 0)
        if let builds = m.builds {
            for b in builds {
                h.combine(b.id)
                h.combine(b.state)
                h.combine(b.finishedAt)
            }
        }
        h.combine(m.subagents?.count ?? 0)
        if let subs = m.subagents {
            for s in subs {
                h.combine(s.id)
                h.combine(s.status.isLive)
                h.combine(s.status == .completed)
                h.combine(s.status == .failed)
                h.combine(s.steps)
                h.combine(s.summary)
            }
        }
        h.combine(m.cards?.count ?? 0)
        h.combine(m.inlineCanvases?.count ?? 0)
        h.combine(m.apps?.count ?? 0)
        h.combine(m.delegations?.count ?? 0)
        h.combine(m.childResult?.id)
        h.combine(m.childResult?.state.rawValue)
        h.combine(m.childResult?.statusLine)
        h.combine(m.childResult?.summary)
        h.combine(m.handoffResult?.delegationID)
        h.combine(m.handoffResult?.state.rawValue)
        h.combine(m.handoffResult?.updatedAt)
        h.combine(m.actionCard?.id)
        h.combine(m.actionCard?.state)
        h.combine(m.actionCard?.revision)
        h.combine(m.actionCard?.confirmation)
        h.combine(m.museRequest?.id)
        h.combine(m.checkpoint?.checkpointID)
        h.combine(m.checkpoint?.kind)
        h.combine(m.checkpoint?.fileCount)
        h.combine(m.checkpoint?.additions)
        h.combine(m.checkpoint?.deletions)
        h.combine(m.privacy?.kind)
        h.combine(m.promptUsage != nil)
        h.combine(m.weatherCard?.place)
        h.combine(m.placeCard?.places.count)
        h.combine(m.linkPreviews?.count ?? 0)
    }
}

enum CantripTranscriptLatestButtonStyle {
    case cantrip
    case familiar
}

/// Pure bottom-follow and "Latest" button state machine for `CantripTranscriptCollectionView`.
/// Disengages immediately on any genuine upward scroll above the bottom stop (so live streaming
/// never fights the reader's finger), ignores bottom rubber-band overscroll rebounds, and
/// reliably re-engages bottom-follow when the reader scrolls back down to the latest message.
struct CantripTranscriptBottomFollowState: Equatable {
    enum Direction: Equatable {
        case none
        case up
        case down
    }

    static let movementDeadband: CGFloat = 0.5
    static let bottomEdgeTolerance: CGFloat = 2.0
    static let liveDownwardReengageDistance: CGFloat = 24.0
    static let settledReengageDistance: CGFloat = 36.0
    static let farFromBottomDistance: CGFloat = 72.0

    var followsBottom: Bool = true
    var lastUserDirection: Direction = .none

    mutating func beginUserDrag() {
        lastUserDirection = .none
    }

    mutating func handleScrollTick(
        previousOffsetY: CGFloat,
        currentOffsetY: CGFloat,
        minOffsetY: CGFloat,
        maxOffsetY: CGFloat,
        isUserActive: Bool
    ) -> Bool {
        let contentFits = (maxOffsetY - minOffsetY) <= 1.0
        if contentFits {
            lastUserDirection = .none
            followsBottom = true
            return false
        }
        guard isUserActive else { return false }

        let distBottom = max(0, maxOffsetY - currentOffsetY)
        let isAtOrPastBottom = currentOffsetY >= maxOffsetY - 1.0
        let isReboundingFromBottomOverscroll = previousOffsetY > maxOffsetY + Self.movementDeadband
            && currentOffsetY >= maxOffsetY - Self.bottomEdgeTolerance

        // Genuine upward movement above the bottom resting stop disengages auto-follow immediately.
        let movedUp = currentOffsetY < previousOffsetY - Self.movementDeadband
            && !isAtOrPastBottom
            && !isReboundingFromBottomOverscroll
        if movedUp {
            lastUserDirection = .up
            followsBottom = false
            return true
        }

        // Downward movement, reaching the bottom stop, or rebounding from bottom rubber-band
        // overscroll counts as downward/bottom-bound intent and clears any earlier upward latch.
        let movedDownOrAtBottom = currentOffsetY > previousOffsetY + Self.movementDeadband
            || isAtOrPastBottom
            || isReboundingFromBottomOverscroll
        if movedDownOrAtBottom {
            lastUserDirection = .down
            if distBottom <= Self.liveDownwardReengageDistance || isAtOrPastBottom {
                followsBottom = true
            } else if distBottom >= Self.farFromBottomDistance {
                followsBottom = false
            }
            return false
        }

        if distBottom >= Self.farFromBottomDistance {
            followsBottom = false
        }
        return false
    }

    mutating func finishUserScroll(
        currentOffsetY: CGFloat,
        minOffsetY: CGFloat,
        maxOffsetY: CGFloat
    ) {
        let endedDirection = lastUserDirection
        lastUserDirection = .none
        let contentFits = (maxOffsetY - minOffsetY) <= 1.0
        if contentFits {
            followsBottom = true
            return
        }
        let distBottom = max(0, maxOffsetY - currentOffsetY)
        if distBottom <= Self.bottomEdgeTolerance {
            followsBottom = true
        } else if endedDirection == .up {
            followsBottom = false
        } else {
            followsBottom = distBottom <= Self.settledReengageDistance
        }
    }
}

/// Early upward history prefetch policy (~2.5–3x viewport height) so older pages download and
/// pre-parse off the main thread long before the reader approaches the top edge.
enum CantripTranscriptPrefetchPolicy {
    static let viewportMultiplier: CGFloat = 2.75
    static let minimumPrefetchDistance: CGFloat = 1_200

    static func prefetchDistance(visibleHeight: CGFloat) -> CGFloat {
        let safeHeight = visibleHeight.isFinite && visibleHeight > 0 ? visibleHeight : 0
        return max(minimumPrefetchDistance, safeHeight * viewportMultiplier)
    }

    static func isReadingHistory(
        was: Bool,
        previousOffsetY: CGFloat,
        currentOffsetY: CGFloat,
        topInset: CGFloat,
        distanceFromBottom: CGFloat,
        userDriven: Bool
    ) -> Bool {
        if userDriven {
            // Rebounding back from bottom rubber-band overscroll is not scrolling up into history.
            if currentOffsetY < previousOffsetY - 0.5, distanceFromBottom > 1.0 { return true }
            // Springing back from the top rubber-band bounce is not a downward scroll.
            if currentOffsetY > previousOffsetY + 0.5, previousOffsetY >= -topInset {
                return false
            }
            return was
        }
        return was && distanceFromBottom >= TranscriptFollowPolicy.farFromBottomDistance
    }

    static func shouldLoad(
        readingHistory: Bool,
        previousOffsetY: CGFloat,
        currentOffsetY: CGFloat,
        topInset: CGFloat,
        visibleHeight: CGFloat,
        userDriven: Bool
    ) -> Bool {
        guard userDriven, readingHistory, abs(currentOffsetY - previousOffsetY) > 0.25 else {
            return false
        }
        let distanceFromTop = currentOffsetY + topInset
        return distanceFromTop <= prefetchDistance(visibleHeight: visibleHeight)
    }

    static func shouldContinueAfterPrepend(
        readingHistory: Bool,
        currentOffsetY: CGFloat,
        topInset: CGFloat,
        visibleHeight: CGFloat
    ) -> Bool {
        guard readingHistory else { return false }
        let distanceFromTop = currentOffsetY + topInset
        return distanceFromTop <= prefetchDistance(visibleHeight: visibleHeight)
    }
}

/// Per-message measured height cache keyed by `(itemID, widthBucket, contentRevision)` with
/// bounded eviction and same-ID fallbacks so streaming ticks and live Duo sidebar slides never
/// revert measured rows back to generic placeholder estimates.
final class CantripTranscriptHeightCache {
    struct ExactKey: Hashable {
        let id: AnyHashable
        let widthBucket: Int
        let revision: Int
    }

    struct WidthKey: Hashable {
        let id: AnyHashable
        let widthBucket: Int
    }

    private var exact: [ExactKey: CGFloat] = [:]
    private var byIDAndWidth: [WidthKey: CGFloat] = [:]
    private var byID: [AnyHashable: CGFloat] = [:]
    private let maxEntries: Int

    init(maxEntries: Int = 2_400) {
        self.maxEntries = max(64, maxEntries)
    }

    static func widthBucket(for width: CGFloat) -> Int {
        guard width.isFinite && width > 0 else { return 0 }
        return Int(width.rounded())
    }

    func store(id: AnyHashable, width: CGFloat, revision: Int, height: CGFloat) {
        guard height.isFinite && height >= 1 else { return }
        let bucket = Self.widthBucket(for: width)
        if exact.count >= maxEntries {
            exact.removeAll(keepingCapacity: true)
            byIDAndWidth.removeAll(keepingCapacity: true)
        }
        exact[ExactKey(id: id, widthBucket: bucket, revision: revision)] = height
        byIDAndWidth[WidthKey(id: id, widthBucket: bucket)] = height
        byID[id] = height
    }

    /// Returns the best cached height for `(id, width, revision)` and whether it was an exact hit.
    func height(for id: AnyHashable, width: CGFloat, revision: Int) -> (height: CGFloat, exact: Bool)? {
        let bucket = Self.widthBucket(for: width)
        if let hit = exact[ExactKey(id: id, widthBucket: bucket, revision: revision)] {
            return (hit, true)
        }
        if let sameWidth = byIDAndWidth[WidthKey(id: id, widthBucket: bucket)] {
            return (sameWidth, false)
        }
        if let anyWidth = byID[id] {
            return (anyWidth, false)
        }
        return nil
    }

    func clear() {
        exact.removeAll(keepingCapacity: false)
        byIDAndWidth.removeAll(keepingCapacity: false)
        byID.removeAll(keepingCapacity: false)
    }
}

/// Pure anchor geometry math used by `CantripTranscriptCollectionView` for zero-jump prepends
/// and off-screen above-viewport cell self-sizing compensation.
enum CantripTranscriptPrependMath {
    /// Picks the top-most visible non-chrome item intersecting `visibleTopY` (falling back to the
    /// top-most visible item if only chrome rows are visible).
    static func firstVisibleAnchorIndex(
        frames: [CGRect],
        isChrome: [Bool],
        visibleTopY: CGFloat
    ) -> Int? {
        let count = min(frames.count, isChrome.count)
        guard count > 0 else { return nil }
        var fallback: Int?
        for i in 0..<count {
            if frames[i].maxY > visibleTopY + 1 {
                if !isChrome[i] { return i }
                if fallback == nil { fallback = i }
            }
        }
        return fallback ?? (count - 1)
    }

    /// Computes the exact new `contentOffset.y` that keeps the anchored message at the exact same
    /// screen-relative Y coordinate (`anchorVisualY = oldFrame.minY - oldOffsetY`) after a prepend.
    static func anchoredOffsetY(
        anchorVisualY: CGFloat,
        newAnchorMinY: CGFloat,
        minOffsetY: CGFloat,
        maxOffsetY: CGFloat
    ) -> CGFloat {
        let raw = newAnchorMinY - anchorVisualY
        let upper = max(minOffsetY, maxOffsetY)
        return min(max(minOffsetY, raw), upper)
    }
}

/// Pure offset-compensation policy for self-sizing cell height changes in
/// `CantripTranscriptCollectionView`.
///
/// Guarantees:
/// - Cells strictly above the viewport always compensate so visible content stays pixel-locked.
/// - Cold/unmeasured cells entering from the top while scrolling upward grow/shrink upward into
///   above-viewport space (regardless of cell height) so already-visible messages below never snap
///   downward or bounce back and forth.
/// - Live streaming tail cells (`!hasMeasuredContentBelow`) always expand downward with `0 pt`
///   viewport shift whenever the user is touching, scrolling, or reading history.
enum CantripTranscriptSelfSizingPolicy {
    static func clampOffsetAdjustment(
        _ delta: CGFloat,
        currentOffsetY: CGFloat,
        minOffsetY: CGFloat
    ) -> CGFloat {
        guard delta.isFinite, currentOffsetY.isFinite, minOffsetY.isFinite else { return 0 }
        let targetY = currentOffsetY + delta
        if targetY < minOffsetY {
            return minOffsetY - currentOffsetY
        }
        return delta
    }

    static func offsetAdjustment(
        oldFrame: CGRect,
        heightDelta: CGFloat,
        currentOffsetY: CGFloat,
        minOffsetY: CGFloat,
        maxOffsetYAfterResize: CGFloat,
        visibleTopY: CGFloat,
        isUserActivelyScrolling: Bool,
        followsBottom: Bool,
        isHoldingPromptAtTop: Bool,
        isScrollingUpward: Bool,
        wasAlreadyMeasured: Bool,
        hasMeasuredContentBelow: Bool
    ) -> CGFloat {
        guard heightDelta.isFinite, abs(heightDelta) > 0.5 else { return 0 }

        // 1. Cells strictly above the visible viewport always compensate so on-screen text never shifts.
        if oldFrame.maxY <= visibleTopY + 1.0 {
            return clampOffsetAdjustment(heightDelta, currentOffsetY: currentOffsetY, minOffsetY: minOffsetY)
        }

        // 2. While the user is touching, dragging, or decelerating, NEVER auto-pin to bottom.
        //    When scrolling upward into unmeasured history cells above already-measured rows,
        //    absorb their height delta upward so messages under the reader's finger stay locked.
        if isUserActivelyScrolling {
            let shouldAnchorBottomEdge = isScrollingUpward
                && hasMeasuredContentBelow
                && (!wasAlreadyMeasured || oldFrame.minY < visibleTopY)
            if shouldAnchorBottomEdge {
                return clampOffsetAdjustment(heightDelta, currentOffsetY: currentOffsetY, minOffsetY: minOffsetY)
            }
            return 0
        }

        // 3. Gemini-style send stage holds the prompt near the top while reply grows downward.
        if isHoldingPromptAtTop {
            return 0
        }

        // 4. Idle and pinned to bottom: keep the latest message resting cleanly at the bottom edge.
        if followsBottom {
            let clampedTarget = max(minOffsetY, maxOffsetYAfterResize)
            return clampedTarget - currentOffsetY
        }

        // 5. Parked scrolled up reading history: compensate newly measured top-straddling cells
        //    above already-measured content so late async layout settles upward without shoving
        //    visible text down; streaming tail cells (`!hasMeasuredContentBelow`) still grow downward.
        if !wasAlreadyMeasured && hasMeasuredContentBelow && oldFrame.minY < visibleTopY {
            return clampOffsetAdjustment(heightDelta, currentOffsetY: currentOffsetY, minOffsetY: minOffsetY)
        }
        return 0
    }
}

