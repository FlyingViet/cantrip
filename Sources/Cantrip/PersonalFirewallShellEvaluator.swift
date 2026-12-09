import Darwin
import Foundation

extension PersonalAgentFirewall {
    // MARK: - Shell Evaluation

    private static let shellInterpreters: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "fish"]
    private static let otherScriptInterpreters: Set<String> = ["node", "ruby", "perl", "php", "swift", "deno", "bun"]
    private static let readOnlyCommands: Set<String> = [
        "cat", "head", "tail", "wc", "nl", "ls", "stat", "file", "readlink", "realpath",
        "md5", "shasum", "sha256sum", "cksum", "grep", "egrep", "fgrep", "rg",
        "diff", "cmp", "comm", "cut", "uniq", "jq", "bat", "less", "more", "test", "[",
        "sort", "sed",
    ]
    private static let controlKeywords: Set<String> = ["if", "then", "else", "elif", "do", "while", "until", "!", "{"]
    private static let pythonSafeShortFlags: Set<Character> = ["B", "E", "I", "O", "P", "S", "s", "u", "v", "b", "d", "q", "R"]
    private static let shellSafeShortFlags: Set<Character> = ["e", "u", "x", "v", "f", "n", "l", "p"]

    private enum ShellToken {
        case word(ShellWord)
        case outputRedirect(target: ShellWord?)
        case inputRedirect(target: ShellWord?)
        case hereString(value: String)
        case heredocMarker(index: Int)
        case fdDup
    }

    static func evaluateShellRequest(
        _ request: CantripHomeActionRequest,
        baseCwd: String,
        env: ResolvedEnvironment
    ) -> String? {
        if request.taskInput {
            for rawPath in request.paths {
                if let root = env.blockedRootForPathOrMention(rawPath, cwd: baseCwd) {
                    return root.displayName
                }
            }
            if let root = env.firstMentionedBlockedRoot(in: request.command) {
                return root.displayName
            }
            if let root = env.blockedRootContaining(baseCwd) {
                return root.displayName
            }
            return nil
        }

        // If the backend gave no command string, we cannot verify read/execute safety (fail closed).
        let trimmedCommand = request.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCommand.isEmpty {
            for rawPath in request.paths {
                if let violation = env.verifyAllowlistedPathIfBlocked(rawPath, cwd: baseCwd) {
                    return violation
                }
                if let root = env.blockedRootForPathOrMention(rawPath, cwd: baseCwd) {
                    return root.displayName
                }
            }
            if let root = env.blockedRootContaining(baseCwd) {
                return root.displayName
            }
            return nil
        }

        // Collect strictly-quoted words from `request.command` (tokens with zero unquoted glob/brace
        // expansion) so backend `possiblePaths` echoes of quoted JSON data aren't misclassified as
        // unquoted glob/brace patterns. `firstMentionedBlockedRoot` & `canonicalRealPath` still run.
        let quotedOnlyCommandWords = strictlyQuotedShellWordTexts(in: request.command)

        // Verify backend-reported paths (e.g. Copilot SDK `possiblePaths`).
        for rawPath in request.paths {
            let checkPatterns = !quotedOnlyCommandWords.contains(rawPath)
            if let violation = env.verifyAllowlistedPathIfBlocked(rawPath, cwd: baseCwd, checkPatterns: checkPatterns) {
                return violation
            }
        }

        // Base working directory inside a blocked root must itself be allowlisted.
        if let root = env.blockedRootContaining(baseCwd) {
            let rawBase = request.cwd ?? baseCwd
            if !env.isAllowlisted(rawPath: rawBase, canonicalPath: baseCwd, blockedRoot: root) {
                return root.displayName
            }
        }

        return evaluateShellCommand(request.command, cwd: baseCwd, env: env, depth: 0)
    }

    /// Returns word texts that appear ONLY as tokens without unquoted glob/brace characters in `command`.
    /// If the same text also appears with unquoted pattern syntax anywhere in `command`, it is excluded.
    private static func strictlyQuotedShellWordTexts(in command: String) -> Set<String> {
        let split = ShellCommandText.splitHeredocs(command)
        var quotedOnly = Set<String>()
        var hasUnquoted = Set<String>()
        for segment in ShellCommandText.scopedSegments(of: split.code) {
            for token in tokenizeSegment(segment.text) {
                let word: ShellWord
                switch token {
                case .word(let w): word = w
                case .outputRedirect(let w?), .inputRedirect(let w?): word = w
                default: continue
                }
                if word.hasUnquotedPattern {
                    hasUnquoted.insert(word.text)
                } else {
                    quotedOnly.insert(word.text)
                }
            }
        }
        return quotedOnly.subtracting(hasUnquoted)
    }

    private static func evaluateShellCommand(
        _ command: String,
        cwd: String?,
        env: ResolvedEnvironment,
        depth: Int
    ) -> String? {
        if depth >= 4 {
            // Fail closed when shell nesting exceeds maximum verification depth.
            return cwd.flatMap { env.blockedRootContaining($0)?.displayName }
                ?? env.firstMentionedBlockedRoot(in: command)?.displayName
                ?? env.blockedRoots.first?.displayName
        }

        let split = ShellCommandText.splitHeredocs(command)

        // Reject command substitution concatenated directly onto a blocked-root path token
        // (including across quotes, e.g. `pack/"$(echo ../blocked.py)"`), while allowing ordinary
        // command substitutions separated by whitespace (e.g. `helper.py $(date)`).
        if let root = env.firstConcatenatedSubstitutionBlockedRoot(in: split.code) {
            return root.displayName
        }

        let segments = ShellCommandText.scopedSegments(of: split.code)
        let tokenizedSegments = segments.map { tokenizeSegment($0.text) }

        // Track the set of possible working directories per subshell depth so conditional or
        // failing `cd` / `pushd` commands cannot desync the firewall from the real shell state.
        func appendUnique(_ list: inout [String?], _ value: String?) {
            if !list.contains(value) { list.append(value) }
        }
        func mergeUnique(_ base: [String?], _ extra: [String?]) -> [String?] {
            var out = base
            for item in extra { appendUnique(&out, item) }
            return out
        }

        var dirStack: [[String?]] = [[cwd]]
        // Snapshots of possible cwds saved when entering an `&&`/`||` conditional chain at each depth
        // so that when `;` or `\n` ends the chain, skipped-branch cwds are preserved.
        var chainBaseStack: [[String?]] = [[cwd]]
        var segmentCwds: [[String?]] = []
        var segmentNames: [String] = []
        var everEnteredBlocked = cwd.flatMap { env.blockedRootContaining($0) } != nil

        for (index, segment) in segments.enumerated() {
            while dirStack.count > segment.depth + 1 { dirStack.removeLast() }
            while dirStack.count < segment.depth + 1 { dirStack.append(dirStack.last ?? [nil]) }
            while chainBaseStack.count > segment.depth + 1 { chainBaseStack.removeLast() }
            while chainBaseStack.count < segment.depth + 1 { chainBaseStack.append(dirStack[chainBaseStack.count]) }

            let hereList = dirStack[segment.depth]
            segmentCwds.append(hereList)
            if hereList.contains(where: { $0.flatMap { env.blockedRootContaining($0) } != nil }) {
                everEnteredBlocked = true
            }

            let extracted = extractWords(from: tokenizedSegments[index])
            let words = extracted.commandWords.map(\.text)
            let name = words.first.map(ShellCommandText.baseName) ?? ""
            segmentNames.append(name)

            if (name == "cd" || name == "pushd"), !["|", "&"].contains(segment.separator) {
                let target = words.dropFirst().first { !$0.hasPrefix("-") || $0 == "-" }
                var resolvedTargets: [String?] = []
                for here in hereList {
                    if let target {
                        if target == "-" {
                            appendUnique(&resolvedTargets, nil)
                        } else if let nextDir = canonicalRealPath(target, cwd: here, home: env.home, homeUsers: env.homeUsers) {
                            appendUnique(&resolvedTargets, nextDir)
                            if env.blockedRootContaining(nextDir) != nil {
                                everEnteredBlocked = true
                            }
                        } else {
                            appendUnique(&resolvedTargets, nil)
                        }
                    } else {
                        appendUnique(&resolvedTargets, env.canonicalHome)
                    }
                }
                switch segment.separator {
                case "||":
                    // The RHS of `||` runs only when `cd` failed, so cwd stays in `hereList`.
                    dirStack[segment.depth] = hereList
                case "&&":
                    // The RHS of `&&` runs only when `cd` succeeded.
                    let next = resolvedTargets.isEmpty ? [nil] : resolvedTargets
                    dirStack[segment.depth] = next
                    chainBaseStack[segment.depth] = mergeUnique(chainBaseStack[segment.depth], next)
                default:
                    // Across `;` or newline, `cd` may have failed or been skipped by an earlier `&&`.
                    dirStack[segment.depth] = mergeUnique(
                        mergeUnique(chainBaseStack[segment.depth], hereList),
                        resolvedTargets
                    )
                }
            }

            // When a `;` or newline closes a conditional chain, merge saved pre-chain cwds and reset base.
            if [";", "\n"].contains(segment.separator) {
                let merged = mergeUnique(dirStack[segment.depth], chainBaseStack[segment.depth])
                if name != "cd" && name != "pushd" {
                    dirStack[segment.depth] = merged
                }
                chainBaseStack[segment.depth] = dirStack[segment.depth]
            } else if !["&&", "||"].contains(segment.separator) {
                chainBaseStack[segment.depth] = dirStack[segment.depth]
            }
        }

        // Validate every heredoc body: shell-fed heredocs recurse; all other heredocs may not mention blocked roots.
        var checkedHeredocs = Set<Int>()
        for (index, tokens) in tokenizedSegments.enumerated() {
            let markers = tokens.compactMap { token -> Int? in
                if case .heredocMarker(let idx) = token { return idx }
                return nil
            }
            guard !markers.isEmpty else { continue }
            var reader = index
            while ["cat", "tee"].contains(segmentNames[reader]),
                  segments[reader].separator == "|",
                  reader + 1 < segments.count {
                reader += 1
            }
            let readerIsShell = shellInterpreters.contains(segmentNames[reader])
                || segmentNames[reader] == "source"
                || segmentNames[reader] == "."
            for idx in markers where idx < split.heredocs.count {
                checkedHeredocs.insert(idx)
                let body = split.heredocs[idx]
                if readerIsShell {
                    for readerCwd in segmentCwds[reader] {
                        if let violation = evaluateShellCommand(body, cwd: readerCwd, env: env, depth: depth + 1) {
                            return violation
                        }
                    }
                } else if let mentioned = env.firstMentionedBlockedRoot(in: body) {
                    return mentioned.displayName
                }
            }
        }
        for (idx, body) in split.heredocs.enumerated() where !checkedHeredocs.contains(idx) {
            if let mentioned = env.firstMentionedBlockedRoot(in: body) {
                return mentioned.displayName
            }
        }

        // Evaluate each segment in order against every possible cwd for that segment.
        var enteredBlockedSoFar = cwd.flatMap { env.blockedRootContaining($0) } != nil
        for index in segments.indices {
            let hereList = segmentCwds[index]
            let tokens = tokenizedSegments[index]
            let extracted = extractWords(from: tokens)
            let cmdWordTokens = extracted.commandWords
            let cmdWords = cmdWordTokens.map(\.text)
            let firstName = cmdWords.first.map(ShellCommandText.baseName) ?? ""
            let anyHereBlockedRoot = hereList.compactMap { $0.flatMap { env.blockedRootContaining($0) } }.first
            if anyHereBlockedRoot != nil { enteredBlockedSoFar = true }

            // Track if any segment in this command had an unknown cwd after entering a blocked root.
            if enteredBlockedSoFar, hereList.contains(where: { $0 == nil }) {
                return anyHereBlockedRoot?.displayName ?? env.blockedRoots.first?.displayName
            }

            // 1. Check all assignments (including `CDPATH` ancestor checks and `export`/`declare` assignments).
            for (varName, valueWord) in extracted.assignments {
                if let violation = verifyAssignment(name: varName, value: valueWord, hereList: hereList, env: env) {
                    return violation
                }
            }
            if ["export", "declare", "local", "typeset", "readonly"].contains(firstName) {
                for argWord in cmdWordTokens.dropFirst() {
                    if let (varName, valueWord) = splitAssignmentWord(argWord) {
                        if let violation = verifyAssignment(name: varName, value: valueWord, hereList: hereList, env: env) {
                            return violation
                        }
                    }
                }
            }

            // 2. Strictly block ALL output or read-write redirections into any blocked root
            //    (and fail closed on unresolvable/missing redirect targets when inside or after a blocked root).
            for token in tokens {
                if case .outputRedirect(let target) = token {
                    guard let target else {
                        if let root = anyHereBlockedRoot ?? (enteredBlockedSoFar ? env.blockedRoots.first : nil) {
                            return root.displayName
                        }
                        // A targetless redirect followed by another segment touching a blocked root fails closed.
                        if env.firstMentionedBlockedRoot(in: split.code) != nil {
                            return env.firstMentionedBlockedRoot(in: split.code)?.displayName
                        }
                        continue
                    }
                    for here in hereList {
                        if let root = env.blockedRootForPathOrMention(target, cwd: here) {
                            return root.displayName
                        }
                        if anyHereBlockedRoot != nil || enteredBlockedSoFar {
                            // Fail closed when target cannot be resolved cleanly outside all blocked roots
                            // (e.g. `> "$PWD/../blocked"`, `> ~-/../blocked`, `> "$X"`).
                            guard let resolved = canonicalRealPath(target.text, cwd: here, home: env.home, homeUsers: env.homeUsers) else {
                                return anyHereBlockedRoot?.displayName ?? env.blockedRoots.first?.displayName
                            }
                            if let root = env.blockedRootContaining(resolved) {
                                return root.displayName
                            }
                        }
                    }
                }
            }

            // 3. Input redirections (`<`) into a blocked root must resolve to an allowlisted path.
            var inputRedirectTouchedBlocked = false
            for token in tokens {
                if case .inputRedirect(let target) = token {
                    guard let target else {
                        if let root = anyHereBlockedRoot { return root.displayName }
                        continue
                    }
                    for here in hereList {
                        if let violation = env.verifyAllowlistedPathIfBlocked(target, cwd: here) {
                            return violation
                        }
                        if anyHereBlockedRoot != nil || enteredBlockedSoFar,
                           canonicalRealPath(target.text, cwd: here, home: env.home, homeUsers: env.homeUsers) == nil {
                            return anyHereBlockedRoot?.displayName ?? env.blockedRoots.first?.displayName
                        }
                        if env.blockedRootForPathOrMention(target, cwd: here) != nil {
                            inputRedirectTouchedBlocked = true
                        }
                    }
                }
            }

            // 4. Here-strings (`<<<`): recurse when fed to a shell interpreter; otherwise reject blocked mentions.
            let hereStringIsShell = shellInterpreters.contains(firstName) || firstName == "source" || firstName == "."
            for token in tokens {
                if case .hereString(let value) = token {
                    if hereStringIsShell {
                        for here in hereList {
                            if let violation = evaluateShellCommand(value, cwd: here, env: env, depth: depth + 1) {
                                return violation
                            }
                        }
                    } else if let root = env.firstMentionedBlockedRoot(in: value) {
                        return root.displayName
                    }
                }
            }

            guard !cmdWords.isEmpty else { continue }

            // 5. Handle `cd` / `pushd` / `popd`.
            if firstName == "popd" {
                if enteredBlockedSoFar || everEnteredBlocked {
                    return anyHereBlockedRoot?.displayName ?? env.blockedRoots.first?.displayName
                }
                continue
            }
            if firstName == "cd" || firstName == "pushd" {
                let targetToken = cmdWordTokens.dropFirst().first { !$0.text.hasPrefix("-") || $0.text == "-" }
                if let targetToken {
                    let target = targetToken.text
                    if target == "-" {
                        if enteredBlockedSoFar || everEnteredBlocked {
                            return anyHereBlockedRoot?.displayName ?? env.blockedRoots.first?.displayName
                        }
                        continue
                    }
                    for here in hereList {
                        if let violation = env.verifyAllowlistedPathIfBlocked(targetToken, cwd: here) {
                            return violation
                        }
                        if let nextDir = canonicalRealPath(target, cwd: here, home: env.home, homeUsers: env.homeUsers),
                           env.blockedRootContaining(nextDir) != nil {
                            enteredBlockedSoFar = true
                        } else if anyHereBlockedRoot != nil,
                                  canonicalRealPath(target, cwd: here, home: env.home, homeUsers: env.homeUsers) == nil {
                            return anyHereBlockedRoot?.displayName
                        }
                    }
                }
                continue
            }

            // 6. Evaluate segment against every possible cwd.
            for here in hereList {
                let hereBlockedRoot = here.flatMap { env.blockedRootContaining($0) }

                // Always unwrap `bash -c` / `eval` unconditionally so symlinks inside nested scripts are caught.
                if let nestedResult = evaluateNestedShellIfPresent(
                    cmdWordTokens: cmdWordTokens,
                    here: here,
                    hereBlockedRoot: hereBlockedRoot,
                    env: env,
                    depth: depth
                ) {
                    switch nestedResult {
                    case .violation(let name): return name
                    case .handledCleanly: continue
                    }
                }

                // Check whether this segment touches any blocked root at all.
                let wordsTouchBlocked = cmdWordTokens.contains { wordTouchesOrMentionsBlocked($0, cwd: here, env: env) }
                guard wordsTouchBlocked || hereBlockedRoot != nil || inputRedirectTouchedBlocked else {
                    continue
                }

                // Enforce strict allowlist operation modes for any segment touching a blocked root.
                if let violation = evaluateBlockedTouchingCommand(
                    cmdWordTokens: cmdWordTokens,
                    here: here,
                    hereBlockedRoot: hereBlockedRoot,
                    wordsTouchBlocked: wordsTouchBlocked,
                    inputRedirectTouchedBlocked: inputRedirectTouchedBlocked,
                    env: env,
                    depth: depth
                ) {
                    return violation
                }
            }
        }

        return nil
    }

    private static func verifyAssignment(
        name: String,
        value: ShellWord,
        hereList: [String?],
        env: ResolvedEnvironment
    ) -> String? {
        // Because bash strips quotes on scalar assignment RHS, any later unquoted `$VAR` undergoes
        // IFS word-splitting + pathname globbing on the stored string.
        // - Non-JSON assignments ALWAYS check `value.text` with full pattern matching (`checkPatterns: true`).
        // - Strictly quoted JSON payloads (`PAYLOAD='[{...},...]'`) skip whole-string brace expansion
        //   only, while STILL checking `firstMentionedBlockedRoot` + `canonicalRealPath` AND scanning
        //   every whitespace/JSON-leaf token for glob patterns (`*`, `?`, `[`) against blocked roots.
        let isStrictlyQuotedJSON = !value.hasUnquotedPattern
            && ResolvedEnvironment.isJSONObjectOrObjectArray(value.text)
        let jsonLeafTokens: [String]
        if isStrictlyQuotedJSON {
            var tokens: [String] = []
            for leaf in ResolvedEnvironment.jsonStringLeaves(in: value.text) {
                for piece in leaf.split(whereSeparator: \.isWhitespace) {
                    let s = String(piece)
                    if s.contains("*") || s.contains("?") || s.contains("[") {
                        tokens.append(s)
                    }
                }
            }
            jsonLeafTokens = tokens
        } else {
            jsonLeafTokens = []
        }

        for here in hereList {
            if isStrictlyQuotedJSON {
                if let root = env.blockedRootForPathOrMention(value.text, cwd: here, checkPatterns: false) {
                    return root.displayName
                }
                for token in jsonLeafTokens {
                    if let root = env.patternCouldMatchBlockedRoot(token, cwd: here) {
                        return root.displayName
                    }
                }
            } else {
                if let root = env.blockedRootForPathOrMention(value.text, cwd: here, checkPatterns: true) {
                    return root.displayName
                }
            }
            if name == "CDPATH" {
                for entry in value.text.split(separator: ":", omittingEmptySubsequences: false).map(String.init) {
                    let candidate = entry.isEmpty ? (here ?? env.home) : entry
                    guard let resolved = canonicalRealPath(candidate, cwd: here, home: env.home, homeUsers: env.homeUsers) else {
                        return env.blockedRoots.first?.displayName
                    }
                    if let root = env.blockedRootContaining(resolved) ?? env.blockedRootDescendantOf(resolved) {
                        return root.displayName
                    }
                }
            }
        }
        return nil
    }

    private static func verifyAssignment(
        name: String,
        value: String,
        hereList: [String?],
        env: ResolvedEnvironment
    ) -> String? {
        verifyAssignment(name: name, value: ShellWord(unquotedLiteral: value), hereList: hereList, env: env)
    }

    private static func splitAssignmentWord(_ word: ShellWord) -> (name: String, value: ShellWord)? {
        guard let eqIdx = word.atoms.firstIndex(where: { $0.char == "=" }) else { return nil }
        let name = String(word.atoms[..<eqIdx].map(\.char))
        guard isEnvVarName(name) else { return nil }
        return (name, ShellWord(atoms: Array(word.atoms[(eqIdx + 1)...])))
    }

    private enum NestedShellResult {
        case violation(String)
        case handledCleanly
    }

    /// Detects `bash -c <script>`, `sh -ec <script>`, `eval <script>` (directly or under safe wrappers)
    /// and evaluates the inner script recursively. Returns `nil` if the command is not a nested shell eval.
    private static func evaluateNestedShellIfPresent(
        cmdWordTokens: [ShellWord],
        here: String?,
        hereBlockedRoot: BlockedRoot?,
        env: ResolvedEnvironment,
        depth: Int
    ) -> NestedShellResult? {
        let cmdWords = cmdWordTokens.map(\.text)
        let inner: [String]
        switch unwrapSafeWrappers(cmdWordTokens, cwd: here, env: env) {
        case .unwrapped(let words):
            guard !words.isEmpty else { return nil }
            inner = words.map(\.text)
        case .rejected(let violation):
            if let violation { return .violation(violation) }
            // Even when a wrapper used an unknown/combined flag (e.g. `env -vu cat sh -c '...'`),
            // inspect any embedded shell invocation so external-symlink scripts cannot slip past.
            for (idx, word) in cmdWords.enumerated() {
                let name = ShellCommandText.baseName(word)
                if name == "eval", idx + 1 < cmdWords.count {
                    let joined = cmdWords[(idx + 1)...].joined(separator: " ")
                    if let v = evaluateShellCommand(joined, cwd: here, env: env, depth: depth + 1) {
                        return .violation(v)
                    }
                } else if shellInterpreters.contains(name), idx + 1 < cmdWords.count {
                    let subArgs = Array(cmdWords[(idx + 1)...])
                    if let flagIndex = shellCommandFlagIndex(subArgs) {
                        var scriptIdx = flagIndex + 1
                        if scriptIdx < subArgs.count, subArgs[scriptIdx] == "--" { scriptIdx += 1 }
                        if scriptIdx < subArgs.count,
                           let v = evaluateShellCommand(subArgs[scriptIdx], cwd: here, env: env, depth: depth + 1) {
                            return .violation(v)
                        }
                    }
                }
            }
            return nil
        }
        guard let first = inner.first else { return nil }
        let exe = ShellCommandText.baseName(first)
        let args = Array(inner.dropFirst())

        if exe == "eval" {
            let joined = args.joined(separator: " ")
            if let violation = evaluateShellCommand(joined, cwd: here, env: env, depth: depth + 1) {
                return .violation(violation)
            }
            return .handledCleanly
        }

        if shellInterpreters.contains(exe) {
            // Check any `--rcfile` / `--init-file` argument against blocked roots too.
            for (idx, arg) in args.enumerated() where (arg == "--rcfile" || arg == "--init-file") && idx + 1 < args.count {
                if let violation = env.verifyAllowlistedPathIfBlocked(args[idx + 1], cwd: here) {
                    return .violation(violation)
                }
            }
            if let flagIndex = shellCommandFlagIndex(args) {
                var scriptIndex = flagIndex + 1
                if scriptIndex < args.count, args[scriptIndex] == "--" {
                    scriptIndex += 1
                }
                guard scriptIndex < args.count else {
                    if let root = hereBlockedRoot ?? firstBlockedRoot(in: cmdWords, cwd: here, env: env) {
                        return .violation(root.displayName)
                    }
                    return .handledCleanly
                }
                // Reject outer positional args after `-c [--] <script>` that touch/mention a blocked root
                // because the inner script could mutate `"$1"` or traverse from it.
                let trailingArgs = Array(args[(scriptIndex + 1)...])
                for arg in trailingArgs {
                    if let root = env.blockedRootForPathOrMention(arg, cwd: here) {
                        return .violation(root.displayName)
                    }
                }
                if let violation = evaluateShellCommand(args[scriptIndex], cwd: here, env: env, depth: depth + 1) {
                    return .violation(violation)
                }
                return .handledCleanly
            }
        }

        return nil
    }

    private static func evaluateBlockedTouchingCommand(
        cmdWordTokens: [ShellWord],
        here: String?,
        hereBlockedRoot: BlockedRoot?,
        wordsTouchBlocked: Bool,
        inputRedirectTouchedBlocked: Bool,
        env: ResolvedEnvironment,
        depth: Int
    ) -> String? {
        let cmdWords = cmdWordTokens.map(\.text)
        let fallbackRoot = hereBlockedRoot
            ?? firstBlockedRoot(in: cmdWordTokens, cwd: here, env: env)
            ?? env.blockedRoots.first!

        // Unwrap safe wrappers (strict allowlist of safe flags only).
        let innerTokens: [ShellWord]
        switch unwrapSafeWrappers(cmdWordTokens, cwd: here, env: env) {
        case .unwrapped(let words):
            guard !words.isEmpty else { return fallbackRoot.displayName }
            innerTokens = words
        case .rejected(let violation):
            return violation ?? fallbackRoot.displayName
        }
        let inner = innerTokens.map(\.text)

        let exe = ShellCommandText.baseName(inner[0])

        // If `bash -c` or `eval` appeared after wrapper unwrapping, recurse.
        if exe == "eval" {
            let joined = inner.dropFirst().joined(separator: " ")
            return evaluateShellCommand(joined, cwd: here, env: env, depth: depth + 1)
        }
        if shellInterpreters.contains(exe), let flagIndex = shellCommandFlagIndex(Array(inner.dropFirst())) {
            let args = Array(inner.dropFirst())
            var scriptIndex = flagIndex + 1
            if scriptIndex < args.count, args[scriptIndex] == "--" { scriptIndex += 1 }
            guard scriptIndex < args.count else { return fallbackRoot.displayName }
            for arg in args[(scriptIndex + 1)...] {
                if let root = env.blockedRootForPathOrMention(arg, cwd: here) {
                    return root.displayName
                }
            }
            return evaluateShellCommand(args[scriptIndex], cwd: here, env: env, depth: depth + 1)
        }

        // Mode 4: Non-blocked command reading an allowlisted file strictly via `<` input redirection.
        if !wordsTouchBlocked && hereBlockedRoot == nil && inputRedirectTouchedBlocked {
            if exe == "xargs" { return fallbackRoot.displayName }
            return nil
        }

        // When executing inside an allowlisted directory, reject any bare globs, braces, unexpanded
        // variables, or unverifiable tilde tokens in arguments (e.g. `cat *`, `cat "$X"`, `cat ~-`).
        if hereBlockedRoot != nil {
            for word in inner.dropFirst() {
                if word.contains("$") || word.contains("`") || word.contains("*")
                    || word.contains("?") || word.contains("[") || word.contains("]")
                    || word.contains("{") || word.contains("}") {
                    return fallbackRoot.displayName
                }
                if word.hasPrefix("~"),
                   expandLeadingHome(word, home: env.home, homeUsers: env.homeUsers, cwd: here) == nil {
                    return fallbackRoot.displayName
                }
            }
        }

        // Every word in `inner` that resolves into or textually mentions a blocked root must be
        // a clean allowlisted path (never arbitrary inline code, traversal, globs, or non-allowlisted paths).
        for word in innerTokens {
            if let violation = verifyCommandWordIfBlocked(word, cwd: here, env: env) {
                return violation
            }
        }

        // Mode 1: Direct execution of an allowlisted script (`~/project/scripts/helper.py ...`).
        if looksLikePath(inner[0]) || (hereBlockedRoot != nil && isExecutableFileCandidate(inner[0], cwd: here)) {
            if let resolvedExe = canonicalRealPath(inner[0], cwd: here, home: env.home, homeUsers: env.homeUsers),
               let root = env.blockedRootContaining(resolvedExe),
               env.isAllowlisted(rawPath: inner[0], canonicalPath: resolvedExe, blockedRoot: root) {
                if hasOutputFlagTargetingBlocked(Array(inner.dropFirst()), cwd: here, env: env) {
                    return root.displayName
                }
                return nil
            }
        }

        // Mode 2: Script interpreter executing an allowlisted script file (no inline `-c`/`-e`/`-m`/`-i`).
        if isPythonInterpreter(exe) {
            if let scriptArg = safePythonScriptPath(Array(inner.dropFirst())),
               isAllowlistedBlockedPath(scriptArg, cwd: here, env: env),
               !hasOutputFlagTargetingBlocked(Array(inner.dropFirst()), cwd: here, env: env) {
                return nil
            }
            return fallbackRoot.displayName
        }

        if shellInterpreters.contains(exe) {
            if let scriptArg = safeShellScriptPath(Array(inner.dropFirst()), cwd: here, env: env),
               isAllowlistedBlockedPath(scriptArg, cwd: here, env: env) {
                return nil
            }
            return fallbackRoot.displayName
        }

        if exe == "source" || exe == "." {
            if inner.count >= 2, isAllowlistedBlockedPath(inner[1], cwd: here, env: env) {
                return nil
            }
            return fallbackRoot.displayName
        }

        if otherScriptInterpreters.contains(exe) {
            if let scriptArg = safeGenericInterpreterScriptPath(Array(inner.dropFirst())),
               isAllowlistedBlockedPath(scriptArg, cwd: here, env: env) {
                return nil
            }
            return fallbackRoot.displayName
        }

        // Mode 3: Strictly read-only inspection commands on allowlisted paths.
        if readOnlyCommands.contains(exe) {
            let args = Array(inner.dropFirst())
            if isSafeReadOnlyInvocation(exe: exe, args: args) {
                return nil
            }
            return fallbackRoot.displayName
        }

        // Fail closed for every other command (writes, deletes, moves, copies, archivers, git, find, echo, etc.).
        return fallbackRoot.displayName
    }

    // MARK: - Wrapper Unwrapping & Interpreter / Read-Only Validators

    private enum UnwrapResult {
        case unwrapped([ShellWord])
        case rejected(String?)
    }

    private static func unwrapSafeWrappers(
        _ words: [ShellWord],
        cwd: String?,
        env: ResolvedEnvironment
    ) -> UnwrapResult {
        var current = words
        while let first = current.first {
            let name = ShellCommandText.baseName(first.text)
            var rest = Array(current.dropFirst())
            switch name {
            case "xargs", "sudo", "doas", "su":
                return .rejected(nil)

            case "env":
                // Strict flag allowlist to prevent `-vu`/`-iu`/`-P`/`-C`/`-S` argument desync.
                while let nextWord = rest.first {
                    let next = nextWord.text
                    if next == "--" {
                        rest.removeFirst()
                        break
                    }
                    if next == "-i" || next == "-0" || next == "--ignore-environment" || next == "--null" {
                        rest.removeFirst()
                        continue
                    }
                    if next == "-u" || next == "--unset" {
                        rest.removeFirst()
                        guard let val = rest.first else { return .rejected(nil) }
                        if let root = env.blockedRootForPathOrMention(val, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    if next.hasPrefix("--unset=") {
                        if let valWord = flagEqualsValueWord(nextWord),
                           let root = env.blockedRootForPathOrMention(valWord, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    if next.hasPrefix("-") {
                        return .rejected(nil) // Fail closed on any other flag (-C, -S, -P, -vu, etc.).
                    }
                    if let (varName, valWord) = splitAssignmentWord(nextWord) {
                        if let violation = verifyAssignment(name: varName, value: valWord, hereList: [cwd], env: env) {
                            return .rejected(violation)
                        }
                        rest.removeFirst()
                        continue
                    }
                    break
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "exec":
                // Handle `-a <argv0>` explicitly so `<argv0>` cannot disguise the real executable.
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if flag == "-l" || flag == "-c" {
                        rest.removeFirst()
                        continue
                    }
                    if flag == "-a" {
                        rest.removeFirst()
                        guard let argv0 = rest.first else { return .rejected(nil) }
                        if let root = env.blockedRootForPathOrMention(argv0, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "timeout", "gtimeout":
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if ["--preserve-status", "--foreground", "-v", "--verbose"].contains(flag) {
                        rest.removeFirst()
                        continue
                    }
                    if ["-k", "-s", "--kill-after", "--signal"].contains(flag) {
                        rest.removeFirst()
                        guard let val = rest.first else { return .rejected(nil) }
                        if let root = env.blockedRootForPathOrMention(val, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    if flag.hasPrefix("--kill-after=") || flag.hasPrefix("--signal=") {
                        if let valWord = flagEqualsValueWord(flagWord),
                           let root = env.blockedRootForPathOrMention(valWord, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                if let root = env.blockedRootForPathOrMention(rest[0], cwd: cwd) {
                    return .rejected(root.displayName)
                }
                rest.removeFirst() // duration
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "nice":
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if flag == "-n" || flag == "--adjustment" {
                        rest.removeFirst()
                        guard let val = rest.first else { return .rejected(nil) }
                        if let root = env.blockedRootForPathOrMention(val, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    if flag.hasPrefix("--adjustment=") {
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "arch":
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if ["-arm64", "-x86_64", "-64", "-32"].contains(flag) {
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "caffeinate":
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if ["-i", "-d", "-m", "-s", "-u"].contains(flag) {
                        rest.removeFirst()
                        continue
                    }
                    if flag == "-w" || flag == "-t" {
                        rest.removeFirst()
                        guard let val = rest.first else { return .rejected(nil) }
                        if let root = env.blockedRootForPathOrMention(val, cwd: cwd) {
                            return .rejected(root.displayName)
                        }
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "nohup", "command", "time":
                while let flagWord = rest.first, flagWord.text.hasPrefix("-") {
                    let flag = flagWord.text
                    if flag == "--" { rest.removeFirst(); break }
                    if flag == "-p", name != "nohup" {
                        rest.removeFirst()
                        continue
                    }
                    return .rejected(nil)
                }
                guard !rest.isEmpty else { return .rejected(nil) }
                current = rest

            case "cantrip":
                // Support `cantrip secret run <item...> -- <wrapped command>`.
                guard rest.count >= 4, rest[0].text == "secret", rest[1].text == "run",
                      let dashDash = rest.firstIndex(where: { $0.text == "--" }),
                      dashDash + 1 < rest.count else {
                    return .unwrapped(current)
                }
                for preArg in rest[..<dashDash] {
                    if let root = env.blockedRootForPathOrMention(preArg, cwd: cwd) {
                        return .rejected(root.displayName)
                    }
                }
                current = Array(rest[(dashDash + 1)...])

            default:
                return .unwrapped(current)
            }
        }
        return .unwrapped(current)
    }

    private static func isPythonInterpreter(_ exe: String) -> Bool {
        if exe == "python" || exe == "python3" { return true }
        guard exe.hasPrefix("python3.") else { return false }
        let suffix = exe.dropFirst("python3.".count)
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }

    private static func safePythonScriptPath(_ args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                index += 1
                break
            }
            if arg == "-" { return nil } // Stdin execution is not an allowlisted file.
            guard arg.hasPrefix("-") else { break }
            if arg == "-W" || arg == "-X" {
                index += 2
                continue
            }
            if arg.hasPrefix("-W") || arg.hasPrefix("-X") || arg.hasPrefix("--check-hash-based-pycs=") {
                index += 1
                continue
            }
            if arg == "--check-hash-based-pycs" {
                index += 2
                continue
            }
            if !arg.hasPrefix("--") {
                let letters = arg.dropFirst()
                guard !letters.isEmpty, letters.allSatisfy({ pythonSafeShortFlags.contains($0) }) else {
                    return nil // Rejects -c, -m, -i, and any unknown flag.
                }
                index += 1
                continue
            }
            return nil
        }
        guard index < args.count else { return nil }
        return args[index]
    }

    private static func shellCommandFlagIndex(_ args: [String]) -> Int? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" { return nil }
            if arg == "-o" || arg == "+o" || arg == "--rcfile" || arg == "--init-file" {
                index += 2
                continue
            }
            guard arg.hasPrefix("-") || arg.hasPrefix("+") else { return nil }
            if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("c") {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func safeShellScriptPath(_ args: [String], cwd: String?, env: ResolvedEnvironment) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                index += 1
                break
            }
            if arg == "-" { return nil }
            guard arg.hasPrefix("-") else { break }
            if arg == "-o" || arg == "+o" {
                guard index + 1 < args.count,
                      env.blockedRootForPathOrMention(args[index + 1], cwd: cwd) == nil else {
                    return nil
                }
                index += 2
                continue
            }
            if arg == "--norc" || arg == "--noprofile" {
                index += 1
                continue
            }
            if !arg.hasPrefix("--") {
                let letters = arg.dropFirst()
                guard !letters.isEmpty, letters.allSatisfy({ shellSafeShortFlags.contains($0) }) else {
                    return nil // Rejects -c, -s, etc.
                }
                index += 1
                continue
            }
            return nil
        }
        guard index < args.count else { return nil }
        return args[index]
    }

    private static func safeGenericInterpreterScriptPath(_ args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                index += 1
                break
            }
            if arg == "-" || arg.hasPrefix("-") {
                return nil // Reject inline/eval/in-place flags (-e, -p, -c, -i, -r, -m, etc.).
            }
            break
        }
        guard index < args.count else { return nil }
        return args[index]
    }

    private static func isSafeReadOnlyInvocation(exe: String, args: [String]) -> Bool {
        switch exe {
        case "sort":
            for arg in args {
                if arg == "-o" || arg == "--output" || arg.hasPrefix("--output=") { return false }
                if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("o") { return false }
            }
            return true

        case "uniq":
            // POSIX `uniq [options] [input [output]]` writes to its 2nd positional operand.
            var positional = 0
            var afterOptions = false
            var index = 0
            while index < args.count {
                let arg = args[index]
                if !afterOptions {
                    if arg == "--" {
                        afterOptions = true
                        index += 1
                        continue
                    }
                    if arg == "-f" || arg == "-s" || arg == "-w"
                        || arg == "--skip-fields" || arg == "--skip-chars" || arg == "--check-chars" {
                        index += 2
                        continue
                    }
                    if arg.hasPrefix("-"), arg.count > 1 {
                        index += 1
                        continue
                    }
                }
                positional += 1
                if positional > 1 { return false }
                index += 1
            }
            return true

        case "diff":
            // Recursive `diff -r` follows symlinks inside allowlisted directories on macOS.
            for arg in args {
                if arg == "--" { break }
                if arg == "--recursive" || arg == "-r" { return false }
                if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("r") { return false }
            }
            return true

        case "rg":
            for arg in args {
                if arg == "--" { break }
                if arg == "--pre" || arg.hasPrefix("--pre=")
                    || arg == "--follow" || arg == "-L" {
                    return false
                }
                if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.dropFirst().contains("L") {
                    return false
                }
            }
            return true

        case "grep", "egrep", "fgrep":
            for arg in args {
                if arg == "--" { break }
                if arg == "--dereference-recursive" || arg == "-R" || arg == "-S" {
                    return false
                }
                if arg.hasPrefix("-"), !arg.hasPrefix("--") {
                    let letters = arg.dropFirst()
                    if letters.contains("R") || letters.contains("S") { return false }
                }
            }
            return true

        case "ls":
            for arg in args {
                if arg == "--" { break }
                if arg == "--dereference" || arg == "-L" || arg == "-H" {
                    return false
                }
                if arg.hasPrefix("-"), !arg.hasPrefix("--") {
                    let letters = arg.dropFirst()
                    if letters.contains("L") || letters.contains("H") { return false }
                }
            }
            return true

        case "less":
            for arg in args {
                if arg == "--" { break }
                if arg == "-o" || arg == "-O" || arg == "--log-file" || arg == "--LOG-FILE"
                    || arg.hasPrefix("-o") || arg.hasPrefix("-O")
                    || arg.hasPrefix("--log-file=") || arg.hasPrefix("--LOG-FILE=") {
                    return false
                }
            }
            return true

        case "sed":
            // Strict print-only allowlist for `sed`: parses past `--` and combined `-ne`/`-e<expr>`
            // and permits ONLY pure line-range print expressions (e.g. `1,20p`), blocking `w`/`W`/`r`/`e`/`-i`/`-f`.
            var expressions: [String] = []
            var sawExplicitE = false
            var afterOptions = false
            var index = 0
            while index < args.count {
                let arg = args[index]
                if !afterOptions {
                    if arg == "--" {
                        afterOptions = true
                        index += 1
                        continue
                    }
                    if arg == "-i" || arg == "--in-place" || arg.hasPrefix("--in-place=")
                        || arg == "-f" || arg == "--file" || arg.hasPrefix("--file=") {
                        return false
                    }
                    if arg == "-n" || arg == "-E" || arg == "-r" || arg == "--quiet" || arg == "--silent" {
                        index += 1
                        continue
                    }
                    if arg == "-e" || arg == "--expression" {
                        sawExplicitE = true
                        guard index + 1 < args.count else { return false }
                        expressions.append(args[index + 1])
                        index += 2
                        continue
                    }
                    if arg.hasPrefix("--expression=") {
                        sawExplicitE = true
                        expressions.append(String(arg.dropFirst("--expression=".count)))
                        index += 1
                        continue
                    }
                    if arg.hasPrefix("-"), !arg.hasPrefix("--"), arg.count > 1 {
                        let letters = Array(arg.dropFirst())
                        var li = 0
                        while li < letters.count {
                            let letter = letters[li]
                            if letter == "n" || letter == "E" || letter == "r" {
                                li += 1
                                continue
                            }
                            if letter == "e" {
                                sawExplicitE = true
                                if li + 1 < letters.count {
                                    expressions.append(String(letters[(li + 1)...]))
                                } else {
                                    guard index + 1 < args.count else { return false }
                                    expressions.append(args[index + 1])
                                    index += 1
                                }
                                break
                            }
                            return false // Reject -i, -f, or any unknown short flag.
                        }
                        index += 1
                        continue
                    }
                    if arg.hasPrefix("-") { return false }
                }
                if !sawExplicitE && expressions.isEmpty {
                    expressions.append(arg)
                }
                index += 1
            }
            guard !expressions.isEmpty else { return false }
            return expressions.allSatisfy { expr in
                expr.range(of: #"^[0-9,$;p\s]+$"#, options: .regularExpression) != nil
            }

        default:
            return true
        }
    }

    private static func hasOutputFlagTargetingBlocked(
        _ args: [String],
        cwd: String?,
        env: ResolvedEnvironment
    ) -> Bool {
        let outputFlags: Set<String> = ["-o", "--output", "--out"]
        for (index, arg) in args.enumerated() {
            if outputFlags.contains(arg), index + 1 < args.count {
                if env.blockedRootForPathOrMention(args[index + 1], cwd: cwd) != nil {
                    return true
                }
            }
            if arg.hasPrefix("-o"), arg.count > 2, !arg.hasPrefix("--") {
                let val = String(arg.dropFirst(2))
                if env.blockedRootForPathOrMention(val, cwd: cwd) != nil {
                    return true
                }
            }
            for prefix in ["--output=", "--out="] where arg.hasPrefix(prefix) {
                let val = String(arg.dropFirst(prefix.count))
                if env.blockedRootForPathOrMention(val, cwd: cwd) != nil {
                    return true
                }
            }
        }
        return false
    }

    private static func isAllowlistedBlockedPath(
        _ rawPath: String,
        cwd: String?,
        env: ResolvedEnvironment
    ) -> Bool {
        guard let canonical = canonicalRealPath(rawPath, cwd: cwd, home: env.home, homeUsers: env.homeUsers),
              let root = env.blockedRootContaining(canonical) else {
            return false
        }
        return env.isAllowlisted(rawPath: rawPath, canonicalPath: canonical, blockedRoot: root)
    }

    // MARK: - Word & Path Inspection

    private static func looksLikePath(_ word: String) -> Bool {
        guard !word.isEmpty else { return false }
        if word.lowercased().hasPrefix("file://") { return true }
        guard !word.contains("://") else { return false }
        return word.contains("/") || word.hasPrefix("~") || word.hasPrefix(".")
            || word.hasPrefix("$HOME") || word.hasPrefix("${HOME}")
    }

    private static func isExecutableFileCandidate(_ word: String, cwd: String?) -> Bool {
        guard let cwd, !word.isEmpty, !word.hasPrefix("-") else { return false }
        let candidate = cwd == "/" ? "/" + word : cwd + "/" + word
        var st = stat()
        return lstat(candidate, &st) == 0
    }

    /// Extracts a path suffix glued onto one or more short flags, preserving per-atom quoting.
    private static func gluedShortFlagPathSuffix(_ wordToken: ShellWord) -> ShellWord? {
        let atoms = wordToken.atoms
        guard atoms.count >= 3, atoms[0].char == "-", atoms[1].char != "-" else { return nil }
        var idx = 1
        var flagCount = 0
        while idx < atoms.count, atoms[idx].char.isASCII && atoms[idx].char.isLetter {
            flagCount += 1
            idx += 1
        }
        guard flagCount >= 1, idx < atoms.count else { return nil }
        let suffixWord = ShellWord(atoms: Array(atoms[idx...]))
        let suffix = suffixWord.text
        if suffix.hasPrefix("/") || suffix.hasPrefix("~")
            || suffix.hasPrefix("./") || suffix.hasPrefix("../")
            || suffix.hasPrefix("$HOME/") || suffix.hasPrefix("${HOME}/") {
            return suffixWord
        }
        return nil
    }

    private static func flagEqualsValueWord(_ wordToken: ShellWord) -> ShellWord? {
        guard wordToken.text.hasPrefix("-"),
              let eqIdx = wordToken.atoms.firstIndex(where: { $0.char == "=" }) else {
            return nil
        }
        return ShellWord(atoms: Array(wordToken.atoms[(eqIdx + 1)...]))
    }

    private static func wordTouchesOrMentionsBlocked(
        _ wordToken: ShellWord,
        cwd: String?,
        env: ResolvedEnvironment
    ) -> Bool {
        let word = wordToken.text
        if env.firstMentionedBlockedRoot(in: word) != nil { return true }
        if wordToken.hasUnquotedPattern, env.patternCouldMatchBlockedRoot(atoms: wordToken.atoms, cwd: cwd) != nil { return true }
        if let valWord = flagEqualsValueWord(wordToken),
           env.blockedRootForPathOrMention(valWord, cwd: cwd) != nil {
            return true
        }
        if let glued = gluedShortFlagPathSuffix(wordToken),
           env.blockedRootForPathOrMention(glued, cwd: cwd) != nil {
            return true
        }
        if looksLikePath(word),
           let canonical = canonicalRealPath(word, cwd: cwd, home: env.home, homeUsers: env.homeUsers),
           env.blockedRootContaining(canonical) != nil {
            return true
        }
        if !word.hasPrefix("-"), isExecutableFileCandidate(word, cwd: cwd),
           let canonical = canonicalRealPath(word, cwd: cwd, home: env.home, homeUsers: env.homeUsers),
           env.blockedRootContaining(canonical) != nil {
            return true
        }
        return false
    }

    private static func firstBlockedRoot(
        in words: [ShellWord],
        cwd: String?,
        env: ResolvedEnvironment
    ) -> BlockedRoot? {
        for wordToken in words {
            let word = wordToken.text
            if let root = env.firstMentionedBlockedRoot(in: word) { return root }
            if wordToken.hasUnquotedPattern, let root = env.patternCouldMatchBlockedRoot(atoms: wordToken.atoms, cwd: cwd) { return root }
            if let valWord = flagEqualsValueWord(wordToken),
               let root = env.blockedRootForPathOrMention(valWord, cwd: cwd) {
                return root
            }
            if let glued = gluedShortFlagPathSuffix(wordToken),
               let root = env.blockedRootForPathOrMention(glued, cwd: cwd) {
                return root
            }
            if looksLikePath(word) || (!word.hasPrefix("-") && isExecutableFileCandidate(word, cwd: cwd)),
               let canonical = canonicalRealPath(word, cwd: cwd, home: env.home, homeUsers: env.homeUsers),
               let root = env.blockedRootContaining(canonical) {
                return root
            }
        }
        return nil
    }

    private static func firstBlockedRoot(
        in words: [String],
        cwd: String?,
        env: ResolvedEnvironment
    ) -> BlockedRoot? {
        firstBlockedRoot(in: words.map { ShellWord(unquotedLiteral: $0) }, cwd: cwd, env: env)
    }

    private static func verifyCommandWordIfBlocked(
        _ wordToken: ShellWord,
        cwd: String?,
        env: ResolvedEnvironment
    ) -> String? {
        let word = wordToken.text
        if let valWord = flagEqualsValueWord(wordToken) {
            if let violation = env.verifyAllowlistedPathIfBlocked(valWord, cwd: cwd) {
                return violation
            }
            return nil
        }
        if let glued = gluedShortFlagPathSuffix(wordToken) {
            return env.verifyAllowlistedPathIfBlocked(glued, cwd: cwd)
        }
        if wordToken.hasUnquotedPattern, let globRoot = env.patternCouldMatchBlockedRoot(atoms: wordToken.atoms, cwd: cwd) {
            return globRoot.displayName
        }
        if looksLikePath(word) || (!word.hasPrefix("-") && isExecutableFileCandidate(word, cwd: cwd)) {
            return env.verifyAllowlistedPathIfBlocked(wordToken, cwd: cwd)
        }
        if let mentioned = env.firstMentionedBlockedRoot(in: word) {
            return mentioned.displayName
        }
        return nil
    }

    // MARK: - Quote-Aware Shell Segment Tokenizer

    private struct ExtractedWords {
        var assignments: [(name: String, value: ShellWord)]
        var commandWords: [ShellWord]
    }

    private static func extractWords(from tokens: [ShellToken]) -> ExtractedWords {
        var words: [ShellWord] = []
        for token in tokens {
            if case .word(let word) = token {
                words.append(word)
            }
        }
        var assignments: [(name: String, value: ShellWord)] = []
        while let first = words.first {
            if controlKeywords.contains(first.text) {
                words.removeFirst()
                continue
            }
            if let split = splitAssignmentWord(first) {
                assignments.append(split)
                words.removeFirst()
                continue
            }
            break
        }
        return ExtractedWords(assignments: assignments, commandWords: words)
    }

    private static func isEnvVarName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// Tokenizes one simple shell segment without stripping variable assignments or redirections,
    /// including full ANSI-C `$'...'` escape decoding (`\xHH`, `\uHHHH`, `\NNN`, `\'`).
    private static func tokenizeSegment(_ segment: String) -> [ShellToken] {
        let chars = Array(segment)
        var tokens: [ShellToken] = []
        var index = 0

        func skipSpaces() {
            while index < chars.count && (chars[index] == " " || chars[index] == "\t") {
                index += 1
            }
        }

        func decodeAnsiEscape() -> Character? {
            guard index < chars.count else { return nil }
            let esc = chars[index]
            index += 1
            switch esc {
            case "a": return "\u{07}"
            case "b": return "\u{08}"
            case "e", "E": return "\u{1B}"
            case "f": return "\u{0C}"
            case "n": return "\n"
            case "r": return "\r"
            case "t": return "\t"
            case "v": return "\u{0B}"
            case "\\", "'", "\"", "?": return esc
            case "x":
                var hex = ""
                while hex.count < 2, index < chars.count, chars[index].isHexDigit {
                    hex.append(chars[index])
                    index += 1
                }
                if let val = UInt32(hex, radix: 16), let scalar = UnicodeScalar(val) {
                    return Character(scalar)
                }
                return "x"
            case "u", "U":
                let maxDigits = esc == "u" ? 4 : 8
                var hex = ""
                while hex.count < maxDigits, index < chars.count, chars[index].isHexDigit {
                    hex.append(chars[index])
                    index += 1
                }
                if let val = UInt32(hex, radix: 16), let scalar = UnicodeScalar(val) {
                    return Character(scalar)
                }
                return esc
            case "0"..."7":
                var oct = String(esc)
                while oct.count < 3, index < chars.count, ("0"..."7").contains(chars[index]) {
                    oct.append(chars[index])
                    index += 1
                }
                if let val = UInt32(oct, radix: 8), let scalar = UnicodeScalar(val) {
                    return Character(scalar)
                }
                return esc
            default:
                return esc
            }
        }

        func readWord() -> ShellWord? {
            var atoms: [ShellAtom] = []
            var quote: Character?
            var ansiQuote = false
            var escaped = false
            var consumed = false

            while index < chars.count {
                let ch = chars[index]
                if escaped {
                    escaped = false
                    // POSIX line continuation (`\<newline>`): completely elided outside single quotes.
                    if ch == "\n" {
                        consumed = true
                        index += 1
                        continue
                    }
                    if quote == "\"" {
                        // Inside double quotes, backslash only escapes `"`, `$`, `` ` ``, `\`.
                        if ch == "\"" || ch == "$" || ch == "`" || ch == "\\" {
                            atoms.append(ShellAtom(char: ch, quote: .singleOrEscaped))
                        } else {
                            atoms.append(ShellAtom(char: "\\", quote: .doubleQuoted))
                            atoms.append(ShellAtom(char: ch, quote: .doubleQuoted))
                        }
                    } else {
                        atoms.append(ShellAtom(char: ch, quote: .singleOrEscaped))
                    }
                    consumed = true
                    index += 1
                    continue
                }
                if ansiQuote {
                    if ch == "'" {
                        quote = nil
                        ansiQuote = false
                        consumed = true
                        index += 1
                        continue
                    }
                    if ch == "\\" {
                        index += 1
                        if let decoded = decodeAnsiEscape() {
                            atoms.append(ShellAtom(char: decoded, quote: .singleOrEscaped))
                        }
                        consumed = true
                        continue
                    }
                    atoms.append(ShellAtom(char: ch, quote: .singleOrEscaped))
                    consumed = true
                    index += 1
                    continue
                }
                if ch == "\\", quote != "'" {
                    escaped = true
                    consumed = true
                    index += 1
                    continue
                }
                if let open = quote {
                    if ch == open {
                        quote = nil
                    } else {
                        atoms.append(ShellAtom(char: ch, quote: open == "\"" ? .doubleQuoted : .singleOrEscaped))
                    }
                    consumed = true
                    index += 1
                    continue
                }
                if ch == "$", index + 1 < chars.count, chars[index + 1] == "'" {
                    quote = "'"
                    ansiQuote = true
                    consumed = true
                    index += 2
                    continue
                }
                if ch == "'" || ch == "\"" {
                    if ch == "\"", let last = atoms.last, last.unquoted && last.char == "$" {
                        atoms.removeLast()
                    }
                    quote = ch
                    consumed = true
                    index += 1
                    continue
                }
                if ch == " " || ch == "\t" || ch == "<" || ch == ">" {
                    break
                }
                if ch == "&", index + 1 < chars.count, chars[index + 1] == ">" {
                    break
                }
                atoms.append(ShellAtom(char: ch, quote: .unquoted))
                consumed = true
                index += 1
            }
            return consumed ? ShellWord(atoms: atoms) : nil
        }

        func isAllDigits(_ text: String) -> Bool {
            !text.isEmpty && text.allSatisfy(\.isNumber)
        }

        while index < chars.count {
            skipSpaces()
            guard index < chars.count else { break }

            // Check for `<<HEREDOC#n` marker produced by `ShellCommandText.splitHeredocs`.
            let heredocPrefix = Array("<<HEREDOC#")
            if index + heredocPrefix.count <= chars.count,
               Array(chars[index..<(index + heredocPrefix.count)]) == heredocPrefix {
                index += heredocPrefix.count
                var num = ""
                while index < chars.count, chars[index].isNumber {
                    num.append(chars[index])
                    index += 1
                }
                if let markerIndex = Int(num) {
                    tokens.append(.heredocMarker(index: markerIndex))
                }
                continue
            }

            // Check for `<<<` here-string.
            if index + 2 < chars.count, chars[index] == "<", chars[index + 1] == "<", chars[index + 2] == "<" {
                index += 3
                skipSpaces()
                let value = readWord()?.text ?? ""
                tokens.append(.hereString(value: value))
                continue
            }

            // Check for optional fd number followed immediately by `<` or `>`.
            var fdEnd = index
            while fdEnd < chars.count, chars[fdEnd].isNumber { fdEnd += 1 }
            let hasFd = fdEnd > index && fdEnd < chars.count && (chars[fdEnd] == "<" || chars[fdEnd] == ">")
            if hasFd {
                index = fdEnd
            }

            // Check for `&>` / `&>>` combined output redirection.
            if chars[index] == "&", index + 1 < chars.count, chars[index + 1] == ">" {
                index += 2
                if index < chars.count, chars[index] == ">" { index += 1 }
                skipSpaces()
                tokens.append(.outputRedirect(target: readWord()))
                continue
            }

            // Check for `>` / `>>` / `>|` / `>&`.
            if chars[index] == ">" {
                index += 1
                if index < chars.count, chars[index] == ">" || chars[index] == "|" {
                    index += 1
                    skipSpaces()
                    tokens.append(.outputRedirect(target: readWord()))
                } else if index < chars.count, chars[index] == "&" {
                    index += 1
                    skipSpaces()
                    let target = readWord()
                    if let target, target.text == "-" || isAllDigits(target.text) {
                        tokens.append(.fdDup)
                    } else {
                        tokens.append(.outputRedirect(target: target))
                    }
                } else {
                    skipSpaces()
                    tokens.append(.outputRedirect(target: readWord()))
                }
                continue
            }

            // Check for `<>` (read-write!), `<&`, or `<`.
            if chars[index] == "<" {
                index += 1
                if index < chars.count, chars[index] == ">" {
                    index += 1
                    skipSpaces()
                    tokens.append(.outputRedirect(target: readWord()))
                } else if index < chars.count, chars[index] == "&" {
                    index += 1
                    skipSpaces()
                    let target = readWord()
                    if let target, target.text == "-" || isAllDigits(target.text) {
                        tokens.append(.fdDup)
                    } else {
                        tokens.append(.inputRedirect(target: target))
                    }
                } else {
                    skipSpaces()
                    tokens.append(.inputRedirect(target: readWord()))
                }
                continue
            }

            if let word = readWord() {
                tokens.append(.word(word))
            } else {
                index += 1
            }
        }

        return tokens
    }
}
