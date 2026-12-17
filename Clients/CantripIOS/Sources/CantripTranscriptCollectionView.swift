import Observation
import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - iOS Native UIKit UICollectionView Implementation

#if os(iOS)

/// Snapshot of custom SwiftUI environment values bridged across the `UIViewRepresentable` ->
/// `UIHostingConfiguration` boundary into every virtualized transcript cell.
struct CantripTranscriptEnvironmentSnapshot {
    let stepDetails: (@MainActor (CantripRemoteStepRef) async throws -> CantripRemoteActivity)?
    let proseMaxWidth: CGFloat?
    let mentionLinks: CantripMentionLinks?
    let widthFreeze: CantripTranscriptWidthFreeze?
    let workNotesExpanded: Bool
    let automatedNoticesExpanded: Bool
    let cardActions: CantripCardActionContext?
    let hostMascot: CantripHostMascotStore?
    let privateMascot: CantripPrivateMascot?
    let privateMascotError: String?
    let duoTopBar: Bool
    let duoBottomSafeInset: CGFloat
    let duoSpaceLeadingInset: CGFloat
    let duoSpaceTrailingInset: CGFloat
    let displayTraits: ChatDisplayTraits
    let openURL: OpenURLAction
    let colorScheme: ColorScheme
    let dynamicTypeSize: DynamicTypeSize
    let reduceMotion: Bool

    init(from env: EnvironmentValues) {
        stepDetails = env.cantripStepDetails
        proseMaxWidth = env.cantripProseMaxWidth
        mentionLinks = env.cantripMentionLinks
        widthFreeze = env.cantripTranscriptWidthFreeze
        workNotesExpanded = env.cantripWorkNotesExpanded
        automatedNoticesExpanded = env.cantripAutomatedNoticesExpanded
        cardActions = env.cantripCardActions
        hostMascot = env.cantripHostMascot
        privateMascot = env.cantripPrivateMascot
        privateMascotError = env.cantripPrivateMascotError
        duoTopBar = env.cantripDuoTopBar
        duoBottomSafeInset = env.cantripDuoBottomSafeInset
        duoSpaceLeadingInset = env.cantripDuoSpaceLeadingInset
        duoSpaceTrailingInset = env.cantripDuoSpaceTrailingInset
        displayTraits = env.chatDisplayTraits
        openURL = env.openURL
        colorScheme = env.colorScheme
        dynamicTypeSize = env.dynamicTypeSize
        reduceMotion = env.accessibilityReduceMotion
    }

    var visualSignature: Int {
        var hasher = Hasher()
        hasher.combine(proseMaxWidth)
        hasher.combine(workNotesExpanded)
        hasher.combine(automatedNoticesExpanded)
        hasher.combine(duoTopBar)
        hasher.combine(duoBottomSafeInset)
        hasher.combine(duoSpaceLeadingInset)
        hasher.combine(duoSpaceTrailingInset)
        hasher.combine(displayTraits.hasVerticalBar)
        hasher.combine(displayTraits.isLandscape)
        hasher.combine(displayTraits.isFolded)
        hasher.combine(displayTraits.allowsSidebarLayout)
        hasher.combine(displayTraits.isHingeOpen)
        hasher.combine(colorScheme == .dark)
        hasher.combine(dynamicTypeSize)
        hasher.combine(reduceMotion)
        hasher.combine(privateMascotError)
        hasher.combine(stepDetails != nil)
        hasher.combine(mentionLinks?.openable)
        hasher.combine(cardActions != nil)
        return hasher.finalize()
    }
}

private struct CantripTranscriptEnvironmentBridge: ViewModifier {
    let snapshot: CantripTranscriptEnvironmentSnapshot

    func body(content: Content) -> some View {
        content
            .environment(\.cantripStepDetails, snapshot.stepDetails)
            .environment(\.cantripProseMaxWidth, snapshot.proseMaxWidth)
            .environment(\.cantripMentionLinks, snapshot.mentionLinks)
            .environment(\.cantripTranscriptWidthFreeze, snapshot.widthFreeze)
            .environment(\.cantripWorkNotesExpanded, snapshot.workNotesExpanded)
            .environment(\.cantripAutomatedNoticesExpanded, snapshot.automatedNoticesExpanded)
            .environment(\.cantripCardActions, snapshot.cardActions)
            .environment(\.cantripHostMascot, snapshot.hostMascot)
            .environment(\.cantripPrivateMascot, snapshot.privateMascot)
            .environment(\.cantripPrivateMascotError, snapshot.privateMascotError)
            .environment(\.cantripDuoTopBar, snapshot.duoTopBar)
            .environment(\.cantripDuoBottomSafeInset, snapshot.duoBottomSafeInset)
            .environment(\.cantripDuoSpaceLeadingInset, snapshot.duoSpaceLeadingInset)
            .environment(\.cantripDuoSpaceTrailingInset, snapshot.duoSpaceTrailingInset)
            .environment(\.chatDisplayTraits, snapshot.displayTraits)
            .environment(\.openURL, snapshot.openURL)
            .environment(\.colorScheme, snapshot.colorScheme)
            .environment(\.dynamicTypeSize, snapshot.dynamicTypeSize)
    }
}

@MainActor
@Observable
private final class CantripTranscriptCellBox {
    var itemID: AnyHashable = AnyHashable("__empty__")
    var revision: Int = 0
    var envSignature: Int = 0
    var env: CantripTranscriptEnvironmentSnapshot?
    var content: AnyView = AnyView(EmptyView())

    func update(
        itemID: AnyHashable,
        revision: Int,
        envSignature: Int,
        env: CantripTranscriptEnvironmentSnapshot,
        content: AnyView
    ) {
        self.itemID = itemID
        self.revision = revision
        self.envSignature = envSignature
        self.env = env
        self.content = content
    }
}

private struct CantripTranscriptCellHostView: View {
    let box: CantripTranscriptCellBox

    var body: some View {
        Group {
            if let env = box.env {
                box.content
                    .modifier(CantripTranscriptEnvironmentBridge(snapshot: env))
            } else {
                box.content
            }
        }
        // Keeps SwiftUI @State (e.g. expanded Reasoning & Steps) alive across in-place streaming
        // updates for the same message while resetting state cleanly when the UIKit cell recycles.
        .id(box.itemID)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

final class CantripTranscriptHostingCell: UICollectionViewCell {
    static let reuseIdentifier = "CantripTranscriptHostingCell"

    private let box = CantripTranscriptCellBox()
    private var boundItemID: AnyHashable?
    private var boundEffectiveRevision: Int?
    private var boundEnvSignature: Int?
    private var boundExactCachedHeight: CGFloat?
    private var boundExactCachedWidth: CGFloat?
    private var needsLayoutBeforeMeasure = true

    func bind(
        row: CantripTranscriptRow,
        effectiveRevision: Int,
        env: CantripTranscriptEnvironmentSnapshot,
        envSignature: Int,
        exactCachedHeight: CGFloat? = nil,
        exactCachedWidth: CGFloat? = nil
    ) {
        let sameItem = boundItemID == row.id
        let sameContent = sameItem
            && boundEffectiveRevision == effectiveRevision
            && boundEnvSignature == envSignature
        boundExactCachedHeight = exactCachedHeight
        boundExactCachedWidth = exactCachedWidth
        if sameContent { return }
        if !sameItem {
            // Assigning another UIHostingConfiguration can reuse the old content view until the
            // next SwiftUI update. Its first fitting pass would then size this row as its predecessor.
            if boundItemID != nil { contentConfiguration = nil }
            needsLayoutBeforeMeasure = true
        }
        boundItemID = row.id
        boundEffectiveRevision = effectiveRevision
        boundEnvSignature = envSignature
        box.update(
            itemID: row.id,
            revision: effectiveRevision,
            envSignature: envSignature,
            env: env,
            content: row.makeView()
        )
        if !sameItem {
            backgroundColor = .clear
            contentView.backgroundColor = .clear
            contentConfiguration = UIHostingConfiguration {
                CantripTranscriptCellHostView(box: box)
            }
            .margins(.all, 0)
            .background(.clear)
        }
    }

    override func invalidateIntrinsicContentSize() {
        boundExactCachedHeight = nil
        boundExactCachedWidth = nil
        super.invalidateIntrinsicContentSize()
    }

    func measureHeight(forWidth targetWidth: CGFloat) -> CGFloat? {
        #if DEBUG
        let _probeStart = CantripSmoothnessProbe.isEnabled ? CACurrentMediaTime() : 0
        defer {
            if _probeStart > 0 {
                CantripSmoothnessProbe.shared.recordPhase("cellMeasure", ms: (CACurrentMediaTime() - _probeStart) * 1000)
            }
        }
        #endif
        let safeWidth = max(1, targetWidth)
        if needsLayoutBeforeMeasure {
            needsLayoutBeforeMeasure = false
            contentView.layoutIfNeeded()
        }
        let fitted = contentView.systemLayoutSizeFitting(
            CGSize(width: safeWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        guard fitted.height.isFinite && fitted.height >= 1 else { return nil }
        return ceil(fitted.height * 2) / 2
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let targetWidth = max(1, layoutAttributes.frame.width)
        let copy = (layoutAttributes.copy() as? UICollectionViewLayoutAttributes) ?? layoutAttributes
        if let cached = boundExactCachedHeight,
           let cachedW = boundExactCachedWidth,
           abs(cachedW - targetWidth) <= 0.5 {
            copy.frame = CGRect(
                x: layoutAttributes.frame.origin.x,
                y: layoutAttributes.frame.origin.y,
                width: targetWidth,
                height: cached
            )
            return copy
        }
        if let measured = measureHeight(forWidth: targetWidth) {
            copy.frame = CGRect(
                x: layoutAttributes.frame.origin.x,
                y: layoutAttributes.frame.origin.y,
                width: targetWidth,
                height: measured
            )
        }
        return copy
    }
}

/// Deterministic, binary-searchable single-column vertical `UICollectionViewLayout` with cached
/// per-message heights, synchronous self-sizing offset compensation (`contentOffsetAdjustment`),
/// and integrated send-stage trailing space.
private final class CantripTranscriptCollectionLayout: UICollectionViewLayout {
    struct ItemMeta {
        let id: AnyHashable
        let revision: Int
        let estimate: CGFloat
        let isChrome: Bool
    }

    var horizontalPadding: CGFloat = 16
    var horizontalMargin: CGFloat = 0
    var verticalPadding: CGFloat = 16
    var maxContentWidth: CGFloat? = nil
    var rowSpacing: CGFloat = ChatTranscriptLayout.rowSpacing
    var sendStageSpacerHeight: CGFloat = 0

    let heightCache = CantripTranscriptHeightCache()

    private(set) var items: [ItemMeta] = []
    private(set) var heights: [CGFloat] = []
    private(set) var frames: [CGRect] = []
    private var measuredIDsAtCurrentWidth: Set<AnyHashable> = []
    private(set) var realContentHeight: CGFloat = 0
    private(set) var totalContentHeight: CGFloat = 0
    private(set) var contentWidth: CGFloat = 0
    private(set) var leadingX: CGFloat = 16
    private(set) var lastBoundsWidth: CGFloat = 0
    var onBeforeWidthReflow: (() -> Void)?

    /// Coordinator hook deciding whether a self-sizing cell height delta requires synchronous
    /// `contentOffsetAdjustment` in the exact same CoreAnimation commit.
    var offsetAdjustmentForPreferredResize: ((
        _ index: Int,
        _ oldFrame: CGRect,
        _ heightDelta: CGFloat,
        _ newRealContentHeight: CGFloat,
        _ wasAlreadyMeasured: Bool
    ) -> CGFloat)?

    /// Coordinator hook notified right before UIKit applies a layout `contentOffsetAdjustment`
    /// so `scrollViewDidScroll` can strip the layout-compensation shift from user-scroll direction.
    var onWillApplyLayoutOffsetAdjustment: ((CGFloat) -> Void)?

    func hasMeasuredNonChromeItem(after index: Int) -> Bool {
        let next = index + 1
        guard next >= 0, next < items.count else { return false }
        for i in next..<items.count where !items[i].isChrome {
            if measuredIDsAtCurrentWidth.contains(items[i].id) {
                return true
            }
        }
        return false
    }

    func applyItems(_ rows: [CantripTranscriptRow], revisions: [Int], boundsWidth: CGFloat) {
        items = zip(rows, revisions).map { row, rev in
            ItemMeta(id: row.id, revision: rev, estimate: row.estimatedHeight, isChrome: row.isChrome)
        }
        recomputeMetrics(forBoundsWidth: boundsWidth)
    }

    /// Updates item revisions in place when item IDs are unchanged (e.g., live SSE streaming
    /// deltas) without discarding already-measured heights or invalidating the whole layout.
    func updateItemRevisionsInPlace(_ rows: [CantripTranscriptRow], revisions: [Int]) {
        guard rows.count == items.count, revisions.count == items.count else { return }
        for i in 0..<rows.count {
            items[i] = ItemMeta(
                id: rows[i].id,
                revision: revisions[i],
                estimate: rows[i].estimatedHeight,
                isChrome: rows[i].isChrome
            )
        }
    }

    func updateGeometryConfig(
        horizontalMargin: CGFloat,
        maxContentWidth: CGFloat?,
        verticalPadding: CGFloat,
        boundsWidth: CGFloat
    ) -> Bool {
        let changed = abs(self.horizontalMargin - horizontalMargin) > 0.5
            || self.maxContentWidth != maxContentWidth
            || abs(self.verticalPadding - verticalPadding) > 0.5
        guard changed else { return false }
        self.horizontalMargin = horizontalMargin
        self.maxContentWidth = maxContentWidth
        self.verticalPadding = verticalPadding
        recomputeMetrics(forBoundsWidth: boundsWidth)
        return true
    }

    func setSendStageSpacerHeight(_ height: CGFloat) {
        let clamped = max(0, height.isFinite ? height : 0)
        guard abs(clamped - sendStageSpacerHeight) > 0.5 else { return }
        sendStageSpacerHeight = clamped
        totalContentHeight = realContentHeight + sendStageSpacerHeight
    }

    func updateMeasuredHeight(_ newHeight: CGFloat, at index: Int) -> CGFloat {
        guard index >= 0 && index < heights.count, newHeight.isFinite && newHeight >= 1 else { return 0 }
        let rounded = ceil(newHeight * 2) / 2
        let oldHeight = heights[index]
        let delta = rounded - oldHeight
        measuredIDsAtCurrentWidth.insert(items[index].id)
        heightCache.store(
            id: items[index].id,
            width: contentWidth,
            revision: items[index].revision,
            height: rounded
        )
        guard abs(delta) > 0.5 else { return 0 }
        heights[index] = rounded
        rebuildFramesFrom(index)
        return delta
    }

    func exactCachedHeight(for id: AnyHashable, revision: Int) -> (height: CGFloat, width: CGFloat)? {
        guard contentWidth > 1,
              let cached = heightCache.height(for: id, width: contentWidth, revision: revision),
              cached.exact else {
            return nil
        }
        return (cached.height, contentWidth)
    }

    func index(of id: AnyHashable) -> Int? {
        items.firstIndex { $0.id == id }
    }

    func frame(for id: AnyHashable) -> CGRect? {
        guard let idx = index(of: id), idx < frames.count else { return nil }
        return frames[idx]
    }

    func recomputeMetrics(forBoundsWidth boundsWidth: CGFloat) {
        let safeBoundsWidth = boundsWidth.isFinite && boundsWidth > 0 ? boundsWidth : lastBoundsWidth
        let widthChanged = abs(safeBoundsWidth - lastBoundsWidth) > 0.5
        if widthChanged && lastBoundsWidth > 1 { onBeforeWidthReflow?() }
        lastBoundsWidth = safeBoundsWidth
        if widthChanged {
            measuredIDsAtCurrentWidth.removeAll(keepingCapacity: true)
        }
        let sideInset = horizontalPadding + max(0, horizontalMargin)
        let rawInner = max(0, safeBoundsWidth - sideInset * 2)
        let resolvedContentWidth = maxContentWidth.map { min(rawInner, $0) } ?? rawInner
        contentWidth = max(1, resolvedContentWidth)
        leadingX = max(sideInset, (safeBoundsWidth - contentWidth) / 2)

        heights = items.map { item in
            if let cached = heightCache.height(for: item.id, width: contentWidth, revision: item.revision) {
                if cached.exact { measuredIDsAtCurrentWidth.insert(item.id) }
                return cached.height
            }
            return item.estimate
        }
        rebuildAllFrames()
    }

    private func rebuildAllFrames() {
        frames.removeAll(keepingCapacity: true)
        guard !heights.isEmpty else {
            realContentHeight = verticalPadding * 2
            totalContentHeight = realContentHeight + sendStageSpacerHeight
            return
        }
        var y = verticalPadding
        for i in 0..<heights.count {
            let h = heights[i]
            frames.append(CGRect(x: leadingX, y: y, width: contentWidth, height: h))
            y += h
            if i + 1 < heights.count { y += rowSpacing }
        }
        realContentHeight = y + verticalPadding
        totalContentHeight = realContentHeight + sendStageSpacerHeight
    }

    private func rebuildFramesFrom(_ startIndex: Int) {
        guard startIndex >= 0 && startIndex < heights.count else { return }
        if frames.count != heights.count {
            rebuildAllFrames()
            return
        }
        var y: CGFloat = startIndex == 0
            ? verticalPadding
            : (frames[startIndex - 1].maxY + rowSpacing)
        for i in startIndex..<heights.count {
            let h = heights[i]
            frames[i] = CGRect(x: leadingX, y: y, width: contentWidth, height: h)
            y += h
            if i + 1 < heights.count { y += rowSpacing }
        }
        realContentHeight = y + verticalPadding
        totalContentHeight = realContentHeight + sendStageSpacerHeight
    }

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        let width = cv.bounds.width
        if width > 0 && (abs(width - lastBoundsWidth) > 0.5 || frames.count != items.count) {
            recomputeMetrics(forBoundsWidth: width)
        }
    }

    override var collectionViewContentSize: CGSize {
        let width = collectionView?.bounds.width ?? lastBoundsWidth
        return CGSize(width: max(0, width), height: max(0, totalContentHeight))
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard !frames.isEmpty else { return [] }
        // Binary search for the first frame whose maxY >= rect.minY (O(log N)).
        var lo = 0
        var hi = frames.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if frames[mid].maxY < rect.minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        var result: [UICollectionViewLayoutAttributes] = []
        var idx = lo
        while idx < frames.count && frames[idx].minY <= rect.maxY {
            let attrs = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: idx, section: 0))
            attrs.frame = frames[idx]
            result.append(attrs)
            idx += 1
        }
        return result
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.section == 0, indexPath.item >= 0, indexPath.item < frames.count else { return nil }
        let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
        attrs.frame = frames[indexPath.item]
        return attrs
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        abs(newBounds.width - lastBoundsWidth) > 0.5
    }

    override func shouldInvalidateLayout(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
        let idx = originalAttributes.indexPath.item
        guard idx >= 0 && idx < heights.count else { return false }
        let newH = preferredAttributes.frame.height
        guard newH.isFinite && newH >= 1 else { return false }
        return abs(newH - heights[idx]) > 0.5
    }

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )
        let idx = originalAttributes.indexPath.item
        guard idx >= 0 && idx < heights.count else { return context }
        let oldFrame = idx < frames.count ? frames[idx] : originalAttributes.frame
        let oldTotalHeight = totalContentHeight
        let wasAlreadyMeasured = measuredIDsAtCurrentWidth.contains(items[idx].id)
        let delta = updateMeasuredHeight(preferredAttributes.frame.height, at: idx)
        guard abs(delta) > 0.5 else { return context }

        let adjY = offsetAdjustmentForPreferredResize?(idx, oldFrame, delta, realContentHeight, wasAlreadyMeasured) ?? 0
        if abs(adjY) > 0.25 {
            onWillApplyLayoutOffsetAdjustment?(adjY)
            context.contentOffsetAdjustment = CGPoint(x: 0, y: adjY)
        }
        let totalDelta = totalContentHeight - oldTotalHeight
        if abs(totalDelta) > 0.25 {
            context.contentSizeAdjustment = CGSize(width: 0, height: totalDelta)
        }
        // Invalidate visible items from `idx` onward so their frames shift synchronously.
        if let cv = collectionView {
            var toInvalidate = cv.indexPathsForVisibleItems.filter { $0.item >= idx }
            let target = IndexPath(item: idx, section: 0)
            if !toInvalidate.contains(target) { toInvalidate.append(target) }
            context.invalidateItems(at: toInvalidate)
        }
        return context
    }
}

private final class CantripTranscriptUIKitCollectionView: UICollectionView {
    var onBeforeLayoutSubviews: (() -> Void)?
    var onAfterLayoutSubviews: (() -> Void)?
    var onBoundsOrInsetDidChange: (() -> Void)?
    private var lastReportedBounds: CGRect = .zero
    private var lastReportedInsets: UIEdgeInsets = .zero

    override func layoutSubviews() {
        onBeforeLayoutSubviews?()
        super.layoutSubviews()
        onAfterLayoutSubviews?()
        if abs(bounds.size.width - lastReportedBounds.size.width) > 0.5
            || abs(bounds.size.height - lastReportedBounds.size.height) > 0.5
            || adjustedContentInset != lastReportedInsets {
            lastReportedBounds = bounds
            lastReportedInsets = adjustedContentInset
            onBoundsOrInsetDidChange?()
        }
    }
}

/// Native UIKit `UICollectionView` chat transcript container for iOS, iPadOS, and iPhone Duo.
/// Replaces SwiftUI's non-lazy `ScrollView` + post-layout `HistoryPrependAnchor` with true cell
/// virtualization, cached per-message heights, early upward prefetching (~2.75x viewport), and
/// synchronous same-frame prepend offset anchoring that preserves 120Hz scroll momentum.
struct CantripTranscriptCollectionView: View {
    let rows: [CantripTranscriptRow]
    var scrollRequest: Int = 0
    var sendPromptNonce: Int = 0
    var sendPromptAnchorID: AnyHashable? = nil
    var sendPromptWasEmpty: Bool = false
    var settleIfFollowingRequest: Int = 0
    var scrollToTargetID: AnyHashable? = nil
    var scrollToTargetNonce: Int = 0
    var prependRevision: Int = 0
    var prependAnchorID: AnyHashable? = nil
    var horizontalMargin: CGFloat = 0
    var maxContentWidth: CGFloat? = nil
    var verticalPadding: CGFloat = 16
    var latestButtonStyle: CantripTranscriptLatestButtonStyle = .cantrip
    var dismissKeyboard: () -> Void = {}
    var loadOlder: () -> Void = {}
    var onFollowStateChanged: ((Bool) -> Void)? = nil

    @State private var showLatestButton = false
    @State private var manualLatestNonce = 0
    @State private var swiftUITopSafeInset: CGFloat = 0

    var body: some View {
        CantripTranscriptCollectionRepresentable(
            rows: rows,
            scrollRequest: scrollRequest + manualLatestNonce,
            sendPromptNonce: sendPromptNonce,
            sendPromptAnchorID: sendPromptAnchorID,
            sendPromptWasEmpty: sendPromptWasEmpty,
            settleIfFollowingRequest: settleIfFollowingRequest,
            scrollToTargetID: scrollToTargetID,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision,
            prependAnchorID: prependAnchorID,
            horizontalMargin: horizontalMargin,
            maxContentWidth: maxContentWidth,
            verticalPadding: verticalPadding,
            swiftUITopSafeInset: swiftUITopSafeInset,
            dismissKeyboard: dismissKeyboard,
            loadOlder: loadOlder,
            onFollowStateChange: { following in
                let shouldShow = !following
                if showLatestButton != shouldShow {
                    showLatestButton = shouldShow
                }
                onFollowStateChanged?(following)
            }
        )
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { inset in
            let safe = inset.isFinite && inset > 0 ? inset : 0
            if abs(safe - swiftUITopSafeInset) > 0.5 {
                swiftUITopSafeInset = safe
            }
        }
        .overlay(alignment: .bottomTrailing) {
            latestButton
                .opacity(showLatestButton ? 1 : 0)
                .scaleEffect(showLatestButton ? 1 : 0.92)
                .allowsHitTesting(showLatestButton)
        }
        .animation(.easeOut(duration: 0.16), value: showLatestButton)
    }

    @ViewBuilder
    private var latestButton: some View {
        switch latestButtonStyle {
        case .cantrip:
            Button { manualLatestNonce += 1 } label: {
                Label("Latest", systemImage: "arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!showLatestButton)
            .accessibilityLabel("Scroll to latest message")
            .accessibilityHidden(!showLatestButton)
            .padding()
        case .familiar:
            Button { manualLatestNonce += 1 } label: {
                Label("Latest", systemImage: "arrow.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            .disabled(!showLatestButton)
            .accessibilityLabel("Scroll to latest message")
            .accessibilityIdentifier("familiar.chat.latest")
            .accessibilityHidden(!showLatestButton)
            .padding(14)
            .transition(.opacity.combined(with: .scale(scale: 0.92)))
        }
    }
}

private struct CantripTranscriptCollectionRepresentable: UIViewRepresentable {
    let rows: [CantripTranscriptRow]
    let scrollRequest: Int
    let sendPromptNonce: Int
    let sendPromptAnchorID: AnyHashable?
    let sendPromptWasEmpty: Bool
    let settleIfFollowingRequest: Int
    let scrollToTargetID: AnyHashable?
    let scrollToTargetNonce: Int
    let prependRevision: Int
    let prependAnchorID: AnyHashable?
    let horizontalMargin: CGFloat
    let maxContentWidth: CGFloat?
    let verticalPadding: CGFloat
    let swiftUITopSafeInset: CGFloat
    let dismissKeyboard: () -> Void
    let loadOlder: () -> Void
    let onFollowStateChange: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            dismissKeyboard: dismissKeyboard,
            loadOlder: loadOlder,
            onFollowStateChange: onFollowStateChange
        )
    }

    func makeUIView(context: Context) -> CantripTranscriptUIKitCollectionView {
        let layout = CantripTranscriptCollectionLayout()
        layout.horizontalMargin = horizontalMargin
        layout.maxContentWidth = maxContentWidth
        layout.verticalPadding = verticalPadding

        let collectionView = CantripTranscriptUIKitCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.showsVerticalScrollIndicator = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.isPrefetchingEnabled = false
        collectionView.scrollsToTop = true
        collectionView.accessibilityIdentifier = "cantrip.transcript"
        collectionView.register(
            CantripTranscriptHostingCell.self,
            forCellWithReuseIdentifier: CantripTranscriptHostingCell.reuseIdentifier
        )

        let coordinator = context.coordinator
        coordinator.attach(collectionView: collectionView, layout: layout)
        collectionView.dataSource = coordinator
        collectionView.delegate = coordinator

        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.handleBackgroundTap))
        tap.cancelsTouchesInView = false
        tap.delegate = coordinator
        collectionView.addGestureRecognizer(tap)

        let env = CantripTranscriptEnvironmentSnapshot(from: context.environment)
        coordinator.applyTopSafeInset(swiftUITopSafeInset, in: collectionView)
        coordinator.applyInitialState(
            rows: rows,
            env: env,
            scrollRequest: scrollRequest,
            sendPromptNonce: sendPromptNonce,
            settleIfFollowingRequest: settleIfFollowingRequest,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision
        )
        return collectionView
    }

    func updateUIView(_ collectionView: CantripTranscriptUIKitCollectionView, context: Context) {
        let coordinator = context.coordinator
        coordinator.dismissKeyboard = dismissKeyboard
        coordinator.loadOlder = loadOlder
        coordinator.onFollowStateChange = onFollowStateChange

        let env = CantripTranscriptEnvironmentSnapshot(from: context.environment)
        coordinator.applyTopSafeInset(swiftUITopSafeInset, in: collectionView)
        coordinator.applyUpdate(
            rows: rows,
            env: env,
            horizontalMargin: horizontalMargin,
            maxContentWidth: maxContentWidth,
            verticalPadding: verticalPadding,
            scrollRequest: scrollRequest,
            sendPromptNonce: sendPromptNonce,
            sendPromptAnchorID: sendPromptAnchorID,
            sendPromptWasEmpty: sendPromptWasEmpty,
            settleIfFollowingRequest: settleIfFollowingRequest,
            scrollToTargetID: scrollToTargetID,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision,
            prependAnchorID: prependAnchorID
        )
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate, UIGestureRecognizerDelegate {
        var dismissKeyboard: () -> Void
        var loadOlder: () -> Void
        var onFollowStateChange: (Bool) -> Void

        private weak var collectionView: CantripTranscriptUIKitCollectionView?
        private weak var layout: CantripTranscriptCollectionLayout?

        private var rows: [CantripTranscriptRow] = []
        private var effectiveRevisions: [Int] = []
        private var revisionByID: [AnyHashable: Int] = [:]
        private var envSnapshot: CantripTranscriptEnvironmentSnapshot?
        private var envSignature: Int = 0
        private var pendingWidthChangeAnchor: VisibleAnchor?

        private var bottomFollow = CantripTranscriptBottomFollowState()
        private var lastNotifiedFollowsBottom = true
        private var pendingFollowNotification = false

        private var followsBottom: Bool {
            get { bottomFollow.followsBottom }
            set {
                let old = bottomFollow.followsBottom
                bottomFollow.followsBottom = newValue
                if newValue != old {
                    scheduleFollowStateNotification()
                }
            }
        }

        private func scheduleFollowStateNotification() {
            guard !pendingFollowNotification else { return }
            pendingFollowNotification = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingFollowNotification = false
                let current = self.bottomFollow.followsBottom
                if current != self.lastNotifiedFollowsBottom {
                    self.lastNotifiedFollowsBottom = current
                    self.onFollowStateChange(current)
                }
            }
        }

        private var userIsScrolling = false
        private var userInteracted = false
        private var readingHistory = false
        private var isProgrammaticScroll = false
        private var hasCompletedInitialBottomAnchor = false
        private var lastOffsetY: CGFloat?
        private var pendingLayoutOffsetAdjustmentY: CGFloat = 0

        private var sendStage = TranscriptSendStageState()
        private var pendingSendAnchorID: AnyHashable?
        private var pendingSendAnimated = false

        private var lastScrollRequest = 0
        private var lastSendPromptNonce = 0
        private var lastSettleRequest = 0
        private var lastJumpNonce = 0
        private var lastPrependRevision = 0
        private var lastKnownViewportWidth: CGFloat = 0
        private var desiredTopSafeInset: CGFloat = 0

        func applyTopSafeInset(_ inset: CGFloat, in cv: UICollectionView) {
            desiredTopSafeInset = max(0, inset.isFinite ? inset : 0)
            syncTopContentInset(in: cv)
        }

        private func syncTopContentInset(in cv: UICollectionView) {
            let uiKitTop = cv.safeAreaInsets.top
            let extraTop = max(0, desiredTopSafeInset - uiKitTop)
            guard abs(cv.contentInset.top - extraTop) > 0.5 else { return }
            let wasAtTop = abs(cv.contentOffset.y - (-cv.adjustedContentInset.top)) < 1
            let delta = extraTop - cv.contentInset.top
            var inset = cv.contentInset
            inset.top = extraTop
            cv.contentInset = inset
            var indicatorInset = cv.verticalScrollIndicatorInsets
            indicatorInset.top = extraTop
            cv.verticalScrollIndicatorInsets = indicatorInset
            if wasAtTop && !followsBottom && !userIsScrolling {
                performProgrammaticOffset(cv.contentOffset.y - delta, in: cv, animated: false)
            }
        }

        init(
            dismissKeyboard: @escaping () -> Void,
            loadOlder: @escaping () -> Void,
            onFollowStateChange: @escaping (Bool) -> Void
        ) {
            self.dismissKeyboard = dismissKeyboard
            self.loadOlder = loadOlder
            self.onFollowStateChange = onFollowStateChange
        }

        func attach(
            collectionView: CantripTranscriptUIKitCollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            self.collectionView = collectionView
            self.layout = layout

            // UIKit may prepare a cached width and adjust the offset before layoutSubviews.
            // Capture the reading position while the old frames still exist.
            layout.onBeforeWidthReflow = { [weak self] in
                guard let self, let cv = self.collectionView, let layout = self.layout,
                      !self.followsBottom, self.pendingWidthChangeAnchor == nil else { return }
                self.pendingWidthChangeAnchor = self.captureVisibleAnchor(in: cv, layout: layout, preferredID: nil)
            }
            collectionView.onBeforeLayoutSubviews = { [weak self] in
                self?.prepareInitialBottomOffsetBeforeLayout()
            }
            collectionView.onAfterLayoutSubviews = { [weak self] in
                self?.pendingLayoutOffsetAdjustmentY = 0
            }
            collectionView.onBoundsOrInsetDidChange = { [weak self] in
                self?.handleBoundsOrInsetChange()
            }
            collectionView.panGestureRecognizer.addTarget(self, action: #selector(handlePanGesture(_:)))
            layout.offsetAdjustmentForPreferredResize = { [weak self] idx, oldFrame, delta, newRealHeight, wasAlreadyMeasured in
                self?.offsetAdjustmentForSelfSizing(
                    index: idx,
                    oldFrame: oldFrame,
                    heightDelta: delta,
                    newRealContentHeight: newRealHeight,
                    wasAlreadyMeasured: wasAlreadyMeasured
                ) ?? 0
            }
            layout.onWillApplyLayoutOffsetAdjustment = { [weak self] adjY in
                self?.pendingLayoutOffsetAdjustmentY += adjY
            }
            #if DEBUG
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.resetForTranscriptMount()
            }
            #endif
        }

        /// Position cold opens at the bottom before UIKit dequeues any off-screen top rows.
        private func prepareInitialBottomOffsetBeforeLayout() {
            guard let cv = collectionView, let layout, cv.bounds.width > 1, cv.bounds.height > 1 else { return }

            guard !hasCompletedInitialBottomAnchor,
                  !rows.isEmpty,
                  followsBottom,
                  !userInteracted,
                  !isUserActivelyScrolling(cv),
                  !sendStage.isActive else { return }
            lastKnownViewportWidth = cv.bounds.width
            layout.recomputeMetrics(forBoundsWidth: cv.bounds.width)
            let target = maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
            if abs(target - cv.bounds.origin.y) > 0.5 {
                isProgrammaticScroll = true
                var b = cv.bounds
                b.origin.y = target
                cv.bounds = b
                lastOffsetY = cv.contentOffset.y
                isProgrammaticScroll = false
            }
            hasCompletedInitialBottomAnchor = true
        }

        private func computeEffectiveRevisions(
            oldRows: [CantripTranscriptRow],
            newRows: [CantripTranscriptRow]
        ) -> [Int] {
            var oldByID: [AnyHashable: CantripTranscriptRow] = Dictionary(minimumCapacity: oldRows.count)
            for row in oldRows { oldByID[row.id] = row }

            var result: [Int] = []
            result.reserveCapacity(newRows.count)
            for row in newRows {
                if let prev = oldByID[row.id] {
                    if prev.hasSameContent(as: row) {
                        let kept = revisionByID[row.id] ?? row.revision
                        revisionByID[row.id] = kept
                        result.append(kept)
                    } else {
                        let bumped = (revisionByID[row.id] ?? prev.revision) &+ 1
                        let nextRev = bumped == row.revision ? (bumped &+ 1) : bumped
                        revisionByID[row.id] = nextRev
                        result.append(nextRev)
                    }
                } else {
                    let initial = revisionByID[row.id] ?? row.revision
                    revisionByID[row.id] = initial
                    result.append(initial)
                }
            }
            return result
        }

        func applyInitialState(
            rows: [CantripTranscriptRow],
            env: CantripTranscriptEnvironmentSnapshot,
            scrollRequest: Int,
            sendPromptNonce: Int,
            settleIfFollowingRequest: Int,
            scrollToTargetNonce: Int,
            prependRevision: Int
        ) {
            self.rows = rows
            self.effectiveRevisions = computeEffectiveRevisions(oldRows: [], newRows: rows)
            self.envSnapshot = env
            self.envSignature = env.visualSignature
            self.lastScrollRequest = scrollRequest
            self.lastSendPromptNonce = sendPromptNonce
            self.lastSettleRequest = settleIfFollowingRequest
            self.lastJumpNonce = scrollToTargetNonce
            self.lastPrependRevision = prependRevision
            if let cv = collectionView, let layout {
                layout.applyItems(rows, revisions: effectiveRevisions, boundsWidth: cv.bounds.width)
                cv.reloadData()
            }
        }

        @objc func handleBackgroundTap() {
            dismissKeyboard()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        // MARK: - Metrics Helpers

        private func minOffsetY(in cv: UICollectionView) -> CGFloat {
            -cv.adjustedContentInset.top
        }

        private func maxOffsetY(in cv: UICollectionView, contentHeight: CGFloat? = nil) -> CGFloat {
            let h = contentHeight ?? layout?.totalContentHeight ?? cv.contentSize.height
            return max(
                -cv.adjustedContentInset.top,
                h - cv.bounds.height + cv.adjustedContentInset.bottom
            )
        }

        private func viewportHeight(in cv: UICollectionView) -> CGFloat {
            max(0, cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom)
        }

        private func distanceFromBottom(in cv: UICollectionView) -> CGFloat {
            max(0, maxOffsetY(in: cv) - cv.contentOffset.y)
        }

        private func performProgrammaticOffset(_ y: CGFloat, in cv: UICollectionView, animated: Bool = false) {
            let clamped = min(max(minOffsetY(in: cv), y), maxOffsetY(in: cv))
            guard abs(clamped - cv.contentOffset.y) > 0.25 else { return }
            #if DEBUG
            if CantripSmoothnessProbe.isEnabled && isUserActivelyScrolling(cv) && abs(clamped - cv.contentOffset.y) > 1.5 {
                CantripSmoothnessProbe.shared.recordUnexpectedScrollReversal()
            }
            #endif
            isProgrammaticScroll = true
            defer {
                if !animated { isProgrammaticScroll = false }
            }
            if animated {
                UIView.animate(
                    withDuration: 0.22,
                    delay: 0,
                    options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
                ) {
                    cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: clamped)
                } completion: { [weak self] _ in
                    self?.isProgrammaticScroll = false
                    self?.lastOffsetY = cv.contentOffset.y
                }
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: clamped), animated: false)
                CATransaction.commit()
            }
            lastOffsetY = cv.contentOffset.y
        }

        /// Shifts `bounds.origin.y` atomically in the current CoreAnimation transaction WITHOUT
        /// calling `UIScrollView.setContentOffset`, so active 120Hz deceleration momentum and
        /// finger-pan tracking continue unbroken across prepends!
        private func shiftOffsetPreservingMomentum(
            to targetY: CGFloat,
            deltaY: CGFloat,
            wasDragging: Bool,
            wasDecelerating: Bool,
            in cv: UICollectionView
        ) {
            let clamped = min(max(minOffsetY(in: cv), targetY), maxOffsetY(in: cv))
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if wasDragging || wasDecelerating {
                var bounds = cv.bounds
                let appliedDelta = clamped - bounds.origin.y
                bounds.origin.y = clamped
                cv.bounds = bounds
                if wasDragging, abs(appliedDelta) > 0.25 {
                    let pan = cv.panGestureRecognizer
                    let currentTranslation = pan.translation(in: cv)
                    pan.setTranslation(
                        CGPoint(x: currentTranslation.x, y: currentTranslation.y - appliedDelta),
                        in: cv
                    )
                }
            } else {
                cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: clamped), animated: false)
            }
            CATransaction.commit()
            lastOffsetY = cv.contentOffset.y
        }

        private func isUserActivelyScrolling(_ cv: UICollectionView) -> Bool {
            userIsScrolling || cv.isTracking || cv.isDragging || cv.isDecelerating
        }

        private func pinToBottomSynchronously(in cv: UICollectionView) {
            guard cv.bounds.height > 1, !isUserActivelyScrolling(cv) else { return }
            let target = maxOffsetY(in: cv)
            performProgrammaticOffset(target, in: cv, animated: false)
        }

        // MARK: - Bounds / Inset / Self-Sizing Reactions

        private func handleBoundsOrInsetChange() {
            guard let cv = collectionView, let layout, cv.bounds.height > 1 else { return }
            syncTopContentInset(in: cv)
            let widthChanged = abs(cv.bounds.width - lastKnownViewportWidth) > 0.5
            let isFrozenSlide = envSnapshot?.widthFreeze?.isFrozen == true

            if widthChanged {
                let anchor = pendingWidthChangeAnchor ?? captureVisibleAnchor(in: cv, layout: layout, preferredID: nil)
                pendingWidthChangeAnchor = nil
                lastKnownViewportWidth = cv.bounds.width
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layout.recomputeMetrics(forBoundsWidth: cv.bounds.width)
                layout.invalidateLayout()
                cv.layoutIfNeeded()
                // Remeasure ONLY visible cells so 120Hz Duo sidebar slides reflow smoothly without
                // touching off-screen rows.
                remeasureVisibleCells(in: cv, layout: layout, adjustForAnchor: followsBottom ? nil : anchor)
                if followsBottom && !isUserActivelyScrolling(cv) && !sendStage.isHoldingPromptAtTop {
                    pinToBottomSynchronously(in: cv)
                } else if let anchor, !followsBottom, let newFrame = layout.frame(for: anchor.id) {
                    let target = CantripTranscriptPrependMath.anchoredOffsetY(
                        anchorVisualY: anchor.visualY,
                        newAnchorMinY: newFrame.minY,
                        minOffsetY: minOffsetY(in: cv),
                        maxOffsetY: maxOffsetY(in: cv)
                    )
                    performProgrammaticOffset(target, in: cv, animated: false)
                }
                CATransaction.commit()
                return
            }

            if !hasCompletedInitialBottomAnchor && !rows.isEmpty {
                hasCompletedInitialBottomAnchor = true
                if followsBottom && !userInteracted && !sendStage.isActive && !isUserActivelyScrolling(cv) {
                    cv.layoutIfNeeded()
                    remeasureVisibleCells(in: cv, layout: layout, adjustForAnchor: nil)
                    pinToBottomSynchronously(in: cv)
                }
                return
            }

            if !isFrozenSlide && followsBottom && !isUserActivelyScrolling(cv) && !sendStage.isHoldingPromptAtTop {
                pinToBottomSynchronously(in: cv)
            } else if !followsBottom && !isUserActivelyScrolling(cv) && (maxOffsetY(in: cv) - minOffsetY(in: cv)) <= 1.0 {
                // Entire transcript now fits in the viewport: clear any stranded "Latest" button.
                followsBottom = true
                readingHistory = false
            }
        }

        private func offsetAdjustmentForSelfSizing(
            index: Int,
            oldFrame: CGRect,
            heightDelta: CGFloat,
            newRealContentHeight: CGFloat,
            wasAlreadyMeasured: Bool
        ) -> CGFloat {
            guard let cv = collectionView, let layout, cv.bounds.height > 1 else { return 0 }
            let vpHeight = viewportHeight(in: cv)
            let activelyScrolling = isUserActivelyScrolling(cv)

            if !activelyScrolling && sendStage.isActive {
                let visibleMaxY = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
                var nextStage = sendStage
                nextStage.updateLayout(
                    realContentHeight: newRealContentHeight,
                    viewportHeight: vpHeight,
                    visibleMaxY: visibleMaxY
                )
                sendStage = nextStage
                layout.setSendStageSpacerHeight(nextStage.spacerHeight)
            }

            let visibleTopY = cv.contentOffset.y + cv.adjustedContentInset.top
            let hasMeasuredContentBelow = layout.hasMeasuredNonChromeItem(after: index)
            let isScrollingUpward = readingHistory || bottomFollow.lastUserDirection == .up
            let adj = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
                oldFrame: oldFrame,
                heightDelta: heightDelta,
                currentOffsetY: cv.contentOffset.y,
                minOffsetY: minOffsetY(in: cv),
                maxOffsetYAfterResize: maxOffsetY(in: cv, contentHeight: layout.totalContentHeight),
                visibleTopY: visibleTopY,
                isUserActivelyScrolling: activelyScrolling,
                followsBottom: followsBottom,
                isHoldingPromptAtTop: sendStage.isHoldingPromptAtTop,
                isScrollingUpward: isScrollingUpward,
                wasAlreadyMeasured: wasAlreadyMeasured,
                hasMeasuredContentBelow: hasMeasuredContentBelow
            )

            #if DEBUG
            if CantripSmoothnessProbe.isEnabled {
                if activelyScrolling {
                    // For streaming tail cells (`!hasMeasuredContentBelow`) or already-measured
                    // visible cells starting at/below the top edge, any non-zero offset shift
                    // would visibly push text under the reader's finger. (Top-straddling cells
                    // with measured content below intentionally shift offset by `heightDelta`
                    // during upward scroll so lower rows stay pixel-locked at 0 pt drift.)
                    let isTailOrVisibleBelowTop = !hasMeasuredContentBelow || oldFrame.minY >= visibleTopY - 1
                    if isTailOrVisibleBelowTop && (wasAlreadyMeasured || !hasMeasuredContentBelow) && oldFrame.maxY > visibleTopY + 1 {
                        CantripSmoothnessProbe.shared.recordStreamingAnchorSample(offsetDriftPt: adj)
                    }
                } else if !followsBottom && !sendStage.isHoldingPromptAtTop && !hasMeasuredContentBelow && oldFrame.maxY > visibleTopY + 1 {
                    CantripSmoothnessProbe.shared.recordStreamingAnchorSample(offsetDriftPt: adj)
                }
            }
            #endif
            return adj
        }

        // MARK: - SwiftUI Update Reconciliation

        private struct VisibleAnchor {
            let id: AnyHashable
            let oldIndex: Int
            let visualY: CGFloat
        }

        private func captureVisibleAnchor(
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout,
            preferredID: AnyHashable?
        ) -> VisibleAnchor? {
            guard !rows.isEmpty, layout.frames.count == rows.count else { return nil }
            let visibleTopY = cv.contentOffset.y + cv.adjustedContentInset.top
            if let preferredID,
               let idx = rows.firstIndex(where: { $0.id == preferredID }),
               idx < layout.frames.count {
                let frame = layout.frames[idx]
                return VisibleAnchor(id: preferredID, oldIndex: idx, visualY: frame.minY - cv.contentOffset.y)
            }
            guard let anchorIdx = CantripTranscriptPrependMath.firstVisibleAnchorIndex(
                frames: layout.frames,
                isChrome: rows.map(\.isChrome),
                visibleTopY: visibleTopY
            ) else {
                return nil
            }
            let frame = layout.frames[anchorIdx]
            return VisibleAnchor(
                id: rows[anchorIdx].id,
                oldIndex: anchorIdx,
                visualY: frame.minY - cv.contentOffset.y
            )
        }

        private func remeasureVisibleCells(
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout,
            adjustForAnchor: VisibleAnchor?,
            skipExactCached: Bool = false
        ) {
            var anyChanged = false
            var aboveAnchorDelta: CGFloat = 0
            let anchorNewIndex = adjustForAnchor.flatMap { layout.index(of: $0.id) }
            let visiblePaths = cv.indexPathsForVisibleItems.sorted { $0.item < $1.item }
            for path in visiblePaths {
                guard path.item < rows.count,
                      let cell = cv.cellForItem(at: path) as? CantripTranscriptHostingCell else { continue }
                if skipExactCached {
                    let effRev = path.item < effectiveRevisions.count ? effectiveRevisions[path.item] : rows[path.item].revision
                    if layout.exactCachedHeight(for: rows[path.item].id, revision: effRev) != nil {
                        continue
                    }
                }
                if let measured = cell.measureHeight(forWidth: layout.contentWidth) {
                    let delta = layout.updateMeasuredHeight(measured, at: path.item)
                    if abs(delta) > 0.5 {
                        anyChanged = true
                        if let anchorNewIndex, path.item < anchorNewIndex {
                            aboveAnchorDelta += delta
                        }
                    }
                }
            }
            if anyChanged {
                layout.invalidateLayout()
                cv.layoutIfNeeded()
                if abs(aboveAnchorDelta) > 0.5, adjustForAnchor != nil {
                    let target = cv.contentOffset.y + aboveAnchorDelta
                    performProgrammaticOffset(target, in: cv, animated: false)
                }
            }
        }

        func applyUpdate(
            rows newRows: [CantripTranscriptRow],
            env: CantripTranscriptEnvironmentSnapshot,
            horizontalMargin: CGFloat,
            maxContentWidth: CGFloat?,
            verticalPadding: CGFloat,
            scrollRequest: Int,
            sendPromptNonce: Int,
            sendPromptAnchorID: AnyHashable?,
            sendPromptWasEmpty: Bool,
            settleIfFollowingRequest: Int,
            scrollToTargetID: AnyHashable?,
            scrollToTargetNonce: Int,
            prependRevision: Int,
            prependAnchorID: AnyHashable?
        ) {
            guard let cv = collectionView, let layout else { return }

            let newEnvSig = env.visualSignature
            let envChanged = newEnvSig != envSignature
            envSnapshot = env
            envSignature = newEnvSig

            let geometryChanged = layout.updateGeometryConfig(
                horizontalMargin: horizontalMargin,
                maxContentWidth: maxContentWidth,
                verticalPadding: verticalPadding,
                boundsWidth: cv.bounds.width
            )

            let oldRows = self.rows
            let oldRevs = self.effectiveRevisions
            let newRevs = computeEffectiveRevisions(oldRows: oldRows, newRows: newRows)
            let prependTriggered = prependRevision != lastPrependRevision
            if prependTriggered { lastPrependRevision = prependRevision }

            let sendTriggered = sendPromptNonce != lastSendPromptNonce
            if sendTriggered {
                lastSendPromptNonce = sendPromptNonce
                armSendPromptStage(
                    anchorID: sendPromptAnchorID,
                    wasEmpty: sendPromptWasEmpty,
                    in: cv,
                    layout: layout
                )
            }

            let oldIDs = oldRows.map(\.id)
            let newIDs = newRows.map(\.id)

            if oldIDs == newIDs {
                // Fast path: identical item IDs (e.g., live SSE streaming token on last cell).
                self.rows = newRows
                self.effectiveRevisions = newRevs
                updateVisibleCellsInPlace(
                    oldRevs: oldRevs,
                    newRows: newRows,
                    newRevs: newRevs,
                    env: env,
                    envSignature: newEnvSig,
                    forceRebind: envChanged || geometryChanged,
                    in: cv,
                    layout: layout
                )
            } else {
                // Prefer anchoring on the top-most row actually visible on screen (so early 2.75x
                // prefetch locks the exact text the reader is looking at), falling back to
                // `prependAnchorID` only when no visible row survives in `newRows`.
                var visibleAnchor = captureVisibleAnchor(in: cv, layout: layout, preferredID: nil)
                var newAnchorIndex = visibleAnchor.flatMap { anchor in
                    newRows.firstIndex { $0.id == anchor.id }
                }
                if newAnchorIndex == nil, prependTriggered, let fallbackID = prependAnchorID {
                    visibleAnchor = captureVisibleAnchor(in: cv, layout: layout, preferredID: fallbackID)
                    newAnchorIndex = visibleAnchor.flatMap { anchor in
                        newRows.firstIndex { $0.id == anchor.id }
                    }
                }
                let isPrepend = prependTriggered
                    || (visibleAnchor != nil && newAnchorIndex != nil && newAnchorIndex! > visibleAnchor!.oldIndex
                        && oldRows.count < newRows.count)

                // Before first layout UIKit may read the *new* count as the pre-insert count.
                // Use the normal reload path until there's a measured transcript to append to.
                let isPureTailAppend = !isPrepend && !oldRows.isEmpty && !cv.bounds.isEmpty
                    && newRows.count > oldRows.count
                    && Array(newIDs.prefix(oldIDs.count)) == oldIDs

                if isPrepend, let anchor = visibleAnchor, let newIdx = newAnchorIndex {
                    applySynchronousPrepend(
                        newRows: newRows,
                        newRevs: newRevs,
                        anchor: anchor,
                        newAnchorIndex: newIdx,
                        in: cv,
                        layout: layout
                    )
                } else if isPureTailAppend {
                    applyTailAppend(
                        oldRevs: oldRevs,
                        newRows: newRows,
                        newRevs: newRevs,
                        env: env,
                        envSignature: newEnvSig,
                        forceRebind: envChanged || geometryChanged,
                        in: cv,
                        layout: layout
                    )
                } else {
                    applyGeneralReload(
                        newRows: newRows,
                        newRevs: newRevs,
                        anchor: (followsBottom && !isUserActivelyScrolling(cv)) ? nil : visibleAnchor,
                        in: cv,
                        layout: layout
                    )
                }
            }

            // Handle pending send-prompt scroll once the new prompt row is laid out.
            if let anchor = pendingSendAnchorID, sendStage.isActive, !sendStage.userScrolledAway, !isUserActivelyScrolling(cv) {
                if layout.frame(for: anchor) != nil || newRows.isEmpty {
                    let animated = pendingSendAnimated
                    pendingSendAnchorID = nil
                    performSendPromptScroll(anchorID: anchor, animated: animated, in: cv, layout: layout)
                }
            } else if sendTriggered, sendPromptAnchorID == nil, sendStage.isActive {
                let animated = pendingSendAnimated
                pendingSendAnchorID = nil
                performSendPromptScroll(anchorID: nil, animated: animated, in: cv, layout: layout)
            }

            // Explicit scroll-to-latest request (user tapped Latest or explicit send scrollRequest).
            if scrollRequest != lastScrollRequest {
                lastScrollRequest = scrollRequest
                scrollToLatest(in: cv, layout: layout)
            }

            // Explicit jump-to-turn (quoted reply jump).
            if scrollToTargetNonce != lastJumpNonce {
                lastJumpNonce = scrollToTargetNonce
                if let targetID = scrollToTargetID {
                    jumpToItem(id: targetID, animated: !env.reduceMotion, in: cv, layout: layout)
                }
            }

            // Familiar tab switch / Space close settle-if-following request.
            if settleIfFollowingRequest != lastSettleRequest {
                lastSettleRequest = settleIfFollowingRequest
                if followsBottom && !isUserActivelyScrolling(cv) && !sendStage.isHoldingPromptAtTop {
                    pinToBottomSynchronously(in: cv)
                }
            }
        }

        private func updateVisibleCellsInPlace(
            oldRevs: [Int],
            newRows: [CantripTranscriptRow],
            newRevs: [Int],
            env: CantripTranscriptEnvironmentSnapshot,
            envSignature: Int,
            forceRebind: Bool,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            layout.updateItemRevisionsInPlace(newRows, revisions: newRevs)
            var changedIndices: [Int] = []
            for i in 0..<newRows.count where forceRebind || i >= oldRevs.count || oldRevs[i] != newRevs[i] {
                changedIndices.append(i)
            }
            guard !changedIndices.isEmpty else { return }

            // Rebind only the changed visible cells and let `UIHostingConfiguration` + UIKit's
            // `selfSizingInvalidation = .enabledIncludingConstraints` measure ONCE after SwiftUI
            // flushes the updated `@Observable` view tree (calling `invalidateIntrinsicContentSize`
            // manually before flush forces a redundant second pre-flush measurement pass).
            for idx in changedIndices {
                let path = IndexPath(item: idx, section: 0)
                guard let cell = cv.cellForItem(at: path) as? CantripTranscriptHostingCell else { continue }
                #if DEBUG
                let _bindStart = CantripSmoothnessProbe.isEnabled ? CACurrentMediaTime() : 0
                #endif
                cell.bind(row: newRows[idx], effectiveRevision: newRevs[idx], env: env, envSignature: envSignature)
                #if DEBUG
                if _bindStart > 0 {
                    CantripSmoothnessProbe.shared.recordPhase("cellBind", ms: (CACurrentMediaTime() - _bindStart) * 1000)
                }
                #endif
            }
            if forceRebind {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layout.invalidateLayout()
                if !isUserActivelyScrolling(cv) {
                    cv.layoutIfNeeded()
                }
                CATransaction.commit()
            }
        }

        private func applySynchronousPrepend(
            newRows: [CantripTranscriptRow],
            newRevs: [Int],
            anchor: VisibleAnchor,
            newAnchorIndex: Int,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            let wasDragging = cv.isDragging
            let wasDecelerating = cv.isDecelerating
            let oldOffsetY = cv.contentOffset.y

            self.rows = newRows
            self.effectiveRevisions = newRevs
            followsBottom = false

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                layout.applyItems(newRows, revisions: newRevs, boundsWidth: cv.bounds.width)
                let newAnchorMinY = newAnchorIndex < layout.frames.count
                    ? layout.frames[newAnchorIndex].minY
                    : 0
                let targetOffsetY = CantripTranscriptPrependMath.anchoredOffsetY(
                    anchorVisualY: anchor.visualY,
                    newAnchorMinY: newAnchorMinY,
                    minOffsetY: minOffsetY(in: cv),
                    maxOffsetY: maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
                )
                let deltaY = targetOffsetY - oldOffsetY

                cv.reloadData()
                // Shift viewport origin BEFORE layoutIfNeeded so UIKit dequeues only the visible
                // anchored cells and never flashes the newly prepended top rows!
                shiftOffsetPreservingMomentum(
                    to: targetOffsetY,
                    deltaY: deltaY,
                    wasDragging: wasDragging,
                    wasDecelerating: wasDecelerating,
                    in: cv
                )
                cv.layoutIfNeeded()

                // Measure visible anchored cells right away so any subtle height adjustment is
                // absorbed inside this exact same CoreAnimation commit!
                if let settledFrame = layout.frame(for: anchor.id) {
                    let finalTarget = CantripTranscriptPrependMath.anchoredOffsetY(
                        anchorVisualY: anchor.visualY,
                        newAnchorMinY: settledFrame.minY,
                        minOffsetY: minOffsetY(in: cv),
                        maxOffsetY: maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
                    )
                    if abs(finalTarget - cv.contentOffset.y) > 0.5 {
                        shiftOffsetPreservingMomentum(
                            to: finalTarget,
                            deltaY: finalTarget - cv.contentOffset.y,
                            wasDragging: wasDragging,
                            wasDecelerating: wasDecelerating,
                            in: cv
                        )
                    }
                    #if DEBUG
                    if CantripSmoothnessProbe.isEnabled {
                        let afterScreenY = settledFrame.minY - cv.contentOffset.y
                        CantripSmoothnessProbe.shared.recordPrependAnchorSample(
                            beforeScreenY: anchor.visualY,
                            afterScreenY: afterScreenY
                        )
                    }
                    #endif
                }
            }
            CATransaction.commit()

            // Chain the next page quietly if the reader is still heading upward with less than
            // `prefetchDistance` above them.
            if readingHistory {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let cv = self.collectionView else { return }
                    if CantripTranscriptPrefetchPolicy.shouldContinueAfterPrepend(
                        readingHistory: self.readingHistory,
                        currentOffsetY: cv.contentOffset.y,
                        topInset: cv.adjustedContentInset.top,
                        visibleHeight: self.viewportHeight(in: cv)
                    ) {
                        self.loadOlder()
                    }
                }
            }
        }

        private func applyTailAppend(
            oldRevs: [Int],
            newRows: [CantripTranscriptRow],
            newRevs: [Int],
            env: CantripTranscriptEnvironmentSnapshot,
            envSignature: Int,
            forceRebind: Bool,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            let oldCount = oldRevs.count
            let newCount = newRows.count
            self.rows = newRows
            self.effectiveRevisions = newRevs

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                layout.applyItems(newRows, revisions: newRevs, boundsWidth: cv.bounds.width)
                let inserted = (oldCount..<newCount).map { IndexPath(item: $0, section: 0) }
                cv.insertItems(at: inserted)

                // Rebind any existing visible cell whose content changed alongside the append.
                for idx in 0..<oldCount where forceRebind || oldRevs[idx] != newRevs[idx] {
                    let path = IndexPath(item: idx, section: 0)
                    if let cell = cv.cellForItem(at: path) as? CantripTranscriptHostingCell {
                        cell.bind(row: newRows[idx], effectiveRevision: newRevs[idx], env: env, envSignature: envSignature)
                        if let measured = cell.measureHeight(forWidth: layout.contentWidth) {
                            _ = layout.updateMeasuredHeight(measured, at: idx)
                        }
                    }
                }
                if sendStage.isActive {
                    updateSendStageForCurrentLayout(in: cv, layout: layout)
                }
                layout.invalidateLayout()
                cv.layoutIfNeeded()

                // Measure newly visible appended cells synchronously (skipping unchanged cached rows)
                // so bottom-pinning lands on exact real height without a delayed second hop.
                remeasureVisibleCells(in: cv, layout: layout, adjustForAnchor: nil, skipExactCached: true)
                if sendStage.isActive {
                    updateSendStageForCurrentLayout(in: cv, layout: layout)
                    layout.invalidateLayout()
                    cv.layoutIfNeeded()
                }
                if followsBottom && !isUserActivelyScrolling(cv) && !sendStage.isHoldingPromptAtTop && pendingSendAnchorID == nil {
                    pinToBottomSynchronously(in: cv)
                }
            }
            CATransaction.commit()
        }

        private func applyGeneralReload(
            newRows: [CantripTranscriptRow],
            newRevs: [Int],
            anchor: VisibleAnchor?,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            let wasDragging = cv.isDragging
            let wasDecelerating = cv.isDecelerating
            let activelyScrolling = isUserActivelyScrolling(cv)
            let shouldPinToBottom = followsBottom
                && !activelyScrolling
                && !sendStage.isHoldingPromptAtTop
                && pendingSendAnchorID == nil

            self.rows = newRows
            self.effectiveRevisions = newRevs
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            UIView.performWithoutAnimation {
                layout.applyItems(newRows, revisions: newRevs, boundsWidth: cv.bounds.width)
                if sendStage.isActive {
                    updateSendStageForCurrentLayout(in: cv, layout: layout)
                }
                cv.reloadData()
                if shouldPinToBottom, cv.bounds.height > 1, !newRows.isEmpty {
                    // Position viewport at the bottom BEFORE layoutIfNeeded so empty->loaded tab
                    // opens never wastefully instantiate off-screen top rows.
                    let bottomY = maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
                    isProgrammaticScroll = true
                    var b = cv.bounds
                    b.origin.y = bottomY
                    cv.bounds = b
                    lastOffsetY = cv.contentOffset.y
                    isProgrammaticScroll = false
                } else if let anchor, let preFrame = layout.frame(for: anchor.id), cv.bounds.height > 1 {
                    // Position viewport at the preserved reading anchor BEFORE layoutIfNeeded while
                    // preserving finger pan tracking and 120Hz deceleration momentum.
                    let preTarget = CantripTranscriptPrependMath.anchoredOffsetY(
                        anchorVisualY: anchor.visualY,
                        newAnchorMinY: preFrame.minY,
                        minOffsetY: minOffsetY(in: cv),
                        maxOffsetY: maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
                    )
                    shiftOffsetPreservingMomentum(
                        to: preTarget,
                        deltaY: preTarget - cv.contentOffset.y,
                        wasDragging: wasDragging,
                        wasDecelerating: wasDecelerating,
                        in: cv
                    )
                }
                cv.layoutIfNeeded()
                if shouldPinToBottom {
                    remeasureVisibleCells(in: cv, layout: layout, adjustForAnchor: nil, skipExactCached: true)
                    pinToBottomSynchronously(in: cv)
                    hasCompletedInitialBottomAnchor = hasCompletedInitialBottomAnchor || !newRows.isEmpty
                } else if let anchor {
                    remeasureVisibleCells(in: cv, layout: layout, adjustForAnchor: nil, skipExactCached: true)
                    if let newFrame = layout.frame(for: anchor.id) {
                        let target = CantripTranscriptPrependMath.anchoredOffsetY(
                            anchorVisualY: anchor.visualY,
                            newAnchorMinY: newFrame.minY,
                            minOffsetY: minOffsetY(in: cv),
                            maxOffsetY: maxOffsetY(in: cv, contentHeight: layout.totalContentHeight)
                        )
                        if abs(target - cv.contentOffset.y) > 0.5 {
                            shiftOffsetPreservingMomentum(
                                to: target,
                                deltaY: target - cv.contentOffset.y,
                                wasDragging: wasDragging,
                                wasDecelerating: wasDecelerating,
                                in: cv
                            )
                        }
                    }
                }
            }
            CATransaction.commit()
        }

        // MARK: - Send-to-Top Stage & Navigation

        private func armSendPromptStage(
            anchorID: AnyHashable?,
            wasEmpty: Bool,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            followsBottom = true
            userInteracted = true
            readingHistory = false
            var nextStage = TranscriptSendStageState()
            nextStage.beginSend(
                priorRealContentHeight: layout.realContentHeight,
                viewportHeight: viewportHeight(in: cv),
                wasEmpty: wasEmpty,
                anchorID: anchorID
            )
            sendStage = nextStage
            layout.setSendStageSpacerHeight(nextStage.spacerHeight)
            pendingSendAnchorID = anchorID
            pendingSendAnimated = !(envSnapshot?.reduceMotion ?? false)
        }

        private func updateSendStageForCurrentLayout(
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            let visibleMaxY = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
            var nextStage = sendStage
            nextStage.updateLayout(
                realContentHeight: layout.realContentHeight,
                viewportHeight: viewportHeight(in: cv),
                visibleMaxY: visibleMaxY
            )
            sendStage = nextStage
            layout.setSendStageSpacerHeight(nextStage.spacerHeight)
        }

        private func performSendPromptScroll(
            anchorID: AnyHashable?,
            animated: Bool,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            let targetY: CGFloat
            if let anchorID, let frame = layout.frame(for: anchorID) {
                targetY = frame.minY - TranscriptSendStagePolicy.topMargin - cv.adjustedContentInset.top
            } else {
                targetY = sendStage.baselineContentHeight - TranscriptSendStagePolicy.topMargin - cv.adjustedContentInset.top
            }
            let clamped = min(max(minOffsetY(in: cv), targetY), maxOffsetY(in: cv))
            if animated {
                isProgrammaticScroll = true
                UIView.animate(
                    withDuration: 0.34,
                    delay: 0,
                    usingSpringWithDamping: 1.0,
                    initialSpringVelocity: 0,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    cv.contentOffset = CGPoint(x: cv.contentOffset.x, y: clamped)
                } completion: { [weak self] _ in
                    self?.isProgrammaticScroll = false
                    self?.lastOffsetY = cv.contentOffset.y
                }
            } else {
                performProgrammaticOffset(clamped, in: cv, animated: false)
            }
        }

        private func scrollToLatest(in cv: UICollectionView, layout: CantripTranscriptCollectionLayout) {
            pendingSendAnchorID = nil
            readingHistory = false
            if sendStage.isActive || sendStage.spacerHeight > 0 {
                sendStage.reset()
                layout.setSendStageSpacerHeight(0)
                layout.invalidateLayout()
                cv.layoutIfNeeded()
            }
            followsBottom = true
            pinToBottomSynchronously(in: cv)
        }

        private func jumpToItem(
            id: AnyHashable,
            animated: Bool,
            in cv: UICollectionView,
            layout: CantripTranscriptCollectionLayout
        ) {
            guard let frame = layout.frame(for: id) else { return }
            pendingSendAnchorID = nil
            readingHistory = false
            if sendStage.isActive || sendStage.spacerHeight > 0 {
                sendStage.reset()
                layout.setSendStageSpacerHeight(0)
                layout.invalidateLayout()
                cv.layoutIfNeeded()
            }
            followsBottom = false
            userInteracted = true
            let vpHeight = viewportHeight(in: cv)
            let centeredY = frame.midY - (vpHeight / 2) - cv.adjustedContentInset.top
            performProgrammaticOffset(centeredY, in: cv, animated: animated)
        }

        // MARK: - UICollectionViewDataSource

        func numberOfSections(in collectionView: UICollectionView) -> Int { 1 }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            rows.count
        }

        func collectionView(
            _ collectionView: UICollectionView,
            cellForItemAt indexPath: IndexPath
        ) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(
                withReuseIdentifier: CantripTranscriptHostingCell.reuseIdentifier,
                for: indexPath
            ) as! CantripTranscriptHostingCell
            if indexPath.item < rows.count, let env = envSnapshot {
                let row = rows[indexPath.item]
                let effRev = indexPath.item < effectiveRevisions.count
                    ? effectiveRevisions[indexPath.item]
                    : row.revision
                let exactCache = layout?.exactCachedHeight(for: row.id, revision: effRev)
                cell.bind(
                    row: row,
                    effectiveRevision: effRev,
                    env: env,
                    envSignature: envSignature,
                    exactCachedHeight: exactCache?.height,
                    exactCachedWidth: exactCache?.width
                )
            }
            return cell
        }

        // MARK: - UIScrollViewDelegate

        @objc func handlePanGesture(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                userInteracted = true
                hasCompletedInitialBottomAnchor = true
                pendingSendAnchorID = nil
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            #if DEBUG
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.setScrollingActive(true)
            }
            #endif
            userIsScrolling = true
            bottomFollow.beginUserDrag()
            userInteracted = true
            hasCompletedInitialBottomAnchor = true
            isProgrammaticScroll = false
            pendingSendAnchorID = nil
            pendingLayoutOffsetAdjustmentY = 0
            lastOffsetY = scrollView.contentOffset.y
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let cv = collectionView, let layout else { return }
            let currentY = scrollView.contentOffset.y
            var prevY = lastOffsetY ?? currentY
            if abs(pendingLayoutOffsetAdjustmentY) > 0.001 {
                // Strip layout-driven self-sizing offset compensation so UIKit shifting
                // `contentOffset.y` to keep visible text anchored is never misclassified as
                // a downward/upward user gesture.
                prevY += pendingLayoutOffsetAdjustmentY
                pendingLayoutOffsetAdjustmentY = 0
            }
            lastOffsetY = currentY
            if isProgrammaticScroll { return }

            let minY = minOffsetY(in: cv)
            let maxY = maxOffsetY(in: cv)
            let distBottom = max(0, maxY - currentY)
            let topInset = cv.adjustedContentInset.top
            let vpHeight = viewportHeight(in: cv)
            let activeScroll = isUserActivelyScrolling(cv)

            let userDriven = activeScroll
                || (currentY < prevY - 0.5 && distBottom > 1.0)

            if activeScroll {
                let oldFollow = bottomFollow.followsBottom
                let movedUp = bottomFollow.handleScrollTick(
                    previousOffsetY: prevY,
                    currentOffsetY: currentY,
                    minOffsetY: minY,
                    maxOffsetY: maxY,
                    isUserActive: true
                )
                if bottomFollow.followsBottom != oldFollow {
                    scheduleFollowStateNotification()
                }
                if bottomFollow.followsBottom {
                    readingHistory = false
                }
                if (movedUp || distBottom >= TranscriptFollowPolicy.farFromBottomDistance),
                   sendStage.isActive && !sendStage.userScrolledAway {
                    let visibleMaxY = currentY + cv.bounds.height - cv.adjustedContentInset.bottom
                    var nextStage = sendStage
                    nextStage.handleUserScroll(visibleMaxY: visibleMaxY, realContentHeight: layout.realContentHeight)
                    // Defer any spacerHeight collapse until `finishUserScroll` so contentSize
                    // never shocks mid-drag.
                    sendStage = nextStage
                }
            }

            if !isProgrammaticScroll {
                readingHistory = CantripTranscriptPrefetchPolicy.isReadingHistory(
                    was: readingHistory,
                    previousOffsetY: prevY,
                    currentOffsetY: currentY,
                    topInset: topInset,
                    distanceFromBottom: distBottom,
                    userDriven: userDriven
                )
                if CantripTranscriptPrefetchPolicy.shouldLoad(
                    readingHistory: readingHistory,
                    previousOffsetY: prevY,
                    currentOffsetY: currentY,
                    topInset: topInset,
                    visibleHeight: vpHeight,
                    userDriven: userDriven
                ) {
                    loadOlder()
                }
            }
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate {
                finishUserScroll(scrollView)
                #if DEBUG
                if CantripSmoothnessProbe.isEnabled {
                    CantripSmoothnessProbe.shared.setScrollingActive(false)
                }
                #endif
            }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishUserScroll(scrollView)
            #if DEBUG
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.setScrollingActive(false)
            }
            #endif
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            let wasProgrammatic = isProgrammaticScroll
            isProgrammaticScroll = false
            guard let cv = collectionView else { return }
            if !wasProgrammatic, readingHistory {
                if CantripTranscriptPrefetchPolicy.shouldContinueAfterPrepend(
                    readingHistory: true,
                    currentOffsetY: cv.contentOffset.y,
                    topInset: cv.adjustedContentInset.top,
                    visibleHeight: viewportHeight(in: cv)
                ) {
                    loadOlder()
                }
            }
        }

        func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
            userInteracted = true
            isProgrammaticScroll = false
            readingHistory = true
            followsBottom = false
            return true
        }

        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
            guard let cv = collectionView else { return }
            followsBottom = false
            readingHistory = true
            if CantripTranscriptPrefetchPolicy.shouldContinueAfterPrepend(
                readingHistory: true,
                currentOffsetY: cv.contentOffset.y,
                topInset: cv.adjustedContentInset.top,
                visibleHeight: viewportHeight(in: cv)
            ) {
                loadOlder()
            }
        }

        private func finishUserScroll(_ scrollView: UIScrollView) {
            userIsScrolling = false
            guard let cv = collectionView, let layout else { return }
            if sendStage.userScrolledAway {
                let visibleMaxY = cv.contentOffset.y + cv.bounds.height - cv.adjustedContentInset.bottom
                var nextStage = sendStage
                nextStage.updateLayout(
                    realContentHeight: layout.realContentHeight,
                    viewportHeight: viewportHeight(in: cv),
                    visibleMaxY: visibleMaxY
                )
                if nextStage != sendStage {
                    sendStage = nextStage
                    layout.setSendStageSpacerHeight(nextStage.spacerHeight)
                    layout.invalidateLayout()
                }
            }
            let oldFollow = bottomFollow.followsBottom
            bottomFollow.finishUserScroll(
                currentOffsetY: cv.contentOffset.y,
                minOffsetY: minOffsetY(in: cv),
                maxOffsetY: maxOffsetY(in: cv)
            )
            if bottomFollow.followsBottom != oldFollow {
                scheduleFollowStateNotification()
            }
            if bottomFollow.followsBottom {
                readingHistory = false
            }
        }
    }
}

#endif
