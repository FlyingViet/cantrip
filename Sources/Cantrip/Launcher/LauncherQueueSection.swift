import SwiftUI

/// Summary-first inline queue section for the macOS Spotlight Launcher panel: condensed status
/// banner with Pause/Resume, up to 3 scannable rows (expandable when more exist), inline Send now,
/// overflow menu (Edit, Run in Child Tab, Move, Remove), and edit/confirm sheets.
struct LauncherQueueSection: View {
    @ObservedObject var session: ChatSession
    let manager: SessionManager
    let onFork: (UUID) -> Void

    @State private var showAll = false
    @State private var expandedIDs: Set<UUID> = []
    @State private var editingItem: QueuedPrompt?
    @State private var editDraft = ""
    @State private var pendingRemoval: QueuedPrompt?

    private static let collapsedLimit = 3

    private var bannerInfo: (icon: String, tint: Color, title: String, detail: String?, actionLabel: String?, isResume: Bool) {
        let count = session.queued.count
        if session.queuePaused {
            return ("pause.circle.fill", .orange, "Queue paused (\(count))",
                    session.isStreaming ? "Current work continues; Resume when ready." : "Tap Resume or Send now.",
                    "Resume", true)
        }
        if session.queueHeldByFailedRun || session.hasRestoredInterruptedRun {
            return ("exclamationmark.triangle.fill", .red, "Queue held after an error (\(count))",
                    session.deliveryStatus, nil, false)
        }
        if session.childMergeHold, let device = TabPlacements.movingTo(session.id) {
            return ("arrow.left.arrow.right", ChildTabColors.lane, "Moving to \(device) (\(count))", nil, "Pause", false)
        }
        if session.childMergeHold, TabPlacements.isPlacing(session.id) {
            return ("arrow.left.arrow.right", ChildTabColors.lane, "Choosing a device (\(count))", nil, "Pause", false)
        }
        if session.childMergeHold {
            return ("arrow.triangle.branch", ChildTabColors.lane, "Waiting for child tab to merge (\(count))",
                    nil, "Pause", false)
        }
        let waits = session.queueHoldingActiveWaits
        if !waits.isEmpty {
            let label = waits.count == 1 ? "Waiting for “\(waits[0].title)”" : "Waiting on \(waits.count) active waits"
            return ("hourglass", LauncherView.waitingIndigo, "\(label) · \(count) queued", nil, "Pause", false)
        }
        if let reason = session.queueHoldReason {
            return ("clock.fill", .orange, "Queue held (\(count))", session.deliveryStatus ?? reason, nil, false)
        }
        return ("clock", .secondary, "Queued (\(count))",
                session.deliveryStatus, session.isStreaming ? "Pause" : nil, false)
    }

    var body: some View {
        let items = session.queued
        let visible = showAll ? items : Array(items.prefix(Self.collapsedLimit))
        let hiddenCount = max(0, items.count - visible.count)
        let banner = bannerInfo

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: banner.icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(banner.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(banner.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let detail = banner.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if let actionLabel = banner.actionLabel {
                    Button(actionLabel) {
                        if banner.isResume { session.resumeQueue() } else { session.pauseQueue() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help(banner.isResume ? "Run the queued messages again" : "Finish current work without starting queued items")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))

            ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                queueRow(item, index: index, total: items.count)
            }

            if hiddenCount > 0 || (showAll && items.count > Self.collapsedLimit) {
                Button(showAll ? "Show fewer" : "Show \(hiddenCount) more queued…") {
                    withAnimation(.easeOut(duration: 0.14)) { showAll.toggle() }
                }
                .buttonStyle(.plain)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            }
        }
        .sheet(item: $editingItem) { item in
            VStack(alignment: .leading, spacing: 10) {
                Text("Edit queued prompt").font(.headline)
                TextEditor(text: $editDraft)
                    .font(.body)
                    .frame(minWidth: 420, minHeight: 200)
                HStack {
                    Spacer()
                    Button("Cancel") { editingItem = nil }
                    Button("Save") {
                        _ = try? QueueManagementService.edit(
                            tabReference: session.id.uuidString,
                            itemReference: item.id.uuidString,
                            text: editDraft,
                            from: nil,
                            manager: manager
                        )
                        editingItem = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(editDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(16)
        }
        .alert(
            pendingRemoval.map { "Remove “\(cleanTitle(for: $0))”?" } ?? "Remove queued message?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
        ) {
            Button("Remove", role: .destructive) {
                if let item = pendingRemoval {
                    pendingRemoval = nil
                    if let idx = session.queued.firstIndex(where: { $0.id == item.id }) {
                        let removed = session.queued[idx]
                        session.removeQueued(at: idx)
                        CantripHomeDelegations.shared.syncRemovedQueuedItem(tabID: session.id, item: removed)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("This removes the item from the queue without stopping the current task.")
        }
    }

    @ViewBuilder
    private func queueRow(_ item: QueuedPrompt, index: Int, total: Int) -> some View {
        let title = cleanTitle(for: item)
        let deps = ChatSession.extractDependencies(from: [item.text])
        let plan = session.queuePlans[item.id]
        let unavailable = session.supportsChildTabs ? manager.childTabs.forkUnavailableReason(session) : "Unavailable"
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let forkEligible = session.supportsChildTabs && unavailable == nil && item.waitNotice == nil
            && deps.isEmpty && !trimmed.hasPrefix("/") && !trimmed.hasPrefix("!")
        let expanded = expandedIDs.contains(item.id)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("#\(index + 1)")
                    .font(.caption2.weight(.bold).monospacedDigit())
                    .foregroundStyle(index == 0 ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(index == 0 ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.08), in: Capsule())
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        if expanded { expandedIDs.remove(item.id) } else { expandedIDs.insert(item.id) }
                    }
                } label: {
                    Text(verbatim: title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                if !deps.isEmpty {
                    pill(deps.count == 1 ? "Depends on" : "Blocked ×\(deps.count)", color: .orange)
                } else if item.waitNotice != nil {
                    pill("Wait notice", color: ChildTabColors.lane)
                } else if plan?.kind == .fork && forkEligible {
                    pill("Child tab", color: ChildTabColors.lane)
                }
                Button(action: { session.sendQueuedNow(id: item.id) }) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help("Send now without waiting")
                .accessibilityLabel("Send #\(index + 1) now")
                Menu {
                    Button("Send now") { session.sendQueuedNow(id: item.id) }
                    if forkEligible {
                        Button("Run in child tab") { onFork(item.id) }
                    }
                    Button("Edit prompt…") {
                        editDraft = item.text
                        editingItem = item
                    }
                    if total > 1 {
                        Divider()
                        if index > 0 {
                            Button("Move to top") { try? session.moveQueued(id: item.id, toIndex: 0) }
                            Button("Move earlier") { try? session.moveQueued(id: item.id, toIndex: index - 1) }
                        }
                        if index < total - 1 {
                            Button("Move later") { try? session.moveQueued(id: item.id, toIndex: index + 1) }
                            Button("Move to bottom") { try? session.moveQueued(id: item.id, toIndex: total - 1) }
                        }
                    }
                    Divider()
                    Button("Remove…", role: .destructive) { pendingRemoval = item }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Actions for #\(index + 1)")
            }
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    if !deps.isEmpty {
                        Text("Depends on: " + deps.joined(separator: "; "))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    if let reason = plan?.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    PromptTextView(text: item.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 28)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pill(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
            .lineLimit(1)
    }

    private func cleanTitle(for item: QueuedPrompt) -> String {
        if let waitTitle = item.waitNotice?.title, !waitTitle.isEmpty { return waitTitle }
        if let notice = AutomatedNotice.parse(item.text) {
            return TabInsight.oneLine(notice.compactPreview, 88)
        }
        if let handoff = CantripHomeDelegations.shared.queuedDelegation(inTab: session.id, for: item),
           !handoff.summary.isEmpty {
            return TabInsight.oneLine(handoff.summary, 88)
        }
        if let planTitle = session.queuePlans[item.id]?.title, !planTitle.isEmpty {
            return TabInsight.oneLine(planTitle, 88)
        }
        let plain = TabMentions.plain(item.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let paragraphs = plain.components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var body = paragraphs.first(where: { !$0.hasPrefix("(Handed off by") && !$0.hasPrefix("Depends on:") }) ?? plain
        if body.hasPrefix("Goal:") {
            body = String(body.dropFirst("Goal:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return TabInsight.oneLine(body, 88)
    }
}

/// Compact live-steering and clean-pause strip for macOS Spotlight Launcher tabs.
struct LauncherTabControlBar: View {
    @ObservedObject var session: ChatSession
    @State private var showingSteer = false
    @State private var steerDraft = ""
    @State private var confirmingPause = false

    private var supported: Bool {
        !session.isPrivate && !session.isLocalPrivate && !session.isMuseTab
    }

    var body: some View {
        if supported && (session.isTabCleanPaused || session.isStreaming) {
            HStack(spacing: 8) {
                if session.isTabCleanPaused {
                    HStack(spacing: 4) {
                        Image(systemName: "pause.circle.fill")
                        Text(session.tabPausedReason.map { "Paused · \($0)" } ?? "Paused")
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                } else if let note = session.tabSteeredNote, !note.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                        Text("Steered · \(note)")
                            .lineLimit(1)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                Spacer(minLength: 0)
                if session.isTabCleanPaused {
                    Button {
                        _ = try? session.resumePausedTab()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                if session.isStreaming {
                    Button {
                        showingSteer = true
                    } label: {
                        Label("Steer…", systemImage: "arrow.triangle.turn.up.right.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        confirmingPause = true
                    } label: {
                        Label("Pause", systemImage: "pause.circle")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .popover(isPresented: $showingSteer) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Steer “\(session.title)”").font(.headline)
                    Text("The agent reads this at its next step, without losing work in progress. The tab shows when it was read.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $steerDraft)
                        .font(.body)
                        .frame(width: 320, height: 90)
                        .padding(4)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    HStack {
                        Spacer()
                        Button("Cancel") { showingSteer = false }
                        Button("Inject") {
                            let note = steerDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !note.isEmpty else { return }
                            _ = try? session.steerActiveTurnSync(note, source: "Launcher")
                            steerDraft = ""
                            showingSteer = false
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(steerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(12)
            }
            .confirmationDialog("Clean Pause “\(session.title)”?", isPresented: $confirmingPause) {
                Button("Clean Pause") { _ = try? session.cleanPauseTab() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Checkpoint current work and pause queued work.")
            }
        }
    }
}
