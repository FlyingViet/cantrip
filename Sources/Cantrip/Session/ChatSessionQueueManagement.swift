import Foundation

struct QueueManagementError: LocalizedError, Equatable {
    let status: Int
    let message: String

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }

    var errorDescription: String? { message }
}

struct QueueMergeOutcome: Equatable {
    let mergedItem: QueuedPrompt
    let targetIndex: Int
    let originalItems: [QueuedPrompt]
    let removedItems: [QueuedPrompt]
}

@MainActor
extension ChatSession {
    /// Maximum length for an edited or merged queued prompt (room for consolidated multi-handoff briefs).
    static let maximumQueuedPromptLength = 16_000

    /// True while a restored interrupted run from a prior host exit/restart is still waiting on this tab.
    var hasRestoredInterruptedRun: Bool {
        restoredRun != nil && canResume && currentRunID == restoredRun?.id
    }

    /// True when this tab has a restored interrupted run that will auto-resume on launch
    /// (between `restoreDurableState()` and `continueAfterLaunch()`). While true, nothing may
    /// dequeue queued items ahead of the interrupted run.
    var awaitsLaunchResume: Bool {
        guard let run = restoredRun, canResume, currentRunID == run.id else { return false }
        guard !run.stoppedOnFailure || runsUnattended else { return false }
        return run.launchResumes < Self.launchResumeLimit
    }

    /// Ensures queue durability events always have a run ID even if queued before the first turn.
    func ensureJournalRunID() -> UUID {
        if let runID = currentRunID ?? lastJournalRunID { return runID }
        let runID = UUID()
        lastJournalRunID = runID
        return runID
    }

    // MARK: - Shutdown & graceful restart checkpointing

    /// Checkpoints this session before host exit or graceful restart so running turns stay
    /// resumable in `RunJournal`, partial output is persisted, and terminating backend child
    /// processes can never emit spurious `.done` or `.failure` events that corrupt recovery.
    /// Returns true if an active in-flight run was checkpointed for post-restart resume.
    @discardableResult
    func checkpointForGracefulShutdown(gracefulRestart: Bool = false) -> Bool {
        watchdog?.invalidate()
        watchdog = nil
        invalidateRouting()
        invalidateGrouping()
        planningTask?.cancel()
        planningTask = nil
        // Orphan any trailing events emitted while backend processes exit during shutdown.
        streamGeneration += 1

        let hadActiveRun = isStreaming && currentRunID != nil
        if hadActiveRun, !isPrivate {
            if gracefulRestart {
                recordInterruption(RunJournal.gracefulRestartReason)
            }
            persistTranscript()
        } else if !isPrivate, !messages.isEmpty {
            persistTranscript()
        }

        terminateBackendsForShutdown()
        shellProcess?.terminate()
        shellProcess = nil
        shellAskpass?.stop()
        shellAskpass = nil
        return hadActiveRun
    }

    /// Cleanly stops every backend process owned by this session without triggering failure/done
    /// handlers or erasing persisted CLI session IDs.
    func terminateBackendsForShutdown(graceSeconds: TimeInterval = 0.5) {
        copilot.terminateProcessForShutdown(graceSeconds: graceSeconds)
        copilotRemote.terminateProcessForShutdown(graceSeconds: graceSeconds)
        claudeCode.terminateProcessForShutdown(graceSeconds: graceSeconds)
        codex.terminateProcessForShutdown(graceSeconds: graceSeconds)
        antigravity.terminateProcessForShutdown(graceSeconds: graceSeconds)
        acp.terminateProcessForShutdown(graceSeconds: graceSeconds)
        localModel.terminateProcessForShutdown(graceSeconds: graceSeconds)
        privateLocalModel.terminateProcessForShutdown(graceSeconds: graceSeconds)
        for backend in backendOverrides.values {
            backend.terminateProcessForShutdown(graceSeconds: graceSeconds)
        }
        for backend in councilInstances.values {
            backend.terminateProcessForShutdown(graceSeconds: graceSeconds)
        }
    }

    // MARK: - Queue edit, merge, and reorder

    /// Replaces the text of a queued prompt in place while preserving its position and metadata.
    @discardableResult
    func editQueued(id: UUID, text: String) throws -> (previous: QueuedPrompt, updated: QueuedPrompt, index: Int) {
        try validateBotMessage(text)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QueueManagementError(400, "Queued prompt text can't be empty.")
        }
        guard trimmed.count <= Self.maximumQueuedPromptLength else {
            throw QueueManagementError(400, "Queued prompt must be at most \(Self.maximumQueuedPromptLength) characters.")
        }
        guard let index = queued.firstIndex(where: { $0.id == id }) else {
            throw QueueManagementError(409, "This message is no longer queued. It may have started or been removed.")
        }
        try requireMutableQueueItem(id)

        let existing = queued[index]
        let updated = QueuedPrompt(
            id: existing.id,
            text: trimmed,
            includesAmbientContext: existing.includesAmbientContext,
            waitNotice: existing.waitNotice,
            replyTo: existing.replyTo, queuedAt: existing.queuedAt
        )
        invalidateGrouping()
        queuePlans[id] = nil
        plannedKey = ""
        queued[index] = updated
        recordQueueEvent(.queueAdded, item: updated)
        deliveryStatus = "Updated queued message #\(index + 1)."
        return (existing, updated, index)
    }

    /// Merges two or more queued prompts into a single consolidated prompt at the earliest item's
    /// queue position, preserving handoff headers, dependencies, and metadata.
    @discardableResult
    func mergeQueued(
        ids: [UUID],
        text: String? = nil,
        clearDependsOn: Bool = false
    ) throws -> QueueMergeOutcome {
        var uniqueIDs: [UUID] = []
        var seen = Set<UUID>()
        for id in ids {
            guard seen.insert(id).inserted else {
                throw QueueManagementError(400, "Duplicate queue item ID \(id.uuidString) in merge request.")
            }
            uniqueIDs.append(id)
        }
        guard uniqueIDs.count >= 2 else {
            throw QueueManagementError(400, "Merging requires at least two distinct queued items.")
        }

        var indexed: [(index: Int, item: QueuedPrompt)] = []
        for id in uniqueIDs {
            guard let index = queued.firstIndex(where: { $0.id == id }) else {
                throw QueueManagementError(409, "Queue item \(id.uuidString) is no longer queued. It may have started or been removed.")
            }
            try requireMutableQueueItem(id)
            indexed.append((index, queued[index]))
        }
        indexed.sort { $0.index < $1.index }

        let orderedItems = indexed.map(\.item)
        let targetIndex = indexed[0].index
        let mergedText = try Self.composeMergedPrompt(
            from: orderedItems,
            customText: text,
            clearDependsOn: clearDependsOn
        )
        try validateBotMessage(mergedText)
        let mergedWaitNotice = Self.mergedWaitNotice(from: orderedItems)
        let mergedItem = QueuedPrompt(
            id: orderedItems[0].id,
            text: mergedText,
            includesAmbientContext: orderedItems.allSatisfy(\.includesAmbientContext),
            waitNotice: mergedWaitNotice,
            replyTo: orderedItems.compactMap(\.replyTo).first, queuedAt: orderedItems.compactMap(\.queuedAt).min()
        )

        invalidateGrouping()
        for item in orderedItems { queuePlans[item.id] = nil }
        plannedKey = ""

        var nextQueue = queued
        nextQueue[targetIndex] = mergedItem
        let removedIndices = indexed.dropFirst().map(\.index).sorted(by: >)
        for index in removedIndices {
            nextQueue.remove(at: index)
        }
        queued = nextQueue

        // Persist the updated surviving prompt and remove absorbed entries durably.
        recordQueueEvent(.queueAdded, item: mergedItem)
        let removedItems = Array(orderedItems.dropFirst())
        for item in removedItems {
            recordQueueEvent(.queueRemoved, item: item)
        }
        deliveryStatus = "Merged \(orderedItems.count) queued messages into position #\(targetIndex + 1)."
        return QueueMergeOutcome(
            mergedItem: mergedItem,
            targetIndex: targetIndex,
            originalItems: orderedItems,
            removedItems: removedItems
        )
    }

    /// Reorders the entire queue to match `ids`, which must be an exact permutation of `queued`.
    func reorderQueued(ids: [UUID]) throws {
        guard !queued.isEmpty else {
            throw QueueManagementError(409, "The queue is empty.")
        }
        let currentIDs = queued.map(\.id)
        guard ids.count == currentIDs.count, Set(ids) == Set(currentIDs) else {
            throw QueueManagementError(400, "Queue reorder must list every currently queued item exactly once.")
        }
        if ids == currentIDs { return }

        for (newIndex, id) in ids.enumerated() where currentIDs[newIndex] != id {
            try requireMutableQueueItem(id)
        }
        let byID = Dictionary(uniqueKeysWithValues: queued.map { ($0.id, $0) })
        invalidateGrouping()
        plannedKey = ""
        queued = ids.compactMap { byID[$0] }
        recordQueueReorder()
        deliveryStatus = "Updated queue order (\(queued.count) items)."
    }

    /// Moves a single queued item to 0-based `toIndex`.
    func moveQueued(id: UUID, toIndex: Int) throws {
        guard let fromIndex = queued.firstIndex(where: { $0.id == id }) else {
            throw QueueManagementError(409, "This message is no longer queued. It may have started or been removed.")
        }
        guard (0..<queued.count).contains(toIndex) else {
            throw QueueManagementError(400, "Target position must be between 1 and \(queued.count).")
        }
        if fromIndex == toIndex { return }
        var ids = queued.map(\.id)
        let moved = ids.remove(at: fromIndex)
        ids.insert(moved, at: toIndex)
        try reorderQueued(ids: ids)
    }

    func recordQueueReorder() {
        let runID = ensureJournalRunID()
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .queueReordered
        )
        event.queueOrder = queued.map(\.id)
        appendRunEvent(event, durable: true)
    }

    // MARK: - Helpers

    private func requireMutableQueueItem(_ id: UUID) throws {
        if isDeliveringQueued(id) {
            throw QueueManagementError(409, "This queued message is already being delivered to the running turn.")
        }
        if Self.queuedItemClaimedElsewhere?(id) == true {
            throw QueueManagementError(409, "This queued message is currently moving into a child tab.")
        }
    }

    /// Builds a clean consolidated prompt from `items`, preserving Home handoff headers and
    /// `Depends on:` metadata so merged handoffs stay unattended-safe and respect dependencies.
    nonisolated static func composeMergedPrompt(
        from items: [QueuedPrompt],
        customText: String?,
        clearDependsOn: Bool
    ) throws -> String {
        let handoffHeader = items.compactMap { extractHandoffHeader(from: $0.text) }.first
        let dependencies = clearDependsOn ? [] : extractDependencies(from: items.map(\.text))

        if let rawCustom = customText {
            let trimmed = rawCustom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw QueueManagementError(400, "Merged prompt text can't be empty.")
            }
            var result = trimmed
            if let header = handoffHeader, !result.hasPrefix("(Handed off by") {
                result = header + "\n\n" + result
            }
            if !dependencies.isEmpty,
               !result.contains("\n\n" + CantripHomeHandoffBrief.dependsOnLabel),
               !result.hasPrefix(CantripHomeHandoffBrief.dependsOnLabel) {
                result += "\n\n" + CantripHomeHandoffBrief.dependsOnLabel + dependencies.joined(separator: "; ")
            }
            guard result.count <= maximumQueuedPromptLength else {
                throw QueueManagementError(400, "Merged prompt exceeds \(maximumQueuedPromptLength) characters.")
            }
            return result
        }

        // Auto-synthesize a clean merged prompt when no custom rewrite is provided.
        let strippedBodies = items.map { stripHandoffHeaderAndDependencies(from: $0.text) }
        var sections: [String] = []
        if let header = handoffHeader {
            sections.append(header)
        }
        let numbered = strippedBodies.enumerated().map { offset, body in
            "### Part \(offset + 1)\n\(body)"
        }.joined(separator: "\n\n")
        sections.append("Consolidated request (merged from \(items.count) queued items — address all parts in one coordinated pass):\n\n\(numbered)")
        if !dependencies.isEmpty {
            sections.append(CantripHomeHandoffBrief.dependsOnLabel + dependencies.joined(separator: "; "))
        }
        let combined = sections.joined(separator: "\n\n")
        guard combined.count <= maximumQueuedPromptLength else {
            throw QueueManagementError(
                400,
                "Auto-merged prompt exceeds \(maximumQueuedPromptLength) characters; pass concise consolidated `--text`."
            )
        }
        return combined
    }

    nonisolated static func extractHandoffHeader(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("(Handed off by") else { return nil }
        if let end = trimmed.range(of: "\n\n") {
            return String(trimmed[..<end.lowerBound])
        }
        return trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init)
    }

    nonisolated static func extractDependencies(from texts: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let prefix = CantripHomeHandoffBrief.dependsOnLabel
        for text in texts {
            for paragraph in text.components(separatedBy: "\n\n") {
                let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix(prefix) else { continue }
                let body = String(trimmed.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty, seen.insert(body.lowercased()).inserted else { continue }
                result.append(body)
            }
        }
        return result
    }

    nonisolated private static func stripHandoffHeaderAndDependencies(from text: String) -> String {
        var paragraphs = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n\n")
        if let first = paragraphs.first, first.hasPrefix("(Handed off by") {
            paragraphs.removeFirst()
        }
        paragraphs.removeAll {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .hasPrefix(CantripHomeHandoffBrief.dependsOnLabel)
        }
        let body = paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : body
    }

    nonisolated private static func mergedWaitNotice(from items: [QueuedPrompt]) -> WaitNotice? {
        let notices = items.compactMap(\.waitNotice)
        guard var latest = notices.last else { return nil }
        if notices.count > 1 {
            var folded: [String] = []
            for earlier in notices.dropLast() {
                let output = earlier.files.first.map { " (output: \($0))" } ?? ""
                folded += earlier.earlier + [earlier.ended + output]
            }
            latest.earlier = Array((folded + latest.earlier).suffix(maximumFoldedWaitNotices))
        }
        return latest
    }
}
