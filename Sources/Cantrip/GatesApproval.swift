import CryptoKit
import Foundation

/// Approving a changed `.cantrip/gates.json`. A merge check that meets a version nobody approved
/// asks the owner once, with what changed, when that version is the one committed on the branch the
/// merge lands on.
/// Nothing here approves on its own: the owner does, on the card or with `cantrip gates trust`.
/// A child's own change to this file, the Makefile or another file its merge check depends on is asked
/// about on the same card (`ProtectedFileApproval`).
/// Docs: sessions-and-council.md "Checks before the merge".
enum GatesApproval {
    /// The merge check's label, on a waiting child too (`ChildTab.lastGateLabel`).
    static let label = ".cantrip/gates.json"
    /// Starts the note of a child whose merge waits for the owner's yes on a card.
    static let notePrefix = "Waiting for your approval: "
    static func isApproval(_ label: String) -> Bool { label == self.label || label.hasPrefix(ProtectedFileApproval.labelPrefix) }
    /// Tests substitute their own store.
    nonisolated(unsafe) static var trustStore = TieredGatesTrustStore.shared

    /// One committed version: the repository's main checkout, the commit it was read from, its hash.
    struct Version: Equatable, Sendable {
        var repo: String
        var commit: String
        var sha256: String

        init(repo: String, commit: String, sha256: String) {
            (self.repo, self.commit, self.sha256) = (repo, commit, sha256)
        }

        init?(_ payload: ActionBrokerPayload) {
            guard let args = payload.args, args["path"] == nil, let repo = args["repo"], let commit = args["commit"], let sha256 = args["sha256"],
                  repo.hasPrefix("/"), !commit.isEmpty, sha256.count == 64 else { return nil }
            self.init(repo: repo, commit: commit, sha256: sha256)
        }

        var arguments: [String: String] { ["repo": repo, "commit": commit, "sha256": sha256] }
    }

    struct Change: Equatable, Sendable {
        /// "2 lines added, 1 removed since the version you approved (abc1234)."
        var summary: String
        var diff: String
        var text: String { "\(summary)\n\(diff)" }
    }

    // MARK: - Reading versions

    static func git(_ repo: String, _ arguments: [String]) -> Data? {
        guard let result = try? ProcessRunner.run("/usr/bin/git", ["-C", repo] + arguments, errorOutput: .discard, timeout: 15),
              result.succeeded else { return nil }
        return result.output
    }

    private static func text(_ repo: String, _ arguments: [String]) -> String? {
        git(repo, arguments).map { String(decoding: $0, as: UTF8.self) }
    }

    static func commit(_ repo: String, _ ref: String) -> String? {
        guard !ref.hasPrefix("-") else { return nil }
        return text(repo, ["rev-parse", "--verify", "--quiet", "\(ref)^{commit}"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `.cantrip/gates.json` as committed at `commit` (nil: none there, or not a gates config).
    static func committed(_ repo: String, _ commit: String) -> (data: Data, sha256: String)? {
        guard let data = git(repo, ["cat-file", "blob", "\(commit):\(TieredGatesEngine.configRelativePath)"]),
              data.count <= TieredGatesEngine.maximumConfigBytes,
              (try? JSONDecoder().decode(TieredGatesConfig.self, from: data)) != nil else { return nil }
        return (data, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    /// Longest diff a card carries; the rest is counted, never dropped silently.
    static let diffLimit = 12_000
    static let historyLimit = 40

    /// What `commit`'s version changes against the newest approved one in its history.
    static func change(repo: String, commit: String, store: TieredGatesTrustStore) -> Change {
        let path = TieredGatesEngine.configRelativePath
        let versions = (text(repo, ["log", "--format=%H", "-n", "\(historyLimit)", commit, "--", path]) ?? "")
            .split(separator: "\n").map(String.init)
        let approved = versions.first { version in
            committed(repo, version).map { store.isTrusted(repoRoot: repo, configSHA256: $0.sha256) } == true
        }
        // Without an approved version, the whole file is new (git's empty tree).
        let base = approved ?? "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        guard let found = diff(repo: repo, from: base, to: commit, path: path) else {
            return Change(summary: "Cantrip couldn't read what changed.", diff: "Look at \(path) in \(commit.prefix(9)) before approving.")
        }
        let summary = approved.map { "\(found.added) lines added, \(found.removed) removed since the version you approved (\($0.prefix(9)))." }
            ?? "No earlier version is approved, so this is the whole file (\(found.added) lines)."
        return Change(summary: summary, diff: found.text)
    }

    /// What `path` differs in between two commits, as a card shows it.
    static func diff(repo: String, from base: String, to commit: String, path: String) -> (added: Int, removed: Int, text: String)? {
        guard let raw = text(repo, ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--text", "-U2", base, commit, "--", path]) else { return nil }
        // The file header says nothing the card doesn't.
        let lines = raw.components(separatedBy: "\n").drop { !$0.hasPrefix("@@") }
        guard !lines.isEmpty else { return nil }
        let added = lines.filter { $0.hasPrefix("+") }.count, removed = lines.filter { $0.hasPrefix("-") }.count
        var diff = visible(lines.joined(separator: "\n").trimmingCharacters(in: .newlines))
        if diff.count > diffLimit {
            let shown = diff.prefix(diffLimit).components(separatedBy: "\n").dropLast()
            diff = shown.joined(separator: "\n")
                + "\n… \(lines.count - shown.count) more lines not shown. See them all: git diff \(base.prefix(9)) \(commit.prefix(9)) -- \(path)"
        }
        return (added, removed, diff)
    }

    /// Characters that hide or reorder what a card shows are written out.
    static func visible(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.flatMap { scalar -> [Unicode.Scalar] in
            let hidden = scalar != "\n" && scalar != "\t" && [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
            return hidden ? Array("\\u{\(String(scalar.value, radix: 16))}".unicodeScalars) : [scalar]
        }))
    }

    // MARK: - A merge that waits

    /// After a merge check in `worktree` failed with `error`: why it waits for the owner, who is
    /// then asked; nil when this isn't about approval, or the version isn't the target branch's own.
    static func waiting(worktree: String, base: String?, after error: Error) -> String? {
        guard (error as? CantripHomeError)?.status == 403, let base,
              let loaded = try? TieredGatesEngine().loadConfig(in: worktree),
              !trustStore.isTrusted(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256),
              let commit = commit(loaded.repoRoot, base),
              committed(loaded.repoRoot, commit)?.sha256 == loaded.sha256 else { return nil }
        let version = Version(repo: TieredGatesTrustStore.commonPrimaryRepoRoot(for: loaded.repoRoot) ?? loaded.repoRoot,
                              commit: commit, sha256: loaded.sha256)
        DispatchQueue.main.async { MainActor.assumeIsolated { GatesApprovalCards.shared.ask(version) } }
        return "the branch it lands on has a \(label) you haven't approved (\(version.sha256.prefix(12))). Approve it on the card in "
            + "Cantrip Home, or run `cantrip gates trust --dir \(version.repo) --ref \(commit.prefix(12))`. The merge then goes on by itself."
    }

    /// Runs only from an approved card (`ActionBroker.approve`): the version is read again first.
    static func approve(_ payload: ActionBrokerPayload) throws -> ActionBrokerExecutionReceipt {
        if payload.args?["path"] != nil { return try ProtectedFileApproval.approve(payload) }
        guard let version = Version(payload), committed(version.repo, version.commit)?.sha256 == version.sha256 else {
            throw ActionBrokerError(409, "That version of \(label) isn't in the repository any more. Nothing was approved.")
        }
        try trustStore.trust(repoRoot: version.repo, configSHA256: version.sha256)
        Log.write("gates: the owner approved \(version.sha256.prefix(12)) for \((version.repo as NSString).lastPathComponent) on its card")
        DispatchQueue.main.async { MainActor.assumeIsolated { GatesApprovalCards.shared.answered() } }
        return ActionBrokerExecutionReceipt(detail: "Approved. Waiting merges continue now.", reference: String(version.sha256.prefix(16)))
    }

    // MARK: - The CLI

    /// Why `cantrip gates trust` may not approve here: an agent, a hook or a script runs it.
    static func consoleRefusal(environment: [String: String] = ProcessInfo.processInfo.environment,
                               stdinIsTTY: Bool = isatty(STDIN_FILENO) == 1,
                               startedByTab: () -> Bool = { hasTabAncestor() }) -> String? {
        let agent = ClusterCLI.agentMarkers.contains { !(environment[$0] ?? "").isEmpty } || startedByTab()
        guard agent || !stdinIsTTY else { return nil }
        return "Refused: only the owner approves \(label), on its card in Cantrip Home or by running this in a terminal"
            + (agent ? ", not from a tab, an agent or a hook." : ".")
    }

    /// A tab's commands keep its ID up their process tree, even when one clears its own environment.
    static func hasTabAncestor(of pid: pid_t = getppid()) -> Bool {
        var current = pid
        for _ in 0..<32 {
            guard current > 1 else { return false }
            if MachineJobs.environmentValue(TabInsight.tabIDVariable, pid: current)?.isEmpty == false { return true }
            guard let parent = CLIServer.parentProcessID(current), parent != current else { return false }
            current = parent
        }
        return false
    }
}

/// The one card per version, and per changed file of a child tab, in Cantrip Home.
@MainActor
final class GatesApprovalCards {
    static let shared = GatesApprovalCards()
    static let replaced = "A newer version replaced this one. Nothing was approved."
    static let childGone = "The child tab is done. Nothing was approved."
    static let approvedElsewhere = "Approved with `cantrip gates trust`."

    private var home: () -> ChatSession? = { nil }
    private var onAnswered: () -> Void = {}
    private var childTitle: (UUID) -> String? = { _ in nil }
    private var preparing: Set<String> = []
    private var broker: ActionBroker { .shared }

    func attach(home: @escaping () -> ChatSession?, childTitle: @escaping (UUID) -> String?, answered: @escaping () -> Void) {
        self.home = home
        self.childTitle = childTitle
        onAnswered = answered
    }

    private func cards(_ repo: String) -> [(card: ActionBrokerCard, version: GatesApproval.Version)] {
        broker.cards.values.compactMap { card in
            guard card.kind == .gatesTrust, let version = GatesApproval.Version(card.payload), version.repo == repo else { return nil }
            return (card, version)
        }
    }

    /// Asked and still open, or answered with Cancel, or it couldn't be approved: not asked again.
    private func isAsked(_ version: GatesApproval.Version) -> Bool {
        cards(version.repo).contains { entry in
            guard entry.version.sha256 == version.sha256 else { return false }
            switch entry.card.state {
            case .pending, .held, .approved, .executing, .failed: return entry.card.expiresAt > broker.now()
            case .cancelled: return ![Self.replaced, Self.approvedElsewhere].contains(entry.card.detail)
            case .succeeded, .expired: return false
            }
        }
    }

    /// Raises the card for `version` unless it was asked before, or a newer version is being asked about.
    func ask(_ version: GatesApproval.Version) {
        let key = version.repo + "\n" + version.sha256
        guard !isAsked(version), !preparing.contains(key), home() != nil else { return }
        preparing.insert(key)
        let open = cards(version.repo).filter(\.card.isOpen)
        let store = GatesApproval.trustStore
        Task { [weak self] in
            let (change, older, newer) = await Task.detached(priority: .utility) {
                (GatesApproval.change(repo: version.repo, commit: version.commit, store: store),
                 Set(open.filter { ChildTabGit.isAncestor(version.repo, $0.version.commit, of: version.commit) }.map(\.card.id)),
                 open.contains { ChildTabGit.isAncestor(version.repo, version.commit, of: $0.version.commit) })
            }.value
            guard let self else { return }
            self.preparing.remove(key)
            guard !newer, !store.isTrusted(repoRoot: version.repo, configSHA256: version.sha256),
                  !self.isAsked(version), let home = self.home() else { return }
            for id in older { _ = try? self.broker.cancel(id: id, actor: "host", detail: Self.replaced) }
            self.raise(change, title: "Merge checks changed", repo: version.repo, arguments: version.arguments, in: home)
        }
    }

    private func raise(_ change: GatesApproval.Change, title: String, repo: String, arguments: [String: String], in home: ChatSession) {
        let name = (repo as NSString).lastPathComponent
        var payload = ActionBrokerPayload(subject: change.summary, body: change.diff)
        payload.title = name
        payload.args = arguments
        do {
            try broker.propose(ActionBrokerProposal(kind: .gatesTrust, title: title, payload: payload,
                                                    expiresInMinutes: nil), attachTo: home, fromHost: true)
            if !home.isStreaming { home.persistTranscript() }
            Log.write("gates: asked the owner to approve \(arguments["path"] ?? GatesApproval.label) \((arguments["sha256"] ?? "").prefix(12)) for \(name)")
        } catch {
            Log.write("gates: couldn't ask for approval: \(error.localizedDescription)")
        }
    }

    // MARK: - A child's own changes

    private func openEdits() -> [(card: ActionBrokerCard, edit: ProtectedFileApproval.Edit)] {
        broker.cards.values.compactMap { card in
            guard card.kind == .gatesTrust, card.isOpen, card.expiresAt > broker.now(),
                  let edit = ProtectedFileApproval.Edit(card.payload) else { return nil }
            return (card, edit)
        }
    }

    /// One card per changed file. A later version of the same child's change replaces its card.
    func ask(_ edits: [ProtectedFileApproval.Edit]) {
        for edit in edits {
            let key = [edit.repo, edit.path, edit.baseSHA256, edit.sha256].joined(separator: "\n")
            let open = openEdits()
            for old in open where edit.tab != nil && old.edit.tab == edit.tab && old.edit.path == edit.path && !old.edit.isSameChange(as: edit) {
                _ = try? broker.cancel(id: old.card.id, actor: "host", detail: Self.replaced)
            }
            guard !open.contains(where: { $0.edit.isSameChange(as: edit) }), !preparing.contains(key), home() != nil else { continue }
            preparing.insert(key)
            let title = edit.tab.flatMap(childTitle), store = ProtectedFileApproval.store
            Task { [weak self] in
                let (change, answered) = await Task.detached(priority: .utility) {
                    (ProtectedFileApproval.change(edit, by: title), store.isApproved(edit) || store.isDeclined(edit))
                }.value
                guard let self else { return }
                self.preparing.remove(key)
                guard !answered, let home = self.home() else { return }
                self.raise(change, title: "\((edit.path as NSString).lastPathComponent) changed", repo: edit.repo, arguments: edit.arguments, in: home)
            }
        }
    }

    /// The owner chose Cancel (`ActionBroker.cancel`): the child is told, and isn't asked about again.
    func declined(_ card: ActionBrokerCard) {
        guard let edit = ProtectedFileApproval.Edit(card.payload) else { return }
        do { try ProtectedFileApproval.store.decline(edit) } catch { Log.write("gates: couldn't save a declined change: \(error.localizedDescription)") }
        onAnswered()
    }

    /// The child landed or was discarded: its open cards have nothing left to approve.
    func childSettled(_ tab: UUID) {
        for old in openEdits() where old.edit.tab == tab {
            _ = try? broker.cancel(id: old.card.id, actor: "host", detail: Self.childGone)
        }
    }

    func answered() { onAnswered() }

    /// Closes cards for versions approved in a terminal meanwhile.
    func closeApprovedElsewhere() {
        for card in broker.cards.values where card.kind == .gatesTrust && card.isOpen {
            guard let version = GatesApproval.Version(card.payload),
                  GatesApproval.trustStore.isTrusted(repoRoot: version.repo, configSHA256: version.sha256) else { continue }
            _ = try? broker.cancel(id: card.id, actor: "owner_cli", detail: Self.approvedElsewhere)
        }
    }
}
