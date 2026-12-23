import SwiftUI

/// Compact or standard queue summary bar sitting above the chat composer.
struct CantripQueueButton: View {
    let session: CantripRemoteSession
    /// Sends the next queued message now (shown on regular widths when not paused). Nil keeps the plain row.
    var sendNow: (() -> Void)? = nil
    /// Runs a paused queue. Nil when there's nothing to resume.
    var resume: (() -> Void)? = nil
    var isSendingNow = false
    var canSendNow = true
    /// One 44–48pt row: status icon, count, clean next title, chevron (folded iPhone Duo / compact).
    var compact = false
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var next: CantripRemoteQueuedPrompt? { session.queued?.first }
    private var nextSummary: CantripQueueItemSummary? { next.map(CantripQueueItemSummary.make(for:)) }
    private var isPaused: Bool { session.queuePaused == true && resume != nil }
    /// Accessibility text sizes keep the two-line row, which doesn't truncate the count.
    private var isOneLine: Bool { compact && !dynamicTypeSize.isAccessibilitySize }
    /// On compact/folded Duo, keep the bar focused on the clean summary instead of crowding with Send now.
    private var showsSendNow: Bool {
        !isOneLine && sendNow != nil && session.supportsQueueSendNow == true && next != nil
    }

    private var holdBadge: (text: String, tone: CantripQueueTone)? {
        if session.queuePaused == true { return nil }
        if session.queueHeldByFailedRun == true { return ("Stopped", .danger) }
        if session.childMergeHold == true { return ("Merging", .info) }
        if session.hasActiveWaits { return ("Waiting", .waiting) }
        if session.queueHoldReason != nil { return ("Waiting", .warning) }
        if session.isStreaming { return ("Running", .accent) }
        return nil
    }

    var body: some View {
        Group {
            if isPaused {
                HStack(spacing: 0) {
                    openButton
                    resumeButton
                        .padding(.trailing, 10)
                }
            } else if !showsSendNow {
                openButton
            } else if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    openButton
                    sendNowButton
                        .padding([.horizontal, .bottom], 10)
                }
            } else {
                HStack(spacing: 0) {
                    openButton
                    sendNowButton
                        .padding(.trailing, 10)
                }
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private var title: String {
        if session.queuePaused == true {
            return isOneLine ? "Paused (\(session.queuedCount))" : "Queue paused (\(session.queuedCount))"
        }
        return "\(session.queuedCount) queued"
    }

    private var icon: String {
        if session.queuePaused == true { return "pause.circle.fill" }
        if session.queueHeldByFailedRun == true { return "exclamationmark.triangle.fill" }
        if session.hasActiveWaits { return "hourglass" }
        if session.childMergeHold == true { return CantripChildTabStyle.glyph }
        return "clock"
    }

    private var iconColor: Color {
        if session.queuePaused == true { return CantripChildTabStyle.work }
        if session.queueHeldByFailedRun == true { return CantripChildTabStyle.bad }
        if session.hasActiveWaits { return CantripHomeTheme.waitingIndigo }
        if session.childMergeHold == true { return CantripChildTabStyle.lane }
        return .secondary
    }

    private var openButton: some View {
        Button(action: action) {
            Group {
                if isOneLine {
                    HStack(spacing: 6) {
                        Image(systemName: icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(iconColor)
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .fixedSize()
                        if let nextSummary {
                            Text(verbatim: nextSummary.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: icon)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(iconColor)
                            Text(title)
                                .font(.caption.weight(.semibold))
                            if let badge = holdBadge {
                                Text("· \(badge.text)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(badge.tone.tint)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        if let nextSummary {
                            Text(verbatim: nextSummary.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(10)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("View messages waiting to run on your Mac")
    }

    private var resumeButton: some View {
        Button {
            resume?()
        } label: {
            Label("Resume", systemImage: "play.circle")
                .font(.caption.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(!canSendNow)
        .accessibilityLabel("Resume the queue")
        .accessibilityHint("Runs the queued messages again, from the first one")
        .accessibilityIdentifier("queue.resume")
    }

    @ViewBuilder
    private var sendNowButton: some View {
        if let nextSummary, let sendNow {
            Button(action: sendNow) { sendNowLabel }
                .buttonStyle(.bordered)
                .disabled(!canSendNow || isSendingNow)
                .accessibilityLabel(isSendingNow ? "Sending next queued message now" : "Send next queued message now")
                .accessibilityHint(nextSummary.title)
        }
    }

    private var sendNowLabel: some View {
        Label("Send now", systemImage: "arrow.up.circle")
            .font(.caption.weight(.semibold))
            .opacity(isSendingNow ? 0 : 1)
            .overlay {
                if isSendingNow {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(
                minWidth: 44, maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                minHeight: 44
            )
    }
}

/// Summary-first Queue management sheet shared by Cantrip Agent iOS/Duo, Familiar, and the Mac's Home window.
struct CantripQueueView: View {
    enum Mode: Equatable { case browse, selecting, reordering }

    @ObservedObject var remote: CantripRemoteModel
    let sessionID: String
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @State private var mode: Mode = .browse
    @State private var expandedIDs: Set<String> = []
    @State private var selectedIDs: Set<String> = []
    @State private var pendingOrder: [String]?
    @State private var removingPromptID: String?
    @State private var sendingPromptID: String?
    @State private var forkingPromptID: String?
    @State private var pendingRemoval: CantripRemoteQueuedPrompt?
    @State private var editingPrompt: CantripRemoteQueuedPrompt?
    @State private var isMerging = false
    @State private var isReordering = false
    @State private var isTogglingPause = false
    @State private var actionError: ActionError?

    private struct ActionError {
        let title: String
        let message: String
    }

    private var session: CantripRemoteSession? {
        guard remote.selectedSession?.id == sessionID else { return nil }
        return remote.selectedSession
    }

    private var displayedQueue: [CantripRemoteQueuedPrompt] {
        CantripQueueOrder.applyingOptimisticOrder(pendingOrder, to: session?.queued ?? [])
    }

    var body: some View {
        NavigationStack {
            Group {
                if let session, session.queuedCount > 0 {
                    queueContents(session)
                } else {
                    ContentUnavailableView(
                        "No queued messages",
                        systemImage: "text.badge.checkmark",
                        description: Text("Accepted prompts appear here while waiting to run.")
                    )
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .top) {
                if !remote.isConnected {
                    Label(
                        "Disconnected. Showing the last known queue.",
                        systemImage: "wifi.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if mode == .selecting, let session {
                    CantripQueueSelectionBar(
                        selectedCount: orderedSelection(in: displayedQueue).count,
                        isMerging: isMerging,
                        canMerge: canMerge && session.supportsQueueMerge == true,
                        onMerge: mergeSelected,
                        onClear: { selectedIDs.removeAll() }
                    )
                }
            }
            .alert(actionError?.title ?? "", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("OK", role: .cancel) { actionError = nil }
            } message: {
                Text(actionError?.message ?? "")
            }
            .alert(
                pendingRemoval.map { "Remove “\(CantripQueueItemSummary.make(for: $0).title)”?" } ?? "Remove queued message?",
                isPresented: Binding(
                    get: { pendingRemoval != nil },
                    set: { if !$0 { pendingRemoval = nil } }
                )
            ) {
                Button("Remove", role: .destructive) {
                    if let target = pendingRemoval {
                        pendingRemoval = nil
                        remove(target)
                    }
                }
                Button("Cancel", role: .cancel) { pendingRemoval = nil }
            } message: {
                Text("This removes the item from the queue without stopping the current task.")
            }
            .sheet(item: $editingPrompt) { prompt in
                CantripQueueEditSheet(prompt: prompt) { updatedText in
                    await saveEdit(prompt, text: updatedText)
                }
            }
            .onChange(of: session?.queued?.map(\.id) ?? []) { _, serverIDs in
                let live = Set(serverIDs)
                expandedIDs.formIntersection(live)
                selectedIDs.formIntersection(live)
                if let pendingOrder, pendingOrder == serverIDs {
                    self.pendingOrder = nil
                }
                if serverIDs.count < 2, mode != .browse {
                    mode = .browse
                    selectedIDs.removeAll()
                }
            }
        }
    }

    private var navigationTitle: String {
        switch mode {
        case .browse:
            let count = session?.queuedCount ?? 0
            return count > 0 ? "Queue (\(count))" : "Queue"
        case .selecting: return "Select to merge"
        case .reordering: return "Reorder queue"
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        let leadingPlacement: ToolbarItemPlacement = .topBarLeading
        let isCompactWidth = horizontalSizeClass == .compact
        #else
        let leadingPlacement: ToolbarItemPlacement = .cancellationAction
        let isCompactWidth = false
        #endif
        ToolbarItem(placement: leadingPlacement) {
            if mode != .browse {
                Button(mode == .reordering ? "Done" : "Cancel") {
                    mode = .browse
                    selectedIDs.removeAll()
                }
                .accessibilityIdentifier("queue.mode.exit")
            } else if let session, (session.queued?.count ?? 0) >= 2,
                      session.supportsQueueMerge == true || session.supportsQueueReorder == true {
                if isCompactWidth {
                    Menu {
                        if session.supportsQueueMerge == true {
                            Button {
                                selectedIDs.removeAll()
                                mode = .selecting
                            } label: {
                                Label("Select to merge", systemImage: "checkmark.circle")
                            }
                            .disabled(!canMerge)
                            .accessibilityIdentifier("queue.mode.select")
                        }
                        if session.supportsQueueReorder == true {
                            Button {
                                mode = .reordering
                            } label: {
                                Label("Reorder queue", systemImage: "arrow.up.arrow.down")
                            }
                            .disabled(!canReorder)
                            .accessibilityIdentifier("queue.mode.reorder")
                        }
                    } label: {
                        Text("Edit")
                    }
                    .accessibilityLabel("Manage queue")
                    .accessibilityIdentifier("queue.mode.menu")
                } else {
                    HStack(spacing: 12) {
                        if session.supportsQueueMerge == true {
                            Button("Select") {
                                selectedIDs.removeAll()
                                mode = .selecting
                            }
                            .disabled(!canMerge)
                            .accessibilityIdentifier("queue.mode.select")
                        }
                        if session.supportsQueueReorder == true {
                            Button("Reorder") {
                                mode = .reordering
                            }
                            .disabled(!canReorder)
                            .accessibilityIdentifier("queue.mode.reorder")
                        }
                    }
                }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            if mode == .browse {
                Button("Done") { dismiss() }
            }
        }
    }

    private var canMutate: Bool {
        remote.isConnected && !remote.isMutating && removingPromptID == nil
            && sendingPromptID == nil && remote.sendingQueuedPromptID == nil
            && forkingPromptID == nil && remote.forkingQueuedPromptID == nil
            && !isMerging && !isReordering && !isTogglingPause
    }

    private var supportsChildTabs: Bool { session?.supportsChildTabs == true }

    private var childTabsUnavailableReason: String? {
        guard supportsChildTabs else { return nil }
        return session?.childTabsUnavailableReason.flatMap { $0.isEmpty ? nil : $0 }
    }

    private var canRemove: Bool { canMutate && session?.supportsQueueRemoval == true }
    private var canSendNow: Bool { canMutate && session?.supportsQueueSendNow == true }
    private var canEdit: Bool { canMutate && session?.supportsQueueEdit == true }
    private var canMerge: Bool { canMutate && session?.supportsQueueMerge == true }
    private var canReorder: Bool { canMutate && session?.supportsQueueReorder == true }

    private func orderedSelection(in queued: [CantripRemoteQueuedPrompt]) -> [String] {
        CantripQueueOrder.orderedMergeIDs(selected: selectedIDs, in: queued)
    }

    private func saveEdit(_ prompt: CantripRemoteQueuedPrompt, text: String) async -> Bool {
        let saved = await remote.editQueuedPrompt(prompt.id, text: text, sessionID: sessionID)
        if !saved {
            actionError = ActionError(
                title: "Could not edit message",
                message: remote.errorMessage ?? "The edit could not be saved. Check the queue before trying again."
            )
        }
        return saved
    }

    private func commitOrder(_ ids: [String]) {
        guard ids != displayedQueue.map(\.id) else { return }
        pendingOrder = ids
        isReordering = true
        Task {
            let ok = await remote.reorderQueuedPrompts(ids, sessionID: sessionID)
            isReordering = false
            if !ok {
                pendingOrder = nil
                actionError = ActionError(
                    title: "Could not reorder queue",
                    message: remote.errorMessage ?? "The queue order could not be saved."
                )
            }
        }
    }

    private func movePrompt(_ prompt: CantripRemoteQueuedPrompt, delta: Int) {
        let queued = displayedQueue
        guard let index = queued.firstIndex(where: { $0.id == prompt.id }) else { return }
        let target = index + delta
        guard queued.indices.contains(target) else { return }
        var ids = queued.map(\.id)
        let moved = ids.remove(at: index)
        ids.insert(moved, at: target)
        commitOrder(ids)
    }

    private func movePromptToEdge(_ prompt: CantripRemoteQueuedPrompt, toTop: Bool) {
        commitOrder(CantripQueueOrder.movedToEdge(id: prompt.id, toTop: toTop, in: displayedQueue))
    }

    private func toggleSelection(_ id: String) {
        if selectedIDs.contains(id) { selectedIDs.remove(id) } else { selectedIDs.insert(id) }
    }

    private func mergeSelected() {
        let ids = orderedSelection(in: displayedQueue)
        guard ids.count >= 2 else { return }
        isMerging = true
        Task {
            let ok = await remote.mergeQueuedPrompts(ids, sessionID: sessionID)
            isMerging = false
            if ok {
                selectedIDs.removeAll()
                mode = .browse
            } else {
                actionError = ActionError(
                    title: "Could not merge queued items",
                    message: remote.errorMessage ?? "The queued items could not be merged."
                )
            }
        }
    }

    private func togglePause(_ action: CantripQueueBanner.Action) {
        isTogglingPause = true
        Task {
            let ok: Bool
            switch action {
            case .resume: ok = await remote.resumeQueue(sessionID: sessionID)
            case .pause: ok = await remote.pauseQueue(sessionID: sessionID)
            }
            isTogglingPause = false
            if !ok {
                actionError = ActionError(
                    title: action == .pause ? "Could not pause queue" : "Could not resume queue",
                    message: remote.errorMessage ?? "Please try again in a moment."
                )
            }
        }
    }

    private func isBusy(_ prompt: CantripRemoteQueuedPrompt) -> Bool {
        sendingPromptID == prompt.id || remote.sendingQueuedPromptID == prompt.id
            || removingPromptID == prompt.id
            || forkingPromptID == prompt.id || remote.forkingQueuedPromptID == prompt.id
    }

    private func fork(_ prompt: CantripRemoteQueuedPrompt) {
        forkingPromptID = prompt.id
        Task {
            let child = await remote.forkQueuedPrompt(prompt.id, sessionID: sessionID)
            forkingPromptID = nil
            if child == nil {
                actionError = ActionError(
                    title: "Could not start a child tab",
                    message: remote.errorMessage
                        ?? "The child tab could not be confirmed. Check the tab list before trying again."
                )
            } else if session?.queuedCount == 0 {
                dismiss()
            }
        }
    }

    private func remove(_ prompt: CantripRemoteQueuedPrompt) {
        removingPromptID = prompt.id
        Task {
            let removed = await remote.removeQueuedPrompt(prompt.id, sessionID: sessionID)
            if !removed {
                actionError = ActionError(
                    title: "Could not remove message",
                    message: remote.errorMessage
                        ?? "Removal could not be confirmed. Check the queue before trying again."
                )
            }
            removingPromptID = nil
        }
    }

    private func sendNow(_ prompt: CantripRemoteQueuedPrompt) {
        sendingPromptID = prompt.id
        Task {
            let sent = await remote.sendQueuedPromptNow(prompt.id, sessionID: sessionID)
            sendingPromptID = nil
            if !sent {
                actionError = ActionError(
                    title: "Could not send message",
                    message: remote.errorMessage
                        ?? "Sending could not be confirmed. Check the conversation before trying again."
                )
            } else if session?.queuedCount == 0 {
                dismiss()
            }
        }
    }

    @ViewBuilder
    private func queueContents(_ session: CantripRemoteSession) -> some View {
        if session.queued != nil {
            let queued = displayedQueue
            let banner = CantripQueueBanner.make(for: session)
            let list = List {
                if let banner {
                    Section {
                        CantripQueueStatusBannerView(
                            banner: banner,
                            isBusy: isTogglingPause,
                            canAct: canMutate,
                            onAction: togglePause
                        )
                    }
                }
                Section {
                    ForEach(Array(queued.enumerated()), id: \.element.id) { index, prompt in
                        cardRow(for: prompt, index: index, total: queued.count, session: session)
                    }
                    .onMove(perform: mode == .reordering && canReorder ? { offsets, dest in
                        commitOrder(CantripQueueOrder.reorderedIDs(from: queued, moveOffsets: offsets, toOffset: dest))
                    } : nil)
                } header: {
                    if let reason = childTabsUnavailableReason {
                        Text(reason)
                            .textCase(nil)
                            .accessibilityIdentifier("cantrip-queue-child-unavailable")
                    }
                } footer: {
                    Text(mode == .reordering
                         ? "Drag handles or use the arrow controls to change execution order."
                         : mode == .selecting
                         ? "Select 2 or more items to merge them into one coordinated prompt in queue order."
                         : "Tap a card to inspect the full prompt. Items run in order unless sent now or started in a child tab.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            #if os(iOS)
            list.environment(\.editMode, .constant(mode == .reordering ? .active : .inactive))
            #else
            list
            #endif
        } else {
            ContentUnavailableView(
                "\(session.queuedCount) queued on your Mac",
                systemImage: "clock",
                description: Text("Update and relaunch Cantrip on your Mac to see the queued message contents.")
            )
        }
    }

    @ViewBuilder
    private func cardRow(
        for prompt: CantripRemoteQueuedPrompt,
        index: Int,
        total: Int,
        session: CantripRemoteSession
    ) -> some View {
        let summary = CantripQueueItemSummary.make(for: prompt)
        let forkEligible = CantripQueueItemSummary.isForkEligible(
            prompt: prompt,
            summary: summary,
            supportsChildTabs: supportsChildTabs,
            unavailableReason: childTabsUnavailableReason
        )
        let pillResult = summary.pills(
            for: prompt,
            index: index,
            isPaused: session.queuePaused == true,
            activeWaitHold: (session.activeWaitCount ?? 0) > 0,
            childMergeHold: session.childMergeHold == true
        )
        let isExpanded = mode == .browse && expandedIDs.contains(prompt.id)

        CantripQueueCardRow(
            prompt: prompt,
            summary: summary,
            index: index,
            total: total,
            mode: mode,
            isExpanded: isExpanded,
            isSelected: selectedIDs.contains(prompt.id),
            isBusy: isBusy(prompt),
            visiblePills: pillResult.visible,
            overflowPillCount: pillResult.overflowCount,
            canSendNow: canSendNow,
            canFork: canMutate && forkEligible,
            canEdit: canEdit,
            canReorder: canReorder,
            canMerge: canMerge && total >= 2,
            canRemove: canRemove,
            sessionID: sessionID,
            remote: remote,
            onToggleExpand: {
                guard CantripSwipeTaps.allowsTap() else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    if expandedIDs.contains(prompt.id) { expandedIDs.remove(prompt.id) }
                    else { expandedIDs.insert(prompt.id) }
                }
            },
            onToggleSelect: { toggleSelection(prompt.id) },
            onSendNow: { sendNow(prompt) },
            onFork: { fork(prompt) },
            onEdit: { editingPrompt = prompt },
            onMoveUp: { movePrompt(prompt, delta: -1) },
            onMoveDown: { movePrompt(prompt, delta: 1) },
            onMoveTop: { movePromptToEdge(prompt, toTop: true) },
            onMoveBottom: { movePromptToEdge(prompt, toTop: false) },
            onStartMerge: {
                selectedIDs = [prompt.id]
                mode = .selecting
            },
            onRequestRemove: { pendingRemoval = prompt }
        )
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if mode == .browse {
                if session.supportsQueueSendNow == true {
                    Button("Send now", systemImage: "arrow.up.circle") { sendNow(prompt) }
                        .tint(.blue)
                        .disabled(!canSendNow)
                }
                if forkEligible {
                    Button("Child tab", systemImage: CantripChildTabStyle.glyph) { fork(prompt) }
                        .tint(.teal)
                        .disabled(!canMutate)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if mode == .browse, session.supportsQueueRemoval == true {
                Button("Remove", systemImage: "trash") { pendingRemoval = prompt }
                    .tint(.red)
                    .disabled(!canRemove)
            }
        }
    }
}

private struct CantripQueueStatusBannerView: View {
    let banner: CantripQueueBanner
    let isBusy: Bool
    let canAct: Bool
    let onAction: (CantripQueueBanner.Action) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showWaitTitles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    bannerHeading
                    if let action = banner.action {
                        actionButton(action)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    bannerHeading
                    Spacer(minLength: 8)
                    if let action = banner.action {
                        actionButton(action)
                    }
                }
            }
            if banner.waitTitles.count > 1 {
                DisclosureGroup(isExpanded: $showWaitTitles) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(banner.waitTitles, id: \.self) { waitTitle in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "hourglass")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(verbatim: waitTitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("View \(banner.waitTitles.count) active waits")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(banner.tone.tint)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue.statusBanner")
    }

    private var bannerHeading: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: banner.icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(banner.tone.tint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = banner.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: CantripQueueBanner.Action) -> some View {
        switch action {
        case .resume:
            Button { onAction(.resume) } label: {
                Group {
                    if isBusy { ProgressView().controlSize(.small) }
                    else { Text("Resume").lineLimit(1) }
                }
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canAct)
            .accessibilityIdentifier("queue.resumeAll")
        case .pause:
            Button { onAction(.pause) } label: {
                Group {
                    if isBusy { ProgressView().controlSize(.small) }
                    else { Text("Pause").lineLimit(1) }
                }
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: true, vertical: false)
                .frame(minHeight: 32)
            }
            .buttonStyle(.bordered)
            .disabled(!canAct)
            .accessibilityLabel("Pause queue")
            .accessibilityHint("Finishes the current task without starting the next queued item")
            .accessibilityIdentifier("queue.pauseAll")
        }
    }
}

private struct CantripQueueCardRow: View {
    let prompt: CantripRemoteQueuedPrompt
    let summary: CantripQueueItemSummary
    let index: Int
    let total: Int
    let mode: CantripQueueView.Mode
    let isExpanded: Bool
    let isSelected: Bool
    let isBusy: Bool
    let visiblePills: [CantripQueuePill]
    let overflowPillCount: Int
    let canSendNow: Bool
    let canFork: Bool
    let canEdit: Bool
    let canReorder: Bool
    let canMerge: Bool
    let canRemove: Bool
    let sessionID: String
    let remote: CantripRemoteModel
    let onToggleExpand: () -> Void
    let onToggleSelect: () -> Void
    let onSendNow: () -> Void
    let onFork: () -> Void
    let onEdit: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveTop: () -> Void
    let onMoveBottom: () -> Void
    let onStartMerge: () -> Void
    let onRequestRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                if mode == .selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                        .frame(width: 28, height: 28)
                        .accessibilityHidden(true)
                }
                ordinalBadge
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: summary.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(isExpanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !visiblePills.isEmpty {
                        CantripQueuePillStrip(pills: visiblePills, overflowCount: overflowPillCount)
                    }
                    if !isExpanded, mode == .browse, let excerpt = summary.excerpt {
                        Text(verbatim: excerpt)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                trailingControl
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if mode == .selecting { onToggleSelect() }
                else if mode == .browse { onToggleExpand() }
            }
            .accessibilityAddTraits(mode == .selecting ? (isSelected ? [.isButton, .isSelected] : .isButton) : .isButton)
            .accessibilityLabel("#\(index + 1), \(summary.title)")
            .accessibilityHint(mode == .selecting
                               ? (isSelected ? "Deselects this item for merging" : "Selects this item for merging")
                               : mode == .browse
                               ? (isExpanded ? "Collapses prompt details" : "Expands full prompt and actions")
                               : "Drag or use move buttons to reorder")

            if isExpanded {
                expandedBody
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cantrip-queue-card-\(index)")
    }

    private var ordinalBadge: some View {
        Text("#\(index + 1)")
            .font(.caption2.weight(.bold).monospacedDigit())
            .foregroundStyle(index == 0 ? Color.accentColor : Color.secondary)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                index == 0 ? Color.accentColor.opacity(0.14) : CantripChildTabStyle.neutralFill,
                in: Capsule()
            )
            .padding(.top, 1)
    }

    @ViewBuilder
    private var trailingControl: some View {
        if isBusy {
            ProgressView()
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("Updating queued item")
        } else if mode == .reordering {
            HStack(spacing: 2) {
                Button(action: onMoveUp) {
                    Image(systemName: "chevron.up")
                        .frame(minWidth: 36, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!canReorder || index == 0)
                .accessibilityLabel("Move #\(index + 1) earlier")
                Button(action: onMoveDown) {
                    Image(systemName: "chevron.down")
                        .frame(minWidth: 36, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(!canReorder || index >= total - 1)
                .accessibilityLabel("Move #\(index + 1) later")
            }
        } else if mode == .browse {
            Menu {
                if canSendNow {
                    Button("Send now", systemImage: "arrow.up.circle", action: onSendNow)
                }
                if canFork {
                    Button("Run in child tab", systemImage: CantripChildTabStyle.glyph, action: onFork)
                }
                if canEdit {
                    Button("Edit prompt", systemImage: "pencil", action: onEdit)
                }
                if canReorder, total >= 2 {
                    Divider()
                    if index > 0 {
                        Button("Move to top", systemImage: "arrow.up.to.line", action: onMoveTop)
                        Button("Move earlier", systemImage: "chevron.up", action: onMoveUp)
                    }
                    if index < total - 1 {
                        Button("Move later", systemImage: "chevron.down", action: onMoveDown)
                        Button("Move to bottom", systemImage: "arrow.down.to.line", action: onMoveBottom)
                    }
                }
                if canMerge {
                    Divider()
                    Button("Merge with others…", systemImage: "arrow.triangle.merge", action: onStartMerge)
                }
                if canRemove {
                    Divider()
                    Button("Remove…", systemImage: "trash", role: .destructive, action: onRequestRemove)
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Actions for #\(index + 1), \(summary.title)")
            .accessibilityIdentifier("cantrip-queue-menu-\(index)")
        }
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if summary.isHandoff {
                HStack(spacing: 5) {
                    Image(systemName: "house")
                    Text("From Cantrip Home")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            }
            if !summary.dependsOn.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Dependencies")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(summary.dependsOn, id: \.self) { dep in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "link")
                            Text(verbatim: dep)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.caption)
                        .foregroundStyle(CantripChildTabStyle.work)
                    }
                }
            }
            if let reason = prompt.plan?.reason, !reason.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: prompt.plan?.kind == .fork ? CantripChildTabStyle.glyph : "info.circle")
                    Text(verbatim: reason)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .foregroundStyle(prompt.plan?.kind == .fork ? CantripChildTabStyle.lane : .secondary)
            }
            PromptTextView(text: prompt.presentedText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ChatImageGallery(
                images: (prompt.images ?? []).map { $0.inSession(sessionID) }, remote: remote
            )
            if canSendNow || canFork {
                CantripChildFlowLayout(spacing: 8, lineSpacing: 8) {
                    if canSendNow {
                        Button(action: onSendNow) {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.up.circle")
                                Text("Send now")
                            }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 36)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if canFork {
                        Button(action: onFork) {
                            HStack(spacing: 5) {
                                Image(systemName: CantripChildTabStyle.glyph)
                                Text("Run in child tab")
                            }
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 36)
                        }
                        .buttonStyle(.bordered)
                        .tint(CantripChildTabStyle.lane)
                        .accessibilityIdentifier("cantrip-queue-fork-\(index)")
                    }
                }
            }
        }
        .padding(.top, 2)
    }
}

private struct CantripQueuePillStrip: View {
    let pills: [CantripQueuePill]
    let overflowCount: Int
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        CantripChildFlowLayout(spacing: 6, lineSpacing: 5) {
            ForEach(pills) { pill in
                let displayLabel = dynamicTypeSize.isAccessibilitySize && pill.id == "depends"
                    ? "Dependency"
                    : pill.label
                HStack(spacing: 4) {
                    Image(systemName: pill.icon)
                        .font(.caption2.weight(.semibold))
                    Text(verbatim: displayLabel)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(pill.tone.tint)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(pill.tone.background, in: Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(pill.label)
            }
            if overflowCount > 0 {
                Text("+\(overflowCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(CantripChildTabStyle.neutralFill, in: Capsule())
            }
        }
    }
}

private struct CantripQueueSelectionBar: View {
    let selectedCount: Int
    let isMerging: Bool
    let canMerge: Bool
    let onMerge: () -> Void
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(selectedCount == 0 ? "Select 2+ items" : "\(selectedCount) selected")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selectedCount == 0 ? .secondary : .primary)
            Spacer()
            if selectedCount > 0 {
                Button("Clear", action: onClear)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(isMerging)
            }
            Button(action: onMerge) {
                HStack(spacing: 6) {
                    if isMerging { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.triangle.merge") }
                    Text(selectedCount >= 2 ? "Merge \(selectedCount)" : "Merge")
                }
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 36)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canMerge || selectedCount < 2 || isMerging)
            .accessibilityIdentifier("queue.mergeSelected")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct CantripQueueEditSheet: View {
    let prompt: CantripRemoteQueuedPrompt
    let onSave: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var saving = false

    init(prompt: CantripRemoteQueuedPrompt, onSave: @escaping (String) async -> Bool) {
        self.prompt = prompt
        self.onSave = onSave
        _draft = State(initialValue: prompt.text)
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $draft)
                .font(.body)
                .padding(12)
                .navigationTitle("Edit queued prompt")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                            .disabled(saving)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            saving = true
                            Task {
                                let ok = await onSave(trimmed)
                                saving = false
                                if ok { dismiss() }
                            }
                        }
                        .disabled(saving || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
    }
}
