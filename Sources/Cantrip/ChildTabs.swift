import Foundation
import Combine

/// A child tab: a queued request from a parent tab run in parallel in its own tab and, when the
/// parent's work is a git repository, its own worktree and branch. Its result merges back into
/// the parent's branch and shows in the parent as one card (`ChatMessage.childResult`), which is
/// all that reaches the parent's model: one line once it settles. Docs: sessions-and-council.md.
struct ChildTab: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case working, needsInput, finished, merging, merged, conflict, unmerged, noChanges, failed, stopped, discarded
        /// Run in the parent instead: the request went back to the front of its queue.
        case requeued

        var isRunning: Bool { self == .working || self == .needsInput }
        /// Done for good: the tab is archived and nothing is left to merge.
        var isSettled: Bool { self == .merged || self == .noChanges || self == .discarded || self == .requeued }
        /// How it ended, or a question for the user: the parent's card moves to the end.
        var isOutcome: Bool { !isRunning && self != .finished && self != .merging }
    }

    struct FileChange: Codable, Equatable {
        let path: String
        let added: Int
        let removed: Int
    }

    let id: UUID
    let parentID: UUID
    let queueItemID: UUID
    var title: String
    /// The queued request, as written.
    let prompt: String
    var parentTitle: String
    /// The repository the child works in (nil: no repository, nothing to merge).
    var repoRoot: String?
    var worktree: String?
    var branch: String?
    /// The parent checkout's branch when the child started; the merge goes there. With `remote`,
    /// the branch on that remote instead.
    var baseBranch: String?
    var baseCommit: String?
    /// Set when the parent's checkout wasn't a current copy of its upstream (or the repository
    /// asks for it): the child started from `remote`/`baseBranch` and lands by rebasing onto it and
    /// pushing there, never touching the parent's checkout. Nil: merged into the parent's checkout
    /// (optional: older records lack it).
    var remote: String?
    var touches: [String] = []
    var state: State = .working
    var summary = ""
    /// The child's replies (a few paragraphs) for the card's expanded thread.
    var replies: [String] = []
    var files: [FileChange] = []
    var mergeCommit: String?
    var conflictFiles: [String] = []
    var conflictExcerpt: String?
    /// Files that merged cleanly beside a conflict.
    var cleanFileCount = 0
    /// Why a merge is waiting or stopped, in plain words.
    var note: String?
    /// Why this child stays open though it has nothing to merge (its handoff isn't met yet;
    /// `ChildTabCoordinator.keepOpenReason`), and its `note` while it does. Nil otherwise.
    var keepOpen: String?
    /// The parent was asked to resolve a conflict (its next idle point checks the branch).
    var resolveRequested = false
    /// The parent's model has been told how this child ended (one line, once).
    var contextDelivered = false
    /// The outcome the parent's model last heard about (optional: older records lack it). A later
    /// outcome (stopped, then merged) is told again.
    var reportedState: State?
    /// true: started by auto-fork; false: by Run in Child Tab (optional: older records lack it).
    var autoStarted: Bool?
    /// Cantrip Home asked for it (`"childTab": true` on a handoff, or `cantrip handoffs fork`).
    var requestedByHome: Bool?
    /// Queued requests that depend on this one, moved from the parent's queue to run after it here.
    var followUps: [String]?
    /// Follow-ups that went back to the parent's queue because what they depend on isn't done
    /// (`returnHeldFollowUps`; optional: older records lack it).
    var returnedFollowUps: [String]?
    /// Dependency folders cloned from the parent's checkout into the worktree (optional: older records lack it).
    var seededFolders: [String]?
    /// Its parent merges children only while idle (`ChatSession.mergesChildTabsWhenIdle`), so it
    /// waits for that. Nil or false: it merges as soon as it can, even while the parent works.
    var mergesWhenIdle: Bool?
    /// Its commits ("abc1234 Subject", oldest first, at most `ChildTabMerge.commitLimit`), read
    /// before it merges, for the note its parent gets.
    var commits: [String]?
    /// The parent's checkout as it was when a merge into the busy parent was held
    /// (`ChildTabGit.checkoutSignature`): it's tried again once that changes (a commit, a file
    /// edited or added) or the parent is idle.
    var heldSignature: String?
    /// Last pre-merge verification gate label and failure diagnostic, when held on a gate failure.
    var lastGateLabel: String?
    var lastGateDiagnostic: String?
    /// While a merge attempt runs its pre-merge gates: what clients show instead of the last
    /// result ("Merging · running checks (make check)"), so a retry never shows the failure it
    /// replaces. Cleared when the attempt ends and when Cantrip starts (`ChildTabStore`).
    var checksRunning: String?
    /// Bounded automatic fix turns spawned by `.cantrip/gate.json` (`autoFixOnFailure: true`).
    var autoFixTurnsUsed: Int?
    /// Merged while its parent was working (its running turn was told, or its next message is).
    var mergedWhileParentWorked: Bool?
    /// Its place on a release train, when its repository ships that way (`ChildTabTrain`).
    var train: ChildTabTrainStatus?
    /// Explicit upstream child-tab (or handoff) IDs that must land ahead of this child in a landing line.
    var dependsOn: [UUID]?
    /// Lower child tab this child is stacked on (nil when branching directly from main/parent branch).
    var stackedOnID: UUID?
    /// Lower child tab's title, shown as "stacked on <title>" across clients.
    var stackedOnTitle: String?
    /// Lower child tab's git branch name, used to restack when the lower child gets new commits or rebases.
    var stackedOnBranch: String?
    /// True when the lower child was discarded or failed for good: holds this child and asks the user
    /// whether to move it onto the base branch or discard it (never decided silently).
    var stackedBaseLost: Bool?
    /// Plain-English description of why the lower child didn't land.
    var stackedBaseLostReason: String?
    /// Conflicting paths from a failed automatic restack (the child's branch/worktree stays unchanged).
    var restackConflictFiles: [String]?
    let createdAt: Date
    var updatedAt: Date
    var finishedAt: Date?

    var isStacked: Bool { stackedOnID != nil }
    /// Compact client label ("stacked on <lower title>"), or nil when unstacked.
    var stackedLabel: String? {
        guard let title = stackedOnTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return "stacked on \(title)"
    }

    var added: Int { files.reduce(0) { $0 + $1.added } }
    var removed: Int { files.reduce(0) { $0 + $1.removed } }
    var repoName: String? { repoRoot.map { ($0 as NSString).lastPathComponent } }
    /// Where its work lands: "origin/master" when it pushes, else the parent's branch.
    var target: String {
        if let remote, let baseBranch { return "\(remote)/\(baseBranch)" }
        return baseBranch ?? "the parent's branch"
    }
    /// What clients show as the branch it lands on (`baseBranch` in the API): its target, or nil.
    var targetBranch: String? { baseBranch == nil ? nil : target }

    /// What the card offers in this state (`POST …/children/{id}/{action}`).
    var actions: [String] {
        if stackedBaseLost == true, !state.isSettled { return ["moveToBase", "discard", "open"] }
        if checksRunning != nil, state == .finished || state == .merging { return ["open"] }
        switch state {
        case .working, .needsInput: return ["open", "requeue", "discard"]
        // Waiting to merge (the parent's checkout is busy or dirty): its work may already be in elsewhere.
        case .finished: return note == nil ? ["open"] : keepOpen != nil ? ["open", "discard"] : ["retry", "discard", "open"]
        case .merging: return ["open"]
        case .merged, .noChanges, .discarded, .requeued: return ["open"]
        case .conflict: return ["resolve", "keepParent", "keepChild", "leave", "open"]
        case .unmerged: return ["retry", "discard", "open"]
        case .failed, .stopped: return branch == nil ? ["open", "discard"] : ["merge", "discard", "open"]
        }
    }

    /// Its merge waits for the owner to approve the repository's merge checks, or its own change to
    /// a file they depend on, on a card.
    var waitsForApproval: Bool {
        guard state == .finished, let note, checksRunning == nil else { return false }
        return note.hasPrefix(GatesApproval.notePrefix) || lastGateLabel == GatesApproval.label
    }

    var statusLine: String {
        let base = target
        let pushes = remote != nil
        if stackedBaseLost == true, !state.isSettled {
            let why = stackedBaseLostReason ?? "lower child tab didn't land"
            return "Held · \(why) — move onto \(base) or discard?"
        }
        if let checksRunning, state == .finished || state == .merging { return checksRunning }
        switch state {
        case .working: return note ?? "Working"
        case .needsInput: return "Needs your answer"
        case .finished:
            return note ?? (pushes ? "Done; pushes to \(base)"
                            : mergesWhenIdle == true ? "Done; merges into \(base) when the parent tab is idle"
                            : "Done; waiting to merge into \(base)")
        case .merging:
            if let train, !resolveRequested {
                return train.id.isEmpty ? "On the next release train to \(base)"
                    : "Release train \(train.id) to \(base): verifying"
                        + ((train.size ?? 1) > 1 ? " with \((train.size ?? 1) - 1) more" : "")
            }
            return resolveRequested ? "The parent tab is resolving the merge" : (pushes ? "Pushing to \(base)" : "Merging into \(base)")
        case .merged:
            return "\(pushes ? "Pushed to" : "Merged into") \(base) · \(files.count) \(files.count == 1 ? "file" : "files") +\(added) −\(removed)"
                + (train?.deploy.map { " · \($0)" } ?? "")
        case .conflict:
            return "Merge conflict · \(conflictFiles.count) of \(conflictFiles.count + cleanFileCount) files"
        case .unmerged: return note ?? "Not merged"
        case .noChanges: return repoRoot == nil ? "Done · no repository to merge" : "Done · no code changes"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .discarded: return "Discarded"
        case .requeued: return "Moved back to \(parentTitle)'s queue"
        }
    }

    static let autoStartedNote = "Started automatically: it doesn't depend on the current task."

    /// What the card says: the child's summary, or while an auto-started child works, why it started.
    var displaySummary: String {
        summary.isEmpty && state.isRunning && autoStarted == true ? Self.autoStartedNote : summary
    }

    /// The card as text, for transcripts and clients that don't draw it.
    var fallbackText: String {
        var text = "Child tab “\(title)”: \(statusLine)."
        if !summary.isEmpty { text += "\n\n\(summary)" }
        return text
    }

    /// The one line the parent's model gets once the child settles.
    var contextLine: String {
        let files = self.files.prefix(6).map(\.path).joined(separator: ", ")
        var line = "[Child tab “\(title)” (\(prompt.prefix(120))…): \(statusLine)."
        if remote != nil, state == .merged, let repoName {
            line += " It's on \(target) on the remote; \(repoName)'s own checkout wasn't changed."
        }
        if !summary.isEmpty { line += " \(summary.prefix(400))" }
        if !files.isEmpty { line += " Files: \(files)\(self.files.count > 6 ? " and \(self.files.count - 6) more" : "")." }
        if state == .merged, let commits, !commits.isEmpty {
            line += " Commits: \(commits.joined(separator: "; "))."
            if let mergeCommit, remote == nil { line += " Merge commit \(mergeCommit.prefix(9))." }
        }
        return line + "]"
    }

    /// The most a child's live line (its digest) takes in the parent's context.
    static let liveLineLimit = 700

    /// States the parent's model hears about with every message while they last.
    var isLive: Bool { [.working, .needsInput, .finished, .merging, .conflict].contains(state) }

    /// An outcome the parent's model hasn't heard about yet (told once, as `contextLine`).
    var needsReport: Bool {
        guard !isLive, state != .requeued, reportedState != state else { return false }
        // Records from before `reportedState` only knew whether they had been told.
        return !(reportedState == nil && contextDelivered)
    }

    /// The parent's live line for this child: its state, what it's doing or asking, and the files
    /// it has touched so far. Nil once it has an outcome (`contextLine` tells that once).
    func liveStatusLine(activity: String? = nil, question: String? = nil, touched: [String] = [],
                        progress: ChildTabProgress? = nil, lastNote: String? = nil) -> String? {
        guard isLive else { return nil }
        let base = remote == nil ? (baseBranch ?? "your branch") : target
        func clean(_ text: String, _ limit: Int) -> String {
            let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
        }
        var line = "- “\(clean(title, 60))” (\(id.uuidString)): "
        switch state {
        case .working:
            line += note.map { "not finished; \(clean($0, 160))" } ?? "working"
            if let activity, !activity.isEmpty { line += " · now: \(clean(activity, 80))" }
            if let lastNote, !lastNote.isEmpty { line += " · latest note: “\(clean(lastNote, 160))”" }
        case .needsInput:
            line += "needs the user's answer"
            if let question, !question.isEmpty { line += ": \(clean(question, 160))" }
        case .finished:
            line += note.map { "done; \(clean($0, 160))" }
                ?? (remote != nil
                    ? "done, waiting to push to \(base) (Cantrip rebases and pushes it; your checkout isn't changed)"
                    : mergesWhenIdle == true
                    ? "done, waiting to merge into \(base) (Cantrip merges it when this tab is idle)"
                    : "done, waiting to merge into \(base) (Cantrip merges it as soon as it's clean and touches none of your uncommitted files, even while you work, and tells you)")
        case .merging:
            line += resolveRequested ? "you were asked to resolve its merge conflict"
                : (remote != nil ? "pushing to \(base)" : "merging into \(base)")
        case .conflict:
            let files = conflictFiles.prefix(4).joined(separator: ", ")
            line += "merge conflict in \(files.isEmpty ? "some files" : files); the user picks how to merge on its card"
        default:
            return nil
        }
        if let progress, !progress.files.isEmpty || !progress.untracked.isEmpty {
            // Its checkout against where it started: committed and uncommitted work.
            let added = progress.files.reduce(0) { $0 + $1.added }, removed = progress.files.reduce(0) { $0 + $1.removed }
            let count = progress.files.count + progress.untracked.count
            let shown = progress.files.prefix(6).map { "\(clean($0.path, 70)) +\($0.added) −\($0.removed)" }
                + progress.untracked.prefix(max(0, 6 - progress.files.count)).map { "\(clean($0, 70)) (new)" }
            line += " · changed vs \(base): \(count) \(count == 1 ? "file" : "files") +\(added) −\(removed): "
                + shown.joined(separator: ", ") + (count > shown.count ? " (+\(count - shown.count) more)" : "")
        } else {
            let paths = touched.isEmpty ? files.map(\.path) : touched
            if !paths.isEmpty {
                let shown = paths.prefix(5).joined(separator: ", ")
                line += " · files so far: \(shown)" + (paths.count > 5 ? " (+\(paths.count - 5) more)" : "")
            }
        }
        if let progress, progress.commitCount > 0 {
            let shown = progress.commits.suffix(3).map { clean($0, 70) }
            line += " · \(progress.commitCount) \(progress.commitCount == 1 ? "commit" : "commits")"
                + (progress.commitCount > shown.count ? ", latest" : "") + ": " + shown.joined(separator: "; ")
        }
        if let progress, !progress.overlaps.isEmpty {
            line += " · ALSO CHANGED IN YOUR CHECKOUT SINCE IT STARTED: \(progress.overlaps.prefix(5).joined(separator: ", "))"
                + (progress.overlaps.count > 5 ? " (+\(progress.overlaps.count - 5) more)" : "")
        }
        return line.count > Self.liveLineLimit ? String(line.prefix(Self.liveLineLimit - 1)) + "…" : line
    }

    var snapshot: [String: Any] {
        var result: [String: Any] = [
            "id": id.uuidString, "parentID": parentID.uuidString, "title": title, "prompt": prompt,
            "parentTitle": parentTitle, "state": state.rawValue, "statusLine": statusLine,
            "summary": displaySummary, "replies": replies, "autoStarted": autoStarted == true,
            "files": files.map { ["path": $0.path, "added": $0.added, "removed": $0.removed] },
            "added": added, "removed": removed, "conflictFiles": conflictFiles,
            "cleanFileCount": cleanFileCount, "actions": actions,
            "createdAt": createdAt.timeIntervalSince1970, "updatedAt": updatedAt.timeIntervalSince1970,
        ]
        result["repoName"] = repoName
        result["branch"] = branch
        result["baseBranch"] = targetBranch
        result["remote"] = remote
        result["stackedOnID"] = stackedOnID?.uuidString
        result["stackedOnTitle"] = stackedOnTitle
        result["stackedOnBranch"] = stackedOnBranch
        if stackedBaseLost == true { result["stackedBaseLost"] = true }
        result["stackedBaseLostReason"] = stackedBaseLostReason
        if let restackConflictFiles, !restackConflictFiles.isEmpty {
            result["restackConflictFiles"] = restackConflictFiles
        }
        result["mergeCommit"] = mergeCommit.map { String($0.prefix(9)) }
        result["conflictExcerpt"] = conflictExcerpt
        // While gates run, the failure a retry replaces isn't shown.
        result["note"] = checksRunning == nil ? note : nil
        if let checksRunning { result["checksDetail"] = checksRunning }
        if waitsForApproval { result["waitsForApproval"] = true }
        if let train {
            var object: [String: Any] = ["id": train.id, "phase": train.phase]
            object["size"] = train.size
            object["deploy"] = train.deploy
            object["returns"] = train.returns
            result["train"] = object
        }
        result["finishedAt"] = finishedAt?.timeIntervalSince1970
        return result
    }
}

/// A running child's work so far, read from its own checkout (read-only, `ChildTabGit.progress`)
/// for its parent's digest: changes against where it started, its commits, and the paths its
/// parent's checkout also changed since then.
struct ChildTabProgress: Equatable {
    var head: String?
    /// Committed and uncommitted changes to tracked files, against its base commit.
    var files: [ChildTab.FileChange] = []
    var untracked: [String] = []
    /// "abc1234 Subject", oldest first (at most `ChildTabGit.progressCommitLimit`).
    var commits: [String] = []
    var commitCount = 0
    var overlaps: [String] = []

    var paths: [String] { files.map(\.path) + untracked }
}

/// What became of Cantrip Home's request to run a queued handoff in a child tab
/// (`ChildTabCoordinator.requestChildTab`).
enum HomeChildTabRequest: Equatable {
    struct Child: Equatable {
        let id: UUID
        let title: String
        var stackedOnID: UUID? = nil
        var stackedOnTitle: String? = nil
    }
    /// Its child tab is being set up (a git worktree), with this ID.
    case starting(Child)
    /// It stays queued, for this reason.
    case refused(String)
    /// It isn't queued (it already runs in its tab or a child tab, or ended), so there's nothing to move.
    case notQueued(String)
}

enum ChildTabError: LocalizedError, Equatable {
    case notAllowed(String)
    case limit(String)
    case unavailable
    case git(String)

    var errorDescription: String? {
        switch self {
        case .notAllowed(let reason), .limit(let reason), .git(let reason): return reason
        case .unavailable: return "That child tab is no longer available. Refresh and try again."
        }
    }

    var status: Int {
        switch self {
        case .unavailable: return 404
        case .limit: return 409
        case .notAllowed, .git: return 409
        }
    }
}

/// Every child tab, by ID, in `~/.cache/Cantrip/child-tabs.json`. Records stay after the child
/// is archived so the parent's card keeps working.
@MainActor
final class ChildTabStore: ObservableObject {
    static let shared = ChildTabStore()
    static let maximumRecords = 500

    @Published private(set) var records: [UUID: ChildTab] = [:]
    let url: URL

    init(url: URL? = nil) {
        self.url = url ?? CantripPaths.cache("child-tabs.json")
        if let data = try? Data(contentsOf: self.url),
           let list = try? JSONDecoder().decode([ChildTab].self, from: data) {
            // No gate outlives a relaunch: a "checks running" line left by one that quit is dropped.
            records = Dictionary(list.map { record in
                var record = record
                record.checksRunning = nil
                return (record.id, record)
            }, uniquingKeysWith: { $1 })
        }
    }

    func record(_ id: UUID) -> ChildTab? { records[id] }

    /// A child that still runs or waits on its merge (settled children are ordinary archived tabs).
    func isActiveChild(_ id: UUID) -> Bool { records[id].map { !$0.state.isSettled } ?? false }

    func children(of parentID: UUID) -> [ChildTab] {
        records.values.filter { $0.parentID == parentID }.sorted { $0.createdAt < $1.createdAt }
    }

    var running: [ChildTab] { records.values.filter(\.state.isRunning) }

    func upsert(_ record: ChildTab) {
        var record = record
        record.updatedAt = Date()
        records[record.id] = record
        save()
    }

    func remove(_ id: UUID) {
        records[id] = nil
        save()
    }

    private func save() {
        // Oldest settled records go first once the file grows.
        var list = records.values.sorted { $0.createdAt < $1.createdAt }
        while list.count > Self.maximumRecords, let index = list.firstIndex(where: \.state.isSettled) {
            records[list.remove(at: index).id] = nil
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(list).write(to: url, options: .atomic)
        } catch {
            Log.write("child-tabs: could not save records: \(error.localizedDescription)")
        }
    }
}

/// The git side of a child tab. Synchronous and thread-safe; callers keep it off the main actor
/// except for the quick reads used while forking.
enum ChildTabGit {
    static var git = "/usr/bin/git"
    static let branchPrefix = "cantrip/child/"
    static let lockReason = "Cantrip child tab"

    @discardableResult
    static func run(_ directory: String, _ arguments: [String], timeout: TimeInterval = 90) -> StorageUpkeep.Git.Result? {
        StorageUpkeep.Git.run(git, ["-C", directory] + arguments, timeout: timeout)
    }

    /// Resolved checkout metadata for a directory inside a git working tree.
    struct CheckoutInfo: Equatable {
        /// Top-level directory of the checkout containing `path` (for a linked worktree, this is
        /// the linked worktree itself; for a primary checkout or submodule, this equals `primaryRoot`).
        let worktreeRoot: String
        /// Primary repository checkout (whose `.git` is a directory) when `path` is inside a
        /// linked git worktree, or `worktreeRoot` when `--git-dir == --git-common-dir`.
        /// Nil when `path` is inside a linked worktree attached to a bare repository (no primary checkout).
        let primaryRoot: String?
        /// True when `worktreeRoot` is a linked git worktree (`--git-dir != --git-common-dir`).
        let isLinkedWorktree: Bool
    }

    /// File type bits from `lstat` (never follows symlinks).
    static func lstatFileType(_ path: String) -> mode_t? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st.st_mode & S_IFMT
    }

    /// Resolves the primary non-bare checkout directory from a repository's shared `--git-common-dir`.
    /// Returns nil for bare repositories or missing/symlinked/non-directory `.git` folders.
    static func primaryCheckout(fromCommonGitDir commonDir: String) -> String? {
        guard !commonDir.isEmpty else { return nil }
        let resolvedCommonPath = StorageUpkeep.resolved(commonDir)
        let resolvedCommon = URL(fileURLWithPath: resolvedCommonPath)
        guard resolvedCommon.lastPathComponent == ".git" else { return nil }
        let candidate = resolvedCommon.deletingLastPathComponent().path
        guard !candidate.isEmpty, candidate != "/" else { return nil }
        let candidateDotGit = (candidate as NSString).appendingPathComponent(".git")
        guard lstatFileType(candidateDotGit) == S_IFDIR else { return nil }
        guard StorageUpkeep.resolved(candidateDotGit) == resolvedCommonPath else { return nil }
        return candidate
    }

    /// Proves that `worktreeRoot` is a real Git-registered linked worktree of the primary checkout:
    /// 1. `<worktreeRoot>/.git` is a regular, non-symlink file.
    /// 2. `gitDir` is a direct child directory beneath `<primary>/.git/worktrees/`.
    /// 3. `<gitDir>/gitdir` is a regular file whose resolved path points back to `<worktreeRoot>/.git`.
    static func verifiedLinkedWorktreePrimary(
        worktreeRoot: String,
        gitDir: String,
        commonDir: String
    ) -> String? {
        let dotGit = (worktreeRoot as NSString).appendingPathComponent(".git")
        guard lstatFileType(dotGit) == S_IFREG else { return nil }
        guard let primary = primaryCheckout(fromCommonGitDir: commonDir) else { return nil }
        let resolvedCommonPath = StorageUpkeep.resolved(commonDir)
        let worktreesContainer = (resolvedCommonPath as NSString).appendingPathComponent("worktrees")
        guard lstatFileType(worktreesContainer) == S_IFDIR else { return nil }
        let resolvedWorktreesDir = StorageUpkeep.resolved(worktreesContainer)
        let resolvedGitDir = StorageUpkeep.resolved(gitDir)
        guard lstatFileType(resolvedGitDir) == S_IFDIR else { return nil }
        guard URL(fileURLWithPath: resolvedGitDir).deletingLastPathComponent().path == resolvedWorktreesDir else {
            return nil
        }
        let reverseGitDirFile = (resolvedGitDir as NSString).appendingPathComponent("gitdir")
        guard lstatFileType(reverseGitDirFile) == S_IFREG,
              let rawReverse = try? String(contentsOfFile: reverseGitDirFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawReverse.isEmpty else { return nil }
        let rawReversePath = rawReverse.hasPrefix("/")
            ? rawReverse
            : (resolvedGitDir as NSString).appendingPathComponent(rawReverse)
        guard StorageUpkeep.resolved(rawReversePath) == StorageUpkeep.resolved(dotGit) else { return nil }
        return primary
    }

    /// Pure-filesystem resolution of a linked git worktree's primary checkout from its `.git` file
    /// (`gitdir: <path>`), `<gitdir>/commondir`, and reverse `<gitdir>/gitdir` pointer. Never spawns
    /// `git`, so it is safe on directory scans and `@MainActor` callers. Returns nil when
    /// `directory/.git` is a directory, symlink, submodule, bare-repo worktree, or spoofed metadata.
    static func primaryCheckoutFromDotGitFile(at directory: String) -> String? {
        let dotGit = (directory as NSString).appendingPathComponent(".git")
        guard lstatFileType(dotGit) == S_IFREG else { return nil }
        guard let dotGitText = try? String(contentsOfFile: dotGit, encoding: .utf8),
              let gitdirLine = dotGitText.components(separatedBy: .newlines)
                .first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let rawGitDir = gitdirLine.dropFirst("gitdir:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawGitDir.isEmpty else { return nil }
        let resolvedDirectory = StorageUpkeep.resolved(directory)
        let rawGitDirPath = rawGitDir.hasPrefix("/")
            ? rawGitDir
            : (resolvedDirectory as NSString).appendingPathComponent(rawGitDir)
        let resolvedGitDir = StorageUpkeep.resolved(rawGitDirPath)
        let commonFile = (resolvedGitDir as NSString).appendingPathComponent("commondir")
        guard lstatFileType(commonFile) == S_IFREG,
              let rawCommon = try? String(contentsOfFile: commonFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCommon.isEmpty else { return nil }
        let rawCommonPath = rawCommon.hasPrefix("/")
            ? rawCommon
            : (resolvedGitDir as NSString).appendingPathComponent(rawCommon)
        return verifiedLinkedWorktreePrimary(
            worktreeRoot: directory,
            gitDir: resolvedGitDir,
            commonDir: rawCommonPath
        )
    }

    /// Proves that `worktreeRoot` (whose `.git` is a regular file with `--git-dir == --git-common-dir`)
    /// is a genuine Git submodule rather than a crafted `.git` file pointing at an unrelated repository:
    /// 1. `worktreeRoot` sits inside a superproject whose `<superGitDir>/modules/` contains `gitDir`.
    /// 2. `<gitDir>/config` is a regular file whose `core.worktree` resolves reciprocally to `worktreeRoot`.
    private static func verifiedSubmodule(worktreeRoot: String, gitDir: String) -> Bool {
        let resolvedWorktree = StorageUpkeep.resolved(worktreeRoot)
        let resolvedGitDir = StorageUpkeep.resolved(gitDir)
        guard lstatFileType(resolvedGitDir) == S_IFDIR else { return false }

        guard let superRes = run(worktreeRoot, ["rev-parse", "--path-format=absolute",
                                                "--show-superproject-working-tree"], timeout: 10),
              superRes.succeeded else { return false }
        let superproject = superRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !superproject.isEmpty else { return false }
        let resolvedSuper = StorageUpkeep.resolved(superproject)
        guard resolvedWorktree.hasPrefix(resolvedSuper + "/") else { return false }
        guard let superGitRes = run(superproject, ["rev-parse", "--path-format=absolute", "--git-dir"], timeout: 10),
              superGitRes.succeeded else { return false }
        let superGitDir = superGitRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !superGitDir.isEmpty else { return false }
        let superModulesDir = StorageUpkeep.resolved((superGitDir as NSString).appendingPathComponent("modules"))
        guard lstatFileType(superModulesDir) == S_IFDIR,
              resolvedGitDir.hasPrefix(superModulesDir + "/") else { return false }

        let configFile = (resolvedGitDir as NSString).appendingPathComponent("config")
        guard lstatFileType(configFile) == S_IFREG,
              let wtRes = StorageUpkeep.Git.run(git, ["config", "--file", configFile, "--get", "core.worktree"], timeout: 10),
              wtRes.succeeded else { return false }
        let rawCoreWorktree = wtRes.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawCoreWorktree.isEmpty else { return false }
        let coreWorktreePath = rawCoreWorktree.hasPrefix("/")
            ? rawCoreWorktree
            : (resolvedGitDir as NSString).appendingPathComponent(rawCoreWorktree)
        return StorageUpkeep.resolved(coreWorktreePath) == resolvedWorktree
    }

    /// Inspects `path` with a single `git rev-parse` call, distinguishing linked git worktrees
    /// (`--git-dir != --git-common-dir`) from primary checkouts and verified submodules.
    static func checkoutInfo(_ path: String) -> CheckoutInfo? {
        guard FileManager.default.fileExists(atPath: path),
              let result = run(path, ["rev-parse", "--path-format=absolute",
                                      "--show-toplevel", "--git-dir", "--git-common-dir"], timeout: 10),
              result.succeeded else { return nil }
        let lines = result.output.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 3 else { return nil }
        let worktreeTop = lines[0]
        let gitDir = lines[1]
        let commonDir = lines[2]
        guard !worktreeTop.isEmpty, !gitDir.isEmpty, !commonDir.isEmpty else { return nil }
        let resolvedPath = StorageUpkeep.resolved(path)
        let resolvedTop = StorageUpkeep.resolved(worktreeTop)
        guard resolvedPath == resolvedTop || resolvedPath.hasPrefix(resolvedTop + "/") else { return nil }
        let topDotGit = (worktreeTop as NSString).appendingPathComponent(".git")
        guard let dotGitType = lstatFileType(topDotGit),
              dotGitType == S_IFDIR || dotGitType == S_IFREG else { return nil }
        let resolvedGitDir = StorageUpkeep.resolved(gitDir)
        let resolvedCommonDir = StorageUpkeep.resolved(commonDir)
        if resolvedGitDir == resolvedCommonDir {
            if dotGitType == S_IFDIR {
                guard StorageUpkeep.resolved(topDotGit) == resolvedGitDir else { return nil }
                return CheckoutInfo(worktreeRoot: worktreeTop, primaryRoot: worktreeTop, isLinkedWorktree: false)
            }
            guard verifiedSubmodule(worktreeRoot: worktreeTop, gitDir: resolvedGitDir) else { return nil }
            return CheckoutInfo(worktreeRoot: worktreeTop, primaryRoot: worktreeTop, isLinkedWorktree: false)
        }
        return CheckoutInfo(
            worktreeRoot: worktreeTop,
            primaryRoot: verifiedLinkedWorktreePrimary(
                worktreeRoot: worktreeTop,
                gitDir: gitDir,
                commonDir: commonDir
            ),
            isLinkedWorktree: true
        )
    }

    /// The primary repository checkout containing `path`. Linked git worktrees (where `.git` is a
    /// regular file with `--git-dir != --git-common-dir`) resolve via `--git-common-dir` back to
    /// their primary checkout rather than returning the linked worktree itself.
    static func toplevel(_ path: String) -> String? {
        checkoutInfo(path)?.primaryRoot
    }

    static func currentBranch(_ repo: String) -> String? {
        guard let result = run(repo, ["symbolic-ref", "--quiet", "--short", "HEAD"], timeout: 10),
              result.succeeded, !result.output.isEmpty else { return nil }
        return result.output
    }

    static func head(_ repo: String) -> String? {
        guard let result = run(repo, ["rev-parse", "HEAD"], timeout: 10), result.succeeded,
              !result.output.isEmpty else { return nil }
        return result.output
    }

    static func branchExists(_ repo: String, _ branch: String) -> Bool {
        run(repo, ["show-ref", "--verify", "--quiet", "refs/heads/\(branch)"], timeout: 10)?.succeeded == true
    }

    /// Ephemeral Python bytecode paths (`*.pyc`, `*.pyo`, or a bare `__pycache__/` directory entry)
    /// ignored when untracked by child-tab dirty checks and auto-commits across any repository.
    /// Non-bytecode files inside `__pycache__/` (e.g. `__pycache__/notes.txt`) are NEVER ignored.
    static func isIgnoredBytecodePath(_ rawPath: String) -> Bool {
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasPrefix("./") { path.removeFirst(2) }
        let hadTrailingSlash = path.hasSuffix("/")
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.isEmpty else { return false }
        let components = path.split(separator: "/")
        guard let last = components.last else { return false }
        if last == "__pycache__" { return hadTrailingSlash }
        let lower = last.lowercased()
        return lower.hasSuffix(".pyc") || lower.hasSuffix(".pyo")
    }

    /// True strictly for Python bytecode filenames (`*.pyc`, `*.pyo`).
    static func isBytecodeFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".pyc") || lower.hasSuffix(".pyo")
    }

    struct PorcelainEntry: Equatable {
        let x: Character
        let y: Character
        let path: String
        let originalPath: String?

        var isUntracked: Bool { x == "?" && y == "?" }
        var isStaged: Bool { x != " " && x != "?" && x != "!" }
        var isUntrackedBytecode: Bool { isUntracked && ChildTabGit.isIgnoredBytecodePath(path) }
    }

    /// Parses `git status --porcelain -z -uall` losslessly (unquoted paths, expanded untracked dirs).
    /// Returns nil when git fails or times out so callers can fail closed.
    static func porcelainEntries(in worktree: String, timeout: TimeInterval = 30) -> [PorcelainEntry]? {
        guard FileManager.default.fileExists(atPath: worktree) else { return [] }
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["LC_ALL"] = "C"
        guard let result = try? ProcessRunner.run(
            git, ["-C", worktree, "status", "--porcelain", "-z", "-uall"],
            environment: environment, timeout: timeout
        ), !result.timedOut, result.succeeded else { return nil }
        let records = result.output.split(separator: 0x00, omittingEmptySubsequences: true)
        var entries: [PorcelainEntry] = []
        var i = 0
        while i < records.count {
            let text = String(decoding: records[i], as: UTF8.self)
            guard text.count >= 4 else { i += 1; continue }
            let idx0 = text.startIndex
            let idx1 = text.index(after: idx0)
            let x = text[idx0]
            let y = text[idx1]
            let path = String(text.dropFirst(3))
            let hasOrig = (x == "R" || x == "C" || y == "R" || y == "C")
            var orig: String? = nil
            if hasOrig, i + 1 < records.count {
                orig = String(decoding: records[i + 1], as: UTF8.self)
                i += 2
            } else {
                i += 1
            }
            entries.append(PorcelainEntry(x: x, y: y, path: path, originalPath: orig))
        }
        return entries
    }

    private static func chunked(_ items: [String], size: Int) -> [[String]] {
        guard !items.isEmpty else { return [] }
        var batches: [[String]] = []
        var start = 0
        while start < items.count {
            let end = min(items.count, start + size)
            batches.append(Array(items[start..<end]))
            start = end
        }
        return batches
    }

    /// Removes only untracked regular `*.pyc`/`*.pyo` files inside `worktree` using descriptor-relative
    /// `openat(O_NOFOLLOW)` + `fstatat(AT_SYMLINK_NOFOLLOW)` + `unlinkat` (eliminating symlink TOCTOU),
    /// plus any resulting empty `__pycache__` directories via `unlinkat(..., AT_REMOVEDIR)`.
    private static func removeUntrackedBytecode(in worktree: String) {
        guard let entries = porcelainEntries(in: worktree) else { return }
        let untrackedBytecode = entries.filter { $0.isUntrackedBytecode }.map(\.path)
        guard !untrackedBytecode.isEmpty else { return }

        let rootFD = open(worktree, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { return }
        defer { close(rootFD) }

        for rel in untrackedBytecode {
            guard !rel.isEmpty, !rel.hasPrefix("/") else { continue }
            let components = rel.split(separator: "/").map(String.init)
            guard !components.isEmpty,
                  !components.contains(".."),
                  !components.contains("."),
                  let leaf = components.last,
                  isBytecodeFileName(leaf) else { continue }

            // Walk intermediate directories strictly via O_NOFOLLOW so symlinks can never be traversed.
            var openedDirs: [(fd: Int32, name: String)] = []
            var currentFD = rootFD
            var walkOK = true
            for dirName in components.dropLast() {
                let nextFD = openat(currentFD, dirName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if nextFD < 0 {
                    walkOK = false
                    break
                }
                openedDirs.append((nextFD, dirName))
                currentFD = nextFD
            }
            defer {
                for entry in openedDirs.reversed() {
                    close(entry.fd)
                }
            }
            guard walkOK else { continue }

            var st = stat()
            if fstatat(currentFD, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0,
               (st.st_mode & S_IFMT) == S_IFREG {
                _ = unlinkat(currentFD, leaf, 0)
            }

            // Unwind opened non-symlink directories deepest-first and rmdir empty `__pycache__` dirs.
            for idx in stride(from: openedDirs.count - 1, through: 0, by: -1) {
                let dirName = openedDirs[idx].name
                guard dirName == "__pycache__" else { continue }
                let parentFD = idx == 0 ? rootFD : openedDirs[idx - 1].fd
                _ = unlinkat(parentFD, dirName, AT_REMOVEDIR)
            }
        }
    }

    /// Uncommitted paths (staged, unstaged and untracked), repo-relative, excluding untracked
    /// Python bytecode (`*.pyc`/`*.pyo`). Tracked diffs are never filtered.
    static func changedFiles(_ repo: String, limit: Int = 40) -> [String] {
        var paths: [String] = []
        if let result = run(repo, ["diff", "--name-only", "HEAD"], timeout: 15), result.succeeded {
            for line in result.output.split(separator: "\n") {
                let path = String(line)
                if !paths.contains(path) { paths.append(path) }
            }
        }
        if let result = run(repo, ["ls-files", "--others", "--exclude-standard"], timeout: 15), result.succeeded {
            for line in result.output.split(separator: "\n") {
                let path = String(line)
                if !isIgnoredBytecodePath(path), !paths.contains(path) {
                    paths.append(path)
                }
            }
        }
        return Array(paths.prefix(limit))
    }

    /// A short, safe branch name for `title`.
    static func branchName(title: String, id: UUID) -> String {
        let words = title.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        let slug = String(words).split(separator: " ").prefix(5).joined(separator: "-")
        return branchPrefix + (slug.isEmpty ? "task" : String(slug.prefix(40))) + "-" + id.uuidString.prefix(6).lowercased()
    }

    /// A branch on a remote, e.g. origin/master.
    struct RemoteBranch: Equatable {
        let remote: String
        let branch: String
        var name: String { "\(remote)/\(branch)" }
        var trackingRef: String { "refs/remotes/\(remote)/\(branch)" }
    }

    /// Per-repository setting (`git config cantrip.childTabs`): `remote` always starts children
    /// from the upstream branch and pushes them there; `local` always merges into the checkout.
    static let landingKey = "cantrip.childTabs"

    /// The commit `ref` names, or nil.
    static func commit(_ repo: String, _ ref: String) -> String? {
        guard let result = run(repo, ["rev-parse", "-q", "--verify", ref + "^{commit}"], timeout: 10), result.succeeded,
              !result.output.isEmpty else { return nil }
        return result.output
    }

    /// The tree object ID `ref` names, or nil.
    static func tree(_ repo: String, _ ref: String) -> String? {
        guard let result = run(repo, ["rev-parse", "-q", "--verify", ref + "^{tree}"], timeout: 10), result.succeeded,
              !result.output.isEmpty else { return nil }
        return result.output
    }

    static func isAncestor(_ repo: String, _ ancestor: String, of descendant: String) -> Bool {
        run(repo, ["merge-base", "--is-ancestor", ancestor, descendant], timeout: 30)?.succeeded == true
    }

    /// Patch-equivalent commits of `branch` against `onto` from `git cherry`: `inTarget` (`-`) and `missing` (`+`), oldest first.
    static func cherry(_ repo: String, onto: String, branch: String) -> (inTarget: [String], missing: [String])? {
        guard let result = run(repo, ["cherry", onto, branch], timeout: 60), result.succeeded else { return nil }
        var inTarget: [String] = []
        var missing: [String] = []
        for line in result.output.split(separator: "\n") {
            let text = String(line)
            if text.hasPrefix("- ") {
                inTarget.append(String(text.dropFirst(2)))
            } else if text.hasPrefix("+ ") {
                missing.append(String(text.dropFirst(2)))
            }
        }
        return (inTarget, missing)
    }

    /// Rebase-safe landed check: true when `branch` is an ancestor of `target`, or every commit in
    /// `target..branch` already has an equivalent patch on `target` (`git cherry` all `-`).
    static func isLanded(repo: String, branch: String, in target: String) -> Bool {
        if isAncestor(repo, branch, of: target) { return true }
        guard let parsed = cherry(repo, onto: target, branch: branch) else { return false }
        return !parsed.inTarget.isEmpty && parsed.missing.isEmpty
    }

    /// Commits of `branch` not yet present on `onto` (oldest first), skipping commits whose patches
    /// already landed via an earlier rebase (`git cherry` `+` lines).
    static func unlandedCommits(repo: String, onto: String, branch: String) -> [String] {
        if let parsed = cherry(repo, onto: onto, branch: branch), !parsed.missing.isEmpty || !parsed.inTarget.isEmpty {
            return parsed.missing
        }
        guard let result = run(repo, ["rev-list", "--reverse", "--no-merges", "\(onto)..\(branch)"], timeout: 30),
              result.succeeded else { return [] }
        return result.output.split(separator: "\n").map(String.init)
    }

    /// `branch`'s upstream on a remote (not a local one), from git's branch settings.
    static func upstream(_ repo: String, branch: String) -> RemoteBranch? {
        guard let result = run(repo, ["for-each-ref", "--format=%(upstream:remotename) %(upstream:remoteref)",
                                      "refs/heads/\(branch)"], timeout: 10), result.succeeded else { return nil }
        let fields = result.output.split(separator: " ").map(String.init)
        guard fields.count == 2, fields[0] != ".", fields[1].hasPrefix("refs/heads/") else { return nil }
        return RemoteBranch(remote: fields[0], branch: String(fields[1].dropFirst("refs/heads/".count)))
    }

    /// Updates `target`'s remote-tracking ref; the checkout, index and local branches stay as they are.
    /// Nil when it worked, else git's message.
    @discardableResult
    static func fetch(_ repo: String, _ target: RemoteBranch, timeout: TimeInterval = 120) -> String? {
        let refspec = "+refs/heads/\(target.branch):\(target.trackingRef)"
        guard let result = run(repo, ["fetch", "--quiet", "--no-tags", "--no-recurse-submodules", target.remote, refspec],
                               timeout: timeout) else { return "git fetch didn't finish" }
        return result.succeeded ? nil : String((result.error.isEmpty ? result.output : result.error).prefix(300))
    }

    /// Where a child of `repo` starts and lands: nil for the checkout's HEAD and a merge into it,
    /// or the checkout's upstream branch, which the child starts from and is pushed to. The
    /// upstream when `cantrip.childTabs` is `remote`, or (unset) when the checkout is behind it after
    /// a fetch: then the checkout isn't a current copy, and work merged there would start old and
    /// land where nothing ships from. `reason` says why, for the log.
    static func landing(_ repo: String) -> (target: RemoteBranch?, reason: String) {
        guard let branch = currentBranch(repo) else { return (nil, "the checkout isn't on a branch") }
        let setting = run(repo, ["config", "--get", landingKey], timeout: 10)?.output.lowercased() ?? ""
        if setting == "local" { return (nil, "\(landingKey) is local") }
        var target = upstream(repo, branch: branch)
        if target == nil, setting == "remote", run(repo, ["remote", "get-url", "origin"], timeout: 10)?.succeeded == true {
            target = RemoteBranch(remote: "origin", branch: branch)
        }
        guard let target else { return (nil, "\(branch) has no upstream") }
        // A child waits on this, so a slow network falls back to the last fetch.
        let fetchError = fetch(repo, target, timeout: 30)
        guard let tracking = commit(repo, target.trackingRef) else {
            return (nil, "\(target.name) isn't available (\(fetchError ?? "no such branch"))")
        }
        if setting == "remote" { return (target, "\(landingKey) is remote") }
        let behind = commitsAhead(repo: repo, base: "HEAD", branch: tracking)
        guard behind > 0 else { return (nil, "\(branch) is current with \(target.name)") }
        return (target, "\(branch) is \(behind) \(behind == 1 ? "commit" : "commits") behind \(target.name)")
    }

    /// Creates `branch` at the repository's HEAD (or at `target`'s fetched tip), checked out in a
    /// locked worktree at `path`.
    static func createWorktree(repo: String, branch: String, path: String,
                               from target: RemoteBranch? = nil) throws -> (baseCommit: String, baseBranch: String?) {
        let start = target.map { commit(repo, $0.trackingRef) } ?? head(repo)
        guard let base = start else {
            throw ChildTabError.git(target.map { "\($0.name) isn't available, so a child tab can't branch from it." }
                                    ?? "This repository has no commits yet, so a child tab can't branch from it.")
        }
        let baseBranch = target?.branch ?? currentBranch(repo)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        guard let added = run(repo, ["worktree", "add", "-b", branch, path, base], timeout: 180) else {
            throw ChildTabError.git("Git didn't finish creating the child tab's worktree.")
        }
        guard added.succeeded else { throw ChildTabError.git("Git couldn't create the worktree: \(added.error.prefix(300))") }
        // Storage cleanup never removes a locked worktree.
        run(repo, ["worktree", "lock", "--reason", lockReason, path], timeout: 15)
        // A commit message with an email address (a backend's co-author trailer) fails at commit time.
        switch GitCommitHooks.install(worktree: path) {
        case .installed(let hook): Log.write("child-tabs: installed the commit-msg privacy check at \(hook)")
        case .foreignHook(let hook): Log.write("child-tabs: \(hook) isn't Cantrip's, so the commit-msg privacy check isn't installed")
        case .failed(let reason): Log.write("child-tabs: couldn't install the commit-msg privacy check: \(reason)")
        case .current, .notApplicable: break
        }
        return (base, baseBranch)
    }

    /// Creates `branch` stacked on another child tab's branch tip (`fromBranch`), checked out in a
    /// locked worktree at `path`. `baseBranch` stays the repository's landing branch (e.g. `main`),
    /// while `baseCommit` is `fromBranch`'s current tip so diffs and file counts show only this child's work.
    static func createStackedWorktree(repo: String, branch: String, path: String,
                                      fromBranch lowerBranch: String,
                                      baseBranch: String?) throws -> (baseCommit: String, baseBranch: String?) {
        guard let lowerTip = commit(repo, "refs/heads/\(lowerBranch)") else {
            throw ChildTabError.git("Lower child branch \(lowerBranch) isn't available to stack on.")
        }
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        guard let added = run(repo, ["worktree", "add", "-b", branch, path, lowerTip], timeout: 180) else {
            throw ChildTabError.git("Git didn't finish creating the stacked child tab's worktree.")
        }
        guard added.succeeded else {
            throw ChildTabError.git("Git couldn't create the stacked worktree: \(added.error.prefix(300))")
        }
        run(repo, ["worktree", "lock", "--reason", lockReason, path], timeout: 15)
        switch GitCommitHooks.install(worktree: path) {
        case .installed(let hook): Log.write("child-tabs: installed the commit-msg privacy check at \(hook)")
        case .foreignHook(let hook): Log.write("child-tabs: \(hook) isn't Cantrip's, so the commit-msg privacy check isn't installed")
        case .failed(let reason): Log.write("child-tabs: couldn't install the commit-msg privacy check: \(reason)")
        case .current, .notApplicable: break
        }
        return (lowerTip, baseBranch ?? currentBranch(repo))
    }

    /// Unified diff of a child's committed changes relative to `base` (shows only the child's own edits).
    static func diff(repo: String, base: String, branch: String) -> String {
        guard let result = run(repo, ["--no-optional-locks", "diff", "--no-renames", "\(base)..\(branch)"], timeout: 60),
              result.succeeded else { return "" }
        return result.output
    }

    /// Unified diff of a child's committed and uncommitted tracked changes relative to `base`.
    static func workingDiff(worktree: String, base: String) -> String {
        guard let result = run(worktree, ["--no-optional-locks", "diff", "--no-renames", base], timeout: 60),
              result.succeeded else { return "" }
        return result.output
    }

    enum Leftovers: Equatable {
        case none, committed
        /// Uncommitted work is still there (signing prompt unanswered, a hook, a full disk…).
        case failed(String)
    }

    /// Whether the worktree has uncommitted changes (ignored files and untracked Python bytecode
    /// `*.pyc`/`*.pyo` don't count; tracked changes are never suppressed).
    static func isDirty(_ worktree: String) -> Bool {
        guard FileManager.default.fileExists(atPath: worktree) else { return false }
        guard let entries = porcelainEntries(in: worktree, timeout: 30) else { return true }
        return entries.contains { !$0.isUntrackedBytecode }
    }

    /// Commits whatever the child left uncommitted in its worktree, excluding untracked Python
    /// bytecode (`*.pyc`, `*.pyo`) and newly staged bytecode not tracked in `HEAD`.
    @discardableResult
    static func commitLeftovers(worktree: String, title: String) -> Leftovers {
        guard FileManager.default.fileExists(atPath: worktree) else { return .none }
        guard let entries = porcelainEntries(in: worktree, timeout: 30) else {
            return .failed("git status didn't finish")
        }
        let hasHead = head(worktree) != nil
        // Unstage only newly-added (untracked in HEAD) .pyc/.pyo files; never discard tracked edits.
        let newlyStagedBytecode = entries.filter { entry in
            entry.x == "A" && isBytecodeFileName((entry.path as NSString).lastPathComponent)
                && (!hasHead || run(worktree, ["cat-file", "-e", "HEAD:\(entry.path)"], timeout: 10)?.succeeded != true)
        }.map(\.path)
        if !newlyStagedBytecode.isEmpty {
            for batch in chunked(newlyStagedBytecode, size: 200) {
                let args = hasHead
                    ? ["--literal-pathspecs", "reset", "-q", "HEAD", "--"] + batch
                    : ["--literal-pathspecs", "rm", "--cached", "-q", "--"] + batch
                guard let reset = run(worktree, args, timeout: 60), reset.succeeded else {
                    return .failed("git reset didn't finish")
                }
            }
        }
        let unstagedSet = Set(newlyStagedBytecode)
        let relevant = entries.filter { !$0.isUntrackedBytecode && !unstagedSet.contains($0.path) }
        guard !relevant.isEmpty else { return .none }

        let toStage = relevant.filter { $0.y != " " }.map(\.path)
        for batch in chunked(toStage, size: 200) {
            guard let added = run(worktree, ["--literal-pathspecs", "add", "-A", "--"] + batch, timeout: 60),
                  added.succeeded else {
                return .failed("git add didn't finish")
            }
        }
        guard let staged = stagedFiles(worktree), !staged.isEmpty else {
            return isDirty(worktree) ? .failed("nothing was staged to commit") : .none
        }
        let message = ["commit", "--no-verify", "-q", "-m", title, "-m", "Child tab work, committed by Cantrip."]
        var result = run(worktree, message, timeout: 60)
        if result?.succeeded != true {
            // A repository without an identity still gets the commit.
            result = run(worktree, ["-c", "user.name=Cantrip", "-c", "user.email=cantrip@localhost"] + message, timeout: 60)
        }
        if result?.succeeded == true, !isDirty(worktree) { return .committed }
        let reason = result.map { ($0.error.isEmpty ? $0.output : $0.error).trimmingCharacters(in: .whitespacesAndNewlines) }
        return .failed(String((reason?.isEmpty == false ? reason! : "git commit didn't finish").prefix(200)))
    }

    /// A merge, rebase, cherry-pick or revert someone left unfinished in `repo`'s checkout.
    static func operationInProgress(_ repo: String) -> String? {
        let markers: [(String, String)] = [("MERGE_HEAD", "a merge"), ("CHERRY_PICK_HEAD", "a cherry-pick"),
                                           ("REVERT_HEAD", "a revert"), ("rebase-merge", "a rebase"),
                                           ("rebase-apply", "a rebase")]
        for (marker, name) in markers {
            guard let path = run(repo, ["rev-parse", "--git-path", marker], timeout: 10)?.output, !path.isEmpty else { continue }
            let absolute = path.hasPrefix("/") ? path : (repo as NSString).appendingPathComponent(path)
            if FileManager.default.fileExists(atPath: absolute) { return name }
        }
        return nil
    }

    static func commitsAhead(repo: String, base: String, branch: String) -> Int {
        Int(run(repo, ["rev-list", "--count", "\(base)..\(branch)"], timeout: 30)?.output ?? "") ?? 0
    }

    static func numstat(repo: String, base: String, branch: String) -> [ChildTab.FileChange] {
        guard let result = run(repo, ["diff", "--numstat", "\(base)...\(branch)"], timeout: 60), result.succeeded else { return [] }
        return result.output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { return nil }
            return .init(path: String(fields[2]), added: Int(fields[0]) ?? 0, removed: Int(fields[1]) ?? 0)
        }
    }

    static let progressCommitLimit = 20

    /// A child's work so far in its own `worktree`, against `base`. Read-only: no command takes
    /// the worktree's optional locks or rewrites its index.
    static func progress(worktree: String, base: String) -> ChildTabProgress? {
        func read(_ arguments: [String]) -> String? {
            guard let result = run(worktree, ["--no-optional-locks"] + arguments, timeout: 30), result.succeeded else { return nil }
            return result.output
        }
        guard FileManager.default.fileExists(atPath: worktree), let head = read(["rev-parse", "HEAD"]) else { return nil }
        var progress = ChildTabProgress(head: head)
        progress.files = (read(["diff", "--numstat", "--no-renames", base]) ?? "").split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { return nil }
            return .init(path: String(fields[2]), added: Int(fields[0]) ?? 0, removed: Int(fields[1]) ?? 0)
        }
        progress.untracked = (read(["ls-files", "--others", "--exclude-standard"]) ?? "")
            .split(separator: "\n")
            .map(String.init)
            .filter { !isIgnoredBytecodePath($0) }
        progress.commitCount = Int(read(["rev-list", "--count", "\(base)..HEAD"]) ?? "") ?? 0
        if progress.commitCount > 0 {
            progress.commits = (read(["log", "--reverse", "--no-merges", "-n", "\(progressCommitLimit)", "--format=%h %s", "\(base)..HEAD"]) ?? "")
                .split(separator: "\n").map { String($0.prefix(100)) }
        }
        return progress
    }

    /// Paths the parent's checkout changed since `base`: uncommitted and untracked (excluding
    /// untracked Python bytecode), plus (with `committed`) what it committed since then, its
    /// merged siblings included. Tracked diffs are never suppressed. Read-only.
    static func changedSince(repo: String, base: String, committed: Bool) -> Set<String> {
        var paths = Set<String>()
        var trackedCommands = [["diff", "--name-only", "--no-renames", "HEAD"]]
        if committed { trackedCommands.append(["diff", "--name-only", "--no-renames", base, "HEAD"]) }
        for arguments in trackedCommands {
            guard let result = run(repo, ["--no-optional-locks"] + arguments, timeout: 30), result.succeeded else { continue }
            for line in result.output.split(separator: "\n") { paths.insert(String(line)) }
        }
        if let result = run(repo, ["--no-optional-locks", "ls-files", "--others", "--exclude-standard"], timeout: 30),
           result.succeeded {
            for line in result.output.split(separator: "\n") {
                let path = String(line)
                if !isIgnoredBytecodePath(path) { paths.insert(path) }
            }
        }
        return paths
    }

    /// Paths staged in the index (differing from HEAD).
    static func stagedFiles(_ repo: String) -> [String]? {
        guard let result = run(repo, ["diff", "--cached", "--name-only", "--no-renames"], timeout: 30), result.succeeded else { return nil }
        return result.output.split(separator: "\n").map(String.init)
    }

    /// Whether a git command holds the checkout's index (`index.lock`).
    static func indexLocked(_ repo: String) -> Bool {
        guard let path = run(repo, ["rev-parse", "--git-path", "index.lock"], timeout: 10)?.output, !path.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: path.hasPrefix("/") ? path : (repo as NSString).appendingPathComponent(path))
    }

    /// What a merge-tree of HEAD and `branch` gives: the merged tree, or the conflicted paths.
    enum MergeTree: Equatable {
        case clean(tree: String)
        case conflict(files: [String])
        case failed(String)
    }

    static func mergeTree(repo: String, branch: String) -> MergeTree {
        guard let result = run(repo, ["merge-tree", "--write-tree", "--name-only", "HEAD", branch], timeout: 120) else {
            return .failed("Git didn't finish checking the merge.")
        }
        let lines = result.output.components(separatedBy: "\n")
        if result.succeeded, let tree = lines.first, !tree.isEmpty { return .clean(tree: tree) }
        guard result.status == 1 else { return .failed(result.error.isEmpty ? result.output : result.error) }
        return .conflict(files: Array(lines.dropFirst().prefix { !$0.isEmpty }))
    }

    /// Paths that differ between `from` and `to` (commits or trees), renames as both paths.
    static func changedPaths(_ repo: String, from: String, to: String) -> [String]? {
        guard let result = run(repo, ["diff-tree", "-r", "--name-only", "--no-renames", from, to], timeout: 60),
              result.succeeded else { return nil }
        return result.output.split(separator: "\n").map(String.init)
    }

    /// `base..branch`'s commits as "abc1234 Subject", oldest first.
    static func commitLines(_ repo: String, base: String, branch: String, limit: Int) -> [String] {
        guard let result = run(repo, ["log", "--reverse", "--no-merges", "--format=%h %s", "\(base)..\(branch)"], timeout: 30),
              result.succeeded else { return [] }
        let lines = result.output.split(separator: "\n").map { String($0.prefix(100)) }
        return lines.count > limit ? Array(lines.prefix(limit - 1)) + ["… and \(lines.count - limit + 1) more"] : lines
    }

    /// The checkout's HEAD, the branch's tip, and its uncommitted and staged paths: what a held
    /// merge depends on, so it's checked again only once one of them changes.
    static func checkoutSignature(_ repo: String, branch: String) -> String? {
        guard let head = head(repo), let tip = commit(repo, branch), let staged = stagedFiles(repo) else { return nil }
        let dirty = changedFiles(repo, limit: 100_000)
        return ([head, tip, "staged"] + staged + ["changed"] + dirty.sorted()).joined(separator: "\n")
    }

    static func isMerged(repo: String, branch: String) -> Bool {
        run(repo, ["merge-base", "--is-ancestor", branch, "HEAD"], timeout: 30)?.succeeded == true
    }

    enum MergeCheck: Equatable {
        case clean
        case conflict(files: [String], excerpt: String?)
        case failed(String)
    }

    /// Whether `branch` merges into HEAD cleanly, without touching the checkout (`merge-tree`).
    static func checkMerge(repo: String, branch: String, parentLabel: String = "parent") -> MergeCheck {
        guard let result = run(repo, ["merge-tree", "--write-tree", "--name-only", "HEAD", branch], timeout: 120) else {
            return .failed("Git didn't finish checking the merge.")
        }
        if result.succeeded { return .clean }
        guard result.status == 1 else { return .failed(result.error.isEmpty ? result.output : result.error) }
        // Tree ID, the conflicted paths, a blank line, then git's messages.
        let lines = result.output.components(separatedBy: "\n")
        let tree = lines.first ?? ""
        let files = Array(lines.dropFirst().prefix { !$0.isEmpty })
        let excerpt = files.first.flatMap { file in
            run(repo, ["cat-file", "-p", "\(tree):\(file)"], timeout: 30).flatMap { $0.succeeded ? $0.output : nil }
                .flatMap { conflictExcerpt($0, parentLabel: parentLabel) }
        }
        return .conflict(files: files, excerpt: excerpt)
    }

    /// The first conflict in `text`, as a few lines: context, the parent's side (labeled with its
    /// branch), the child's side.
    static func conflictExcerpt(_ text: String, parentLabel: String = "parent") -> String? {
        let lines = text.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.hasPrefix("<<<<<<<") }) else { return nil }
        let label = String(parentLabel.prefix(16))
        let width = max(label.count, "child".count)
        func pad(_ text: String) -> String { text + String(repeating: " ", count: width - text.count) }
        var out = lines[max(0, start - 1)..<start].map {
            String(repeating: " ", count: width + 3) + $0.trimmingCharacters(in: .whitespaces)
        }
        var side = "parent"
        var shown = 0
        for line in lines[(start + 1)...] {
            if line.hasPrefix(">>>>>>>") { break }
            if line.hasPrefix("|||||||") { side = "base"; continue }
            if line.hasPrefix("=======") { side = "child"; continue }
            guard side != "base" else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            out.append(pad(side == "parent" ? label : "child") + " + " + String(trimmed.prefix(110)))
            shown += 1
            if shown >= 8 { out.append("…"); break }
        }
        return out.joined(separator: "\n")
    }

    enum MergeOutcome: Equatable {
        case merged(commit: String)
        /// Uncommitted changes in the parent's checkout overlap the merge.
        case blockedByLocalChanges(String)
        /// Someone's merge, rebase or the like is unfinished in the checkout; it's left alone.
        case busy(String)
        case conflict
        case failed(String)
    }

    /// `git merge --no-ff` into the checkout; a half-done merge of its own is aborted. It never
    /// starts while another merge, rebase, cherry-pick or revert is unfinished there.
    static func merge(repo: String, branch: String, message: String, option: String? = nil) -> MergeOutcome {
        if let operation = operationInProgress(repo) { return .busy(operation) }
        var arguments = ["merge", "--no-ff", "--no-edit", "-m", message]
        if let option { arguments += ["-X", option] }
        arguments.append(branch)
        guard var result = run(repo, arguments, timeout: 300) else { return .failed("Git didn't finish the merge.") }
        var text = result.error + "\n" + result.output
        func abortIfMerging() {
            if run(repo, ["rev-parse", "-q", "--verify", "MERGE_HEAD"], timeout: 10)?.succeeded == true {
                run(repo, ["merge", "--abort"], timeout: 60)
            }
        }
        if !result.succeeded, text.contains("Please tell me who you are") || text.contains("auto-detect email") {
            // A repository without an identity still gets the merge commit.
            abortIfMerging()
            guard let retried = run(repo, ["-c", "user.name=Cantrip", "-c", "user.email=cantrip@localhost"] + arguments,
                                    timeout: 300) else { return .failed("Git didn't finish the merge.") }
            result = retried
            text = result.error + "\n" + result.output
        }
        if result.succeeded, let commit = head(repo) { return .merged(commit: commit) }
        abortIfMerging()
        if text.contains("would be overwritten") || text.contains("Please commit your changes or stash them") {
            return .blockedByLocalChanges(text)
        }
        if text.contains("CONFLICT") { return .conflict }
        return .failed(String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
    }

    /// The files git named as blocking a merge ("…would be overwritten by merge:" then one per
    /// tab-indented line).
    static func blockingFiles(_ text: String) -> [String] {
        var files: [String] = []
        for line in text.components(separatedBy: "\n") where line.hasPrefix("\t") {
            let path = line.trimmingCharacters(in: .whitespaces)
            if !path.isEmpty, !files.contains(path) { files.append(path) }
        }
        return files
    }

    enum RebaseOutcome: Equatable {
        case rebased
        case conflict(files: [String], excerpt: String?)
        case failed(String)
    }

    /// Rebases the branch checked out in `worktree` (a child's own) onto `onto`. A conflict is
    /// read, then the rebase is aborted, so the worktree is as it was. `option` as for `merge`:
    /// in a rebase, `ours` is `onto`'s side (the parent's) and `theirs` the child's commits.
    static func rebase(worktree: String, onto: String, option: String? = nil, parentLabel: String) -> RebaseOutcome {
        var arguments = ["rebase", "--no-autostash", "--no-update-refs"]
        if let option { arguments += ["-X", option] }
        arguments.append(onto)
        func abortIfRebasing() {
            if operationInProgress(worktree) == "a rebase" { run(worktree, ["rebase", "--abort"], timeout: 60) }
        }
        guard var result = run(worktree, arguments, timeout: 300) else {
            abortIfRebasing()
            return .failed("Git didn't finish the rebase.")
        }
        var text = result.error + "\n" + result.output
        if !result.succeeded, text.contains("Please tell me who you are") || text.contains("auto-detect email") {
            abortIfRebasing()
            guard let retried = run(worktree, ["-c", "user.name=Cantrip", "-c", "user.email=cantrip@localhost"] + arguments,
                                    timeout: 300) else {
                abortIfRebasing()
                return .failed("Git didn't finish the rebase.")
            }
            result = retried
            text = result.error + "\n" + result.output
        }
        if result.succeeded { return .rebased }
        defer { abortIfRebasing() }
        if operationInProgress(worktree) == "a rebase",
           let unmerged = run(worktree, ["diff", "--name-only", "--diff-filter=U"], timeout: 30), unmerged.succeeded,
           !unmerged.output.isEmpty {
            let files = unmerged.output.split(separator: "\n").map(String.init)
            let excerpt = files.first.flatMap { try? String(contentsOfFile: (worktree as NSString).appendingPathComponent($0), encoding: .utf8) }
                .flatMap { conflictExcerpt($0, parentLabel: parentLabel) }
            return .conflict(files: files, excerpt: excerpt)
        }
        return .failed(String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300)))
    }

    enum PushOutcome: Equatable {
        case pushed
        /// Not a fast-forward: the remote branch moved since the fetch.
        case rejected(String)
        case failed(String)
    }

    /// Pushes `branch` to `target` as a fast-forward; never forced.
    static func push(worktree: String, branch: String, to target: RemoteBranch) -> PushOutcome {
        pushCommit(worktree: worktree, commit: "refs/heads/\(branch)", to: target)
    }

    /// Pushes `commit` (a ref or commit SHA) to `target` as a fast-forward; never forced.
    static func pushCommit(worktree: String, commit: String, to target: RemoteBranch) -> PushOutcome {
        let refspec = "\(commit):refs/heads/\(target.branch)"
        guard let result = run(worktree, ["push", "--porcelain", target.remote, refspec], timeout: 300) else {
            return .failed("git push didn't finish")
        }
        if result.succeeded { return .pushed }
        let text = (result.error + "\n" + result.output).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("[remote rejected]"),
           text.contains("[rejected]") || text.contains("non-fast-forward") || text.contains("fetch first") {
            return .rejected(String(text.prefix(300)))
        }
        return .failed(String(text.prefix(300)))
    }

    /// Whether `worktree` is clean and has initialized submodules that keep nothing of their own:
    /// no commit checked out, on a branch or stashed that their remotes don't have.
    static func submodulesKeepNothing(_ worktree: String) -> Bool {
        guard let status = run(worktree, ["submodule", "status", "--recursive"], timeout: 30), status.succeeded,
              status.output.split(separator: "\n").contains(where: { !$0.hasPrefix("-") }),
              !isDirty(worktree),
              let own = run(worktree, ["submodule", "foreach", "--quiet", "--recursive",
                                       "git rev-list --max-count=1 HEAD --branches --not --remotes; git stash list"],
                            timeout: 60), own.succeeded else { return false }
        return own.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Removes the worktree and the branch. Without `force` (Discard), a worktree with uncommitted
    /// changes stays, locked, with its branch; false then. `landed`: the branch is on its remote
    /// branch (pushed), so it's deleted though the parent's checkout doesn't contain it.
    @discardableResult
    static func cleanup(repo: String, worktree: String?, branch: String?, force: Bool, landed: Bool = false) -> Bool {
        if let worktree, FileManager.default.fileExists(atPath: worktree) {
            if !force, isDirty(worktree) { return false }
            LSPManager.shared.workspaceClosed(worktree)
            if !force { removeUntrackedBytecode(in: worktree) }
            run(repo, ["worktree", "unlock", worktree], timeout: 15)
            if run(repo, ["worktree", "remove", worktree], timeout: 120)?.succeeded != true {
                // Git won't remove a worktree with initialized submodules without --force, however clean.
                let forced = (force || submodulesKeepNothing(worktree))
                    && run(repo, ["worktree", "remove", "--force", worktree], timeout: 120)?.succeeded == true
                guard forced || force else {
                    run(repo, ["worktree", "lock", "--reason", lockReason, worktree], timeout: 15)
                    return false
                }
            }
        }
        if worktree != nil { run(repo, ["worktree", "prune"], timeout: 30) }
        if let branch, branch.hasPrefix(branchPrefix) {
            run(repo, ["branch", force || landed ? "-D" : "-d", branch], timeout: 30)
        }
        return true
    }
}

/// Auto-fork (Phase 3): whether a queued message the planner rated independent starts in a child
/// tab on its own. The planner's judgment is checked against what is known for sure: the message's
/// likely files must not be ones the parent has uncommitted or just edited, and there must be a
/// repository for the child's own branch. One that only reads or plans needs neither. One whose
/// files a running child tab expects to change follows that child instead, in its queue.
enum ChildTabAutoFork {
    enum Verdict: Equatable {
        case fork
        /// It runs after a running child tab, queued there; the reason is logged.
        case follow(UUID, String)
        /// It stays queued; the reason replaces the plan chip's text.
        case stay(String)
    }

    struct RunningChild: Equatable {
        let id: UUID
        let title: String
        let touches: [String]
    }

    static let unclearFiles = "Independent; its files are unclear, so it waits for Run in Child Tab"

    static func verdict(touches: [String], readOnly: Bool = false, hasRepository: Bool, changedFiles: [String],
                        activity: [String], children: [RunningChild] = [],
                        parentWorking: Bool = true) -> Verdict {
        // Reviews, audits and plans change nothing, so nothing can overlap.
        if readOnly { return .fork }
        guard hasRepository else { return .stay("Independent; outside a repository it waits for Run in Child Tab") }
        let wanted = touches.compactMap { touch -> (shown: String, key: String)? in
            let key = normalized(touch)
            return key.isEmpty ? nil : (touch, key)
        }
        if wanted.isEmpty {
            guard !parentWorking, changedFiles.isEmpty else { return .stay(unclearFiles) }
            return .fork
        }
        let changed = changedFiles.map(normalized)
        if let hit = wanted.first(where: { touch in
            changed.contains { overlaps(touch.key, $0) } || activity.contains { mentions($0, touch.key) }
        }) {
            return .stay("Runs after the current task: it also changes \(display(hit.shown))")
        }
        for child in children {
            let theirs = child.touches.map(normalized).filter { !$0.isEmpty }
            if let hit = wanted.first(where: { touch in theirs.contains { overlaps(touch.key, $0) } }) {
                return .follow(child.id, "Follows child tab “\(child.title)”: it's changing \(display(hit.shown))")
            }
        }
        return .fork
    }

    /// A brief that asks for a plan, proposal or audit before any change ("Plan first. Build after
    /// the user approves.", "Audit only, no implementation").
    static func isPlanOnly(_ text: String) -> Bool {
        text.range(of: #"\bplan first\b|\bplan only\b|\baudit only\b|\bno implementation\b|\bbuild (it )?after (the user|you|they|\w+) approves?\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let notFileExtensions: Set<String> = ["com", "net", "org", "io", "ai", "co", "me", "us", "dev",
                                                         "gov", "edu", "local", "app"]

    /// Files and folders a request names (`Sources/Cantrip/Foo.swift`, `windows/src/`), relative to
    /// `root` when they're inside it. With a `root`, a path with folders counts only when its first
    /// folder is there, so "allow/ask/deny" or another project's paths don't. Paths elsewhere, URLs
    /// and host names are left out, and so are Markdown files: briefs name READMEs and checklists
    /// to keep current, which nearly every change edits in separate sections (the plan's own
    /// touches still count).
    static func mentionedPaths(in text: String, root: String? = nil) -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let pattern = #"(?<![\w@:/.-])[~/]?[\w.-]+(?:/[\w.*-]+)*/?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var paths: [String] = []
        let range = NSRange(text.startIndex..., in: text)
        for match in regex.matches(in: text, range: range) {
            guard let tokenRange = Range(match.range, in: text) else { continue }
            var token = String(text[tokenRange]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
            // Part of a URL.
            if text[tokenRange.upperBound...].hasPrefix("://") { continue }
            if token.hasPrefix("~/") { token = home + token.dropFirst(1) }
            if token.hasPrefix("/") {
                guard let root, token.hasPrefix(root + "/") else { continue }
                token.removeFirst(root.count + 1)
            }
            let parts = token.split(separator: "/")
            let name = (token as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension.lowercased()
            let base = (name as NSString).deletingPathExtension
            let isFile = !ext.isEmpty && ext.count <= 6 && ext.first?.isLetter == true && base.count >= 2
                && !notFileExtensions.contains(ext) && ext != "md"
            let isFolder = ext.isEmpty && token.count > 3 && (token.hasSuffix("/") || (root != nil && parts.count >= 2))
            guard isFile || isFolder, !paths.contains(token) else { continue }
            if let root, parts.count >= 2 || isFolder, let first = parts.first,
               !FileManager.default.fileExists(atPath: (root as NSString).appendingPathComponent(String(first))) {
                continue
            }
            paths.append(token)
        }
        return Array(paths.prefix(8))
    }

    static func normalized(_ path: String) -> String {
        var path = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The same file or folder: equal, one a path suffix of the other, one inside the other, or the
    /// same file name.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b || a.hasSuffix("/" + b) || b.hasSuffix("/" + a) || a.hasPrefix(b + "/") || b.hasPrefix(a + "/") {
            return true
        }
        let nameA = (a as NSString).lastPathComponent, nameB = (b as NSString).lastPathComponent
        return isFileName(nameA) && nameA == nameB
    }

    /// An edited path or a command from the parent's current work names the file.
    static func mentions(_ text: String, _ touch: String) -> Bool {
        let text = normalized(text)
        if !text.contains(" ") { return overlaps(text, touch) }
        let name = (touch as NSString).lastPathComponent
        return isFileName(name) && name.count >= 5 && text.contains(name)
    }

    private static func isFileName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return !ext.isEmpty && ext.count <= 6
    }

    private static func display(_ touch: String) -> String {
        var touch = touch.trimmingCharacters(in: .whitespacesAndNewlines)
        while touch.hasSuffix("/") { touch.removeLast() }
        let name = (touch as NSString).lastPathComponent
        return name.isEmpty ? touch : name
    }
}
