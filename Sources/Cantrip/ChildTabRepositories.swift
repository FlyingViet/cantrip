import Foundation

/// Repositories the planner can name, and the one a tab's recent commands worked in.
enum ChildTabRepositories {
    private struct Snapshot {
        let date: Date
        /// Primary repository checkouts (`.git` is a directory) directly under the scan roots.
        let primaryPaths: [String]
        /// Linked git worktrees (`.git` is a regular file) directly under the scan roots, mapped to
        /// their resolved primary checkout path.
        let linkedWorktreeAliases: [String: String]
        /// Canonical symlink-resolved path -> preferred primary checkout path.
        let canonicalToPrimary: [String: String]
    }

    private static let lock = NSLock()
    private static var cache: Snapshot?
    private static var customScanRoots: [URL]?

    private static func defaultScanRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Coding", "Projects"].map { home.appendingPathComponent($0, isDirectory: true) }
    }

    private static func canonicalPath(_ path: String) -> String {
        StorageUpkeep.resolved(path)
    }

    /// Overrides the scan roots (default: `~/Coding` and `~/Projects`) and clears the cache.
    /// Pass `nil` to restore the default scan roots.
    static func setScanRootsForTesting(_ roots: [URL]?) {
        lock.withLock {
            customScanRoots = roots
            cache = nil
        }
    }

    private static func snapshot() -> Snapshot {
        let (cached, configuredRoots) = lock.withLock { (cache, customScanRoots) }
        if let cached, Date().timeIntervalSince(cached.date) < 600 { return cached }
        let fm = FileManager.default
        let roots = configuredRoots ?? defaultScanRoots()
        var primaryPaths: [String] = []
        var canonicalToPrimary: [String: String] = [:]
        var linkedCandidates: [String] = []

        for folder in roots {
            let names = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names.sorted() where !name.hasPrefix(".") {
                let path = folder.appendingPathComponent(name).path
                guard let dotGitType = ChildTabGit.lstatFileType(path + "/.git") else { continue }
                if dotGitType == S_IFDIR {
                    primaryPaths.append(path)
                    let canonical = canonicalPath(path)
                    if canonicalToPrimary[canonical] == nil {
                        canonicalToPrimary[canonical] = path
                    }
                } else if dotGitType == S_IFREG {
                    // A regular `.git` file marks a linked worktree (or detached gitdir), never a
                    // standalone primary repository root; symlinked `.git` entries are ignored.
                    linkedCandidates.append(path)
                }
            }
        }

        var linkedWorktreeAliases: [String: String] = [:]
        for worktreePath in linkedCandidates {
            guard let primary = ChildTabGit.primaryCheckoutFromDotGitFile(at: worktreePath),
                  let recognizedPrimary = canonicalToPrimary[canonicalPath(primary)] else { continue }
            linkedWorktreeAliases[worktreePath] = recognizedPrimary
        }

        let built = Snapshot(
            date: Date(),
            primaryPaths: primaryPaths,
            linkedWorktreeAliases: linkedWorktreeAliases,
            canonicalToPrimary: canonicalToPrimary
        )
        lock.withLock {
            if customScanRoots == configuredRoots {
                cache = built
            }
        }
        return built
    }

    /// Primary git repositories directly inside ~/Coding and ~/Projects (linked git worktrees where
    /// `.git` is a regular file are excluded).
    static func all() -> [String] { snapshot().primaryPaths }

    static func invalidate() { lock.withLock { cache = nil } }

    static func names() -> [String] { all().map { ($0 as NSString).lastPathComponent } }

    static func path(named name: String) -> String? {
        let wanted = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return nil }
        let snap = snapshot()
        if let primary = snap.primaryPaths.first(where: { ($0 as NSString).lastPathComponent.lowercased() == wanted }) {
            return primary
        }
        // If a caller names a linked worktree folder directly, map it back to its primary checkout.
        return snap.linkedWorktreeAliases.keys.sorted()
            .first(where: { ($0 as NSString).lastPathComponent.lowercased() == wanted })
            .flatMap { snap.linkedWorktreeAliases[$0] }
    }

    /// The repository the tab's recent commands and edits used most.
    @MainActor
    static func recentRepository(in session: ChatSession) -> String? {
        repository(mentionedIn: recentActivityTexts(in: session))
    }

    /// The commands and edited paths of the tab's recent replies.
    @MainActor
    static func recentActivityTexts(in session: ChatSession) -> [String] {
        var texts: [String] = []
        for message in session.messages.suffix(12) {
            for activity in message.activities + message.activities.flatMap(\.children) {
                if let command = activity.terminalCommand { texts.append(command) }
                texts += activity.fileChanges.map(\.path)
            }
        }
        return texts
    }

    /// True when `expanded` mentions `path` on clean path/shell boundaries (so `/Coding/app` never
    /// falsely matches `/Coding/app-wt/file.swift`).
    private static func mentionsPath(_ expanded: String, path: String) -> Bool {
        var needle = path
        while needle.count > 1, needle.hasSuffix("/") { needle.removeLast() }
        guard !needle.isEmpty else { return false }
        var searchStart = expanded.startIndex
        while let range = expanded.range(of: needle, range: searchStart..<expanded.endIndex) {
            let leftOK: Bool
            if range.lowerBound == expanded.startIndex {
                leftOK = true
            } else {
                let before = expanded[expanded.index(before: range.lowerBound)]
                leftOK = !(before.isLetter || before.isNumber || before == "_" || before == "-" || before == "." || before == "/" || before == "~")
            }
            let rightOK: Bool
            if range.upperBound == expanded.endIndex {
                rightOK = true
            } else {
                let after = expanded[range.upperBound]
                rightOK = after == "/" || after.isWhitespace
                    || "\"'`;)]},:&|".contains(after)
            }
            if leftOK && rightOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    /// Resolves an arbitrary mentioned path (e.g. a newly created or external linked git worktree)
    /// back to its primary repository checkout using pure-filesystem `.git` / `commondir` lookup.
    private static func primaryCheckoutForMentionedLinkedWorktree(
        _ rawPath: String,
        canonicalToPrimary: [String: String]
    ) -> String? {
        let fm = FileManager.default
        var current = URL(fileURLWithPath: rawPath).standardizedFileURL
        // Walk up to the first existing directory ancestor (handles deleted/not-yet-created leaf files).
        for _ in 0..<16 {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: current.path, isDirectory: &isDir) {
                if !isDir.boolValue {
                    current = current.deletingLastPathComponent()
                }
                break
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { return nil }
            current = parent
        }
        for _ in 0..<16 {
            let dotGit = current.appendingPathComponent(".git").path
            if let dotGitType = ChildTabGit.lstatFileType(dotGit) {
                if dotGitType == S_IFDIR { return nil }
                if dotGitType == S_IFREG,
                   let primary = ChildTabGit.primaryCheckoutFromDotGitFile(at: current.path) {
                    return canonicalToPrimary[canonicalPath(primary)]
                }
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Absolute path tokens extracted from a shell command or file path string.
    private static func absolutePathTokens(in text: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\"'`;()[]{}<>,=&|"))
        var tokens: [String] = []
        for raw in text.components(separatedBy: separators) where raw.hasPrefix("/") && raw.count > 1 {
            let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            if trimmed.hasPrefix("/") && trimmed.count > 1 {
                tokens.append(trimmed)
            }
        }
        if text.hasPrefix("/"), text.count > 1, !text.contains("\n"), !tokens.contains(text) {
            tokens.append(text)
        }
        return tokens
    }

    /// The most often mentioned repository among absolute or ~ paths in `texts` (latest wins ties).
    /// Mentions of linked git worktrees (`.git` regular files) resolve back to their primary checkout.
    static func repository(mentionedIn texts: [String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let snap = snapshot()
        var matchPairs: [(path: String, primary: String)] = []
        var seenMatchKeys = Set<String>()
        func addCandidate(_ path: String, primary: String) {
            if seenMatchKeys.insert(path).inserted {
                matchPairs.append((path, primary))
            }
            let canonical = canonicalPath(path)
            if canonical != path, seenMatchKeys.insert(canonical).inserted {
                matchPairs.append((canonical, primary))
            }
        }
        for repo in snap.primaryPaths {
            addCandidate(repo, primary: repo)
        }
        for (worktree, primary) in snap.linkedWorktreeAliases.sorted(by: { $0.key < $1.key }) {
            addCandidate(worktree, primary: primary)
        }

        var counts: [String: (count: Int, last: Int)] = [:]
        for (index, text) in texts.enumerated() {
            let expanded = text.replacingOccurrences(of: "~/", with: home + "/")
            var matchedPrimaries = Set<String>()
            for pair in matchPairs where mentionsPath(expanded, path: pair.path) {
                matchedPrimaries.insert(pair.primary)
            }
            // Also resolve newly created or external linked worktrees mentioned directly in paths.
            for token in absolutePathTokens(in: expanded) {
                if let primary = primaryCheckoutForMentionedLinkedWorktree(
                    token,
                    canonicalToPrimary: snap.canonicalToPrimary
                ) {
                    matchedPrimaries.insert(primary)
                }
            }
            for primary in matchedPrimaries {
                counts[primary, default: (0, 0)].count += 1
                counts[primary]?.last = index
            }
        }
        return counts.max { a, b in
            a.value.count != b.value.count ? a.value.count < b.value.count : a.value.last < b.value.last
        }?.key
    }
}
