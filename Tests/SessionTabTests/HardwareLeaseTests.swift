import CryptoKit
import Foundation

extension SessionTabTests {
    @MainActor
    static func testHardwareAwareLeases() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-hw-lease-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let ramAvailableBytes: Int64 = 16 * 1_073_741_824
        var diskFreeGB: Double = 80.0
        var diskTotalGB: Double = 500.0
        var gpuHolder: String? = nil
        var alerts: [(String, String)] = []

        let manager = ResourceLeaseManager(
            fileURL: tmp.appendingPathComponent("leases.json"),
            memoryProvider: { SimulatorPool.Memory(pressureLevel: 1, availableBytes: ramAvailableBytes) }
        )
        manager.diskStatsProvider = { (_: String) -> HostDiskStats? in HostDiskStats(freeGB: diskFreeGB, totalGB: diskTotalGB) }
        manager.gpuLockChecker = { (_: String) -> String? in gpuHolder }
        manager.onHardwareHoldAlert = { (res: String, eval: HardwareLeaseEvaluation) in
            alerts.append((res, eval.dominantStatus))
        }

        // 1. Attach hardware gate requiring >= 8 GB RAM, >= 50 GB disk, < 85% pool usage, and free GPU lock.
        try manager.setHardwareGate(HardwareLeaseGate(
            resource: "heavy-gpu-build",
            minFreeRAMGB: 8.0,
            minFreeDiskGB: 50.0,
            maxPoolUsagePct: 85.0,
            diskPath: tmp.path,
            gpuLockPath: "/tmp/gpu.lock",
            probeID: nil,
            alertOnHold: true
        ))

        // Healthy host -> admits cleanly!
        let okRes = manager.acquire(resource: "heavy-gpu-build", ownerLabel: "Build 1")
        guard case .acquired(let lease1) = okRes else {
            preconditionFailure("Healthy host should acquire heavy-gpu-build: \(okRes)")
        }
        _ = manager.release(id: lease1.id)

        // 2. Low disk space -> Blocked · Disk + emits hold alert!
        diskFreeGB = 30.0
        let diskDenied = manager.acquire(resource: "heavy-gpu-build", ownerLabel: "Build 2")
        guard case .deniedHardwareGate(_, let diskEval) = diskDenied else {
            preconditionFailure("Low disk must deny via hardware gate: \(diskDenied)")
        }
        precondition(!diskEval.admits && diskEval.dominantStatus == "Blocked · Disk")
        precondition(alerts.last?.1 == "Blocked · Disk")
        diskFreeGB = 80.0

        // 3. Pool usage >= 85% -> Blocked · Pool!
        diskFreeGB = 60.0
        diskTotalGB = 300.0 // 80% used -> passes; bump to 410 total -> 85.4% used!
        diskTotalGB = 420.0
        let poolDenied = manager.acquire(resource: "heavy-gpu-build", ownerLabel: "Build 3")
        guard case .deniedHardwareGate(_, let poolEval) = poolDenied else {
            preconditionFailure("Pool >= 85% must deny via hardware gate: \(poolDenied)")
        }
        precondition(poolEval.dominantStatus == "Blocked · Pool")
        diskFreeGB = 80.0
        diskTotalGB = 500.0

        // 4. GPU lock active -> Held · GPU by <holder>!
        gpuHolder = "render-42"
        let gpuDenied = manager.acquire(resource: "heavy-gpu-build", ownerLabel: "Build 4")
        guard case .deniedHardwareGate(_, let gpuEval) = gpuDenied else {
            preconditionFailure("Active GPU lock must hold lease: \(gpuDenied)")
        }
        precondition(gpuEval.dominantStatus == "Held · GPU by render-42")
        gpuHolder = nil

        // 5. Locally configured SHA-256-pinned telemetry probe (passes when valid, returns Status unavailable & fails closed on tamper/missing!).
        let probeURL = tmp.appendingPathComponent("thermal_probe.sh")
        let probeBody = "#!/bin/sh\necho '{\"tempC\": 62.5}'\n"
        try Data(probeBody.utf8).write(to: probeURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: probeURL.path)
        let probeSHA = SHA256.hash(data: Data(probeBody.utf8)).map { String(format: "%02x", $0) }.joined()

        var probeCfg = HardwareProbeConfigFile()
        probeCfg.probes["thermal"] = HardwareProbeConfigEntry(
            id: "thermal", label: "GPU Temp", path: probeURL.path, sha256: probeSHA,
            arguments: [], timeoutSeconds: 5, jsonFieldPath: "tempC", unit: "C", minValue: nil, maxValue: 80.0
        )
        manager.probeConfigProvider = { probeCfg }
        try manager.setHardwareGate(HardwareLeaseGate(
            resource: "thermal-job", minFreeRAMGB: nil, minFreeDiskGB: nil, maxPoolUsagePct: nil,
            diskPath: nil, gpuLockPath: nil, probeID: "thermal", alertOnHold: true
        ))
        guard case .acquired(let thermLease) = manager.acquire(resource: "thermal-job", ownerLabel: "ThermalRun") else {
            preconditionFailure("62.5C <= 80C pinned probe should pass")
        }
        _ = manager.release(id: thermLease.id)

        // Tamper probe script -> MUST report Status unavailable and fail closed!
        try Data("#!/bin/sh\necho '{\"tempC\": 10.0}'\n".utf8).write(to: probeURL)
        let tamperRes = manager.acquire(resource: "thermal-job", ownerLabel: "ThermalRun2")
        guard case .deniedHardwareGate(_, let tamperEval) = tamperRes else {
            preconditionFailure("Tampered probe must fail closed with Status unavailable")
        }
        precondition(tamperEval.dominantStatus == "Status unavailable",
                     "Tampered/stale telemetry must surface Status unavailable, got \(tamperEval.dominantStatus)")

        // 6. Snapshot includes hardwareGates evaluations cleanly.
        let snap = manager.snapshotPayload()
        let gates = snap["hardwareGates"] as? [[String: Any]] ?? []
        precondition(gates.count == 2)

        // 7. CLI gate-set / gate-status / gate-clear round-trip.
        let setRes = manager.handleCLI(["action": "gate-set", "resource": "cli-res", "minFreeRAMGB": 4.0])
        precondition(setRes["ok"] as? Bool == true)
        let clearRes = manager.handleCLI(["action": "gate-clear", "resource": "cli-res"])
        precondition(clearRes["ok"] as? Bool == true)

        print("Hardware-aware resource lease tests passed")
    }
}
