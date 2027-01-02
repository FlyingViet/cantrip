import AppKit
import Observation
import SwiftUI

// MARK: - macOS Environment Snapshot & Bridge

/// Snapshot of custom SwiftUI environment values bridged across the `NSViewRepresentable` ->
/// `NSHostingView` boundary into every mounted virtualized macOS transcript row.
struct CantripMacTranscriptEnvironmentSnapshot {
    let stepDetails: (@MainActor (CantripRemoteStepRef) async throws -> CantripRemoteActivity)?
    let proseMaxWidth: CGFloat?
    let mentionLinks: CantripMentionLinks?
    let workNotesExpanded: Bool
    let automatedNoticesExpanded: Bool
    let cardActions: CantripCardActionContext?
    let hostMascot: CantripHostMascotStore?
    let privateMascot: CantripPrivateMascot?
    let privateMascotError: String?
    let displayTraits: ChatDisplayTraits
    let macOpenSettings: (@MainActor () -> Void)?
    let macPresentsRemoteSheets: Bool
    let openURL: OpenURLAction
    let colorScheme: ColorScheme
    let dynamicTypeSize: DynamicTypeSize
    let reduceMotion: Bool

    init(from env: EnvironmentValues) {
        stepDetails = env.cantripStepDetails
        proseMaxWidth = env.cantripProseMaxWidth
        mentionLinks = env.cantripMentionLinks
        workNotesExpanded = env.cantripWorkNotesExpanded
        automatedNoticesExpanded = env.cantripAutomatedNoticesExpanded
        cardActions = env.cantripCardActions
        hostMascot = env.cantripHostMascot
        privateMascot = env.cantripPrivateMascot
        privateMascotError = env.cantripPrivateMascotError
        displayTraits = env.chatDisplayTraits
        macOpenSettings = env.macOpenSettings
        macPresentsRemoteSheets = env.macPresentsRemoteSheets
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
        hasher.combine(colorScheme == .dark)
        hasher.combine(dynamicTypeSize)
        hasher.combine(reduceMotion)
        hasher.combine(privateMascotError)
        hasher.combine(stepDetails != nil)
        hasher.combine(mentionLinks?.openable)
        hasher.combine(cardActions != nil)
        hasher.combine(macOpenSettings != nil)
        hasher.combine(macPresentsRemoteSheets)
        return hasher.finalize()
    }
}

private struct CantripMacTranscriptEnvironmentBridge: ViewModifier {
    let snapshot: CantripMacTranscriptEnvironmentSnapshot

    func body(content: Content) -> some View {
        content
            .environment(\.cantripStepDetails, snapshot.stepDetails)
            .environment(\.cantripProseMaxWidth, snapshot.proseMaxWidth)
            .environment(\.cantripMentionLinks, snapshot.mentionLinks)
            .environment(\.cantripWorkNotesExpanded, snapshot.workNotesExpanded)
            .environment(\.cantripAutomatedNoticesExpanded, snapshot.automatedNoticesExpanded)
            .environment(\.cantripCardActions, snapshot.cardActions)
            .environment(\.cantripHostMascot, snapshot.hostMascot)
            .environment(\.cantripPrivateMascot, snapshot.privateMascot)
            .environment(\.cantripPrivateMascotError, snapshot.privateMascotError)
            .environment(\.chatDisplayTraits, snapshot.displayTraits)
            .environment(\.macOpenSettings, snapshot.macOpenSettings)
            .environment(\.macPresentsRemoteSheets, snapshot.macPresentsRemoteSheets)
            .environment(\.openURL, snapshot.openURL)
            .environment(\.colorScheme, snapshot.colorScheme)
            .environment(\.dynamicTypeSize, snapshot.dynamicTypeSize)
    }
}

// MARK: - Hosted Row Box & View

@MainActor
@Observable
private final class CantripMacRowBox {
    var itemID: AnyHashable
    var revision: Int
    var envSignature: Int
    var contentWidth: CGFloat
    var env: CantripMacTranscriptEnvironmentSnapshot
    var content: AnyView

    init(
        itemID: AnyHashable,
        revision: Int,
        envSignature: Int,
        contentWidth: CGFloat,
        env: CantripMacTranscriptEnvironmentSnapshot,
        content: AnyView
    ) {
        self.itemID = itemID
        self.revision = revision
        self.envSignature = envSignature
        self.contentWidth = contentWidth
        self.env = env
        self.content = content
    }
}

private struct CantripMacRowHostView: View {
    let box: CantripMacRowBox
    let onHeightChanged: (AnyHashable, CGFloat) -> Void

    var body: some View {
        box.content
            .modifier(CantripMacTranscriptEnvironmentBridge(snapshot: box.env))
            .textSelection(.enabled)
            .id(box.itemID)
            .frame(width: max(1, box.contentWidth), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newHeight in
                guard newHeight.isFinite, newHeight >= 1 else { return }
                onHeightChanged(box.itemID, newHeight)
            }
    }
}

private final class CantripMacRowHostingView: NSHostingView<CantripMacRowHostView> {
    var onIntrinsicSizeInvalidated: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onIntrinsicSizeInvalidated?()
    }
}

// MARK: - Flipped Document View & Scroll View

/// Flipped AppKit document view that hosts only the visible+overscan transcript rows.
/// Offscreen rows are removed from superview and released so their `NSTextView` trees deallocate.
final class CantripMacTranscriptDocumentView: NSView {
    override var isFlipped: Bool { true }

    /// Diagnostic counters exposed internally for layout/virtualization unit tests.
    var onInspectMetrics: (() -> Metrics)?

    struct Metrics {
        let totalRowCount: Int
        let mountedRowCount: Int
        let mountedRowIDs: [AnyHashable]
        let isFollowingBottom: Bool
        let sendStageSpacerHeight: CGFloat
    }

    var totalRowCount: Int { onInspectMetrics?().totalRowCount ?? 0 }
    var mountedRowCount: Int { onInspectMetrics?().mountedRowCount ?? 0 }
    var mountedRowIDs: [AnyHashable] { onInspectMetrics?().mountedRowIDs ?? [] }
    var isFollowingBottom: Bool { onInspectMetrics?().isFollowingBottom ?? true }
    var sendStageSpacerHeight: CGFloat { onInspectMetrics?().sendStageSpacerHeight ?? 0 }

    /// Counts all live `NSTextView` instances currently mounted in this document view's hierarchy.
    var liveTextViewCount: Int {
        Self.countTextViews(in: self)
    }

    private static func countTextViews(in view: NSView) -> Int {
        var total = view is NSTextView ? 1 : 0
        for subview in view.subviews {
            total += countTextViews(in: subview)
        }
        return total
    }
}

private final class CantripMacTranscriptScrollView: NSScrollView {
    var onDidLayout: (() -> Void)?
    var onDiscreteScrollWheelEnded: (() -> Void)?

    override func layout() {
        super.layout()
        onDidLayout?()
    }

    override func scrollWheel(with event: NSEvent) {
        super.scrollWheel(with: event)
        if event.phase.isEmpty && event.momentumPhase.isEmpty {
            onDiscreteScrollWheelEnded?()
        }
    }
}

// MARK: - Public SwiftUI Entry Point

/// Virtualized AppKit `NSScrollView` chat transcript container for macOS Cantrip Home & tabs.
/// Mounts only visible+overscan `NSHostingView` rows and unmounts offscreen turns so their
/// `NSTextView` / `NSTextStorage` / `NSLayoutManager` trees deallocate immediately, while
/// preserving bottom-follow, upward history prepend anchoring, jump-to-turn, send-prompt staging,
/// native text selection, links, and Copy Table.
struct CantripMacTranscriptView: View {
    let rows: [CantripTranscriptRow]
    var scrollRequest: Int = 0
    var sendPromptNonce: Int = 0
    var sendPromptAnchorID: AnyHashable? = nil
    var sendPromptWasEmpty: Bool = false
    var scrollToTargetID: AnyHashable? = nil
    var scrollToTargetNonce: Int = 0
    var prependRevision: Int = 0
    var prependAnchorID: AnyHashable? = nil
    var horizontalMargin: CGFloat = 0
    var maxContentWidth: CGFloat? = nil
    var verticalPadding: CGFloat = 16
    var loadOlder: () -> Void = {}
    var onFollowStateChanged: ((Bool) -> Void)? = nil
    var onReturnedToBottomIdle: (() -> Void)? = nil

    @State private var showLatestButton = false
    @State private var manualLatestNonce = 0

    var body: some View {
        CantripMacTranscriptRepresentable(
            rows: rows,
            scrollRequest: scrollRequest + manualLatestNonce,
            sendPromptNonce: sendPromptNonce,
            sendPromptAnchorID: sendPromptAnchorID,
            sendPromptWasEmpty: sendPromptWasEmpty,
            scrollToTargetID: scrollToTargetID,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision,
            prependAnchorID: prependAnchorID,
            horizontalMargin: horizontalMargin,
            maxContentWidth: maxContentWidth,
            verticalPadding: verticalPadding,
            loadOlder: loadOlder,
            onFollowStateChange: { following in
                let shouldShow = !following
                if showLatestButton != shouldShow {
                    showLatestButton = shouldShow
                }
                onFollowStateChanged?(following)
            },
            onReturnedToBottomIdle: {
                onReturnedToBottomIdle?()
            }
        )
        .overlay(alignment: .bottomTrailing) {
            Button { manualLatestNonce += 1 } label: {
                Label("Latest", systemImage: "arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!showLatestButton)
            .accessibilityLabel("Scroll to latest message")
            .accessibilityHidden(!showLatestButton)
            .padding()
            .opacity(showLatestButton ? 1 : 0)
            .scaleEffect(showLatestButton ? 1 : 0.92)
            .allowsHitTesting(showLatestButton)
            .animation(.easeOut(duration: 0.16), value: showLatestButton)
        }
    }
}

// MARK: - NSViewRepresentable & Virtualization Coordinator

private struct CantripMacTranscriptRepresentable: NSViewRepresentable {
    let rows: [CantripTranscriptRow]
    let scrollRequest: Int
    let sendPromptNonce: Int
    let sendPromptAnchorID: AnyHashable?
    let sendPromptWasEmpty: Bool
    let scrollToTargetID: AnyHashable?
    let scrollToTargetNonce: Int
    let prependRevision: Int
    let prependAnchorID: AnyHashable?
    let horizontalMargin: CGFloat
    let maxContentWidth: CGFloat?
    let verticalPadding: CGFloat
    let loadOlder: () -> Void
    let onFollowStateChange: (Bool) -> Void
    let onReturnedToBottomIdle: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            loadOlder: loadOlder,
            onFollowStateChange: onFollowStateChange,
            onReturnedToBottomIdle: onReturnedToBottomIdle
        )
    }

    func makeNSView(context: Context) -> CantripMacTranscriptScrollView {
        let scrollView = CantripMacTranscriptScrollView(frame: .zero)
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        scrollView.setAccessibilityIdentifier("cantrip.transcript")

        let documentView = CantripMacTranscriptDocumentView(frame: .zero)
        scrollView.documentView = documentView

        let coordinator = context.coordinator
        coordinator.attach(scrollView: scrollView, documentView: documentView)

        let env = CantripMacTranscriptEnvironmentSnapshot(from: context.environment)
        coordinator.applyInitialState(
            rows: rows,
            env: env,
            horizontalMargin: horizontalMargin,
            maxContentWidth: maxContentWidth,
            verticalPadding: verticalPadding,
            scrollRequest: scrollRequest,
            sendPromptNonce: sendPromptNonce,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision
        )
        return scrollView
    }

    func updateNSView(_ scrollView: CantripMacTranscriptScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.loadOlder = loadOlder
        coordinator.onFollowStateChange = onFollowStateChange
        coordinator.onReturnedToBottomIdle = onReturnedToBottomIdle

        let env = CantripMacTranscriptEnvironmentSnapshot(from: context.environment)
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
            scrollToTargetID: scrollToTargetID,
            scrollToTargetNonce: scrollToTargetNonce,
            prependRevision: prependRevision,
            prependAnchorID: prependAnchorID
        )
    }

    static func dismantleNSView(_ scrollView: CantripMacTranscriptScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject {
        var loadOlder: () -> Void
        var onFollowStateChange: (Bool) -> Void
        var onReturnedToBottomIdle: () -> Void

        private weak var scrollView: CantripMacTranscriptScrollView?
        private weak var documentView: CantripMacTranscriptDocumentView?

        private struct MountedRow {
            let itemID: AnyHashable
            let box: CantripMacRowBox
            let hostingView: CantripMacRowHostingView
            var effectiveRevision: Int
            var envSignature: Int
            var measuredWidth: CGFloat
        }

        private struct VisibleAnchor {
            let id: AnyHashable
            let oldIndex: Int
            let visualY: CGFloat
        }

        private var rows: [CantripTranscriptRow] = []
        private var effectiveRevisions: [Int] = []
        private var rowIndexByID: [AnyHashable: Int] = [:]
        private var nextRevision = 0
        private var envSnapshot: CantripMacTranscriptEnvironmentSnapshot?
        private var envSignature = 0

        // Layout state (mirrors CantripTranscriptCollectionLayout).
        private let heightCache = CantripTranscriptHeightCache()
        private let horizontalPadding: CGFloat = 16
        private let rowSpacing: CGFloat = ChatTranscriptLayout.rowSpacing
        private var horizontalMargin: CGFloat = 0
        private var maxContentWidth: CGFloat? = nil
        private var verticalPadding: CGFloat = 16
        private var heights: [CGFloat] = []
        private var frames: [CGRect] = []
        private var measuredIDsAtCurrentWidth: Set<AnyHashable> = []
        private var realContentHeight: CGFloat = 0
        private var totalContentHeight: CGFloat = 0
        private var contentWidth: CGFloat = 0
        private var leadingX: CGFloat = 16
        private var lastBoundsWidth: CGFloat = 0
        private var lastClipViewSize: CGSize = .zero

        // Virtualized row mount table keyed by row ID so prepends/trims keep visible rows alive.
        private var mountedByID: [AnyHashable: MountedRow] = [:]
        private var pendingRemeasureIDs: Set<AnyHashable> = []
        private var deferredRemeasureScheduled = false
        private var isReconcilingLayout = false

        // Follow / scroll / history state.
        private var bottomFollow = CantripTranscriptBottomFollowState()
        private var lastNotifiedFollowsBottom = true
        private var pendingFollowNotification = false
        private var pendingIdleBottomCallback = false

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

        private var holdsLatest = true
        private var isLiveScrolling = false
        private var userInteracted = false
        private var readingHistory = false
        private var isProgrammaticScroll = false
        private var isAnimatingProgrammaticScroll = false
        private var animatedScrollDestinationY: CGFloat? = nil
        private var hasCompletedInitialBottomAnchor = false
        private var lastOffsetY: CGFloat?

        // Send-to-top stage state.
        private var sendStage = TranscriptSendStageState()
        private var pendingSendAnchorID: AnyHashable?
        private var pendingSendAnimated = false

        // Request nonce tracking.
        private var lastScrollRequest = 0
        private var lastSendPromptNonce = 0
        private var lastJumpNonce = 0
        private var lastPrependRevision = 0

        private var observers: [NSObjectProtocol] = []

        init(
            loadOlder: @escaping () -> Void,
            onFollowStateChange: @escaping (Bool) -> Void,
            onReturnedToBottomIdle: @escaping () -> Void
        ) {
            self.loadOlder = loadOlder
            self.onFollowStateChange = onFollowStateChange
            self.onReturnedToBottomIdle = onReturnedToBottomIdle
        }

        func attach(scrollView: CantripMacTranscriptScrollView, documentView: CantripMacTranscriptDocumentView) {
            self.scrollView = scrollView
            self.documentView = documentView

            documentView.onInspectMetrics = { [weak self] in
                guard let self else {
                    return .init(
                        totalRowCount: 0,
                        mountedRowCount: 0,
                        mountedRowIDs: [],
                        isFollowingBottom: true,
                        sendStageSpacerHeight: 0
                    )
                }
                return .init(
                    totalRowCount: self.rows.count,
                    mountedRowCount: self.mountedByID.count,
                    mountedRowIDs: Array(self.mountedByID.keys),
                    isFollowingBottom: self.followsBottom,
                    sendStageSpacerHeight: self.sendStage.spacerHeight
                )
            }

            scrollView.onDidLayout = { [weak self] in
                self?.handleScrollViewLayout()
            }
            scrollView.onDiscreteScrollWheelEnded = { [weak self] in
                self?.handleDiscreteScrollSettled()
            }

            let nc = NotificationCenter.default
            let clipView = scrollView.contentView
            observers.append(nc.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleClipViewBoundsChanged() }
            })
            observers.append(nc.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleScrollViewLayout() }
            })
            observers.append(nc.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleWillStartLiveScroll() }
            })
            observers.append(nc.addObserver(
                forName: NSScrollView.didLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDidLiveScroll() }
            })
            observers.append(nc.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleDidEndLiveScroll() }
            })
        }

        func detach() {
            let nc = NotificationCenter.default
            for token in observers { nc.removeObserver(token) }
            observers.removeAll()
            unmountAllRows()
            documentView?.onInspectMetrics = nil
            scrollView?.onDidLayout = nil
            scrollView?.onDiscreteScrollWheelEnded = nil
        }

        // MARK: - Initial State & SwiftUI Updates

        func applyInitialState(
            rows: [CantripTranscriptRow],
            env: CantripMacTranscriptEnvironmentSnapshot,
            horizontalMargin: CGFloat,
            maxContentWidth: CGFloat?,
            verticalPadding: CGFloat,
            scrollRequest: Int,
            sendPromptNonce: Int,
            scrollToTargetNonce: Int,
            prependRevision: Int
        ) {
            self.rows = rows
            self.effectiveRevisions = computeEffectiveRevisions(oldRows: [], newRows: rows)
            rebuildIndexMap()
            self.envSnapshot = env
            self.envSignature = env.visualSignature
            self.horizontalMargin = horizontalMargin
            self.maxContentWidth = maxContentWidth
            self.verticalPadding = verticalPadding
            self.lastScrollRequest = scrollRequest
            self.lastSendPromptNonce = sendPromptNonce
            self.lastJumpNonce = scrollToTargetNonce
            self.lastPrependRevision = prependRevision

            if let sv = scrollView, sv.contentView.bounds.width > 1 {
                recomputeMetrics(forBoundsWidth: sv.contentView.bounds.width)
                syncDocumentSize()
                if sv.contentView.bounds.height > 1 {
                    prepareInitialBottomAnchorIfNeeded()
                    reconcileViewportAndMeasure(maxPasses: 3)
                }
            }
        }

        func applyUpdate(
            rows newRows: [CantripTranscriptRow],
            env: CantripMacTranscriptEnvironmentSnapshot,
            horizontalMargin: CGFloat,
            maxContentWidth: CGFloat?,
            verticalPadding: CGFloat,
            scrollRequest: Int,
            sendPromptNonce: Int,
            sendPromptAnchorID: AnyHashable?,
            sendPromptWasEmpty: Bool,
            scrollToTargetID: AnyHashable?,
            scrollToTargetNonce: Int,
            prependRevision: Int,
            prependAnchorID: AnyHashable?
        ) {
            guard let sv = scrollView else { return }

            let newEnvSig = env.visualSignature
            let envChanged = newEnvSig != envSignature
            envSnapshot = env
            envSignature = newEnvSig

            let geometryChanged = abs(self.horizontalMargin - horizontalMargin) > 0.5
                || self.maxContentWidth != maxContentWidth
                || abs(self.verticalPadding - verticalPadding) > 0.5
            if geometryChanged {
                self.horizontalMargin = horizontalMargin
                self.maxContentWidth = maxContentWidth
                self.verticalPadding = verticalPadding
            }

            let oldRows = self.rows
            let oldRevs = self.effectiveRevisions
            let newRevs = computeEffectiveRevisions(oldRows: oldRows, newRows: newRows)
            let prependTriggered = prependRevision != lastPrependRevision
            if prependTriggered { lastPrependRevision = prependRevision }

            let sendTriggered = sendPromptNonce != lastSendPromptNonce
            if sendTriggered {
                lastSendPromptNonce = sendPromptNonce
                armSendPromptStage(anchorID: sendPromptAnchorID, wasEmpty: sendPromptWasEmpty)
            }

            let oldIDs = oldRows.map(\.id)
            let newIDs = newRows.map(\.id)
            let boundsWidth = sv.contentView.bounds.width

            if oldIDs == newIDs {
                self.rows = newRows
                self.effectiveRevisions = newRevs
                if geometryChanged && boundsWidth > 1 {
                    let anchor = followsBottom ? nil : captureVisibleAnchor(preferredID: nil)
                    recomputeMetrics(forBoundsWidth: boundsWidth)
                    syncDocumentSize()
                    rebindAndResizeMountedRows(forceRebind: true)
                    reconcileViewportAndMeasure(maxPasses: 2, anchor: anchor)
                } else {
                    updateMountedRowsInPlace(oldRevs: oldRevs, newRows: newRows, newRevs: newRevs, forceRebind: envChanged)
                }
            } else {
                var visibleAnchor = captureVisibleAnchor(preferredID: nil)
                var newAnchorIndex = visibleAnchor.flatMap { anchor in
                    newRows.firstIndex { $0.id == anchor.id }
                }
                if newAnchorIndex == nil, prependTriggered, let fallbackID = prependAnchorID {
                    visibleAnchor = captureVisibleAnchor(preferredID: fallbackID)
                    newAnchorIndex = visibleAnchor.flatMap { anchor in
                        newRows.firstIndex { $0.id == anchor.id }
                    }
                }
                let preserveReader = !followsBottom || isLiveScrolling
                let isPrepend = prependTriggered || (preserveReader && oldRows.count < newRows.count
                    && (newAnchorIndex ?? -1) > (visibleAnchor?.oldIndex ?? -1))

                self.rows = newRows
                self.effectiveRevisions = newRevs
                rebuildIndexMap()

                if boundsWidth > 1 {
                    if isPrepend, let anchor = visibleAnchor, let newIdx = newAnchorIndex {
                        applySynchronousPrepend(anchor: anchor, newAnchorIndex: newIdx, boundsWidth: boundsWidth)
                    } else {
                        applyGeneralReload(
                            anchor: preserveReader ? visibleAnchor : nil,
                            boundsWidth: boundsWidth,
                            forceRebind: envChanged || geometryChanged
                        )
                    }
                }
            }

            if let anchor = pendingSendAnchorID, sendStage.isActive, !sendStage.userScrolledAway, !isLiveScrolling {
                if frame(for: anchor) != nil || newRows.isEmpty {
                    let animated = pendingSendAnimated
                    pendingSendAnchorID = nil
                    performSendPromptScroll(anchorID: anchor, animated: animated)
                }
            } else if sendTriggered, sendPromptAnchorID == nil, sendStage.isActive {
                let animated = pendingSendAnimated
                pendingSendAnchorID = nil
                performSendPromptScroll(anchorID: nil, animated: animated)
            }

            if scrollRequest != lastScrollRequest {
                lastScrollRequest = scrollRequest
                scrollToLatest()
            }

            if scrollToTargetNonce != lastJumpNonce {
                lastJumpNonce = scrollToTargetNonce
                if let targetID = scrollToTargetID {
                    jumpToItem(id: targetID, animated: !env.reduceMotion)
                }
            }
        }

        // MARK: - Metrics & Frame Layout

        private func computeEffectiveRevisions(
            oldRows: [CantripTranscriptRow],
            newRows: [CantripTranscriptRow]
        ) -> [Int] {
            var oldIndices: [AnyHashable: Int] = Dictionary(minimumCapacity: oldRows.count)
            for idx in oldRows.indices { oldIndices[oldRows[idx].id] = idx }
            return newRows.map { row in
                if let idx = oldIndices[row.id], oldRows[idx].hasSameContent(as: row) {
                    return effectiveRevisions[idx]
                }
                nextRevision &+= 1
                return nextRevision
            }
        }

        private func rebuildIndexMap() {
            rowIndexByID.removeAll(keepingCapacity: true)
            for idx in rows.indices {
                rowIndexByID[rows[idx].id] = idx
            }
        }

        private func frame(for id: AnyHashable) -> CGRect? {
            guard let idx = rowIndexByID[id], idx < frames.count else { return nil }
            return frames[idx]
        }

        private func hasMeasuredNonChromeItem(after index: Int) -> Bool {
            let next = index + 1
            guard next >= 0, next < rows.count else { return false }
            for i in next..<rows.count where !rows[i].isChrome {
                if measuredIDsAtCurrentWidth.contains(rows[i].id) { return true }
            }
            return false
        }

        private func recomputeMetrics(forBoundsWidth boundsWidth: CGFloat) {
            let safeWidth = boundsWidth.isFinite && boundsWidth > 0 ? boundsWidth : lastBoundsWidth
            guard safeWidth > 1 else { return }
            lastBoundsWidth = safeWidth
            measuredIDsAtCurrentWidth.removeAll(keepingCapacity: true)

            let sideInset = horizontalPadding + max(0, horizontalMargin)
            let rawInner = max(0, safeWidth - sideInset * 2)
            let resolved = maxContentWidth.map { min(rawInner, $0) } ?? rawInner
            contentWidth = max(1, resolved)
            leadingX = max(sideInset, (safeWidth - contentWidth) / 2)

            heights = zip(rows, effectiveRevisions).map { row, rev in
                if let cached = heightCache.height(for: row.id, width: contentWidth, revision: rev) {
                    if cached.exact { measuredIDsAtCurrentWidth.insert(row.id) }
                    return cached.height
                }
                return row.estimatedHeight
            }
            rebuildAllFrames()
        }

        private func rebuildAllFrames() {
            frames.removeAll(keepingCapacity: true)
            guard !heights.isEmpty else {
                realContentHeight = verticalPadding * 2
                totalContentHeight = realContentHeight + sendStage.spacerHeight
                return
            }
            frames.reserveCapacity(heights.count)
            var y = verticalPadding
            for i in 0..<heights.count {
                let h = heights[i]
                frames.append(CGRect(x: leadingX, y: y, width: contentWidth, height: h))
                y += h
                if i + 1 < heights.count { y += rowSpacing }
            }
            realContentHeight = y + verticalPadding
            totalContentHeight = realContentHeight + sendStage.spacerHeight
        }

        private func rebuildFramesFrom(_ startIndex: Int) {
            guard startIndex >= 0, startIndex < heights.count else { return }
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
            totalContentHeight = realContentHeight + sendStage.spacerHeight
        }

        @discardableResult
        private func updateMeasuredHeight(_ newHeight: CGFloat, at index: Int) -> CGFloat {
            guard index >= 0, index < heights.count, index < rows.count,
                  newHeight.isFinite, newHeight >= 1 else { return 0 }
            let rounded = ceil(newHeight * 2) / 2
            let oldHeight = heights[index]
            let delta = rounded - oldHeight
            let row = rows[index]
            let rev = effectiveRevisions[index]
            measuredIDsAtCurrentWidth.insert(row.id)
            heightCache.store(id: row.id, width: contentWidth, revision: rev, height: rounded)
            guard abs(delta) > 0.5 else { return 0 }
            heights[index] = rounded
            rebuildFramesFrom(index)
            return delta
        }

        // MARK: - Scroll Geometry Helpers

        private var minOffsetY: CGFloat {
            guard let sv = scrollView else { return 0 }
            return -sv.contentView.contentInsets.top
        }

        private func maxOffsetY(contentHeight: CGFloat? = nil) -> CGFloat {
            guard let sv = scrollView else { return 0 }
            let h = contentHeight ?? totalContentHeight
            let insets = sv.contentView.contentInsets
            return max(-insets.top, h - sv.contentView.bounds.height + insets.bottom)
        }

        private var viewportHeight: CGFloat {
            guard let sv = scrollView else { return 0 }
            let insets = sv.contentView.contentInsets
            return max(0, sv.contentView.bounds.height - insets.top - insets.bottom)
        }

        private var currentOffsetY: CGFloat {
            scrollView?.contentView.bounds.origin.y ?? 0
        }

        private func syncDocumentSize() {
            guard let sv = scrollView, let docView = documentView else { return }
            let width = max(1, sv.contentView.bounds.width)
            let height = max(sv.contentView.bounds.height, totalContentHeight)
            let targetSize = CGSize(width: width, height: height)
            guard abs(docView.frame.size.width - targetSize.width) > 0.25
                || abs(docView.frame.size.height - targetSize.height) > 0.25 else { return }
            let wasProgrammatic = isProgrammaticScroll
            isProgrammaticScroll = true
            docView.frame = CGRect(origin: .zero, size: targetSize)
            isProgrammaticScroll = wasProgrammatic
        }

        private func setProgrammaticOffsetY(_ y: CGFloat, animated: Bool = false) {
            guard let sv = scrollView else { return }
            let clamped = min(max(minOffsetY, y), maxOffsetY())
            let current = sv.contentView.bounds.origin.y
            guard abs(clamped - current) > 0.25 else {
                lastOffsetY = current
                return
            }
            isProgrammaticScroll = true
            if animated {
                isAnimatingProgrammaticScroll = true
                animatedScrollDestinationY = clamped
                syncMountedRows()
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.20
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    ctx.allowsImplicitAnimation = true
                    sv.contentView.animator().setBoundsOrigin(NSPoint(x: 0, y: clamped))
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, let sv = self.scrollView else { return }
                        sv.reflectScrolledClipView(sv.contentView)
                        self.isAnimatingProgrammaticScroll = false
                        self.animatedScrollDestinationY = nil
                        self.isProgrammaticScroll = false
                        self.lastOffsetY = sv.contentView.bounds.origin.y
                        self.syncMountedRows()
                    }
                })
            } else {
                animatedScrollDestinationY = nil
                isAnimatingProgrammaticScroll = false
                sv.contentView.scroll(to: NSPoint(x: 0, y: clamped))
                sv.reflectScrolledClipView(sv.contentView)
                isProgrammaticScroll = false
                lastOffsetY = sv.contentView.bounds.origin.y
            }
        }

        private func pinToBottomSynchronously() {
            guard let sv = scrollView, sv.contentView.bounds.height > 1, !isLiveScrolling else { return }
            setProgrammaticOffsetY(maxOffsetY(), animated: false)
        }

        private func captureVisibleAnchor(preferredID: AnyHashable?) -> VisibleAnchor? {
            guard let sv = scrollView, !rows.isEmpty, frames.count == rows.count else { return nil }
            let offsetY = sv.contentView.bounds.origin.y
            let visibleTopY = offsetY + sv.contentView.contentInsets.top
            if let preferredID, let idx = rowIndexByID[preferredID], idx < frames.count {
                return VisibleAnchor(id: preferredID, oldIndex: idx, visualY: frames[idx].minY - offsetY)
            }
            guard let anchorIdx = CantripTranscriptPrependMath.firstVisibleAnchorIndex(
                frames: frames,
                isChrome: rows.map(\.isChrome),
                visibleTopY: visibleTopY
            ) else {
                return nil
            }
            return VisibleAnchor(
                id: rows[anchorIdx].id,
                oldIndex: anchorIdx,
                visualY: frames[anchorIdx].minY - offsetY
            )
        }

        // MARK: - Viewport Virtualization (Mount Visible+Overscan, Unmount Offscreen)

        private func visibleMountIndexRange(for visibleRect: CGRect) -> Range<Int> {
            guard !frames.isEmpty, visibleRect.width > 1, visibleRect.height > 1 else { return 0..<0 }
            let overscan = max(240, min(600, visibleRect.height * 0.65))
            let minY = max(0, visibleRect.minY - overscan)
            let maxY = visibleRect.maxY + overscan

            // Binary search for the first row whose maxY >= minY (O(log N)).
            var lo = 0
            var hi = frames.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if frames[mid].maxY < minY {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            var end = lo
            while end < frames.count && frames[end].minY <= maxY {
                end += 1
            }
            return lo..<end
        }

        private func syncMountedRows(extraDestinationY: CGFloat? = nil) {
            guard let sv = scrollView, let docView = documentView, let env = envSnapshot, contentWidth > 1 else { return }
            let currentBounds = sv.contentView.bounds
            let primaryRange = visibleMountIndexRange(for: currentBounds)
            var targetIndices: [Int] = Array(primaryRange)
            if let destY = extraDestinationY ?? animatedScrollDestinationY {
                let destRect = CGRect(x: currentBounds.minX, y: destY, width: currentBounds.width, height: currentBounds.height)
                let destRange = visibleMountIndexRange(for: destRect)
                for idx in destRange where !primaryRange.contains(idx) {
                    targetIndices.append(idx)
                }
            }
            var targetIDs = Set<AnyHashable>()
            targetIDs.reserveCapacity(targetIndices.count)
            for idx in targetIndices {
                targetIDs.insert(rows[idx].id)
            }

            // Preserve an actively drag-selected responder row only during a live mouse drag.
            let activeDragResponder = (NSApp?.currentEvent?.type == .leftMouseDragged)
                ? (docView.window?.firstResponder as? NSView)
                : nil

            // Unmount offscreen rows so their NSHostingView + NSTextView trees deallocate.
            var toUnmount: [AnyHashable] = []
            for (id, mounted) in mountedByID where !targetIDs.contains(id) {
                if let responder = activeDragResponder, responder.isDescendant(of: mounted.hostingView) {
                    continue
                }
                toUnmount.append(id)
            }
            for id in toUnmount {
                guard let mounted = mountedByID.removeValue(forKey: id) else { continue }
                if let responder = docView.window?.firstResponder as? NSView,
                   responder.isDescendant(of: mounted.hostingView) {
                    docView.window?.makeFirstResponder(nil)
                }
                mounted.hostingView.onIntrinsicSizeInvalidated = nil
                mounted.hostingView.removeFromSuperview()
                pendingRemeasureIDs.remove(id)
            }

            // Mount newly visible rows and sync frames for surviving visible rows.
            for idx in targetIndices {
                let row = rows[idx]
                let rev = effectiveRevisions[idx]
                let targetFrame = frames[idx]
                if var existing = mountedByID[row.id] {
                    let contentChanged = existing.effectiveRevision != rev || existing.envSignature != envSignature
                    let widthChanged = abs(existing.box.contentWidth - contentWidth) > 0.5
                    if contentChanged || widthChanged {
                        existing.effectiveRevision = rev
                        existing.envSignature = envSignature
                        existing.box.revision = rev
                        existing.box.envSignature = envSignature
                        existing.box.env = env
                        existing.box.contentWidth = contentWidth
                        if contentChanged {
                            existing.box.content = row.makeView()
                        }
                        mountedByID[row.id] = existing
                    }
                    if !existing.hostingView.frame.equalTo(targetFrame) {
                        existing.hostingView.frame = targetFrame
                    }
                } else {
                    let box = CantripMacRowBox(
                        itemID: row.id,
                        revision: rev,
                        envSignature: envSignature,
                        contentWidth: contentWidth,
                        env: env,
                        content: row.makeView()
                    )
                    let hostView = CantripMacRowHostView(box: box) { [weak self] itemID, newHeight in
                        self?.handleRowGeometryHeightChange(itemID: itemID, height: newHeight)
                    }
                    let hosting = CantripMacRowHostingView(rootView: hostView)
                    hosting.sizingOptions = [.intrinsicContentSize]
                    hosting.frame = targetFrame
                    let rowID = row.id
                    hosting.onIntrinsicSizeInvalidated = { [weak self] in
                        self?.scheduleRemeasure(for: rowID)
                    }
                    docView.addSubview(hosting)
                    mountedByID[row.id] = MountedRow(
                        itemID: row.id,
                        box: box,
                        hostingView: hosting,
                        effectiveRevision: rev,
                        envSignature: envSignature,
                        measuredWidth: contentWidth
                    )
                }
            }
        }

        private func unmountAllRows() {
            for (_, mounted) in mountedByID {
                mounted.hostingView.onIntrinsicSizeInvalidated = nil
                mounted.hostingView.removeFromSuperview()
            }
            mountedByID.removeAll()
            pendingRemeasureIDs.removeAll()
        }

        private func rebindAndResizeMountedRows(forceRebind: Bool) {
            guard let env = envSnapshot else { return }
            for (id, var mounted) in mountedByID {
                guard let idx = rowIndexByID[id], idx < rows.count, idx < frames.count else { continue }
                let row = rows[idx]
                let rev = effectiveRevisions[idx]
                if forceRebind || mounted.effectiveRevision != rev || mounted.envSignature != envSignature {
                    mounted.effectiveRevision = rev
                    mounted.envSignature = envSignature
                    mounted.box.revision = rev
                    mounted.box.envSignature = envSignature
                    mounted.box.env = env
                    mounted.box.content = row.makeView()
                }
                mounted.box.contentWidth = contentWidth
                mounted.hostingView.frame = frames[idx]
                mountedByID[id] = mounted
            }
        }

        private func measureMountedRows(
            skipExactCached: Bool = false,
            anchor: VisibleAnchor? = nil
        ) -> Bool {
            guard contentWidth > 1 else { return false }
            let sortedIndices = mountedByID.keys.compactMap { rowIndexByID[$0] }.sorted()
            var anyChanged = false
            var aboveAnchorDelta: CGFloat = 0
            let anchorNewIndex = anchor.flatMap { rowIndexByID[$0.id] }

            for idx in sortedIndices {
                guard idx < rows.count else { continue }
                let row = rows[idx]
                let rev = effectiveRevisions[idx]
                guard var mounted = mountedByID[row.id] else { continue }
                if skipExactCached,
                   abs(mounted.measuredWidth - contentWidth) <= 0.5,
                   let cached = heightCache.height(for: row.id, width: contentWidth, revision: rev),
                   cached.exact {
                    continue
                }
                mounted.hostingView.layoutSubtreeIfNeeded()
                let fitted = mounted.hostingView.fittingSize.height
                mounted.measuredWidth = contentWidth
                mountedByID[row.id] = mounted
                guard fitted.isFinite, fitted >= 1 else { continue }
                let delta = updateMeasuredHeight(fitted, at: idx)
                if abs(delta) > 0.5 {
                    anyChanged = true
                    if let anchorNewIndex, idx < anchorNewIndex {
                        aboveAnchorDelta += delta
                    }
                }
            }

            if anyChanged {
                syncDocumentSize()
                for (id, mounted) in mountedByID {
                    if let idx = rowIndexByID[id], idx < frames.count {
                        mounted.hostingView.frame = frames[idx]
                    }
                }
                if abs(aboveAnchorDelta) > 0.5, anchor != nil {
                    setProgrammaticOffsetY(currentOffsetY + aboveAnchorDelta, animated: false)
                }
            }
            return anyChanged
        }

        private func reconcileViewportAndMeasure(maxPasses: Int, anchor: VisibleAnchor? = nil) {
            guard !isReconcilingLayout else { return }
            isReconcilingLayout = true
            defer { isReconcilingLayout = false }

            for _ in 0..<max(1, maxPasses) {
                syncMountedRows()
                let changed = measureMountedRows(skipExactCached: false, anchor: anchor)
                if !isLiveScrolling && sendStage.isActive {
                    updateSendStageForCurrentLayout()
                }
                if (followsBottom || holdsLatest) && !isLiveScrolling && !sendStage.isHoldingPromptAtTop {
                    pinToBottomSynchronously()
                } else if let anchor, !followsBottom, let settledFrame = frame(for: anchor.id) {
                    let target = CantripTranscriptPrependMath.anchoredOffsetY(
                        anchorVisualY: anchor.visualY,
                        newAnchorMinY: settledFrame.minY,
                        minOffsetY: minOffsetY,
                        maxOffsetY: maxOffsetY()
                    )
                    setProgrammaticOffsetY(target, animated: false)
                }
                if !changed { break }
            }
            syncMountedRows()
        }

        // MARK: - Live Row Self-Sizing (Async Images, Live Streaming Text, Disclosures)

        private func handleRowGeometryHeightChange(itemID: AnyHashable, height: CGFloat) {
            guard !isReconcilingLayout else {
                pendingRemeasureIDs.insert(itemID)
                scheduleDeferredRemeasure()
                return
            }
            applyLiveHeightMeasurement(height, for: itemID)
        }

        private func scheduleRemeasure(for itemID: AnyHashable) {
            pendingRemeasureIDs.insert(itemID)
            scheduleDeferredRemeasure()
        }

        private func scheduleDeferredRemeasure() {
            guard !deferredRemeasureScheduled else { return }
            deferredRemeasureScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.deferredRemeasureScheduled = false
                let ids = self.pendingRemeasureIDs
                self.pendingRemeasureIDs.removeAll()
                guard !ids.isEmpty else { return }
                let ordered = ids.compactMap { id -> (Int, AnyHashable)? in
                    guard let idx = self.rowIndexByID[id] else { return nil }
                    return (idx, id)
                }.sorted { $0.0 < $1.0 }
                for (_, id) in ordered {
                    guard let mounted = self.mountedByID[id] else { continue }
                    mounted.hostingView.layoutSubtreeIfNeeded()
                    let fitted = mounted.hostingView.fittingSize.height
                    if fitted.isFinite, fitted >= 1 {
                        self.applyLiveHeightMeasurement(fitted, for: id)
                    }
                }
            }
        }

        private func applyLiveHeightMeasurement(_ measuredHeight: CGFloat, for itemID: AnyHashable) {
            guard let sv = scrollView, sv.contentView.bounds.height > 1,
                  let idx = rowIndexByID[itemID], idx < frames.count else { return }
            let oldFrame = frames[idx]
            let wasAlreadyMeasured = measuredIDsAtCurrentWidth.contains(itemID)
            let delta = updateMeasuredHeight(measuredHeight, at: idx)
            guard abs(delta) > 0.5 else { return }

            if !isLiveScrolling && sendStage.isActive {
                updateSendStageForCurrentLayout()
            }

            let visibleTopY = currentOffsetY + sv.contentView.contentInsets.top
            let hasMeasuredBelow = hasMeasuredNonChromeItem(after: idx)
            let isScrollingUpward = readingHistory || bottomFollow.lastUserDirection == .up
            let adjY = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
                oldFrame: oldFrame,
                heightDelta: delta,
                currentOffsetY: currentOffsetY,
                minOffsetY: minOffsetY,
                maxOffsetYAfterResize: maxOffsetY(),
                visibleTopY: visibleTopY,
                isUserActivelyScrolling: isLiveScrolling,
                followsBottom: followsBottom || holdsLatest,
                isHoldingPromptAtTop: sendStage.isHoldingPromptAtTop,
                isScrollingUpward: isScrollingUpward,
                wasAlreadyMeasured: wasAlreadyMeasured,
                hasMeasuredContentBelow: hasMeasuredBelow
            )

            syncDocumentSize()
            for (id, mounted) in mountedByID {
                if let rowIdx = rowIndexByID[id], rowIdx < frames.count {
                    mounted.hostingView.frame = frames[rowIdx]
                }
            }
            if abs(adjY) > 0.25 {
                setProgrammaticOffsetY(currentOffsetY + adjY, animated: false)
            }
            syncMountedRows()
        }

        // MARK: - Reload / Prepend / In-Place Update Strategies

        private func updateMountedRowsInPlace(
            oldRevs: [Int],
            newRows: [CantripTranscriptRow],
            newRevs: [Int],
            forceRebind: Bool
        ) {
            guard let env = envSnapshot else { return }
            var changedIDs: [AnyHashable] = []
            for idx in 0..<newRows.count where forceRebind || idx >= oldRevs.count || oldRevs[idx] != newRevs[idx] {
                let row = newRows[idx]
                guard var mounted = mountedByID[row.id] else { continue }
                mounted.effectiveRevision = newRevs[idx]
                mounted.envSignature = envSignature
                mounted.box.revision = newRevs[idx]
                mounted.box.envSignature = envSignature
                mounted.box.env = env
                mounted.box.contentWidth = contentWidth
                mounted.box.content = row.makeView()
                mountedByID[row.id] = mounted
                changedIDs.append(row.id)
            }
            guard !changedIDs.isEmpty else { return }
            for id in changedIDs {
                guard let mounted = mountedByID[id] else { continue }
                mounted.hostingView.layoutSubtreeIfNeeded()
                let fitted = mounted.hostingView.fittingSize.height
                if fitted.isFinite, fitted >= 1 {
                    applyLiveHeightMeasurement(fitted, for: id)
                }
            }
        }

        private func applySynchronousPrepend(
            anchor: VisibleAnchor,
            newAnchorIndex: Int,
            boundsWidth: CGFloat
        ) {
            followsBottom = false
            holdsLatest = false
            recomputeMetrics(forBoundsWidth: boundsWidth)
            syncDocumentSize()

            let newAnchorMinY = newAnchorIndex < frames.count ? frames[newAnchorIndex].minY : 0
            let targetOffsetY = CantripTranscriptPrependMath.anchoredOffsetY(
                anchorVisualY: anchor.visualY,
                newAnchorMinY: newAnchorMinY,
                minOffsetY: minOffsetY,
                maxOffsetY: maxOffsetY()
            )
            // Shift viewport origin BEFORE mounting so newly prepended offscreen rows never mount.
            setProgrammaticOffsetY(targetOffsetY, animated: false)
            reconcileViewportAndMeasure(maxPasses: 2, anchor: anchor)

            if readingHistory {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let sv = self.scrollView else { return }
                    if CantripTranscriptPrefetchPolicy.shouldContinueAfterPrepend(
                        readingHistory: self.readingHistory,
                        currentOffsetY: self.currentOffsetY,
                        topInset: sv.contentView.contentInsets.top,
                        visibleHeight: self.viewportHeight
                    ) {
                        self.loadOlder()
                    }
                }
            }
        }

        private func applyGeneralReload(
            anchor: VisibleAnchor?,
            boundsWidth: CGFloat,
            forceRebind: Bool
        ) {
            recomputeMetrics(forBoundsWidth: boundsWidth)
            syncDocumentSize()
            if !hasCompletedInitialBottomAnchor {
                prepareInitialBottomAnchorIfNeeded()
            } else if (followsBottom || holdsLatest) && !isLiveScrolling && !sendStage.isHoldingPromptAtTop {
                pinToBottomSynchronously()
            } else if let anchor, let settledFrame = frame(for: anchor.id) {
                let target = CantripTranscriptPrependMath.anchoredOffsetY(
                    anchorVisualY: anchor.visualY,
                    newAnchorMinY: settledFrame.minY,
                    minOffsetY: minOffsetY,
                    maxOffsetY: maxOffsetY()
                )
                setProgrammaticOffsetY(target, animated: false)
            }
            if forceRebind {
                rebindAndResizeMountedRows(forceRebind: true)
            }
            reconcileViewportAndMeasure(maxPasses: 3, anchor: followsBottom ? nil : anchor)
        }

        // MARK: - Viewport Layout & Scroll Notifications

        private func prepareInitialBottomAnchorIfNeeded() {
            guard let sv = scrollView, !hasCompletedInitialBottomAnchor,
                  sv.contentView.bounds.width > 1, sv.contentView.bounds.height > 1,
                  !rows.isEmpty else { return }
            hasCompletedInitialBottomAnchor = true
            lastClipViewSize = sv.contentView.bounds.size
            if (followsBottom || holdsLatest) && !userInteracted && !isLiveScrolling && !sendStage.isActive {
                pinToBottomSynchronously()
            }
        }

        private func handleScrollViewLayout() {
            guard let sv = scrollView else { return }
            let newSize = sv.contentView.bounds.size
            guard newSize.width > 1, newSize.height > 1 else { return }

            let widthChanged = abs(newSize.width - lastBoundsWidth) > 0.5
            let heightChanged = abs(newSize.height - lastClipViewSize.height) > 0.5
            let isFirstValidLayout = !hasCompletedInitialBottomAnchor

            if widthChanged || isFirstValidLayout {
                let anchor = (followsBottom || holdsLatest) ? nil : captureVisibleAnchor(preferredID: nil)
                lastClipViewSize = newSize
                recomputeMetrics(forBoundsWidth: newSize.width)
                syncDocumentSize()
                if isFirstValidLayout {
                    prepareInitialBottomAnchorIfNeeded()
                }
                rebindAndResizeMountedRows(forceRebind: false)
                reconcileViewportAndMeasure(maxPasses: 3, anchor: anchor)
                return
            }

            if heightChanged {
                lastClipViewSize = newSize
                syncDocumentSize()
                if !isLiveScrolling && sendStage.isActive {
                    updateSendStageForCurrentLayout()
                }
                if (followsBottom || holdsLatest) && !isLiveScrolling && !sendStage.isHoldingPromptAtTop {
                    pinToBottomSynchronously()
                } else if !followsBottom && !isLiveScrolling && (maxOffsetY() - minOffsetY) <= 1.0 {
                    followsBottom = true
                    readingHistory = false
                }
                syncMountedRows()
            }
        }

        private func handleWillStartLiveScroll() {
            isLiveScrolling = true
            userInteracted = true
            holdsLatest = false
            bottomFollow.beginUserDrag()
        }

        private func handleDidLiveScroll() {
            processUserScrollTick(isLive: true)
        }

        private func handleDidEndLiveScroll() {
            isLiveScrolling = false
            finishUserScrollAndMaybeCollapse()
        }

        private func handleDiscreteScrollSettled() {
            guard !isLiveScrolling else { return }
            finishUserScrollAndMaybeCollapse()
        }

        private func handleClipViewBoundsChanged() {
            guard let sv = scrollView else { return }
            let size = sv.contentView.bounds.size
            if abs(size.width - lastClipViewSize.width) > 0.5 || abs(size.height - lastClipViewSize.height) > 0.5 {
                handleScrollViewLayout()
                return
            }
            if isProgrammaticScroll {
                if isAnimatingProgrammaticScroll {
                    syncMountedRows()
                }
                return
            }
            processUserScrollTick(isLive: isLiveScrolling)
            if !isLiveScrolling {
                finishUserScrollAndMaybeCollapse()
            }
        }

        private func processUserScrollTick(isLive: Bool) {
            guard let sv = scrollView, sv.contentView.bounds.height > 1 else { return }
            let currentY = currentOffsetY
            let previousY = lastOffsetY ?? currentY
            lastOffsetY = currentY

            let minY = minOffsetY
            let maxY = maxOffsetY()
            let distBottom = max(0, maxY - currentY)
            let movedSignificantly = abs(currentY - previousY) > 0.5
            if movedSignificantly && (currentY < previousY - 0.5 || distBottom > CantripTranscriptBottomFollowState.bottomEdgeTolerance) {
                userInteracted = true
                holdsLatest = false
            }

            let movedUp = bottomFollow.handleScrollTick(
                previousOffsetY: previousY,
                currentOffsetY: currentY,
                minOffsetY: minY,
                maxOffsetY: maxY,
                isUserActive: true
            )
            if movedUp {
                holdsLatest = false
            }
            if bottomFollow.followsBottom != lastNotifiedFollowsBottom {
                scheduleFollowStateNotification()
            }

            if sendStage.isActive, movedUp || distBottom > TranscriptFollowPolicy.upwardDisengageDistance {
                let visibleMaxY = currentY + sv.contentView.bounds.height - sv.contentView.contentInsets.bottom
                var nextStage = sendStage
                nextStage.handleUserScroll(visibleMaxY: visibleMaxY, realContentHeight: realContentHeight)
                if nextStage != sendStage {
                    sendStage = nextStage
                    totalContentHeight = realContentHeight + sendStage.spacerHeight
                    syncDocumentSize()
                }
            }

            let topInset = sv.contentView.contentInsets.top
            readingHistory = CantripTranscriptPrefetchPolicy.isReadingHistory(
                was: readingHistory,
                previousOffsetY: previousY,
                currentOffsetY: currentY,
                topInset: topInset,
                distanceFromBottom: distBottom,
                userDriven: true
            )

            syncMountedRows()
            measureNewlyMountedRowsDuringScroll()

            if CantripTranscriptPrefetchPolicy.shouldLoad(
                readingHistory: readingHistory,
                previousOffsetY: previousY,
                currentOffsetY: currentY,
                topInset: topInset,
                visibleHeight: viewportHeight,
                userDriven: true
            ) {
                loadOlder()
            }
            _ = isLive
        }

        private func measureNewlyMountedRowsDuringScroll() {
            guard let sv = scrollView, contentWidth > 1, sv.contentView.bounds.height > 1 else { return }
            let sortedIndices = mountedByID.keys.compactMap { rowIndexByID[$0] }.sorted()
            let visibleTopY = currentOffsetY + sv.contentView.contentInsets.top
            let isScrollingUpward = readingHistory || bottomFollow.lastUserDirection == .up
            var totalAdjY: CGFloat = 0
            var anyChanged = false

            for idx in sortedIndices {
                guard idx < rows.count, idx < frames.count else { continue }
                let row = rows[idx]
                let rev = effectiveRevisions[idx]
                guard var mounted = mountedByID[row.id] else { continue }
                if abs(mounted.measuredWidth - contentWidth) <= 0.5,
                   let cached = heightCache.height(for: row.id, width: contentWidth, revision: rev),
                   cached.exact {
                    continue
                }
                let oldFrame = frames[idx]
                let wasAlreadyMeasured = measuredIDsAtCurrentWidth.contains(row.id)
                mounted.hostingView.layoutSubtreeIfNeeded()
                let fitted = mounted.hostingView.fittingSize.height
                mounted.measuredWidth = contentWidth
                mountedByID[row.id] = mounted
                guard fitted.isFinite, fitted >= 1 else { continue }
                let delta = updateMeasuredHeight(fitted, at: idx)
                guard abs(delta) > 0.5 else { continue }
                anyChanged = true

                let adjY = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
                    oldFrame: oldFrame,
                    heightDelta: delta,
                    currentOffsetY: currentOffsetY + totalAdjY,
                    minOffsetY: minOffsetY,
                    maxOffsetYAfterResize: maxOffsetY(),
                    visibleTopY: visibleTopY + totalAdjY,
                    isUserActivelyScrolling: true,
                    followsBottom: followsBottom,
                    isHoldingPromptAtTop: sendStage.isHoldingPromptAtTop,
                    isScrollingUpward: isScrollingUpward,
                    wasAlreadyMeasured: wasAlreadyMeasured,
                    hasMeasuredContentBelow: hasMeasuredNonChromeItem(after: idx)
                )
                totalAdjY += adjY
            }

            if anyChanged {
                syncDocumentSize()
                for (id, mounted) in mountedByID {
                    if let idx = rowIndexByID[id], idx < frames.count {
                        mounted.hostingView.frame = frames[idx]
                    }
                }
                if abs(totalAdjY) > 0.25 {
                    setProgrammaticOffsetY(currentOffsetY + totalAdjY, animated: false)
                }
            }
        }

        private func finishUserScrollAndMaybeCollapse() {
            guard let sv = scrollView, sv.contentView.bounds.height > 1 else { return }
            let currentY = currentOffsetY
            let minY = minOffsetY
            let maxY = maxOffsetY()
            bottomFollow.finishUserScroll(currentOffsetY: currentY, minOffsetY: minY, maxOffsetY: maxY)
            if bottomFollow.followsBottom != lastNotifiedFollowsBottom {
                scheduleFollowStateNotification()
            }
            if followsBottom {
                readingHistory = false
                if !sendStage.isActive {
                    scheduleReturnedToBottomIdleNotification()
                }
            }
            if sendStage.userScrolledAway {
                updateSendStageForCurrentLayout()
            }
        }

        // MARK: - Send-to-Top Stage & Navigation

        private func armSendPromptStage(anchorID: AnyHashable?, wasEmpty: Bool) {
            followsBottom = true
            holdsLatest = false
            userInteracted = true
            readingHistory = false
            var nextStage = TranscriptSendStageState()
            nextStage.beginSend(
                priorRealContentHeight: realContentHeight,
                viewportHeight: viewportHeight,
                wasEmpty: wasEmpty,
                anchorID: anchorID
            )
            sendStage = nextStage
            totalContentHeight = realContentHeight + nextStage.spacerHeight
            syncDocumentSize()
            pendingSendAnchorID = anchorID
            pendingSendAnimated = !(envSnapshot?.reduceMotion ?? false)
        }

        private func updateSendStageForCurrentLayout() {
            guard let sv = scrollView else { return }
            let visibleMaxY = currentOffsetY + sv.contentView.bounds.height - sv.contentView.contentInsets.bottom
            var nextStage = sendStage
            nextStage.updateLayout(
                realContentHeight: realContentHeight,
                viewportHeight: viewportHeight,
                visibleMaxY: visibleMaxY
            )
            if nextStage != sendStage {
                sendStage = nextStage
                totalContentHeight = realContentHeight + nextStage.spacerHeight
                syncDocumentSize()
            }
        }

        private func performSendPromptScroll(anchorID: AnyHashable?, animated: Bool) {
            guard let sv = scrollView else { return }
            let topInset = sv.contentView.contentInsets.top
            let targetY: CGFloat
            if let anchorID, let targetFrame = frame(for: anchorID) {
                targetY = targetFrame.minY - TranscriptSendStagePolicy.topMargin - topInset
            } else {
                targetY = sendStage.baselineContentHeight - TranscriptSendStagePolicy.topMargin - topInset
            }
            setProgrammaticOffsetY(targetY, animated: animated)
            syncMountedRows()
        }

        private func scrollToLatest() {
            pendingSendAnchorID = nil
            readingHistory = false
            if sendStage.isActive || sendStage.spacerHeight > 0 {
                sendStage.reset()
                totalContentHeight = realContentHeight
                syncDocumentSize()
            }
            followsBottom = true
            pinToBottomSynchronously()
            reconcileViewportAndMeasure(maxPasses: 2)
            scheduleReturnedToBottomIdleNotification()
        }

        private func jumpToItem(id: AnyHashable, animated: Bool) {
            guard let sv = scrollView, let targetFrame = frame(for: id) else { return }
            pendingSendAnchorID = nil
            readingHistory = false
            if sendStage.isActive || sendStage.spacerHeight > 0 {
                sendStage.reset()
                totalContentHeight = realContentHeight
                syncDocumentSize()
            }
            followsBottom = false
            holdsLatest = false
            userInteracted = true
            let topInset = sv.contentView.contentInsets.top
            let centeredY = targetFrame.midY - (viewportHeight / 2) - topInset
            setProgrammaticOffsetY(centeredY, animated: false)
            syncMountedRows()
            _ = measureMountedRows(skipExactCached: false, anchor: nil)
            if let settled = frame(for: id) {
                let settledY = settled.midY - (viewportHeight / 2) - topInset
                setProgrammaticOffsetY(settledY, animated: animated)
                syncMountedRows()
            }
        }

        // MARK: - Deferred SwiftUI Callbacks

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

        private func scheduleReturnedToBottomIdleNotification() {
            guard !pendingIdleBottomCallback else { return }
            pendingIdleBottomCallback = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingIdleBottomCallback = false
                guard self.followsBottom, !self.isLiveScrolling, !self.sendStage.isActive else { return }
                self.onReturnedToBottomIdle()
            }
        }
    }
}
