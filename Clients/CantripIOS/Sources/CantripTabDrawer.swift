import SwiftUI

enum CantripDrawerGesture {
    /// A swipe right that starts anywhere (`start` in global coordinates) opens the drawer, unless
    /// it starts on content with its own sideways drag.
    @MainActor
    static func shouldOpen(start: CGPoint, translation: CGSize) -> Bool {
        translation.width >= 50 && CantripSwipeZones.isSideways(translation) && !CantripSwipeZones.isExempt(start)
    }

    /// A swipe left anywhere over the drawer or its backdrop puts it away.
    static func shouldClose(translation: CGSize) -> Bool {
        translation.width <= -50 && CantripSwipeZones.isSideways(translation)
    }

    static func panelWidth(available: CGFloat) -> CGFloat {
        min(380, max(0, available - 44))
    }
}

extension View {
    /// A swipe left anywhere over this view calls `dismiss`. Once a drag turns sideways the view's
    /// controls are disabled until it ends, so a swipe across a row never also counts as a tap on it.
    func cantripSwipeAwayGesture(_ dismiss: @escaping () -> Void) -> some View {
        modifier(CantripSwipeAway(dismiss: dismiss))
    }

    func cantripTabDrawer<Panel: View>(
        isPresented: Binding<Bool>,
        isEnabled: Bool,
        reclaimsUnusedTopSafeArea: Bool = false,
        @ViewBuilder panel: @escaping () -> Panel
    ) -> some View {
        modifier(CantripTabDrawer(
            isPresented: isPresented,
            isEnabled: isEnabled,
            reclaimsUnusedTopSafeArea: reclaimsUnusedTopSafeArea,
            panel: panel
        ))
    }
}

private struct CantripSwipeAway: ViewModifier {
    let dismiss: () -> Void
    @State private var swiping = false

    func body(content: Content) -> some View {
        content
            .disabled(swiping)
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onChanged { value in
                        if !swiping, value.translation.width < 0, CantripSwipeZones.isSideways(value.translation) {
                            swiping = true
                        }
                    }
                    .onEnded { value in
                        if CantripDrawerGesture.shouldClose(translation: value.translation) { dismiss() }
                        // The row under the finger sees the same lift; stay disabled past it.
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(250))
                            swiping = false
                        }
                    }
            )
    }
}

private struct CantripTabDrawer<Panel: View>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Binding var isPresented: Bool
    let isEnabled: Bool
    let reclaimsUnusedTopSafeArea: Bool
    @ViewBuilder var panel: () -> Panel

    @State private var containerWidth: CGFloat = 0
    @State private var motion: CantripDrawerMotion

    init(
        isPresented: Binding<Bool>,
        isEnabled: Bool,
        reclaimsUnusedTopSafeArea: Bool = false,
        @ViewBuilder panel: @escaping () -> Panel
    ) {
        _isPresented = isPresented
        self.isEnabled = isEnabled
        self.reclaimsUnusedTopSafeArea = reclaimsUnusedTopSafeArea
        self.panel = panel
        _motion = State(initialValue: CantripDrawerMotion(isOpen: isPresented.wrappedValue))
    }

    private var isRightToLeft: Bool { layoutDirection == .rightToLeft }
    private var directionSign: CGFloat { isRightToLeft ? -1 : 1 }

    func body(content: Content) -> some View {
        let measuredPanelWidth = max(CantripDrawerGesture.panelWidth(available: containerWidth), 240)
        content
            // The dimmed backdrop takes taps over the chat; the iPhone Duo's vertical bar stays
            // above it, so its Tabs button can put the drawer away again.
            .accessibilityHidden(isPresented)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if width > 0 { containerWidth = width }
            }
            .background {
                #if os(iOS)
                CantripDrawerPanInstaller(
                    isMenuOpen: isPresented,
                    canOpen: isEnabled && !motion.isSettling,
                    canClose: isPresented && !motion.isSettling,
                    closeStripWidth: nil,
                    isRightToLeft: isRightToLeft,
                    onBegan: { tx in
                        motion.beginDrag(
                            currentlyOpen: isPresented,
                            signedTranslationX: tx,
                            panelWidth: measuredPanelWidth
                        )
                    },
                    onChanged: { tx in
                        motion.updateDrag(signedTranslationX: tx, panelWidth: measuredPanelWidth)
                    },
                    onEnded: { tx, vx in
                        motion.endDrag(
                            startedOpen: isPresented,
                            signedTranslationX: tx,
                            signedVelocityX: vx,
                            panelWidth: measuredPanelWidth,
                            reduceMotion: reduceMotion
                        ) { shouldOpen in
                            if isPresented != shouldOpen { isPresented = shouldOpen }
                        }
                    },
                    onCancelled: {
                        motion.cancelDrag(
                            startedOpen: isPresented,
                            panelWidth: measuredPanelWidth,
                            reduceMotion: reduceMotion
                        ) { _ in }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                #endif
            }
            .overlay {
                GeometryReader { geometry in
                    let safe = geometry.safeAreaInsets
                    let screen = CGSize(
                        width: geometry.size.width + safe.leading + safe.trailing,
                        height: geometry.size.height + safe.top + safe.bottom
                    )
                    let panelWidth = CantripDrawerGesture.panelWidth(available: geometry.size.width)
                    let topInset = CantripDuoLayoutMetrics.drawerTopInset(
                        reclaimsUnusedTopSafeArea: reclaimsUnusedTopSafeArea,
                        safe: safe,
                        screen: screen,
                        panelWidth: panelWidth,
                        isRightToLeft: isRightToLeft,
                        occlusions: CantripDuoLayoutMetrics.screenOcclusions(in: geometry),
                        corners: CantripDuoLayoutMetrics.cornerInsets(in: geometry)
                    )
                    let reclaimsTop = reclaimsUnusedTopSafeArea && topInset < safe.top

                    ZStack(alignment: isRightToLeft ? .trailing : .leading) {
                        if motion.isMounted {
                            Color.black
                                .ignoresSafeArea()
                                .modifier(CantripDrawerBackdropModifier(motion: motion, maxOpacity: 0.4))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    if !motion.isInteracting { isPresented = false }
                                }
                                .accessibilityHidden(true)
                                .transition(.identity)

                            panel()
                                .padding(.top, reclaimsTop ? topInset : 0)
                                .frame(width: panelWidth)
                                .frame(maxHeight: .infinity)
                                .background(CantripHomeTheme.sidebarBackground, ignoresSafeAreaEdges: .all)
                                .overlay(alignment: isRightToLeft ? .leading : .trailing) {
                                    CantripDrawerEdgeShadow(motion: motion, isRightToLeft: isRightToLeft)
                                        .offset(x: directionSign * CantripDrawerEdgeShadow.width)
                                }
                                .modifier(CantripDrawerSlideModifier(motion: motion, travel: panelWidth, directionSign: directionSign))
                                .allowsHitTesting(!motion.isInteracting)
                                .accessibilityElement(children: .contain)
                                .accessibilityAddTraits(.isModal)
                                .accessibilityAction(.escape) { isPresented = false }
                                .accessibilityIdentifier("cantrip-tab-drawer")
                                .transition(.identity)
                        }
                    }
                    .ignoresSafeArea(.container, edges: reclaimsTop ? .top : [])
                    .allowsHitTesting(motion.isMounted)
                }
            }
            .onChange(of: isPresented) { _, open in
                motion.animateProgrammatic(toOpen: open, reduceMotion: reduceMotion)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    motion.reset(toOpen: false)
                    isPresented = false
                }
            }
    }
}

struct CantripSessionDrawer: View {
    @ObservedObject var model: CantripRemoteModel
    var isModal = true
    let onDismiss: () -> Void
    let onSelect: (String) -> Void
    let onCreate: () -> Void
    let onRename: (CantripRemoteSession) -> Void
    let onClose: (String) -> Void
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tabs")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Spacer(minLength: 0)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("Close tabs")
            }
            .padding(.horizontal)
            .contentShape(Rectangle())
            #if !os(iOS)
            .simultaneousGesture(
                DragGesture(minimumDistance: 20)
                    .onEnded { value in
                        if isModal, CantripDrawerGesture.shouldClose(translation: value.translation) {
                            onDismiss()
                        }
                    }
            )
            #endif

            Divider()
            if model.sessions.isEmpty {
                ContentUnavailableView("No Tabs", systemImage: "rectangle.stack",
                                       description: Text("Create a tab to start a conversation."))
            } else {
                CantripTabList(
                    sessions: model.sessions,
                    selectedSessionID: model.selectedSessionID,
                    onSelect: { id in
                        if isModal { onDismiss() }
                        onSelect(id)
                    },
                    onMove: { id, targetID, after in
                        Task { await model.moveTab(id, relativeTo: targetID, after: after) }
                    },
                    sectionModel: model,
                    onNewTabInSection: { sectionID in
                        Task {
                            guard let id = await model.createTab(inSection: sectionID) else { return }
                            if isModal { onDismiss() }
                            onSelect(id)
                        }
                    }
                ) { session in
                    CantripTabActions(
                        model: model, session: session,
                        onRename: {
                            if isModal { onDismiss() }
                            onRename(session)
                        },
                        onClose: { onClose(session.id) },
                        onOpenTab: { id in
                            if isModal { onDismiss() }
                            onSelect(id)
                        }
                    )
                }
                .disabled(model.isMutating)
            }
            Divider()
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .accessibilityIdentifier("cantrip-tab-error")
            }
            if model.isConfigured {
                CantripLiveActivityToggle()
                    .padding(.horizontal)
                    .padding(.top, 8)
            }
            Button(action: {
                if isModal { onDismiss() }
                onCreate()
            }) {
                Label("New Tab", systemImage: "plus")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!model.isConfigured || model.isMutating)
            .padding()
        }
        .onAppear { titleFocused = isModal }
    }
}

struct CantripTabList<Actions: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sessions: [CantripRemoteSession]
    let selectedSessionID: String?
    let onSelect: (String) -> Void
    var onMove: ((String, String, Bool) -> Void)? = nil
    /// Rows above the tabs that scroll with them (Home's pinned rows), never reorderable.
    var header: (() -> AnyView)? = nil
    /// With sections, tabs show under collapsible headers whose menus act through this model.
    var sectionModel: CantripRemoteModel? = nil
    /// Opens a new tab filed in a section.
    var onNewTabInSection: ((String) -> Void)? = nil
    @ViewBuilder var actions: (CantripRemoteSession) -> Actions
    @ObservedObject private var collapse = CantripTabSectionCollapse.shared

    var selectedSession: CantripRemoteSession? {
        sessions.first { $0.id == selectedSessionID }
    }

    private func canMove(_ session: CantripRemoteSession) -> Bool {
        onMove != nil && session.supportsTabReordering == true && sessions.count >= 2
    }

    var body: some View {
        ScrollViewReader { proxy in
            // A scroll view, not a List: in a List a row's touch-and-hold menu blocks dragging the
            // row. Here touch and hold, then move, drags a tab or section (no ≡ handles) and a
            // still hold opens its menu. Not lazy: a LazyVStack missed redraws (iOS 27.1).
            ScrollView {
                // The shown order, once for the whole list: each row gets its own neighbours.
                let moves = onMove == nil ? CantripTabMoveTargets.none : CantripTabMoveTargets(displayOrder)
                VStack(spacing: 0) {
                    if let header {
                        header()
                    }
                    if let sectionModel, let groups = CantripTabGrouping.groups(sessions, sections: sectionModel.tabSections) {
                        ForEach(groups) { group in
                            let collapsed = collapse.isCollapsed(group.id, scope: sectionModel.tabSectionScope)
                            sectionHeader(group, collapsed: collapsed, model: sectionModel)
                            ForEach(CantripTabGrouping.visible(group, collapsed: collapsed, selectedID: selectedSessionID)) { session in
                                tabRow(session, moves: moves)
                            }
                        }
                    } else {
                        ForEach(sessions) { session in
                            tabRow(session, moves: moves)
                        }
                    }
                    if let sectionModel, sectionModel.supportsTabSections {
                        CantripNewSectionButton(model: sectionModel)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 4)
                    }
                }
                .padding(.bottom, 8)
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: sessions.map(\.id))
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.top)
            .onChange(of: selectedSessionID, initial: true) { _, _ in
                if let selectedSession { proxy.scrollTo(selectedSession.id, anchor: .center) }
            }
        }
        .accessibilityIdentifier("cantrip-tab-list")
    }

    private func tabRow(_ session: CantripRemoteSession, moves: CantripTabMoveTargets) -> some View {
        row(session)
            .cantripDraggable(canMove(session) ? CantripTabDrag.payload(tab: session.id) : nil)
            .cantripDropTarget { payload in drop(payload, onTab: session) }
            .accessibilityActions {
                if canMove(session), let neighbours = moves[session.id] {
                    if let above = neighbours.above { Button("Move Tab Up") { move(session.id, beside: above, after: false) } }
                    if let below = neighbours.below { Button("Move Tab Down") { move(session.id, beside: below, after: true) } }
                }
            }
            .id(session.id)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
    }

    private func sectionHeader(_ group: CantripTabGrouping.Group, collapsed: Bool,
                               model: CantripRemoteModel) -> some View {
        let onNewTab = group.section.flatMap { section in onNewTabInSection.map { open in { open(section.id) } } }
        return HStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    collapse.toggle(group.id, scope: model.tabSectionScope)
                }
            } label: {
                CantripTabSectionTitle(group: group, collapsed: collapsed, uppercase: true)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
                    .padding(.leading, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                CantripTabSectionMenu(model: model, group: group, onNewTab: onNewTab)
            }
            .accessibilityIdentifier("cantrip-tab-section-\(group.id)")
            // The same menu as touch and hold, visible so renaming and ordering are easy to find.
            CantripTabSectionMenuButton(model: model, group: group, onNewTab: onNewTab)
        }
        // Touch and hold, then drag, onto another header to reorder sections.
        .cantripDraggable(group.section != nil && onMove != nil && model.supportsTabSections
                          ? CantripTabDrag.payload(section: group.id) : nil)
        .cantripDropTarget { payload in
            guard onMove != nil, let action = CantripTabDrag.drop(
                payload, onHeaderOf: group.section?.id, sections: model.tabSections, sessions: sessions
            ) else { return false }
            Task { await model.perform(action) }
            return true
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
    }

    private func row(_ session: CantripRemoteSession) -> some View {
        let selected = session.id == selectedSessionID
        let detail = CantripTabRowText.detail(for: session)
        return Button { onSelect(session.id) } label: {
            HStack(alignment: .top, spacing: 12) {
                CantripTabStatusIndicator(session: session)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        HStack(spacing: 4) {
                            if session.isChildTab {
                                CantripChildTabGlyph()
                            }
                            if session.isLocalPrivate == true {
                                Image(systemName: "lock.shield.fill").font(.caption)
                            } else if session.isLocked == true {
                                Image(systemName: "lock.fill").font(.caption)
                            }
                            Text(session.title)
                                .multilineTextAlignment(.leading)
                                .lineLimit(2)
                        }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        CantripTabAgeText(date: session.lastActivityDate)
                    }
                    if let stacked = CantripChildTabText.stackedLabel(session.child?.stackedOnTitle) {
                        Text(verbatim: stacked)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(CantripChildTabStyle.lane)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    let background = session.backgroundTaskCount ?? 0
                    if detail != nil || background > 0 {
                        // "2 in background" when it fits beside the status, else "⚙ 2" so the status keeps its room.
                        ViewThatFits(in: .horizontal) {
                            detailLine(detail, background: background, compact: false)
                            detailLine(detail, background: background, compact: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(minHeight: 52)
            .background(selected ? Color.accentColor.opacity(0.15) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
            .cantripChildTabIndent(session, by: 20)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("cantrip-tab-\(session.id)")
        .accessibilityLabel(CantripSessionPicker.accessibilityTitle(for: session))
        .accessibilityValue(session.tabRowAccessibilityValue)
        .accessibilityHint("Opens this tab. Touch and hold for tab actions.")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .contextMenu { actions(session) }
    }

    private func detailLine(_ detail: CantripTabRowText.Detail?, background: Int, compact: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let detail {
                Text(detail.text)
                    .font(.subheadline)
                    .foregroundStyle(detail.isActive ? CantripHomeBackgroundStyle.activeTint : Color.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: compact ? .infinity : nil, alignment: .leading)
            }
            if !compact { Spacer(minLength: 0) }
            CantripTabBackgroundNote(count: background, compact: compact)
        }
    }

    /// The tabs as shown: grouped by section, leaving out the idle tabs of collapsed sections.
    var displayOrder: [CantripRemoteSession] {
        guard let sectionModel, let groups = CantripTabGrouping.groups(sessions, sections: sectionModel.tabSections) else {
            return sessions
        }
        return groups.flatMap { group in
            CantripTabGrouping.visible(group, collapsed: collapse.isCollapsed(group.id, scope: sectionModel.tabSectionScope),
                                       selectedID: selectedSessionID)
        }
    }

    private func move(_ id: String, beside targetID: String, after: Bool) {
        onMove?(id, targetID, after)
    }

    /// A tab dropped on another takes its place in the shown order (moving down: after it; up:
    /// before it) and joins its section. Moves go through `onMove`.
    @discardableResult
    func drop(_ payload: String, onTab target: CantripRemoteSession) -> Bool {
        guard let onMove, let action = CantripTabDrag.drop(payload, onTab: target, order: displayOrder) else { return false }
        switch action {
        case .moveTab(let id, let targetID, let after):
            onMove(id, targetID, after)
        case .fileTab, .moveSection:
            guard let sectionModel else { return false }
            Task { await sectionModel.perform(action) }
        }
        return true
    }
}

enum CantripTabReorder {
    /// A `List.onMove` drop as the tab to move, the tab it lands beside and whether it goes after
    /// it. Nil for no-op drops, multi-row drags and hosts that cannot reorder tabs.
    static func move(
        _ sessions: [CantripRemoteSession], fromOffsets offsets: IndexSet, toOffset destination: Int
    ) -> (id: String, targetID: String, after: Bool)? {
        guard offsets.count == 1, let source = offsets.first,
              sessions.indices.contains(source), (0...sessions.count).contains(destination),
              destination != source, destination != source + 1 else { return nil }
        let target = source < destination ? destination - 1 : destination
        guard sessions[source].supportsTabReordering == true,
              sessions[target].supportsTabReordering == true else { return nil }
        return (sessions[source].id, sessions[target].id, source < target)
    }
}
