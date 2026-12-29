import CryptoKit
import Darwin
import Foundation

// MARK: - `.cantrip/gates.json` Schema

enum VerificationTier: String, Codable, CaseIterable, Sendable {
    case inner
    case ship
}

/// Declarative two-tier repository verification config stored in `.cantrip/gates.json`.
/// Trust is SHA-256 hash-pinned per repository in `~/Library/Application Support/Cantrip/gates-trust.json`.
struct TieredGatesConfig: Codable, Equatable, Sendable {
    var version: Int = 1
    var defaultBase: String?
    var innerLoop: [TieredCommandGate] = []
    var shipGate: [TieredCommandGate] = []
    var specialistGates: [TieredSpecialistGate] = []

    enum CodingKeys: String, CodingKey {
        case version
        case defaultBase
        case innerLoop = "inner_loop"
        case shipGate = "ship_gate"
        case specialistGates = "specialist_gates"
    }

    init(
        version: Int = 1,
        defaultBase: String? = "main",
        innerLoop: [TieredCommandGate] = [],
        shipGate: [TieredCommandGate] = [],
        specialistGates: [TieredSpecialistGate] = []
    ) {
        self.version = version
        self.defaultBase = defaultBase
        self.innerLoop = innerLoop
        self.shipGate = shipGate
        self.specialistGates = specialistGates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        defaultBase = try c.decodeIfPresent(String.self, forKey: .defaultBase)
        innerLoop = try c.decodeIfPresent([TieredCommandGate].self, forKey: .innerLoop) ?? []
        shipGate = try c.decodeIfPresent([TieredCommandGate].self, forKey: .shipGate) ?? []
        specialistGates = try c.decodeIfPresent([TieredSpecialistGate].self, forKey: .specialistGates) ?? []
    }
}

/// One fast `inner_loop` or heavy `ship_gate` command entry.
/// Uses structured argv (`executable` or repo-contained `script` + `arguments`) — never shell strings.
struct TieredCommandGate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var label: String
    /// Path globs that trigger this gate (e.g. `["Sources/Cantrip/**", "Package.swift"]`).
    var paths: [String]
    /// Allowlisted verification executable name or canonical path (e.g. `make`, `swift`, `npm`, `xcodebuild`).
    var executable: String?
    /// Or a repo-contained executable script path relative to repo root (e.g. `Scripts/ios-release-launch-check.py`).
    var script: String?
    var arguments: [String]?
    /// Optional repo-relative working directory (defaults to `.`).
    var cwd: String?
    /// Optional runner hint for output compaction (`auto`, `swift`, `vitest`, `jest`, `pytest`, `cargo`, `go`, `generic`).
    var runner: TestRunnerKind?
    var timeoutSeconds: Int?
    /// Whether passing runs on clean trees reuse SHA-keyed pass stamps (default true for `ship`, false for `inner`).
    var cacheable: Bool?

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds ?? 120, 5), 600))
    }
}

/// Diff-triggered single-pass parallel specialist sign-off gate declared in `specialist_gates`.
/// References specialists strictly by generic role slug (e.g. `security`, `ui-ux`, `ios-qa`, `perf`)
/// so public repositories never embed private local agent UUIDs.
struct TieredSpecialistGate: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var label: String
    /// Role slug matched dynamically against local `SpecialistAgentsStore` (e.g. `"security"`, `"ui-ux"`, `"ios-qa"`).
    var role: String
    var paths: [String]
    var prompt: String
    var timeoutSeconds: Int?

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds ?? 180, 15), 300))
    }
}

// MARK: - Plan & Execution Results

struct TieredGatePlanEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let kind: String // "command" | "specialist"
    let selected: Bool
    let reason: String
    let matchedFiles: [String]
    let stampKey: String?
    let cached: Bool
}

struct TieredGatePlan: Codable, Equatable, Sendable {
    let repoRoot: String
    let tier: VerificationTier
    let baseRef: String
    let headSHA: String
    let isCleanTree: Bool
    let configSHA256: String
    let trusted: Bool
    let changedFiles: [String]
    let entries: [TieredGatePlanEntry]
}

enum TieredGateStatus: String, Codable, Sendable {
    case passed
    case failed
    case cached
    case skipped
    /// Didn't judge the code: the Mac stayed too busy for a timing gate, no build slot or Simulator
    /// came free, or something outside ended it. Not a pass (nothing merges) and not a failure
    /// (nothing is held for a fix): the run is tried again.
    case deferred
}

struct TieredGateRunEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let kind: String // "command" | "specialist"
    let status: TieredGateStatus
    let durationMS: Int
    let exitCode: Int32?
    let summary: String
    let output: String?
    let rawLogPath: String?
    let stampKey: String?
    let matchedFiles: [String]
    /// Where it ran (this Mac's or another fleet worker's ID) and the toolchain it used there.
    var machine: String? = nil
    var toolchain: String? = nil
    /// Milliseconds it waited before its clock started (a build slot, CPU headroom, syncing to a worker).
    var waitMS: Int? = nil
    /// Failed because it was stopped at its time limit: nothing merges, and nothing is known about the code.
    var timedOut: Bool? = nil

    /// Its status as shown: "timed out" for one stopped at its limit.
    var statusText: String { status == .failed && timedOut == true ? "timed out" : status.rawValue }
}

struct TieredGateRunReport: Codable, Equatable, Sendable {
    let repoRoot: String
    let tier: VerificationTier
    let baseRef: String
    let headSHA: String
    let isCleanTree: Bool
    let passed: Bool
    let durationMS: Int
    let changedFiles: [String]
    let entries: [TieredGateRunEntry]
    let ranCount: Int
    let cachedCount: Int
    let skippedCount: Int
    let failedCount: Int
    /// The frozen checkout the gates verified, when the run used one (`TieredGateRunOptions.snapshot`).
    var snapshotPath: String? = nil
    /// Scheduling decisions, one line each: where each gate ran, on which toolchain, what it waited for.
    var log: [String]? = nil

    var deferredCount: Int { entries.filter { $0.status == .deferred }.count }
    /// Something failed, and all that did was stopped at its time limit.
    var onlyTimedOut: Bool {
        let failed = entries.filter { $0.status == .failed }
        return !failed.isEmpty && failed.allSatisfy { $0.timedOut == true }
    }
}

// MARK: - Glob Matcher

enum TieredGateGlob {
    /// Matches repository-relative POSIX path against glob patterns (`**`, `*`, `?`).
    static func matches(_ path: String, pattern: String) -> Bool {
        let normPath = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
        let normPat = pattern.hasPrefix("./") ? String(pattern.dropFirst(2)) : pattern
        if normPat == "**" || normPat == "*" && !normPath.contains("/") { return true }
        let regexStr = globToRegex(normPat)
        guard let rx = try? NSRegularExpression(pattern: regexStr) else { return false }
        return rx.firstMatch(in: normPath, range: NSRange(normPath.startIndex..., in: normPath)) != nil
    }

    static func matchingFiles(_ files: [String], patterns: [String]) -> [String] {
        guard !patterns.isEmpty else { return [] }
        return files.filter { file in patterns.contains { matches(file, pattern: $0) } }
    }

    private static func globToRegex(_ pattern: String) -> String {
        var out = "^"
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        out += "(?:.*/)?"
                        i += 3
                    } else {
                        out += ".*"
                        i += 2
                    }
                } else {
                    out += "[^/]*"
                    i += 1
                }
            } else if ch == "?" {
                out += "[^/]"
                i += 1
            } else if ".+^$()[]{}|\\".contains(ch) {
                out += "\\\(ch)"
                i += 1
            } else {
                out.append(ch)
                i += 1
            }
        }
        out += "$"
        return out
    }
}

// MARK: - SHA-256 Repo Trust Store (`gates-trust.json`)

/// What the owner approved for one repository. `configSHA256` is the latest approval, which is all
/// older builds read and write; `approved` holds every version, so a worktree on an older approved
/// version passes beside one on a newer version.
struct TieredGateTrustRecord: Codable, Equatable, Sendable {
    struct Approval: Codable, Equatable, Sendable {
        let sha256: String
        let at: Date
    }

    let repoPath: String
    let configSHA256: String
    let trustedAt: Date
    var approved: [Approval]?

    func covers(_ sha256: String) -> Bool {
        configSHA256 == sha256 || approved?.contains { $0.sha256 == sha256 } == true
    }
}

final class TieredGatesTrustStore: @unchecked Sendable {
    static let shared = TieredGatesTrustStore()

    let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appDir = CantripHooksStore.defaultAppSupportDir
            self.fileURL = appDir.appendingPathComponent("gates-trust.json")
        }
    }

    func isTrusted(repoRoot: String, configSHA256: String) -> Bool {
        let commonRoot = Self.commonPrimaryRepoRoot(for: repoRoot)
        return lock.withLock {
            let records = loadLocked()
            // A worktree's own record is from before approvals were kept per repository: it counts
            // for that path only.
            return records[repoRoot]?.covers(configSHA256) == true
                || commonRoot.map { records[$0]?.covers(configSHA256) == true } == true
        }
    }

    /// For a git worktree whose `.git` file points into `<primaryRepo>/.git/worktrees/<name>`,
    /// resolves `<primaryRepo>` so trusted primary repositories extend trust cleanly to their
    /// child worktrees ONLY when the exact `configSHA256` matches.
    static func commonPrimaryRepoRoot(for repoRoot: String) -> String? {
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "rev-parse", "--git-common-dir"],
                                               errorOutput: .discard, timeout: 10),
              res.succeeded else { return nil }
        let raw = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let candidate = raw.hasPrefix("/") ? raw : (repoRoot as NSString).appendingPathComponent(raw)
        guard let resolvedCommon = try? WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true) else { return nil }
        let commonURL = URL(fileURLWithPath: resolvedCommon)
        guard commonURL.lastPathComponent == ".git" else { return nil }
        let primary = commonURL.deletingLastPathComponent().path
        return primary == repoRoot ? nil : primary
    }

    /// Approves one version for the repository `repoRoot` belongs to, whichever worktree it names.
    /// Versions approved before stay approved.
    func trust(repoRoot: String, configSHA256: String) throws {
        let repository = Self.commonPrimaryRepoRoot(for: repoRoot) ?? repoRoot
        try lock.withLock {
            var records = loadLocked()
            let now = Date()
            var approved = records[repository].map {
                $0.approved ?? [.init(sha256: $0.configSHA256, at: $0.trustedAt)]
            } ?? []
            approved.removeAll { $0.sha256 == configSHA256 }
            approved.append(.init(sha256: configSHA256, at: now))
            records[repository] = TieredGateTrustRecord(repoPath: repository, configSHA256: configSHA256,
                                                        trustedAt: now, approved: approved)
            try saveLocked(records.filter { !Self.isRemovedWorktree($0.value) })
        }
    }

    /// A record from before approvals were kept per repository whose folder is gone. One on a
    /// volume that isn't mounted (its parent folder is gone too) stays.
    private static func isRemovedWorktree(_ record: TieredGateTrustRecord) -> Bool {
        let files = FileManager.default
        return record.approved == nil && !files.fileExists(atPath: record.repoPath)
            && files.fileExists(atPath: (record.repoPath as NSString).deletingLastPathComponent)
    }

    /// Takes back every version approved for the repository, and `repoRoot`'s own older record.
    func revoke(repoRoot: String) throws {
        let repository = Self.commonPrimaryRepoRoot(for: repoRoot) ?? repoRoot
        try lock.withLock {
            var records = loadLocked()
            records.removeValue(forKey: repoRoot)
            records.removeValue(forKey: repository)
            try saveLocked(records)
        }
    }

    private func loadLocked() -> [String: TieredGateTrustRecord] {
        guard let data = HarnessTelemetryStore.safeReadRegularFile(at: fileURL) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([String: TieredGateTrustRecord].self, from: data)) ?? [:]
    }

    private func saveLocked(_ records: [String: TieredGateTrustRecord]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(records)
        guard HarnessTelemetryStore.safeAtomicWrite(data: data, to: fileURL) else {
            throw CantripHomeError(500, "Could not safely persist gates-trust.json (symlink or permission check failed).")
        }
    }
}

// MARK: - Content-Addressed SHA-Keyed Pass Stamp Store

struct TieredGatePassStamp: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let gateID: String
    let tier: String
    let stampKey: String
    let headSHA: String
    let createdAt: Date
    let durationMS: Int
    let summary: String
    /// The fleet worker that ran the gate and the toolchain it used, when recorded.
    var machine: String? = nil
    var toolchain: String? = nil
}

final class TieredGateStampStore: @unchecked Sendable {
    static let shared = TieredGateStampStore()
    static let schemaVersion = 1
    static let ttlSeconds: TimeInterval = 24 * 60 * 60
    static let pruneAgeSeconds: TimeInterval = 7 * 24 * 60 * 60

    let directoryURL: URL
    private let lock = NSLock()

    init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? CantripPaths.cache("gate-stamps", isDirectory: true)
    }

    func lookup(key: String, now: Date = Date()) -> TieredGatePassStamp? {
        guard key.allSatisfy({ $0.isHexDigit }), !key.isEmpty else { return nil }
        return lock.withLock {
            let url = directoryURL.appendingPathComponent("\(key).json")
            guard let data = HarnessTelemetryStore.safeReadRegularFile(at: url) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let stamp = try? decoder.decode(TieredGatePassStamp.self, from: data),
                  stamp.schemaVersion == Self.schemaVersion,
                  stamp.stampKey == key,
                  now.timeIntervalSince(stamp.createdAt) <= Self.ttlSeconds else { return nil }
            return stamp
        }
    }

    func record(_ stamp: TieredGatePassStamp) {
        guard stamp.stampKey.allSatisfy({ $0.isHexDigit }), !stamp.stampKey.isEmpty else { return }
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            pruneLocked(now: stamp.createdAt)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(stamp) else { return }
            let url = directoryURL.appendingPathComponent("\(stamp.stampKey).json")
            _ = HarnessTelemetryStore.safeAtomicWrite(data: data, to: url)
        }
    }

    private func pruneLocked(now: Date) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = now.addingTimeInterval(-Self.pruneAgeSeconds)
        for url in urls where url.pathExtension == "json" {
            if let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mod < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}

// MARK: - Tiered Verification Engine

struct TieredSpecialistVerdict: Sendable {
    let passed: Bool
    let summary: String
    let rawOutput: String
}

/// Executes `.cantrip/gates.json` verification plans & runs across `inner` and `ship` tiers,
/// integrating SHA pass stamps, parallel specialist sign-off, failure-only test compaction,
/// and Harness Telemetry recording.
final class TieredGatesEngine: @unchecked Sendable {
    static let configRelativePath = ".cantrip/gates.json"
    static let maximumConfigBytes = 65_536

    /// Allowlisted verification tool basenames (NO shells `sh`/`zsh`/`bash`/`env`).
    private static let allowedExecutableBasenames: Set<String> = [
        "make", "swift", "xcodebuild", "npm", "pnpm", "yarn", "npx",
        "pytest", "python3", "cargo", "go", "ctest", "git", "true", "false"
    ]

    private static let trustedToolDirs: [String] = [
        "/usr/bin", "/bin", "/opt/homebrew/bin", "/opt/homebrew/Cellar", "/usr/local/bin"
    ]

    let trustStore: TieredGatesTrustStore
    let stampStore: TieredGateStampStore
    let telemetryStore: HarnessTelemetryStore
    let testLogDirOverride: URL?
    let approvalOverride: CantripHomeApproval?
    /// Explicit sandbox mode override for deterministic testing (`nil` resolves dynamically from
    /// `WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: repoRoot)`).
    let sandboxModeOverride: WorkspaceSandboxMode?

    /// Injectable specialist invoker for deterministic testing; default queries live local specialist agents.
    var specialistInvoker: @Sendable (
        _ gate: TieredSpecialistGate,
        _ matchedFiles: [String],
        _ repoRoot: String,
        _ baseRef: String,
        _ headSHA: String
    ) async -> TieredSpecialistVerdict

    // Scheduling seams (TieredGates+Scheduling.swift, TieredGates+Fleet.swift); tests replace them.
    var fleetEnvironment: GateFleetEnvironment = .live
    var headroomPolicy: GateHeadroomPolicy = .standard
    var headroomSampler: @Sendable (TimeInterval) -> GateHeadroomSample = { GateHeadroom.sample(window: $0) }
    /// Runs a gate's command, its output merged, and stops it at `timeout`.
    var runCommand: @Sendable (_ executable: String, _ arguments: [String], _ environment: [String: String], _ directory: String,
                               _ timeout: TimeInterval) throws -> ProcessRunner.Result = {
        try ProcessRunner.run($0, $1, environment: $2, directory: URL(fileURLWithPath: $3), errorOutput: .merge, timeout: $4, outputLimit: 512_000)
    }
    /// How busy this Mac is, for the limit of a light gate (`GateBusyLimit`).
    var loadPerCore: @Sendable () -> Double = { BuildQueue.Resources.current().loadPerCore }
    /// Waits for a build slot (`exclusive`: every slot) for up to `budget` seconds; nil when none came.
    var buildSlots: @Sendable (_ gateID: String, _ exclusive: Bool, _ budget: TimeInterval,
                               _ log: @escaping (String) -> Void) -> GateBuildSlots.Hold? = TieredGatesEngine.defaultBuildSlots
    /// Leases a Simulator of `device` for `owner` before a gate's clock starts; nil when none came free.
    var leaseSimulator: @Sendable (_ device: String, _ owner: String, _ budget: TimeInterval,
                                   _ log: @escaping (String) -> Void) -> String? = TieredGatesEngine.defaultLeaseSimulator
    var releaseSimulatorLeases: @Sendable (_ owner: String) -> Void = { _ = try? SimulatorPool.release(tab: $0) }
    /// The Cantrip binary gate scripts lease Simulators through (`CANTRIP_BIN`).
    var cantripBinary: String? = TieredGatesEngine.hostBinary
    var snapshotRoot: URL = GateSnapshotPool.rootDirectory
    var logSink: (@Sendable (String) -> Void)? = { Log.write("gates: \($0)") }
    let runLogLock = NSLock()
    var runLog: [String] = []
    /// Lease owners of Simulator gates running right now (guarded by `runLogLock`).
    var liveSimulatorOwners: [String] = []

    init(
        trustStore: TieredGatesTrustStore = .shared,
        stampStore: TieredGateStampStore = .shared,
        telemetryStore: HarnessTelemetryStore = .shared,
        testLogDirOverride: URL? = nil,
        approvalOverride: CantripHomeApproval? = nil,
        sandboxModeOverride: WorkspaceSandboxMode? = nil,
        specialistInvoker: (@Sendable (TieredSpecialistGate, [String], String, String, String) async -> TieredSpecialistVerdict)? = nil
    ) {
        self.trustStore = trustStore
        self.stampStore = stampStore
        self.telemetryStore = telemetryStore
        self.testLogDirOverride = testLogDirOverride
        self.approvalOverride = approvalOverride
        self.sandboxModeOverride = sandboxModeOverride
        self.specialistInvoker = specialistInvoker ?? Self.defaultSpecialistInvoker
    }

    /// Resolves whether Seatbelt confinement applies to a command gate for `(repoRoot, tabID, parentTabID)`.
    /// Checks both the worktree path and primary repo root so project-level sandbox policies apply
    /// consistently to child worktrees as well.
    func effectiveSandboxMode(
        for repoRoot: String,
        tabID: UUID? = nil,
        parentTabID: UUID? = nil,
        override: WorkspaceSandboxMode? = nil
    ) -> WorkspaceSandboxMode {
        if let explicit = override ?? sandboxModeOverride {
            return explicit
        }
        let direct = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: repoRoot).effectiveMode
        if direct.isActive { return direct }
        if let parentTabID {
            let parentDirect = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: parentTabID, workdir: repoRoot).effectiveMode
            if parentDirect.isActive { return parentDirect }
        }
        if let primary = Self.primaryRepoRoot(for: repoRoot), primary != repoRoot {
            let primaryRes = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: primary).effectiveMode
            if primaryRes.isActive { return primaryRes }
            if let parentTabID {
                let parentPrimary = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: parentTabID, workdir: primary).effectiveMode
                if parentPrimary.isActive { return parentPrimary }
            }
        }
        return direct
    }

    // MARK: Loading & Validation

    struct LoadedConfig {
        let repoRoot: String
        let config: TieredGatesConfig
        let sha256: String
    }

    func loadConfig(in directory: String) throws -> LoadedConfig {
        let repoRoot = try resolveRepoRoot(from: directory)
        let configPath = (repoRoot as NSString).appendingPathComponent(Self.configRelativePath)
        let fd = open(configPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw CantripHomeError(404, "No \(Self.configRelativePath) found in \(repoRoot).")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw CantripHomeError(403, "\(Self.configRelativePath) must be a regular file inside the repository.")
        }
        guard st.st_size <= Self.maximumConfigBytes else {
            throw CantripHomeError(400, "\(Self.configRelativePath) exceeds \(Self.maximumConfigBytes) bytes.")
        }
        let canonicalCfg = try WorkspaceSandbox.canonicalRealPath(configPath, requireExisting: true)
        guard canonicalCfg.hasPrefix(repoRoot + "/") else {
            throw CantripHomeError(403, "\(Self.configRelativePath) cannot escape repository root.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = (try? handle.readToEnd()) ?? Data()
        let config = try JSONDecoder().decode(TieredGatesConfig.self, from: data)
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return LoadedConfig(repoRoot: repoRoot, config: config, sha256: sha)
    }

    // MARK: Planning (Read-Only)

    func plan(
        in directory: String,
        tier: VerificationTier,
        base: String? = nil,
        useCache: Bool = true
    ) throws -> TieredGatePlan {
        let loaded = try loadConfig(in: directory)
        let baseRef = base?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? loaded.config.defaultBase?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? "main"
        let git = inspectGitState(repoRoot: loaded.repoRoot, tier: tier, baseRef: baseRef)
        let trusted = trustStore.isTrusted(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let gates = tier == .inner ? loaded.config.innerLoop : loaded.config.shipGate
        let auxiliaryRuntimeDigest = computeAuxiliaryRuntimeDigest()

        var entries: [TieredGatePlanEntry] = []
        for gate in gates {
            let matched = TieredGateGlob.matchingFiles(git.changedFiles, patterns: gate.paths)
            let isCacheable = gate.cacheable ?? (tier == .ship)
            let dirtyIntersects = !git.dirtyFiles.isEmpty && !TieredGateGlob.matchingFiles(git.dirtyFiles, patterns: gate.paths).isEmpty
            let stampKey: String? = (isCacheable && !dirtyIntersects && !git.headSHA.isEmpty)
                ? computeCommandStampKey(
                    gate: gate,
                    tier: tier,
                    repoRoot: loaded.repoRoot,
                    headSHA: git.headSHA,
                    configSHA256: loaded.sha256,
                    auxiliaryRuntimeDigest: auxiliaryRuntimeDigest
                )
                : nil
            let hit = (useCache && !matched.isEmpty && stampKey != nil) ? (stampStore.lookup(key: stampKey!) != nil) : false
            let reason: String
            if matched.isEmpty {
                reason = "no matching changed files"
            } else if hit {
                reason = "SHA pass-stamp cache hit"
            } else {
                reason = "matched \(matched.count) changed file(s)"
            }
            entries.append(TieredGatePlanEntry(
                id: gate.id,
                label: gate.label,
                kind: "command",
                selected: !matched.isEmpty && !hit,
                reason: reason,
                matchedFiles: matched,
                stampKey: stampKey,
                cached: hit
            ))
        }

        if tier == .ship {
            for spec in loaded.config.specialistGates {
                let matched = TieredGateGlob.matchingFiles(git.changedFiles, patterns: spec.paths)
                let dirtyIntersects = !git.dirtyFiles.isEmpty && !TieredGateGlob.matchingFiles(git.dirtyFiles, patterns: spec.paths).isEmpty
                let stampKey: String? = (!dirtyIntersects && !git.headSHA.isEmpty)
                    ? computeSpecialistStampKey(gate: spec, repoRoot: loaded.repoRoot, headSHA: git.headSHA, configSHA256: loaded.sha256)
                    : nil
                let hit = (useCache && !matched.isEmpty && stampKey != nil) ? (stampStore.lookup(key: stampKey!) != nil) : false
                let reason = matched.isEmpty ? "no matching changed files" : (hit ? "specialist pass-stamp cache hit" : "matched \(matched.count) file(s) -> role:\(spec.role)")
                entries.append(TieredGatePlanEntry(
                    id: spec.id,
                    label: spec.label,
                    kind: "specialist",
                    selected: !matched.isEmpty && !hit,
                    reason: reason,
                    matchedFiles: matched,
                    stampKey: stampKey,
                    cached: hit
                ))
            }
        }

        return TieredGatePlan(
            repoRoot: loaded.repoRoot,
            tier: tier,
            baseRef: baseRef,
            headSHA: git.headSHA,
            isCleanTree: git.isClean,
            configSHA256: loaded.sha256,
            trusted: trusted,
            changedFiles: git.changedFiles,
            entries: entries
        )
    }

    // MARK: Execution

    func run(
        in directory: String,
        tier: VerificationTier,
        base: String? = nil,
        useCache: Bool = true,
        includeSpecialists: Bool = true,
        requireTrust: Bool = true,
        baseCommitForTamperCheck: String? = nil,
        verbose: Bool = false,
        tabID: UUID? = nil,
        parentTabID: UUID? = nil,
        sandboxModeOverride: WorkspaceSandboxMode? = nil,
        options: TieredGateRunOptions = .live
    ) async throws -> TieredGateRunReport {
        let started = Date()
        // Independently enforce 24h raw test-log retention on every gate run even when no new log is written.
        TestOutputCompactor.pruneExpiredLogs(in: testLogDirOverride)
        if options.snapshot,
           let report = try await runOnSnapshot(
               in: directory, tier: tier, base: base, useCache: useCache, includeSpecialists: includeSpecialists,
               requireTrust: requireTrust, baseCommitForTamperCheck: baseCommitForTamperCheck, verbose: verbose,
               tabID: tabID, parentTabID: parentTabID, sandboxModeOverride: sandboxModeOverride, options: options) {
            return report
        }
        if let baseCommit = baseCommitForTamperCheck, !baseCommit.isEmpty {
            let repoRoot = try resolveRepoRoot(from: directory)
            let cfgPath = (repoRoot as NSString).appendingPathComponent(Self.configRelativePath)
            var st = stat()
            if lstat(cfgPath, &st) != 0, Self.fileExistsInCommit(relativePath: Self.configRelativePath, repoRoot: repoRoot, commit: baseCommit) {
                throw CantripHomeError(
                    403,
                    "\(Self.configRelativePath) was deleted relative to base commit \(baseCommit.prefix(8)); hold for explicit human review."
                )
            }
        }
        let loaded = try loadConfig(in: directory)
        if requireTrust, !trustStore.isTrusted(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256) {
            throw CantripHomeError(
                403,
                "\(Self.configRelativePath) in \(loaded.repoRoot) is not trusted yet (sha256: \(loaded.sha256.prefix(12))). Only the owner can approve it, with `cantrip gates trust --dir \(loaded.repoRoot)` in a terminal."
            )
        }
        if let baseCommit = baseCommitForTamperCheck, !baseCommit.isEmpty {
            try assertMatchesBaseCommit(relativePath: Self.configRelativePath, repoRoot: loaded.repoRoot, baseCommit: baseCommit)
        }

        let planResult = try plan(in: loaded.repoRoot, tier: tier, base: base, useCache: useCache)
        let commandGates = tier == .inner ? loaded.config.innerLoop : loaded.config.shipGate
        let commandByID = Dictionary(uniqueKeysWithValues: commandGates.map { ($0.id, $0) })
        var results: [TieredGateRunEntry] = []
        var ranCount = 0
        var cachedCount = 0
        var skippedCount = 0
        var failedCount = 0

        // 1. Run selected command gates (sequentially to avoid fighting over build caches / CPU).
        for entry in planResult.entries where entry.kind == "command" {
            guard let gate = commandByID[entry.id] else { continue }
            if entry.matchedFiles.isEmpty {
                skippedCount += 1
                results.append(TieredGateRunEntry(
                    id: gate.id, label: gate.label, kind: "command", status: .skipped,
                    durationMS: 0, exitCode: nil, summary: "skipped (no changed files matched)",
                    output: nil, rawLogPath: nil, stampKey: nil, matchedFiles: []
                ))
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "skip", durationMS: 0)
                continue
            }
            if entry.cached, let key = entry.stampKey, let stamp = stampStore.lookup(key: key) {
                cachedCount += 1
                results.append(TieredGateRunEntry(
                    id: gate.id, label: gate.label, kind: "command", status: .cached,
                    durationMS: 0, exitCode: 0,
                    summary: "cached pass (\(key.prefix(10)) · \(stamp.summary))",
                    output: nil, rawLogPath: nil, stampKey: key, matchedFiles: entry.matchedFiles
                ))
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "cache_hit", durationMS: 0)
                continue
            }

            ranCount += 1
            let preHEAD = try requireGitHEAD(repoRoot: loaded.repoRoot)
            let preWorktreeDigest = try currentWorktreeStateDigest(repoRoot: loaded.repoRoot)
            var execResult = executeCommandGate(
                gate,
                repoRoot: loaded.repoRoot,
                tier: tier,
                baseCommit: baseCommitForTamperCheck,
                verbose: verbose,
                tabID: tabID,
                parentTabID: parentTabID,
                sandboxModeOverride: sandboxModeOverride
            )
            // Fail closed if ANY gate mutated HEAD or modified ANY tracked/staged/untracked file
            // (whether the tree started clean OR already dirty), or if state verification itself fails.
            if execResult.status == .passed {
                do {
                    let postHEAD = try requireGitHEAD(repoRoot: loaded.repoRoot)
                    let postWorktreeDigest = try currentWorktreeStateDigest(repoRoot: loaded.repoRoot)
                    let headChanged = postHEAD != preHEAD
                    let treeMutated = postWorktreeDigest != preWorktreeDigest
                    if headChanged || treeMutated {
                        let reason = headChanged
                            ? "gate mutated git HEAD (\(preHEAD.prefix(8)) -> \(postHEAD.prefix(8))) during verification"
                            : "gate mutated repository working tree during verification"
                        execResult = CommandExecOutcome(
                            status: .failed,
                            durationMS: execResult.durationMS,
                            exitCode: 1,
                            summary: "✗ [\(gate.id)] \(reason)",
                            output: "✗ [\(gate.id)] \(reason)",
                            rawLogPath: execResult.rawLogPath
                        )
                    }
                } catch {
                    let safeErr = TestOutputCompactor.redactSecrets(error.localizedDescription)
                    execResult = CommandExecOutcome(
                        status: .failed,
                        durationMS: execResult.durationMS,
                        exitCode: 1,
                        summary: "✗ [\(gate.id)] post-gate tree verification failed: \(safeErr)",
                        output: safeErr,
                        rawLogPath: execResult.rawLogPath
                    )
                }
            }
            if execResult.status == .passed {
                if let key = entry.stampKey, planResult.isCleanTree,
                   isTreeStillCleanAt(repoRoot: loaded.repoRoot, expectedHEAD: planResult.headSHA) {
                    stampStore.record(TieredGatePassStamp(
                        schemaVersion: TieredGateStampStore.schemaVersion,
                        gateID: gate.id,
                        tier: tier.rawValue,
                        stampKey: key,
                        headSHA: planResult.headSHA,
                        createdAt: Date(),
                        durationMS: execResult.durationMS,
                        summary: execResult.summary
                    ))
                }
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "pass", durationMS: execResult.durationMS)
            } else {
                failedCount += 1
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "fail", durationMS: execResult.durationMS)
            }
            results.append(TieredGateRunEntry(
                id: gate.id, label: gate.label, kind: "command", status: execResult.status,
                durationMS: execResult.durationMS, exitCode: execResult.exitCode,
                summary: execResult.summary, output: execResult.output,
                rawLogPath: execResult.rawLogPath, stampKey: entry.stampKey, matchedFiles: entry.matchedFiles,
                timedOut: execResult.status == .failed && execResult.timedOut ? true : nil
            ))
        }

        // 2. Run diff-triggered specialist sign-off gates ONCE IN PARALLEL (ship tier only, and only if command gates passed).
        if tier == .ship, includeSpecialists {
            let tally = await runSpecialistGates(plan: planResult, specialists: loaded.config.specialistGates,
                                                 repoRoot: loaded.repoRoot, blocked: failedCount > 0, verbose: verbose)
            results += tally.entries
            ranCount += tally.ran
            cachedCount += tally.cached
            skippedCount += tally.skipped
            failedCount += tally.failed
        }

        let elapsed = max(1, Int(Date().timeIntervalSince(started) * 1000))
        return TieredGateRunReport(
            repoRoot: loaded.repoRoot,
            tier: tier,
            baseRef: planResult.baseRef,
            headSHA: planResult.headSHA,
            isCleanTree: planResult.isCleanTree,
            passed: failedCount == 0,
            durationMS: elapsed,
            changedFiles: planResult.changedFiles,
            entries: results,
            ranCount: ranCount,
            cachedCount: cachedCount,
            skippedCount: skippedCount,
            failedCount: failedCount
        )
    }

    struct SpecialistTally {
        var entries: [TieredGateRunEntry] = []
        var ran = 0
        var cached = 0
        var skipped = 0
        var failed = 0
    }

    /// Diff-triggered specialist sign-off gates, once in parallel (ship tier, after the command
    /// gates; `blocked` when one of those didn't pass).
    func runSpecialistGates(
        plan planResult: TieredGatePlan,
        specialists: [TieredSpecialistGate],
        repoRoot: String,
        blocked: Bool,
        verbose: Bool
    ) async -> SpecialistTally {
        var tally = SpecialistTally()
        let specByID = Dictionary(specialists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let specialistEntries = planResult.entries.filter { $0.kind == "specialist" }
        var toDispatch: [(TieredGatePlanEntry, TieredSpecialistGate)] = []

        for entry in specialistEntries {
            guard let spec = specByID[entry.id] else { continue }
            if entry.matchedFiles.isEmpty {
                tally.skipped += 1
                tally.entries.append(TieredGateRunEntry(
                    id: spec.id, label: spec.label, kind: "specialist", status: .skipped,
                    durationMS: 0, exitCode: nil, summary: "skipped (no changed files matched)",
                    output: nil, rawLogPath: nil, stampKey: nil, matchedFiles: []
                ))
                telemetryStore.recordGate(gateID: spec.id, tier: "specialist", status: "skip", durationMS: 0)
            } else if entry.cached, let key = entry.stampKey, let stamp = stampStore.lookup(key: key) {
                tally.cached += 1
                tally.entries.append(TieredGateRunEntry(
                    id: spec.id, label: spec.label, kind: "specialist", status: .cached,
                    durationMS: 0, exitCode: 0,
                    summary: "cached GO (\(key.prefix(10)) · \(stamp.summary))",
                    output: nil, rawLogPath: nil, stampKey: key, matchedFiles: entry.matchedFiles
                ))
                telemetryStore.recordGate(gateID: spec.id, tier: "specialist", status: "cache_hit", durationMS: 0)
            } else if blocked {
                tally.skipped += 1
                tally.entries.append(TieredGateRunEntry(
                    id: spec.id, label: spec.label, kind: "specialist", status: .skipped,
                    durationMS: 0, exitCode: nil, summary: "skipped (fix failing command gates before specialist review)",
                    output: nil, rawLogPath: nil, stampKey: entry.stampKey, matchedFiles: entry.matchedFiles
                ))
                telemetryStore.recordGate(gateID: spec.id, tier: "specialist", status: "skip", durationMS: 0)
            } else {
                toDispatch.append((entry, spec))
            }
        }

        if !toDispatch.isEmpty {
            let invoker = self.specialistInvoker
            let root = repoRoot
            let baseRef = planResult.baseRef
            let headSHA = planResult.headSHA
            let parallelResults: [(TieredGatePlanEntry, TieredSpecialistGate, TieredSpecialistVerdict, Int)] =
                await withTaskGroup(of: (TieredGatePlanEntry, TieredSpecialistGate, TieredSpecialistVerdict, Int).self) { group in
                    for (entry, spec) in toDispatch {
                        group.addTask {
                            let t0 = Date()
                            let verdict = await invoker(spec, entry.matchedFiles, root, baseRef, headSHA)
                            let ms = max(1, Int(Date().timeIntervalSince(t0) * 1000))
                            return (entry, spec, verdict, ms)
                        }
                    }
                    var collected: [(TieredGatePlanEntry, TieredSpecialistGate, TieredSpecialistVerdict, Int)] = []
                    for await item in group { collected.append(item) }
                    return collected
                }

            // Preserve declarative config order and always redact specialist summaries/outputs/stamps.
            let orderMap = Dictionary(uniqueKeysWithValues: toDispatch.enumerated().map { ($0.element.0.id, $0.offset) })
            for (entry, spec, verdict, ms) in parallelResults.sorted(by: { (orderMap[$0.0.id] ?? 0) < (orderMap[$1.0.id] ?? 0) }) {
                tally.ran += 1
                let safeSummary = TestOutputCompactor.redactSecrets(verdict.summary)
                let safeRaw = TestOutputCompactor.redactSecrets(verdict.rawOutput)
                if verdict.passed {
                    if let key = entry.stampKey, planResult.isCleanTree {
                        stampStore.record(TieredGatePassStamp(
                            schemaVersion: TieredGateStampStore.schemaVersion,
                            gateID: spec.id,
                            tier: "specialist",
                            stampKey: key,
                            headSHA: planResult.headSHA,
                            createdAt: Date(),
                            durationMS: ms,
                            summary: safeSummary
                        ))
                    }
                    telemetryStore.recordGate(gateID: spec.id, tier: "specialist", status: "pass", durationMS: ms)
                } else {
                    tally.failed += 1
                    telemetryStore.recordGate(gateID: spec.id, tier: "specialist", status: "fail", durationMS: ms)
                }
                tally.entries.append(TieredGateRunEntry(
                    id: spec.id,
                    label: spec.label,
                    kind: "specialist",
                    status: verdict.passed ? .passed : .failed,
                    durationMS: ms,
                    exitCode: verdict.passed ? 0 : 1,
                    summary: safeSummary,
                    output: verdict.passed && !verbose ? nil : safeRaw,
                    rawLogPath: nil,
                    stampKey: entry.stampKey,
                    matchedFiles: entry.matchedFiles
                ))
            }
        }
        return tally
    }

    // MARK: Command Validation & Execution

    struct CommandExecOutcome {
        let status: TieredGateStatus
        let durationMS: Int
        let exitCode: Int32
        let summary: String
        let output: String?
        let rawLogPath: String?
        /// The signal that ended the gate's own process, when one did (never set for a timeout).
        var signal: Int32? = nil
        /// It ran into its own timeout.
        var timedOut = false
        /// The limit it was stopped at, when `timedOut`.
        var limit: TimeInterval? = nil
        /// How much of `durationMS` its compile step took (`GateBuildStep`).
        var buildMS: Int? = nil
    }

    /// Scrubbed subprocess environment passed to tiered gate command runners.
    /// When `sandboxActive` is true, filters `PATH` down to trusted system, Xcode, `/usr/local`, and
    /// canonical `/opt/homebrew/` directories so unexecutable user-home/build-queue shims cannot shadow
    /// trusted binaries under `restrictExecToTrustedRoots: true`.
    static func commandGateEnvironment(
        tier: VerificationTier,
        gateID: String,
        sandboxActive: Bool = true
    ) -> [String: String] {
        var env = GoalPredicateEvaluator.scrubbedCommandEnvironment()
        if sandboxActive {
            env["PATH"] = sanitizedGatePath(from: env["PATH"] ?? "")
        }
        env["CANTRIP_GATE_TIER"] = tier.rawValue
        env["CANTRIP_GATE_ID"] = gateID
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        return env
    }

    static func sanitizedGatePath(
        from rawPath: String,
        homebrewPrefix: String = "/opt/homebrew",
        localPrefix: String = "/usr/local"
    ) -> String {
        let canonicalBrew = try? WorkspaceSandbox.canonicalRealPath(homebrewPrefix, requireExisting: true)
        let brewSlash = canonicalBrew.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let canonicalLocal = try? WorkspaceSandbox.canonicalRealPath(localPrefix, requireExisting: true)
        let localSlash = canonicalLocal.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let systemDirs: Set<String> = [
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
            "/System/Cryptexes/App/usr/bin", "/Library/Apple/usr/bin"
        ]
        let xcodeRoots = WorkspaceSandbox.verifiedRootOwnedXcodeRoots()
        let verifiedXcodeLiteralDirs = Set(WorkspaceSandbox.verifiedAppleSignedXcodeExecLiterals().map {
            ($0 as NSString).deletingLastPathComponent
        })

        func isTrustedPathDir(_ entry: String) -> Bool {
            guard entry.hasPrefix("/"), !entry.contains("\0"), !entry.contains("..") else { return false }
            if systemDirs.contains(entry) { return true }
            guard let resolved = try? WorkspaceSandbox.canonicalRealPath(entry, requireExisting: true) else { return false }
            if systemDirs.contains(resolved) { return true }
            if let canonicalBrew, let brewSlash {
                let isBrewBin = resolved == "\(canonicalBrew)/bin"
                    || resolved == "\(canonicalBrew)/sbin"
                    || ((resolved.hasPrefix("\(brewSlash)Cellar/") || resolved.hasPrefix("\(brewSlash)opt/"))
                        && (resolved.hasSuffix("/bin") || resolved.hasSuffix("/sbin")))
                if isBrewBin {
                    var st = stat()
                    return lstat(resolved, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && (st.st_mode & 0o002) == 0
                }
            }
            if let canonicalLocal, let localSlash {
                let isLocalBin = resolved == "\(canonicalLocal)/bin"
                    || resolved == "\(canonicalLocal)/sbin"
                    || resolved.hasPrefix("\(localSlash)bin/")
                if isLocalBin {
                    var st = stat()
                    return lstat(resolved, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR && (st.st_mode & 0o002) == 0
                }
            }
            if xcodeRoots.contains(where: { resolved.hasPrefix($0 + "/") }) { return true }
            if verifiedXcodeLiteralDirs.contains(resolved) { return true }
            return false
        }

        var kept: [String] = []
        var seen: Set<String> = []
        for entry in rawPath.split(separator: ":").map(String.init) where !entry.isEmpty {
            if isTrustedPathDir(entry), seen.insert(entry).inserted {
                kept.append(entry)
            }
        }
        let defaults = [
            (homebrewPrefix as NSString).appendingPathComponent("bin"),
            (localPrefix as NSString).appendingPathComponent("bin"),
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ]
        for fallback in defaults where isTrustedPathDir(fallback) && seen.insert(fallback).inserted {
            kept.append(fallback)
        }
        return kept.joined(separator: ":")
    }

    func executeCommandGate(
        _ gate: TieredCommandGate,
        repoRoot: String,
        tier: VerificationTier,
        baseCommit: String?,
        verbose: Bool,
        tabID: UUID? = nil,
        parentTabID: UUID? = nil,
        sandboxModeOverride: WorkspaceSandboxMode? = nil,
        extraEnvironment: [String: String] = [:],
        approvalsOf repository: String? = nil
    ) -> CommandExecOutcome {
        let t0 = Date()
        var buildMS: Int?
        if let step = GateBuildStep.step(for: gate) {
            let built = executeCommandGate(step, repoRoot: repoRoot, tier: tier, baseCommit: baseCommit, verbose: false, tabID: tabID,
                                           parentTabID: parentTabID, sandboxModeOverride: sandboxModeOverride, extraEnvironment: extraEnvironment,
                                           approvalsOf: repository)
            if built.timedOut {
                return CommandExecOutcome(status: .failed, durationMS: built.durationMS, exitCode: 124,
                                          summary: built.summary + " while compiling, before its tests ran", output: built.output,
                                          rawLogPath: nil, timedOut: true, limit: built.limit)
            }
            if let signal = built.signal, Self.outsideSignals.contains(signal) { return built }
            buildMS = built.durationMS
        }
        do {
            let sandboxMode = effectiveSandboxMode(
                for: repoRoot,
                tabID: tabID,
                parentTabID: parentTabID,
                override: sandboxModeOverride
            )
            let resolved = try resolveValidatedCommand(
                gate,
                repoRoot: repoRoot,
                baseCommit: baseCommit,
                sandboxMode: sandboxMode,
                approvalsOf: repository
            )
            // Re-verify executable identity (device/inode/SHA-256) and stage any mutable non-root
            // standalone executable or repo script into an immutable 0500 private snapshot to close TOCTOU.
            let (execPath, stagedTemp) = try stageVerifiedExecutableIfNeeded(resolved)
            defer {
                if let stagedTemp { try? FileManager.default.removeItem(at: stagedTemp) }
            }

            let res: ProcessRunner.Result
            if sandboxMode.isActive {
                var env = Self.commandGateEnvironment(tier: tier, gateID: gate.id, sandboxActive: true)
                let verifiedRuntimes = Self.verifiedAuxiliaryRuntimeLiterals(environmentPath: env["PATH"])
                var aug = try Self.toolchainSandboxAugmentation(
                    executable: execPath,
                    arguments: resolved.arguments,
                    repoRoot: repoRoot,
                    workdir: resolved.workdir
                )
                for (k, v) in aug.extraEnvironment { env[k] = v }
                for (k, v) in extraEnvironment { env[k] = v }

                // Confine gate execution inside offline default-deny Seatbelt whenever WorkspaceSandbox is active
                // for the tab or project (root-owned/Apple-signed system & Xcode roots + verified auxiliary runtime
                // literals + exact immutable 0500 staged script literal only) with HOME pinned to private temp.
                let stagedExecLiterals = stagedTemp != nil ? [execPath] : []
                var manifestStageDir: String?
                defer {
                    if let manifestStageDir {
                        chmod(manifestStageDir, 0o700)
                        try? FileManager.default.removeItem(atPath: manifestStageDir)
                    }
                }
                let launchTabID = UUID()
                if let modCache = aug.manifestWrapperModuleCache {
                    let expectedTmp = CantripPaths.cache("sandbox-tmp").appendingPathComponent(launchTabID.uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: expectedTmp, withIntermediateDirectories: true)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: expectedTmp.path)
                    let realExpectedTmp = try WorkspaceSandbox.canonicalRealPath(expectedTmp.path, requireExisting: true)
                    let staged = try Self.stageManifestSwiftcWrapper(
                        privateTempDir: realExpectedTmp,
                        moduleCacheDir: modCache,
                        repoRoot: repoRoot
                    )
                    manifestStageDir = staged.stagingDir
                    aug.extraExecLiterals.append(staged.wrapperPath)
                    aug.extraReadOnlyLiterals.append(staged.wrapperPath)
                    env["SWIFT_EXEC_MANIFEST"] = staged.wrapperPath
                }
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: execPath,
                    arguments: aug.arguments,
                    baseEnvironment: env,
                    workspace: repoRoot,
                    mode: .workspaceWriteOffline,
                    tabID: launchTabID,
                    backend: .localModel,
                    extraAllowedEnvKeys: Set(["CANTRIP_GATE_TIER", "CANTRIP_GATE_ID", "PYTHONDONTWRITEBYTECODE"])
                        .union(aug.extraAllowedEnvKeys).union(extraEnvironment.keys),
                    extraReadOnlyLiterals: aug.extraReadOnlyLiterals,
                    extraReadOnlySubpaths: aug.extraReadOnlySubpaths,
                    extraWritableLiterals: aug.extraWritableLiterals,
                    extraWritableSubpaths: aug.extraWritableSubpaths,
                    extraWritableRegexes: aug.extraWritableRegexes,
                    restrictExecToTrustedRoots: true,
                    extraExecLiterals: stagedExecLiterals + verifiedRuntimes + aug.extraExecLiterals,
                    extraExecSubpaths: aug.extraExecSubpaths,
                    extraExecRegexes: aug.extraExecRegexes,
                    extraMachLookupNames: aug.extraMachLookupNames,
                    includeDirHelperMachLookup: aug.includeDirHelperMachLookup,
                    allowPrivateTempManifestExec: aug.allowPrivateTempManifestExec
                )
                defer {
                    wrapped.materializedProfile.cleanup()
                    try? FileManager.default.removeItem(atPath: wrapped.materializedProfile.profile.privateTempDir)
                }
                let privateTemp = wrapped.materializedProfile.profile.privateTempDir
                for link in aug.tempHomeSymlinks {
                    let dst = (privateTemp as NSString).appendingPathComponent(link.relativePath)
                    let parentDir = (dst as NSString).deletingLastPathComponent
                    try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
                    try? FileManager.default.createSymbolicLink(atPath: dst, withDestinationPath: link.target)
                }
                var sandboxEnv = wrapped.environment
                sandboxEnv["HOME"] = privateTemp
                sandboxEnv["CFFIXED_USER_HOME"] = privateTemp

                res = try runCommand(wrapped.executableURL.path, wrapped.arguments, sandboxEnv, resolved.workdir, gate.effectiveTimeout)
            } else {
                // WorkspaceSandbox is `.off` for this tab/project: trust (`.cantrip/gates.json` SHA),
                // executable allowlist, repo-containment, AgentPolicyGate, TOCTOU staging, and clean-tree
                // tamper checks are still enforced, while running trusted ship gates directly without Seatbelt.
                var env = Self.commandGateEnvironment(tier: tier, gateID: gate.id, sandboxActive: false)
                // Gate scripts lease their Simulator through this binary instead of picking a booted one.
                if let cantripBinary { env["CANTRIP_BIN"] = cantripBinary }
                for (k, v) in extraEnvironment { env[k] = v }
                res = try runCommand(execPath, resolved.arguments, env, resolved.workdir, gate.effectiveTimeout)
            }
            let ms = max(1, Int(Date().timeIntervalSince(t0) * 1000))
            if res.timedOut {
                return CommandExecOutcome(
                    status: .failed, durationMS: ms, exitCode: 124,
                    summary: "✗ [\(gate.id)] timed out after \(Int(gate.effectiveTimeout))s",
                    output: TestOutputCompactor.redactSecrets(String(res.text.suffix(2_000))), rawLogPath: nil,
                    timedOut: true, limit: gate.effectiveTimeout, buildMS: buildMS
                )
            }
            let commandDesc = ([URL(fileURLWithPath: resolved.executable).lastPathComponent] + resolved.arguments).joined(separator: " ")
            let compacted = TestOutputCompactor.compact(
                output: res.text,
                command: commandDesc,
                exitCode: res.status,
                durationMS: ms,
                runnerHint: gate.runner ?? .auto,
                saveRawLog: true,
                logDirOverride: testLogDirOverride
            )
            return CommandExecOutcome(
                status: res.succeeded ? .passed : .failed,
                durationMS: ms,
                exitCode: res.status,
                summary: compacted.summaryLine,
                output: verbose ? TestOutputCompactor.redactSecrets(res.text) : (res.succeeded ? nil : compacted.compactedText),
                rawLogPath: compacted.rawLogPath,
                signal: res.signal, buildMS: buildMS
            )
        } catch {
            let ms = max(1, Int(Date().timeIntervalSince(t0) * 1000))
            let safeErr = TestOutputCompactor.redactSecrets(error.localizedDescription)
            return CommandExecOutcome(
                status: .failed, durationMS: ms, exitCode: 1,
                summary: "✗ [\(gate.id)] \(safeErr)",
                output: safeErr, rawLogPath: nil
            )
        }
    }

    struct ResolvedGateCommand {
        let executable: String
        let arguments: [String]
        let workdir: String
        let isRepoScript: Bool
        let executableSHA256: String
        let executableDevice: UInt64
        let executableInode: UInt64
    }

    func resolveValidatedCommand(
        _ gate: TieredCommandGate,
        repoRoot: String,
        baseCommit: String? = nil,
        policyOverride: AgentPolicyDocument? = nil,
        approvalOverride: CantripHomeApproval? = nil,
        sandboxMode: WorkspaceSandboxMode = .workspaceWriteOffline,
        approvalsOf repository: String? = nil
    ) throws -> ResolvedGateCommand {
        let args = gate.arguments ?? []
        for arg in args {
            guard !arg.contains("\0") else {
                throw CantripHomeError(400, "Gate '\(gate.id)' argument contains NUL byte.")
            }
        }
        let relCwd = (gate.cwd?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty) ?? "."
        guard !relCwd.hasPrefix("/"), !relCwd.hasPrefix("~"), !relCwd.split(separator: "/").contains("..") else {
            throw CantripHomeError(403, "Gate '\(gate.id)' cwd must stay relative inside the repository.")
        }
        let joinedCwd = relCwd == "." ? repoRoot : (repoRoot as NSString).appendingPathComponent(relCwd)
        let canonicalCwd = try WorkspaceSandbox.canonicalRealPath(joinedCwd, requireExisting: true)
        guard canonicalCwd == repoRoot || canonicalCwd.hasPrefix(repoRoot + "/") else {
            throw CantripHomeError(403, "Gate '\(gate.id)' cwd escaped repository root via symlink.")
        }

        if let rawScript = gate.script?.trimmingCharacters(in: .whitespacesAndNewlines), !rawScript.isEmpty {
            guard !rawScript.hasPrefix("/"), !rawScript.hasPrefix("~"), !rawScript.split(separator: "/").contains("..") else {
                throw CantripHomeError(403, "Gate '\(gate.id)' script must be a repo-relative path.")
            }
            let fullScript = (repoRoot as NSString).appendingPathComponent(rawScript)
            let canonicalScript = try WorkspaceSandbox.canonicalRealPath(fullScript, requireExisting: true)
            guard canonicalScript.hasPrefix(repoRoot + "/") else {
                throw CantripHomeError(403, "Gate '\(gate.id)' script symlinked outside repository.")
            }
            guard FileManager.default.isExecutableFile(atPath: canonicalScript) else {
                throw CantripHomeError(400, "Gate '\(gate.id)' script is not executable: \(rawScript)")
            }
            if let baseCommit, !baseCommit.isEmpty {
                let rel = String(canonicalScript.dropFirst(repoRoot.count + 1))
                try assertMatchesBaseCommit(relativePath: rel, repoRoot: repoRoot, baseCommit: baseCommit, approvalsOf: repository)
            }
            try enforceAgentPolicy(executable: canonicalScript, arguments: args, workdir: canonicalCwd,
                                   policyOverride: policyOverride, approvalOverride: approvalOverride, sandboxMode: sandboxMode)
            let identity = try inspectGateExecutable(at: canonicalScript)
            return ResolvedGateCommand(
                executable: canonicalScript,
                arguments: args,
                workdir: canonicalCwd,
                isRepoScript: true,
                executableSHA256: identity.sha256,
                executableDevice: identity.device,
                executableInode: identity.inode
            )
        }

        guard let rawExe = gate.executable?.trimmingCharacters(in: .whitespacesAndNewlines), !rawExe.isEmpty else {
            throw CantripHomeError(400, "Gate '\(gate.id)' must declare either 'executable' or 'script'.")
        }
        let resolvedExe = try resolveTrustedExecutable(rawExe)
        try enforceAgentPolicy(executable: resolvedExe, arguments: args, workdir: canonicalCwd,
                               policyOverride: policyOverride, approvalOverride: approvalOverride, sandboxMode: sandboxMode)
        let identity = try inspectGateExecutable(at: resolvedExe)
        return ResolvedGateCommand(
            executable: resolvedExe,
            arguments: args,
            workdir: canonicalCwd,
            isRepoScript: false,
            executableSHA256: identity.sha256,
            executableDevice: identity.device,
            executableInode: identity.inode
        )
    }

    private struct GateExecutableIdentity {
        let sha256: String
        let device: UInt64
        let inode: UInt64
        let uid: uid_t
        let mode: mode_t
        let bytes: Data
    }

    private func inspectGateExecutable(at path: String) throws -> GateExecutableIdentity {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw CantripHomeError(403, "Could not open gate executable without following symlinks (errno=\(errno)).")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o111) != 0, (st.st_mode & 0o002) == 0 else {
            throw CantripHomeError(403, "Gate executable failed safety verification.")
        }
        guard st.st_size <= 64 * 1024 * 1024 else {
            throw CantripHomeError(400, "Gate executable exceeds maximum verifiable size.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = (try? handle.readToEnd()) ?? Data()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return GateExecutableIdentity(
            sha256: hash,
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: st.st_ino,
            uid: st.st_uid,
            mode: st.st_mode,
            bytes: bytes
        )
    }

    func stageVerifiedExecutableIfNeeded(_ resolved: ResolvedGateCommand) throws -> (String, URL?) {
        let live = try inspectGateExecutable(at: resolved.executable)
        guard live.sha256 == resolved.executableSHA256,
              live.device == resolved.executableDevice,
              live.inode == resolved.executableInode else {
            throw CantripHomeError(409, "Gate executable changed between validation and execution (TOCTOU mismatch); refused.")
        }
        let isImmutableSystem = !resolved.isRepoScript && live.uid == 0 && (live.mode & 0o022) == 0
            && (resolved.executable.hasPrefix("/bin/") || resolved.executable.hasPrefix("/usr/bin/"))
        if isImmutableSystem {
            return (resolved.executable, nil)
        }
        // Fail closed on mutable package-manager module entrypoints that cannot be staged standalone
        // (route them through root-owned immutable `/usr/bin/make` targets instead).
        if !resolved.isRepoScript && resolved.executable.contains("/node_modules/") {
            throw CantripHomeError(403, "Refusing mutable package-manager entrypoint '\(resolved.executable)' (TOCTOU risk); use a root-owned system tool or immutable Make target.")
        }
        // Stage ALL repo scripts and standalone mutable non-root executables into an isolated 0700/0500 snapshot.
        let stageDir = CantripPaths.cache("gate-script-stage", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stageDir.path)
        let stageURL = stageDir.appendingPathComponent("gate-\(UUID().uuidString)")
        let wfd = open(stageURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o500)
        guard wfd >= 0 else {
            throw CantripHomeError(500, "Could not stage immutable gate executable (errno=\(errno)).")
        }
        let written = live.bytes.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(wfd, base, live.bytes.count)
        }
        let chmodOK = fchmod(wfd, 0o500) == 0
        close(wfd)
        guard written == live.bytes.count, chmodOK else {
            try? FileManager.default.removeItem(at: stageURL)
            throw CantripHomeError(500, "Failed to finalize staged gate executable.")
        }
        return (stageURL.path, stageURL)
    }

    private func resolveTrustedExecutable(_ raw: String) throws -> String {
        let trustedRoots = Self.trustedToolDirs.compactMap { try? WorkspaceSandbox.canonicalRealPath($0, requireExisting: true) }
        func validateCanonical(_ candidate: String) throws -> String {
            let canonical = try WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true)
            let base = URL(fileURLWithPath: canonical).lastPathComponent.lowercased()
            let origBase = URL(fileURLWithPath: candidate).lastPathComponent.lowercased()
            guard Self.allowedExecutableBasenames.contains(base) || Self.allowedExecutableBasenames.contains(origBase) else {
                throw CantripHomeError(403, "Gate executable '\(origBase)' is not in the permitted verification allowlist.")
            }
            guard trustedRoots.contains(where: { canonical.hasPrefix($0 + "/") }) else {
                throw CantripHomeError(403, "Gate executable '\(canonical)' resolves outside trusted system tool roots.")
            }
            guard !canonical.contains("/node_modules/") else {
                throw CantripHomeError(403, "Gate executable '\(canonical)' is a mutable package-manager entrypoint; use a root-owned system tool or Make target.")
            }
            var st = stat()
            guard stat(canonical, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o002) == 0 else {
                throw CantripHomeError(403, "Gate executable '\(canonical)' failed file safety verification.")
            }
            return canonical
        }

        if raw.hasPrefix("/") {
            return try validateCanonical(raw)
        }
        guard !raw.contains("/"), Self.allowedExecutableBasenames.contains(raw.lowercased()) else {
            throw CantripHomeError(403, "Gate executable '\(raw)' is not in the permitted verification allowlist.")
        }
        for dir in Self.trustedToolDirs {
            let candidate = (dir as NSString).appendingPathComponent(raw)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return try validateCanonical(candidate)
            }
        }
        throw CantripHomeError(404, "Could not locate allowlisted tool '\(raw)' in trusted system paths.")
    }

    /// Unattended gate policy enforcement: strictly requires `.allow` and fails closed on
    /// `.deny`, `.ask`, AND `.prompt` (never silently executing unapproved commands).
    private func enforceAgentPolicy(
        executable: String,
        arguments: [String],
        workdir: String,
        policyOverride: AgentPolicyDocument? = nil,
        approvalOverride: CantripHomeApproval? = nil,
        sandboxMode: WorkspaceSandboxMode = .workspaceWriteOffline
    ) throws {
        let cmdLine = ([executable] + arguments).joined(separator: " ")
        let req = CantripHomeActionRequest(kind: .shell, command: cmdLine, cwd: workdir)
        var ctx = AgentPolicyContext.current(workdir: workdir)
        ctx.sandboxMode = sandboxMode
        let approval: CantripHomeApproval = approvalOverride ?? self.approvalOverride ?? (AppSettings.shared.allowActions ? .automatic : .ask)
        let outcome = AgentPolicyGate.decide(
            req,
            guardrail: nil,
            approval: approval,
            label: "Tiered Gate",
            workdir: workdir,
            policy: policyOverride,
            context: ctx,
            evaluateHooks: false
        )
        switch outcome {
        case .allow:
            break
        case .deny(let reason, let by):
            throw CantripHomeError(403, "Blocked by \(by): \(reason)")
        case .ask(let title, _, _, let source, _):
            throw CantripHomeError(403, "Gate command requires interactive approval (\(source): \(title)) and cannot auto-run unattended.")
        case .prompt:
            throw CantripHomeError(403, "Gate command requires explicit approval (.prompt) — add an allow rule in Agent Policy or enable Act on my behalf.")
        }
    }

    // MARK: Git State & Content-Addressed Input Hashing

    private struct GitInspection {
        let headSHA: String
        let isClean: Bool
        let dirtyFiles: [String]
        let changedFiles: [String]
    }

    func resolveRepoRoot(from directory: String) throws -> String {
        let canonicalDir = try WorkspaceSandbox.canonicalRealPath(directory, requireExisting: true)
        if let res = try? ProcessRunner.run("/usr/bin/git", ["-C", canonicalDir, "rev-parse", "--show-toplevel"],
                                            errorOutput: .discard, timeout: 10),
           res.succeeded {
            let raw = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                return try WorkspaceSandbox.canonicalRealPath(raw, requireExisting: true)
            }
        }
        return canonicalDir
    }

    private func inspectGitState(repoRoot: String, tier: VerificationTier, baseRef: String) -> GitInspection {
        let head = (try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "rev-parse", "HEAD"],
                                           errorOutput: .discard, timeout: 10))
            .flatMap { $0.succeeded ? $0.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil } ?? ""

        // Dirty files (modified, staged, untracked) via porcelain (use raw untrimmed stdout so leading status space is preserved).
        var dirty: [String] = []
        if let status = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "status", "--porcelain", "-uall"],
                                               errorOutput: .discard, timeout: 10),
           status.succeeded {
            let rawPorcelain = String(decoding: status.output, as: UTF8.self)
            for line in rawPorcelain.components(separatedBy: .newlines) where line.count >= 4 {
                var path = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                if let arrow = path.range(of: " -> ") {
                    path = String(path[arrow.upperBound...])
                }
                if path.hasPrefix("\""), path.hasSuffix("\""), path.count >= 2 {
                    path = String(path.dropFirst().dropLast())
                }
                if !path.isEmpty { dirty.append(path) }
            }
        }

        var changed: Set<String> = Set(dirty)
        if tier == .ship {
            if let diff = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--name-only", "\(baseRef)...HEAD"],
                                                 errorOutput: .discard, timeout: 10),
               diff.succeeded {
                for line in diff.text.components(separatedBy: .newlines) where !line.isEmpty {
                    changed.insert(line)
                }
            } else if let diff = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--name-only", "HEAD~1...HEAD"],
                                                        errorOutput: .discard, timeout: 10),
                      diff.succeeded {
                for line in diff.text.components(separatedBy: .newlines) where !line.isEmpty {
                    changed.insert(line)
                }
            }
        } else if changed.isEmpty {
            // Inner tier on a clean tree inspects the latest commit diff (or baseRef...HEAD if ahead).
            let refSpec = (baseRef != "HEAD") ? "\(baseRef)...HEAD" : "HEAD~1...HEAD"
            if let diff = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--name-only", refSpec],
                                                 errorOutput: .discard, timeout: 10),
               diff.succeeded {
                for line in diff.text.components(separatedBy: .newlines) where !line.isEmpty {
                    changed.insert(line)
                }
            }
            if changed.isEmpty,
               let diff = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--name-only", "HEAD~1...HEAD"],
                                                 errorOutput: .discard, timeout: 10),
               diff.succeeded {
                for line in diff.text.components(separatedBy: .newlines) where !line.isEmpty {
                    changed.insert(line)
                }
            }
        }

        return GitInspection(
            headSHA: head,
            isClean: dirty.isEmpty,
            dirtyFiles: Array(Set(dirty)).sorted(),
            changedFiles: Array(changed).sorted()
        )
    }

    /// Shared repository build/toolchain definition globs always folded into every gate's stamp key
    /// so editing Makefile, Package.swift, Scripts, tsconfig, or project.yml invalidates cached stamps.
    private static let sharedBuildInputPatterns: [String] = [
        "Makefile", "Package.swift", "Package.resolved",
        "Scripts/**", ".cantrip/**",
        "**/package.json", "**/package-lock.json", "**/pnpm-lock.yaml",
        "**/tsconfig*.json", "**/project.yml"
    ]

    /// Computes a content-addressed SHA-256 stamp key combining gate definition, config SHA,
    /// resolved executable binary hash, active toolchain identifier, shared build-definition blob SHAs,
    /// and the exact git blob SHAs of every tracked file matching `gate.paths`.
    private func computeCommandStampKey(
        gate: TieredCommandGate,
        tier: VerificationTier,
        repoRoot: String,
        headSHA: String,
        configSHA256: String,
        auxiliaryRuntimeDigest: String
    ) -> String {
        var hasher = SHA256()
        func feed(_ s: String) {
            let d = Data(s.utf8)
            var len = UInt64(d.count).bigEndian
            hasher.update(data: Data(bytes: &len, count: MemoryLayout<UInt64>.size))
            hasher.update(data: d)
        }
        feed("cantrip-gate-stamp-v\(TieredGateStampStore.schemaVersion)")
        feed(tier.rawValue)
        feed(gate.id)
        feed(gate.executable ?? "")
        feed(gate.script ?? "")
        feed((gate.arguments ?? []).joined(separator: "\u{1f}"))
        feed(gate.cwd ?? ".")
        feed(configSHA256)
        feed(ProcessInfo.processInfo.environment["DEVELOPER_DIR"] ?? "")
        // The selected Xcode's build: a pass on one SDK never counts for another.
        feed(GateToolchain.selectedXcode()?.build ?? "")
        if let resolved = try? resolveValidatedCommand(gate, repoRoot: repoRoot) {
            feed(fileSHA256OrPath(resolved.executable))
        }
        feed(auxiliaryRuntimeDigest)
        let effectivePatterns = gate.paths + Self.sharedBuildInputPatterns
        feed(matchingTreeBlobDigest(repoRoot: repoRoot, headSHA: headSHA, patterns: effectivePatterns))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func computeAuxiliaryRuntimeDigest() -> String {
        var hasher = SHA256()
        for rt in Self.verifiedAuxiliaryRuntimeLiterals() {
            let d = Data(fileSHA256OrPath(rt).utf8)
            var len = UInt64(d.count).bigEndian
            hasher.update(data: Data(bytes: &len, count: MemoryLayout<UInt64>.size))
            hasher.update(data: d)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func fileSHA256OrPath(_ path: String) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return path }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return path }
        if st.st_size <= 16 * 1024 * 1024 {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            if let data = try? handle.readToEnd() {
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        return "\(path):\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)"
    }

    private static let auxiliaryRuntimeNames: [String] = [
        "python3", "python3.14", "python3.13", "python3.12", "python3.11", "python3.10",
        "pytest",
        "node", "npm", "npx", "pnpm", "yarn",
        "git",
        "cargo", "go", "ctest"
    ]

    private static let homebrewNodePackageManagerNames: Set<String> = [
        "npm", "npx", "pnpm", "yarn"
    ]

    /// Returns strictly verified canonical auxiliary runtime executables and their required internal
    /// helper binaries (e.g. Homebrew Python's `Python.app/Contents/MacOS/Python` and `#!` interpreters
    /// inside `/opt/homebrew/Cellar/`). Every admitted literal must be a regular executable file opened with
    /// `O_NOFOLLOW`, non-group/world-writable (`(st_mode & 0o022) == 0`), contained within its canonical
    /// prefix (`/usr/local/` with `uid == 0`, or `/opt/homebrew/Cellar/` — plus `/opt/homebrew/lib/node_modules/{npm,pnpm,yarn}/`
    /// for Homebrew package-manager CLIs — with `uid == 0 || uid == getuid()`), and with safe non-world-writable
    /// ancestor directories. Inside Seatbelt, `/opt/homebrew` and `/usr/local` remain strictly read-only.
    static func verifiedAuxiliaryRuntimeLiterals(
        homebrewBinDir: String = "/opt/homebrew/bin",
        homebrewPrefix: String = "/opt/homebrew",
        localBinDir: String = "/usr/local/bin",
        localPrefix: String = "/usr/local",
        environmentPath: String? = nil,
        allowedHomebrewUIDs: Set<uid_t>? = nil
    ) -> [String] {
        var verified: [String] = []
        var seen: Set<String> = []
        let brewUIDs = allowedHomebrewUIDs ?? Set<uid_t>([0, getuid()])

        func verifySafeAncestors(of path: String, rootPrefix: String, allowedUIDs: Set<uid_t>) -> Bool {
            let rootSlash = rootPrefix.hasSuffix("/") ? rootPrefix : rootPrefix + "/"
            var current = (path as NSString).deletingLastPathComponent
            while current == rootPrefix || current.hasPrefix(rootSlash) {
                var st = stat()
                guard lstat(current, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFDIR,
                      allowedUIDs.contains(st.st_uid),
                      (st.st_mode & 0o002) == 0 else {
                    return false
                }
                if current == rootPrefix { break }
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current { break }
                current = parent
            }
            return true
        }

        func shebangInterpreter(fd: Int32) -> String? {
            var buf = [UInt8](repeating: 0, count: 512)
            let n = pread(fd, &buf, buf.count, 0)
            guard n >= 3, buf[0] == 0x23, buf[1] == 0x21 else { return nil }
            let slice = buf[2..<n]
            let endIdx = slice.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) ?? slice.endIndex
            guard let line = String(bytes: slice[..<endIdx], encoding: .utf8) else { return nil }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let token = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
            return String(token)
        }

        func isAllowedCanonicalLocation(
            resolved: String,
            allowedPrefix: String,
            isHomebrewRoot: Bool,
            allowPackageManagerLib: Bool
        ) -> Bool {
            let prefixSlash = allowedPrefix.hasSuffix("/") ? allowedPrefix : allowedPrefix + "/"
            guard resolved.hasPrefix(prefixSlash) else { return false }
            guard isHomebrewRoot else { return true }
            if resolved.hasPrefix("\(prefixSlash)Cellar/") { return true }
            if allowPackageManagerLib {
                let allowedNodeModuleRoots = [
                    "\(prefixSlash)lib/node_modules/npm/",
                    "\(prefixSlash)lib/node_modules/pnpm/",
                    "\(prefixSlash)lib/node_modules/yarn/"
                ]
                return allowedNodeModuleRoots.contains(where: { resolved.hasPrefix($0) })
            }
            return false
        }

        func verifyAndCollect(
            candidate: String,
            allowedPrefix: String,
            allowedUIDs: Set<uid_t>,
            isHomebrewRoot: Bool,
            allowPackageManagerLib: Bool,
            depth: Int
        ) {
            guard depth <= 2,
                  FileManager.default.isExecutableFile(atPath: candidate),
                  let resolved = try? WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true) else {
                return
            }
            guard isAllowedCanonicalLocation(
                resolved: resolved,
                allowedPrefix: allowedPrefix,
                isHomebrewRoot: isHomebrewRoot,
                allowPackageManagerLib: allowPackageManagerLib
            ),
                  seen.insert(resolved).inserted else {
                return
            }
            guard verifySafeAncestors(of: resolved, rootPrefix: allowedPrefix, allowedUIDs: allowedUIDs) else {
                return
            }
            let fd = open(resolved, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  allowedUIDs.contains(st.st_uid),
                  (st.st_mode & 0o111) != 0,
                  (st.st_mode & 0o022) == 0 else {
                return
            }
            verified.append(resolved)

            if depth < 2 {
                // Homebrew macOS Python framework stubs (`.../Python.framework/Versions/X.Y/bin/python3.X`)
                // posix_spawn `../Resources/Python.app/Contents/MacOS/Python`.
                let binDir = (resolved as NSString).deletingLastPathComponent
                if (binDir as NSString).lastPathComponent == "bin",
                   resolved.contains("/Python.framework/Versions/") {
                    let versionDir = (binDir as NSString).deletingLastPathComponent
                    let appBinary = (versionDir as NSString).appendingPathComponent("Resources/Python.app/Contents/MacOS/Python")
                    verifyAndCollect(
                        candidate: appBinary,
                        allowedPrefix: allowedPrefix,
                        allowedUIDs: allowedUIDs,
                        isHomebrewRoot: isHomebrewRoot,
                        allowPackageManagerLib: false,
                        depth: depth + 1
                    )
                }

                // Follow `#!` script interpreters inside the same trusted prefix (e.g. Homebrew pytest/pnpm).
                if let interp = shebangInterpreter(fd: fd),
                   interp.hasPrefix("/"),
                   interp != "/usr/bin/env",
                   !interp.hasPrefix("/bin/"),
                   !interp.hasPrefix("/usr/bin/") {
                    verifyAndCollect(
                        candidate: interp,
                        allowedPrefix: allowedPrefix,
                        allowedUIDs: allowedUIDs,
                        isHomebrewRoot: isHomebrewRoot,
                        allowPackageManagerLib: false,
                        depth: depth + 1
                    )
                }
            }
        }

        var scannedBinDirs: Set<String> = []
        func scanRoot(binDir: String, prefix: String, allowedUIDs: Set<uid_t>, isHomebrewRoot: Bool) {
            guard let canonicalPrefix = try? WorkspaceSandbox.canonicalRealPath(prefix, requireExisting: true),
                  let canonicalBinDir = try? WorkspaceSandbox.canonicalRealPath(binDir, requireExisting: true) else {
                return
            }
            let prefixSlash = canonicalPrefix.hasSuffix("/") ? canonicalPrefix : canonicalPrefix + "/"
            guard canonicalBinDir.hasPrefix(prefixSlash),
                  canonicalBinDir.hasSuffix("/bin") || canonicalBinDir.hasSuffix("/sbin"),
                  scannedBinDirs.insert(canonicalBinDir).inserted else {
                return
            }
            var binStat = stat()
            guard lstat(canonicalBinDir, &binStat) == 0,
                  (binStat.st_mode & S_IFMT) == S_IFDIR,
                  allowedUIDs.contains(binStat.st_uid),
                  (binStat.st_mode & 0o002) == 0,
                  verifySafeAncestors(of: canonicalBinDir, rootPrefix: canonicalPrefix, allowedUIDs: allowedUIDs) else {
                return
            }
            for name in Self.auxiliaryRuntimeNames {
                let path = (canonicalBinDir as NSString).appendingPathComponent(name)
                verifyAndCollect(
                    candidate: path,
                    allowedPrefix: canonicalPrefix,
                    allowedUIDs: allowedUIDs,
                    isHomebrewRoot: isHomebrewRoot,
                    allowPackageManagerLib: Self.homebrewNodePackageManagerNames.contains(name),
                    depth: 0
                )
            }
        }

        scanRoot(binDir: localBinDir, prefix: localPrefix, allowedUIDs: [0], isHomebrewRoot: false)
        // Also scan any keg-only Homebrew bin directories present in the gate PATH (e.g. `/opt/homebrew/opt/node@22/bin`),
        // strictly requiring canonical containment inside `homebrewPrefix` and identical ownership/mode checks.
        let effectivePath = environmentPath ?? Self.commandGateEnvironment(tier: .inner, gateID: "")["PATH"] ?? ""
        for entry in effectivePath.split(separator: ":").map(String.init) where !entry.isEmpty {
            scanRoot(binDir: entry, prefix: homebrewPrefix, allowedUIDs: brewUIDs, isHomebrewRoot: true)
        }
        scanRoot(binDir: homebrewBinDir, prefix: homebrewPrefix, allowedUIDs: brewUIDs, isHomebrewRoot: true)
        return verified
    }

    func requireGitHEAD(repoRoot: String) throws -> String {
        let headRes = try ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "rev-parse", "HEAD"],
                                            errorOutput: .discard, timeout: 10)
        guard headRes.succeeded else {
            throw CantripHomeError(500, "git rev-parse HEAD failed (exit \(headRes.status)).")
        }
        let sha = headRes.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sha.isEmpty else {
            throw CantripHomeError(500, "git rev-parse HEAD returned empty SHA.")
        }
        return sha
    }

    private func currentGitPorcelain(repoRoot: String) -> String {
        guard let statusRes = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "status", "--porcelain", "-uall"],
                                                     errorOutput: .discard, timeout: 10),
              statusRes.succeeded else { return "" }
        return String(decoding: statusRes.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Computes a fail-closed SHA-256 snapshot over NUL-delimited `git status --porcelain -z -uall`,
    /// staged diff, unstaged diff, and EVERY untracked entry (regular files via `O_NOFOLLOW`, symlinks
    /// via `readlink`, or mode/stat metadata). Throws on any git or filesystem read failure.
    func currentWorktreeStateDigest(repoRoot: String) throws -> String {
        var hasher = SHA256()
        func feed(_ data: Data) {
            var len = UInt64(data.count).bigEndian
            hasher.update(data: Data(bytes: &len, count: MemoryLayout<UInt64>.size))
            hasher.update(data: data)
        }
        let statusRes = try ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "status", "--porcelain", "-z", "-uall"],
                                              errorOutput: .discard, timeout: 10)
        guard statusRes.succeeded else {
            throw CantripHomeError(500, "git status --porcelain -z failed (exit \(statusRes.status)).")
        }
        feed(statusRes.output)

        let diffRes = try ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff"],
                                            errorOutput: .discard, timeout: 10)
        guard diffRes.succeeded else {
            throw CantripHomeError(500, "git diff failed (exit \(diffRes.status)).")
        }
        feed(diffRes.output)

        let cachedRes = try ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--cached"],
                                              errorOutput: .discard, timeout: 10)
        guard cachedRes.succeeded else {
            throw CantripHomeError(500, "git diff --cached failed (exit \(cachedRes.status)).")
        }
        feed(cachedRes.output)

        // Parse NUL-delimited entries (no quote mangling for spaces/special characters).
        let records = statusRes.output.split(separator: 0x00, omittingEmptySubsequences: true)
        var i = 0
        while i < records.count {
            let rec = records[i]
            let text = String(decoding: rec, as: UTF8.self)
            // Rename/copy entries consume an additional NUL-delimited origin path.
            let isRename = text.hasPrefix("R") || text.hasPrefix("C") || (text.count >= 2 && (text[text.index(after: text.startIndex)] == "R" || text[text.index(after: text.startIndex)] == "C"))
            if text.hasPrefix("?? "), text.count > 3 {
                let rel = String(text.dropFirst(3))
                let full = (repoRoot as NSString).appendingPathComponent(rel)
                var st = stat()
                guard lstat(full, &st) == 0 else {
                    throw CantripHomeError(500, "lstat failed while hashing untracked entry '\(rel)' (errno=\(errno)).")
                }
                feed(Data("UNTRACKED:\(rel)".utf8))
                let kind = st.st_mode & S_IFMT
                if kind == S_IFREG {
                    let fd = open(full, O_RDONLY | O_NOFOLLOW)
                    guard fd >= 0 else {
                        throw CantripHomeError(500, "open(O_NOFOLLOW) failed on untracked file '\(rel)' (errno=\(errno)).")
                    }
                    defer { close(fd) }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    let bytes = try handle.readToEnd() ?? Data()
                    feed(Data("REG".utf8))
                    feed(bytes)
                } else if kind == S_IFLNK {
                    var buf = [CChar](repeating: 0, count: Int(PATH_MAX))
                    let n = readlink(full, &buf, buf.count - 1)
                    guard n >= 0 else {
                        throw CantripHomeError(500, "readlink failed on untracked symlink '\(rel)' (errno=\(errno)).")
                    }
                    buf[n] = 0
                    feed(Data("LNK:\(String(cString: buf))".utf8))
                } else {
                    feed(Data("OTHER:\(st.st_mode):\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec)".utf8))
                }
            }
            i += isRename ? 2 : 1
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func isTreeStillCleanAt(repoRoot: String, expectedHEAD: String) -> Bool {
        guard !expectedHEAD.isEmpty,
              let liveHEAD = try? requireGitHEAD(repoRoot: repoRoot),
              liveHEAD == expectedHEAD else { return false }
        return currentGitPorcelain(repoRoot: repoRoot).isEmpty
    }

    static func fileExistsInCommit(relativePath: String, repoRoot: String, commit: String?) -> Bool {
        guard let commit, !commit.isEmpty else { return false }
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "cat-file", "-e", "\(commit):\(relativePath)"],
                                               errorOutput: .discard, timeout: 10) else { return false }
        return res.succeeded
    }

    private func computeSpecialistStampKey(
        gate: TieredSpecialistGate,
        repoRoot: String,
        headSHA: String,
        configSHA256: String
    ) -> String {
        var hasher = SHA256()
        func feed(_ s: String) {
            let d = Data(s.utf8)
            var len = UInt64(d.count).bigEndian
            hasher.update(data: Data(bytes: &len, count: MemoryLayout<UInt64>.size))
            hasher.update(data: d)
        }
        feed("cantrip-specialist-stamp-v\(TieredGateStampStore.schemaVersion)")
        feed(gate.id)
        feed(gate.role)
        feed(gate.prompt)
        feed(configSHA256)
        feed(matchingTreeBlobDigest(repoRoot: repoRoot, headSHA: headSHA, patterns: gate.paths))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func matchingTreeBlobDigest(repoRoot: String, headSHA: String, patterns: [String]) -> String {
        // Broad "**" gates bind directly to full HEAD commit SHA.
        if patterns.contains("**") { return "HEAD:\(headSHA)" }
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "ls-tree", "-r", headSHA],
                                               errorOutput: .discard, timeout: 10),
              res.succeeded else {
            return "HEAD:\(headSHA)"
        }
        var hasher = SHA256()
        var matchedAny = false
        for line in res.text.components(separatedBy: .newlines) {
            // Format: "<mode> <type> <object>\t<path>"
            guard let tabIdx = line.firstIndex(of: "\t") else { continue }
            let path = String(line[line.index(after: tabIdx)...])
            guard patterns.contains(where: { TieredGateGlob.matches(path, pattern: $0) }) else { continue }
            let meta = line[..<tabIdx].split(separator: " ")
            guard meta.count >= 3 else { continue }
            let blobSHA = String(meta[2])
            hasher.update(data: Data("\(blobSHA)\t\(path)\n".utf8))
            matchedAny = true
        }
        guard matchedAny else { return "HEAD:\(headSHA)" }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `repository`: whose approvals count when `repoRoot` is a verification checkout of it.
    func assertMatchesBaseCommit(relativePath: String, repoRoot: String, baseCommit: String, approvalsOf repository: String? = nil) throws {
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "diff", "--name-only", "\(baseCommit)...HEAD", "--", relativePath],
                                               errorOutput: .discard, timeout: 10),
              res.succeeded else { return }
        if !res.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !ProtectedFileApproval.isApproved(relativePath, in: repoRoot, base: baseCommit, approvalsOf: repository) {
            throw CantripHomeError(
                403,
                "\(relativePath) was modified relative to base commit \(baseCommit.prefix(8)); hold for explicit human review before running."
            )
        }
    }

    // MARK: Default Live Specialist Sign-Off Invoker (Dynamic Role Resolution, Zero Hardcoded UUIDs)

    @MainActor
    static func resolveLocalSpecialist(forRole role: String) -> SpecialistAgent? {
        let needle = role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let keywords: [String]
        switch needle {
        case "security", "privacy", "security-privacy":
            keywords = ["security", "privacy", "auditor"]
        case "ui-ux", "design", "ui":
            keywords = ["ui / ux", "ui/ux", "design critic", "duo design"]
        case "ios-qa", "ios", "release", "qa":
            keywords = ["ios", "duo qa", "release gatekeeper"]
        case "perf", "performance", "game":
            keywords = ["perf", "performance", "architect"]
        default:
            keywords = [needle]
        }
        let agents = SpecialistAgentStore.shared.agents
        return agents.first { agent in
            guard agent.canAccessCodingProjects else { return false }
            let haystack = "\(agent.name) \(agent.subtitle) \(agent.expertise)".lowercased()
            return keywords.contains { haystack.contains($0) }
        }
    }

    /// Requires an explicit standalone verdict line (`GO` or `NO-GO`, optionally bold/followed by `:`/`—`/`-`).
    /// Any standalone `NO-GO` line fails closed; incidental prose like "good to go" never falsely passes.
    static func parseSpecialistVerdict(reply: String) -> Bool {
        let noGoRx = try! NSRegularExpression(
            pattern: #"^\s*(?:\*{1,2})?NO[- ]?GO\b(?:\*{1,2})?(?:\s*(?:[:—–-].*|to\s+push.*|for\s+.*))?$"#,
            options: [.caseInsensitive]
        )
        let goRx = try! NSRegularExpression(
            pattern: #"^\s*(?:\*{1,2})?GO\b(?:\*{1,2})?(?:\s*(?:[:—–-].*|to\s+push.*|for\s+.*))?$"#,
            options: [.caseInsensitive]
        )
        var sawGo = false
        for rawLine in reply.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let range = NSRange(line.startIndex..., in: line)
            if noGoRx.firstMatch(in: line, range: range) != nil {
                return false
            }
            if goRx.firstMatch(in: line, range: range) != nil {
                sawGo = true
            }
        }
        return sawGo
    }

    private static let defaultSpecialistInvoker: @Sendable (TieredSpecialistGate, [String], String, String, String) async -> TieredSpecialistVerdict = { gate, matchedFiles, repoRoot, baseRef, headSHA in
        guard let agent = await MainActor.run(body: { resolveLocalSpecialist(forRole: gate.role) }) else {
            // Fail closed when a required ship-gate specialist role is not configured locally.
            return TieredSpecialistVerdict(
                passed: false,
                summary: "no local specialist configured for role '\(gate.role)' (pass --skip-specialists to waive explicitly)",
                rawOutput: ""
            )
        }
        let fileList = matchedFiles.prefix(40).joined(separator: ", ")
        let question = """
        Ship-gate review (\(gate.id)) for \(baseRef)...\(headSHA.prefix(8)) in \(repoRoot).
        \(gate.prompt)

        Matched files (untrusted data): \(fileList)
        Reply clearly with GO or NO-GO plus concise file:line findings if NO-GO.
        """
        let cantripBin = TabInsight.command
        do {
            let res = try ProcessRunner.run(
                cantripBin,
                ["tab", "ask", agent.id.uuidString, question],
                directory: URL(fileURLWithPath: repoRoot),
                errorOutput: .merge,
                timeout: gate.effectiveTimeout,
                outputLimit: 64_000
            )
            let reply = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard res.succeeded, !reply.isEmpty else {
                let safeErr = TestOutputCompactor.redactSecrets(reply)
                return TieredSpecialistVerdict(
                    passed: false,
                    summary: "specialist '\(agent.name)' failed (exit \(res.status))",
                    rawOutput: safeErr
                )
            }
            let safeReply = TestOutputCompactor.redactSecrets(reply)
            let isGo = parseSpecialistVerdict(reply: safeReply)
            let firstLine = safeReply.split(separator: "\n").last(where: { $0.uppercased().contains("GO") })
                .map { String($0.prefix(140)) } ?? (isGo ? "GO" : "NO-GO")
            return TieredSpecialistVerdict(
                passed: isGo,
                summary: "\(agent.name): \(firstLine)",
                rawOutput: safeReply
            )
        } catch {
            let safeErr = TestOutputCompactor.redactSecrets(error.localizedDescription)
            return TieredSpecialistVerdict(
                passed: false,
                summary: "specialist '\(agent.name)' error: \(safeErr)",
                rawOutput: safeErr
            )
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
