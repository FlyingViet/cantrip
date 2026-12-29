import CryptoKit
import Foundation

/// A child tab's own change to a file that decides what runs before a merge: the Makefile,
/// `.cantrip/gate.json` and its scripts, `.cantrip/pre-merge-check`, `.cantrip/gates.json` and its
/// scripts. `PreMergeGateLoader` and `TieredGatesEngine` refuse such a change. Here the owner is asked
/// about it, with the diff against the branch it lands on, on the card `GatesApprovalCards` uses for a
/// changed gates file. A yes covers one file, from exactly that base content to exactly this content,
/// so any later edit asks again. There is no command for it: only the card approves.
/// Not covered, so still refused: `.cantrip/hooks.json` and its scripts, a deleted `.cantrip/gates.json`,
/// a link in place of a file, a changed executable bit, a file whose copy on disk isn't the committed one. Docs: sessions-and-council.md "Checks before the merge".
enum ProtectedFileApproval {
    /// Starts the merge check's label while a change waits or was declined ("approval of Makefile").
    static let labelPrefix = "approval of "
    /// Stands for the hash of a file that isn't there: the change adds or removes it.
    static let absent = "none"
    static let makefiles = ["GNUmakefile", "makefile", "Makefile"]
    /// Tests substitute their own store.
    nonisolated(unsafe) static var store = ProtectedFileStore.shared
    /// The child a release train is boarding, whose gates run in the train's checkout.
    @TaskLocal static var boardingChild: UUID?

    /// One file's change, as committed.
    struct Edit: Equatable, Sendable {
        var repo: String
        var path: String
        /// The commit it lands on, and the child's.
        var base: String
        var commit: String
        var baseSHA256: String
        var sha256: String
        var tab: UUID?

        init(repo: String, path: String, base: String, commit: String, baseSHA256: String, sha256: String, tab: UUID?) {
            (self.repo, self.path, self.base, self.commit) = (repo, path, base, commit)
            (self.baseSHA256, self.sha256, self.tab) = (baseSHA256, sha256, tab)
        }

        init?(_ payload: ActionBrokerPayload) {
            func isHash(_ text: String) -> Bool { text == absent || (text.count == 64 && text.allSatisfy(\.isHexDigit)) }
            func isCommit(_ text: String) -> Bool { text.count >= 40 && text.allSatisfy(\.isHexDigit) }
            guard let args = payload.args, let repo = args["repo"], let path = args["path"], let base = args["base"],
                  let commit = args["commit"], let old = args["baseSHA256"], let new = args["sha256"],
                  repo.hasPrefix("/"), isRelative(path), isCommit(base), isCommit(commit),
                  isHash(old), isHash(new), old != new else { return nil }
            self.init(repo: repo, path: path, base: base, commit: commit, baseSHA256: old, sha256: new,
                      tab: args["tab"].flatMap(UUID.init(uuidString:)))
        }

        var arguments: [String: String] {
            var args = ["repo": repo, "path": path, "base": base, "commit": commit, "baseSHA256": baseSHA256, "sha256": sha256]
            args["tab"] = tab?.uuidString
            return args
        }

        /// The same file with the same contents on both sides, whichever commits hold them.
        func isSameChange(as other: Edit) -> Bool {
            (repo, path, baseSHA256, sha256) == (other.repo, other.path, other.baseSHA256, other.sha256)
        }
    }

    static func isRelative(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~") && !path.hasPrefix("-") && !path.hasPrefix(":") && !path.contains("\0")
            && !path.split(separator: "/", omittingEmptySubsequences: false).contains { ["", ".", ".."].contains($0) }
    }

    // MARK: - Reading

    static func repository(_ worktree: String) -> String {
        TieredGatesTrustStore.commonPrimaryRepoRoot(for: worktree) ?? worktree
    }

    private static func hash(_ data: Data?) -> String {
        data.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? absent
    }

    private static func committed(_ repo: String, _ commit: String, _ path: String) -> Data? {
        GatesApproval.git(repo, ["cat-file", "blob", "\(commit):\(path)"])
    }

    /// The file as it would run. Nil: it's a link, a folder or unreadable, which nobody can approve.
    private static func onDisk(_ worktree: String, _ path: String) -> String? {
        let full = (worktree as NSString).appendingPathComponent(path)
        var info = stat()
        guard lstat(full, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? absent : nil }
        guard info.st_mode & S_IFMT == S_IFREG, let data = try? Data(contentsOf: URL(fileURLWithPath: full)) else { return nil }
        // On a disk that ignores case, `makefile` is `Makefile`: make's own names are told apart, another
        // file under a different spelling would run as this one.
        let folder = (full as NSString).deletingLastPathComponent
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.contains((path as NSString).lastPathComponent) ? hash(data) : makefiles.contains(path) ? absent : nil
    }

    /// The files whose change this worktree's merge check refuses, as its own configuration names them.
    static func paths(in worktree: String) -> [String] {
        func read(_ path: String, _ limit: Int) -> Data? {
            HarnessTelemetryStore.safeReadRegularFile(at: URL(fileURLWithPath: worktree).appendingPathComponent(path))
                .flatMap { $0.count <= limit ? $0 : nil }
        }
        func named(_ text: String?) -> String? {
            text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var paths = [PreMergeGateLoader.configRelativePath]
        let gate = read(PreMergeGateLoader.configRelativePath, PreMergeGateLoader.maximumConfigBytes)
            .flatMap { try? JSONDecoder().decode(RepoPreMergeGateConfig.self, from: $0) }
        paths += [named(gate?.script), named(gate?.acceptanceScript)].compactMap { $0 }
        if named(gate?.script) == nil, named(gate?.executable) == nil, gate?.fallbackToMakeCheck ?? true {
            paths.append(PreMergeGateLoader.legacyScriptRelativePath)
            let legacy = (worktree as NSString).appendingPathComponent(PreMergeGateLoader.legacyScriptRelativePath)
            if !FileManager.default.isExecutableFile(atPath: legacy) { paths += makefiles }
        }
        func makes(_ executable: String?, in folder: String?) -> [String] {
            guard let tool = named(executable), ["make", "gmake", "gnumake"].contains((tool as NSString).lastPathComponent) else { return [] }
            let folder = named(folder).map { ($0 as NSString).standardizingPath } ?? "."
            return makefiles.map { folder == "." ? $0 : "\(folder)/\($0)" }
        }
        paths += makes(gate?.executable, in: nil)
        if let data = read(TieredGatesEngine.configRelativePath, TieredGatesEngine.maximumConfigBytes),
           let gates = try? JSONDecoder().decode(TieredGatesConfig.self, from: data) {
            paths.append(TieredGatesEngine.configRelativePath)
            paths += gates.shipGate.flatMap { [named($0.script)].compactMap { $0 } + makes($0.executable, in: $0.cwd) }
        }
        var seen: Set<String> = []
        return paths.map { $0.hasPrefix("./") ? String($0.dropFirst(2)) : $0 }.filter { isRelative($0) && seen.insert($0).inserted }
    }

    /// The changes to those files that are committed on the child's branch and nobody approved, and
    /// why one can't be asked about at all.
    static func unapproved(in worktree: String, base: String, tab: UUID?) -> (edits: [Edit], refusal: (path: String, why: String)?) {
        guard let base = GatesApproval.commit(worktree, base), let head = GatesApproval.commit(worktree, "HEAD"), base != head else { return ([], nil) }
        let repo = repository(worktree)
        var edits: [Edit] = []
        for path in paths(in: worktree) {
            let old = hash(committed(worktree, base, path)), new = hash(committed(worktree, head, path))
            let was = mode(worktree, base, path), now = mode(worktree, head, path)
            if let now, was != now, was != nil || !now.hasPrefix("100") {
                return ([], (path, now.hasPrefix("100") ? "it changes whether \(path) can run, which the card can't show" : "it puts a link in place of \(path)"))
            }
            guard old != new else { continue }
            // The commit lands, the copy on disk runs: a yes has to cover both.
            guard onDisk(worktree, path) == new else {
                return ([], (path, "\(path) in the child tab's folder isn't the version it committed, or has another spelling"))
            }
            let edit = Edit(repo: repo, path: path, base: base, commit: head, baseSHA256: old, sha256: new, tab: tab)
            if !store.isApproved(edit) { edits.append(edit) }
        }
        return (edits, nil)
    }

    /// Git's file mode: "100644", "100755", or "120000" for a link. Nil: no such file.
    private static func mode(_ repo: String, _ commit: String, _ path: String) -> String? {
        GatesApproval.git(repo, ["ls-tree", "--full-tree", commit, "--", path])
            .flatMap { String(data: $0, encoding: .utf8)?.split(separator: " ").first.map(String.init) }
    }

    /// Whether the owner approved `path` as it is in `worktree` now, against what `base` has.
    /// `repository`: the real one, when `worktree` is a verification checkout.
    static func isApproved(_ path: String, in worktree: String, base: String, approvalsOf source: String? = nil) -> Bool {
        guard let new = onDisk(worktree, path), let commit = GatesApproval.commit(worktree, base) else { return false }
        return store.isApproved(Edit(repo: repository(source ?? worktree), path: path, base: commit, commit: commit,
                                     baseSHA256: hash(committed(worktree, commit, path)), sha256: new, tab: nil))
    }

    // MARK: - A merge that waits

    /// Before anything of a child's runs: why its merge waits for the owner, who is then asked, or
    /// that they said no. Nil: it changes none of these files, or each change is approved.
    static func hold(in worktree: String, base: String?, tab: UUID?) -> ChildTabMerge.PreMergeCheckResult? {
        guard let base, !base.isEmpty else { return nil }
        let (edits, refusal) = unapproved(in: worktree, base: base, tab: tab)
        if let refusal { return .failed(label: refusal.path, detail: "\(refusal.why). Cantrip can't ask about that, so it stays refused") }
        guard let first = edits.first else { return nil }
        if let declined = edits.first(where: store.isDeclined) {
            return .failed(label: labelPrefix + declined.path,
                           detail: "you declined this change to \(declined.path). Change it in the child tab, or choose Try Again to be asked again")
        }
        DispatchQueue.main.async { MainActor.assumeIsolated { GatesApprovalCards.shared.ask(edits) } }
        let names = edits.map(\.path)
        return .deferred(label: labelPrefix + first.path,
                         detail: "it changes \(names.joined(separator: ", ")), which \(names.count == 1 ? "decides" : "decide") what runs before a merge. "
                            + "Approve the change on \(names.count == 1 ? "its card" : "the cards") in Cantrip Home. The merge then goes on by itself.")
    }

    /// A side chosen for a conflict skips the checks, never this: the child's record while it waits.
    static func held(_ record: ChildTab, base: String) -> ChildTab? {
        guard ChildTabMerge.preMergeCheckEnabled, let worktree = record.worktree else { return nil }
        // Not rebased for a local merge: what the child changed is counted from where it started.
        let base = GatesApproval.git(worktree, ["merge-base", base, "HEAD"])
            .flatMap { String(data: $0, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) } ?? base
        var held = record
        held.state = .finished
        held.heldSignature = nil
        switch hold(in: worktree, base: base, tab: record.id) {
        case .deferred(let label, let detail): held.note = ChildTabMerge.deferredNote(label: label, detail: detail)
        case .failed(let label, let detail): held.note = "Waiting: pre-merge check (\(label)) failed: \(detail)."
        default: return nil
        }
        return held
    }

    static func change(_ edit: Edit, by title: String?) -> GatesApproval.Change {
        let who = title.map { "“\(GatesApproval.visible($0).replacingOccurrences(of: "\n", with: " "))”" } ?? "A child tab"
        let path = GatesApproval.visible(edit.path)
        let what = edit.sha256 == absent ? "removes" : edit.baseSHA256 == absent ? "adds" : "changes"
        guard let diff = GatesApproval.diff(repo: edit.repo, from: edit.base, to: edit.commit, path: edit.path) else {
            return .init(summary: "\(who) \(what) \(path). Cantrip couldn't read the change.",
                         diff: "Look at \(path) in \(edit.commit.prefix(9)) before approving.")
        }
        return .init(summary: "\(who) \(what) \(path): \(diff.added) lines added, \(diff.removed) removed against the branch it lands on (\(edit.base.prefix(9))). Files it calls or includes aren't covered by this card.",
                     diff: diff.text)
    }

    /// Runs only from an approved card (`GatesApproval.approve`): both versions are read again first.
    static func approve(_ payload: ActionBrokerPayload) throws -> ActionBrokerExecutionReceipt {
        guard let edit = Edit(payload), GatesApproval.commit(edit.repo, edit.commit) != nil,
              hash(committed(edit.repo, edit.commit, edit.path)) == edit.sha256,
              hash(committed(edit.repo, edit.base, edit.path)) == edit.baseSHA256 else {
            throw ActionBrokerError(409, "That change isn't in the repository any more. Nothing was approved.")
        }
        // Its gates run only from a trusted version, and the target branch has this one once it lands.
        if edit.path == TieredGatesEngine.configRelativePath {
            try GatesApproval.trustStore.trust(repoRoot: edit.repo, configSHA256: edit.sha256)
        }
        try store.approve(edit)
        Log.write("gates: the owner approved \(edit.path) \(edit.sha256.prefix(12)) for \((edit.repo as NSString).lastPathComponent) on its card")
        DispatchQueue.main.async { MainActor.assumeIsolated { GatesApprovalCards.shared.answered() } }
        return ActionBrokerExecutionReceipt(detail: "Approved. The child tab's merge continues now.", reference: String(edit.sha256.prefix(16)))
    }
}

/// The owner's answers, in Cantrip's own state folder next to `gates-trust.json`.
final class ProtectedFileStore: @unchecked Sendable {
    static let shared = ProtectedFileStore()
    static let limit = 200

    struct Answer: Codable, Equatable {
        var path: String
        var baseSHA256: String
        var sha256: String
        var approved: Bool
        /// The child that was told no: another one with the same change is asked about.
        var tab: UUID?
        var at: Date

        func isAbout(_ edit: ProtectedFileApproval.Edit) -> Bool {
            (path, baseSHA256, sha256) == (edit.path, edit.baseSHA256, edit.sha256)
        }
    }

    let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? CantripHooksStore.defaultAppSupportDir.appendingPathComponent("protected-file-approvals.json")
    }

    func isApproved(_ edit: ProtectedFileApproval.Edit) -> Bool {
        lock.withLock { load()[edit.repo]?.contains { $0.approved && $0.isAbout(edit) } == true }
    }

    func isDeclined(_ edit: ProtectedFileApproval.Edit) -> Bool {
        lock.withLock { load()[edit.repo]?.contains { !$0.approved && $0.tab == edit.tab && $0.isAbout(edit) } == true }
    }

    func approve(_ edit: ProtectedFileApproval.Edit) throws { try answer(edit, approved: true) }
    func decline(_ edit: ProtectedFileApproval.Edit) throws { try answer(edit, approved: false) }

    /// Try Again on a child asks again about what was declined.
    func forgetDeclined(tab: UUID) throws {
        try change { answers in
            for key in answers.keys { answers[key]?.removeAll { !$0.approved && $0.tab == tab } }
        }
    }

    /// Takes back every approval for the repository (`cantrip gates trust --revoke`).
    func revoke(repo: String) throws { try change { $0[repo] = nil } }

    private func answer(_ edit: ProtectedFileApproval.Edit, approved: Bool) throws {
        try change { answers in
            var list = answers[edit.repo] ?? []
            list.removeAll { $0.isAbout(edit) && (approved || $0.tab == edit.tab) }
            list.append(Answer(path: edit.path, baseSHA256: edit.baseSHA256, sha256: edit.sha256, approved: approved,
                               tab: approved ? nil : edit.tab, at: Date()))
            answers[edit.repo] = Array(list.suffix(Self.limit))
        }
    }

    private func load() -> [String: [Answer]] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return HarnessTelemetryStore.safeReadRegularFile(at: fileURL).flatMap { try? decoder.decode([String: [Answer]].self, from: $0) } ?? [:]
    }

    private func change(_ edit: (inout [String: [Answer]]) -> Void) throws {
        try lock.withLock {
            let before = load()
            var answers = before
            edit(&answers)
            guard answers != before else { return }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            guard HarnessTelemetryStore.safeAtomicWrite(data: try encoder.encode(answers), to: fileURL) else {
                throw CantripHomeError(500, "Could not safely save \(fileURL.lastPathComponent).")
            }
        }
    }
}
