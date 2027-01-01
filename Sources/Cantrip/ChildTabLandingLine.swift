import Foundation

/// Stacks finished, non-held remote-pushing child tabs of one repository in order (`dependsOn`
/// wins over `finishedAt`) on the latest fetched `origin/<baseBranch>`, runs the ship gate once
/// on the top commit with path-scoped gates selected from ALL stacked children's files, verifies
/// `pushedTree == testedTree`, and fast-forward pushes them together.
///
/// On failure, isolates the first breaking child in prefix order (`A`, then `A+B`, …), returns it
/// to `.finished` waiting with its failure text/diagnostic, and stacks + tests + lands the rest.
/// Holds (approval, conflict, uncommitted/preflight failure, unchanged failed tip) stay per child.
/// A single finished child lands untouched via `ChildTabMerge.perform`; `childTabsLandingLine`
/// switches the line off. Docs: sessions-and-council.md "Landing line".
enum ChildTabLandingLine {
    struct Key: Hashable, Sendable {
        var repo: String
        var remote: String
        var branch: String
        var target: ChildTabGit.RemoteBranch { ChildTabGit.RemoteBranch(remote: remote, branch: branch) }
    }

    struct Entry: Sendable {
        var record: ChildTab
        /// Already waiting before this pass: stay quiet if its waiting reason didn't change.
        var quiet: Bool
    }

    struct Plan: Sendable {
        var lineID: String
        var key: Key
        var entries: [Entry]
        var checkout: String
        var handoffs: [CantripHomeDelegation]
        var gateOptions: TieredGateRunOptions
    }

    struct Report: Equatable, Sendable {
        var lineID: String
        var target: String
        var base: String = ""
        /// Ordered child IDs as scheduled into the line (after `dependsOn` + `finishedAt` sort).
        var orderedIDs: [UUID] = []
        var mergedIDs: [UUID] = []
        var failedIDs: [UUID] = []
        var conflictIDs: [UUID] = []
        var heldIDs: [UUID] = []
        var gateRuns: Int = 0
        /// Successful fast-forward pushes to the remote branch.
        var pushes: Int = 0
        /// Total push attempts (including non-fast-forward rejections that triggered a rebuild).
        var pushAttempts: Int = 0
        /// Number of stack rebuilds triggered because the remote branch moved during verification.
        var rebuilds: Int = 0
        var testedHead: String?
        var testedTree: String?
        var pushedHead: String?
        var pushedTree: String?
        var gateReports: [TieredGateRunReport] = []
        var targetFailure: String?

        var text: String {
            var line = "Landing line \(lineID) onto \(target)"
            if !base.isEmpty { line += " from \(base.prefix(9))" }
            line += ": \(mergedIDs.count) merged, \(failedIDs.count) failed, \(conflictIDs.count) conflict, \(heldIDs.count) held"
            line += " · \(gateRuns) gate \(gateRuns == 1 ? "run" : "runs"), \(pushes) \(pushes == 1 ? "push" : "pushes")"
            if rebuilds > 0 { line += ", \(rebuilds) \(rebuilds == 1 ? "rebuild" : "rebuilds")" }
            if let head = pushedHead, let tree = pushedTree {
                line += " · pushed \(head.prefix(9)) (tree \(tree.prefix(9)))"
            }
            if let targetFailure { line += " · target fails: \(targetFailure)" }
            return line
        }
    }

    struct Arrival: Sendable {
        var report: Report
        var records: [ChildTab] = []
        var unchanged: [UUID] = []
        /// Children deferred only because another child in this batch edited the same protected file.
        var retryImmediately: [UUID] = []
    }

    /// Where a repository's landing-line scratch checkout lives:
    /// `~/.cache/Cantrip/landing-line/<repoKey>/checkout`.
    static func checkoutPath(repo: String, root: URL = CantripPaths.cache("landing-line", isDirectory: true)) -> String {
        let common = GateSnapshotPool.commonGitDirectory(of: repo) ?? repo
        return root.appendingPathComponent(GateSnapshotPool.repoKey(commonGitDirectory: common), isDirectory: true)
            .appendingPathComponent("checkout", isDirectory: true).path
    }

    // MARK: - Ordering (`dependsOn` wins over `finishedAt`)

    /// Topologically orders `entries` so upstream dependencies land before dependents; ties break
    /// by `(finishedAt ?? updatedAt, id.uuidString)`. Cycles fall back gracefully to finish order.
    static func order(_ entries: [Entry], handoffs: [CantripHomeDelegation] = []) -> [Entry] {
        guard entries.count > 1 else { return entries }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.record.id, $0) })
        let ids = entries.map(\.record.id)
        let idSet = Set(ids)
        let byQueueItemID = Dictionary(entries.map { ($0.record.queueItemID, $0.record.id) }, uniquingKeysWith: { first, _ in first })
        let handoffsByID = Dictionary(handoffs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

        func resolveHandoff(_ handoff: CantripHomeDelegation) -> UUID? {
            if idSet.contains(handoff.tabID) { return handoff.tabID }
            if let qid = handoff.queueItemID, let matched = byQueueItemID[qid] { return matched }
            return nil
        }

        // edges[u] contains v when u must land before v.
        var edges: [UUID: Set<UUID>] = [:]
        var indegree: [UUID: Int] = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
        func addEdge(from upstream: UUID, to downstream: UUID) {
            guard upstream != downstream, idSet.contains(upstream), idSet.contains(downstream) else { return }
            if edges[upstream, default: []].insert(downstream).inserted {
                indegree[downstream, default: 0] += 1
            }
        }

        for entry in entries {
            let record = entry.record
            // 0. Explicit stacked-child relationship (`B` stacked on `A` must always land behind `A`).
            if let lowerID = record.stackedOnID {
                addEdge(from: lowerID, to: record.id)
            }
            // 1. Explicit `ChildTab.dependsOn` UUIDs (child tab IDs or handoff IDs).
            for dep in record.dependsOn ?? [] {
                if idSet.contains(dep) {
                    addEdge(from: dep, to: record.id)
                } else if let handoff = handoffsByID[dep], let upstream = resolveHandoff(handoff) {
                    addEdge(from: upstream, to: record.id)
                }
            }
            // 2. Handoff dependency resolution (`Depends on:` / `dependsOnHandoffID`).
            if !handoffs.isEmpty {
                for upstreamHandoff in CantripHandoffRelease.upstreams(of: record.prompt, itemID: record.queueItemID, among: handoffs) {
                    if let upstream = resolveHandoff(upstreamHandoff) {
                        addEdge(from: upstream, to: record.id)
                    }
                }
            }
            // 3. Direct `Depends on:` mentions of another child's title or UUID prefix in the prompt.
            let needs = ChatSession.extractDependencies(from: [record.prompt])
            for need in needs {
                let rawIDs = dependencyUUIDTokens(in: need)
                for token in rawIDs {
                    for candidate in entries where candidate.record.id != record.id {
                        if candidate.record.id.uuidString.uppercased().hasPrefix(token) {
                            addEdge(from: candidate.record.id, to: record.id)
                        }
                    }
                }
                let cleaned = need.replacingOccurrences(of: " (it runs after that, not in a child tab)", with: "")
                let parts = ([cleaned] + cleaned.components(separatedBy: "; ") + cleaned.components(separatedBy: ", "))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                for part in parts {
                    for candidate in entries where candidate.record.id != record.id {
                        if candidate.record.title.caseInsensitiveCompare(part) == .orderedSame {
                            addEdge(from: candidate.record.id, to: record.id)
                        }
                    }
                }
            }
        }

        func sortKey(_ id: UUID) -> (Date, String) {
            guard let r = byID[id]?.record else { return (.distantFuture, id.uuidString) }
            return (r.finishedAt ?? r.updatedAt, id.uuidString)
        }

        var ready = ids.filter { indegree[$0] == 0 }
        var ordered: [Entry] = []
        ordered.reserveCapacity(entries.count)
        var emitted: Set<UUID> = []

        while !ready.isEmpty {
            ready.sort { sortKey($0) < sortKey($1) }
            let next = ready.removeFirst()
            if emitted.insert(next).inserted, let entry = byID[next] {
                ordered.append(entry)
                for downstream in edges[next] ?? [] {
                    indegree[downstream, default: 0] -= 1
                    if indegree[downstream] == 0 { ready.append(downstream) }
                }
            }
        }
        // Any cycle members fall back to finish order so nothing is dropped.
        let remaining = ids.filter { !emitted.contains($0) }.sorted { sortKey($0) < sortKey($1) }
        for id in remaining {
            if let entry = byID[id] { ordered.append(entry) }
        }
        return ordered
    }

    private static func dependencyUUIDTokens(in need: String) -> [String] {
        var tokens = CantripHandoffRelease.handoffIDs(in: need)
        let pattern = #"(?<![0-9A-Za-z-])[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(?![0-9A-Za-z])|(?<=child |tab |ID )[0-9A-Fa-f]{8}(?![0-9A-Za-z-])"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            for match in regex.matches(in: need, range: NSRange(need.startIndex..., in: need)) {
                if let range = Range(match.range, in: need) {
                    let token = need[range].uppercased()
                    if !tokens.contains(token) { tokens.append(token) }
                }
            }
        }
        return tokens
    }

    // MARK: - Running one landing-line pass (off main actor)

    private struct Candidate {
        var entry: Entry
        var branch: String
        var worktree: String
        var origTip: String
    }

    private struct StackedChild {
        var candidate: Candidate
        var beforeHead: String
        var head: String
        var commits: [String]
        var files: [ChildTab.FileChange]
    }

    /// Runs one landing-line pass off the main actor: fetches target, filters per-child holds,
    /// stacks survivors on the scratch checkout, verifies once on top (isolating first breaking
    /// child on failure), verifies `pushedTree == testedTree`, and fast-forward pushes.
    static func run(_ plan: Plan) -> Arrival {
        let key = plan.key
        let repo = key.repo
        let target = key.target
        let checkout = plan.checkout
        let ordered = order(plan.entries, handoffs: plan.handoffs)
        var report = Report(lineID: plan.lineID, target: target.name, orderedIDs: ordered.map(\.record.id))
        var arrival = Arrival(report: report)
        var settled: [UUID: ChildTab] = [:]
        var unchangedIDs: Set<UUID> = []

        func recordOutcome(_ updated: ChildTab, from entry: Entry) {
            if entry.quiet,
               updated.state == entry.record.state,
               updated.note == entry.record.note,
               updated.lastGateLabel == entry.record.lastGateLabel,
               updated.heldSignature == entry.record.heldSignature {
                unchangedIDs.insert(updated.id)
            } else {
                settled[updated.id] = updated
            }
        }

        func finishArrival() -> Arrival {
            arrival.report = report
            arrival.records = ordered.compactMap { settled[$0.record.id] }
            arrival.unchanged = ordered.map(\.record.id).filter { unchangedIDs.contains($0) }
            return arrival
        }

        func git(_ arguments: [String], timeout: TimeInterval = 120) -> StorageUpkeep.Git.Result? {
            ChildTabGit.run(checkout, arguments, timeout: timeout)
        }
        func head() -> String? { ChildTabGit.head(checkout) }
        func reset(to commit: String) -> Bool {
            git(["checkout", "--quiet", "--detach", "--force", commit])?.succeeded == true
                && git(["reset", "--quiet", "--hard", commit])?.succeeded == true
                && git(["clean", "-fdq"])?.succeeded == true
        }

        // 1. Fetch remote target before filtering so landed detection and approvals see latest main.
        let initialFetchError = ChildTabGit.fetch(repo, target)
        guard let initialTargetTip = ChildTabGit.commit(repo, target.trackingRef) else {
            let note = "Cantrip couldn't fetch \(target.name): \(initialFetchError ?? "no such branch"). Choose Try Again."
            for entry in ordered {
                var r = entry.record
                r.state = .unmerged
                r.note = note
                recordOutcome(r, from: entry)
            }
            return finishArrival()
        }
        report.base = initialTargetTip

        // 2. Per-child preflight and hold filtering. Held children keep their place while the rest land.
        let planIDs = Set(ordered.map(\.record.id))
        var surviving: [Candidate] = []
        var excludedIDs: Set<UUID> = []
        var claimedProtectedPaths: Set<String> = []
        for entry in ordered {
            var record = entry.record
            if record.stackedBaseLost == true {
                excludedIDs.insert(record.id)
                report.heldIDs.append(record.id)
                recordOutcome(record, from: entry)
                continue
            }
            if let conflicts = record.restackConflictFiles, !conflicts.isEmpty {
                excludedIDs.insert(record.id)
                report.heldIDs.append(record.id)
                recordOutcome(record, from: entry)
                continue
            }
            if let lowerID = record.stackedOnID, excludedIDs.contains(lowerID) {
                record.state = .finished
                record.note = "Waiting: stacked on “\(record.stackedOnTitle ?? "lower child")”, which is waiting to land."
                record.heldSignature = nil
                excludedIDs.insert(record.id)
                report.heldIDs.append(record.id)
                recordOutcome(record, from: entry)
                continue
            }
            guard let branch = record.branch, let base = record.baseCommit else {
                settled[record.id] = ChildTabMerge.nothingToMerge(record)
                continue
            }
            if let worktree = record.worktree, ChildTabGit.indexLocked(worktree) {
                record.state = .finished
                record.note = "Waiting: a git command is running in the child tab's checkout. \(ChildTabMerge.retryNote)"
                record.heldSignature = nil
                excludedIDs.insert(record.id)
                report.heldIDs.append(record.id)
                recordOutcome(record, from: entry)
                continue
            }
            if let stopped = ChildTabMerge.remotePreflight(record, repo: repo, branch: branch, base: base) {
                if stopped.state == .finished || stopped.state == .unmerged {
                    excludedIDs.insert(record.id)
                    report.heldIDs.append(record.id)
                }
                recordOutcome(stopped, from: entry)
                continue
            }
            guard let worktree = record.worktree, let origTip = ChildTabGit.commit(worktree, branch) else {
                excludedIDs.insert(record.id)
                continue
            }
            record.files = ChildTabGit.numstat(repo: worktree, base: base, branch: branch)
            if ChildTabGit.isLanded(repo: worktree, branch: branch, in: target.trackingRef) {
                let landedCommit = ChildTabGit.isAncestor(worktree, branch, of: target.trackingRef)
                    ? origTip : (ChildTabGit.commit(worktree, target.trackingRef) ?? origTip)
                let mergedRecord = ChildTabMerge.merged(record, commit: landedCommit, repo: repo, branch: branch, landed: true)
                settled[record.id] = mergedRecord
                if mergedRecord.state == .merged { report.mergedIDs.append(record.id) }
                continue
            }
            let failSig = ChildTabMerge.preMergeCheckSignature(tip: origTip)
            if entry.quiet, record.heldSignature == failSig {
                excludedIDs.insert(record.id)
                report.heldIDs.append(record.id)
                unchangedIDs.insert(record.id)
                continue
            }
            if ChildTabMerge.preMergeCheckEnabled && ChildTabMerge.preMergeCheckOverride == nil {
                // Stacked children check only their own base..tip range so a lower child's approved
                // protected-file edit doesn't hold the upper child.
                let childBase = record.stackedOnID != nil
                    ? base
                    : (ChildTabGit.run(worktree, ["merge-base", initialTargetTip, origTip], timeout: 30)?
                        .output.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? base)
                if let hold = ProtectedFileApproval.hold(in: worktree, base: childBase, tab: record.id) {
                    switch hold {
                    case .deferred(let label, let detail):
                        record.state = .finished
                        record.lastGateLabel = label
                        record.note = ChildTabMerge.deferredNote(label: label, detail: detail)
                        record.heldSignature = nil
                    case .failed(let label, let detail), .timedOut(let label, let detail):
                        record.state = .finished
                        record.lastGateLabel = label
                        record.lastGateDiagnostic = detail
                        record.note = "Waiting: " + hold.heldNote
                        record.heldSignature = failSig
                    case .passed, .skipped:
                        break
                    }
                    excludedIDs.insert(record.id)
                    report.heldIDs.append(record.id)
                    recordOutcome(record, from: entry)
                    continue
                }
                // Deleted or untrusted `.cantrip/gates.json` holds per child.
                let tieredPath = (worktree as NSString).appendingPathComponent(TieredGatesEngine.configRelativePath)
                var st = stat()
                let tieredOnDisk = (lstat(tieredPath, &st) == 0)
                let tieredInBase = TieredGatesEngine.fileExistsInCommit(
                    relativePath: TieredGatesEngine.configRelativePath,
                    repoRoot: worktree,
                    commit: childBase
                ) || TieredGatesEngine.fileExistsInCommit(
                    relativePath: TieredGatesEngine.configRelativePath,
                    repoRoot: worktree,
                    commit: initialTargetTip
                )
                if !tieredOnDisk && tieredInBase {
                    let detail = "Child branch deleted .cantrip/gates.json relative to base commit; hold for explicit human review."
                    record.state = .finished
                    record.lastGateLabel = GatesApproval.label
                    record.lastGateDiagnostic = detail
                    record.note = "Waiting: pre-merge check (\(GatesApproval.label)) failed: \(detail)."
                    record.heldSignature = failSig
                    excludedIDs.insert(record.id)
                    report.heldIDs.append(record.id)
                    recordOutcome(record, from: entry)
                    continue
                }
                if tieredOnDisk,
                   let loaded = try? TieredGatesEngine(trustStore: GatesApproval.trustStore).loadConfig(in: worktree),
                   !GatesApproval.trustStore.isTrusted(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256) {
                    if let waiting = GatesApproval.waiting(worktree: worktree, base: initialTargetTip, after: CantripHomeError(403, "untrusted")) {
                        record.state = .finished
                        record.lastGateLabel = GatesApproval.label
                        record.note = ChildTabMerge.deferredNote(label: GatesApproval.label, detail: waiting)
                        record.heldSignature = nil
                    } else {
                        let detail = "\(GatesApproval.label) in \(loaded.repoRoot) is not trusted yet (sha256: \(loaded.sha256.prefix(12)))."
                        record.state = .finished
                        record.lastGateLabel = GatesApproval.label
                        record.lastGateDiagnostic = detail
                        record.note = "Waiting: pre-merge check (\(GatesApproval.label)) failed: \(detail)."
                        record.heldSignature = failSig
                    }
                    excludedIDs.insert(record.id)
                    report.heldIDs.append(record.id)
                    recordOutcome(record, from: entry)
                    continue
                }
                // Two children editing the same protected file can't share one combined approval hash:
                // let the first land with its approved diff and queue the second right after.
                let touchedProtected = protectedPathsModified(in: worktree, base: childBase, tip: origTip)
                let overlap = touchedProtected.intersection(claimedProtectedPaths)
                if !overlap.isEmpty {
                    let names = overlap.sorted().joined(separator: ", ")
                    record.state = .finished
                    record.note = "Waiting: another child in this landing line also changes \(names); this one lands next."
                    record.heldSignature = nil
                    excludedIDs.insert(record.id)
                    report.heldIDs.append(record.id)
                    arrival.retryImmediately.append(record.id)
                    recordOutcome(record, from: entry)
                    continue
                }
                claimedProtectedPaths.formUnion(touchedProtected)
            }
            surviving.append(Candidate(entry: Entry(record: record, quiet: entry.quiet), branch: branch, worktree: worktree, origTip: origTip))
        }

        guard !surviving.isEmpty else { return finishArrival() }

        // 3. Prepare detached scratch worktree (never touches parent checkout or child worktrees).
        if let problem = prepareCheckout(repo: repo, checkout: checkout, target: target) {
            for candidate in surviving {
                var r = candidate.entry.record
                r.state = .finished
                r.note = "Waiting: \(problem). \(ChildTabMerge.retryNote)"
                r.heldSignature = nil
                report.heldIDs.append(r.id)
                recordOutcome(r, from: candidate.entry)
            }
            return finishArrival()
        }

        func deferAll(_ items: [StackedChild], label: String, detail: String) {
            let note = ChildTabMerge.deferredNote(label: label, detail: detail)
            for item in items {
                var r = item.candidate.entry.record
                r.state = .finished
                r.lastGateLabel = label
                r.note = note
                r.heldSignature = nil
                report.heldIDs.append(r.id)
                recordOutcome(r, from: item.candidate.entry)
            }
        }

        func markTargetRed(_ items: [StackedChild], label: String, detail: String) {
            report.targetFailure = "\(label): \(detail)"
            let note = "Waiting: \(target.name) fails \(label) by itself (\(detail)); nothing is pushed onto it until that is fixed."
            for item in items {
                var r = item.candidate.entry.record
                r.state = .finished
                r.lastGateLabel = label
                r.lastGateDiagnostic = detail
                r.note = note
                r.heldSignature = nil
                report.heldIDs.append(r.id)
                recordOutcome(r, from: item.candidate.entry)
            }
        }

        func markFailed(_ item: StackedChild, verdict: ChildTabMerge.PreMergeCheckResult) {
            var r = item.candidate.entry.record
            r.state = .finished
            switch verdict {
            case .failed(let label, let detail), .timedOut(let label, let detail):
                r.lastGateLabel = label
                r.lastGateDiagnostic = detail
                Log.write("child-tabs: landing-line \(plan.lineID) isolated failing child \"\(r.title)\" (\(label)): \(detail.prefix(200))")
            case .deferred, .passed, .skipped:
                break
            }
            r.note = "Waiting: " + verdict.heldNote
            r.heldSignature = ChildTabMerge.preMergeCheckSignature(tip: item.candidate.origTip)
            report.failedIDs.append(r.id)
            settled[r.id] = r
        }

        struct PendingConflict {
            var candidate: Candidate
            var record: ChildTab
        }

        func applyCandidate(_ candidate: Candidate, onto stacked: inout [StackedChild], targetTip: String,
                            pendingConflicts: inout [PendingConflict]) {
            guard let before = head() else { return }
            // Never stack an upper child without its lower child on board (or already landed).
            if let lowerID = candidate.entry.record.stackedOnID,
               planIDs.contains(lowerID),
               !stacked.contains(where: { $0.candidate.entry.record.id == lowerID }),
               settled[lowerID]?.state != .merged {
                var r = candidate.entry.record
                r.state = .finished
                r.note = "Waiting: stacked on “\(r.stackedOnTitle ?? "lower child")”, which didn't stack cleanly."
                r.heldSignature = nil
                surviving.removeAll { $0.entry.record.id == r.id }
                report.heldIDs.append(r.id)
                recordOutcome(r, from: candidate.entry)
                return
            }
            guard let tip = ChildTabGit.commit(repo, "refs/heads/\(candidate.branch)") else {
                var r = candidate.entry.record
                r.state = .unmerged
                r.note = "Its branch \(candidate.branch) is gone, so there's nothing to push."
                surviving.removeAll { $0.entry.record.id == r.id }
                settled[r.id] = r
                return
            }
            if ChildTabGit.isLanded(repo: checkout, branch: tip, in: before) {
                let r = candidate.entry.record
                let landedCommit = ChildTabGit.isAncestor(checkout, tip, of: targetTip) ? tip : targetTip
                if ChildTabGit.isLanded(repo: checkout, branch: tip, in: targetTip) {
                    let mergedRecord = ChildTabMerge.merged(r, commit: landedCommit, repo: repo, branch: candidate.branch, landed: true)
                    settled[r.id] = mergedRecord
                    if mergedRecord.state == .merged { report.mergedIDs.append(r.id) }
                    surviving.removeAll { $0.entry.record.id == r.id }
                } else {
                    // Patch already brought in by an earlier stacked child; land with the stack.
                    stacked.append(StackedChild(candidate: candidate, beforeHead: before, head: before, commits: [], files: r.files))
                }
                return
            }
            var unlanded = ChildTabGit.unlandedCommits(repo: checkout, onto: before, branch: tip)
            if let lowerID = candidate.entry.record.stackedOnID,
               stacked.contains(where: { $0.candidate.entry.record.id == lowerID }),
               let ownBase = candidate.entry.record.baseCommit,
               ChildTabGit.isAncestor(checkout, ownBase, of: tip),
               let ownList = git(["rev-list", "--reverse", "--no-merges", "\(ownBase)..\(tip)"], timeout: 30),
               ownList.succeeded {
                let ownSet = Set(ownList.output.split(separator: "\n").map(String.init))
                let filtered = unlanded.filter { ownSet.contains($0) }
                if !filtered.isEmpty || ownSet.isEmpty { unlanded = filtered }
            }
            if unlanded.isEmpty {
                stacked.append(StackedChild(candidate: candidate, beforeHead: before, head: before, commits: [], files: candidate.entry.record.files))
                return
            }
            let mergeBase = git(["merge-base", before, tip])?.output.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            let cherry = ChildTabGit.cherry(checkout, onto: before, branch: tip)
            var applied: StorageUpkeep.Git.Result?
            if mergeBase == before, cherry?.inTarget.isEmpty ?? true {
                applied = git(["merge", "--quiet", "--ff-only", tip], timeout: 180)
            } else {
                let args = ["cherry-pick", "--allow-empty", "--keep-redundant-commits"] + unlanded
                applied = git(args, timeout: 300)
                if applied?.succeeded != true {
                    let text = (applied?.error ?? "") + "\n" + (applied?.output ?? "")
                    if text.contains("Please tell me who you are") || text.contains("auto-detect email") {
                        _ = git(["cherry-pick", "--abort"], timeout: 60)
                        _ = reset(to: before)
                        applied = git(["-c", "user.name=Cantrip", "-c", "user.email=cantrip@localhost"] + args, timeout: 300)
                    }
                }
            }
            if applied?.succeeded == true, let after = head() {
                if ChildTabMerge.preMergeCheckEnabled && ChildTabMerge.preMergeCheckOverride == nil,
                   let hold = ProtectedFileApproval.hold(in: checkout, base: before, tab: candidate.entry.record.id) {
                    _ = reset(to: before)
                    var r = candidate.entry.record
                    surviving.removeAll { $0.entry.record.id == r.id }
                    switch hold {
                    case .deferred(let label, let detail):
                        r.state = .finished
                        r.lastGateLabel = label
                        r.note = ChildTabMerge.deferredNote(label: label, detail: detail)
                        r.heldSignature = nil
                    case .failed(let label, let detail), .timedOut(let label, let detail):
                        r.state = .finished
                        r.lastGateLabel = label
                        r.lastGateDiagnostic = detail
                        r.note = "Waiting: " + hold.heldNote
                        r.heldSignature = ChildTabMerge.preMergeCheckSignature(tip: candidate.origTip)
                    case .passed, .skipped:
                        break
                    }
                    report.heldIDs.append(r.id)
                    recordOutcome(r, from: candidate.entry)
                    return
                }
                let commits = ChildTabGit.commitLines(checkout, base: before, branch: after, limit: ChildTabMerge.commitLimit)
                let files = ChildTabGit.numstat(repo: checkout, base: before, branch: after)
                stacked.append(StackedChild(candidate: candidate, beforeHead: before, head: after, commits: commits, files: files))
                return
            }
            // Conflict or git error while stacking: send conflicts to the parent tab that resolves them today.
            let unmergedFiles = git(["diff", "--name-only", "--diff-filter=U"], timeout: 30)?
                .output.split(separator: "\n").map(String.init) ?? []
            let earlierLabel = stacked.last?.candidate.entry.record.title ?? target.name
            let excerpt = unmergedFiles.first.flatMap {
                try? String(contentsOfFile: (checkout as NSString).appendingPathComponent($0), encoding: .utf8)
            }.flatMap { ChildTabGit.conflictExcerpt($0, parentLabel: earlierLabel) }
            let detail = ((applied?.error ?? "") + "\n" + (applied?.output ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
            _ = git(["cherry-pick", "--abort"], timeout: 60)
            _ = reset(to: before)

            var r = candidate.entry.record
            if !unmergedFiles.isEmpty {
                r.state = .conflict
                r.conflictFiles = unmergedFiles
                r.conflictExcerpt = excerpt
                r.cleanFileCount = max(0, r.files.count - unmergedFiles.count)
                r.note = nil
                r.heldSignature = nil
                if !stacked.isEmpty {
                    // Conflicted on top of an earlier stacked child; keep it pending so if that
                    // earlier child fails and drops out we retry stacking this child cleanly.
                    pendingConflicts.append(PendingConflict(candidate: candidate, record: r))
                    return
                }
                surviving.removeAll { $0.entry.record.id == r.id }
                report.conflictIDs.append(r.id)
                Log.write("child-tabs: landing-line \(plan.lineID) conflict stacking \"\(r.title)\" in \(ChildTabMerge.fileList(unmergedFiles))")
                settled[r.id] = r
            } else {
                surviving.removeAll { $0.entry.record.id == r.id }
                r.state = .unmerged
                r.note = "Git couldn't stack \(candidate.branch) onto \(target.name): \(detail.prefix(200))"
                settled[r.id] = r
            }
        }

        // 4. Fetch -> stack -> verify once on top (with prefix isolation on failure) -> fast-forward push.
        //    If origin/<baseBranch> moves during the test, rebuild the stack and re-test (never force push).
        for attempt in 1...ChildTabMerge.pushAttempts {
            guard !surviving.isEmpty else { break }
            if attempt > 1 {
                let fetchErr = ChildTabGit.fetch(checkout, target)
                if ChildTabGit.commit(checkout, target.trackingRef) == nil {
                    for candidate in surviving {
                        var r = candidate.entry.record
                        r.state = .unmerged
                        r.note = "Cantrip couldn't fetch \(target.name): \(fetchErr ?? "no such branch"). Choose Try Again."
                        settled[r.id] = r
                    }
                    break
                }
            }
            guard let targetTip = ChildTabGit.commit(checkout, target.trackingRef) else { break }
            report.base = targetTip
            guard reset(to: targetTip) else {
                for candidate in surviving {
                    var r = candidate.entry.record
                    r.state = .finished
                    r.note = "Waiting: couldn't reset landing-line checkout to \(targetTip.prefix(9)). \(ChildTabMerge.retryNote)"
                    r.heldSignature = nil
                    report.heldIDs.append(r.id)
                    recordOutcome(r, from: candidate.entry)
                }
                break
            }

            var stacked: [StackedChild] = []
            var pendingConflicts: [PendingConflict] = []
            let roundCandidates = surviving
            for candidate in roundCandidates {
                applyCandidate(candidate, onto: &stacked, targetTip: targetTip, pendingConflicts: &pendingConflicts)
            }
            guard !stacked.isEmpty else { break }

            func commitPendingConflicts() {
                for item in pendingConflicts {
                    surviving.removeAll { $0.entry.record.id == item.record.id }
                    report.conflictIDs.append(item.record.id)
                    Log.write("child-tabs: landing-line \(plan.lineID) conflict stacking \"\(item.record.title)\" in \(ChildTabMerge.fileList(item.record.conflictFiles))")
                    settled[item.record.id] = item.record
                }
                pendingConflicts = []
            }

            // Verified commit -> verified tree for this `targetTip` (cleared automatically on next pushAttempt).
            var passedTrees: [String: String] = [:]

            func runGate(at commit: String, tabID: UUID?, parentTabID: UUID?) -> (verdict: ChildTabMerge.PreMergeCheckResult, tree: String?) {
                guard reset(to: commit),
                      let currentHead = head(), currentHead == commit,
                      let beforeTree = ChildTabGit.tree(checkout, currentHead) else {
                    return (.failed(label: "landing line", detail: "couldn't check out \(commit.prefix(9)) to verify"), nil)
                }
                var captured: TieredGateRunReport?
                report.gateRuns += 1
                let verdict = ChildTabMerge.runPreMergeCheck(
                    in: checkout,
                    baseCommit: targetTip,
                    tabID: tabID,
                    parentTabID: parentTabID,
                    gateOptions: plan.gateOptions,
                    report: { captured = $0 }
                )
                if let captured { report.gateReports.append(captured) }
                guard let afterHead = head(), afterHead == commit,
                      let afterTree = ChildTabGit.tree(checkout, afterHead), afterTree == beforeTree else {
                    return (.failed(label: "landing line", detail: "verification changed the checkout tree for \(commit.prefix(9))"), nil)
                }
                return (verdict, afterTree)
            }

            var readyToPush: (head: String, tree: String)? = nil
            verifyLoop: while !stacked.isEmpty {
                let top = stacked[stacked.count - 1]
                // Reuse already-verified prefix commit from this same targetTip pass.
                if let verifiedTree = passedTrees[top.head],
                   reset(to: top.head),
                   ChildTabGit.tree(checkout, top.head) == verifiedTree {
                    readyToPush = (top.head, verifiedTree)
                    break verifyLoop
                }
                let (topVerdict, topTree) = runGate(at: top.head, tabID: top.candidate.entry.record.id, parentTabID: top.candidate.entry.record.parentID)
                switch topVerdict {
                case .passed, .skipped:
                    guard let topTree else {
                        deferAll(stacked, label: "landing line", detail: "couldn't read verified tree for \(top.head.prefix(9))")
                        stacked = []
                        break verifyLoop
                    }
                    passedTrees[top.head] = topTree
                    readyToPush = (top.head, topTree)
                    break verifyLoop
                case .deferred(let label, let detail):
                    deferAll(stacked, label: label, detail: detail)
                    stacked = []
                    break verifyLoop
                case .failed, .timedOut:
                    // Find the FIRST breaking child in prefix order: A, then A+B, ...
                    var culpritIndex: Int?
                    var culpritVerdict: ChildTabMerge.PreMergeCheckResult = topVerdict
                    if stacked.count == 1 {
                        let (baseVerdict, _) = runGate(at: targetTip, tabID: nil, parentTabID: nil)
                        if case .failed(let baseLabel, let baseDetail) = baseVerdict {
                            markTargetRed(stacked, label: baseLabel, detail: baseDetail)
                            stacked = []
                            break verifyLoop
                        }
                        if case .timedOut(let baseLabel, let baseDetail) = baseVerdict {
                            markTargetRed(stacked, label: baseLabel, detail: baseDetail)
                            stacked = []
                            break verifyLoop
                        }
                        culpritIndex = 0
                        culpritVerdict = topVerdict
                    } else {
                        var deferredDuringProbe: (String, String)? = nil
                        for index in 0..<(stacked.count - 1) {
                            let prefix = stacked[index]
                            if passedTrees[prefix.head] != nil { continue }
                            let (probeVerdict, probeTree) = runGate(
                                at: prefix.head,
                                tabID: prefix.candidate.entry.record.id,
                                parentTabID: prefix.candidate.entry.record.parentID
                            )
                            switch probeVerdict {
                            case .passed, .skipped:
                                if let probeTree { passedTrees[prefix.head] = probeTree }
                            case .deferred(let label, let detail):
                                deferredDuringProbe = (label, detail)
                            case .failed, .timedOut:
                                if index == 0 {
                                    let (baseVerdict, _) = runGate(at: targetTip, tabID: nil, parentTabID: nil)
                                    if case .failed(let baseLabel, let baseDetail) = baseVerdict {
                                        markTargetRed(stacked, label: baseLabel, detail: baseDetail)
                                        stacked = []
                                        break verifyLoop
                                    }
                                    if case .timedOut(let baseLabel, let baseDetail) = baseVerdict {
                                        markTargetRed(stacked, label: baseLabel, detail: baseDetail)
                                        stacked = []
                                        break verifyLoop
                                    }
                                }
                                culpritIndex = index
                                culpritVerdict = probeVerdict
                            }
                            if deferredDuringProbe != nil || culpritIndex != nil { break }
                        }
                        if let (label, detail) = deferredDuringProbe {
                            deferAll(stacked, label: label, detail: detail)
                            stacked = []
                            break verifyLoop
                        }
                        if culpritIndex == nil {
                            culpritIndex = stacked.count - 1
                            culpritVerdict = topVerdict
                        }
                    }

                    guard let badIndex = culpritIndex else { break verifyLoop }
                    let bad = stacked[badIndex]
                    markFailed(bad, verdict: culpritVerdict)
                    surviving.removeAll { $0.entry.record.id == bad.candidate.entry.record.id }

                    // Any child stacked on `bad` (directly or transitively) cannot land ahead of it:
                    // hold it waiting on `bad` while unrelated siblings continue and land.
                    var blockedByBad: Set<UUID> = [bad.candidate.entry.record.id]
                    var grew = true
                    while grew {
                        grew = false
                        for item in stacked[(badIndex + 1)...] {
                            let id = item.candidate.entry.record.id
                            if !blockedByBad.contains(id), let lower = item.candidate.entry.record.stackedOnID,
                               blockedByBad.contains(lower) {
                                blockedByBad.insert(id)
                                grew = true
                            }
                        }
                    }
                    blockedByBad.remove(bad.candidate.entry.record.id)
                    for item in stacked[(badIndex + 1)...] where blockedByBad.contains(item.candidate.entry.record.id) {
                        var r = item.candidate.entry.record
                        r.state = .finished
                        r.note = "Waiting: stacked on “\(bad.candidate.entry.record.title)”, which failed pre-merge checks."
                        r.heldSignature = nil
                        surviving.removeAll { $0.entry.record.id == r.id }
                        report.heldIDs.append(r.id)
                        recordOutcome(r, from: item.candidate.entry)
                    }

                    let keepPrefix = Array(stacked[..<badIndex])
                    let keptIDs = Set(keepPrefix.map(\.candidate.entry.record.id))
                    let droppedID = bad.candidate.entry.record.id
                    let rebuildBase = keepPrefix.last?.head ?? targetTip
                    guard reset(to: rebuildBase) else {
                        deferAll(keepPrefix + Array(stacked[(badIndex + 1)...]), label: "landing line",
                                 detail: "couldn't reset checkout after isolating \(bad.candidate.entry.record.title)")
                        stacked = []
                        break verifyLoop
                    }
                    // Rebuild everything after `keepPrefix` in original order, including any child
                    // that had only conflicted with the dropped failing child.
                    let retryIDs = Set(stacked[(badIndex + 1)...].map(\.candidate.entry.record.id))
                        .union(pendingConflicts.map(\.candidate.entry.record.id))
                        .subtracting(blockedByBad)
                    let tailCandidates = roundCandidates.filter {
                        let id = $0.entry.record.id
                        return id != droppedID && !keptIDs.contains(id) && retryIDs.contains(id)
                    }
                    pendingConflicts = []
                    stacked = keepPrefix
                    for tail in tailCandidates {
                        applyCandidate(tail, onto: &stacked, targetTip: targetTip, pendingConflicts: &pendingConflicts)
                    }
                }
            }

            guard let ready = readyToPush, !stacked.isEmpty else { break }

            // Nothing reaches main untested: confirm HEAD, tree equality, and fast-forward ancestry.
            guard head() == ready.head,
                  ChildTabGit.tree(checkout, ready.head) == ready.tree,
                  ChildTabGit.isAncestor(checkout, targetTip, of: ready.head) else {
                deferAll(stacked, label: "landing line", detail: "verified commit \(ready.head.prefix(9)) no longer matches checkout tree")
                break
            }

            if ready.head == targetTip {
                // Every stacked child's patch was already on target.
                commitPendingConflicts()
                for item in stacked {
                    var r = item.candidate.entry.record
                    r.files = item.files
                    r.commits = item.commits
                    let mergedRecord = ChildTabMerge.merged(r, commit: targetTip, repo: repo, branch: item.candidate.branch, landed: true)
                    settled[r.id] = mergedRecord
                    if mergedRecord.state == .merged { report.mergedIDs.append(r.id) }
                }
                break
            }

            report.pushAttempts += 1
            switch ChildTabGit.pushCommit(worktree: checkout, commit: ready.head, to: target) {
            case .pushed:
                report.pushes += 1
                report.testedHead = ready.head
                report.testedTree = ready.tree
                _ = ChildTabGit.fetch(checkout, target)
                report.pushedHead = ChildTabGit.commit(checkout, target.trackingRef) ?? ready.head
                report.pushedTree = ChildTabGit.tree(checkout, target.trackingRef) ?? ready.tree
                commitPendingConflicts()
                for item in stacked {
                    var r = item.candidate.entry.record
                    r.files = item.files
                    r.commits = item.commits
                    let mergedRecord = ChildTabMerge.merged(r, commit: item.head, repo: repo, branch: item.candidate.branch, landed: true)
                    settled[r.id] = mergedRecord
                    if mergedRecord.state == .merged { report.mergedIDs.append(r.id) }
                }
                return finishArrival()
            case .rejected(let text):
                if attempt < ChildTabMerge.pushAttempts {
                    report.rebuilds += 1
                    Log.write("child-tabs: landing-line \(plan.lineID) \(target.name) moved during check; rebuilding stack (attempt \(attempt + 1)/\(ChildTabMerge.pushAttempts))")
                    continue
                }
                let note = "\(target.name) kept moving: \(ChildTabMerge.pushAttempts) pushes were rejected (\(text.prefix(160))). Choose Try Again."
                for item in stacked {
                    var r = item.candidate.entry.record
                    r.state = .unmerged
                    r.note = note
                    settled[r.id] = r
                }
                return finishArrival()
            case .failed(let text):
                let note = "Cantrip couldn't push to \(target.name): \(text). Choose Try Again."
                for item in stacked {
                    var r = item.candidate.entry.record
                    r.state = .unmerged
                    r.note = note
                    settled[r.id] = r
                }
                return finishArrival()
            }
        }

        return finishArrival()
    }

    private static func protectedPathsModified(in worktree: String, base: String, tip: String) -> Set<String> {
        let protected = Set(ProtectedFileApproval.paths(in: worktree))
        guard !protected.isEmpty,
              let changed = ChildTabGit.changedPaths(worktree, from: base, to: tip) else { return [] }
        return Set(changed).intersection(protected)
    }

    static func prepareCheckout(repo: String, checkout: String, target: ChildTabGit.RemoteBranch) -> String? {
        let files = FileManager.default
        if files.fileExists(atPath: (checkout as NSString).appendingPathComponent(".git")) {
            if let operation = ChildTabGit.operationInProgress(checkout) {
                _ = ChildTabGit.run(checkout, ["cherry-pick", "--abort"], timeout: 30)
                _ = ChildTabGit.run(checkout, ["merge", "--abort"], timeout: 30)
                _ = ChildTabGit.run(checkout, ["rebase", "--abort"], timeout: 30)
                if ChildTabGit.operationInProgress(checkout) != nil {
                    return "\(operation) is unfinished in the landing-line checkout \(checkout)"
                }
            }
            return nil
        }
        do {
            try files.createDirectory(at: URL(fileURLWithPath: checkout).deletingLastPathComponent(),
                                      withIntermediateDirectories: true)
        } catch {
            return "the landing-line checkout couldn't be created: \(error.localizedDescription)"
        }
        _ = ChildTabGit.run(repo, ["worktree", "prune"], timeout: 30)
        guard let start = ChildTabGit.commit(repo, target.trackingRef) ?? ChildTabGit.head(repo),
              let added = ChildTabGit.run(repo, ["worktree", "add", "--quiet", "--detach", checkout, start], timeout: 300),
              added.succeeded else {
            return "git couldn't create the landing-line checkout at \(checkout)"
        }
        return nil
    }
}

/// The coordinator's landing-line state and test seams.
@MainActor
final class ChildTabLandingLineState {
    var enabled: () -> Bool = { AppSettings.shared.childTabsLandingLine }
    var root: URL = CantripPaths.cache("landing-line", isDirectory: true)
    /// Supplies Home handoffs for `Depends on:` ordering (tests can substitute a list).
    var handoffs: () -> [CantripHomeDelegation] = { CantripHomeDelegations.shared.allHandoffs }
    /// Child IDs currently running inside an active landing-line pass.
    var active: [UUID] = []
    /// Parent session IDs held while their children land in the active landing-line pass.
    var activeParents: Set<UUID> = []
    /// Recent landing-line reports, newest last (tests inspect them).
    var reports: [ChildTabLandingLine.Report] = []
}

@MainActor
extension ChildTabCoordinator {
    /// Collects all ready finished remote-pushing children for `lead`'s `(repo, remote, baseBranch)`
    /// and starts a landing-line pass when 2 or more children are eligible. Returns `false` for a
    /// single finished child (or when `childTabsLandingLine` is off), leaving `ChildTabMerge.perform`
    /// completely untouched.
    func startLandingLine(lead: ChildTab, option: String?, retrying: Bool) -> Bool {
        guard landingLine.enabled(),
              option == nil,
              !lead.resolveRequested,
              lead.state == .finished || lead.state == .merging,
              let repo = lead.repoRoot,
              let remote = lead.remote,
              let baseBranch = lead.baseBranch,
              lead.branch != nil else { return false }

        let key = ChildTabLandingLine.Key(repo: repo, remote: remote, branch: baseBranch)
        let pendingOptionByID = Dictionary(
            pendingMerges.compactMap { entry in entry.option.map { (entry.id, $0) } },
            uniquingKeysWith: { first, _ in first }
        )

        var entries: [ChildTabLandingLine.Entry] = [ChildTabLandingLine.Entry(record: lead, quiet: retrying)]
        var seen: Set<UUID> = [lead.id]

        func consider(_ candidate: ChildTab, explicitlyQueued: Bool, allowStackedWaiting: Bool = false) {
            guard !seen.contains(candidate.id),
                  candidate.repoRoot == repo,
                  candidate.remote == remote,
                  candidate.baseBranch == baseBranch,
                  candidate.branch != nil,
                  candidate.stackedBaseLost != true,
                  (candidate.restackConflictFiles?.isEmpty ?? true),
                  !candidate.resolveRequested,
                  candidate.state == .finished || candidate.state == .merging,
                  pendingOptionByID[candidate.id] == nil,
                  train.expected[candidate.id] == nil,
                  !isStillKeptOpen(candidate),
                  preMergeDoneWhenPauseReason(candidate) == nil,
                  manager?.sessions.first(where: { $0.id == candidate.id }).map({ !$0.isStreaming && $0.queued.isEmpty }) ?? true else { return }
            if let lowerID = candidate.stackedOnID {
                let lowerState = store.record(lowerID)?.state
                let lowerSettled = lowerState == .merged || lowerState == .noChanges
                if !lowerSettled, !seen.contains(lowerID) { return }
            }
            let quiet = Self.isWaiting(candidate)
            let waitingOnStack = allowStackedWaiting && candidate.stackedOnID.map { seen.contains($0) } == true
                && candidate.note?.hasPrefix("Waiting: stacked on ") == true
            // Don't pull an already-waiting (e.g. approval-held or previously-failed) child that
            // isn't queued for retry into the line just to inflate a single fresh child into a stack.
            if quiet, !explicitlyQueued, !waitingOnStack { return }
            seen.insert(candidate.id)
            entries.append(ChildTabLandingLine.Entry(record: candidate, quiet: quiet && !waitingOnStack))
        }

        // Pull matching queued siblings first, then any other freshly-finished siblings in the store
        // (e.g. `attach()` calls `queueMerge` in a loop before all records have been queued).
        for queued in pendingMerges where queued.option == nil {
            if let candidate = store.record(queued.id) { consider(candidate, explicitlyQueued: true) }
        }
        for candidate in store.records.values {
            consider(candidate, explicitlyQueued: false)
        }
        // Pull in finished upper children that were waiting solely for a lower child now in `seen`
        // (fixed-point so depth-3 stacks A -> B -> C board together in one pass).
        var added = true
        while added {
            let beforeCount = entries.count
            for candidate in store.records.values where candidate.stackedOnID != nil {
                consider(candidate, explicitlyQueued: false, allowStackedWaiting: true)
            }
            added = entries.count > beforeCount
        }

        // A single finished child lands via the existing single-child path untouched.
        guard entries.count >= 2 else { return false }

        let takenIDs = Set(entries.map(\.record.id))
        pendingMerges.removeAll { takenIDs.contains($0.id) && $0.option == nil }

        let ordered = ChildTabLandingLine.order(entries, handoffs: landingLine.handoffs())
        let lineID = "L-" + UUID().uuidString.prefix(6).lowercased()
        var prepared: [ChildTabLandingLine.Entry] = []
        var expectedStates: [UUID: ChildTab.State] = [:]
        var heldParents: Set<UUID> = []

        for var entry in ordered {
            entry.record.keepOpen = keepOpenReason(entry.record)
            expectedStates[entry.record.id] = entry.quiet ? .finished : .merging
            if !entry.quiet {
                entry.record.state = .merging
                save(entry.record)
            }
            if let parentSession = parent(of: entry.record), !parentSession.isStreaming {
                parentSession.childMergeHold = true
                heldParents.insert(entry.record.parentID)
            }
            if !entry.quiet { notifyChecks(entry.record) }
            prepared.append(entry)
        }

        if prepared.contains(where: { !$0.quiet }) {
            Log.write("child-tabs: landing-line \(lineID) stacking \(prepared.count) children onto \(key.target.name): "
                      + prepared.map { "\"\($0.record.title)\"" }.joined(separator: ", "))
        }

        let activeIDs = prepared.map(\.record.id)
        mergeRunning = true
        mergingChild = activeIDs.first
        landingLine.active = activeIDs
        landingLine.activeParents = heldParents

        let plan = ChildTabLandingLine.Plan(
            lineID: lineID,
            key: key,
            entries: prepared,
            checkout: ChildTabLandingLine.checkoutPath(repo: repo, root: landingLine.root),
            handoffs: landingLine.handoffs(),
            gateOptions: ChildTabMerge.mergeGateOptions
        )

        mergeTask = Task { [weak self] in
            let arrival = await Task.detached(priority: .utility) {
                ChildTabLandingLine.run(plan)
            }.value
            guard let self else { return }
            self.mergeRunning = false
            self.mergingChild = nil
            self.landingLine.active = []
            self.landingLine.activeParents = []

            self.landingLine.reports = Array((self.landingLine.reports + [arrival.report]).suffix(20))
            Log.write("child-tabs: \(arrival.report.text)")

            var handled: Set<UUID> = []
            for var result in arrival.records {
                result.dropStaleKeepOpen()
                handled.insert(result.id)
                let expected = expectedStates[result.id] ?? .merging
                self.finishMerge(result, from: expected)
            }
            for id in arrival.unchanged {
                handled.insert(id)
            }
            // Safety net: any child not explicitly settled returns cleanly from `.merging` to `.finished`.
            for entry in prepared where !handled.contains(entry.record.id) {
                if !entry.quiet, var current = self.store.record(entry.record.id), current.state == .merging {
                    current.state = .finished
                    self.save(current)
                }
            }
            if !arrival.unchanged.isEmpty { self.scheduleWaitingRetry() }

            for entry in prepared {
                self.clearChecks(entry.record.id)
                if !entry.quiet { self.notifyChecks(entry.record) }
            }
            for id in arrival.retryImmediately {
                self.queueMerge(id)
            }
            self.pumpMerges()
            for parentID in heldParents {
                self.releaseHold(parentID)
            }
        }
        return true
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
