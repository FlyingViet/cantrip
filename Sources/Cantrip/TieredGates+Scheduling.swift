import CryptoKit
import Darwin
import Foundation

// MARK: - `.cantrip/gate-scheduling.json`

/// How ship gates may be scheduled: which may overlap, which need a quiet Mac, which lease a
/// Simulator, and which may run on another fleet machine. It never changes what a gate runs:
/// `.cantrip/gates.json` does, and that file is hash-pinned. For a child tab's merge the schedule
/// is read from the base commit, so a branch can't loosen its own verification. Without the file
/// every gate runs alone, in order, on this Mac.
struct GateSchedulingConfig: Codable, Equatable, Sendable {
    static let relativePath = ".cantrip/gate-scheduling.json"
    static let maximumBytes = 32_768

    var version: Int = 1
    var gates: [String: GateSchedule] = [:]

    static let serialOnly = GateSchedulingConfig()

    init(version: Int = 1, gates: [String: GateSchedule] = [:]) {
        self.version = version
        self.gates = gates
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        gates = try container.decodeIfPresent([String: GateSchedule].self, forKey: .gates) ?? [:]
    }

    func schedule(for gateID: String) -> GateSchedule {
        gates[gateID]?.validated ?? GateSchedule()
    }

    /// The schedule in `commit` (a child tab's base) when given, else the file in `repoRoot`.
    /// A missing, oversized or malformed file means every gate runs alone.
    static func load(repoRoot: String, commit: String?) -> GateSchedulingConfig {
        let data: Data?
        if let commit, !commit.isEmpty {
            let shown = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot, "show", "\(commit):\(relativePath)"],
                                               environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                                               errorOutput: .discard, timeout: 10, outputLimit: maximumBytes + 1)
            data = shown?.succeeded == true ? shown?.output : nil
        } else {
            let url = URL(fileURLWithPath: repoRoot).appendingPathComponent(relativePath)
            data = HarnessTelemetryStore.safeReadRegularFile(at: url)
        }
        guard let data, !data.isEmpty, data.count <= maximumBytes,
              let config = try? JSONDecoder().decode(GateSchedulingConfig.self, from: data) else {
            return .serialOnly
        }
        return config
    }
}

struct GateSchedule: Codable, Equatable, Sendable {
    enum Lane: String, Codable, Sendable {
        /// Alone, in the order `.cantrip/gates.json` lists it (what a gate gets without a schedule).
        case serial
        /// Seconds of scripting: overlaps anything.
        case light
        /// A compile: takes one of the Mac's build slots (`BuildQueue`) and overlaps other gates.
        case build
        /// Measures time: runs with every build slot held and only once the CPU has headroom.
        case timing
    }

    var lane: Lane?
    /// The gate leases a Simulator: it gets its own lease owner, released when it ends.
    var simulator: Bool?
    /// The kind it leases ("iPhone"): leased for it before its clock starts, so a wait for a free
    /// Simulator never counts against its timeout.
    var simulatorDevice: String?
    var fleet: GateFleetPolicy?

    var effectiveLane: Lane { lane ?? .serial }
    var usesSimulator: Bool { simulator ?? false }

    /// Drops a fleet policy that names paths outside the repository or an unusable capability.
    var validated: GateSchedule {
        var copy = self
        if let fleet, !fleet.isValid { copy.fleet = nil }
        // A Simulator stays on this Mac: its pool is local.
        if usesSimulator { copy.fleet = nil }
        if let device = simulatorDevice {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -"))
            let usable = usesSimulator && !device.isEmpty && device.count <= 40 && !device.hasPrefix("-")
                && device.unicodeScalars.allSatisfy { allowed.contains($0) }
            if !usable { copy.simulatorDevice = nil }
        }
        return copy
    }
}

/// Lets a gate run on another fleet machine that has headroom and an equivalent toolchain.
struct GateFleetPolicy: Codable, Equatable, Sendable {
    /// What must match this Mac's for a pass there to count here.
    enum Toolchain: String, Codable, Sendable {
        /// The same Xcode build (and so the same SDKs and Swift compiler).
        case xcode
        /// The same Node.js major version.
        case node
        /// The same Python major and minor version.
        case python
    }

    /// The fleet capability the worker needs (`node`, `swift-macos`, `xcode`, `python`).
    var capability: String
    var toolchain: Toolchain
    var minRAMGB: Double?
    /// Ignored dependency folders the gate needs, relative to the repository (`node_modules`).
    var dependencies: [String]?

    static let maximumDependencies = 8

    var isValid: Bool {
        let cap = FleetCapabilityPolicy.normalized(capability)
        guard !cap.isEmpty, cap.count <= 40,
              cap.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).contains($0) }),
              // The Simulator pool, signing and uploads never leave this Mac.
              !["simulator", "signing", "notarization", "testflight"].contains(cap) else { return false }
        let paths = dependencies ?? []
        guard paths.count <= Self.maximumDependencies else { return false }
        return paths.allSatisfy(Self.isSafeRelativePath)
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path.count <= 200, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.hasPrefix("-"),
              !path.contains("\0"), !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0 == ".." || $0.isEmpty || $0 == "." }) else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-+@"))
        return path.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

// MARK: - Run options

/// How one `TieredGatesEngine.run` treats the checkout and the machine.
struct TieredGateRunOptions: Equatable, Sendable {
    /// Verify a frozen checkout of HEAD (`GateSnapshotPool`) instead of the live tree, so edits made
    /// while the gates run can neither change what is verified nor void a pass.
    var snapshot = false
    /// Schedule by `.cantrip/gate-scheduling.json`: independent gates overlap.
    var parallel = false
    /// Let gates with a fleet policy run on another machine with headroom (`GateFleetDispatcher`).
    var fleet = false
    /// How long a `timing` gate waits for CPU headroom before it is deferred.
    var headroomWait: TimeInterval = 240
    /// How long a gate waits for a build slot, or a Simulator, before it is deferred.
    var slotWait: TimeInterval = 1_800
    /// How long to wait for the snapshot checkout when another run is verifying.
    var snapshotWait: TimeInterval = 3_600
    /// Run only these gates and report the rest as skipped (`cantrip gates run --only`); a merge never sets it.
    var only: Set<String>?

    /// The checkout as it is, one gate at a time (main-tab gates and `cantrip gates run`).
    static let live = TieredGateRunOptions()
    /// A child tab's merge: frozen commit, overlapping gates, fleet machines when they have room.
    /// It waits less than a hand-started run: a merge that can't get the Mac is tried again in a
    /// couple of minutes, with every gate that already passed kept.
    static let preMerge = TieredGateRunOptions(snapshot: true, parallel: true, fleet: true, headroomWait: 120, slotWait: 600)
}

// MARK: - Frozen verification checkout

/// A checkout of exactly one commit that only gates write to. Held until `release`.
struct GateSnapshot: Sendable {
    let path: String
    let commit: String
    let sourceRoot: String
    /// Short stable name of the repository the snapshot belongs to (also names its remote copy).
    let repoKey: String
    /// SwiftPM folders and binary packages no checkout on this Mac had when the run began.
    var missingPackages: [String] = []
    fileprivate let lockDescriptor: Int32

    func release() {
        flock(lockDescriptor, LOCK_UN)
        close(lockDescriptor)
    }
}

/// One verification checkout per repository at a stable path under `~/.cache/Cantrip/gate-snapshots`,
/// so its build folders stay warm from one commit to the next. It is its own repository that borrows
/// the real one's objects (`objects/info/alternates`): gates can't move the real repository's
/// branches, and nothing an agent edits in a worktree reaches it. One run uses it at a time.
enum GateSnapshotPool {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var rootDirectory: URL { CantripPaths.cache("gate-snapshots", isDirectory: true) }
    /// Below this much free disk the snapshot's build folders are dropped before a run.
    static let lowDiskGB = 6.0
    static let lockfileNames: Set<String> = [
        "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "Package.resolved", "Podfile.lock", "Cargo.lock",
    ]

    private static func git(_ arguments: [String], timeout: TimeInterval = 60,
                            file: StaticString = #fileID, line: UInt = #line) -> ProcessRunner.Result? {
        try? ProcessRunner.run("/usr/bin/git", arguments,
                               environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                               errorOutput: .merge, timeout: timeout, outputLimit: 256_000, file: file, line: line)
    }

    static func repoKey(commonGitDirectory: String) -> String {
        SHA256.hash(data: Data(commonGitDirectory.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The repository's shared `.git` folder (the same for every worktree of it).
    static func commonGitDirectory(of root: String) -> String? {
        guard let res = git(["-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir"], timeout: 10),
              res.succeeded else { return nil }
        let raw = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
    }

    /// The folder beside a snapshot where gate scripts keep build folders from one run to the next.
    static func cacheDirectory(for slot: String) -> String {
        URL(fileURLWithPath: slot).deletingLastPathComponent().appendingPathComponent("cache", isDirectory: true).path
    }

    /// Checks out `commit` of the repository at `sourceRoot` in its snapshot folder and returns it
    /// locked. Dependency folders git ignores (`node_modules`, package pins) are cloned from
    /// `sourceRoot` copy-on-write, and again whenever a lockfile changes.
    static func acquire(
        sourceRoot: String,
        commit: String,
        root: URL = rootDirectory,
        wait: TimeInterval = 3_600,
        poll: TimeInterval = 1,
        freeDiskGB: (String) -> Double? = { HardwareLeaseEvaluator.defaultDiskStats(for: $0)?.freeGB },
        log: (String) -> Void = { _ in }
    ) throws -> GateSnapshot {
        guard commit.count >= 7, commit.allSatisfy({ $0.isHexDigit }) else {
            throw Failure(message: "Gate snapshot needs a full commit ID, not '\(commit)'.")
        }
        guard let common = commonGitDirectory(of: sourceRoot) else {
            throw Failure(message: "\(sourceRoot) isn't a git checkout, so its gates can't run on a snapshot.")
        }
        let key = repoKey(commonGitDirectory: common)
        let folder = root.appendingPathComponent(key, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockPath = folder.appendingPathComponent("slot-0.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure(message: "Couldn't open the gate snapshot lock \(lockPath).") }
        let deadline = Date().addingTimeInterval(max(wait, 0))
        var told = false
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard Date() < deadline else {
                close(fd)
                throw Failure(message: "Another gate run held the verification checkout for \(Int(wait)) s.")
            }
            if !told {
                log("waiting for the verification checkout (another gate run is using it)")
                told = true
            }
            Thread.sleep(forTimeInterval: poll)
        }
        do {
            let slot = folder.appendingPathComponent("slot-0", isDirectory: true).path
            try prepare(slot: slot, commonGitDirectory: common, commit: commit, freeDiskGB: freeDiskGB, log: log)
            let missing = seedDependencies(slot: slot, sourceRoot: sourceRoot, commit: commit, log: log)
            return GateSnapshot(path: try WorkspaceSandbox.canonicalRealPath(slot, requireExisting: true),
                                commit: commit, sourceRoot: sourceRoot, repoKey: key, missingPackages: missing,
                                lockDescriptor: fd)
        } catch {
            flock(fd, LOCK_UN)
            close(fd)
            throw error
        }
    }

    private static func prepare(slot: String, commonGitDirectory common: String, commit: String,
                                freeDiskGB: (String) -> Double?, log: (String) -> Void) throws {
        let fm = FileManager.default
        let gitFolder = (slot as NSString).appendingPathComponent(".git")
        let alternates = (gitFolder as NSString).appendingPathComponent("objects/info/alternates")
        let objects = (common as NSString).appendingPathComponent("objects")
        var isDirectory: ObjCBool = false
        if !(fm.fileExists(atPath: gitFolder, isDirectory: &isDirectory) && isDirectory.boolValue) {
            try? fm.removeItem(atPath: slot)
            try fm.createDirectory(atPath: slot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard git(["init", "--quiet", slot])?.succeeded == true else {
                throw Failure(message: "git init failed for the gate snapshot \(slot).")
            }
        }
        if (try? String(contentsOfFile: alternates, encoding: .utf8)) != objects + "\n" {
            try fm.createDirectory(atPath: (alternates as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try (objects + "\n").write(toFile: alternates, atomically: true, encoding: .utf8)
        }
        if let free = freeDiskGB(slot), free < lowDiskGB {
            log("disk is low (\(String(format: "%.1f", free)) GB free): dropping the verification checkout's build folders")
            _ = git(["-C", slot, "clean", "-xfdq"], timeout: 300)
            try? fm.removeItem(atPath: cacheDirectory(for: slot))
        }
        // The names gates and their scripts may ask git for; the objects are already shared.
        _ = git(["-C", slot, "fetch", "--quiet", "--no-tags", common,
                 "+refs/remotes/origin/*:refs/remotes/origin/*", "+refs/heads/main:refs/heads/main"], timeout: 60)
        func checkout() -> Bool {
            guard git(["-C", slot, "checkout", "--quiet", "--detach", "--force", commit], timeout: 180)?.succeeded == true else {
                return false
            }
            _ = git(["-C", slot, "clean", "-fdq"], timeout: 180)
            return isPristine(slot: slot, commit: commit)
        }
        if !checkout() {
            _ = git(["-C", slot, "reset", "--quiet", "--hard", commit], timeout: 180)
            guard checkout() else {
                throw Failure(message: "Couldn't check out \(commit.prefix(10)) cleanly in the gate snapshot \(slot).")
            }
        }
    }

    /// Whether the snapshot is exactly `commit`: nothing modified, staged or untracked.
    static func isPristine(slot: String, commit: String) -> Bool {
        dirtyPaths(slot: slot, commit: commit)?.isEmpty == true
    }

    /// What differs from `commit` in the snapshot (nil when git can't say). Ignored files don't count.
    static func dirtyPaths(slot: String, commit: String) -> [String]? {
        guard let head = git(["-C", slot, "rev-parse", "HEAD"], timeout: 10), head.succeeded,
              let status = try? ProcessRunner.run("/usr/bin/git", ["-C", slot, "status", "--porcelain", "-uall"],
                                                  environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                                                  errorOutput: .discard, timeout: 60, outputLimit: 512_000),
              status.succeeded else { return nil }
        var paths = String(decoding: status.output, as: UTF8.self).split(separator: "\n").map { String($0.dropFirst(3)) }
        if head.text.trimmingCharacters(in: .whitespacesAndNewlines) != commit { paths.insert("HEAD", at: 0) }
        return paths
    }

    /// Puts the snapshot back to `commit` after a gate changed it.
    static func restore(slot: String, commit: String) {
        _ = git(["-C", slot, "checkout", "--quiet", "--detach", "--force", commit], timeout: 180)
        _ = git(["-C", slot, "reset", "--quiet", "--hard", commit], timeout: 180)
        _ = git(["-C", slot, "clean", "-fdq"], timeout: 180)
    }

    /// One hash over the commit's lockfiles: when it changes, cloned dependency folders are stale.
    static func lockfileFingerprint(slot: String, commit: String) -> String {
        guard let tree = git(["-C", slot, "ls-tree", "-r", commit], timeout: 30), tree.succeeded else { return commit }
        var hasher = SHA256()
        for line in tree.text.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let path = String(line[line.index(after: tab)...])
            guard lockfileNames.contains((path as NSString).lastPathComponent) else { continue }
            hasher.update(data: Data(line.utf8))
            hasher.update(data: Data([0x0A]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Returns the package files that are missing here and in every checkout they could come from.
    private static func seedDependencies(slot: String, sourceRoot: String, commit: String, log: (String) -> Void) -> [String] {
        let marker = (slot as NSString).appendingPathComponent(".git/cantrip-dependency-fingerprint")
        let fingerprint = lockfileFingerprint(slot: slot, commit: commit)
        let slotURL = URL(fileURLWithPath: slot, isDirectory: true)
        if (try? String(contentsOfFile: marker, encoding: .utf8)) != fingerprint {
            // A lockfile changed: installed folders from the earlier commit no longer match it.
            for stale in BuildCaches.candidates(in: slotURL) where stale.isDirectory {
                try? FileManager.default.removeItem(at: slotURL.appendingPathComponent(stale.path))
            }
        }
        let others = BuildCaches.checkouts(of: sourceRoot).filter { StorageUpkeep.resolved($0) != StorageUpkeep.resolved(sourceRoot) }
        let seeded = BuildCaches.seed(worktree: slot, from: [sourceRoot] + others)
        if !seeded.seeded.isEmpty { log("cloned \(seeded.seeded.joined(separator: ", ")) into the verification checkout") }
        try? fingerprint.write(toFile: marker, atomically: true, encoding: .utf8)
        return restorePackages(slot: slotURL, checkouts: [sourceRoot] + others, log: log)
    }

    /// What the snapshot has had: SwiftPM folders by path in it, and binary packages still to be downloaded.
    private struct PackageRecord: Codable {
        var folders: Set<String> = []
        var artifacts: Set<String> = []
    }

    /// Makes the snapshot's SwiftPM folders whole before anything builds: each uses its own files,
    /// and what a cleanup removed is cloned from another checkout. What nobody has is left for
    /// SwiftPM to download and returned, now and on later runs until it is there.
    private static func restorePackages(slot: URL, checkouts: [String], log: (String) -> Void) -> [String] {
        let fm = FileManager.default
        let record = slot.appendingPathComponent(".git/cantrip-packages.json")
        var known = (try? JSONDecoder().decode(PackageRecord.self, from: Data(contentsOf: record))) ?? PackageRecord()
        for candidate in BuildCaches.candidates(in: slot) where candidate.isPackageClones {
            known.folders.insert(candidate.path)
            let folder = slot.appendingPathComponent(candidate.path)
            let donors = checkouts.map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(candidate.path) }
            let before = BuildCaches.recordedArtifacts(of: folder).filter { !fm.fileExists(atPath: $0) }
            let lost = BuildCaches.repairPackageClones(at: folder, donors: donors)
            known.artifacts.formUnion(lost)
            if before.count > lost.count {
                log("restored \(before.count - lost.count) missing package file(s) in \(candidate.path) of the verification checkout")
            }
        }
        known.artifacts = known.artifacts.filter { !fm.fileExists(atPath: $0) }
        try? JSONEncoder().encode(known).write(to: record, options: .atomic)
        // A folder counts once SwiftPM finished one, and only while the commit still has its project.
        let folders = known.folders.map { slot.appendingPathComponent($0) }.filter {
            fm.fileExists(atPath: $0.deletingLastPathComponent().path)
                && !fm.fileExists(atPath: $0.appendingPathComponent("workspace-state.json").path)
        }
        let missing = known.artifacts.sorted() + folders.map(\.path).sorted()
        if !missing.isEmpty {
            log("missing from every checkout on this Mac, SwiftPM has to download: \(missing.joined(separator: ", "))")
        }
        return missing
    }

    /// The missing package file or folder that made a gate fail, going by what it printed; nil when
    /// the failure is about the code. SwiftPM names the file it lacks, or says it couldn't resolve.
    static func missingPackage(in snapshot: GateSnapshot, output: String) -> String? {
        let fm = FileManager.default
        let slot = URL(fileURLWithPath: snapshot.path, isDirectory: true)
        let gone = BuildCaches.candidates(in: slot).filter(\.isPackageClones).flatMap {
            BuildCaches.recordedArtifacts(of: slot.appendingPathComponent($0.path))
        }.filter { !fm.fileExists(atPath: $0) }
        let artifacts = gone + snapshot.missingPackages.filter { !$0.hasSuffix("/.spm") && !fm.fileExists(atPath: $0) }
        if let named = artifacts.first(where: { output.contains(($0 as NSString).lastPathComponent) }) { return named }
        guard output.contains("Could not resolve package dependencies") else { return nil }
        return artifacts.first ?? snapshot.missingPackages.first { $0.hasSuffix("/.spm") }
    }
}

/// The Simulator lease owners of the run in flight, kept beside the verification checkout. A run
/// that is cut short (a kill, a restart) can't hand its Simulators back, and a lease nobody
/// releases holds one of the few that may run at once for hours. The next run for the repository
/// is the only one that can hold the checkout, so whatever it finds here is left over: it
/// releases those first.
struct GateSimulatorOwners {
    private static let lock = NSLock()
    let file: URL

    init(cacheDirectory: String) {
        file = URL(fileURLWithPath: cacheDirectory, isDirectory: true).appendingPathComponent("simulator-owners")
    }

    private func read() -> [String] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            .filter { UUID(uuidString: $0) != nil }
    }

    private func write(_ owners: [String]) {
        guard !owners.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data((owners.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    func add(_ owner: String) {
        Self.lock.withLock { write(read().filter { $0 != owner } + [owner]) }
    }

    func remove(_ owner: String) {
        Self.lock.withLock { write(read().filter { $0 != owner }) }
    }

    /// Every owner on record, forgotten here: the caller releases them.
    func drain() -> [String] {
        Self.lock.withLock {
            let owners = read()
            write([])
            return owners
        }
    }
}

/// Whether a gate has ever run to an end of its own in a verification checkout. Until it has, its
/// build folders there are cold and a timeout says nothing about the code.
struct GateWarmth {
    /// A whole-project build from nothing takes several of a gate's timeouts on a busy Mac.
    static let coldTimeoutsAllowed = 4

    let folder: URL
    let name: String

    init(cacheDirectory: String, gateID: String) {
        folder = URL(fileURLWithPath: cacheDirectory, isDirectory: true).appendingPathComponent("warm", isDirectory: true)
        name = gateID.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
    }

    private var warmFile: URL { folder.appendingPathComponent("\(name).warm") }
    private var coldFile: URL { folder.appendingPathComponent("\(name).cold") }
    private var busyFile: URL { folder.appendingPathComponent("\(name).busy") }

    var isWarm: Bool { FileManager.default.fileExists(atPath: warmFile.path) }

    /// The gate finished (pass or fail): its build folders hold a build now.
    func markWarm() {
        try? FileManager.default.removeItem(at: busyFile)
        guard !isWarm else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? Data().write(to: warmFile)
        try? FileManager.default.removeItem(at: coldFile)
    }

    /// Counts a timeout. Returns which cold try it was (1…`coldTimeoutsAllowed`), or nil when the
    /// gate is warm or has used its tries, and the timeout is a failure.
    func noteColdTimeout() -> Int? {
        guard !isWarm else { return nil }
        return count(coldFile)
    }

    /// The same for timeouts of a light gate while the Mac was busy; the gate finishing starts the count again.
    func noteBusyTimeout() -> Int? { count(busyFile) }

    private func count(_ file: URL) -> Int? {
        let used = Int((try? String(contentsOf: file, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        guard used < Self.coldTimeoutsAllowed else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? String(used + 1).write(to: file, atomically: true, encoding: .utf8)
        return used + 1
    }
}

/// A light gate runs beside other work without a build slot, so a busy Mac slows it down. Its limit
/// is for a quiet one: it grows with the load, and what still runs out of time then says nothing about the code.
enum GateBusyLimit {
    static let most = 4.0

    static func isBusy(_ loadPerCore: Double) -> Bool { loadPerCore >= BuildQueue.Policy.busyLoadPerCore }

    static func stretched(_ gate: TieredCommandGate, loadPerCore: Double) -> TieredCommandGate {
        guard isBusy(loadPerCore) else { return gate }
        var gate = gate
        gate.timeoutSeconds = Int(gate.effectiveTimeout * min(loadPerCore / BuildQueue.Policy.busyLoadPerCore, most))
        return gate
    }
}

// MARK: - CPU headroom for timing gates

struct GateHeadroomSample: Equatable, Sendable {
    /// Fraction of all cores busy over the sample window, `0...1`.
    var cpuBusy: Double
    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    var memoryPressure: Int
    /// 1-minute load average.
    var load: Double
    var cores: Int

    var summary: String {
        "CPU \(Int((cpuBusy * 100).rounded()))% busy, load \(String(format: "%.1f", load)) on \(cores) cores"
            + (memoryPressure >= 2 ? ", memory pressure" : "")
    }
}

/// When a gate that measures time (frame pacing, main-thread stalls) may start: the machine has
/// to be quiet enough that a slow frame is the code's fault. Its thresholds stay what they are.
struct GateHeadroomPolicy: Equatable, Sendable {
    /// At most this much of the CPU busy.
    var maxCPUBusy = 0.6
    /// That many samples in a row, so one quiet second between two builds doesn't count.
    var consecutiveSamples = 2
    /// Seconds each sample measures.
    var sampleWindow: TimeInterval = 2

    static let standard = GateHeadroomPolicy()

    func admits(_ sample: GateHeadroomSample) -> Bool {
        sample.cpuBusy <= maxCPUBusy && sample.memoryPressure < 2
    }
}

enum GateHeadroom {
    struct Outcome: Equatable, Sendable {
        var admitted: Bool
        var waited: TimeInterval
        var last: GateHeadroomSample
    }

    private static func cpuTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        return (user + system + nice, user + system + nice + idle)
    }

    /// Measures this Mac for `window` seconds.
    static func sample(window: TimeInterval) -> GateHeadroomSample {
        let before = cpuTicks()
        Thread.sleep(forTimeInterval: max(window, 0.1))
        let after = cpuTicks()
        var averages = [Double](repeating: 0, count: 3)
        let load = getloadavg(&averages, 3) > 0 ? averages[0] : 0
        let cores = max(ProcessInfo.processInfo.activeProcessorCount, 1)
        var busy = min(max(load / Double(cores), 0), 1)
        if let before, let after, after.total > before.total {
            busy = Double(after.busy &- before.busy) / Double(after.total &- before.total)
        }
        return GateHeadroomSample(cpuBusy: min(max(busy, 0), 1), memoryPressure: SimulatorPool.Memory.current().pressureLevel,
                                  load: load, cores: cores)
    }

    /// Samples until the policy admits (`consecutiveSamples` in a row) or `budget` seconds pass.
    static func wait(
        policy: GateHeadroomPolicy = .standard,
        budget: TimeInterval,
        sampler: (TimeInterval) -> GateHeadroomSample = GateHeadroom.sample,
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: () -> Date = Date.init,
        log: (String) -> Void = { _ in }
    ) -> Outcome {
        let start = now()
        var streak = 0
        var told = false
        while true {
            let sample = sampler(policy.sampleWindow)
            streak = policy.admits(sample) ? streak + 1 : 0
            let waited = now().timeIntervalSince(start)
            if streak >= max(policy.consecutiveSamples, 1) {
                return Outcome(admitted: true, waited: waited, last: sample)
            }
            if waited >= budget {
                return Outcome(admitted: false, waited: waited, last: sample)
            }
            if streak == 0, !told {
                log("waiting for CPU headroom (\(sample.summary); needs \(Int(policy.maxCPUBusy * 100))% or less)")
                told = true
            }
            if streak == 0 { pause(min(3, max(budget - waited, 0.1))) }
        }
    }
}

// MARK: - Build slots for gates

/// A gate's turn in the Mac's build queue (`BuildQueue`), taken before its clock starts so time
/// spent waiting for other builds never counts against its timeout. Tools the gate runs see
/// `CANTRIP_BUILD_SLOT` and don't wait again.
enum GateBuildSlots {
    final class Hold: @unchecked Sendable {
        let index: Int
        private var descriptors: [Int32]
        private let lock = NSLock()

        init(index: Int, descriptors: [Int32]) {
            self.index = index
            self.descriptors = descriptors
        }

        func release() {
            lock.withLock {
                for fd in descriptors {
                    flock(fd, LOCK_UN)
                    close(fd)
                }
                descriptors = []
            }
        }

        deinit { release() }
    }

    /// One waiter per process holds the queue's ticket (tickets are named by process ID).
    private static let ticketLock = NSLock()

    /// Waits for a slot. `exclusive` takes every slot once no other build runs, so nothing the
    /// queue controls starts beside a timing gate. Returns nil when `budget` seconds pass first.
    static func acquire(
        title: String,
        exclusive: Bool,
        budget: TimeInterval,
        store: BuildQueue.Store = BuildQueue.Store(directory: BuildQueue.directory),
        policy: BuildQueue.Policy = BuildQueue.Policy(slots: BuildQueue.defaultSlots),
        resources: () -> BuildQueue.Resources = BuildQueue.Resources.current,
        poll: TimeInterval = 1,
        tab: String? = nil,
        log: (String) -> Void = { _ in }
    ) -> Hold? {
        guard (try? store.prepare()) != nil else {
            // No queue to wait in: run as before the queue existed.
            return Hold(index: 0, descriptors: [])
        }
        ticketLock.lock()
        defer { ticketLock.unlock() }
        let pid = getpid()
        let ticket = BuildQueue.Ticket(pid: pid, priority: .child, enqueuedAt: Date().timeIntervalSince1970,
                                       title: title, tab: tab, job: nil)
        try? store.write(ticket)
        defer { store.removeTicket(pid: pid) }
        let deadline = Date().addingTimeInterval(max(budget, 0))
        var told = false
        while true {
            let now = resources()
            let limit = policy.limit(now)
            let taken: [(index: Int, descriptor: Int32)] = store.admitting {
                let waiting = store.tickets()
                let running = store.holders()
                let holder = BuildQueue.Holder(pid: pid, priority: .child, since: Date().timeIntervalSince1970,
                                               title: title, tab: tab, job: nil)
                if exclusive {
                    guard running.isEmpty, !waiting.contains(where: { $0 != ticket && $0.goesBefore(ticket) }) else { return [] }
                    var all: [(index: Int, descriptor: Int32)] = []
                    while let slot = store.take(as: holder, limit: BuildQueue.maximumSlots) { all.append(slot) }
                    return all
                }
                guard BuildQueue.admits(ticket, waiting: waiting, running: running.count, limit: limit),
                      let slot = store.take(as: holder, limit: limit) else { return [] }
                return [slot]
            }
            if let first = taken.first {
                return Hold(index: first.index, descriptors: taken.map(\.descriptor))
            }
            guard Date() < deadline else { return nil }
            if !told {
                log(exclusive ? "waiting for every build slot (it measures time, so no other build may run beside it)"
                    : "waiting for a build slot" + (now.reason.map { " (\($0))" } ?? ""))
                told = true
            }
            Thread.sleep(forTimeInterval: poll)
        }
    }
}

// MARK: - Scheduling one run's gates

/// Where a gate ran and what it waited for, for the report and the log.
struct GatePlacement: Equatable, Sendable {
    var machine: String
    var toolchain: String?
    var waitMS: Int = 0
    /// Why it stayed here when a fleet policy allowed elsewhere.
    var stayedLocalReason: String?
}

extension TieredGatesEngine {
    struct ScheduledJob {
        let entry: TieredGatePlanEntry
        let gate: TieredCommandGate
        let schedule: GateSchedule
    }

    struct ScheduledResult {
        var outcome: CommandExecOutcome
        var placement: GatePlacement
    }

    /// The name this Mac goes by in gate logs: its fleet worker ID, else "local".
    static func localMachineName(coordinator: FleetCoordinator = .shared) -> String {
        coordinator.loadConfig().workers.first { $0.transport == .local }?.id ?? "local"
    }

    /// Signals that end a gate from outside (an agent's `kill`, a logout): the gate didn't judge the
    /// code, so the run is tried again instead of held as a failure. An exit status is never one.
    static let outsideSignals: Set<Int32> = [SIGHUP, SIGINT, SIGQUIT, SIGKILL, SIGTERM]
    /// Exit codes on a deferred gate's entry: it waited for room, or something outside ended it.
    static let deferredExitCode: Int32 = 75
    static let interruptedExitCode: Int32 = 76

    /// Runs `jobs` on the snapshot: `light` and `build` gates overlap, then `serial` gates in
    /// order, then `timing` gates alone. Each result says where the gate ran.
    func runScheduled(
        _ jobs: [ScheduledJob],
        snapshot: GateSnapshot,
        tier: VerificationTier,
        baseCommit: String?,
        verbose: Bool,
        sandboxMode: WorkspaceSandboxMode,
        options: TieredGateRunOptions,
        passed: (ScheduledJob, ScheduledResult) -> Void = { _, _ in }
    ) -> [String: ScheduledResult] {
        let lock = NSLock()
        var results: [String: ScheduledResult] = [:]
        let localName = Self.localMachineName(coordinator: fleetEnvironment.coordinator)
        func runOne(_ job: ScheduledJob, checkSnapshot: Bool) {
            let result = runJob(job, snapshot: snapshot, tier: tier, baseCommit: baseCommit, verbose: verbose,
                                sandboxMode: sandboxMode, options: options, localName: localName, checkSnapshot: checkSnapshot)
            lock.withLock { results[job.gate.id] = result }
        }
        /// A pass is reported the moment nothing can take it back, so a run that is cut short later
        /// (a restart, a kill during a long gate) has still kept it.
        func settle(_ job: ScheduledJob) {
            guard let result = lock.withLock({ results[job.gate.id] }), result.outcome.status == .passed else { return }
            passed(job, result)
        }
        let lane: (ScheduledJob) -> GateSchedule.Lane = { options.parallel ? $0.schedule.effectiveLane : .serial }
        let overlapping = jobs.filter { lane($0) == .light || lane($0) == .build }
        if !overlapping.isEmpty {
            let group = DispatchGroup()
            let lightTurns = DispatchSemaphore(value: 4)
            for job in overlapping {
                DispatchQueue.global(qos: .userInitiated).async(group: group) {
                    let isLight = lane(job) == .light
                    if isLight { lightTurns.wait() }
                    defer { if isLight { lightTurns.signal() } }
                    runOne(job, checkSnapshot: overlapping.count == 1)
                }
            }
            group.wait()
            // Gates that ran together share the checkout: if one changed it, none of them verified
            // the commit alone, so every pass among them fails with it.
            if overlapping.count > 1 {
                let together = overlapping.map(\.gate.id)
                let dirty = GateSnapshotPool.dirtyPaths(slot: snapshot.path, commit: snapshot.commit)
                if dirty?.isEmpty != true {
                    GateSnapshotPool.restore(slot: snapshot.path, commit: snapshot.commit)
                    let shown = dirty.map { $0.prefix(4).joined(separator: ", ") } ?? "git status failed"
                    for id in together {
                        guard var result = results[id], result.outcome.status == .passed, result.placement.machine == localName else { continue }
                        let reason = "a gate changed files in the verification checkout while \(together.joined(separator: ", ")) ran together: \(shown)"
                        result.outcome = CommandExecOutcome(status: .failed, durationMS: result.outcome.durationMS, exitCode: 1,
                                                            summary: "✗ [\(id)] \(reason)", output: "✗ [\(id)] \(reason)",
                                                            rawLogPath: result.outcome.rawLogPath)
                        results[id] = result
                        log("[\(id)] failed: \(reason)")
                    }
                }
            }
            // Only now is a pass among them final.
            for job in overlapping { settle(job) }
        }
        for job in jobs where lane(job) == .serial {
            runOne(job, checkSnapshot: true)
            settle(job)
        }
        for job in jobs where lane(job) == .timing {
            runOne(job, checkSnapshot: true)
            settle(job)
        }
        return results
    }

    private func deferred(_ gate: TieredCommandGate, _ reason: String, waited: TimeInterval, machine: String) -> ScheduledResult {
        ScheduledResult(
            outcome: CommandExecOutcome(status: .deferred, durationMS: 0, exitCode: Self.deferredExitCode,
                                        summary: "… [\(gate.id)] deferred: \(reason)", output: nil, rawLogPath: nil),
            placement: GatePlacement(machine: machine, toolchain: nil, waitMS: Int(waited * 1000)))
    }

    private func runJob(
        _ job: ScheduledJob,
        snapshot: GateSnapshot,
        tier: VerificationTier,
        baseCommit: String?,
        verbose: Bool,
        sandboxMode: WorkspaceSandboxMode,
        options: TieredGateRunOptions,
        localName: String,
        checkSnapshot: Bool
    ) -> ScheduledResult {
        let gate = job.gate
        let lane = options.parallel ? job.schedule.effectiveLane : .serial
        let waitStart = Date()
        var stayedLocal: String?

        // Another machine first, when the schedule allows it and one has room.
        if options.fleet, let policy = job.schedule.fleet {
            if sandboxMode.isActive {
                stayedLocal = "the workspace sandbox is on, and it only confines this Mac"
            } else {
                switch GateFleetDispatcher.run(gate: gate, policy: policy, snapshot: snapshot, tier: tier, verbose: verbose,
                                               engine: self, environment: fleetEnvironment, log: { self.log("[\(gate.id)] \($0)") }) {
                case .ran(let remote):
                    let outcome = finish(gate, outcome: remote.outcome, snapshot: nil, machine: remote.machine)
                    log("[\(gate.id)] \(outcome.status.rawValue) on \(remote.machine) · \(remote.toolchain) · "
                        + "\(String(format: "%.1f", Double(outcome.durationMS) / 1000))s (sync \(String(format: "%.1f", remote.syncSeconds))s)")
                    return ScheduledResult(outcome: outcome,
                                           placement: GatePlacement(machine: remote.machine, toolchain: remote.toolchain,
                                                                    waitMS: Int(remote.syncSeconds * 1000)))
                case .stayLocal(let reason):
                    stayedLocal = reason
                    log("[\(gate.id)] stays on \(localName): \(reason)")
                }
            }
        }

        // Here. In this order, so the scarce things are held for the shortest time: a Simulator of its
        // own (other gates and tabs keep building while it waits for one), then a build slot, then for
        // a timing gate a quiet CPU. All of it before the gate's clock starts.
        func putOff(_ reason: String) -> ScheduledResult {
            log("[\(gate.id)] deferred: \(reason)")
            return deferred(gate, reason, waited: Date().timeIntervalSince(waitStart), machine: localName)
        }
        /// Nil once the CPU is quiet enough for a timing gate; else why it has to wait for another try.
        func busyReason() -> String? {
            let sampler = headroomSampler
            let headroom = GateHeadroom.wait(policy: headroomPolicy, budget: options.headroomWait, sampler: { sampler($0) },
                                             log: { self.log("[\(gate.id)] \($0)") })
            guard headroom.admitted else {
                return "\(localName) stayed too busy for a timing gate for \(Int(headroom.waited)) s "
                    + "(\(headroom.last.summary); needs \(Int(headroomPolicy.maxCPUBusy * 100))% or less). It runs when the Mac is quieter"
            }
            log("[\(gate.id)] CPU headroom OK after \(Int(headroom.waited)) s (\(headroom.last.summary))")
            return nil
        }
        // One cache folder per repository beside the checkout: gate scripts keep their build folders there.
        var extra: [String: String] = ["CANTRIP_GATE_CACHE_DIR": GateSnapshotPool.cacheDirectory(for: snapshot.path)]
        let owners = GateSimulatorOwners(cacheDirectory: GateSnapshotPool.cacheDirectory(for: snapshot.path))
        var simulatorOwner: String? {
            didSet {
                guard let simulatorOwner else { return }
                owners.add(simulatorOwner)
                runLogLock.withLock { liveSimulatorOwners.append(simulatorOwner) }
            }
        }
        defer {
            if let simulatorOwner {
                releaseSimulatorLeases(simulatorOwner)
                owners.remove(simulatorOwner)
                runLogLock.withLock { liveSimulatorOwners.removeAll { $0 == simulatorOwner } }
            }
        }
        if job.schedule.usesSimulator {
            // Its own lease owner: two gates never get the same Simulator, and the lease is this gate's to end.
            let owner = UUID().uuidString
            extra[TabInsight.tabIDVariable] = owner
            if let device = job.schedule.simulatorDevice {
                // A Mac that is too busy anyway doesn't start a Simulator just to put the gate off.
                if lane == .timing, let reason = busyReason() { return putOff(reason) }
                simulatorOwner = owner
                guard let udid = leaseSimulator(device, owner, options.slotWait, { self.log("[\(gate.id)] \($0)") }) else {
                    return putOff("no \(device) Simulator came free in \(Int(options.slotWait)) s")
                }
                log("[\(gate.id)] leased Simulator \(udid.prefix(8)) for this gate alone")
            } else {
                simulatorOwner = owner
            }
        }
        var hold: GateBuildSlots.Hold?
        if lane != .light {
            hold = buildSlots(gate.id, lane == .timing, options.slotWait) { self.log("[\(gate.id)] \($0)") }
            guard let taken = hold else {
                return putOff("no build slot came free in \(Int(options.slotWait)) s")
            }
            extra[BuildQueue.slotVariable] = String(taken.index)
        }
        defer { hold?.release() }
        // With every slot held nothing the queue controls starts beside it; the wait for a Simulator
        // may have been long and one starting up is a burst of work, so this is the check that counts.
        if lane == .timing, let reason = busyReason() { return putOff(reason) }
        let waited = Date().timeIntervalSince(waitStart)
        let load = lane == .light ? loadPerCore() : 0
        let limited = GateBusyLimit.stretched(gate, loadPerCore: load)
        if limited.effectiveTimeout > gate.effectiveTimeout {
            log("[\(gate.id)] gets \(Int(limited.effectiveTimeout)) s instead of \(Int(gate.effectiveTimeout)) s: load \(String(format: "%.1f", load)) per core")
        }
        let raw = executeCommandGate(limited, repoRoot: snapshot.path, tier: tier, baseCommit: baseCommit, verbose: verbose,
                                     sandboxModeOverride: sandboxMode, extraEnvironment: extra, approvalsOf: snapshot.sourceRoot)
        var outcome = finish(gate, outcome: raw, snapshot: checkSnapshot ? snapshot : nil, machine: localName)
        // A build that starts from nothing in the verification checkout may not fit a timeout sized
        // for a warm one. Its first timeouts there are tries, not verdicts; after that, and once the
        // gate has ever finished there, a timeout fails it as always.
        let warmth = GateWarmth(cacheDirectory: GateSnapshotPool.cacheDirectory(for: snapshot.path), gateID: gate.id)
        if raw.timedOut, outcome.status == .failed, let attempt = warmth.noteColdTimeout() {
            let reason = "timed out after \(Int(raw.limit ?? gate.effectiveTimeout)) s while its build folders in the verification checkout were still cold "
                + "(try \(attempt) of \(GateWarmth.coldTimeoutsAllowed) before that is a failure); the build carries on from here next time"
            log("[\(gate.id)] deferred: \(reason)")
            outcome = CommandExecOutcome(status: .deferred, durationMS: outcome.durationMS, exitCode: Self.deferredExitCode,
                                         summary: "… [\(gate.id)] deferred: \(reason)", output: outcome.output,
                                         rawLogPath: outcome.rawLogPath)
        } else if raw.timedOut, outcome.status == .failed, lane == .light, GateBusyLimit.isBusy(max(load, loadPerCore())),
                  let attempt = warmth.noteBusyTimeout() {
            // Also when it was stopped just as it finished: whether it had passed is unknown, so it runs again.
            let reason = "timed out after \(Int(limited.effectiveTimeout)) s while \(localName) was busy "
                + "(try \(attempt) of \(GateWarmth.coldTimeoutsAllowed) before that is a failure)"
            log("[\(gate.id)] deferred: \(reason)")
            outcome = CommandExecOutcome(status: .deferred, durationMS: outcome.durationMS, exitCode: Self.deferredExitCode,
                                         summary: "… [\(gate.id)] deferred: \(reason)", output: outcome.output,
                                         rawLogPath: outcome.rawLogPath)
        } else if outcome.status == .failed, let package = GateSnapshotPool.missingPackage(
            in: snapshot, output: raw.rawLogPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? raw.output ?? "") {
            // This Mac lacks a file the build needs: nothing was learned about the commit.
            let reason = "a package file the build needs is missing on this Mac and couldn't be restored: \(package). "
                + "This is a problem with the Mac's package folders or its connection, not with the change being checked"
            log("[\(gate.id)] deferred: \(reason)")
            outcome = CommandExecOutcome(status: .deferred, durationMS: outcome.durationMS, exitCode: Self.deferredExitCode,
                                         summary: "… [\(gate.id)] deferred: \(reason)", output: outcome.output,
                                         rawLogPath: outcome.rawLogPath)
        } else if !raw.timedOut, raw.signal == nil {
            warmth.markWarm()
        }
        let toolchain = job.schedule.fleet.map { GateToolchain.local(environment: fleetEnvironment).describe($0.toolchain) }
        let verdict = outcome.status == .failed && outcome.timedOut ? "timed out" : outcome.status.rawValue
        log("[\(gate.id)] \(verdict) on \(localName)" + (toolchain.map { " · \($0)" } ?? "")
            + " · \(String(format: "%.1f", Double(outcome.durationMS) / 1000))s"
            + Self.timeParts(waited: waited, outcome: raw))
        return ScheduledResult(outcome: outcome,
                               placement: GatePlacement(machine: localName, toolchain: toolchain, waitMS: Int(waited * 1000),
                                                        stayedLocalReason: stayedLocal))
    }

    /// Where a gate's time went, for its log line: " (waited 12s, build 131.1s, tests 53.5s)".
    static func timeParts(waited: TimeInterval, outcome: CommandExecOutcome) -> String {
        var parts = waited >= 1 ? ["waited \(Int(waited))s"] : []
        if let build = outcome.buildMS {
            parts.append("build \(String(format: "%.1f", Double(build) / 1000))s")
            parts.append("tests \(String(format: "%.1f", Double(max(0, outcome.durationMS - build)) / 1000))s")
        }
        return parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
    }

    /// Turns an outside interruption into a deferral, and fails a gate that changed the snapshot.
    private func finish(_ gate: TieredCommandGate, outcome: CommandExecOutcome, snapshot: GateSnapshot?,
                        machine: String) -> CommandExecOutcome {
        if outcome.status == .failed, let signal = outcome.signal, Self.outsideSignals.contains(signal) {
            let reason = "interrupted by signal \(signal) from outside the gate on \(machine) (not a test result)"
            log("[\(gate.id)] deferred: \(reason)")
            return CommandExecOutcome(status: .deferred, durationMS: outcome.durationMS, exitCode: Self.interruptedExitCode,
                                      summary: "… [\(gate.id)] deferred: \(reason)", output: outcome.output,
                                      rawLogPath: outcome.rawLogPath)
        }
        guard outcome.status == .passed, let snapshot else { return outcome }
        guard let dirty = GateSnapshotPool.dirtyPaths(slot: snapshot.path, commit: snapshot.commit) else {
            return CommandExecOutcome(status: .failed, durationMS: outcome.durationMS, exitCode: 1,
                                      summary: "✗ [\(gate.id)] couldn't verify the snapshot after the gate",
                                      output: "git status failed in \(snapshot.path)", rawLogPath: outcome.rawLogPath)
        }
        guard !dirty.isEmpty else { return outcome }
        GateSnapshotPool.restore(slot: snapshot.path, commit: snapshot.commit)
        let shown = dirty.prefix(4).joined(separator: ", ") + (dirty.count > 4 ? " and \(dirty.count - 4) more" : "")
        let reason = "gate changed files in its verification checkout: \(shown)"
        return CommandExecOutcome(status: .failed, durationMS: outcome.durationMS, exitCode: 1,
                                  summary: "✗ [\(gate.id)] \(reason)", output: "✗ [\(gate.id)] \(reason)",
                                  rawLogPath: outcome.rawLogPath)
    }
}

// MARK: - A run on the frozen checkout

extension TieredGatesEngine {
    /// The running Cantrip binary, when this process is one (not a test runner).
    static let hostBinary: String? = {
        guard let path = Bundle.main.executablePath, (path as NSString).lastPathComponent == "Cantrip",
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }()

    /// Whether the Mac's build queue is on, and its slots. The queue's shims on disk count as on:
    /// a `cantrip` started outside the app reads other defaults than the host that installed them.
    static func buildQueueSettings() -> (enabled: Bool, slots: Int) {
        let defaults = CantripPaths.defaults
        let shims = BuildQueue.tools.contains {
            FileManager.default.isExecutableFile(atPath: BuildQueue.shimFolder.appendingPathComponent($0).path)
        }
        let stored = defaults.integer(forKey: "buildQueueSlots")
        return ((defaults.object(forKey: "buildQueueEnabled") as? Bool ?? false) || (shims && !CantripPaths.isXCTestHost),
                stored > 0 ? min(stored, BuildQueue.maximumSlots) : BuildQueue.defaultSlots)
    }

    /// Build slots as the Mac's settings have them (Settings › Home & tabs: `buildQueueEnabled`,
    /// `buildQueueSlots`). With the queue off, gates still take turns among themselves.
    static let defaultBuildSlots: @Sendable (String, Bool, TimeInterval, @escaping (String) -> Void) -> GateBuildSlots.Hold? = {
        gateID, exclusive, budget, log in
        let (enabled, slots) = buildQueueSettings()
        let store = BuildQueue.Store(directory: enabled ? BuildQueue.directory : BuildQueue.directory.appendingPathComponent("gates-only", isDirectory: true))
        return GateBuildSlots.acquire(title: "gate \(gateID)", exclusive: exclusive, budget: budget, store: store,
                                      policy: BuildQueue.Policy(slots: slots), log: log)
    }

    static let defaultLeaseSimulator: @Sendable (String, String, TimeInterval, @escaping (String) -> Void) -> String? = {
        device, owner, budget, log in
        (try? SimulatorPool.acquire(device: device, os: nil, tab: owner, wait: budget, progress: log))?.lease.udid
    }

    /// Hands back the Simulators of gates still running: for a command-line run that is being stopped.
    func releaseLiveSimulatorLeases() {
        let owners: [String] = runLogLock.withLock {
            defer { liveSimulatorOwners = [] }
            return liveSimulatorOwners
        }
        for owner in owners { releaseSimulatorLeases(owner) }
    }

    /// One scheduling decision: kept for the report and sent to the log (`gates: …` in Cantrip.log).
    func log(_ line: String) {
        runLogLock.withLock { runLog.append(line) }
        logSink?(line)
    }

    private func git(_ root: String, _ arguments: [String]) -> String? {
        guard let res = try? ProcessRunner.run("/usr/bin/git", ["-C", root] + arguments,
                                               environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                                               errorOutput: .discard, timeout: 15, outputLimit: 64_000),
              res.succeeded else { return nil }
        return res.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `run` on a frozen checkout of the directory's HEAD commit. Edits made in the directory
    /// meanwhile change neither what is verified nor whether a pass is kept: every pass is stamped
    /// for that commit's inputs, so a retry runs only what hasn't passed. Returns nil when the
    /// checkout can't be used (the workspace sandbox confines the live one; git or the disk failed):
    /// the caller then verifies the live checkout as before.
    func runOnSnapshot(
        in directory: String,
        tier: VerificationTier,
        base: String?,
        useCache: Bool,
        includeSpecialists: Bool,
        requireTrust: Bool,
        baseCommitForTamperCheck: String?,
        verbose: Bool,
        tabID: UUID?,
        parentTabID: UUID?,
        sandboxModeOverride: WorkspaceSandboxMode?,
        options: TieredGateRunOptions
    ) async throws -> TieredGateRunReport? {
        let started = Date()
        let sourceRoot = try resolveRepoRoot(from: directory)
        let sandboxMode = effectiveSandboxMode(for: sourceRoot, tabID: tabID, parentTabID: parentTabID, override: sandboxModeOverride)
        guard !sandboxMode.isActive else { return nil }
        let commit = try requireGitHEAD(repoRoot: sourceRoot)
        runLogLock.withLock { runLog.removeAll() }

        let snapshot: GateSnapshot
        do {
            snapshot = try GateSnapshotPool.acquire(sourceRoot: sourceRoot, commit: commit, root: snapshotRoot,
                                                    wait: options.snapshotWait, log: { self.log($0) })
        } catch {
            log("no verification checkout (\(error.localizedDescription)): verifying \(sourceRoot) as it is")
            return nil
        }
        defer { snapshot.release() }
        // Holding the checkout means no other run for this repository is in flight.
        let leftBehind = GateSimulatorOwners(cacheDirectory: GateSnapshotPool.cacheDirectory(for: snapshot.path)).drain()
        if !leftBehind.isEmpty {
            for owner in leftBehind { releaseSimulatorLeases(owner) }
            log("released \(leftBehind.count) Simulator lease(s) an earlier run that was cut short left behind")
        }
        let uncommitted = git(sourceRoot, ["status", "--porcelain", "-uall"])?.split(separator: "\n").count ?? 0
        log("verifying commit \(commit.prefix(10)) in \(snapshot.path)"
            + (uncommitted > 0 ? " (\(uncommitted) uncommitted file(s) in \(sourceRoot) are not part of it)" : ""))

        // The same tamper and trust checks as a live run, on the commit's own files; trust is the
        // real repository's, not the checkout's.
        if let baseCommit = baseCommitForTamperCheck, !baseCommit.isEmpty {
            var st = stat()
            let configPath = (snapshot.path as NSString).appendingPathComponent(Self.configRelativePath)
            if lstat(configPath, &st) != 0,
               Self.fileExistsInCommit(relativePath: Self.configRelativePath, repoRoot: snapshot.path, commit: baseCommit) {
                throw CantripHomeError(403, "\(Self.configRelativePath) was deleted relative to base commit \(baseCommit.prefix(8)); hold for explicit human review.")
            }
        }
        let loaded = try loadConfig(in: snapshot.path)
        if requireTrust, !trustStore.isTrusted(repoRoot: sourceRoot, configSHA256: loaded.sha256) {
            throw CantripHomeError(
                403,
                "\(Self.configRelativePath) in \(sourceRoot) is not trusted yet (sha256: \(loaded.sha256.prefix(12))). Only the owner can approve it, with `cantrip gates trust --dir \(sourceRoot)` in a terminal."
            )
        }
        if let baseCommit = baseCommitForTamperCheck, !baseCommit.isEmpty {
            try assertMatchesBaseCommit(relativePath: Self.configRelativePath, repoRoot: snapshot.path, baseCommit: baseCommit, approvalsOf: sourceRoot)
        }

        // The base as the real repository names it (the checkout only has `main` and `origin/*`).
        let baseRef = base?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            ?? loaded.config.defaultBase?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
            ?? "main"
        let resolvedBase = git(sourceRoot, ["rev-parse", "--verify", "--quiet", "\(baseRef)^{commit}"]).flatMap { $0.isEmpty ? nil : $0 }
        let planResult = try plan(in: snapshot.path, tier: tier, base: resolvedBase ?? baseRef, useCache: useCache)
        let commandGates = tier == .inner ? loaded.config.innerLoop : loaded.config.shipGate
        let commandByID = Dictionary(commandGates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A merge reads the schedule from its base, so a branch can't loosen its own verification.
        let scheduling: GateSchedulingConfig = (options.parallel || options.fleet)
            ? GateSchedulingConfig.load(repoRoot: snapshot.path, commit: baseCommitForTamperCheck?.nonEmptyOrNil)
            : .serialOnly

        var entries: [String: TieredGateRunEntry] = [:]
        var jobs: [ScheduledJob] = []
        var ranCount = 0, cachedCount = 0, skippedCount = 0, failedCount = 0, deferredCount = 0
        for entry in planResult.entries where entry.kind == "command" {
            guard let gate = commandByID[entry.id] else { continue }
            if entry.matchedFiles.isEmpty || options.only?.contains(gate.id) == false {
                skippedCount += 1
                entries[gate.id] = TieredGateRunEntry(
                    id: gate.id, label: gate.label, kind: "command", status: .skipped,
                    durationMS: 0, exitCode: nil,
                    summary: entry.matchedFiles.isEmpty ? "skipped (no changed files matched)" : "skipped (not in --only)",
                    output: nil, rawLogPath: nil, stampKey: nil, matchedFiles: [])
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "skip", durationMS: 0)
            } else if entry.cached, let key = entry.stampKey, let stamp = stampStore.lookup(key: key) {
                cachedCount += 1
                entries[gate.id] = TieredGateRunEntry(
                    id: gate.id, label: gate.label, kind: "command", status: .cached,
                    durationMS: 0, exitCode: 0, summary: "cached pass (\(key.prefix(10)) · \(stamp.summary))",
                    output: nil, rawLogPath: nil, stampKey: key, matchedFiles: entry.matchedFiles,
                    machine: stamp.machine, toolchain: stamp.toolchain)
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "cache_hit", durationMS: 0)
                log("[\(gate.id)] kept its pass for these inputs"
                    + (stamp.machine.map { " (ran on \($0)\(stamp.toolchain.map { " · \($0)" } ?? ""))" } ?? ""))
            } else {
                jobs.append(ScheduledJob(entry: entry, gate: gate, schedule: scheduling.schedule(for: gate.id)))
            }
        }

        // Stamped whatever the directory looks like now: the commit was verified, not the directory.
        let scheduled = runScheduled(jobs, snapshot: snapshot, tier: tier, baseCommit: baseCommitForTamperCheck,
                                     verbose: verbose, sandboxMode: sandboxMode, options: options) { job, result in
            guard let key = job.entry.stampKey else { return }
            self.stampStore.record(TieredGatePassStamp(
                schemaVersion: TieredGateStampStore.schemaVersion, gateID: job.gate.id, tier: tier.rawValue,
                stampKey: key, headSHA: commit, createdAt: Date(), durationMS: result.outcome.durationMS,
                summary: result.outcome.summary, machine: result.placement.machine, toolchain: result.placement.toolchain))
        }
        for job in jobs {
            let gate = job.gate
            guard let result = scheduled[gate.id] else { continue }
            let outcome = result.outcome
            switch outcome.status {
            case .passed:
                ranCount += 1
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "pass", durationMS: outcome.durationMS)
            case .deferred:
                deferredCount += 1
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "skip", durationMS: outcome.durationMS)
            default:
                ranCount += 1
                failedCount += 1
                telemetryStore.recordGate(gateID: gate.id, tier: tier.rawValue, status: "fail", durationMS: outcome.durationMS)
            }
            entries[gate.id] = TieredGateRunEntry(
                id: gate.id, label: gate.label, kind: "command", status: outcome.status,
                durationMS: outcome.durationMS, exitCode: outcome.exitCode, summary: outcome.summary,
                output: outcome.output, rawLogPath: outcome.rawLogPath, stampKey: job.entry.stampKey,
                matchedFiles: job.entry.matchedFiles, machine: result.placement.machine,
                toolchain: result.placement.toolchain, waitMS: result.placement.waitMS,
                timedOut: outcome.status == .failed && outcome.timedOut ? true : nil)
        }
        // In the order `.cantrip/gates.json` lists them.
        var results = commandGates.compactMap { entries[$0.id] }

        if tier == .ship, includeSpecialists {
            let tally = await runSpecialistGates(plan: planResult, specialists: loaded.config.specialistGates,
                                                 repoRoot: snapshot.path, blocked: failedCount > 0 || deferredCount > 0,
                                                 verbose: verbose)
            results += tally.entries
            ranCount += tally.ran
            cachedCount += tally.cached
            skippedCount += tally.skipped
            failedCount += tally.failed
        }

        let elapsed = max(1, Int(Date().timeIntervalSince(started) * 1000))
        let stopped = results.filter { $0.status == .failed && $0.timedOut == true }.count
        log("\(failedCount > stopped ? "failed" : failedCount > 0 ? "timed out" : (deferredCount > 0 ? "deferred" : "passed")) for \(commit.prefix(10)) in "
            + "\(String(format: "%.1f", Double(elapsed) / 1000))s: \(ranCount) ran, \(cachedCount) kept, \(skippedCount) skipped"
            + (deferredCount > 0 ? ", \(deferredCount) deferred" : "") + (failedCount > stopped ? ", \(failedCount - stopped) failed" : "") + (stopped > 0 ? ", \(stopped) timed out" : ""))
        return TieredGateRunReport(
            repoRoot: sourceRoot,
            tier: tier,
            baseRef: baseRef,
            headSHA: commit,
            isCleanTree: uncommitted == 0,
            // A run narrowed with `--only` says nothing about the gates it left out.
            passed: failedCount == 0 && deferredCount == 0,
            durationMS: elapsed,
            changedFiles: planResult.changedFiles,
            entries: results,
            ranCount: ranCount,
            cachedCount: cachedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            snapshotPath: snapshot.path,
            log: runLogLock.withLock { runLog }
        )
    }
}

// MARK: - Dry run (`cantrip gates schedule`)

struct GateSchedulePreview: Codable, Equatable, Sendable {
    struct Gate: Codable, Equatable, Sendable {
        var id: String
        /// "RUN", "KEPT" (a pass for these inputs exists) or "SKIP" (no changed file matches).
        var state: String
        var lane: String
        var simulator: Bool
        /// Where it would run now and why.
        var placement: String
    }

    var repoRoot: String
    var headSHA: String
    var localMachine: String
    var headroom: String
    var timingLimit: String
    var buildSlots: String
    var gates: [Gate]
}

extension TieredGatesEngine {
    /// Where each gate of the directory's HEAD would run right now, without running any: its lane,
    /// whether this Mac has the CPU headroom a timing gate needs, and which fleet machine (if any)
    /// qualifies for a gate that may leave this Mac.
    func schedulePreview(in directory: String, tier: VerificationTier, base: String?) throws -> GateSchedulePreview {
        let planResult = try plan(in: directory, tier: tier, base: base, useCache: true)
        let scheduling = GateSchedulingConfig.load(repoRoot: planResult.repoRoot, commit: nil)
        let localName = Self.localMachineName(coordinator: fleetEnvironment.coordinator)
        let sample = headroomSampler(headroomPolicy.sampleWindow)
        let (queueOn, slots) = Self.buildQueueSettings()
        let resources = BuildQueue.Resources.current()
        let limit = BuildQueue.Policy(slots: slots).limit(resources)
        var gates: [GateSchedulePreview.Gate] = []
        for entry in planResult.entries where entry.kind == "command" {
            let schedule = scheduling.schedule(for: entry.id)
            var placement = "on \(localName)"
            if entry.selected {
                if let policy = schedule.fleet {
                    switch GateFleetDispatcher.choose(policy: policy, environment: fleetEnvironment) {
                    case .success(let choice):
                        placement = "on \(choice.worker.id) (\(choice.match.description); round trip "
                            + "\(String(format: "%.2f", choice.probe.roundTripSeconds)) s, CPU \(Int(choice.probe.cpuBusy * 100))% busy)"
                    case .failure(let skip):
                        placement = "on \(localName): \(skip.reason)"
                    }
                }
                if schedule.effectiveLane == .timing, placement.hasPrefix("on \(localName)") {
                    placement += headroomPolicy.admits(sample)
                        ? " · CPU headroom OK, would start now"
                        : " · would wait for CPU headroom (\(sample.summary)), then be deferred, not failed"
                }
            }
            gates.append(.init(id: entry.id, state: entry.cached ? "KEPT" : (entry.selected ? "RUN " : "SKIP"),
                               lane: schedule.effectiveLane.rawValue, simulator: schedule.usesSimulator, placement: placement))
        }
        return GateSchedulePreview(
            repoRoot: planResult.repoRoot, headSHA: planResult.headSHA, localMachine: localName,
            headroom: sample.summary, timingLimit: "\(Int(headroomPolicy.maxCPUBusy * 100))% CPU busy",
            buildSlots: "\(limit) of \(slots) now" + (resources.reason.map { " (\($0))" } ?? "")
                + " · queue \(queueOn ? "on" : "off (gates still take turns among themselves)")",
            gates: gates)
    }
}

private extension String {
    var nonEmptyOrNil: String? { isEmpty ? nil : self }
}
