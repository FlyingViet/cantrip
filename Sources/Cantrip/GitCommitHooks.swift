import Foundation

/// Installs the fail-fast commit-message check (`Scripts/git-hooks/commit-msg`) for repositories
/// that carry it, so a commit with an email address (a backend's co-author trailer) fails when it's
/// made instead of at merge time (`CommitAttribution`). The hook goes into the repository's hooks
/// folder (`core.hooksPath` when set), shared by every worktree; each worktree runs its own copy of
/// the rule. A commit-msg hook that Cantrip didn't write is left alone.
enum GitCommitHooks {
    static let ruleScript = "Scripts/git-hooks/commit-msg"
    static let marker = "# cantrip-managed commit-msg"

    /// The hook file: runs the worktree's own rule when it has one, else lets the commit through.
    static let wrapper = """
    #!/bin/sh
    \(marker) (GitCommitHooks): rejects email addresses in commit messages, like the privacy scan.
    root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    rule="$root/\(ruleScript)"
    [ -x "$rule" ] || exit 0
    exec "$rule" "$@"

    """

    enum Outcome: Equatable {
        case installed(String), current(String), foreignHook(String), notApplicable, failed(String)
    }

    /// Installs (or refreshes) the commit-msg hook for the repository `worktree` belongs to.
    @discardableResult
    static func install(worktree: String, git: String = ChildTabGit.git) -> Outcome {
        guard FileManager.default.isExecutableFile(atPath: (worktree as NSString).appendingPathComponent(ruleScript)) else {
            return .notApplicable
        }
        guard let result = StorageUpkeep.Git.run(git, ["-C", worktree, "rev-parse", "--path-format=absolute", "--git-path", "hooks"], timeout: 10),
              result.succeeded, !result.output.isEmpty else {
            return .failed("git couldn't name the hooks folder")
        }
        let hooks = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (hooks as NSString).appendingPathComponent("commit-msg")
        if let existing = try? String(contentsOfFile: target, encoding: .utf8) {
            guard existing.contains(marker) else { return .foreignHook(target) }
            if existing == wrapper { return .current(target) }
        }
        do {
            try FileManager.default.createDirectory(atPath: hooks, withIntermediateDirectories: true)
            try Data(wrapper.utf8).write(to: URL(fileURLWithPath: target), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target)
        } catch {
            return .failed(error.localizedDescription)
        }
        return .installed(target)
    }
}
