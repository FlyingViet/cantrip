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
        /// expansion, OR textually mentions one.
        func blockedRootForPathOrMention(_ raw: String, cwd: String?) -> BlockedRoot? {
            if let canonical = PersonalAgentFirewall.canonicalRealPath(raw, cwd: cwd, home: home, homeUsers: homeUsers),
               let root = blockedRootContaining(canonical) {
                return root
            }
            if let globRoot = patternCouldMatchBlockedRoot(raw, cwd: cwd) {
                return globRoot
            }
            return firstMentionedBlockedRoot(in: raw)
        }

        /// Returns a denial display name if `raw` touches/mentions a blocked root without satisfying
        /// `isAllowlisted`; returns `nil` when safe (either outside all blocked roots or allowlisted).
        func verifyAllowlistedPathIfBlocked(_ raw: String, cwd: String?) -> String? {
            if let globRoot = patternCouldMatchBlockedRoot(raw, cwd: cwd) {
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

        /// Checks whether a shell glob/brace pattern (`[s]cripts`, `script?`, `script*`, `{repo,other}`)
        /// could expand to match any blocked root or descendant of a blocked root.
        func patternCouldMatchBlockedRoot(_ raw: String, cwd: String?) -> BlockedRoot? {
            let hasGlob = raw.contains { $0 == "*" || $0 == "?" || $0 == "[" }
            let hasBrace = raw.contains("{") && raw.contains("}") && !raw.hasPrefix("${HOME}")
            guard hasGlob || hasBrace else { return nil }

            guard let expandedPatterns = Self.expandBraces(raw, limit: 64) else {
                // Excessive brace combinatorics: fail closed if it shares an ancestor with any blocked root.
                return blockedRoots.first
            }

            for pattern in expandedPatterns {
                guard let homeExpanded = PersonalAgentFirewall.expandLeadingHome(
                    pattern, home: home, homeUsers: homeUsers, cwd: cwd
                ) else { continue }
                let absPattern: String
                if homeExpanded.hasPrefix("/") {
                    absPattern = homeExpanded
                } else if let cwd, !cwd.isEmpty, !cwd.contains("$") {
                    absPattern = cwd == "/" ? "/" + homeExpanded : cwd + "/" + homeExpanded
                } else {
                    continue
                }
                // Canonicalize the longest literal prefix before the first glob character so
                // symlinked/case-variant parents match `blockedRoots`.
                let parts = absPattern.split(separator: "/").map(String.init)
                var literalPrefix: [String] = []
                var tailStart = 0
                for (idx, part) in parts.enumerated() {
                    if part == "." { tailStart = idx + 1; continue }
                    if part == ".." {
                        if !literalPrefix.isEmpty { literalPrefix.removeLast() }
                        tailStart = idx + 1
                        continue
                    }
                    if part.contains("*") || part.contains("?") || part.contains("[") {
                        break
                    }
                    literalPrefix.append(part)
                    tailStart = idx + 1
                }
                let resolvedPrefix: [String]
                if literalPrefix.isEmpty {
                    resolvedPrefix = []
                } else {
                    let prefixPath = "/" + literalPrefix.joined(separator: "/")
                    let realPrefix = PersonalAgentFirewall.resolveRealPath(prefixPath)
                    resolvedPrefix = realPrefix.split(separator: "/").map(String.init)
                }
                let patComponents = resolvedPrefix + Array(parts[tailStart...])

                for root in blockedRoots {
                    let rootComponents = root.canonical.split(separator: "/").map(String.init)
                    if Self.patternComponents(patComponents, couldMatchBlockedComponents: rootComponents) {
                        return root
                    }
                }
            }
            return nil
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

        private static func expandBraces(_ input: String, limit: Int) -> [String]? {
            guard let open = input.firstIndex(of: "{") else { return [input] }
            // Skip `${...}` parameter expansion (handled separately).
            if open > input.startIndex, input[input.index(before: open)] == "$" {
                return [input]
            }
            var depth = 0
            var close: String.Index?
            var commaIndices: [String.Index] = []
            var cursor = open
            while cursor < input.endIndex {
                let ch = input[cursor]
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        close = cursor
                        break
                    }
                } else if ch == ",", depth == 1 {
                    commaIndices.append(cursor)
                }
                cursor = input.index(after: cursor)
            }
            guard let close, !commaIndices.isEmpty else { return [input] }
            let prefix = String(input[..<open])
            let suffix = String(input[input.index(after: close)...])
            var options: [String] = []
            var start = input.index(after: open)
            for comma in commaIndices {
                options.append(String(input[start..<comma]))
                start = input.index(after: comma)
            }
            options.append(String(input[start..<close]))
            var results: [String] = []
            for option in options {
                guard let sub = expandBraces(prefix + option + suffix, limit: limit) else { return nil }
                results.append(contentsOf: sub)
                if results.count > limit { return nil }
            }
            return results
        }
    }
}
