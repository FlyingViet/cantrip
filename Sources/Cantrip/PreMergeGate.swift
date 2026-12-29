import CryptoKit
import Foundation

/// Per-repository pre-merge verification gate configuration read from `.cantrip/gate.json`
/// inside a child tab's rebased worktree before auto-merge into the target branch.
struct RepoPreMergeGateConfig: Codable, Equatable, Sendable {
    var id: String?
    var label: String?
    /// Repo-relative path to an executable script inside the worktree (e.g. `./scripts/gate.sh`).
    var script: String?
    /// Or an absolute allowlisted executable + argv (e.g. `/usr/bin/make`, `["check"]`).
    var executable: String?
    var arguments: [String]?
    var timeoutSeconds: Int?
    /// When `gate.json` omits both `script` and `executable`, fall back to `make check` if present.
    var fallbackToMakeCheck: Bool?
    /// Strictly opt-in: when the pre-merge gate fails on a new commit, queue a single bounded
    /// fix turn in the child tab with the exact failing diagnostic.
    var autoFixOnFailure: Bool?
    /// Hard ceiling on automatic fix turns per child tab or main-tab turn chain (clamped to `0...2`).
    var maxAutoFixTurns: Int?
    /// Opt-in: automatically run this `.cantrip/gate.json` gate after file-mutating turns on main coding tabs.
    var runOnMainTab: Bool?
    /// Opt-in: when `.cantrip/gates.json` is hash-pinned and trusted, execute `TieredGates` `.inner` loop on main tabs.
    var useTieredInnerLoop: Bool?
    /// Optional committed, independent post-turn acceptance probe (not a model command).
    var acceptanceScript: String?

    static let minimumTimeoutSeconds = 5
    static let maximumTimeoutSeconds = 300
    static let maximumAutoFixTurns = 2

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds ?? Int(ChildTabMerge.preMergeCheckTimeout),
                             Self.minimumTimeoutSeconds),
                         Self.maximumTimeoutSeconds))
    }

    var effectiveAutoFixEnabled: Bool {
        autoFixOnFailure == true && effectiveMaxAutoFixTurns > 0
    }

    var effectiveMaxAutoFixTurns: Int {
        min(max(maxAutoFixTurns ?? 1, 0), Self.maximumAutoFixTurns)
    }
}

/// Resolved, policy-verified command ready to execute inside a child worktree or main coding tab.
struct ResolvedPreMergeGate: Equatable, Sendable {
    let gateID: String
    let label: String
    let executable: String
    let arguments: [String]
    let timeout: TimeInterval
    let configFingerprint: String
    let autoFixOnFailure: Bool
    let maxAutoFixTurns: Int
    var runOnMainTab: Bool = false
    var useTieredInnerLoop: Bool = false
}

enum PreMergeGateLoader {
    static let configRelativePath = ".cantrip/gate.json"
    static let legacyScriptRelativePath = ".cantrip/pre-merge-check"
    static let maximumConfigBytes = 16_384

    /// Scrubbed subprocess environment passed to pre-merge verification gates.
    static func commandEnvironment(gateID: String, baseCommit: String?) -> [String: String] {
        var env = GoalPredicateEvaluator.scrubbedCommandEnvironment()
        env["CANTRIP_PRE_MERGE_CHECK"] = "1"
        env["CANTRIP_PRE_MERGE_GATE_ID"] = gateID
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        if let baseCommit, !baseCommit.isEmpty {
            env["CANTRIP_CHECK_BASE"] = baseCommit
        }
        return env
    }

    /// Resolves a repository's pre-merge gate in priority order:
    /// 1. `.cantrip/gate.json` (explicit repo-declared gate command or repo-contained executable script)
    /// 2. `.cantrip/pre-merge-check` (executable script contained strictly inside the worktree)
    /// 3. `make check` (when a top-level `check:` target exists in Makefile, unless disabled by `gate.json`)
    ///
    /// Security invariants:
    /// Security invariants:
    /// - Rejects symlink escapes and `..` traversal outside the worktree root (including Makefile).
    /// - When `baseCommit` is supplied, verifies gate configuration and repo scripts were NOT
    ///   created, modified, or disabled by the child branch relative to `baseCommit` (holds for
    ///   human review if tampered with).
    /// - Rejects any `executable` outside `GoalPredicateEvaluator`'s trusted verification allowlist
    ///   and passes EVERY gate path through `AgentPolicyGate.decide`.
    static func resolve(in worktree: String, baseCommit: String? = nil) throws -> ResolvedPreMergeGate? {
        let fm = FileManager.default
        let canonicalRoot = URL(fileURLWithPath: worktree).standardizedFileURL.resolvingSymlinksInPath().path
        try GoalPredicateEvaluator.assertNotInCantripState(canonicalRoot, label: "Pre-merge gate worktree")
        var fallbackToMake = true
        var autoFix = false
        var maxFixTurns = 0
        var runOnMainTab = false
        var useTieredInnerLoop = false
        var timeout = ChildTabMerge.preMergeCheckTimeout
        var gateID = "default"

        let configPath = (canonicalRoot as NSString).appendingPathComponent(configRelativePath)
        var isDir: ObjCBool = false
        let configExists = fm.fileExists(atPath: configPath, isDirectory: &isDir) && !isDir.boolValue
        if let baseCommit, !baseCommit.isEmpty {
            try assertFileMatchesBaseCommit(
                relativePath: configRelativePath,
                worktreeRoot: canonicalRoot,
                baseCommit: baseCommit,
                presentOnDisk: configExists
            )
        }
        if configExists {
            let canonicalConfig = URL(fileURLWithPath: configPath).standardizedFileURL.resolvingSymlinksInPath().path
            guard isContained(canonicalConfig, within: canonicalRoot) else {
                throw CantripHomeError(403, ".cantrip/gate.json cannot symlink outside the repository.")
            }
            let attrs = try fm.attributesOfItem(atPath: canonicalConfig)
            if let size = attrs[.size] as? Int, size > maximumConfigBytes {
                throw CantripHomeError(400, ".cantrip/gate.json exceeds \(maximumConfigBytes) bytes.")
            }
            let data = try Data(contentsOf: URL(fileURLWithPath: canonicalConfig))
            let config = try JSONDecoder().decode(RepoPreMergeGateConfig.self, from: data)
            let digest = shortHash(data)
            gateID = config.id?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "gate-json"
            fallbackToMake = config.fallbackToMakeCheck ?? true
            autoFix = config.effectiveAutoFixEnabled
            maxFixTurns = config.effectiveMaxAutoFixTurns
            runOnMainTab = config.runOnMainTab == true
            useTieredInnerLoop = config.useTieredInnerLoop == true
            timeout = config.effectiveTimeout

            if let rawScript = config.script?.trimmingCharacters(in: .whitespacesAndNewlines), !rawScript.isEmpty {
                let args = try validateArguments(config.arguments ?? [])
                let resolvedScript = try resolveRepoScript(rawScript, worktreeRoot: canonicalRoot)
                if let baseCommit, !baseCommit.isEmpty {
                    let relScript = String(resolvedScript.dropFirst(canonicalRoot.count + 1))
                    try assertFileMatchesBaseCommit(
                        relativePath: relScript,
                        worktreeRoot: canonicalRoot,
                        baseCommit: baseCommit,
                        presentOnDisk: true
                    )
                }
                try enforcePolicy(executable: resolvedScript, arguments: args, workdir: canonicalRoot)
                let label = config.label?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? rawScript
                return ResolvedPreMergeGate(
                    gateID: gateID,
                    label: label,
                    executable: resolvedScript,
                    arguments: args,
                    timeout: timeout,
                    configFingerprint: digest,
                    autoFixOnFailure: autoFix,
                    maxAutoFixTurns: maxFixTurns,
                    runOnMainTab: runOnMainTab,
                    useTieredInnerLoop: useTieredInnerLoop
                )
            }
            if let rawExe = config.executable?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExe.isEmpty {
                let args = try validateArguments(config.arguments ?? [])
                let validExe = try GoalPredicateEvaluator.validateExecutable(rawExe, arguments: args, workdir: canonicalRoot)
                let label = config.label?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    ?? ([URL(fileURLWithPath: validExe).lastPathComponent] + args).joined(separator: " ")
                return ResolvedPreMergeGate(
                    gateID: gateID,
                    label: label,
                    executable: validExe,
                    arguments: args,
                    timeout: timeout,
                    configFingerprint: digest,
                    autoFixOnFailure: autoFix,
                    maxAutoFixTurns: maxFixTurns,
                    runOnMainTab: runOnMainTab,
                    useTieredInnerLoop: useTieredInnerLoop
                )
            }
            if !fallbackToMake { return nil }
        }

        // Legacy `.cantrip/pre-merge-check` executable script contained inside worktree.
        let legacyPath = (canonicalRoot as NSString).appendingPathComponent(legacyScriptRelativePath)
        let legacyExists = fm.fileExists(atPath: legacyPath, isDirectory: &isDir) && !isDir.boolValue
        if let baseCommit, !baseCommit.isEmpty {
            try assertFileMatchesBaseCommit(
                relativePath: legacyScriptRelativePath,
                worktreeRoot: canonicalRoot,
                baseCommit: baseCommit,
                presentOnDisk: legacyExists
            )
        }
        if legacyExists, fm.isExecutableFile(atPath: legacyPath) {
            let canonicalScript = URL(fileURLWithPath: legacyPath).standardizedFileURL.resolvingSymlinksInPath().path
            guard isContained(canonicalScript, within: canonicalRoot) else {
                throw CantripHomeError(403, ".cantrip/pre-merge-check cannot symlink outside the repository.")
            }
            try enforcePolicy(executable: canonicalScript, arguments: [], workdir: canonicalRoot)
            return ResolvedPreMergeGate(
                gateID: "pre-merge-check",
                label: legacyScriptRelativePath,
                executable: canonicalScript,
                arguments: [],
                timeout: timeout,
                configFingerprint: "script",
                autoFixOnFailure: autoFix,
                maxAutoFixTurns: maxFixTurns,
                runOnMainTab: runOnMainTab,
                useTieredInnerLoop: useTieredInnerLoop
            )
        }

        guard fallbackToMake else { return nil }
        let rootEntries = Set((try? fm.contentsOfDirectory(atPath: canonicalRoot)) ?? [])
        // Without its Makefile a child would have no check at all.
        if let baseCommit, !baseCommit.isEmpty {
            for name in ProtectedFileApproval.makefiles where !rootEntries.contains(name) {
                try assertFileMatchesBaseCommit(relativePath: name, worktreeRoot: canonicalRoot, baseCommit: baseCommit, presentOnDisk: false)
            }
        }
        for name in ProtectedFileApproval.makefiles where rootEntries.contains(name) {
            let makefilePath = (canonicalRoot as NSString).appendingPathComponent(name)
            let makefileExists = fm.fileExists(atPath: makefilePath, isDirectory: &isDir) && !isDir.boolValue
            guard makefileExists else { continue }
            let canonicalMakefile = URL(fileURLWithPath: makefilePath).standardizedFileURL.resolvingSymlinksInPath().path
            guard isContained(canonicalMakefile, within: canonicalRoot) else {
                throw CantripHomeError(403, "\(name) cannot symlink outside the repository.")
            }
            if let baseCommit, !baseCommit.isEmpty {
                try assertFileMatchesBaseCommit(
                    relativePath: name,
                    worktreeRoot: canonicalRoot,
                    baseCommit: baseCommit,
                    presentOnDisk: true
                )
            }
            guard let text = try? String(contentsOfFile: canonicalMakefile, encoding: .utf8) else { continue }
            if text.range(of: #"(?m)^check[ \t]*:(?!=)"#, options: .regularExpression) != nil {
                let makeExe = try GoalPredicateEvaluator.validateExecutable("/usr/bin/make", arguments: ["check"], workdir: canonicalRoot)
                return ResolvedPreMergeGate(
                    gateID: "make-check",
                    label: "make check",
                    executable: makeExe,
                    arguments: ["check"],
                    timeout: timeout,
                    configFingerprint: "make-check",
                    autoFixOnFailure: autoFix,
                    maxAutoFixTurns: maxFixTurns,
                    runOnMainTab: runOnMainTab,
                    useTieredInnerLoop: useTieredInnerLoop
                )
            }
            break
        }
        return nil
    }

    private static func validateArguments(_ arguments: [String]) throws -> [String] {
        guard arguments.count <= 32 else {
            throw CantripHomeError(400, "Pre-merge gate cannot pass more than 32 arguments.")
        }
        for arg in arguments {
            guard !arg.contains("\0") else {
                throw CantripHomeError(400, "Pre-merge gate argument contains invalid NUL byte.")
            }
            if arg.hasPrefix("/") || arg.hasPrefix("~") {
                let resolved = try GoalPredicateEvaluator.canonicalPath(arg)
                try GoalPredicateEvaluator.assertNotInCantripState(resolved, label: "Pre-merge gate argument")
            } else if arg.contains(".cache/Cantrip") || arg.contains("Application Support/Cantrip") {
                throw CantripHomeError(403, "Pre-merge gate arguments cannot reference Cantrip's internal state folder.")
            }
        }
        return arguments
    }

    static func acceptanceScript(in root: String, baseCommit: String?) throws -> String? {
        let path = (root as NSString).appendingPathComponent(configRelativePath)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard isContained(url.path, within: root), let bytes = HarnessTelemetryStore.safeReadRegularFile(at: url),
              bytes.count <= maximumConfigBytes else { throw CantripHomeError(403, "Invalid acceptance configuration.") }
        let config = try JSONDecoder().decode(RepoPreMergeGateConfig.self, from: bytes)
        guard let raw = config.acceptanceScript else { return nil }
        guard let baseCommit, !baseCommit.isEmpty else { throw CantripHomeError(403, "Acceptance probes require a committed baseline.") }
        try assertFileMatchesBaseCommit(relativePath: configRelativePath, worktreeRoot: root,
                                        baseCommit: baseCommit, presentOnDisk: true)
        let executable = try resolveRepoScript(raw, worktreeRoot: root)
        let rel = String(executable.dropFirst(root.count + 1))
        try assertFileMatchesBaseCommit(relativePath: rel, worktreeRoot: root,
                                        baseCommit: baseCommit, presentOnDisk: true)
        try enforcePolicy(executable: executable, arguments: [], workdir: root)
        return executable
    }

    private static func enforcePolicy(executable: String, arguments: [String], workdir: String) throws {
        let rendered = ([executable] + arguments).joined(separator: " ")
        let request = CantripHomeActionRequest(kind: .shell, command: rendered, paths: [executable, workdir])
        let outcome = AgentPolicyGate.decide(
            request,
            guardrail: .unattended,
            approval: .ask,
            label: "Pre-merge gate",
            workdir: workdir
        )
        switch outcome {
        case .deny(let reason, _):
            throw CantripHomeError(403, "Pre-merge gate denied by Cantrip policy: \(reason)")
        case .ask(let title, _, _, _, _):
            throw CantripHomeError(403, "Pre-merge gate requires interactive approval (\(title)) and cannot auto-execute.")
        case .allow, .prompt:
            break
        }
    }

    /// Ensures a child branch did not add, edit, or delete gate files compared to `baseCommit`.
    /// If the file differs from `baseCommit`, fails closed with 403 so merge holds for human review,
    /// unless the owner approved exactly this change (`ProtectedFileApproval`).
    private static func assertFileMatchesBaseCommit(
        relativePath: String,
        worktreeRoot: String,
        baseCommit: String,
        presentOnDisk: Bool
    ) throws {
        let gitShow = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", worktreeRoot, "show", "\(baseCommit):\(relativePath)"],
            environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
            errorOutput: .discard,
            timeout: 5,
            outputLimit: 512_000
        )
        let existsInBase = gitShow?.succeeded == true
        if !existsInBase && !presentOnDisk {
            return
        }
        if existsInBase != presentOnDisk {
            if ProtectedFileApproval.isApproved(relativePath, in: worktreeRoot, base: baseCommit) { return }
            throw CantripHomeError(
                403,
                "Child branch \(presentOnDisk ? "added" : "removed") '\(relativePath)' relative to base commit; manual review required before auto-merge."
            )
        }
        let diskPath = (worktreeRoot as NSString).appendingPathComponent(relativePath)
        guard let diskData = try? Data(contentsOf: URL(fileURLWithPath: diskPath)),
              let baseData = gitShow?.output,
              diskData == baseData else {
            if ProtectedFileApproval.isApproved(relativePath, in: worktreeRoot, base: baseCommit) { return }
            throw CantripHomeError(
                403,
                "Child branch modified '\(relativePath)' relative to base commit; manual review required before auto-merge."
            )
        }
    }

    static func resolveRepoScript(_ raw: String, worktreeRoot: String) throws -> String {
        guard !raw.contains("\0"), !raw.hasPrefix("/"),
              !raw.split(separator: "/").contains("..") else {
            throw CantripHomeError(400, "gate.json script must be a relative path inside the repository without '..'.")
        }
        let candidate = URL(fileURLWithPath: raw, relativeTo: URL(fileURLWithPath: worktreeRoot))
            .standardizedFileURL.resolvingSymlinksInPath().path
        guard isContained(candidate, within: worktreeRoot) else {
            throw CantripHomeError(403, "gate.json script cannot escape the repository root.")
        }
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue,
              fm.isExecutableFile(atPath: candidate) else {
            throw CantripHomeError(400, "gate.json script '\(raw)' does not exist or is not executable.")
        }
        return candidate
    }

    static func isContained(_ path: String, within root: String) -> Bool {
        let normalizedRoot = root.hasSuffix("/") ? String(root.dropLast()) : root
        return path.hasPrefix(normalizedRoot + "/")
    }

    private static func shortHash(_ data: Data) -> String {
        SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
