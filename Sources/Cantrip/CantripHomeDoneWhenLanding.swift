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
        return child.state == .finished || child.state == .merging || (child.state == .working && idle)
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
            let provider = manager.homeSession.routerProvider
            Task { @MainActor [weak self] in
                let (landed, own, typed) = await Task.detached(priority: .utility) { () -> (CantripHomeLanding.Landed?, [String], [String]?) in
                    guard let landed = CantripHomeLanding.probe(child, replies: replies) else { return (nil, [], nil) }
                    return (landed, Self.savedReplies(handoff, child: child, waitsForAnswer: true),
                            Self.ownerMessages(handoff, in: Self.savedMessages(child), waitsForAnswer: true))
                }.value
                guard let self else { return }
                guard let landed,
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
                do { verdict = .success(try await CantripHomeDoneWhen.check(input, provider)) }
                catch { verdict = .failure(error) }
                self.doneWhenRechecksRunning.remove(id)
                self.applyRecheck(id, through: UUID(), verdict: verdict)
            }
        }
    }
}
