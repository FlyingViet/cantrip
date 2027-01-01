import Foundation

/// Stacked child tabs (Mercurial-style stacked changes): when a handoff depends on work in an
/// unfinished child tab of the same parent and repository, it starts at once in its own child tab
/// whose branch begins at that child's tip (`stacked on`), restacks automatically whenever the
/// lower child gets new commits or rebases, shows only its own diff/file counts, never lands ahead
/// of the lower child, and holds + asks the user (move onto base or discard) if the lower child is
/// discarded or fails for good. Docs: sessions-and-council.md "Stacked child tabs".
enum ChildTabStack {
    /// Maximum stack depth: 1 (base child on main) -> 2 (B on A) -> 3 (C on B). A 4th stays queued.
    static let maxStackDepth = 3

    enum RestackResult: Equatable, Sendable {
        case upToDate
        case restacked(oldBase: String, newBase: String, newHead: String,
                       files: [ChildTab.FileChange], commits: [String])
        case conflict(files: [String], excerpt: String?, newBase: String)
        case failed(String)
    }

    struct RestackEvent: Equatable, Sendable {
        let childID: UUID
        let lowerID: UUID
        let outcome: RestackResult
    }

    /// Safely rebases `branch` in `worktree` from `oldBase` onto `newBase` (`git rebase --onto`).
    /// Never drops commits or uncommitted work: dirty changes (tracked + untracked) are stashed
    /// before rebasing and restored afterward; any conflict or stash-apply failure rolls back to the
    /// exact original HEAD and restores the uncommitted work byte-for-byte.
    static func restack(worktree: String, branch: String, oldBase: String, newBase: String,
                        lowerLabel: String) -> RestackResult {
        guard oldBase != newBase else { return .upToDate }
        guard FileManager.default.fileExists(atPath: worktree) else {
            return .failed("the worktree \(worktree) is missing")
        }
        if let operation = ChildTabGit.operationInProgress(worktree) {
            return .failed("\(operation) is already in progress in \(worktree)")
        }
        guard let origHead = ChildTabGit.head(worktree) else {
            return .failed("couldn't read HEAD in \(worktree)")
        }
        guard ChildTabGit.commit(worktree, newBase) != nil else {
            return .failed("new base commit \(newBase.prefix(9)) isn't available")
        }
        // Already based on `newBase` (e.g., manual rebase in the child tab).
        if ChildTabGit.isAncestor(worktree, newBase, of: origHead),
           ChildTabGit.commit(worktree, oldBase) == nil || !ChildTabGit.isAncestor(worktree, origHead, of: newBase) {
            // If `oldBase` is already an ancestor of `newBase` and `newBase` is already an ancestor
            // of `origHead`, the branch already contains `newBase`.
            if ChildTabGit.isAncestor(worktree, oldBase, of: newBase) {
                let files = ChildTabGit.numstat(repo: worktree, base: newBase, branch: branch)
                let commits = ChildTabGit.commitLines(worktree, base: newBase, branch: branch, limit: ChildTabMerge.commitLimit)
                return .restacked(oldBase: oldBase, newBase: newBase, newHead: origHead, files: files, commits: commits)
            }
        }

        // Preserve any uncommitted work (including untracked files) across the rebase.
        var stashRef: String?
        if ChildTabGit.isDirty(worktree) {
            let push = ChildTabGit.run(
                worktree,
                ["stash", "push", "--include-untracked", "-m", "cantrip-restack-\(branch)"],
                timeout: 120
            )
            guard push?.succeeded == true,
                  let sha = ChildTabGit.commit(worktree, "refs/stash"),
                  !ChildTabGit.isDirty(worktree) else {
                let detail = push.map { ($0.error.isEmpty ? $0.output : $0.error).trimmingCharacters(in: .whitespacesAndNewlines) }
                return .failed("couldn't preserve uncommitted work before restacking: \(detail ?? "git stash failed")")
            }
            stashRef = sha
        }

        func restoreOriginalState(dropStash: Bool = true) {
            _ = ChildTabGit.run(worktree, ["rebase", "--abort"], timeout: 60)
            _ = ChildTabGit.run(worktree, ["checkout", "-q", "-B", branch, origHead], timeout: 60)
            _ = ChildTabGit.run(worktree, ["reset", "--hard", "-q", origHead], timeout: 60)
            guard let sha = stashRef else { return }
            let applied = ChildTabGit.run(worktree, ["stash", "apply", "--index", "-q", sha], timeout: 120)
                ?? ChildTabGit.run(worktree, ["stash", "apply", "-q", sha], timeout: 120)
            if applied?.succeeded != true {
                _ = ChildTabGit.run(worktree, ["stash", "apply", "-q", sha], timeout: 120)
            }
            if dropStash, ChildTabGit.commit(worktree, "refs/stash") == sha {
                _ = ChildTabGit.run(worktree, ["stash", "drop", "-q", "stash@{0}"], timeout: 30)
            }
        }

        let rebaseArgs = ["rebase", "--onto", newBase, oldBase, branch]
        var result = ChildTabGit.run(worktree, rebaseArgs, timeout: 300)
        if result?.succeeded != true {
            let text = ((result?.error ?? "") + "\n" + (result?.output ?? ""))
            if text.contains("Please tell me who you are") || text.contains("auto-detect email") {
                _ = ChildTabGit.run(worktree, ["rebase", "--abort"], timeout: 60)
                _ = ChildTabGit.run(worktree, ["checkout", "-q", "-B", branch, origHead], timeout: 60)
                result = ChildTabGit.run(
                    worktree,
                    ["-c", "user.name=Cantrip", "-c", "user.email=cantrip@localhost"] + rebaseArgs,
                    timeout: 300
                )
            }
        }

        guard result?.succeeded == true,
              let newHead = ChildTabGit.head(worktree),
              ChildTabGit.isAncestor(worktree, newBase, of: newHead) else {
            let unmerged = ChildTabGit.run(worktree, ["diff", "--name-only", "--diff-filter=U"], timeout: 30)?
                .output.split(separator: "\n").map(String.init) ?? []
            let excerpt = unmerged.first.flatMap {
                try? String(contentsOfFile: (worktree as NSString).appendingPathComponent($0), encoding: .utf8)
            }.flatMap { ChildTabGit.conflictExcerpt($0, parentLabel: lowerLabel) }
            let detail = ((result?.error ?? "") + "\n" + (result?.output ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
            restoreOriginalState()
            if !unmerged.isEmpty {
                return .conflict(files: unmerged, excerpt: excerpt, newBase: newBase)
            }
            return .failed(String((detail.isEmpty ? "git rebase --onto failed" : detail).prefix(240)))
        }

        if let sha = stashRef {
            let pop = ChildTabGit.run(worktree, ["stash", "apply", "--index", "-q", sha], timeout: 120)
            if pop?.succeeded != true {
                let unmerged = ChildTabGit.run(worktree, ["diff", "--name-only", "--diff-filter=U"], timeout: 30)?
                    .output.split(separator: "\n").map(String.init) ?? []
                let excerpt = unmerged.first.flatMap {
                    try? String(contentsOfFile: (worktree as NSString).appendingPathComponent($0), encoding: .utf8)
                }.flatMap { ChildTabGit.conflictExcerpt($0, parentLabel: lowerLabel) }
                // Clean any partial tracked/unmerged changes before restoring original HEAD + stash.
                _ = ChildTabGit.run(worktree, ["reset", "--hard", "-q", newHead], timeout: 60)
                restoreOriginalState()
                let files = unmerged.isEmpty ? ["uncommitted changes"] : unmerged
                return .conflict(files: files, excerpt: excerpt, newBase: newBase)
            }
            if ChildTabGit.commit(worktree, "refs/stash") == sha {
                _ = ChildTabGit.run(worktree, ["stash", "drop", "-q", "stash@{0}"], timeout: 30)
            }
        }

        let files = ChildTabGit.numstat(repo: worktree, base: newBase, branch: branch)
        let commits = ChildTabGit.commitLines(worktree, base: newBase, branch: branch, limit: ChildTabMerge.commitLimit)
        return .restacked(oldBase: oldBase, newBase: newBase, newHead: newHead, files: files, commits: commits)
    }
}

/// Coordinator runtime state for stacked child tabs and restacking.
@MainActor
final class ChildTabStackState {
    /// Stacked child IDs whose lower child moved while the upper child was actively streaming.
    var pendingRestack: Set<UUID> = []
    /// Currently running background fork tasks by child ID (lets a same-batch stacked child wait
    /// for its lower sibling's worktree to finish creating).
    var pendingForkTasks: [UUID: Task<Void, Never>] = [:]
    /// Currently running restack or moveToBase task (tests can await it).
    var activeTask: Task<Void, Never>?
    /// Recent restack events, newest last (tests inspect them).
    var events: [ChildTabStack.RestackEvent] = []
    /// Records the last `(upperHead, newBase)` restack conflict reported per child so polling never
    /// spams duplicate conflict notices to the upper child's tab.
    var reportedConflict: [UUID: String] = [:]
    /// In-flight restacks, keyed by upper child ID.
    var restacking: Set<UUID> = []
}

@MainActor
extension ChildTabCoordinator {
    /// Stack depth of `childID`: 1 for a child directly on main, 2 for B stacked on A, 3 for C on B.
    func stackDepth(of childID: UUID) -> Int {
        var depth = 1
        var current = childID
        var visited: Set<UUID> = [childID]
        while let lowerID = store.record(current)?.stackedOnID ?? pendingStackParent(of: current),
              visited.insert(lowerID).inserted {
            depth += 1
            current = lowerID
        }
        return depth
    }

    private func pendingStackParent(of childID: UUID) -> UUID? {
        for req in homeRequests.values where req.id == childID {
            if let lowerID = req.stackedOnID { return lowerID }
        }
        return nil
    }

    enum StackBaseResolution {
        case none
        case stackOn(id: UUID, title: String)
        case refused(String)
    }

    /// Resolves whether queued `item` with `Depends on:` in `parent` can start immediately as a
    /// stacked child tab on an open child tab of the same parent and repository.
    func resolveStackBase(for item: QueuedPrompt, in parent: ChatSession) -> StackBaseResolution {
        let needs = ChatSession.extractDependencies(from: [item.text])
        guard !needs.isEmpty else { return .none }

        let handoffs = landingLine.handoffs()
        let parentChildren = store.children(of: parent.id).filter { $0.state != .requeued }
        let byID = Dictionary(uniqueKeysWithValues: parentChildren.map { ($0.id, $0) })
        let byQueueItemID = Dictionary(parentChildren.map { ($0.queueItemID, $0) }, uniquingKeysWith: { first, _ in first })
        let startingByQueueItemID = homeRequests.filter { forking[$0.key] == parent.id }
        let startingByChildID = Dictionary(startingByQueueItemID.values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        enum Match: Equatable {
            case record(ChildTab)
            case starting(HomeChildTabRequest.Child)
            case nonChild(String)

            var id: UUID? {
                switch self {
                case .record(let r): return r.id
                case .starting(let c): return c.id
                case .nonChild: return nil
                }
            }
        }

        var matches: [Match] = []
        func appendMatch(_ match: Match) {
            if let id = match.id, matches.contains(where: { $0.id == id }) { return }
            matches.append(match)
        }

        // 1. Match via Home handoff dependency resolution (`dependsOnHandoffID` / `handoff <id>` / exact summary).
        let upstreams = CantripHandoffRelease.upstreams(of: item.text, itemID: item.id, among: handoffs)
        for upstream in upstreams {
            if let record = byID[upstream.tabID] {
                appendMatch(.record(record))
            } else if let qid = upstream.queueItemID, let record = byQueueItemID[qid] {
                appendMatch(.record(record))
            } else if let qid = upstream.queueItemID, let starting = startingByQueueItemID[qid] {
                appendMatch(.starting(starting))
            } else if let starting = startingByChildID[upstream.tabID] {
                appendMatch(.starting(starting))
            } else {
                appendMatch(.nonChild(upstream.summary))
            }
        }

        // 2. Also allow direct reference to a child tab's title or UUID prefix in `Depends on:`.
        if matches.isEmpty {
            for need in needs {
                let cleaned = need.replacingOccurrences(of: " (it runs after that, not in a child tab)", with: "")
                let tokens = ([cleaned] + cleaned.components(separatedBy: "; "))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                for token in tokens {
                    let upper = token.uppercased()
                    if let record = parentChildren.last(where: {
                        $0.title.caseInsensitiveCompare(token) == .orderedSame
                            || (upper.count >= 8 && $0.id.uuidString.hasPrefix(upper))
                    }) {
                        appendMatch(.record(record))
                    } else if let starting = startingByQueueItemID.values.first(where: {
                        $0.title.caseInsensitiveCompare(token) == .orderedSame
                            || (upper.count >= 8 && $0.id.uuidString.hasPrefix(upper))
                    }) {
                        appendMatch(.starting(starting))
                    }
                }
            }
        }

        // Work not in any child tab of this parent: preserve existing refusal text and queue behavior.
        guard !matches.isEmpty else {
            return .refused("It depends on other work (dependsOn), so it runs in order in “\(parent.title)”.")
        }
        if matches.contains(where: { if case .nonChild = $0 { return true } else { return false } }) {
            return .refused("It depends on other work that isn't in a child tab of “\(parent.title)”, so it runs in order there.")
        }
        guard matches.count == 1, let only = matches.first else {
            return .refused("It depends on more than one child tab, so it runs in order in “\(parent.title)”.")
        }

        switch only {
        case .nonChild:
            return .refused("It depends on other work (dependsOn), so it runs in order in “\(parent.title)”.")
        case .starting(let starting):
            let depth = stackDepth(of: starting.id)
            if depth >= ChildTabStack.maxStackDepth {
                return .refused("Stack depth is already at the maximum of \(ChildTabStack.maxStackDepth) (on “\(starting.title)”), so it stays queued in “\(parent.title)”.")
            }
            return .stackOn(id: starting.id, title: starting.title)
        case .record(let lower):
            guard lower.parentID == parent.id else {
                return .refused("It depends on a child tab of another tab, so it stays queued in “\(parent.title)”.")
            }
            guard lower.repoRoot != nil, lower.branch != nil else {
                return .refused("“\(lower.title)” has no git branch to stack on, so it stays queued in “\(parent.title)”.")
            }
            if lower.stackedBaseLost == true {
                return .refused("“\(lower.title)” is held waiting for your choice, so this stays queued in “\(parent.title)”.")
            }
            switch lower.state {
            case .working, .needsInput, .finished, .merging, .conflict, .unmerged:
                let depth = stackDepth(of: lower.id)
                if depth >= ChildTabStack.maxStackDepth {
                    return .refused("Stack depth is already at the maximum of \(ChildTabStack.maxStackDepth) (on “\(lower.title)”), so it stays queued in “\(parent.title)”.")
                }
                return .stackOn(id: lower.id, title: lower.title)
            case .merged, .noChanges:
                // Already landed: if its handoff isn't released yet, stay queued; otherwise branch normally from main.
                if let hold = CantripHandoffRelease.hold(on: item.text, itemID: item.id, among: handoffs) {
                    return .refused("It depends on “\(lower.title)” (\(hold.reason ?? "not done yet")), so it stays queued in “\(parent.title)”.")
                }
                return .none
            case .failed, .stopped, .discarded, .requeued:
                return .refused("“\(lower.title)” didn't finish (\(lower.state.rawValue)), so this stays queued in “\(parent.title)”.")
            }
        }
    }

    /// Cantrip Home asks to run queued item `itemID` of `parentID` in a new child tab now, as Run in
    /// Child Tab does: the same caps and tab checks, made at once so the answer is immediate. When
    /// the handoff has `dependsOn` naming an unfinished child tab of the same parent and repository
    /// (up to stack depth 3), it starts stacked on that child's branch instead of waiting in the
    /// queue; `dependsOn` on non-child-tab work still stays queued.
    func requestChildTab(parentID: UUID, itemID: UUID, label: String? = nil,
                         onFailure: @escaping @MainActor (String) -> Void = { _ in }) -> HomeChildTabRequest {
        guard let manager, let parent = manager.sessions.first(where: { $0.id == parentID }) else {
            return .notQueued("Its tab isn't open.")
        }
        if let child = homeRequests[itemID] { return .starting(child) }
        if let reason = forkUnavailableReason(parent) { return .refused(reason) }
        guard forking[itemID] == nil else { return .refused("Its child tab is already starting.") }
        guard let item = parent.queued.first(where: { $0.id == itemID }) else {
            return .notQueued("It's no longer queued in “\(parent.title)”: it started there or was removed.")
        }
        guard !parent.isDeliveringQueued(itemID) else { return .refused("It's starting in “\(parent.title)” now.") }

        var stackBase: (id: UUID, title: String)?
        if item.text.contains("\n\n" + CantripHomeHandoffBrief.dependsOnLabel)
            || item.text.contains(CantripHomeHandoffBrief.dependsOnLabel) {
            switch resolveStackBase(for: item, in: parent) {
            case .none:
                break
            case .stackOn(let id, let title):
                stackBase = (id, title)
            case .refused(let reason):
                return .refused(reason)
            }
        }

        let child = HomeChildTabRequest.Child(
            id: UUID(),
            title: parent.queuePlans[itemID]?.title.nilIfBlank ?? label?.nilIfBlank.map(Self.title(from:))
                ?? Self.title(from: item.text),
            stackedOnID: stackBase?.id,
            stackedOnTitle: stackBase?.title
        )
        forking[itemID] = parentID
        homeRequests[itemID] = child
        Log.write("child-tabs: Cantrip Home asked to start \"\(child.title)\" from \(parentID.uuidString.prefix(8)) in a child tab"
                  + (stackBase.map { " (stacked on \"\($0.title)\")" } ?? ""))
        let task = Task { [weak self] in
            guard let self else { return }
            defer { self.stack.pendingForkTasks[child.id] = nil }
            do {
                try await self.fork(parentID: parentID, itemID: itemID, homeRequest: child.id, stackOn: stackBase?.id)
            } catch {
                let reason = error.localizedDescription
                Log.write("child-tabs: Cantrip Home's child tab for \"\(child.title)\" didn't start: \(reason)")
                onFailure(reason)
            }
        }
        stack.pendingForkTasks[child.id] = task
        return .starting(child)
    }

    // MARK: - Landing guards

    /// Whether `record` is currently blocked from landing by its stack state (lost lower child,
    /// unresolved restack conflict, or an unfinished lower child). Returns `nil` when `record`
    /// may land (or enter a landing line together with its finished lower child).
    func handleStackMergeHold(_ record: ChildTab, checkingResolution: Bool, option: String?) -> Bool {
        guard !checkingResolution, option == nil else { return false }
        if record.stackedBaseLost == true {
            return true
        }
        if let conflicts = record.restackConflictFiles, !conflicts.isEmpty {
            return true
        }
        guard let lowerID = record.stackedOnID else { return false }
        guard let lower = store.record(lowerID) else {
            holdForMissingBase(record)
            return true
        }
        switch lower.state {
        case .merged, .noChanges:
            return false
        case .discarded:
            holdDependentsForLostBase(of: lower, reason: "was discarded")
            return true
        case .failed:
            holdDependentsForLostBase(of: lower, reason: "failed")
            return true
        case .stopped:
            holdDependentsForLostBase(of: lower, reason: "stopped before finishing")
            return true
        case .requeued:
            holdDependentsForLostBase(of: lower, reason: "was moved back to its parent's queue")
            return true
        case .finished:
            // Both lower and upper are finished: if they can land together via the landing line,
            // lead with the lower child so A stacks before B in one gate run and one push.
            let lowerRetrying = Self.isWaiting(lower) && !lower.resolveRequested
            if lower.stackedBaseLost != true,
               startLandingLine(lead: lower, option: nil, retrying: lowerRetrying) {
                return true
            }
            // Otherwise (landing line off or local checkout): lower must land first; hold upper
            // and make sure lower is queued ahead of it.
            holdWaitingOnLower(record, lower: lower)
            if !pendingMerges.contains(where: { $0.id == lower.id }) {
                queueMerge(lower.id)
            }
            return true
        case .working, .needsInput, .merging, .conflict, .unmerged:
            holdWaitingOnLower(record, lower: lower)
            return true
        }
    }

    private func holdWaitingOnLower(_ record: ChildTab, lower: ChildTab) {
        var updated = record
        let note = "Waiting: stacked on “\(lower.title)”, which hasn't landed yet."
        if updated.note != note || updated.state != .finished {
            updated.state = .finished
            updated.note = note
            updated.heldSignature = nil
            save(updated)
        }
        scheduleWaitingRetry()
    }

    private func holdForMissingBase(_ record: ChildTab) {
        var updated = record
        let title = record.stackedOnTitle ?? "its lower child tab"
        updated.stackedBaseLost = true
        updated.stackedBaseLostReason = "“\(title)” is no longer available"
        updated.note = "Held: “\(title)” is no longer available. Move “\(record.title)” onto \(record.target) or discard it?"
        updated.heldSignature = nil
        save(updated)
    }

    // MARK: - Automatic restacking

    /// Schedules an asynchronous restack of every child tab stacked on `lowerID`.
    func scheduleRestackDependents(of lowerID: UUID) {
        let dependents = directStackedDependents(of: lowerID)
        guard !dependents.isEmpty else { return }
        let prior = stack.activeTask
        stack.activeTask = Task { [weak self] in
            await prior?.value
            await self?.restackDependents(of: lowerID)
        }
    }

    /// Restacks all direct (and transitively, upper) child tabs stacked on `lowerID` onto `lowerID`'s
    /// latest branch tip. Never mutates a child that is currently streaming — those are marked in
    /// `stack.pendingRestack` and restack automatically as soon as their turn ends.
    func restackDependents(of lowerID: UUID) async {
        guard let lower = store.record(lowerID),
              !lower.state.isSettled,
              lower.state != .failed, lower.state != .stopped,
              let repo = lower.repoRoot, let lowerBranch = lower.branch,
              let lowerTip = ChildTabGit.commit(repo, "refs/heads/\(lowerBranch)") else { return }

        let dependents = directStackedDependents(of: lowerID)
        for dependent in dependents {
            guard var current = store.record(dependent.id),
                  current.stackedOnID == lowerID,
                  current.stackedBaseLost != true,
                  !current.state.isSettled,
                  let worktree = current.worktree,
                  let branch = current.branch,
                  let oldBase = current.baseCommit else { continue }
            guard oldBase != lowerTip else {
                stack.pendingRestack.remove(current.id)
                continue
            }
            if manager?.sessions.first(where: { $0.id == current.id })?.isStreaming == true {
                stack.pendingRestack.insert(current.id)
                continue
            }
            guard !stack.restacking.contains(current.id) else { continue }
            stack.restacking.insert(current.id)
            defer { stack.restacking.remove(current.id) }
            stack.pendingRestack.remove(current.id)

            let lowerTitle = lower.title
            let outcome = await Task.detached(priority: .utility) {
                ChildTabStack.restack(
                    worktree: worktree,
                    branch: branch,
                    oldBase: oldBase,
                    newBase: lowerTip,
                    lowerLabel: lowerTitle
                )
            }.value

            stack.events = Array((stack.events + [.init(childID: current.id, lowerID: lowerID, outcome: outcome)]).suffix(30))
            guard var latest = store.record(current.id), !latest.state.isSettled else { continue }

            switch outcome {
            case .upToDate:
                break
            case .restacked(_, let newBase, let newHead, let files, let commits):
                latest.baseCommit = newBase
                latest.files = files
                latest.commits = commits
                latest.restackConflictFiles = nil
                if latest.note?.hasPrefix("Restack conflict") == true {
                    latest.note = nil
                    latest.heldSignature = nil
                }
                stack.reportedConflict[latest.id] = nil
                save(latest)
                Log.write("child-tabs: restacked \"\(latest.title)\" onto \"\(lower.title)\" (\(newBase.prefix(9)), HEAD \(newHead.prefix(9)))")
                if let childSession = manager?.sessions.first(where: { $0.id == latest.id }) {
                    childSession.steerCantripNote(
                        "(Cantrip: lower child tab “\(lower.title)” updated to \(newBase.prefix(9)), so your branch \(branch) was restacked onto it automatically at \(newHead.prefix(9)). All of your commits and uncommitted work are intact; re-read any shared files before editing.)"
                    ) { _ in }
                }
                // Recursively restack any depth-3 child stacked on this one.
                await restackDependents(of: latest.id)

            case .conflict(let files, let excerpt, let newBase):
                let currentHead = ChildTabGit.head(worktree) ?? ""
                let conflictKey = "\(currentHead):\(newBase)"
                latest.restackConflictFiles = files
                latest.conflictExcerpt = excerpt
                latest.note = "Restack conflict on “\(lower.title)” in \(ChildTabMerge.fileList(files)) — branch left unchanged; resolve in this tab."
                save(latest)
                Log.write("child-tabs: restack conflict for \"\(latest.title)\" onto \"\(lower.title)\" in \(ChildTabMerge.fileList(files)); left unchanged at \(currentHead.prefix(9))")
                if stack.reportedConflict[latest.id] != conflictKey {
                    stack.reportedConflict[latest.id] = conflictKey
                    deliverRestackConflict(to: latest, lower: lower, files: files, excerpt: excerpt, newBase: newBase)
                }

            case .failed(let reason):
                latest.note = "Couldn't restack onto “\(lower.title)” (\(reason)); branch left unchanged."
                save(latest)
                Log.write("child-tabs: restack failed for \"\(latest.title)\" onto \"\(lower.title)\": \(reason)")
            }
        }
    }

    /// Restacks a single upper child if its lower child moved while it was streaming.
    func restackChildIfNeeded(_ childID: UUID) async {
        guard let record = store.record(childID), let lowerID = record.stackedOnID else { return }
        await restackDependents(of: lowerID)
    }

    /// Reports a failed automatic restack to the upper child's own tab without modifying its branch.
    private func deliverRestackConflict(to upper: ChildTab, lower: ChildTab, files: [String],
                                        excerpt: String?, newBase: String) {
        guard let childSession = manager?.sessions.first(where: { $0.id == upper.id }) else { return }
        let fileList = ChildTabMerge.fileList(files)
        let oldBase = upper.baseCommit?.prefix(9) ?? "base"
        var notice = "(Cantrip: automatic restack of your branch \(upper.branch ?? "") onto lower child tab “\(lower.title)” (\(newBase.prefix(9))) hit a conflict in \(fileList). "
            + "Your branch, commits and uncommitted work were left completely unchanged. "
            + "To update when ready, run `git rebase --onto \(newBase) \(oldBase)` in \(upper.worktree ?? "your checkout"), resolve \(fileList) keeping both sides' work, and continue.)"
        if let excerpt, !excerpt.isEmpty {
            notice += "\n\nConflicting lines:\n\(excerpt)"
        }
        childSession.steerCantripNote(notice) { _ in }
        var card = ChatMessage(role: .error, text: "Restack conflict on “\(lower.title)” in \(fileList). Your branch and uncommitted work were left unchanged; resolve with `git rebase --onto \(newBase.prefix(9)) \(oldBase)` in this tab.")
        card.createdAt = Date()
        childSession.messages.append(card)
        childSession.persistTranscript()
    }

    /// Called when `lower` landed (`.merged` or `.noChanges`): rebases any remaining upper child
    /// (that didn't already land in the same landing-line pass) onto `lower`'s landed commit/target,
    /// detaches its `stackedOn*` fields, and queues it to merge if it's already `.finished`.
    func handleLowerLanded(_ lower: ChildTab) {
        let dependents = directStackedDependents(of: lower.id)
        guard !dependents.isEmpty else { return }
        let prior = stack.activeTask
        stack.activeTask = Task { [weak self] in
            await prior?.value
            guard let self else { return }
            for dependent in dependents {
                guard var current = self.store.record(dependent.id),
                      current.stackedOnID == lower.id,
                      !current.state.isSettled else { continue }
                if lower.state == .merged,
                   let worktree = current.worktree, let branch = current.branch,
                   let oldBase = current.baseCommit,
                   let landedTarget = self.landedBaseCommit(for: lower, fallbackRepo: current.repoRoot ?? worktree) {
                    if self.manager?.sessions.first(where: { $0.id == current.id })?.isStreaming != true {
                        let outcome = await Task.detached(priority: .utility) {
                            ChildTabStack.restack(
                                worktree: worktree,
                                branch: branch,
                                oldBase: oldBase,
                                newBase: landedTarget,
                                lowerLabel: lower.target
                            )
                        }.value
                        if case .restacked(_, let newBase, _, let files, let commits) = outcome {
                            current.baseCommit = newBase
                            current.files = files
                            current.commits = commits
                        }
                    }
                }
                current.stackedOnID = nil
                current.stackedOnTitle = nil
                current.stackedOnBranch = nil
                current.stackedBaseLost = nil
                current.stackedBaseLostReason = nil
                current.dependsOn?.removeAll { $0 == lower.id }
                if current.dependsOn?.isEmpty == true { current.dependsOn = nil }
                if current.note?.hasPrefix("Waiting: stacked on ") == true { current.note = nil }
                self.save(current)
                if current.state == .finished {
                    self.queueMerge(current.id)
                }
            }
        }
    }

    private func landedBaseCommit(for lower: ChildTab, fallbackRepo: String) -> String? {
        if let remote = lower.remote, let baseBranch = lower.baseBranch {
            let target = ChildTabGit.RemoteBranch(remote: remote, branch: baseBranch)
            _ = ChildTabGit.fetch(fallbackRepo, target, timeout: 60)
            if let tip = ChildTabGit.commit(fallbackRepo, target.trackingRef) { return tip }
        }
        if let mergeCommit = lower.mergeCommit, ChildTabGit.commit(fallbackRepo, mergeCommit) != nil {
            return mergeCommit
        }
        if let baseBranch = lower.baseBranch {
            return ChildTabGit.commit(fallbackRepo, baseBranch)
        }
        return nil
    }

    // MARK: - Lower child lost (discarded / failed for good) -> hold upper and ask user

    /// Holds every child stacked on `lower` and asks the user whether to move it onto the base
    /// branch or discard it. Never decides silently.
    func holdDependentsForLostBase(of lower: ChildTab, reason: String) {
        let dependents = directStackedDependents(of: lower.id)
        for dependent in dependents {
            guard var record = store.record(dependent.id), !record.state.isSettled else { continue }
            pendingMerges.removeAll { $0.id == record.id }
            record.stackedBaseLost = true
            record.stackedBaseLostReason = "“\(lower.title)” \(reason)"
            record.note = "Held: “\(lower.title)” \(reason). Move “\(record.title)” onto \(record.target) or discard it?"
            record.heldSignature = nil
            save(record)
            Log.write("child-tabs: held stacked child \"\(record.title)\" because \"\(lower.title)\" \(reason); waiting for user choice (moveToBase or discard)")
        }
    }

    /// User explicitly chose "Move onto <base>" for a stacked child whose lower child was lost.
    func moveStackedChildToBase(_ childID: UUID) {
        guard var record = store.record(childID),
              record.stackedBaseLost == true,
              let worktree = record.worktree, let branch = record.branch,
              let oldBase = record.baseCommit else { return }
        let lowerID = record.stackedOnID
        let repo = record.repoRoot ?? worktree
        let remote = record.remote
        let baseBranch = record.baseBranch
        let targetLabel = record.target

        record.note = "Moving onto \(targetLabel)…"
        save(record)

        let prior = stack.activeTask
        stack.activeTask = Task { [weak self] in
            await prior?.value
            let moved: (targetTip: String?, outcome: ChildTabStack.RestackResult) = await Task.detached(priority: .utility) {
                var targetTip: String?
                if let remote, let baseBranch {
                    let target = ChildTabGit.RemoteBranch(remote: remote, branch: baseBranch)
                    _ = ChildTabGit.fetch(repo, target, timeout: 60)
                    targetTip = ChildTabGit.commit(repo, target.trackingRef)
                } else if let baseBranch {
                    targetTip = ChildTabGit.commit(repo, baseBranch)
                } else {
                    targetTip = ChildTabGit.head(repo)
                }
                guard let tip = targetTip else {
                    return (nil, .failed("couldn't resolve \(targetLabel)"))
                }
                let result = ChildTabStack.restack(
                    worktree: worktree,
                    branch: branch,
                    oldBase: oldBase,
                    newBase: tip,
                    lowerLabel: targetLabel
                )
                return (tip, result)
            }.value

            guard let self, var current = self.store.record(childID), !current.state.isSettled else { return }
            switch moved.outcome {
            case .upToDate, .restacked:
                if case .restacked(_, let newBase, _, let files, let commits) = moved.outcome {
                    current.baseCommit = newBase
                    current.files = files
                    current.commits = commits
                } else if let tip = moved.targetTip {
                    current.baseCommit = tip
                }
                current.stackedOnID = nil
                current.stackedOnTitle = nil
                current.stackedOnBranch = nil
                current.stackedBaseLost = nil
                current.stackedBaseLostReason = nil
                current.restackConflictFiles = nil
                current.note = nil
                current.heldSignature = nil
                if let lowerID {
                    current.dependsOn?.removeAll { $0 == lowerID }
                    if current.dependsOn?.isEmpty == true { current.dependsOn = nil }
                }
                self.save(current)
                Log.write("child-tabs: moved \"\(current.title)\" onto \(targetLabel)")
                await self.restackDependents(of: current.id)
                if current.state == .finished { self.queueMerge(current.id) }

            case .conflict(let files, let excerpt, _):
                current.stackedOnID = nil
                current.stackedOnTitle = nil
                current.stackedOnBranch = nil
                current.stackedBaseLost = nil
                current.stackedBaseLostReason = nil
                current.state = .conflict
                current.conflictFiles = files
                current.conflictExcerpt = excerpt
                current.cleanFileCount = max(0, current.files.count - files.count)
                current.note = "Moving onto \(targetLabel) conflicted in \(ChildTabMerge.fileList(files)). Your branch was left unchanged."
                self.save(current)

            case .failed(let reason):
                current.note = "Couldn't move onto \(targetLabel) (\(reason)). Choose Move onto \(targetLabel) again or Discard."
                self.save(current)
            }
        }
    }

    struct ForkStackSpec: Sendable {
        let id: UUID
        let title: String
        let repo: String
        let branch: String
        let baseBranch: String?
        let remote: String?
    }

    func prepareForkStackSpec(stackOn: UUID?, parent: ChatSession) throws -> ForkStackSpec? {
        guard let lowerID = stackOn else { return nil }
        guard let lower = store.record(lowerID), lower.parentID == parent.id,
              let repo = lower.repoRoot, let branch = lower.branch,
              !lower.state.isSettled, lower.state != .failed, lower.state != .stopped,
              lower.stackedBaseLost != true else {
            throw ChildTabError.notAllowed("The lower child tab isn't available to stack on.")
        }
        guard stackDepth(of: lower.id) < ChildTabStack.maxStackDepth else {
            throw ChildTabError.limit("Stack depth is already at the maximum of \(ChildTabStack.maxStackDepth).")
        }
        return ForkStackSpec(id: lower.id, title: lower.title, repo: repo, branch: branch,
                             baseBranch: lower.baseBranch, remote: lower.remote)
    }

    nonisolated static func createStackedCheckout(
        spec: ForkStackSpec, branch: String, path: String,
        parentWorkdir: String, planRepo: String?, activity: [String], worktreesRoot: URL
    ) throws -> (root: String, subpath: String, base: (baseCommit: String, baseBranch: String?), remote: String?, landing: String, seeded: [String]) {
        let resolved = repository(workdir: parentWorkdir, planRepo: planRepo, activity: activity, worktreesRoot: worktreesRoot)
        if let resolved, resolved.root != spec.repo {
            throw ChildTabError.notAllowed("The lower child tab is in a different repository.")
        }
        let base = try ChildTabGit.createStackedWorktree(
            repo: spec.repo, branch: branch, path: path,
            fromBranch: spec.branch, baseBranch: spec.baseBranch
        )
        let sources = [spec.repo] + BuildCaches.checkouts(of: spec.repo).filter { $0 != spec.repo }
        let seeded = BuildCaches.seed(worktree: path, from: sources).seeded
        return (spec.repo, resolved?.subpath ?? "", base, spec.remote, "stacked on \(spec.title)", seeded)
    }

    func applyStackMetadata(_ spec: ForkStackSpec?, to record: inout ChildTab) {
        guard let spec else { return }
        record.stackedOnID = spec.id
        record.stackedOnTitle = spec.title
        record.stackedOnBranch = spec.branch
        record.dependsOn = [spec.id]
    }

    func stackBriefLine(for record: ChildTab) -> String? {
        guard let stackedTitle = record.stackedOnTitle, let stackedBranch = record.stackedOnBranch else { return nil }
        return "Stacked on child tab “\(stackedTitle)” (branch \(stackedBranch), at \(record.baseCommit?.prefix(9) ?? "HEAD")): your checkout already includes its commits. Commit only your own changes on \(record.branch ?? "your branch"); Cantrip restacks you automatically if “\(stackedTitle)” updates and lands you right behind it."
    }

    func handleStackStateChange(_ record: ChildTab, previous: ChildTab.State) {
        if record.state == .failed {
            holdDependentsForLostBase(of: record, reason: "failed")
        } else if record.state == .stopped {
            holdDependentsForLostBase(of: record, reason: "stopped before finishing")
        } else if record.state == .finished {
            scheduleRestackDependents(of: record.id)
        }
        if record.state == .finished, previous != .finished {
            if record.isStacked {
                let id = record.id
                let prior = stack.activeTask
                stack.activeTask = Task { [weak self] in
                    await prior?.value
                    await self?.restackChildIfNeeded(id)
                    self?.queueMerge(id)
                }
            } else {
                queueMerge(record.id)
            }
        }
    }

    func directStackedDependents(of lowerID: UUID) -> [ChildTab] {
        store.records.values
            .filter { $0.stackedOnID == lowerID && !$0.state.isSettled }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }
}

private extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
