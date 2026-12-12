import CryptoKit
import Darwin
import Foundation

// MARK: - Hardware-Aware Lease Telemetry Gates

/// Declarative hardware/telemetry gate attached to a named resource lease (e.g. `build-slot`, `gpu-worker`).
struct HardwareLeaseGate: Codable, Equatable, Sendable {
    var resource: String
    /// Minimum free RAM in GiB required to admit new leases.
    var minFreeRAMGB: Double?
    /// Minimum free disk space in GiB required on `diskPath` (defaults to home volume).
    var minFreeDiskGB: Double?
    /// Maximum allowed filesystem/pool usage percentage (e.g. 85.0 blocks when >= 85% full).
    var maxPoolUsagePct: Double?
    /// Path checked for disk/pool telemetry (defaults to user home directory).
    var diskPath: String?
    /// Optional local lockfile path indicating an active exclusive GPU workload.
    var gpuLockPath: String?
    /// Optional ID of an operator-configured hash-pinned probe in `~/.cache/Cantrip/leases/probes.json`.
    var probeID: String?
    /// Emit an alert when a heavy job is held by this hardware gate.
    var alertOnHold: Bool = true

    var json: [String: Any] {
        var obj: [String: Any] = ["resource": resource, "alertOnHold": alertOnHold]
        if let minFreeRAMGB { obj["minFreeRAMGB"] = minFreeRAMGB }
        if let minFreeDiskGB { obj["minFreeDiskGB"] = minFreeDiskGB }
        if let maxPoolUsagePct { obj["maxPoolUsagePct"] = maxPoolUsagePct }
        if let diskPath { obj["diskPath"] = diskPath }
        if let gpuLockPath { obj["gpuLockPath"] = gpuLockPath }
        if let probeID { obj["probeID"] = probeID }
        return obj
    }
}

/// Locally configured, SHA-256-pinned custom telemetry probe (never accepted over remote HTTP).
struct HardwareProbeConfigEntry: Codable, Equatable, Sendable {
    var id: String
    var label: String
    /// Absolute path to probe executable, pinned by lowercase hex SHA-256.
    var path: String
    var sha256: String
    var arguments: [String]
    var timeoutSeconds: Int?
    /// Optional dot-separated JSON field path if stdout is JSON; nil parses first numeric line.
    var jsonFieldPath: String?
    var unit: String?
    var minValue: Double?
    var maxValue: Double?
}

struct HardwareProbeConfigFile: Codable, Equatable, Sendable {
    var probes: [String: HardwareProbeConfigEntry] = [:]

    static func defaultURL() -> URL {
        CantripPaths.cache
            .appendingPathComponent("leases", isDirectory: true)
            .appendingPathComponent("probes.json")
    }

    static func load(from url: URL = defaultURL()) -> HardwareProbeConfigFile {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(HardwareProbeConfigFile.self, from: data) else {
            return HardwareProbeConfigFile()
        }
        return decoded
    }
}

enum HardwareCheckState: String, Codable, Equatable, Sendable {
    case pass
    case blocked
    case unavailable
}

struct HardwareCheckResult: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: String
    var label: String
    var state: HardwareCheckState
    var detail: String

    var json: [String: Any] {
        [
            "id": id,
            "kind": kind,
            "label": label,
            "state": state.rawValue,
            "detail": detail,
        ]
    }
}

struct HardwareLeaseEvaluation: Codable, Equatable, Sendable {
    let resource: String
    /// Dominant UI status summary: "Ready", "Blocked · RAM", "Blocked · Disk", "Blocked · Pool",
    /// "Held · GPU", or "Status unavailable".
    let dominantStatus: String
    let admits: Bool
    let checks: [HardwareCheckResult]
    let evaluatedAt: Date

    var json: [String: Any] {
        [
            "resource": resource,
            "dominantStatus": dominantStatus,
            "admits": admits,
            "checks": checks.map(\.json),
            "evaluatedAt": evaluatedAt.timeIntervalSince1970,
        ]
    }
}

struct HostDiskStats: Equatable, Sendable {
    let freeGB: Double
    let totalGB: Double
    var usedPercent: Double {
        guard totalGB > 0 else { return 0 }
        return max(0, min(100, ((totalGB - freeGB) / totalGB) * 100.0))
    }
}

/// Evaluates built-in native host telemetry probes and locally configured hash-pinned probes.
/// Stale or failed probes explicitly return `.unavailable` and fail closed (never treated as passing).
enum HardwareLeaseEvaluator {
    typealias DiskStatsProvider = (String) -> HostDiskStats?
    typealias GPULockChecker = (String) -> String?

    static func defaultDiskStats(for path: String) -> HostDiskStats? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: expanded),
              let free = (attrs[.systemFreeSize] as? NSNumber)?.doubleValue,
              let total = (attrs[.systemSize] as? NSNumber)?.doubleValue,
              total > 0 else { return nil }
        return HostDiskStats(freeGB: free / 1_073_741_824.0, totalGB: total / 1_073_741_824.0)
    }

    static func defaultGPULockHolder(at path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else { return nil }
        let text = (try? String(contentsOfFile: expanded, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty == false) ? String(text!.prefix(64)) : "active GPU job"
    }

    /// Reads a persisted `HardwareLeaseGate` directly from `resource-leases.json` (safe from CLI and background threads).
    static func persistedHardwareGate(
        for resource: String,
        url: URL = CantripPaths.cache("resource-leases.json")
    ) -> HardwareLeaseGate? {
        struct PersistedEnvelope: Decodable {
            var hardwareGates: [HardwareLeaseGate]?
        }
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(PersistedEnvelope.self, from: data) else {
            return nil
        }
        let target = resource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return envelope.hardwareGates?.first {
            $0.resource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target
        }
    }

    static func evaluate(
        gate: HardwareLeaseGate,
        memory: SimulatorPool.Memory,
        diskProvider: DiskStatsProvider = defaultDiskStats,
        gpuLockChecker: GPULockChecker = defaultGPULockHolder,
        probeConfig: HardwareProbeConfigFile = HardwareProbeConfigFile.load(),
        now: Date = Date()
    ) -> HardwareLeaseEvaluation {
        var checks: [HardwareCheckResult] = []
        var blockingTag: String?
        var anyUnavailable = false

        // 1. Free RAM check
        if let minRAM = gate.minFreeRAMGB, minRAM > 0 {
            let memStatus = ResourceMemoryStatus.evaluate(memory: memory, minFreeGB: minRAM)
            let ok = memStatus.admitsBuildSlot
            checks.append(HardwareCheckResult(
                id: "ram",
                kind: "ram",
                label: "RAM Headroom",
                state: ok ? .pass : .blocked,
                detail: String(format: "%.1f GB free (need ≥ %.1f GB; pressure: %@)", memStatus.availableGB, minRAM, memStatus.pressureLevel.rawValue)
            ))
            if !ok, blockingTag == nil { blockingTag = "Blocked · RAM" }
        }

        // 2. Free disk / pool usage % check
        if gate.minFreeDiskGB != nil || gate.maxPoolUsagePct != nil {
            let path = gate.diskPath ?? NSHomeDirectory()
            if let stats = diskProvider(path) {
                if let minDisk = gate.minFreeDiskGB, minDisk > 0 {
                    let ok = stats.freeGB >= minDisk
                    checks.append(HardwareCheckResult(
                        id: "disk",
                        kind: "disk",
                        label: "Disk Free",
                        state: ok ? .pass : .blocked,
                        detail: String(format: "%.1f GB free (need ≥ %.1f GB)", stats.freeGB, minDisk)
                    ))
                    if !ok, blockingTag == nil { blockingTag = "Blocked · Disk" }
                }
                if let maxPct = gate.maxPoolUsagePct, maxPct > 0 {
                    let ok = stats.usedPercent < maxPct
                    checks.append(HardwareCheckResult(
                        id: "pool",
                        kind: "pool",
                        label: "Pool Usage",
                        state: ok ? .pass : .blocked,
                        detail: String(format: "%.1f%% used (limit < %.1f%%)", stats.usedPercent, maxPct)
                    ))
                    if !ok, blockingTag == nil { blockingTag = "Blocked · Pool" }
                }
            } else {
                anyUnavailable = true
                checks.append(HardwareCheckResult(
                    id: "disk",
                    kind: "disk",
                    label: "Disk / Pool Telemetry",
                    state: .unavailable,
                    detail: "Status unavailable (could not stat \(path))"
                ))
            }
        }

        // 3. GPU lock check
        if let gpuPath = gate.gpuLockPath, !gpuPath.isEmpty {
            if let holder = gpuLockChecker(gpuPath) {
                checks.append(HardwareCheckResult(
                    id: "gpu",
                    kind: "gpu",
                    label: "GPU Lock",
                    state: .blocked,
                    detail: "Held by \(holder)"
                ))
                if blockingTag == nil { blockingTag = "Held · GPU by \(holder)" }
            } else {
                checks.append(HardwareCheckResult(
                    id: "gpu",
                    kind: "gpu",
                    label: "GPU Lock",
                    state: .pass,
                    detail: "Available"
                ))
            }
        }

        // 4. Locally configured SHA-256-pinned custom probe
        if let probeID = gate.probeID, !probeID.isEmpty {
            let probeResult = runPinnedProbe(probeID: probeID, config: probeConfig)
            checks.append(probeResult)
            if probeResult.state == .unavailable {
                anyUnavailable = true
            } else if probeResult.state == .blocked, blockingTag == nil {
                blockingTag = "Blocked · \(probeResult.label)"
            }
        }

        let admits = (blockingTag == nil) && !anyUnavailable
        let dominant: String
        if let blockingTag {
            dominant = blockingTag
        } else if anyUnavailable {
            dominant = "Status unavailable"
        } else {
            dominant = "Ready"
        }

        return HardwareLeaseEvaluation(
            resource: gate.resource,
            dominantStatus: dominant,
            admits: admits,
            checks: checks,
            evaluatedAt: now
        )
    }

    static func runPinnedProbe(probeID: String, config: HardwareProbeConfigFile) -> HardwareCheckResult {
        guard let entry = config.probes[probeID] else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: probeID, state: .unavailable,
                detail: "Status unavailable (probe “\(probeID)” is not configured locally)"
            )
        }
        let resolved = URL(fileURLWithPath: (entry.path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let fd = open(resolved.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (probe binary missing or symlink)"
            )
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(), (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (probe failed owner/permission check)"
            )
        }
        guard let bytes = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (could not read probe binary)"
            )
        }
        let actualSHA = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard DefaultActionBrokerExecutor.constantTimeEquals(actualSHA, entry.sha256.lowercased()) else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (probe SHA-256 mismatch)"
            )
        }

        // Stage exact verified bytes into a private 0700 O_EXCL|O_NOFOLLOW copy to defeat replacement TOCTOU.
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-hw-probe-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (could not create probe staging directory)"
            )
        }
        defer { try? FileManager.default.removeItem(at: stageDir) }
        let stagedPath = stageDir.appendingPathComponent("probe").path
        let outFD = open(stagedPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard outFD >= 0 else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (could not stage probe binary)"
            )
        }
        let wroteAll = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count, offset = 0
            while remaining > 0 {
                let n = write(outFD, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                remaining -= n; offset += n
            }
            return true
        }
        close(outFD)
        guard wroteAll else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (failed staging probe binary)"
            )
        }

        // Scrubbed environment, no stdin, bounded 8 KiB output, timeout <= 15s.
        var env = ProcessInfo.processInfo.environment
        for key in DefaultActionBrokerExecutor.dangerousEnvKeys { env.removeValue(forKey: key) }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let timeout = TimeInterval(min(max(entry.timeoutSeconds ?? 8, 2), 15))
        guard let res = try? ProcessRunner.run(
            stagedPath, entry.arguments, environment: env, errorOutput: .capture, timeout: timeout, outputLimit: 8_192
        ), res.succeeded else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (probe timed out or exited non-zero)"
            )
        }

        let numericValue: Double?
        if let fieldPath = entry.jsonFieldPath, !fieldPath.isEmpty {
            let val = try? EventTriggerSecurity.extractJSONField(from: res.output, fieldPath: fieldPath)
            numericValue = (val as? NSNumber)?.doubleValue ?? (val as? String).flatMap(Double.init)
        } else {
            numericValue = res.text.split(whereSeparator: { $0.isWhitespace }).first.flatMap { Double($0) }
        }
        guard let value = numericValue else {
            return HardwareCheckResult(
                id: "probe-\(probeID)", kind: "probe", label: entry.label, state: .unavailable,
                detail: "Status unavailable (probe output was not numeric)"
            )
        }

        var passed = true
        if let minVal = entry.minValue, value < minVal { passed = false }
        if let maxVal = entry.maxValue, value > maxVal { passed = false }
        let unitSuffix = entry.unit.map { " \($0)" } ?? ""
        return HardwareCheckResult(
            id: "probe-\(probeID)",
            kind: "probe",
            label: entry.label,
            state: passed ? .pass : .blocked,
            detail: String(format: "%.1f%@", value, unitSuffix)
        )
    }

    static var protocolGuidance: String {
        """
        Hardware-aware resource leases (`cantrip lease gate set|status|clear`):
        - Attach declarative hardware telemetry gates (free RAM GiB, free disk GiB, pool usage %, GPU lock file, or locally configured hash-pinned `probeID`) to shared resources so heavy jobs auto-hold and alert before exhausting a shared host.
        - CLI: `cantrip lease gate set <resource> [--min-ram-gb N] [--min-disk-gb N] [--max-pool-pct N] [--disk-path PATH] [--gpu-lock-path PATH] [--probe-id ID] [--no-alert]`, `cantrip lease gate status [<resource>]`, `cantrip lease gate clear <resource>`.
        """
    }
}
