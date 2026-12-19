import Darwin
import Foundation

// MARK: - Fleet Worker Configuration & Capability Policy

/// Configuration for one compute worker in `~/.cache/Cantrip/fleet/workers.json`.
/// Machine-specific hostnames, SSH aliases, and paths live strictly in that local cache file
/// (never committed to the repository).
struct FleetWorkerConfig: Codable, Equatable, Identifiable, Sendable {
    enum Transport: String, Codable, Equatable, Sendable {
        case local
        case ssh
    }

    enum OS: String, Codable, Equatable, Sendable {
        case macos
        case windows
        case linux
    }

    var id: String
    var label: String?
    var transport: Transport
    /// SSH target alias (from `~/.ssh/config`) when `transport == .ssh`.
    var sshTarget: String?
    var os: OS
    var arch: String
    var maxSlots: Int
    var capabilities: [String]
    /// Substrings matched case-insensitively against active process names. When matched, the worker
    /// is reported as `busy-protected` and skipped so interactive workloads (such as games) are never disturbed.
    var neverInterruptProcesses: [String]?
    /// Optional disk paths (POSIX mount paths) or Windows drive letters (e.g. `["C", "D"]`).
    var diskPaths: [String]?
    /// Optional worker-specific minimum free RAM/disk floors (GiB) enforced alongside HardwareLeaseGates.
    var minFreeRAMGB: Double?
    var minFreeDiskGB: Double?
    var enabled: Bool?
    var sshRoutes: FleetSSHRoutes?
    /// Lets ship gates run on this worker when it has headroom (`GateFleetDispatcher`). Off unless set.
    var gateOffload: FleetGateOffloadConfig?

    var activeRoutes: FleetSSHRoutes? {
        guard transport == .ssh, os == .macos, let sshRoutes, sshRoutes.alias == sshTarget else { return nil }
        return sshRoutes
    }

    var isEnabled: Bool { enabled ?? true }
    var displayLabel: String { (label?.isEmpty == false ? label! : id) }
    var clampedMaxSlots: Int { min(max(maxSlots, 1), 16) }

    /// Validates that an SSH target cannot inject SSH flags (`-o...`) or shell metacharacters.
    var hasSafeSSHTarget: Bool {
        guard transport == .ssh else { return true }
        guard let target = sshTarget?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty,
              !target.hasPrefix("-"),
              target.count <= 128 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_@:"))
        return target.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// A worker's terms for running another Mac's ship gates.
struct FleetGateOffloadConfig: Codable, Equatable, Sendable {
    var enabled: Bool?
    /// Process-name substrings (besides `neverInterruptProcesses`) that keep gates off the worker
    /// while they run, and stop a gate already running there: benchmarks, A/B runs.
    var protectedProcesses: [String]?
    /// `cantrip lease` resources that keep gates off the worker while held, besides `fleet-exclusive:<id>`.
    var exclusiveLeases: [String]?
    /// The slowest SSH round trip, in seconds, at which gates still go there (1 when unset).
    var maxProbeSeconds: Double?
}

struct FleetConfigFile: Codable, Equatable, Sendable {
    var version: Int = 1
    var probeTTLSeconds: Double?
    var workers: [FleetWorkerConfig]

    static var directory: URL { CantripPaths.cache("fleet") }
    static var defaultURL: URL { directory.appendingPathComponent("workers.json") }

    static func load(from url: URL = defaultURL) -> FleetConfigFile {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(FleetConfigFile.self, from: data),
           !decoded.workers.isEmpty {
            return decoded
        }
        return defaultLocalOnly()
    }

    static func defaultLocalOnly() -> FleetConfigFile {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x64"
        #endif
        return FleetConfigFile(
            version: 1,
            probeTTLSeconds: 12,
            workers: [
                FleetWorkerConfig(
                    id: "local",
                    label: "Local Mac",
                    transport: .local,
                    sshTarget: nil,
                    os: .macos,
                    arch: arch,
                    maxSlots: BuildQueue.defaultSlots,
                    capabilities: [
                        "xcode", "swift-macos", "swift-ios", "llvm-arm64", "metal-shaders",
                        "node", "python", "repack", "simulator", "signing", "notarization", "testflight",
                    ],
                    neverInterruptProcesses: nil,
                    diskPaths: ["~"],
                    minFreeRAMGB: 2.0,
                    minFreeDiskGB: 10.0,
                    enabled: true
                ),
            ]
        )
    }
}

/// Hard capability safety invariants enforced independently of local config.
enum FleetCapabilityPolicy {
    /// Capabilities strictly restricted to macOS workers (never routable to non-macOS nodes even if misconfigured).
    static let macOSOnlyCapabilities: Set<String> = [
        "xcode", "signing", "notarization", "simulator", "testflight", "swift-macos", "swift-ios", "gpu-metal",
    ]

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func effectiveCapabilities(for worker: FleetWorkerConfig) -> Set<String> {
        let declared = Set(worker.capabilities.map(normalized).filter { !$0.isEmpty })
        if worker.os == .macos { return declared }
        return declared.subtracting(macOSOnlyCapabilities)
    }

    /// Independently detects macOS-only tools inside a command string (defense-in-depth so signing,
    /// notarization, Simulator, Xcode, and TestFlight workloads can NEVER route to non-macOS workers
    /// even if a caller passes a generic capability like `--cap python`).
    static func inferredMacOSOnlyCapabilities(forCommand command: String) -> Set<String> {
        // Normalize away POSIX line continuations (`\\\r?\n`) and quote/backslash splice tricks
        // (e.g. `xco\\\ndebuild`, `"xcode"build`, `code\sign`) before scanning for restricted macOS binaries.
        let unspliced = command
            .replacingOccurrences(of: "\\\r\n", with: "")
            .replacingOccurrences(of: "\\\n", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .lowercased()
        let lower = command.lowercased()
        var required: Set<String> = []
        let patterns: [(String, String)] = [
            ("codesign", "signing"),
            ("productsign", "signing"),
            ("security find-identity", "signing"),
            ("notarytool", "notarization"),
            ("stapler", "notarization"),
            ("simctl", "simulator"),
            ("xcodebuild", "xcode"),
            ("altool", "testflight"),
            ("ios-testflight", "testflight"),
        ]
        for (needle, cap) in patterns where lower.contains(needle) || unspliced.contains(needle) {
            required.insert(cap)
        }
        return required
    }

    static func satisfies(
        worker: FleetWorkerConfig,
        requiredCapabilities: [String],
        command: String? = nil
    ) -> Bool {
        var needed = Set(requiredCapabilities.map(normalized).filter { !$0.isEmpty })
        if let command {
            needed.formUnion(inferredMacOSOnlyCapabilities(forCommand: command))
        }
        guard !needed.isEmpty else { return false }
        return needed.isSubset(of: effectiveCapabilities(for: worker))
    }
}

// MARK: - Live Worker Telemetry & Snapshots

enum FleetWorkerState: String, Codable, Equatable, Sendable {
    case online
    case offline
    case busyProtected = "busy-protected"
    case saturated
    case disabled
}

struct FleetWorkerTelemetry: Codable, Equatable, Sendable {
    var cores: Int
    var totalRAMGB: Double
    var freeRAMGB: Double
    var freeDiskGB: Double
    /// Estimated fraction of CPU currently busy in `0.0...1.0`.
    var cpuBusyRatio: Double
    /// macOS memory pressure level when known (`1` normal, `2` warning, `4` critical).
    var memoryPressure: Int?
    /// Matched `neverInterruptProcesses` entry when protected workload is active.
    var protectedProcess: String?
    /// Optional reason string (e.g. hardware gate hold or probe diagnostic).
    var note: String?
}

struct FleetWorkerSnapshot: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var transport: FleetWorkerConfig.Transport
    var os: FleetWorkerConfig.OS
    var arch: String
    var state: FleetWorkerState
    var capabilities: [String]
    var maxSlots: Int
    var activeSlots: Int
    var cores: Int
    var totalRAMGB: Double
    var freeRAMGB: Double
    var freeDiskGB: Double
    var cpuIdlePct: Double
    var headroomScore: Double
    var protectedProcess: String?
    var backoffUntil: Double?
    var note: String?
    var probedAt: Double

    var availableSlots: Int { max(0, maxSlots - activeSlots) }
}

struct FleetSnapshot: Codable, Equatable, Sendable {
    var workers: [FleetWorkerSnapshot]
    var generatedAt: Double
    var onlineCount: Int
    var totalCount: Int
}

// MARK: - File-Backed Fleet Slot Locks (`flock`) & Exponential Backoff

/// Crash-safe file-backed slot locks under `~/.cache/Cantrip/fleet/slots/` (same `flock` pattern as `BuildQueue.Store`).
final class FleetSlotStore: @unchecked Sendable {
    let directory: URL

    init(directory: URL = FleetConfigFile.directory.appendingPathComponent("slots", isDirectory: true)) {
        self.directory = directory
    }

    struct Lease {
        let workerID: String
        let slotIndex: Int
        fileprivate let fd: Int32

        func release() {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }

    private func slotURL(workerID: String, index: Int) -> URL {
        let safe = workerID.replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(safe).\(index).lock")
    }

    func activeCount(workerID: String, maxSlots: Int) -> Int {
        var count = 0
        for index in 0..<max(maxSlots, 1) {
            let url = slotURL(workerID: workerID, index: index)
            let fd = open(url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_SH | LOCK_NB) == 0 {
                flock(fd, LOCK_UN)
            } else {
                count += 1
            }
            close(fd)
        }
        return count
    }

    func acquire(workerID: String, maxSlots: Int) -> Lease? {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<max(maxSlots, 1) {
            let url = slotURL(workerID: workerID, index: index)
            let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                let info = "\(getpid()) \(Int(Date().timeIntervalSince1970))\n"
                ftruncate(fd, 0)
                _ = info.withCString { ptr in pwrite(fd, ptr, strlen(ptr), 0) }
                return Lease(workerID: workerID, slotIndex: index, fd: fd)
            }
            close(fd)
        }
        return nil
    }
}

/// Cross-process file lock + mode-0600 atomic JSON helper shared by backoff and telemetry stores.
/// Fails closed (returns `nil` without executing `body`) if the lockfile cannot be opened or locked.
private enum FleetLockedJSON {
    static func withFileLock<T>(lockURL: URL, nonBlockingShared: Bool = false, _ body: () -> T) -> T? {
        do {
            try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return nil
        }
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)
        let flags = nonBlockingShared ? (LOCK_SH | LOCK_NB) : LOCK_EX
        guard flock(fd, flags) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    static func writePrivateJSON<T: Encodable>(_ value: T, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(value) else { return }
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        _ = fchmod(fd, 0o600)
        let written = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var total = 0
            while total < data.count {
                let n = write(fd, base.advanced(by: total), data.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        close(fd)
        if written {
            if rename(tmp.path, url.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
            }
        } else {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}

/// Short exponential backoff for workers that fail SSH/transport connectivity (10s -> 20s -> 40s -> 80s -> 120s max).
struct FleetBackoffEntry: Codable, Equatable, Sendable {
    var failures: Int
    var until: Double
    var reason: String
}

final class FleetBackoffStore: @unchecked Sendable {
    let url: URL
    /// Guards ONLY fast in-memory mirror swaps (never held across disk I/O or `flock`).
    private let memoryLock = NSLock()
    private var memoryEntries: [String: FleetBackoffEntry] = [:]
    static let baseSeconds: TimeInterval = 10
    static let maxSeconds: TimeInterval = 120

    init(url: URL = FleetConfigFile.directory.appendingPathComponent("backoff.json")) {
        self.url = url
    }

    private var lockURL: URL { url.appendingPathExtension("lock") }

    private func loadUnlocked() -> [String: FleetBackoffEntry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: FleetBackoffEntry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveUnlocked(_ map: [String: FleetBackoffEntry]) {
        FleetLockedJSON.writePrivateJSON(map, to: url)
    }

    @discardableResult
    func recordFailure(workerID: String, reason: String, now: Date = Date()) -> FleetBackoffEntry {
        let fallback = FleetBackoffEntry(failures: 1, until: now.timeIntervalSince1970 + Self.baseSeconds, reason: reason)
        let result: (entry: FleetBackoffEntry, map: [String: FleetBackoffEntry])? = FleetLockedJSON.withFileLock(lockURL: lockURL) {
            var map = loadUnlocked()
            let prev = map[workerID]?.failures ?? 0
            let next = prev + 1
            let delay = min(Self.maxSeconds, Self.baseSeconds * pow(2.0, Double(min(next - 1, 5))))
            let entry = FleetBackoffEntry(failures: next, until: now.timeIntervalSince1970 + delay, reason: reason)
            map[workerID] = entry
            saveUnlocked(map)
            return (entry, map)
        }
        if let result {
            memoryLock.withLock { memoryEntries = result.map }
            return result.entry
        }
        memoryLock.withLock { memoryEntries[workerID] = fallback }
        return fallback
    }

    func clear(workerID: String) {
        let updated: [String: FleetBackoffEntry]? = FleetLockedJSON.withFileLock(lockURL: lockURL) {
            var map = loadUnlocked()
            if map.removeValue(forKey: workerID) != nil {
                saveUnlocked(map)
            }
            return map
        }
        memoryLock.withLock {
            if let updated {
                memoryEntries = updated
            } else {
                memoryEntries.removeValue(forKey: workerID)
            }
        }
    }

    func activeEntry(for workerID: String, now: Date = Date(), nonBlocking: Bool = false) -> FleetBackoffEntry? {
        if let disk = FleetLockedJSON.withFileLock(lockURL: lockURL, nonBlockingShared: nonBlocking, { loadUnlocked() }) {
            memoryLock.withLock { memoryEntries = disk }
            guard let entry = disk[workerID], entry.until > now.timeIntervalSince1970 else { return nil }
            return entry
        }
        guard nonBlocking else { return nil }
        return memoryLock.withLock {
            guard let entry = memoryEntries[workerID], entry.until > now.timeIntervalSince1970 else { return nil }
            return entry
        }
    }
}

/// Lightweight cross-process telemetry cache (~12s TTL, invalidated immediately on transport failure).
final class FleetTelemetryCache: @unchecked Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var snapshot: FleetWorkerSnapshot
        var cachedAt: Double
    }

    let url: URL
    /// Guards ONLY fast in-memory dictionary swaps (NEVER held across disk I/O or `flock`, so
    /// non-blocking HTTP snapshot reads cannot block behind a writer holding `LOCK_EX`).
    private let memoryLock = NSLock()
    private var memoryEntries: [String: Entry] = [:]

    init(url: URL = FleetConfigFile.directory.appendingPathComponent("telemetry-cache.json")) {
        self.url = url
    }

    private var lockURL: URL { url.appendingPathExtension("lock") }

    private func loadUnlocked() -> [String: Entry] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveUnlocked(_ map: [String: Entry]) {
        FleetLockedJSON.writePrivateJSON(map, to: url)
    }

    func validEntry(for workerID: String, ttl: TimeInterval, now: Date = Date()) -> FleetWorkerSnapshot? {
        let map: [String: Entry]
        if let disk = FleetLockedJSON.withFileLock(lockURL: lockURL, { loadUnlocked() }) {
            memoryLock.withLock { memoryEntries = disk }
            map = disk
        } else {
            map = memoryLock.withLock { memoryEntries }
        }
        guard let entry = map[workerID], now.timeIntervalSince1970 - entry.cachedAt <= ttl else { return nil }
        return entry.snapshot
    }

    /// Strictly non-blocking read (`LOCK_SH | LOCK_NB` with O(1) in-memory fallback) for HTTP snapshot routes.
    func allEntriesNonBlocking() -> [String: Entry] {
        if let disk = FleetLockedJSON.withFileLock(lockURL: lockURL, nonBlockingShared: true, { loadUnlocked() }) {
            memoryLock.withLock { memoryEntries = disk }
            return disk
        }
        return memoryLock.withLock { memoryEntries }
    }

    func put(_ snapshot: FleetWorkerSnapshot, now: Date = Date()) {
        let entry = Entry(snapshot: snapshot, cachedAt: now.timeIntervalSince1970)
        memoryLock.withLock { memoryEntries[snapshot.id] = entry }
        if let updated = FleetLockedJSON.withFileLock(lockURL: lockURL, { () -> [String: Entry] in
            var map = loadUnlocked()
            map[snapshot.id] = entry
            saveUnlocked(map)
            return map
        }) {
            memoryLock.withLock { memoryEntries = updated }
        }
    }

    func invalidate(workerID: String) {
        memoryLock.withLock { _ = memoryEntries.removeValue(forKey: workerID) }
        if let updated = FleetLockedJSON.withFileLock(lockURL: lockURL, { () -> [String: Entry] in
            var map = loadUnlocked()
            if map.removeValue(forKey: workerID) != nil {
                saveUnlocked(map)
            }
            return map
        }) {
            memoryLock.withLock { memoryEntries = updated }
        }
    }
}

// MARK: - Headroom Scoring

enum FleetHeadroomScorer {
    /// Computes dynamic resource headroom in `0...100` combining live free RAM, idle CPU capacity,
    /// active slot availability, and free disk headroom (never relying solely on static priority).
    static func score(
        telemetry: FleetWorkerTelemetry,
        maxSlots: Int,
        activeSlots: Int,
        isLocal: Bool
    ) -> Double {
        let clampedSlots = max(maxSlots, 1)
        let freeRAMRatio = telemetry.totalRAMGB > 0 ? min(max(telemetry.freeRAMGB / telemetry.totalRAMGB, 0), 1) : 0
        let absRAMFactor = min(max(telemetry.freeRAMGB / 32.0, 0), 1)
        let ramScore = (0.5 * freeRAMRatio + 0.5 * absRAMFactor) * 40.0

        let idleRatio = min(max(1.0 - telemetry.cpuBusyRatio, 0), 1)
        let freeCoreFactor = min(max((Double(max(telemetry.cores, 1)) * idleRatio) / 16.0, 0), 1)
        let cpuScore = (0.5 * idleRatio + 0.5 * freeCoreFactor) * 30.0

        let slotRatio = min(max(Double(clampedSlots - min(activeSlots, clampedSlots)) / Double(clampedSlots), 0), 1)
        let slotScore = slotRatio * 20.0

        let diskScore = min(max(telemetry.freeDiskGB / 200.0, 0), 1) * 10.0

        let pressurePenalty: Double = switch telemetry.memoryPressure {
        case 4?: 35.0
        case 2?: 15.0
        default: 0.0
        }
        let localTieBreaker = isLocal ? 1.5 : 0.0
        let raw = ramScore + cpuScore + slotScore + diskScore + localTieBreaker - pressurePenalty
        return (min(max(raw, 0), 100) * 10).rounded() / 10
    }

    /// Concurrency weight for `cantrip fleet fanout` proportional to free slots, idle cores, and free RAM.
    static func fanoutConcurrency(for worker: FleetWorkerSnapshot) -> Int {
        guard worker.state == .online, worker.availableSlots > 0 else { return 0 }
        let ramCap = max(1, Int(worker.freeRAMGB / 4.0))
        let cpuCap = max(1, Int((Double(worker.cores) * (worker.cpuIdlePct / 100.0)) / 4.0))
        return max(1, min(worker.availableSlots, min(ramCap, max(cpuCap, 1))))
    }
}

// MARK: - Live Parallel Probing (Local macOS, Remote macOS/Linux SSH, Remote Windows SSH)

enum FleetProbeRunner {
    static let sshConnectTimeoutSeconds = 2
    static let probeCommandTimeoutSeconds: TimeInterval = 5.0

    typealias ProbeClosure = @Sendable (FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error>

    struct ProbeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func probe(_ worker: FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error> {
        switch worker.transport {
        case .local:
            return probeLocalMacOS(worker)
        case .ssh:
            guard worker.hasSafeSSHTarget, let target = worker.sshTarget else {
                return .failure(ProbeError(message: "Invalid SSH target for worker '\(worker.id)'"))
            }
            switch worker.os {
            case .windows:
                return probeRemoteWindows(target: target, worker: worker)
            case .macos:
                return probeRemoteMacOS(target: target, worker: worker)
            case .linux:
                return probeRemoteLinux(target: target, worker: worker)
            }
        }
    }

    static func probeLocalMacOS(_ worker: FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error> {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let mem = SimulatorPool.Memory.current()
        let totalRAMGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
        let freeRAMGB = mem.availableBytes == .max ? totalRAMGB : Double(mem.availableBytes) / 1_073_741_824.0
        var avgs = [Double](repeating: 0, count: 3)
        let load1 = getloadavg(&avgs, 3) > 0 ? avgs[0] : 0
        let cpuBusy = min(max(load1 / Double(cores), 0), 1)
        let diskPath = worker.diskPaths?.first ?? "~"
        let freeDiskGB = HardwareLeaseEvaluator.defaultDiskStats(for: diskPath)?.freeGB ?? 0
        let protectedMatch = detectLocalProtectedProcess(patterns: worker.neverInterruptProcesses ?? [])

        // Honor local HardwareLeaseGate if configured for "build-slot".
        var gateNote: String? = nil
        if let buildGate = HardwareLeaseEvaluator.persistedHardwareGate(for: "build-slot") {
            let eval = HardwareLeaseEvaluator.evaluate(gate: buildGate, memory: mem)
            if !eval.admits {
                gateNote = "HardwareLeaseGate: \(eval.dominantStatus)"
            }
        }

        return .success(FleetWorkerTelemetry(
            cores: cores,
            totalRAMGB: round2(totalRAMGB),
            freeRAMGB: round2(freeRAMGB),
            freeDiskGB: round2(freeDiskGB),
            cpuBusyRatio: cpuBusy,
            memoryPressure: mem.pressureLevel,
            protectedProcess: protectedMatch,
            note: gateNote
        ))
    }

    private static func detectLocalProtectedProcess(patterns: [String]) -> String? {
        let clean = patterns.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return nil }
        guard let output = runBoundedCommand("/bin/ps", arguments: ["-axo", "comm="], timeout: 2.0)?.stdout else {
            return nil
        }
        for line in output.split(separator: "\n") {
            let lower = line.lowercased()
            if let match = clean.first(where: { lower.contains($0) }) {
                return match
            }
        }
        return nil
    }

    static func probeRemoteMacOS(target: String, worker: FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error> {
        let route: FleetSSHRoute?
        do { route = try worker.activeRoutes.map { try FleetSSHRouter().select($0) } }
        catch { return .failure(error) }
        let diskPath = sanitizePOSIXPath(worker.diskPaths?.first ?? "~")
        let patterns = (worker.neverInterruptProcesses ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let patternCSV = patterns.joined(separator: ",")
        let script = """
        cores=$(sysctl -n hw.ncpu 2>/dev/null || echo 1)
        mem=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
        load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')
        psize=$(vm_stat 2>/dev/null | awk '/page size of/ {gsub(/[^0-9]/,"",$8); print $8; exit}')
        [ -z "$psize" ] && psize=16384
        avail_pages=$(vm_stat 2>/dev/null | awk '/Pages free:|Pages inactive:|Pages speculative:|Pages purgeable:/ {gsub(/\\./,"",$NF); sum+=$NF} END {print sum+0}')
        disk_kb=$(df -k \(diskPath) 2>/dev/null | awk 'NR==2 {print $4}')
        press=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)
        prot=""
        if [ -n "\(shellSafeToken(patternCSV))" ]; then
          procs=$(ps -axo comm= 2>/dev/null | tr '[:upper:]' '[:lower:]')
          IFS=,; for p in \(shellSafeToken(patternCSV)); do
            if printf '%s\\n' "$procs" | grep -Fq "$p"; then prot="$p"; break; fi
          done
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s\\n' "$cores" "$mem" "$psize" "$avail_pages" "$load" "$disk_kb" "$press" "$prot"
        """
        guard let res = runSSHCommand(target: target, remoteCommand: script, timeout: probeCommandTimeoutSeconds, route: route),
              res.status == 0 else {
            if let route, let profile = worker.activeRoutes { FleetSSHRouter().invalidate(route, profile: profile) }
            return .failure(ProbeError(message: "SSH probe failed for '\(worker.id)'"))
        }
        guard let line = res.stdout.split(separator: "\n").last(where: { $0.contains("|") }) else {
            return .failure(ProbeError(message: "Malformed macOS probe output for '\(worker.id)'"))
        }
        let cols = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard cols.count >= 8 else {
            return .failure(ProbeError(message: "Incomplete macOS probe fields for '\(worker.id)'"))
        }
        let cores = max(1, Int(cols[0].trimmingCharacters(in: .whitespaces)) ?? 1)
        let memBytes = Double(cols[1].trimmingCharacters(in: .whitespaces)) ?? 0
        let pageSize = Double(cols[2].trimmingCharacters(in: .whitespaces)) ?? 16384
        let availPages = Double(cols[3].trimmingCharacters(in: .whitespaces)) ?? 0
        let load1 = Double(cols[4].trimmingCharacters(in: .whitespaces)) ?? 0
        let diskKB = Double(cols[5].trimmingCharacters(in: .whitespaces)) ?? 0
        let pressure = Int(cols[6].trimmingCharacters(in: .whitespaces)) ?? 1
        let prot = cols[7].trimmingCharacters(in: .whitespacesAndNewlines)

        return .success(FleetWorkerTelemetry(
            cores: cores,
            totalRAMGB: round2(memBytes / 1_073_741_824.0),
            freeRAMGB: round2((availPages * pageSize) / 1_073_741_824.0),
            freeDiskGB: round2((diskKB * 1024.0) / 1_073_741_824.0),
            cpuBusyRatio: min(max(load1 / Double(cores), 0), 1),
            memoryPressure: pressure,
            protectedProcess: prot.isEmpty ? nil : prot,
            note: route.map { "SSH via \($0.route.rawValue)" }
        ))
    }

    static func probeRemoteLinux(target: String, worker: FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error> {
        let diskPath = sanitizePOSIXPath(worker.diskPaths?.first ?? "~")
        let script = """
        cores=$(nproc 2>/dev/null || echo 1)
        total_kb=$(awk '/MemTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
        avail_kb=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
        load=$(awk '{print $1}' /proc/loadavg 2>/dev/null || echo 0)
        disk_kb=$(df -k \(diskPath) 2>/dev/null | awk 'NR==2 {print $4}')
        printf '%s|%s|%s|%s|%s\\n' "$cores" "$total_kb" "$avail_kb" "$load" "$disk_kb"
        """
        guard let res = runSSHCommand(target: target, remoteCommand: script, timeout: probeCommandTimeoutSeconds),
              res.status == 0,
              let line = res.stdout.split(separator: "\n").last(where: { $0.contains("|") }) else {
            return .failure(ProbeError(message: "SSH probe failed for '\(worker.id)'"))
        }
        let cols = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard cols.count >= 5 else {
            return .failure(ProbeError(message: "Malformed Linux probe output for '\(worker.id)'"))
        }
        let cores = max(1, Int(cols[0]) ?? 1)
        let totalKB = Double(cols[1]) ?? 0
        let availKB = Double(cols[2]) ?? 0
        let load1 = Double(cols[3]) ?? 0
        let diskKB = Double(cols[4]) ?? 0
        return .success(FleetWorkerTelemetry(
            cores: cores,
            totalRAMGB: round2(totalKB / 1_048_576.0),
            freeRAMGB: round2(availKB / 1_048_576.0),
            freeDiskGB: round2(diskKB / 1_048_576.0),
            cpuBusyRatio: min(max(load1 / Double(cores), 0), 1),
            memoryPressure: nil,
            protectedProcess: nil,
            note: nil
        ))
    }

    static func probeRemoteWindows(target: String, worker: FleetWorkerConfig) -> Result<FleetWorkerTelemetry, Error> {
        let drives = (worker.diskPaths ?? ["C", "D"])
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ":/\\ ")).uppercased() }
            .filter { $0.count == 1 && $0.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) } }
        let driveList = (drives.isEmpty ? ["C"] : drives).map { "'\($0)'" }.joined(separator: ",")
        let patterns = (worker.neverInterruptProcesses ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .map { "'\(shellSafeToken($0))'" }
            .joined(separator: ",")
        let ps = """
        $ProgressPreference = 'SilentlyContinue'
        $os = Get-CimInstance Win32_OperatingSystem
        $procs = @(Get-CimInstance Win32_Processor)
        $cores = ($procs | Measure-Object -Property NumberOfLogicalProcessors -Sum).Sum
        $load = ($procs | Measure-Object -Property LoadPercentage -Average).Average
        if ($null -eq $load) { $load = 0 }
        $drives = @(Get-PSDrive -PSProvider FileSystem | Where-Object { $_.Name -in @(\(driveList)) })
        $freeDisk = ($drives | Measure-Object -Property Free -Sum).Sum
        $prot = $null
        $pats = @(\(patterns))
        if ($pats.Count -gt 0) {
          $names = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.ProcessName.ToLowerInvariant() })
          foreach ($p in $pats) {
            if ($names | Where-Object { $_.Contains($p) } | Select-Object -First 1) { $prot = $p; break }
          }
        }
        [pscustomobject]@{
          cores = [int]$cores
          totalRAMGB = [math]::Round($os.TotalVisibleMemorySize / 1048576.0, 2)
          freeRAMGB = [math]::Round($os.FreePhysicalMemory / 1048576.0, 2)
          freeDiskGB = [math]::Round($freeDisk / 1073741824.0, 2)
          cpuUsedPct = [math]::Round([double]$load, 1)
          protectedProcess = $prot
        } | ConvertTo-Json -Compress
        """
        let encoded = encodePowerShellUTF16LE(ps)
        let cmd = "powershell -NoProfile -NonInteractive -EncodedCommand \(encoded)"
        guard let res = runSSHCommand(target: target, remoteCommand: cmd, timeout: probeCommandTimeoutSeconds),
              res.status == 0 else {
            return .failure(ProbeError(message: "Windows SSH probe failed for '\(worker.id)'"))
        }
        guard let jsonLine = res.stdout.split(separator: "\n").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("{") }),
              let data = jsonLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(ProbeError(message: "Malformed Windows probe JSON for '\(worker.id)'"))
        }
        let cores = max(1, (obj["cores"] as? Int) ?? Int((obj["cores"] as? Double) ?? 1))
        let totalRAM = (obj["totalRAMGB"] as? Double) ?? Double((obj["totalRAMGB"] as? Int) ?? 0)
        let freeRAM = (obj["freeRAMGB"] as? Double) ?? Double((obj["freeRAMGB"] as? Int) ?? 0)
        let freeDisk = (obj["freeDiskGB"] as? Double) ?? Double((obj["freeDiskGB"] as? Int) ?? 0)
        let cpuUsed = (obj["cpuUsedPct"] as? Double) ?? Double((obj["cpuUsedPct"] as? Int) ?? 0)
        let prot = (obj["protectedProcess"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        return .success(FleetWorkerTelemetry(
            cores: cores,
            totalRAMGB: round2(totalRAM),
            freeRAMGB: round2(freeRAM),
            freeDiskGB: round2(freeDisk),
            cpuBusyRatio: min(max(cpuUsed / 100.0, 0), 1),
            memoryPressure: nil,
            protectedProcess: prot,
            note: nil
        ))
    }

    static func encodePowerShellUTF16LE(_ script: String) -> String {
        var bytes = Data()
        bytes.reserveCapacity(script.utf16.count * 2)
        for unit in script.utf16 {
            var le = unit.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        return bytes.base64EncodedString()
    }

    static func runSSHCommand(target: String, remoteCommand: String, timeout: TimeInterval,
                              route: FleetSSHRoute? = nil) -> (status: Int32, stdout: String, stderr: String)? {
        let args = (route?.options ?? []) + [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=\(sshConnectTimeoutSeconds)",
            "-o", "ServerAliveInterval=2",
            "-o", "ServerAliveCountMax=1",
            "-o", "LogLevel=ERROR",
            "--",
            target,
            remoteCommand,
        ]
        return runBoundedCommand("/usr/bin/ssh", arguments: args, timeout: timeout)
    }

    static let maxProbeOutputBytes = 64 * 1024

    static func runBoundedCommand(_ executable: String, arguments: [String], timeout: TimeInterval) -> (status: Int32, stdout: String, stderr: String)? {
        let out = FleetRunEngine.runProcessInOwnGroup(
            executable,
            arguments: arguments,
            environment: nil,
            timeoutSeconds: timeout,
            maxOutputBytes: maxProbeOutputBytes
        )
        if out.timedOut { return nil }
        return (out.exitCode, out.stdout, out.stderr)
    }

    private static func sanitizePOSIXPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "~" else { return "$HOME" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return "$HOME" }
        return trimmed
    }

    private static func shellSafeToken(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ",._-"))
        return String(raw.unicodeScalars.filter { allowed.contains($0) })
    }

    private static func round2(_ value: Double) -> Double {
        (value * 100).rounded() / 100
    }
}

// MARK: - Fleet Coordinator (Parallel Status, Pick, Backoff, BuildQueue Offload)

final class FleetCoordinator: @unchecked Sendable {
    static let shared = FleetCoordinator()

    let configURL: URL
    let slots: FleetSlotStore
    let backoff: FleetBackoffStore
    let cache: FleetTelemetryCache
    let probeFn: FleetProbeRunner.ProbeClosure
    let clock: @Sendable () -> Date

    init(
        configURL: URL = FleetConfigFile.defaultURL,
        slots: FleetSlotStore = FleetSlotStore(),
        backoff: FleetBackoffStore = FleetBackoffStore(),
        cache: FleetTelemetryCache = FleetTelemetryCache(),
        probeFn: @escaping FleetProbeRunner.ProbeClosure = { FleetProbeRunner.probe($0) },
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configURL = configURL
        self.slots = slots
        self.backoff = backoff
        self.cache = cache
        self.probeFn = probeFn
        self.clock = clock
    }

    func loadConfig() -> FleetConfigFile {
        FleetConfigFile.load(from: configURL)
    }

    /// Probes all workers in parallel (honoring cached ~12s TTL unless `forceRefresh` is true).
    func status(forceRefresh: Bool = false) -> FleetSnapshot {
        let cfg = loadConfig()
        let ttl = min(max(cfg.probeTTLSeconds ?? 12.0, 1.0), 60.0)
        let now = clock()
        let resultsLock = NSLock()
        var byID: [String: FleetWorkerSnapshot] = [:]
        let group = DispatchGroup()

        for worker in cfg.workers {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { group.leave() }
                let snap = probeOrReadCached(worker: worker, ttl: ttl, forceRefresh: forceRefresh, now: now)
                resultsLock.withLock { byID[worker.id] = snap }
            }
        }
        group.wait()

        let ordered = cfg.workers.compactMap { byID[$0.id] }
        let online = ordered.filter { $0.state == .online }.count
        return FleetSnapshot(
            workers: ordered,
            generatedAt: now.timeIntervalSince1970,
            onlineCount: online,
            totalCount: ordered.count
        )
    }

    /// Strictly non-blocking cache-only snapshot for `/api/v1/home/background`: uses only
    /// `LOCK_SH | LOCK_NB` (falling back to in-memory cache if contended) and NEVER spawns `ps`
    /// or SSH subprocesses on HTTP request threads. Returns nil when no `workers.json` exists yet.
    func cachedBackgroundSnapshot() -> FleetSnapshot? {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        let cfg = loadConfig()
        let now = clock()
        let cached = cache.allEntriesNonBlocking()
        let workers: [FleetWorkerSnapshot] = cfg.workers.map { worker in
            let active = slots.activeCount(workerID: worker.id, maxSlots: worker.clampedMaxSlots)
            if var entry = cached[worker.id]?.snapshot {
                entry.activeSlots = active
                if let bo = backoff.activeEntry(for: worker.id, now: now, nonBlocking: true) {
                    entry.state = .offline
                    entry.backoffUntil = bo.until
                    entry.note = bo.reason
                    entry.headroomScore = 0
                }
                return entry
            }
            return FleetWorkerSnapshot(
                id: worker.id,
                label: worker.displayLabel,
                transport: worker.transport,
                os: worker.os,
                arch: worker.arch,
                state: worker.isEnabled ? .offline : .disabled,
                capabilities: Array(FleetCapabilityPolicy.effectiveCapabilities(for: worker)).sorted(),
                maxSlots: worker.clampedMaxSlots,
                activeSlots: active,
                cores: 0,
                totalRAMGB: 0,
                freeRAMGB: 0,
                freeDiskGB: 0,
                cpuIdlePct: 0,
                headroomScore: 0,
                protectedProcess: nil,
                backoffUntil: backoff.activeEntry(for: worker.id, now: now, nonBlocking: true)?.until,
                note: "Not yet probed (run `cantrip fleet status`)",
                probedAt: 0
            )
        }
        return FleetSnapshot(
            workers: workers,
            generatedAt: now.timeIntervalSince1970,
            onlineCount: workers.filter { $0.state == .online }.count,
            totalCount: workers.count
        )
    }

    private func probeOrReadCached(
        worker: FleetWorkerConfig,
        ttl: TimeInterval,
        forceRefresh: Bool,
        now: Date
    ) -> FleetWorkerSnapshot {
        let caps = Array(FleetCapabilityPolicy.effectiveCapabilities(for: worker)).sorted()
        let activeSlots = slots.activeCount(workerID: worker.id, maxSlots: worker.clampedMaxSlots)

        if !worker.isEnabled {
            return FleetWorkerSnapshot(
                id: worker.id, label: worker.displayLabel, transport: worker.transport,
                os: worker.os, arch: worker.arch, state: .disabled, capabilities: caps,
                maxSlots: worker.clampedMaxSlots, activeSlots: activeSlots,
                cores: 0, totalRAMGB: 0, freeRAMGB: 0, freeDiskGB: 0, cpuIdlePct: 0, headroomScore: 0,
                protectedProcess: nil, backoffUntil: nil, note: "Disabled in workers.json",
                probedAt: now.timeIntervalSince1970
            )
        }

        if !forceRefresh, let bo = backoff.activeEntry(for: worker.id, now: now) {
            return FleetWorkerSnapshot(
                id: worker.id, label: worker.displayLabel, transport: worker.transport,
                os: worker.os, arch: worker.arch, state: .offline, capabilities: caps,
                maxSlots: worker.clampedMaxSlots, activeSlots: activeSlots,
                cores: 0, totalRAMGB: 0, freeRAMGB: 0, freeDiskGB: 0, cpuIdlePct: 0, headroomScore: 0,
                protectedProcess: nil, backoffUntil: bo.until,
                note: "Offline backoff (\(bo.reason))",
                probedAt: now.timeIntervalSince1970
            )
        }

        if !forceRefresh, var cached = cache.validEntry(for: worker.id, ttl: ttl, now: now) {
            cached.activeSlots = activeSlots
            if cached.state == .online && activeSlots >= worker.clampedMaxSlots {
                cached.state = .saturated
            } else if cached.state == .saturated && activeSlots < worker.clampedMaxSlots {
                cached.state = .online
            }
            return cached
        }

        switch probeFn(worker) {
        case .success(let telemetry):
            backoff.clear(workerID: worker.id)
            let state: FleetWorkerState
            var note = telemetry.note
            if let prot = telemetry.protectedProcess, !prot.isEmpty {
                state = .busyProtected
                note = "Protected workload active: \(prot)"
            } else if activeSlots >= worker.clampedMaxSlots {
                state = .saturated
                note = note ?? "All \(worker.clampedMaxSlots) fleet slots in use"
            } else {
                state = .online
            }
            let score = state == .busyProtected ? 0 : FleetHeadroomScorer.score(
                telemetry: telemetry,
                maxSlots: worker.clampedMaxSlots,
                activeSlots: activeSlots,
                isLocal: worker.transport == .local
            )
            let snap = FleetWorkerSnapshot(
                id: worker.id,
                label: worker.displayLabel,
                transport: worker.transport,
                os: worker.os,
                arch: worker.arch,
                state: state,
                capabilities: caps,
                maxSlots: worker.clampedMaxSlots,
                activeSlots: activeSlots,
                cores: telemetry.cores,
                totalRAMGB: telemetry.totalRAMGB,
                freeRAMGB: telemetry.freeRAMGB,
                freeDiskGB: telemetry.freeDiskGB,
                cpuIdlePct: ((1.0 - telemetry.cpuBusyRatio) * 1000).rounded() / 10,
                headroomScore: score,
                protectedProcess: telemetry.protectedProcess,
                backoffUntil: nil,
                note: note,
                probedAt: now.timeIntervalSince1970
            )
            cache.put(snap, now: now)
            return snap

        case .failure(let error):
            let bo = backoff.recordFailure(workerID: worker.id, reason: error.localizedDescription, now: now)
            cache.invalidate(workerID: worker.id)
            return FleetWorkerSnapshot(
                id: worker.id, label: worker.displayLabel, transport: worker.transport,
                os: worker.os, arch: worker.arch, state: .offline, capabilities: caps,
                maxSlots: worker.clampedMaxSlots, activeSlots: activeSlots,
                cores: 0, totalRAMGB: 0, freeRAMGB: 0, freeDiskGB: 0, cpuIdlePct: 0, headroomScore: 0,
                protectedProcess: nil, backoffUntil: bo.until,
                note: error.localizedDescription,
                probedAt: now.timeIntervalSince1970
            )
        }
    }

    struct PickRequest: Equatable, Sendable {
        var capabilities: [String]
        var command: String? = nil
        var minRAMGB: Double = 0
        var minDiskGB: Double = 0
        var excludeIDs: Set<String> = []
        var forceRefresh: Bool = false
    }

    /// Returns all eligible online capable non-protected workers ranked highest-headroom first.
    /// Requires at least one capability (explicit or inferred from `command`) so unrestricted routing
    /// cannot bypass macOS-only capability guards.
    func rankCandidates(_ request: PickRequest) -> [(config: FleetWorkerConfig, snapshot: FleetWorkerSnapshot)] {
        let cfg = loadConfig()
        let configByID = Dictionary(uniqueKeysWithValues: cfg.workers.map { ($0.id, $0) })
        let snapshot = status(forceRefresh: request.forceRefresh)
        let eligible = snapshot.workers.compactMap { snap -> (FleetWorkerConfig, FleetWorkerSnapshot)? in
            guard let worker = configByID[snap.id] else { return nil }
            guard snap.state == .online else { return nil }
            guard !request.excludeIDs.contains(snap.id) else { return nil }
            guard FleetCapabilityPolicy.satisfies(worker: worker, requiredCapabilities: request.capabilities, command: request.command) else { return nil }
            let ramFloor = max(request.minRAMGB, worker.minFreeRAMGB ?? 0)
            let diskFloor = max(request.minDiskGB, worker.minFreeDiskGB ?? 0)
            guard snap.freeRAMGB >= ramFloor, snap.freeDiskGB >= diskFloor else { return nil }
            guard snap.availableSlots > 0 else { return nil }
            return (worker, snap)
        }
        return eligible.sorted { lhs, rhs in
            if lhs.1.headroomScore != rhs.1.headroomScore {
                return lhs.1.headroomScore > rhs.1.headroomScore
            }
            if lhs.1.freeRAMGB != rhs.1.freeRAMGB {
                return lhs.1.freeRAMGB > rhs.1.freeRAMGB
            }
            return lhs.1.id < rhs.1.id
        }
    }

    func pick(_ request: PickRequest) -> (config: FleetWorkerConfig, snapshot: FleetWorkerSnapshot)? {
        rankCandidates(request).first
    }

    /// Immediately marks a worker offline with exponential backoff and invalidates its cached telemetry.
    @discardableResult
    func markTransportFailure(workerID: String, reason: String) -> FleetBackoffEntry {
        cache.invalidate(workerID: workerID)
        return backoff.recordFailure(workerID: workerID, reason: reason, now: clock())
    }

    /// BuildQueue offload recommendation when the local host is under memory pressure or slot saturation.
    /// Returns a higher-headroom online remote worker (or nil so the build stays on local).
    func offloadCandidate(
        capability: String,
        localResources: BuildQueue.Resources = .current(),
        localSlotsFull: Bool = false,
        minRAMGB: Double = 4.0
    ) -> FleetWorkerSnapshot? {
        guard localResources.isBusy || localSlotsFull else { return nil }
        let ranked = rankCandidates(PickRequest(capabilities: [capability], minRAMGB: minRAMGB))
        return ranked.first(where: { $0.config.transport == .ssh })?.snapshot
    }

    /// Compact agent system guidance injected automatically into Cantrip tabs ONLY when a multi-worker
    /// fleet is configured in `~/.cache/Cantrip/fleet/workers.json` (returns `nil` on single-Mac installs
    /// so prompt tokens stay unchanged).
    nonisolated static func agentGuidance(
        command: String,
        configURL: URL = FleetConfigFile.defaultURL
    ) -> String? {
        guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
        let cfg = FleetConfigFile.load(from: configURL)
        let enabledCount = cfg.workers.filter(\.isEnabled).count
        guard enabledCount > 1 else { return nil }
        let routed = cfg.workers.filter(\.isEnabled).compactMap(\.activeRoutes)
        let transfers = routed.isEmpty ? "" :
            " For routed SSH workers, use `\(command) fleet ssh ID -- CMD`, `fleet scp ID -- SRC DEST` or `fleet rsync ID -- SRC DEST` (remote operand :path); `fleet route ID` shows the link."
        return """
        Multi-device compute fleet is configured (\(enabledCount) workers). Before starting heavy compiles, \
        LLVM/shader builds, cross-compiles, or repacks, check headroom and route dynamically instead of \
        hardcoding one machine: `\(command) fleet pick --cap <cap> [--min-ram-gb N]` returns the best online \
        worker, `\(command) fleet run --cap <cap> [--windows-cmd CMD] -- <cmd>` selects before dispatch, \
        and `\(command) fleet fanout --cap <cap> --shards JSON --worker-cmd CMD` distributes parallel shards. \
        Never replay a job with an unknown outcome. \
        `\(command) fleet status` shows live RAM/CPU/disk headroom and skips `busy-protected` nodes. \
        macOS-only steps (`xcode`, `signing`, `notarization`, `simulator`, `testflight`) always stay on macOS.\(transfers)
        """
    }
}
