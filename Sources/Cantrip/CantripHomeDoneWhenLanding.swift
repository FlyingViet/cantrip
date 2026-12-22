import Foundation

/// A child tab's handoff is checked when the child finishes its turn, which is before its
/// commits are pushed or merged: a Done when that asks for them on origin/main reads "not met"
/// ("c7ec64d3 is still on the child branch"), and the child, archived once it lands, never has a
/// later turn to re-check it. So Cantrip looks for the landing itself and, once it sees the work
/// on the remote branch, re-checks the handoff once with that fact beside the child's replies.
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
            guard ChildTabGit.isAncestor(repo, tip, of: target.trackingRef) else { return nil }
            return Landed(target: target.name, tip: tip, commits: child.commits ?? [])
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
            guard found.allSatisfy({ ChildTabGit.isAncestor(repo, $0, of: target.trackingRef) }) else { return nil }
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
