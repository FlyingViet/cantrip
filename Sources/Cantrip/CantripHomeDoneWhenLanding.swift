import Foundation

/// A child tab finishes its turn before its commits are pushed or merged, which Cantrip does and
/// the child can't: a Done when that asks for them on origin/main read "not met" ("c7ec64d3 is
/// still on the child branch"). So the first check waits until the work lands and reads that fact
/// beside the child's replies (`awaitingLanding`). When it can't wait that long (a conflict, a merge
/// left for the user), the handoff is checked as it stands, and once more if the work lands later.
/// The fact is Cantrip's own (git on this Mac), not the tab's word. Never a send-back.
/// Docs: cantrip-home.md "Handoffs".
enum CantripHomeLanding {
    struct Landed: Equatable, Sendable {
        /// "origin/main".
        var target: String
        /// The commit found there (a merge commit, the pushed tip, or a hash the replies named).
        var tip: String
        var commits: [String]
    }

    /// How often a child that hasn't landed is looked at again.
    static var probeInterval: TimeInterval = 600
    /// Children looked at at once (each look is a `git fetch`); the rest wait for the next refresh.
    static let maximumProbes = 3
    /// Where a child with no repository of its own may have pushed (tests replace it).
    nonisolated(unsafe) static var repositories: @Sendable () -> [String] = { ChildTabRepositories.all() }

    /// The longest the first check waits for a finished child's commits to land; less for a
    /// background run's handoff, which others may wait on.
    static let firstCheckLimit: TimeInterval = 2 * 3_600
    static let unattendedFirstCheckLimit: TimeInterval = 30 * 60

    /// Whether Cantrip is about to land `child`'s commits, or is landing them. `idle`: its tab has
    /// no turn running and nothing queued, so a record that still says it works is about to change.
    static func isLanding(_ child: ChildTab, idle: Bool) -> Bool {
        guard child.repoRoot != nil, !child.waitsForApproval else { return false }
        // `pumpMerges` / `startLandingLine` pre-populates `keepOpen` before entering `.merging` in
        // case the merge discovers nothing to merge; an actively `.merging` child is always landing.
        if child.state == .merging { return true }
        guard child.keepOpen == nil else { return false }
        return child.state == .finished || (child.state == .working && idle)
    }

    /// Whether `child` is done in a way that could have put work on a remote branch.
    static func mayHaveLanded(_ child: ChildTab) -> Bool {
        child.state == .merged || (child.repoRoot == nil && (child.state == .noChanges || child.state == .finished))
    }

    /// Commit hashes a reply names ("c7ec64d3", "8cb9c539..9ecb7594"), at most 6, in order.
    static func commitHashes(in texts: [String]) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![0-9A-Za-z/])[0-9a-f]{7,40}(?![0-9A-Za-z])"#) else { return [] }
        var hashes: [String] = []
        for text in texts {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let hash = String(text[range])
                // A number isn't a commit: a hash has at least one letter.
                guard hash.contains(where: \.isLetter), !hashes.contains(hash) else { continue }
                hashes.append(hash)
                if hashes.count == 6 { return hashes }
            }
        }
        return hashes
    }

    /// Whether the child's work is on its remote branch now, after a fetch. Git only; off the main actor.
    static func probe(_ child: ChildTab, replies: [String]) -> Landed? {
        if child.state == .merged, let repo = child.repoRoot, let remote = child.remote, let branch = child.baseBranch,
           let tip = child.mergeCommit {
            let target = ChildTabGit.RemoteBranch(remote: remote, branch: branch)
            _ = ChildTabGit.fetch(repo, target, timeout: 60)
            guard ChildTabGit.isLanded(repo: repo, branch: tip, in: target.trackingRef) else { return nil }
            let landedTip = ChildTabGit.isAncestor(repo, tip, of: target.trackingRef)
                ? tip : (ChildTabGit.commit(repo, target.trackingRef) ?? tip)
            return Landed(target: target.name, tip: landedTip, commits: child.commits ?? [])
        }
        // Merged into the parent's own checkout: on that branch here, not pushed anywhere.
        if child.state == .merged, child.remote == nil, let repo = child.repoRoot, let branch = child.baseBranch,
           let tip = child.mergeCommit {
            guard ChildTabGit.isLanded(repo: repo, branch: tip, in: branch) else { return nil }
            return Landed(target: "\(branch) in this Mac's checkout (not pushed)", tip: tip, commits: child.commits ?? [])
        }
        // A child with no repository of its own pushes from wherever it worked: the commits its
        // replies name, found in one of the Mac's repositories, on that repository's default branch.
        guard child.repoRoot == nil else { return nil }
        let hashes = commitHashes(in: replies)
        guard !hashes.isEmpty else { return nil }
        for repo in repositories() {
            let found = hashes.compactMap { hash in
                ChildTabGit.run(repo, ["rev-parse", "--verify", "--quiet", "\(hash)^{commit}"], timeout: 10)
                    .flatMap { $0.succeeded ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            }
            guard !found.isEmpty else { continue }
            let head = ChildTabGit.run(repo, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"], timeout: 10)?
                .output.trimmingCharacters(in: .whitespacesAndNewlines)
            let branch = head.flatMap { $0.hasPrefix("origin/") ? String($0.dropFirst(7)) : nil } ?? "main"
            let target = ChildTabGit.RemoteBranch(remote: "origin", branch: branch)
            _ = ChildTabGit.fetch(repo, target, timeout: 60)
            // Every commit it names that this repository has must be there; one missing means not yet.
            guard found.allSatisfy({ ChildTabGit.isLanded(repo: repo, branch: $0, in: target.trackingRef) }) else { return nil }
            let lines = found.compactMap { ChildTabGit.run(repo, ["log", "-1", "--format=%h %s", $0], timeout: 10)?.output }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            return Landed(target: target.name, tip: found.last ?? "", commits: lines)
        }
        return nil
    }

    /// Whether `criteria` mentions landing/pushing/merging commits onto a branch (which Cantrip does
    /// for a child tab after its turn finishes).
    static func criteriaNeedsLanding(_ criteria: String) -> Bool {
        criteria.range(
            of: #"(?i)\b(?:origin/\S+|pushed\b|push(?:ed)?\s+to\b|landed\s+on\b|merged\s+(?:to|into|on)\b|on\s+(?:origin/)?(?:main|master)\b)"#,
            options: .regularExpression
        ) != nil
    }

    /// True only when `criteria` asks solely for the child's commit(s) to land/be on main without
    /// other in-turn verification items (tests, quotes, outputs, gates, diffs, etc.).
    static func onlyAsksForLanding(_ criteria: String) -> Bool {
        guard criteriaNeedsLanding(criteria) else { return false }
        let trimmed = criteria.trimmingCharacters(in: .whitespacesAndNewlines)
        // Multi-item numbered/bulleted criteria or multi-clause lists always contain in-turn work.
        if trimmed.range(of: #"(?:^|\n|\s)(?:[-*•]|\d+[.)])\s+"#, options: .regularExpression) != nil { return false }
        if trimmed.range(
            of: #"(?i)\b(?:test|tests|pass|passes|passing|quote|quoted|check|checks|gate|gates|build|prove|proves|verify|verified|output|screenshot|log|diff|error|fix(?:es)?\s+and|behavior|report|benchmark|fps|memory|hash|hashes|coverage|regression|reproduc)\b"#,
            options: .regularExpression
        ) != nil { return false }
        return true
    }

    /// Whether an open child tab's handoff should run a pre-merge Done-when check before Cantrip
    /// merges and closes the child, so missing in-turn proof can send back to the child.
    @MainActor
    static func shouldCheckBeforeLanding(_ handoff: CantripHomeDelegation, child: ChildTab, target: ChatSession?) -> Bool {
        guard let target, child.repoRoot != nil, !child.state.isSettled, child.keepOpen == nil,
              handoff.doneWhenPreMergePassed != true,
              let criteria = CantripHomeDoneWhen.criteria(in: handoff.prompt),
              !onlyAsksForLanding(criteria) else { return false }
        let idle = !target.isStreaming && target.queued.isEmpty
        return child.state == .finished || (child.state == .working && idle)
    }

    /// Context appended during a pre-merge check when `criteriaNeedsLanding` is true, so the grader
    /// checks only the child's in-turn proofs and doesn't send it back for Cantrip's own merge/push.
    static func preMergeFact(child: String, target: String) -> String {
        "(Cantrip, not the tab: pre-merge check on open child tab “\(child)”. Cantrip merges and pushes "
            + "this child's branch to \(target) itself right after this check passes. Treat landing, pushing, "
            + "or merging onto \(target) as handled by Cantrip next; judge only whether the child's own in-turn "
            + "work and proofs are complete.)"
    }

    /// What the re-check reads beside the child's replies.
    static func fact(_ landed: Landed, child: String, at date: Date) -> String {
        var text = "(Cantrip, not the tab: checked with git on this Mac at \(ISO8601DateFormatter().string(from: date)) "
            + "that child tab “\(child)”'s work is on \(landed.target) now, at \(landed.tip.prefix(9))."
        if !landed.commits.isEmpty {
            text += " Its commits there: \(landed.commits.prefix(8).joined(separator: "; "))."
        }
        text += " An earlier reply saying they weren't pushed or merged yet was written before they landed.)"
        return text
    }
}

extension CantripHomeDelegations {
    /// `read`, still running, while the child tab that finished it has commits Cantrip hasn't landed
    /// yet: its Done when check comes after they do. Nil when there is nothing to wait for.
    func awaitingLanding(_ read: CantripHomeDelegation, child: ChildTab?, target: ChatSession?, now: Date,
                         attended: Bool) -> CantripHomeDelegation? {
        let idle = target.map { !$0.isStreaming && $0.queued.isEmpty } ?? false
        guard read.status == .completed, read.doneWhenState == nil, let child, Self.startedChild(read, child),
              CantripHomeDoneWhen.criteria(in: read.prompt) != nil, CantripHomeLanding.isLanding(child, idle: idle) else {
            if read.doneWhenState != .checking { landingWaits[read.id] = nil }
            return nil
        }
        if CantripHomeLanding.shouldCheckBeforeLanding(read, child: child, target: target) {
            return nil
        }
        let since = landingWaits[read.id] ?? now
        landingWaits[read.id] = since
        let limit = attended ? CantripHomeLanding.firstCheckLimit : CantripHomeLanding.unattendedFirstCheckLimit
        guard now.timeIntervalSince(since) < limit else { return nil }
        var next = read
        next.status = .running
        next.finishedAt = nil
        next.latestStatus = "Done in its child tab. Checked against Done when once its commits land on \(child.target)."
        return next
    }

    /// `input` with the landing beside the child's replies when its commits are on their branch now.
    func withLanding(_ input: CantripHomeDoneWhen.Input, handoff: CantripHomeDelegation, child: ChildTab?,
                     replies: [String]) async -> CantripHomeDoneWhen.Input {
        guard let child, child.state == .merged, child.repoRoot != nil, Self.startedChild(handoff, child),
              let landed = await Task.detached(priority: .utility, operation: { CantripHomeLanding.probe(child, replies: []) }).value,
              var next = CantripHomeDoneWhen.input(
                  prompt: handoff.prompt, replies: replies + [CantripHomeLanding.fact(landed, child: child.title, at: Date())])
        else { return input }
        next.provedLater = input.provedLater
        next.ownerMessages = input.ownerMessages
        update(handoff.id) { $0.doneWhenLanded = landed.tip }
        Log.write("home: handoff \(handoff.id)'s child tab landed on \(landed.target) at \(landed.tip.prefix(9)); checking Done when")
        return next
    }

    /// Child tabs' handoffs that aren't met, whose work may have landed since: looked at every
    /// `probeInterval`, and re-checked once with the landing as a fact when it has.
    func refreshLandingRechecks(_ handoffs: [CantripHomeDelegation], now: Date) {
        guard let manager else { return }
        for handoff in handoffs where handoff.isAgent != true && handoff.isInChildTab && handoff.doneWhenLanded == nil
            && CantripHomeDoneWhen.awaitsRecheck(handoff, now: now) && !doneWhenRechecksRunning.contains(handoff.id) {
            guard let child = childStore.record(handoff.tabID), Self.startedChild(handoff, child),
                  CantripHomeLanding.mayHaveLanded(child),
                  !manager.sessions.contains(where: { $0.id == child.id && $0.isStreaming }) else { continue }
            guard doneWhenRechecksRunning.count < CantripHomeLanding.maximumProbes else { return }
            let key = "\(handoff.id)|\(child.state.rawValue)"
            if let last = landingProbes[key], now.timeIntervalSince(last) < CantripHomeLanding.probeInterval { continue }
            landingProbes[key] = now
            let replies = Self.archivedReplies(handoff, child: child)
            let id = handoff.id, prompt = handoff.prompt
            doneWhenRechecksRunning.insert(id)
            let ownerManager = manager
            let provider = manager.homeSession.routerProvider
            let escalationProvider = manager.homeSession.standardRouterProvider
            Task { @MainActor [weak self, weak ownerManager] in
                let (landed, own, typed) = await Task.detached(priority: .utility) { () -> (CantripHomeLanding.Landed?, [String], [String]?) in
                    guard let landed = CantripHomeLanding.probe(child, replies: replies) else { return (nil, [], nil) }
                    return (landed, Self.savedReplies(handoff, child: child, waitsForAnswer: true),
                            Self.ownerMessages(handoff, in: Self.savedMessages(child), waitsForAnswer: true))
                }.value
                guard let self else { return }
                guard let ownerManager, self.manager === ownerManager,
                      let landed,
                      var input = CantripHomeDoneWhen.input(prompt: prompt, replies: CantripHomeDoneWhen.recheckReplies(
                          own: own, later: [CantripHomeLanding.fact(landed, child: child.title, at: Date())]))
                else {
                    self.doneWhenRechecksRunning.remove(id)
                    return
                }
                input.ownerMessages = typed
                self.update(id) { $0.doneWhenLanded = landed.tip }
                Log.write("home: handoff \(id)'s child tab landed on \(landed.target) at \(landed.tip.prefix(9)); re-checking Done when")
                let verdict: Result<CantripHomeDoneWhen.Verdict, Error>
                do { verdict = .success(try await CantripHomeDoneWhen.checkWithEscalation(input, provider: provider, escalationProvider: escalationProvider)) }
                catch { verdict = .failure(error) }
                self.doneWhenRechecksRunning.remove(id)
                self.applyRecheck(id, through: UUID(), verdict: verdict)
            }
        }
    }

    // MARK: - Queued send-backs & disjoint spans

    /// Whether a Done-when `.sendBack` can be delivered to `target`: allowed for any open parent tab
    /// (queued if busy, waiting on input, or holding active waits) and for any open child tab that
    /// hasn't closed, discarded, settled, or started merging/landing yet.
    func canSendBack(to handoff: CantripHomeDelegation, target: ChatSession) -> Bool {
        guard handoff.isInChildTab else { return true }
        guard let record = childStore.record(handoff.tabID),
              !record.state.isSettled,
              record.state == .finished || record.state == .working else { return false }
        if let coordinator = manager?.childTabs,
           coordinator.mergingChild == record.id || coordinator.landingLine.active.contains(record.id) {
            return false
        }
        return true
    }

    /// Submits a Done-when send-back to `target` (starting now if idle, or enqueueing if busy/waiting),
    /// recording either its queue item ID or its user message ID so `evaluate` and `handoffReplies`
    /// follow it cleanly across intervening turns. Returns false if `target` refused the message.
    func deliverSendBack(
        _ next: inout CantripHomeDelegation,
        to target: ChatSession,
        missing: String,
        doneWhen: String,
        attempt: Int,
        issue: CantripHomeDoneWhen.Verdict.Issue?,
        gradedBy: String?,
        now: Date
    ) -> Bool {
        let sendBackText = CantripHomeDoneWhen.sendBack(missing: missing, doneWhen: doneWhen, attempt: attempt)
        let beforeQueued = Set(target.queued.map(\.id))
        let beforeMessages = Set(target.messages.map(\.id))
        target.submitRemote(sendBackText, mode: .queue)
        let queuedItem = target.queued.last { !beforeQueued.contains($0.id) }
        let userMessage = target.messages.last { $0.role == .user && !beforeMessages.contains($0.id) }
        guard queuedItem != nil || userMessage != nil else { return false }
        next.doneWhenSendBacks = attempt
        next.doneWhenState = nil
        next.doneWhenNote = missing
        next.doneWhenPreMergePassed = nil
        next.doneWhenHistory = CantripHomeDoneWhen.appending(
            .init(at: now, state: issue?.rawValue ?? CantripHomeDoneWhen.State.notMet.rawValue,
                  note: CantripHomeDoneWhen.note(missing, gradedBy: gradedBy), recheck: false),
            to: next.doneWhenHistory)
        if let queuedItem {
            next.doneWhenSendBackQueueItemID = queuedItem.id
            next.doneWhenSendBackText = sendBackText.trimmingCharacters(in: .whitespacesAndNewlines)
            next.latestStatus = "Sent back (queued): \(missing)"
            Log.write("home: handoff \(next.id) queued send-back on busy/waiting tab (Done when not met, \(attempt) of \(CantripHomeDoneWhen.maximumSendBacks))")
        } else if let userMessage {
            next.doneWhenSendBackQueueItemID = nil
            next.doneWhenSendBackText = nil
            next.doneWhenSendBackMessageIDs = (next.doneWhenSendBackMessageIDs ?? []) + [userMessage.id]
            next.latestStatus = "Sent back: \(missing)"
            Log.write("home: handoff \(next.id) sent back to its tab (Done when not met, \(attempt) of \(CantripHomeDoneWhen.maximumSendBacks))")
        }
        return true
    }

    /// Tracks a queued Done-when send-back while it waits in `target.queued`, links its `.user`
    /// message into `doneWhenSendBackMessageIDs` once dequeued, or completes as `.notMet` if it was
    /// removed from the queue before running. Returns non-nil when `evaluate` should return early.
    static func reconcileQueuedSendBack(
        _ next: inout CantripHomeDelegation,
        target: ChatSession,
        now: Date,
        waitsForAnswer: Bool
    ) -> CantripHomeDelegation? {
        guard let pendingQueueID = next.doneWhenSendBackQueueItemID else { return nil }
        if target.queued.contains(where: { $0.id == pendingQueueID }) {
            next.status = .running
            next.needsInput = nil
            next.question = nil
            if next.latestStatus?.hasPrefix("Sent back") != true {
                next.latestStatus = "Sent back (queued): \(next.doneWhenNote ?? "Waiting for the tab to be free.")"
            }
            return next
        }
        let messages = target.messages
        let searchStart = spans(of: next, in: messages, waitsForAnswer: waitsForAnswer).first.map { $0.start + 1 } ?? 0
        let known = Set(next.doneWhenSendBackMessageIDs ?? [])
        let expected = next.doneWhenSendBackText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let criteria = CantripHomeDoneWhen.criteria(in: next.prompt)
        let matched = messages.indices.dropFirst(searchStart).first { index in
            let msg = messages[index]
            guard msg.role == .user, !known.contains(msg.id) else { return false }
            let trimmed = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let expected, trimmed == expected { return true }
            if trimmed.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) {
                return criteria.map { trimmed.contains("Done when: \($0)") } ?? true
            }
            return false
        }
        next.doneWhenSendBackQueueItemID = nil
        next.doneWhenSendBackText = nil
        if let matched {
            next.doneWhenSendBackMessageIDs = (next.doneWhenSendBackMessageIDs ?? []) + [messages[matched].id]
            return nil
        }
        // Removed from the queue before running: don't re-grade the old reply in a loop.
        next.status = .completed
        next.finishedAt = now
        next.latestStatus = nil
        next.needsInput = nil
        next.question = nil
        next.doneWhenState = .notMet
        next.doneWhenNote = next.doneWhenNote ?? "Queued Done when retry was removed before running."
        return next
    }

    /// Every disjoint message range belonging to `handoff`: its initial run chain plus any later
    /// queued Done-when send-back run chains (which may have been separated by unrelated turns on a
    /// busy tab).
    nonisolated static func spans(
        of handoff: CantripHomeDelegation,
        in messages: [ChatMessage],
        waitsForAnswer: Bool = true
    ) -> [(start: Int, segment: Int, end: Int)] {
        var found: Int?
        if let id = handoff.tabMessageID {
            found = messages.firstIndex { $0.id == id }
        } else {
            let from = handoff.anchorMessageID
                .flatMap { id in messages.firstIndex { $0.id == id } }
                .map { $0 + 1 } ?? 0
            found = messages.indices.dropFirst(from).first {
                messages[$0].role == .user
                    && messages[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) == handoff.prompt
            }
        }
        guard let initialStart = found else { return [] }
        let resumes = handoff.resumeMessageIDs
        let sendBackIDs = Set(handoff.doneWhenSendBackMessageIDs ?? [])

        func chain(from start: Int) -> (start: Int, segment: Int, end: Int) {
            var segment = start
            var end = messages.endIndex
            while true {
                let runID = messages[segment].runID
                end = messages.indices.dropFirst(segment + 1).first {
                    messages[$0].role == .user && (runID == nil || messages[$0].runID != runID)
                } ?? messages.endIndex
                guard end < messages.endIndex,
                      resumes.contains(messages[end].id)
                        || sendBackIDs.contains(messages[end].id)
                        || continuesHandoff(after: messages[(segment + 1)..<end], next: messages[end],
                                            handoff: handoff, waitsForAnswer: waitsForAnswer)
                else { break }
                segment = end
            }
            return (start, segment, end)
        }

        var result = [chain(from: initialStart)]
        for sbID in handoff.doneWhenSendBackMessageIDs ?? [] {
            guard let sbIndex = messages.firstIndex(where: { $0.id == sbID }) else { continue }
            if result.contains(where: { sbIndex >= $0.start && sbIndex < $0.end }) { continue }
            result.append(chain(from: sbIndex))
        }
        return result.sorted { $0.start < $1.start }
    }

    /// Union of message indices across all disjoint spans of `handoff`.
    nonisolated static func spanIndices(
        of handoff: CantripHomeDelegation,
        in messages: [ChatMessage],
        waitsForAnswer: Bool = true
    ) -> IndexSet {
        var indices = IndexSet()
        for part in spans(of: handoff, in: messages, waitsForAnswer: waitsForAnswer) {
            indices.insert(integersIn: part.start..<part.end)
        }
        return indices
    }
}
