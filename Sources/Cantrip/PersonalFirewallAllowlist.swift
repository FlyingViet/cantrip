import Darwin
import Foundation
import os

// MARK: - Local Runtime Allowlist Configuration

/// Generic, locally-configured exact-path and read-only directory-prefix allowlist for
/// Cantrip's personal-agent coding-project firewall (`canAccessCodingProjects == false`).
///
/// Permits strictly read and execute operations on explicitly listed local helper scripts or
/// narrowly scoped read-only subdirectories inside a blocked project root, without granting
/// write/modify/delete access or exposing unrelated files in the repository.
struct PersonalFirewallAllowlist: Codable, Equatable, Sendable {
    var version: Int
    /// Exact canonicalizable file paths permitted for read and execute only (never writes).
    var readExecuteFiles: [String]
    /// Narrow directory prefixes permitted for read and execute only (never writes, and never
    /// equal to or broader than a blocked project root, the home directory, or `/`).
    var readExecuteDirectories: [String]

    static let empty = PersonalFirewallAllowlist()

    var isEmpty: Bool {
        readExecuteFiles.isEmpty && readExecuteDirectories.isEmpty
    }

    init(
        version: Int = 1,
        readExecuteFiles: [String] = [],
        readExecuteDirectories: [String] = []
    ) {
        self.version = version
        self.readExecuteFiles = readExecuteFiles
        self.readExecuteDirectories = readExecuteDirectories
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.readExecuteFiles = try c.decodeIfPresent([String].self, forKey: .readExecuteFiles) ?? []
        self.readExecuteDirectories = try c.decodeIfPresent([String].self, forKey: .readExecuteDirectories) ?? []
    }
}

/// Reads and caches the Mac-local personal-agent firewall allowlist from
/// `~/.cache/Cantrip/home/firewall-allowlist.json` (which is write-protected from Home and
/// Specialist Agents by `CantripHomeActionPolicy.isProtected`).
///
/// Missing files default cleanly to `.empty`; unreadable or malformed JSON fails closed to `.empty`.
final class PersonalFirewallAllowlistStore: @unchecked Sendable {
    static let defaultFileName = "firewall-allowlist.json"
    static let shared = PersonalFirewallAllowlistStore()

    let fileURL: URL

    private struct CachedState {
        var stamp: String?
        var allowlist: PersonalFirewallAllowlist = .empty
    }

    private let lock = OSAllocatedUnfairLock<CachedState>(initialState: CachedState())

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? CantripHomeStore.rootDirectory.appendingPathComponent(Self.defaultFileName)
    }

    func current() -> PersonalFirewallAllowlist {
        let currentStamp = fileStamp()
        return lock.withLock { state in
            if state.stamp == currentStamp {
                return state.allowlist
            }
            state.stamp = currentStamp
            guard currentStamp != "missing" else {
                state.allowlist = .empty
                return .empty
            }
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONDecoder().decode(PersonalFirewallAllowlist.self, from: data)
                state.allowlist = decoded
                return decoded
            } catch {
                Log.write("firewall-allowlist: failed to read \(fileURL.path), failing closed: \(error.localizedDescription)")
                state.allowlist = .empty
                return .empty
            }
        }
    }

    func save(_ allowlist: PersonalFirewallAllowlist) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try PrivateFile.write(allowlist, to: fileURL, encoder: encoder)
        let currentStamp = fileStamp()
        lock.withLock { state in
            state.stamp = currentStamp
            state.allowlist = allowlist
        }
    }

    private func fileStamp() -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            return "missing"
        }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(mtime):\(size):\(inode)"
    }
}

// MARK: - Personal-Agent Coding-Project Firewall Evaluator

enum PersonalAgentFirewall {
    /// Quote context for one character of a shell word:
    /// - `.unquoted`: eligible for pathname globbing (`*`, `?`, `[`), brace expansion (`{...}`), and `$` expansion.
    /// - `.doubleQuoted`: no globbing or brace expansion, but `$` parameter expansion is still active.
    /// - `.singleOrEscaped`: strictly literal (no globbing, brace expansion, or `$` expansion).
    enum QuoteState: Equatable {
        case unquoted
        case doubleQuoted
        case singleOrEscaped
    }

    struct ShellAtom: Equatable {
        var char: Character
        var quote: QuoteState
        var unquoted: Bool { quote == .unquoted }
        var allowsParameterExpansion: Bool { quote == .unquoted || quote == .doubleQuoted }
    }

    struct ShellWord: Equatable {
        var atoms: [ShellAtom]
        var text: String

        init(atoms: [ShellAtom]) {
            self.atoms = atoms
            self.text = String(atoms.map(\.char))
        }

        init(unquotedLiteral text: String) {
            self.atoms = text.map { ShellAtom(char: $0, quote: .unquoted) }
            self.text = text
        }

        var hasUnquotedGlob: Bool {
            atoms.contains { $0.unquoted && ($0.char == "*" || $0.char == "?" || $0.char == "[") }
        }

        var hasUnquotedBrace: Bool {
            var opened = false
            var paramDepth = 0
            for idx in atoms.indices {
                let atom = atoms[idx]
                if atom.char == "{", atom.allowsParameterExpansion,
                   idx > 0, atoms[idx - 1].allowsParameterExpansion, atoms[idx - 1].char == "$" {
                    paramDepth += 1
                    continue
                }
                if atom.char == "}", paramDepth > 0, atom.allowsParameterExpansion {
                    paramDepth -= 1
                    continue
                }
                guard atom.unquoted else { continue }
                if atom.char == "{" {
                    opened = true
                } else if atom.char == "}", opened {
                    return true
                }
            }
            return false
        }

        var hasUnquotedPattern: Bool { hasUnquotedGlob || hasUnquotedBrace }
    }

    /// Returns the display name of the blocked project folder if `request` violates the
    /// personal-agent coding-project firewall, or `nil` when `request` neither touches any
    /// blocked project path nor exceeds `allowlist`'s read+execute-only scope.
    static func matchedBlockedProjectPath(
        for request: CantripHomeActionRequest,
        context: AgentPolicyContext,
        blockedProjectPaths: [String],
        allowlist: PersonalFirewallAllowlist
    ) -> String? {
        let env = ResolvedEnvironment(
            blockedProjectPaths: blockedProjectPaths,
            allowlist: allowlist,
            home: context.home
        )
        guard !env.blockedRoots.isEmpty else { return nil }

        let worktree = canonicalRealPath(context.worktree, cwd: nil, home: context.home, homeUsers: env.homeUsers)
            ?? AgentPolicyMatcher.canonical(context.worktree)
        let baseCwd: String
        if let rawCwd = request.cwd, !rawCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let resolvedCwd = canonicalRealPath(rawCwd, cwd: worktree, home: context.home, homeUsers: env.homeUsers) {
                baseCwd = resolvedCwd
            } else if let mentioned = env.firstMentionedBlockedRoot(in: rawCwd) {
                return mentioned.displayName
            } else {
                baseCwd = worktree
            }
        } else {
            baseCwd = worktree
        }

        switch request.kind {
        case .write:
            if request.paths.isEmpty {
                return env.blockedRootContaining(baseCwd)?.displayName
            }
            for rawPath in request.paths {
                if let root = env.blockedRootForPathOrMention(rawPath, cwd: baseCwd) {
                    return root.displayName
                }
            }
            return nil

        case .read:
            if request.paths.isEmpty {
                if let root = env.blockedRootContaining(baseCwd) {
                    let rawBase = request.cwd ?? context.worktree
                    if !env.isAllowlisted(rawPath: rawBase, canonicalPath: baseCwd, blockedRoot: root) {
                        return root.displayName
                    }
                }
                return nil
            }
            for rawPath in request.paths {
                if let violation = env.verifyAllowlistedPathIfBlocked(rawPath, cwd: baseCwd) {
                    return violation
                }
            }
            return nil

        case .shell:
            return evaluateShellRequest(request, baseCwd: baseCwd, env: env)

        case .url, .mcp, .other:
            for rawPath in request.paths {
                if let root = env.blockedRootForPathOrMention(rawPath, cwd: baseCwd) {
                    return root.displayName
                }
            }
            return nil
        }
    }

    // MARK: - Canonicalization Helpers

    static func expandLeadingHome(
        _ raw: String,
        home: String,
        homeUsers: Set<String> = [],
        cwd: String? = nil
    ) -> String? {
        guard !raw.isEmpty else { return nil }
        var value = raw
        if value.lowercased().hasPrefix("file://") {
            let stripped = String(value.dropFirst("file://".count))
            if stripped.hasPrefix("/") {
                value = stripped
            } else if stripped.lowercased().hasPrefix("localhost/") {
                value = String(stripped.dropFirst("localhost".count))
            }
        }
        if value == "~" { return home }
        if value.hasPrefix("~/") { return home + String(value.dropFirst(1)) }
        if value == "~+" { return cwd }
        if value.hasPrefix("~+/") {
            guard let cwd, !cwd.isEmpty else { return nil }
            let suffix = String(value.dropFirst(2))
            return cwd == "/" ? suffix : cwd + suffix
        }
        if value.hasPrefix("~") {
            let withoutTilde = value.dropFirst()
            let userEnd = withoutTilde.firstIndex(of: "/") ?? withoutTilde.endIndex
            let user = String(withoutTilde[..<userEnd])
            if !user.isEmpty, homeUsers.contains(where: { $0.caseInsensitiveCompare(user) == .orderedSame }) {
                let rest = String(withoutTilde[userEnd...])
                return rest.isEmpty ? home : home + rest
            }
            return nil // Unverifiable ~otheruser or ~- (OLDPWD)
        }
        if value == "$HOME" || value == "${HOME}" { return home }
        if value.hasPrefix("$HOME/") { return home + String(value.dropFirst("$HOME".count)) }
        if value.hasPrefix("${HOME}/") { return home + String(value.dropFirst("${HOME}".count)) }
        return value
    }

    static func hasPathTraversal(_ raw: String) -> Bool {
        raw.split(separator: "/").contains("..")
    }

    static func hasDisallowedMetacharacters(_ expandedPath: String) -> Bool {
        expandedPath.contains { ch in
            ch == "*" || ch == "?" || ch == "[" || ch == "]"
                || ch == "{" || ch == "}" || ch == "$" || ch == "`" || ch == "\0"
        }
    }

    /// Resolves `raw` to a symlink-resolved, on-disk-case-canonicalized path (following POSIX
    /// `realpath` semantics, including intermediate symlinked directories and dangling symlinks
    /// for non-existent leaves). Returns `nil` if unexpanded variables, backticks, `~-`, or an
    /// unknown `~user` make the target unverifiable.
    static func canonicalRealPath(
        _ raw: String,
        cwd: String?,
        home: String,
        homeUsers: Set<String> = []
    ) -> String? {
        guard let expanded = expandLeadingHome(raw, home: home, homeUsers: homeUsers, cwd: cwd) else {
            return nil
        }
        guard !expanded.contains("$"), !expanded.contains("`"), !expanded.contains("\0") else {
            return nil
        }
        let absolute: String
        if expanded.hasPrefix("/") {
            absolute = expanded
        } else {
            guard let cwd, !cwd.isEmpty, !cwd.contains("$") else { return nil }
            absolute = cwd == "/" ? "/" + expanded : cwd + "/" + expanded
        }
        return resolveRealPath(absolute)
    }

    /// Resolves symlinks AND on-disk case along `absolutePath` even when the final leaf does not exist yet.
    static func resolveRealPath(_ absolutePath: String) -> String {
        if let ptr = realpath(absolutePath, nil) {
            defer { free(ptr) }
            return AgentPolicyMatcher.canonical(String(cString: ptr))
        }

        // Forward component walk resolves symlinks in true POSIX order before collapsing `..`,
        // canonicalizes the on-disk case of existing ancestors via `realpath`, and handles
        // non-existent leaves inside symlinked parent directories as well as dangling symlinks.
        var queue = absolutePath.split(separator: "/").map(String.init)
        var resolvedComponents: [String] = []
        var symlinkHops = 0
        let maxHops = 32

        while !queue.isEmpty {
            let component = queue.removeFirst()
            if component.isEmpty || component == "." { continue }
            if component == ".." {
                if !resolvedComponents.isEmpty { resolvedComponents.removeLast() }
                continue
            }
            let candidate = "/" + (resolvedComponents + [component]).joined(separator: "/")
            var st = stat()
            if lstat(candidate, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    symlinkHops += 1
                    if symlinkHops > maxHops {
                        resolvedComponents.append(component)
                        resolvedComponents.append(contentsOf: queue)
                        break
                    }
                    if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) {
                        let targetParts = target.split(separator: "/").map(String.init)
                        if target.hasPrefix("/") {
                            resolvedComponents.removeAll(keepingCapacity: true)
                        }
                        queue.insert(contentsOf: targetParts, at: 0)
                        continue
                    }
                } else if let ptr = realpath(candidate, nil) {
                    // Canonicalize on-disk case on case-insensitive macOS APFS volumes.
                    let real = AgentPolicyMatcher.canonical(String(cString: ptr))
                    free(ptr)
                    resolvedComponents = real.split(separator: "/").map(String.init)
                    continue
                }
            }
            resolvedComponents.append(component)
        }

        let joined = resolvedComponents.isEmpty ? "/" : "/" + resolvedComponents.joined(separator: "/")
        return AgentPolicyMatcher.canonical(joined)
    }

    // MARK: - Compiled Firewall Environment

    struct BlockedRoot {
        var canonical: String
        var canonicalLower: String
        var displayName: String
        var matchPrefixesLower: [String]
    }

    struct ResolvedEnvironment {
        let home: String
        let canonicalHome: String
        let homeUsers: Set<String>
        let blockedRoots: [BlockedRoot]
        let exactFiles: Set<String>
        let directories: [String]

        init(blockedProjectPaths: [String], allowlist: PersonalFirewallAllowlist, home: String) {
            let resolvedHome = AgentPolicyMatcher.canonical(home)
            let resolvedCanonicalHome = PersonalAgentFirewall.resolveRealPath(resolvedHome)
            self.home = resolvedHome
            self.canonicalHome = resolvedCanonicalHome

            var users = Set<String>()
            let homeBase = (resolvedCanonicalHome as NSString).lastPathComponent
            if !homeBase.isEmpty, homeBase != "/" { users.insert(homeBase) }
            let realHome = AgentPolicyMatcher.canonical(FileManager.default.homeDirectoryForCurrentUser.path)
            if resolvedHome.caseInsensitiveCompare(realHome) == .orderedSame
                || resolvedCanonicalHome.caseInsensitiveCompare(PersonalAgentFirewall.resolveRealPath(realHome)) == .orderedSame {
                let currentUser = NSUserName()
                if !currentUser.isEmpty { users.insert(currentUser) }
            }
            self.homeUsers = users

            var roots: [BlockedRoot] = []
            var seenRootsLower = Set<String>()
            for raw in blockedProjectPaths {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let expanded = PersonalAgentFirewall.expandLeadingHome(trimmed, home: resolvedHome, homeUsers: users) else {
                    continue
                }
                let lexical = AgentPolicyMatcher.canonical(expanded)
                let real = PersonalAgentFirewall.resolveRealPath(lexical)
                let realLower = real.lowercased()
                guard !real.isEmpty, real != "/",
                      realLower != resolvedHome.lowercased(),
                      realLower != resolvedCanonicalHome.lowercased() else {
                    continue
                }
                guard seenRootsLower.insert(realLower).inserted else { continue }
                var prefixesLower: [String] = []
                func addPrefixes(for base: String) {
                    let baseLower = base.lowercased()
                    guard !base.isEmpty, base != "/",
                          baseLower != resolvedHome.lowercased(),
                          baseLower != resolvedCanonicalHome.lowercased() else { return }
                    if !prefixesLower.contains(baseLower) { prefixesLower.append(baseLower) }
                    for homeVariant in Set([resolvedHome.lowercased(), resolvedCanonicalHome.lowercased()]) {
                        if baseLower.hasPrefix(homeVariant + "/") {
                            let suffix = String(baseLower.dropFirst(homeVariant.count))
                            var candidates = ["~" + suffix, "$home" + suffix, "${home}" + suffix]
                            for user in users {
                                candidates.append("~" + user.lowercased() + suffix)
                            }
                            for candidate in candidates where !prefixesLower.contains(candidate) {
                                prefixesLower.append(candidate)
                            }
                        }
                    }
                }
                addPrefixes(for: real)
                if lexical.lowercased() != realLower { addPrefixes(for: lexical) }
                roots.append(BlockedRoot(
                    canonical: real,
                    canonicalLower: realLower,
                    displayName: (real as NSString).lastPathComponent,
                    matchPrefixesLower: prefixesLower
                ))
            }
            self.blockedRoots = roots

            var files = Set<String>()
            for raw in allowlist.readExecuteFiles {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let expanded = PersonalAgentFirewall.expandLeadingHome(trimmed, home: resolvedHome, homeUsers: users),
                      expanded.hasPrefix("/"),
                      !PersonalAgentFirewall.hasPathTraversal(expanded),
                      !PersonalAgentFirewall.hasDisallowedMetacharacters(expanded) else {
                    continue
                }
                let real = PersonalAgentFirewall.resolveRealPath(expanded)
                let realLower = real.lowercased()
                guard !real.isEmpty, real != "/",
                      realLower != resolvedHome.lowercased(),
                      realLower != resolvedCanonicalHome.lowercased() else {
                    continue
                }
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: real, isDirectory: &isDir), isDir.boolValue {
                    continue
                }
                files.insert(realLower)
            }
            self.exactFiles = files

            var dirs: [String] = []
            var seenDirsLower = Set<String>()
            for raw in allowlist.readExecuteDirectories {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let expanded = PersonalAgentFirewall.expandLeadingHome(trimmed, home: resolvedHome, homeUsers: users),
                      expanded.hasPrefix("/"),
                      !PersonalAgentFirewall.hasPathTraversal(expanded),
                      !PersonalAgentFirewall.hasDisallowedMetacharacters(expanded) else {
                    continue
                }
                let real = PersonalAgentFirewall.resolveRealPath(expanded)
                let realLower = real.lowercased()
                guard !real.isEmpty, real != "/",
                      realLower != resolvedHome.lowercased(),
                      realLower != resolvedCanonicalHome.lowercased() else {
                    continue
                }
                // Reject any directory equal to or broader than ANY blocked project root
                // (including nested coding project roots).
                let coversAnyBlockedRoot = roots.contains {
                    realLower == $0.canonicalLower || $0.canonicalLower.hasPrefix(realLower + "/")
                }
                guard !coversAnyBlockedRoot else { continue }
                if seenDirsLower.insert(realLower).inserted {
                    dirs.append(realLower)
                }
            }
            self.directories = dirs
        }

        func blockedRootContaining(_ canonicalPath: String) -> BlockedRoot? {
            let lower = canonicalPath.lowercased()
            for root in blockedRoots {
                if lower == root.canonicalLower || lower.hasPrefix(root.canonicalLower + "/") {
                    return root
                }
            }
            return nil
        }

        func blockedRootDescendantOf(_ canonicalPath: String) -> BlockedRoot? {
            let lower = canonicalPath.lowercased()
            let prefix = lower == "/" ? "/" : lower + "/"
            for root in blockedRoots {
                if root.canonicalLower == lower || root.canonicalLower.hasPrefix(prefix) {
                    return root
                }
            }
            return nil
        }

        func isAllowlisted(rawPath: String, canonicalPath: String, blockedRoot: BlockedRoot) -> Bool {
            guard let expanded = PersonalAgentFirewall.expandLeadingHome(rawPath, home: home, homeUsers: homeUsers),
                  !PersonalAgentFirewall.hasPathTraversal(expanded),
                  !PersonalAgentFirewall.hasDisallowedMetacharacters(expanded) else {
                return false
            }
            let lower = canonicalPath.lowercased()
            if exactFiles.contains(lower) {
                return true
            }
            for dirLower in directories {
                if dirLower == blockedRoot.canonicalLower || blockedRoot.canonicalLower.hasPrefix(dirLower + "/") {
                    continue
                }
                if lower == dirLower || lower.hasPrefix(dirLower + "/") {
                    return true
                }
            }
            return false
        }

        /// Returns the blocked root if `raw` resolves into a blocked root, matches one via glob/brace
        /// expansion (when `checkPatterns` is true), OR textually mentions one.
        func blockedRootForPathOrMention(_ raw: String, cwd: String?, checkPatterns: Bool = true) -> BlockedRoot? {
            if let canonical = PersonalAgentFirewall.canonicalRealPath(raw, cwd: cwd, home: home, homeUsers: homeUsers),
               let root = blockedRootContaining(canonical) {
                return root
            }
            if checkPatterns, let globRoot = patternCouldMatchBlockedRoot(raw, cwd: cwd) {
                return globRoot
            }
            return firstMentionedBlockedRoot(in: raw)
        }

        /// Atom-aware overload that preserves per-character quote/escape state for shell tokens.
        func blockedRootForPathOrMention(_ word: ShellWord, cwd: String?) -> BlockedRoot? {
            if let canonical = PersonalAgentFirewall.canonicalRealPath(word.text, cwd: cwd, home: home, homeUsers: homeUsers),
               let root = blockedRootContaining(canonical) {
                return root
            }
            if word.hasUnquotedPattern, let globRoot = patternCouldMatchBlockedRoot(atoms: word.atoms, cwd: cwd) {
                return globRoot
            }
            return firstMentionedBlockedRoot(in: word.text)
        }

        /// Returns a denial display name if `raw` touches/mentions a blocked root without satisfying
        /// `isAllowlisted`; returns `nil` when safe (either outside all blocked roots or allowlisted).
        func verifyAllowlistedPathIfBlocked(_ raw: String, cwd: String?, checkPatterns: Bool = true) -> String? {
            if checkPatterns, let globRoot = patternCouldMatchBlockedRoot(raw, cwd: cwd) {
                return globRoot.displayName
            }
            if let canonical = PersonalAgentFirewall.canonicalRealPath(raw, cwd: cwd, home: home, homeUsers: homeUsers) {
                if let root = blockedRootContaining(canonical) {
                    return isAllowlisted(rawPath: raw, canonicalPath: canonical, blockedRoot: root)
                        ? nil
                        : root.displayName
                }
                if let mentioned = firstMentionedBlockedRoot(in: raw) {
                    return mentioned.displayName
                }
                return nil
            }
            if let mentioned = firstMentionedBlockedRoot(in: raw) {
                return mentioned.displayName
            }
            return nil
        }

        /// Atom-aware overload that preserves per-character quote/escape state for shell tokens.
        func verifyAllowlistedPathIfBlocked(_ word: ShellWord, cwd: String?) -> String? {
            if word.hasUnquotedPattern, let globRoot = patternCouldMatchBlockedRoot(atoms: word.atoms, cwd: cwd) {
                return globRoot.displayName
            }
            return verifyAllowlistedPathIfBlocked(word.text, cwd: cwd, checkPatterns: false)
        }

        /// Normalizes repeated slashes (`//` -> `/`) and `file://` URLs before scanning case-insensitively.
        private static func normalizedForPrefixScan(_ text: String) -> String {
            var lowered = text.lowercased()
            lowered = lowered.replacingOccurrences(of: "file://localhost/", with: "/")
            lowered = lowered.replacingOccurrences(of: "file:///", with: "/")
            while lowered.contains("//") {
                lowered = lowered.replacingOccurrences(of: "//", with: "/")
            }
            return lowered
        }

        /// Detects boundary-accurate case-insensitive textual mentions of any blocked root
        /// (canonical, lexical, `~/...`, `~user/...`, `$HOME/...`, or `${HOME}/...`) inside `text`.
        func firstMentionedBlockedRoot(in text: String) -> BlockedRoot? {
            guard !text.isEmpty else { return nil }
            let normalized = Self.normalizedForPrefixScan(text)
            for root in blockedRoots {
                for prefix in root.matchPrefixesLower {
                    var searchRange = normalized.startIndex..<normalized.endIndex
                    while let range = normalized.range(of: prefix, range: searchRange) {
                        let validAfter: Bool
                        if range.upperBound == normalized.endIndex {
                            validAfter = true
                        } else {
                            let next = normalized[range.upperBound]
                            validAfter = next == "/" || next.isWhitespace
                                || "'\"`;&|()<>=$:,]}".contains(next)
                        }
                        if validAfter {
                            return root
                        }
                        searchRange = range.upperBound..<normalized.endIndex
                    }
                }
            }
            return nil
        }

        /// Detects a command substitution (`$(...)` or backtick) concatenated directly onto a path
        /// starting with a blocked root prefix — including across quotes (`pack/"$(...)"` or
        /// `~/workspace/'scripts'/pack/$(...)`).
        func firstConcatenatedSubstitutionBlockedRoot(in code: String) -> BlockedRoot? {
            guard code.contains("$(") || code.contains("`") else { return nil }
            // Strip quotes to expose adjacent concatenated tokens while preserving whitespace/separators.
            let unquoted = String(code.filter { $0 != "\"" && $0 != "'" })
            let normalized = Self.normalizedForPrefixScan(unquoted)
            for root in blockedRoots {
                for prefix in root.matchPrefixesLower {
                    var searchRange = normalized.startIndex..<normalized.endIndex
                    while let range = normalized.range(of: prefix, range: searchRange) {
                        var cursor = range.upperBound
                        while cursor < normalized.endIndex {
                            let ch = normalized[cursor]
                            if ch == "$" {
                                let next = normalized.index(after: cursor)
                                if next < normalized.endIndex, normalized[next] == "(" {
                                    return root
                                }
                            } else if ch == "`" {
                                return root
                            } else if ch.isWhitespace || ";|&()<>".contains(ch) {
                                break
                            }
                            cursor = normalized.index(after: cursor)
                        }
                        searchRange = range.upperBound..<normalized.endIndex
                    }
                }
            }
            return nil
        }

        /// True when `raw` is a structured JSON object or array of objects (used ONLY for already-quoted
        /// assignment values, never to bypass unquoted shell glob/brace expansion).
        static func isJSONObjectOrObjectArray(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
                    || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
                  trimmed.contains(":"),
                  let data = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                return false
            }
            if parsed is [String: Any] { return true }
            if let array = parsed as? [Any], !array.isEmpty {
                return array.allSatisfy { $0 is [String: Any] }
            }
            return false
        }

        /// Extracts every string leaf from a parsed JSON object/array so quoted JSON variable
        /// assignments can still be scanned for whitespace-split glob patterns (`X='{"a":"x ~/repos/[A]*"}'`).
        static func jsonStringLeaves(in raw: String) -> [String] {
            guard let data = raw.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                return []
            }
            var leaves: [String] = []
            func walk(_ value: Any) {
                if let str = value as? String {
                    leaves.append(str)
                } else if let dict = value as? [String: Any] {
                    for (k, v) in dict {
                        leaves.append(k)
                        walk(v)
                    }
                } else if let arr = value as? [Any] {
                    for item in arr { walk(item) }
                }
            }
            walk(parsed)
            return leaves
        }

        /// Checks whether a raw path string (treated as unquoted) could glob/brace-expand to any blocked root.
        func patternCouldMatchBlockedRoot(_ raw: String, cwd: String?) -> BlockedRoot? {
            patternCouldMatchBlockedRoot(atoms: ShellWord(unquotedLiteral: raw).atoms, cwd: cwd)
        }

        /// Checks whether an atom-annotated shell word could expand via unquoted globs (`*`, `?`, `[`)
        /// or unquoted brace expansion (`{a,b}`, `{a..z}`, `{1..9}`) to match any blocked root.
        /// Always fails closed on excessive brace combinatorics (>64), unresolvable expandable `$VAR`
        /// prefixes/segments, or post-glob `.`/`..` traversal.
        func patternCouldMatchBlockedRoot(atoms: [ShellAtom], cwd: String?) -> BlockedRoot? {
            let word = ShellWord(atoms: atoms)
            guard word.hasUnquotedPattern else { return nil }

            guard let expandedAtomVariants = Self.expandBraces(atoms, from: 0, limit: 64) else {
                // Excessive brace combinatorics or unbounded sequence range: always fail closed.
                return blockedRoots.first
            }

            for variantAtoms in expandedAtomVariants {
                if let mentioned = firstMentionedBlockedRoot(in: String(variantAtoms.map(\.char))) {
                    return mentioned
                }
            }
            guard let statusVariants = Self.expandExitStatus(expandedAtomVariants, limit: 64) else {
                return blockedRoots.first
            }

            for variantAtoms in statusVariants {
                let variantText = String(variantAtoms.map(\.char))
                guard !variantText.isEmpty else { continue }
                if let canonical = PersonalAgentFirewall.canonicalRealPath(
                    variantText, cwd: cwd, home: home, homeUsers: homeUsers
                ), let root = blockedRootContaining(canonical) {
                    return root
                }

                // Expand leading `~` / `$HOME` on the variant while preserving atom quoting on the tail.
                guard let absAtoms = Self.absolutePatternAtoms(
                    variantAtoms, home: home, homeUsers: homeUsers, cwd: cwd
                ) else {
                    // Fail closed if a non-empty variant has an unresolvable expandable `$VAR` (unquoted OR
                    // double-quoted), an unexpanded `~user`/`~-`, or unquoted glob syntax.
                    let hasExpandableVar = variantAtoms.contains { $0.allowsParameterExpansion && $0.char == "$" }
                    let hasUnexpandedTilde = variantAtoms.first.map { $0.unquoted && $0.char == "~" } ?? false
                    let hasUnquotedGlob = variantAtoms.contains { $0.unquoted && ($0.char == "*" || $0.char == "?" || $0.char == "[") }
                    if hasExpandableVar || hasUnexpandedTilde || hasUnquotedGlob {
                        return blockedRoots.first
                    }
                    continue
                }

                // Split into path components preserving per-character quoting for `fnmatch`.
                // Keep pre-glob `..` inside `literalPrefix` so `resolveRealPath` resolves symlinks
                // in true POSIX order before collapsing `..`.
                let atomComponents = Self.splitPathComponents(absAtoms)
                var literalPrefix: [String] = []
                var tailStart = 0
                var sawGlob = false
                for (idx, compAtoms) in atomComponents.enumerated() {
                    let compText = String(compAtoms.map(\.char))
                    let compHasUnquotedGlob = compAtoms.contains {
                        $0.unquoted && ($0.char == "*" || $0.char == "?" || $0.char == "[")
                    }
                    if !compHasUnquotedGlob && compText == "." {
                        tailStart = idx + 1
                        continue
                    }
                    if compHasUnquotedGlob {
                        sawGlob = true
                        break
                    }
                    literalPrefix.append(compText)
                    tailStart = idx + 1
                }

                // For all components from the first glob onward: drop literal `.` (so `~/[r]epos/./app-repo`
                // cannot shift component indices), and fail closed on literal `..` or any glob matching `.`/`..`.
                var tailPatterns: [String] = []
                if sawGlob {
                    for compAtoms in atomComponents[tailStart...] {
                        let compText = String(compAtoms.map(\.char))
                        let compHasUnquotedGlob = compAtoms.contains {
                            $0.unquoted && ($0.char == "*" || $0.char == "?" || $0.char == "[")
                        }
                        if !compHasUnquotedGlob && compText == "." {
                            continue
                        }
                        let pat = Self.fnmatchPattern(for: compAtoms)
                        if compText == ".."
                            || fnmatch(pat, "..", FNM_PERIOD | FNM_CASEFOLD) == 0
                            || (compText != "." && fnmatch(pat, ".", FNM_PERIOD | FNM_CASEFOLD) == 0) {
                            return blockedRoots.first
                        }
                        tailPatterns.append(pat)
                    }
                } else {
                    tailPatterns = atomComponents[tailStart...].map(Self.fnmatchPattern(for:))
                }

                let resolvedPrefix: [String]
                if literalPrefix.isEmpty {
                    resolvedPrefix = []
                } else {
                    let prefixPath = "/" + literalPrefix.joined(separator: "/")
                    let realPrefix = PersonalAgentFirewall.resolveRealPath(prefixPath)
                    resolvedPrefix = realPrefix.split(separator: "/").map(String.init)
                }
                let escapedPrefix = resolvedPrefix.map(Self.escapeForFnmatch)
                let patComponents = escapedPrefix + tailPatterns

                for root in blockedRoots {
                    let rootComponents = root.canonical.split(separator: "/").map(String.init)
                    if Self.patternComponents(patComponents, couldMatchBlockedComponents: rootComponents) {
                        return root
                    }
                }
            }
            return nil
        }

        /// `$?` is the last command's exit status, a number from 0 to 255: not a wildcard, and not a
        /// variable that could hold a path. Each one becomes one to three digits, so `echo exit=$?`
        /// matches nothing and `~/repos/app$?` still matches a project called app1. The text as
        /// written stays a variant too, for a quoted `$` before a real `?`. `$$?` is the process ID
        /// before a wildcard and stays unresolved. Returns nil with more variants than `limit`.
        private static func expandExitStatus(_ variants: [[ShellAtom]], limit: Int) -> [[ShellAtom]]? {
            let digit = "[0-9]".map { ShellAtom(char: $0, quote: .unquoted) }
            var expanded: [[ShellAtom]] = []
            for atoms in variants {
                var results: [[ShellAtom]] = [[]]
                var index = 0
                while index < atoms.count {
                    let atom = atoms[index]
                    let next = index + 1 < atoms.count ? atoms[index + 1] : nil
                    guard atom.char == "$", atom.allowsParameterExpansion, let next, next.allowsParameterExpansion,
                          next.char == "?" || next.char == "$" else {
                        for i in results.indices { results[i].append(atom) }
                        index += 1
                        continue
                    }
                    if next.char == "$" {
                        for i in results.indices { results[i] += [atom, next] }
                    } else {
                        let written = [ShellAtom(char: "$", quote: .singleOrEscaped), next]
                        let options = [written, digit, digit + digit, digit + digit + digit]
                        results = results.flatMap { result in options.map { result + $0 } }
                        if expanded.count + results.count > limit { return nil }
                    }
                    index += 2
                }
                expanded += results
            }
            return expanded
        }

        private static func escapeForFnmatch(_ literal: String) -> String {
            var out = ""
            out.reserveCapacity(literal.count)
            for ch in literal {
                if ch == "\\" || ch == "*" || ch == "?" || ch == "[" || ch == "]" {
                    out.append("\\")
                }
                out.append(ch)
            }
            return out
        }

        private static func fnmatchPattern(for atoms: [ShellAtom]) -> String {
            var out = ""
            out.reserveCapacity(atoms.count)
            for atom in atoms {
                if !atom.unquoted && (atom.char == "\\" || atom.char == "*" || atom.char == "?" || atom.char == "[" || atom.char == "]") {
                    out.append("\\")
                } else if atom.unquoted && atom.char == "\\" {
                    out.append("\\")
                }
                out.append(atom.char)
            }
            return out
        }

        private static func splitPathComponents(_ atoms: [ShellAtom]) -> [[ShellAtom]] {
            var components: [[ShellAtom]] = []
            var current: [ShellAtom] = []
            for atom in atoms {
                if atom.char == "/" {
                    if !current.isEmpty {
                        components.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                } else {
                    current.append(atom)
                }
            }
            if !current.isEmpty { components.append(current) }
            return components
        }

        private static func absolutePatternAtoms(
            _ atoms: [ShellAtom],
            home: String,
            homeUsers: Set<String>,
            cwd: String?
        ) -> [ShellAtom]? {
            guard !atoms.isEmpty else { return nil }
            let raw = String(atoms.map(\.char))
            var prefixAtoms: [ShellAtom] = []
            var tailAtoms = atoms

            // Expand leading `~`, `~/`, `~+/`, `~user/`, `$HOME/`, `${HOME}/` into literal atoms,
            // then verify the remaining tail has zero unexpanded expandable `$` references.
            if raw == "~" && atoms[0].unquoted {
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = []
            } else if raw.hasPrefix("~/") && atoms[0].unquoted {
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = Array(atoms.dropFirst(1))
            } else if raw == "~+" && atoms[0].unquoted {
                guard let cwd, !cwd.isEmpty else { return nil }
                prefixAtoms = cwd.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = []
            } else if raw.hasPrefix("~+/") && atoms[0].unquoted {
                guard let cwd, !cwd.isEmpty else { return nil }
                let base = cwd == "/" ? "" : cwd
                prefixAtoms = base.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = Array(atoms.dropFirst(2))
            } else if raw.hasPrefix("~") && atoms[0].unquoted {
                let withoutTilde = raw.dropFirst()
                let userEnd = withoutTilde.firstIndex(of: "/") ?? withoutTilde.endIndex
                let user = String(withoutTilde[..<userEnd])
                guard !user.isEmpty,
                      homeUsers.contains(where: { $0.caseInsensitiveCompare(user) == .orderedSame }) else {
                    return nil
                }
                let dropCount = 1 + user.count
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = Array(atoms.dropFirst(dropCount))
            } else if (raw == "$HOME" || raw == "${HOME}") && atoms[0].allowsParameterExpansion {
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = []
            } else if raw.hasPrefix("$HOME/") && atoms[0].allowsParameterExpansion {
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = Array(atoms.dropFirst("$HOME".count))
            } else if raw.hasPrefix("${HOME}/") && atoms[0].allowsParameterExpansion {
                prefixAtoms = home.map { ShellAtom(char: $0, quote: .singleOrEscaped) }
                tailAtoms = Array(atoms.dropFirst("${HOME}".count))
            }

            // Any expandable `$` remaining in the tail (e.g. `~/$EMPTY/[r]epos`, `"$PWD"/repos/{a,b}`,
            // `${HOME:-}/repos/{a,b}`) makes the real path unverifiable -> fail closed via caller.
            if tailAtoms.contains(where: { $0.allowsParameterExpansion && $0.char == "$" }) {
                return nil
            }

            let working = prefixAtoms + tailAtoms
            if working.first?.char == "/" {
                return working
            }
            guard let cwd, !cwd.isEmpty, !cwd.contains("$") else { return nil }
            let cwdPrefix = (cwd == "/" ? "/" : cwd + "/").map { ShellAtom(char: $0, quote: .singleOrEscaped) }
            return cwdPrefix + working
        }

        private static func patternComponents(_ pat: [String], couldMatchBlockedComponents root: [String]) -> Bool {
            guard !root.isEmpty else { return false }
            if pat.contains("**") {
                return true
            }
            guard pat.count >= root.count else { return false }
            for i in 0..<root.count {
                if fnmatch(pat[i], root[i], FNM_CASEFOLD) != 0 {
                    return false
                }
            }
            return true
        }

        /// Expands unquoted `{a,b}` and sequence `{a..z}` / `{1..9}` brace expressions on `[ShellAtom]`,
        /// tracking `${...}` parameter expansions separately (`paramDepth`), respecting per-character
        /// quoting (so `\}` / `"}"` / `'$'{` match real bash/zsh semantics), and advancing `open + 1`
        /// past non-expanding `{...}` groups so nested `{a{b,c}}` still expands.
        private static func expandBraces(_ atoms: [ShellAtom], from startIndex: Int, limit: Int) -> [[ShellAtom]]? {
            var search = startIndex
            while search < atoms.count {
                guard let open = firstUnquotedBraceOpen(in: atoms, from: search) else {
                    return [atoms]
                }
                var depth = 0
                var paramDepth = 0
                var close: Int?
                var commaIndices: [Int] = []
                var cursor = open
                while cursor < atoms.count {
                    let atom = atoms[cursor]
                    if atom.char == "{", atom.allowsParameterExpansion,
                       cursor > 0, atoms[cursor - 1].allowsParameterExpansion, atoms[cursor - 1].char == "$" {
                        paramDepth += 1
                        cursor += 1
                        continue
                    }
                    if atom.char == "}", paramDepth > 0, atom.allowsParameterExpansion {
                        paramDepth -= 1
                        cursor += 1
                        continue
                    }
                    if paramDepth == 0, atom.unquoted {
                        if atom.char == "{" {
                            depth += 1
                        } else if atom.char == "}" {
                            depth -= 1
                            if depth == 0 {
                                close = cursor
                                break
                            }
                        } else if atom.char == ",", depth == 1 {
                            commaIndices.append(cursor)
                        }
                    }
                    cursor += 1
                }
                guard let close else {
                    search = open + 1
                    continue
                }

                let prefix = Array(atoms[..<open])
                let suffix = Array(atoms[(close + 1)...])
                let inner = Array(atoms[(open + 1)..<close])

                if !commaIndices.isEmpty {
                    var options: [[ShellAtom]] = []
                    var optStart = open + 1
                    for comma in commaIndices {
                        options.append(Array(atoms[optStart..<comma]))
                        optStart = comma + 1
                    }
                    options.append(Array(atoms[optStart..<close]))
                    var results: [[ShellAtom]] = []
                    for option in options {
                        guard let sub = expandBraces(prefix + option + suffix, from: prefix.count, limit: limit) else {
                            return nil
                        }
                        results.append(contentsOf: sub)
                        if results.count > limit { return nil }
                    }
                    return results
                }

                // No commas: check for bash/zsh unquoted sequence expression `{a..z}` or `{1..9}` (optional `..step`).
                if let sequenceOptions = expandSequenceBrace(inner, limit: limit) {
                    if sequenceOptions.isEmpty { return nil } // Unbounded / unsupported sequence -> fail closed!
                    var results: [[ShellAtom]] = []
                    for option in sequenceOptions {
                        guard let sub = expandBraces(prefix + option + suffix, from: prefix.count + option.count, limit: limit) else {
                            return nil
                        }
                        results.append(contentsOf: sub)
                        if results.count > limit { return nil }
                    }
                    return results
                }

                // Plain non-expanding `{...}`: advance `open + 1` (not `close + 1`) so nested `{a{b,c}}` still expands!
                search = open + 1
            }
            return [atoms]
        }

        private static func firstUnquotedBraceOpen(in atoms: [ShellAtom], from startIndex: Int) -> Int? {
            var paramDepth = 0
            var idx = 0
            while idx < atoms.count {
                let atom = atoms[idx]
                if atom.char == "{", atom.allowsParameterExpansion,
                   idx > 0, atoms[idx - 1].allowsParameterExpansion, atoms[idx - 1].char == "$" {
                    paramDepth += 1
                    idx += 1
                    continue
                }
                if atom.char == "}", paramDepth > 0, atom.allowsParameterExpansion {
                    paramDepth -= 1
                    idx += 1
                    continue
                }
                if idx >= startIndex, paramDepth == 0, atom.unquoted, atom.char == "{" {
                    return idx
                }
                idx += 1
            }
            return nil
        }

        /// Returns `nil` when `inner` is NOT a `..` sequence expression; returns `[]` to signal
        /// fail-closed (sequence exceeded `limit` or unrecognized stepped/padded range); otherwise
        /// returns the expanded atom alternatives. Uses overflow-safe unsigned arithmetic.
        private static func expandSequenceBrace(_ inner: [ShellAtom], limit: Int) -> [[ShellAtom]]? {
            var dotRanges: [Range<Int>] = []
            var depth = 0
            var paramDepth = 0
            var idx = 0
            while idx + 1 < inner.count {
                let atom = inner[idx]
                if atom.char == "{", atom.allowsParameterExpansion,
                   idx > 0, inner[idx - 1].allowsParameterExpansion, inner[idx - 1].char == "$" {
                    paramDepth += 1
                    idx += 1
                    continue
                }
                if atom.char == "}", paramDepth > 0, atom.allowsParameterExpansion {
                    paramDepth -= 1
                    idx += 1
                    continue
                }
                if paramDepth == 0, atom.unquoted {
                    if atom.char == "{" { depth += 1 }
                    else if atom.char == "}" { depth = max(0, depth - 1) }
                    else if depth == 0 && atom.char == "." && inner[idx + 1].unquoted && inner[idx + 1].char == "." {
                        dotRanges.append(idx..<(idx + 2))
                        idx += 2
                        continue
                    }
                }
                idx += 1
            }
            guard !dotRanges.isEmpty else { return nil }
            guard dotRanges.count == 1 || dotRanges.count == 2 else { return [] }

            let startText = String(inner[..<dotRanges[0].lowerBound].map(\.char))
            let endStart = dotRanges[0].upperBound
            let endBound = dotRanges.count == 2 ? dotRanges[1].lowerBound : inner.count
            let endText = String(inner[endStart..<endBound].map(\.char))
            let stepU: UInt64
            if dotRanges.count == 2 {
                let stepText = String(inner[dotRanges[1].upperBound...].map(\.char))
                guard let parsedStep = Int64(stepText), parsedStep != 0 else { return [] }
                stepU = parsedStep.magnitude
            } else {
                stepU = 1
            }

            if let a = Int64(startText), let b = Int64(endText) {
                let diff: UInt64 = b >= a
                    ? UInt64(bitPattern: b &- a)
                    : UInt64(bitPattern: a &- b)
                guard stepU > 0, diff / stepU < UInt64(limit) else { return [] }
                let count = Int(diff / stepU) + 1
                let width = max(
                    (startText.hasPrefix("0") && startText.count > 1) ? startText.count : 0,
                    (endText.hasPrefix("0") && endText.count > 1) ? endText.count : 0
                )
                var out: [[ShellAtom]] = []
                out.reserveCapacity(count)
                let stepSigned = Int64(bitPattern: stepU)
                var val = a
                for i in 0..<count {
                    let s = width > 0 ? String(format: "%0*lld", width, val) : String(val)
                    out.append(s.map { ShellAtom(char: $0, quote: .unquoted) })
                    if i + 1 < count {
                        val = a <= b ? (val &+ stepSigned) : (val &- stepSigned)
                    }
                }
                return out
            }

            if startText.count == 1, endText.count == 1,
               let aScalar = startText.unicodeScalars.first, aScalar.isASCII,
               let bScalar = endText.unicodeScalars.first, bScalar.isASCII {
                let a = Int64(aScalar.value)
                let b = Int64(bScalar.value)
                let diff: UInt64 = b >= a ? UInt64(b - a) : UInt64(a - b)
                guard stepU > 0, diff / stepU < UInt64(limit) else { return [] }
                let count = Int(diff / stepU) + 1
                var out: [[ShellAtom]] = []
                out.reserveCapacity(count)
                let stepSigned = Int64(bitPattern: stepU)
                var val = a
                for i in 0..<count {
                    if let scalar = UnicodeScalar(UInt32(val)) {
                        out.append([ShellAtom(char: Character(scalar), quote: .unquoted)])
                    }
                    if i + 1 < count {
                        val = a <= b ? (val + stepSigned) : (val - stepSigned)
                    }
                }
                return out
            }

            // Unrecognized `..` sequence syntax: fail closed.
            return []
        }
    }
}
