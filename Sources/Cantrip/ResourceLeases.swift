import Darwin
import Foundation

/// Memory pressure tier used for admission control on RAM-heavy leases (such as `build-slot`).
enum ResourceMemoryPressureLevel: String, Codable, Equatable, Sendable {
    case normal
    case warning
    case critical

    init(kernelPressureLevel level: Int) {
        switch level {
        case ...1: self = .normal
        case 2...3: self = .warning
        default: self = .critical
        }
    }

    var isElevated: Bool { self != .normal }
}

/// Snapshot of macOS RAM pressure and free/compressible headroom evaluated before admitting
/// memory-guarded resource leases.
struct ResourceMemoryStatus: Codable, Equatable, Sendable {
    let pressureLevel: ResourceMemoryPressureLevel
    let availableGB: Double
    let minFreeGB: Double
    let admitsBuildSlot: Bool

    static func evaluate(memory: SimulatorPool.Memory, minFreeGB: Double) -> ResourceMemoryStatus {
        let level = ResourceMemoryPressureLevel(kernelPressureLevel: memory.pressureLevel)
        let availableGB: Double
        if memory.availableBytes == .max {
            availableGB = 999.0
        } else {
            availableGB = max(0, Double(memory.availableBytes) / 1_073_741_824.0)
        }
        let rounded = (availableGB * 10).rounded() / 10
        let admits = !level.isElevated && (minFreeGB <= 0 || availableGB >= minFreeGB)
        return ResourceMemoryStatus(
            pressureLevel: level,
            availableGB: rounded,
            minFreeGB: minFreeGB,
            admitsBuildSlot: admits
        )
    }

    var json: [String: Any] {
        [
            "pressureLevel": pressureLevel.rawValue,
            "availableGB": availableGB,
            "minFreeGB": minFreeGB,
            "admitsBuildSlot": admitsBuildSlot,
        ]
    }
}

/// Configuration of a named shared resource (`capacity == 1` for exclusive resources like
/// `remote-gpu` or `shared-repo`; `capacity > 1` for counted-slot pools like `build-slot`).
struct ResourceDefinition: Codable, Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    var capacity: Int
    var defaultTTLSeconds: Int
    var requiresMemoryAdmission: Bool
    var minFreeMemoryGB: Double

    static let minimumTTLSeconds = 30
    static let maximumTTLSeconds = 12 * 3_600
    static let defaultTTL = 1_800
    static let maximumCapacity = 16
    static let defaultMinFreeMemoryGB = 3.0

    static let defaultBuildSlot = ResourceDefinition(
        name: "build-slot",
        capacity: 2,
        defaultTTLSeconds: 1_800,
        requiresMemoryAdmission: true,
        minFreeMemoryGB: defaultMinFreeMemoryGB
    )

    static func normalizedName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        guard let first = trimmed.unicodeScalars.first,
              CharacterSet.alphanumerics.contains(first) else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:-"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    var json: [String: Any] {
        [
            "name": name,
            "capacity": capacity,
            "defaultTTLSeconds": defaultTTLSeconds,
            "requiresMemoryAdmission": requiresMemoryAdmission,
            "minFreeMemoryGB": minFreeMemoryGB,
        ]
    }
}

/// Active lease on a shared host resource with bounded TTL and owner liveness metadata.
struct ResourceLease: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let resource: String
    var ownerLabel: String
    var ownerTabID: UUID?
    var ownerGoalID: UUID?
    var ownerMilestoneID: String?
    var ownerPID: Int32?
    let acquiredAt: Date
    var expiresAt: Date
    var ttlSeconds: Int

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "resource": resource,
            "ownerLabel": ownerLabel,
            "acquiredAt": acquiredAt.timeIntervalSince1970,
            "expiresAt": expiresAt.timeIntervalSince1970,
            "ttlSeconds": ttlSeconds,
        ]
        if let ownerTabID { obj["ownerTabID"] = ownerTabID.uuidString }
        if let ownerGoalID { obj["ownerGoalID"] = ownerGoalID.uuidString }
        if let ownerMilestoneID { obj["ownerMilestoneID"] = ownerMilestoneID }
        if let ownerPID { obj["ownerPID"] = Int(ownerPID) }
        return obj
    }
}

enum ResourceLeaseAdmissionResult: Equatable {
    case acquired(ResourceLease)
    case deniedCapacity(resource: String, capacity: Int, activeCount: Int, holders: [ResourceLease])
    case deniedMemoryPressure(resource: String, memory: ResourceMemoryStatus)
    case deniedHardwareGate(resource: String, evaluation: HardwareLeaseEvaluation)
    case invalid(String)
}

enum ResourceLeaseBatchResult: Equatable {
    case acquired([ResourceLease])
    case denied(ResourceLeaseAdmissionResult)
}

/// General-purpose shared resource lease manager with exclusive & counted-slot capacity,
/// TTL + owner PID/tab liveness reclamation, and macOS RAM-pressure admission control.
@MainActor
final class ResourceLeaseManager {
    static let shared = ResourceLeaseManager(
        fileURL: CantripPaths.cache("resource-leases.json")
    )

    static let maximumDefinitions = 64
    static let maximumActiveLeases = 128

    private struct PersistedState: Codable {
        var schemaVersion: Int = 2
        var definitions: [ResourceDefinition]
        var leases: [ResourceLease]
        var hardwareGates: [HardwareLeaseGate]?
    }

    private let fileURL: URL?
    private(set) var stateRevision = UUID()
    private let now: () -> Date
    private let memoryProvider: () -> SimulatorPool.Memory
    private let pidAlive: (Int32) -> Bool
    var tabAlive: ((UUID) -> Bool)?
    var diskStatsProvider: HardwareLeaseEvaluator.DiskStatsProvider = HardwareLeaseEvaluator.defaultDiskStats
    var gpuLockChecker: HardwareLeaseEvaluator.GPULockChecker = HardwareLeaseEvaluator.defaultGPULockHolder
    var probeConfigProvider: () -> HardwareProbeConfigFile = { HardwareProbeConfigFile.load() }
    var onHardwareHoldAlert: ((String, HardwareLeaseEvaluation) -> Void)?

    private(set) var definitions: [String: ResourceDefinition] = [:]
    private(set) var leases: [ResourceLease] = []
    private(set) var hardwareGates: [String: HardwareLeaseGate] = [:]

    init(
        fileURL: URL? = nil,
        now: @escaping () -> Date = Date.init,
        memoryProvider: @escaping () -> SimulatorPool.Memory = SimulatorPool.Memory.current,
        pidAlive: @escaping (Int32) -> Bool = ResourceLeaseManager.defaultPIDAlive,
        tabAlive: ((UUID) -> Bool)? = nil
    ) {
        self.fileURL = fileURL
        self.now = now
        self.memoryProvider = memoryProvider
        self.pidAlive = pidAlive
        self.tabAlive = tabAlive
        definitions[ResourceDefinition.defaultBuildSlot.name] = .defaultBuildSlot
        load()
    }

    nonisolated static func defaultPIDAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    func memoryStatus(minFreeGB: Double = ResourceDefinition.defaultMinFreeMemoryGB) -> ResourceMemoryStatus {
        ResourceMemoryStatus.evaluate(memory: memoryProvider(), minFreeGB: minFreeGB)
    }

    func registerDefinition(_ definition: ResourceDefinition) throws {
        guard let name = ResourceDefinition.normalizedName(definition.name) else {
            throw CantripHomeError(400, "Invalid resource name. Use lowercase letters, digits, dots, colons, underscores, or hyphens.")
        }
        let clamped = ResourceDefinition(
            name: name,
            capacity: min(max(definition.capacity, 1), ResourceDefinition.maximumCapacity),
            defaultTTLSeconds: min(max(definition.defaultTTLSeconds, ResourceDefinition.minimumTTLSeconds),
                                   ResourceDefinition.maximumTTLSeconds),
            requiresMemoryAdmission: definition.requiresMemoryAdmission,
            minFreeMemoryGB: max(0, definition.minFreeMemoryGB)
        )
        definitions[name] = clamped
        persist()
    }

    /// Reclaims leases whose TTL expired, whose owning process exited, or whose owning tab closed.
    @discardableResult
    func reapExpiredAndDead() -> Int {
        let current = now()
        let before = leases.count
        leases.removeAll { lease in
            if lease.expiresAt <= current { return true }
            if let pid = lease.ownerPID, !pidAlive(pid) { return true }
            if let tabID = lease.ownerTabID, let tabAlive, !tabAlive(tabID) { return true }
            return false
        }
        let removed = before - leases.count
        if removed > 0 {
            persist()
        }
        return removed
    }

    func acquire(
        resource rawName: String,
        ownerLabel: String,
        capacity: Int? = nil,
        ttlSeconds: Int? = nil,
        ownerTabID: UUID? = nil,
        ownerGoalID: UUID? = nil,
        ownerMilestoneID: String? = nil,
        ownerPID: Int32? = nil,
        requiresMemoryAdmission: Bool? = nil,
        minFreeMemoryGB: Double? = nil
    ) -> ResourceLeaseAdmissionResult {
        reapExpiredAndDead()
        guard let name = ResourceDefinition.normalizedName(rawName) else {
            return .invalid("Invalid resource name '\(rawName)'. Use letters, digits, dots, colons, underscores, or hyphens.")
        }
        let cleanOwner = ownerLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOwner.isEmpty, cleanOwner.count <= 160 else {
            return .invalid("ownerLabel must be between 1 and 160 characters.")
        }

        guard leases.count < Self.maximumActiveLeases else {
            return .invalid("Maximum active lease limit (\(Self.maximumActiveLeases)) reached.")
        }
        if let ownerPID, ownerPID <= 1 {
            return .invalid("ownerPID must be a valid process ID (> 1).")
        }

        // Preserve existing registered resource definitions so callers cannot disable RAM-pressure
        // admission or widen exclusive capacity on an active/built-in resource via acquire().
        let def: ResourceDefinition
        if let existing = definitions[name] {
            def = existing
        } else {
            guard definitions.count < Self.maximumDefinitions else {
                return .invalid("Maximum registered resource limit (\(Self.maximumDefinitions)) reached.")
            }
            def = ResourceDefinition(
                name: name,
                capacity: min(max(capacity ?? 1, 1), ResourceDefinition.maximumCapacity),
                defaultTTLSeconds: ResourceDefinition.defaultTTL,
                requiresMemoryAdmission: requiresMemoryAdmission ?? false,
                minFreeMemoryGB: max(0, minFreeMemoryGB ?? ResourceDefinition.defaultMinFreeMemoryGB)
            )
            definitions[name] = def
        }

        // Re-entrant renewal when the exact same goal + milestone already holds this resource.
        if let ownerGoalID, let ownerMilestoneID,
           let existingIdx = leases.firstIndex(where: {
               $0.resource == name && $0.ownerGoalID == ownerGoalID && $0.ownerMilestoneID == ownerMilestoneID
           }) {
            let effectiveTTL = min(max(ttlSeconds ?? def.defaultTTLSeconds, ResourceDefinition.minimumTTLSeconds),
                                   ResourceDefinition.maximumTTLSeconds)
            let current = now()
            leases[existingIdx].expiresAt = current.addingTimeInterval(TimeInterval(effectiveTTL))
            leases[existingIdx].ttlSeconds = effectiveTTL
            persist()
            return .acquired(leases[existingIdx])
        }

        if def.requiresMemoryAdmission {
            let mem = memoryStatus(minFreeGB: def.minFreeMemoryGB)
            if !mem.admitsBuildSlot {
                return .deniedMemoryPressure(resource: name, memory: mem)
            }
        }
        if let gate = hardwareGates[name] {
            let eval = evaluateHardwareGate(gate)
            if !eval.admits {
                if gate.alertOnHold {
                    Log.write("lease: hardware gate held '\(name)': \(eval.dominantStatus)")
                    onHardwareHoldAlert?(name, eval)
                }
                return .deniedHardwareGate(resource: name, evaluation: eval)
            }
        }

        let holders = leases.filter { $0.resource == name }
        if holders.count >= def.capacity {
            return .deniedCapacity(resource: name, capacity: def.capacity, activeCount: holders.count, holders: holders)
        }

        let effectiveTTL = min(max(ttlSeconds ?? def.defaultTTLSeconds, ResourceDefinition.minimumTTLSeconds),
                               ResourceDefinition.maximumTTLSeconds)
        let current = now()
        let lease = ResourceLease(
            id: UUID(),
            resource: name,
            ownerLabel: cleanOwner,
            ownerTabID: ownerTabID,
            ownerGoalID: ownerGoalID,
            ownerMilestoneID: ownerMilestoneID,
            ownerPID: ownerPID,
            acquiredAt: current,
            expiresAt: current.addingTimeInterval(TimeInterval(effectiveTTL)),
            ttlSeconds: effectiveTTL
        )
        leases.append(lease)
        persist()
        return .acquired(lease)
    }

    /// Atomically acquires a list of required resources for a Goal milestone; rolls back every
    /// newly acquired lease if any resource is unavailable or rejected by RAM-pressure admission.
    func acquireAll(
        resources: [String],
        ownerLabel: String,
        ownerGoalID: UUID,
        ownerMilestoneID: String,
        ownerTabID: UUID? = nil,
        ttlSeconds: Int? = nil
    ) -> ResourceLeaseBatchResult {
        var unique: [String] = []
        for raw in resources {
            guard let name = ResourceDefinition.normalizedName(raw) else {
                return .denied(.invalid("Invalid required lease '\(raw)'."))
            }
            if !unique.contains(name) { unique.append(name) }
        }
        var acquired: [ResourceLease] = []
        var newlyCreatedIDs: [UUID] = []
        let preExisting = Set(leases.map(\.id))

        for name in unique {
            switch acquire(
                resource: name,
                ownerLabel: ownerLabel,
                ttlSeconds: ttlSeconds,
                ownerTabID: ownerTabID,
                ownerGoalID: ownerGoalID,
                ownerMilestoneID: ownerMilestoneID
            ) {
            case .acquired(let lease):
                acquired.append(lease)
                if !preExisting.contains(lease.id) {
                    newlyCreatedIDs.append(lease.id)
                }
            case let denied:
                for id in newlyCreatedIDs {
                    _ = release(id: id)
                }
                return .denied(denied)
            }
        }
        return .acquired(acquired)
    }

    @discardableResult
    func renew(id: UUID, ttlSeconds: Int? = nil) -> ResourceLease? {
        reapExpiredAndDead()
        guard let index = leases.firstIndex(where: { $0.id == id }) else { return nil }
        let def = definitions[leases[index].resource]
        let requested = ttlSeconds ?? leases[index].ttlSeconds
        let effective = min(max(requested, ResourceDefinition.minimumTTLSeconds),
                            ResourceDefinition.maximumTTLSeconds)
        leases[index].ttlSeconds = effective
        leases[index].expiresAt = now().addingTimeInterval(TimeInterval(effective))
        if let def, leases[index].ttlSeconds > def.defaultTTLSeconds {
            // Valid explicit extension within global max TTL.
        }
        persist()
        return leases[index]
    }

    @discardableResult
    func release(id: UUID) -> ResourceLease? {
        reapExpiredAndDead()
        guard let index = leases.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = leases.remove(at: index)
        persist()
        return removed
    }

    @discardableResult
    func releaseByResource(_ rawName: String, ownerTabID: UUID? = nil, all: Bool = false) -> [ResourceLease] {
        reapExpiredAndDead()
        guard let name = ResourceDefinition.normalizedName(rawName) else { return [] }
        var removed: [ResourceLease] = []
        leases.removeAll { lease in
            guard lease.resource == name else { return false }
            if !all, let ownerTabID, lease.ownerTabID != ownerTabID { return false }
            removed.append(lease)
            return true
        }
        if !removed.isEmpty { persist() }
        return removed
    }

    @discardableResult
    func releaseAll(forGoalID goalID: UUID, milestoneID: String? = nil) -> Int {
        let before = leases.count
        leases.removeAll { lease in
            guard lease.ownerGoalID == goalID else { return false }
            if let milestoneID { return lease.ownerMilestoneID == milestoneID }
            return true
        }
        let removed = before - leases.count
        if removed > 0 { persist() }
        return removed
    }

    @discardableResult
    func releaseAll(forTabID tabID: UUID) -> Int {
        let before = leases.count
        leases.removeAll { $0.ownerTabID == tabID }
        let removed = before - leases.count
        if removed > 0 { persist() }
        return removed
    }

    func activeLeases(forResource rawName: String? = nil) -> [ResourceLease] {
        reapExpiredAndDead()
        guard let rawName else {
            return leases.sorted { $0.acquiredAt < $1.acquiredAt }
        }
        guard let name = ResourceDefinition.normalizedName(rawName) else { return [] }
        return leases.filter { $0.resource == name }.sorted { $0.acquiredAt < $1.acquiredAt }
    }

    func allDefinitions() -> [ResourceDefinition] {
        definitions.values.sorted { $0.name < $1.name }
    }

    func setHardwareGate(_ gate: HardwareLeaseGate) throws {
        guard let name = ResourceDefinition.normalizedName(gate.resource) else {
            throw CantripHomeError(400, "Invalid resource name '\(gate.resource)'.")
        }
        var copy = gate
        copy.resource = name
        hardwareGates[name] = copy
        persist()
    }

    func clearHardwareGate(resource rawName: String) {
        guard let name = ResourceDefinition.normalizedName(rawName) else { return }
        if hardwareGates.removeValue(forKey: name) != nil {
            persist()
        }
    }

    func evaluateHardwareGate(_ gate: HardwareLeaseGate) -> HardwareLeaseEvaluation {
        HardwareLeaseEvaluator.evaluate(
            gate: gate,
            memory: memoryProvider(),
            diskProvider: diskStatsProvider,
            gpuLockChecker: gpuLockChecker,
            probeConfig: probeConfigProvider(),
            now: now()
        )
    }

    func hardwareGateEvaluations() -> [HardwareLeaseEvaluation] {
        hardwareGates.keys.sorted().compactMap { hardwareGates[$0] }.map { evaluateHardwareGate($0) }
    }

    func snapshotPayload() -> [String: Any] {
        reapExpiredAndDead()
        let leaseJSON = activeLeases().map(\.json)
        let defJSON = allDefinitions().map(\.json)
        let mem = memoryStatus()
        let gateEvals = hardwareGateEvaluations().map(\.json)
        var payload: [String: Any] = [
            "leases": leaseJSON,
            "definitions": defJSON,
            "memory": mem.json,
        ]
        if !gateEvals.isEmpty {
            payload["hardwareGates"] = gateEvals
        }
        let revisionData = (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])) ?? Data()
        let rev = String(format: "%08x", revisionData.reduce(into: UInt32(2_166_136_261)) {
            $0 = ($0 ^ UInt32($1)) &* 16_777_619
        })
        var full = payload
        full["revision"] = rev
        return full
    }

    /// Handles `cantrip lease ...` requests routed from `HostControl`.
    func handleCLI(_ request: [String: Any]) -> [String: Any] {
        let action = (request["action"] as? String ?? "list").lowercased()
        switch action {
        case "list":
            return snapshotPayload()
        case "status":
            reapExpiredAndDead()
            if let raw = request["resource"] as? String, !raw.isEmpty {
                guard let name = ResourceDefinition.normalizedName(raw) else {
                    return ["error": "Invalid resource name '\(raw)'."]
                }
                let def = definitions[name]
                let holders = activeLeases(forResource: name)
                let mem = memoryStatus(minFreeGB: def?.minFreeMemoryGB ?? ResourceDefinition.defaultMinFreeMemoryGB)
                var result: [String: Any] = [
                    "resource": name,
                    "capacity": def?.capacity ?? 1,
                    "activeCount": holders.count,
                    "availableSlots": max(0, (def?.capacity ?? 1) - holders.count),
                    "requiresMemoryAdmission": def?.requiresMemoryAdmission ?? false,
                    "leases": holders.map(\.json),
                    "memory": mem.json,
                ]
                var hwAdmits = true
                if let gate = hardwareGates[name] {
                    let eval = evaluateHardwareGate(gate)
                    result["hardwareGate"] = eval.json
                    hwAdmits = eval.admits
                }
                result["admitsNow"] = holders.count < (def?.capacity ?? 1)
                    && (!(def?.requiresMemoryAdmission ?? false) || mem.admitsBuildSlot)
                    && hwAdmits
                return result
            }
            return snapshotPayload()
        case "gate-set":
            guard let raw = request["resource"] as? String,
                  let name = ResourceDefinition.normalizedName(raw) else {
                return ["ok": false, "error": "Provide a valid resource name for `cantrip lease gate set`."]
            }
            let gate = HardwareLeaseGate(
                resource: name,
                minFreeRAMGB: (request["minFreeRAMGB"] as? Double) ?? (request["minFreeRAMGB"] as? Int).map(Double.init),
                minFreeDiskGB: (request["minFreeDiskGB"] as? Double) ?? (request["minFreeDiskGB"] as? Int).map(Double.init),
                maxPoolUsagePct: (request["maxPoolUsagePct"] as? Double) ?? (request["maxPoolUsagePct"] as? Int).map(Double.init),
                diskPath: request["diskPath"] as? String,
                gpuLockPath: request["gpuLockPath"] as? String,
                probeID: request["probeID"] as? String,
                alertOnHold: (request["alertOnHold"] as? Bool) ?? true
            )
            do {
                try setHardwareGate(gate)
                return ["ok": true, "gate": gate.json, "evaluation": evaluateHardwareGate(gate).json]
            } catch {
                return ["ok": false, "error": error.localizedDescription]
            }
        case "gate-clear":
            guard let raw = request["resource"] as? String else {
                return ["ok": false, "error": "Provide a resource name."]
            }
            clearHardwareGate(resource: raw)
            return ["ok": true, "cleared": raw]
        case "gate-status":
            if let raw = request["resource"] as? String, let name = ResourceDefinition.normalizedName(raw),
               let gate = hardwareGates[name] {
                return ["ok": true, "gate": gate.json, "evaluation": evaluateHardwareGate(gate).json]
            }
            return ["ok": true, "hardwareGates": hardwareGateEvaluations().map(\.json)]
        case "acquire":
            guard let resource = request["resource"] as? String else {
                return ["error": "Provide a resource name to acquire."]
            }
            let owner = (request["owner"] as? String)
                ?? (request["ownerLabel"] as? String)
                ?? ((request["pid"] as? Int).map { "CLI pid \($0)" } ?? "CLI")
            let tabID = (request["tabID"] as? String).flatMap(UUID.init(uuidString:))
            let goalID = (request["goalID"] as? String).flatMap(UUID.init(uuidString:))
            let milestoneID = request["milestoneID"] as? String
            let pid: Int32?
            if let rawPID = request["pid"] as? Int {
                guard let exact = Int32(exactly: rawPID), exact > 1 else {
                    return ["ok": false, "reason": "invalid", "error": "pid must be a valid positive 32-bit process ID (> 1)."]
                }
                pid = exact
            } else {
                pid = nil
            }
            let capacity = request["capacity"] as? Int
            let ttl = request["ttl"] as? Int
            let memGuarded = request["memoryGuarded"] as? Bool
            let minFreeGB = (request["minFreeGB"] as? Double)
                ?? (request["minFreeGB"] as? Int).map(Double.init)

            switch acquire(
                resource: resource,
                ownerLabel: owner,
                capacity: capacity,
                ttlSeconds: ttl,
                ownerTabID: tabID,
                ownerGoalID: goalID,
                ownerMilestoneID: milestoneID,
                ownerPID: pid,
                requiresMemoryAdmission: memGuarded,
                minFreeMemoryGB: minFreeGB
            ) {
            case .acquired(let lease):
                return ["ok": true, "lease": lease.json, "memory": memoryStatus().json]
            case .deniedCapacity(let name, let cap, let active, let holders):
                return [
                    "ok": false,
                    "reason": "capacity",
                    "error": "Resource '\(name)' is at capacity (\(active)/\(cap)).",
                    "holders": holders.map(\.json),
                ]
            case .deniedMemoryPressure(let name, let mem):
                return [
                    "ok": false,
                    "reason": "memory_pressure",
                    "error": "Memory pressure (\(mem.pressureLevel.rawValue), \(mem.availableGB) GB free < \(mem.minFreeGB) GB) blocked '\(name)'.",
                    "memory": mem.json,
                ]
            case .deniedHardwareGate(let name, let eval):
                return [
                    "ok": false,
                    "reason": "hardware_gate",
                    "error": "Hardware gate (\(eval.dominantStatus)) deferred '\(name)'.",
                    "hardwareGate": eval.json,
                ]
            case .invalid(let msg):
                return ["ok": false, "reason": "invalid", "error": msg]
            }
        case "release":
            if let rawID = request["id"] as? String, let uuid = UUID(uuidString: rawID) {
                guard let released = release(id: uuid) else {
                    return ["error": "No active lease with id \(rawID)."]
                }
                return ["ok": true, "released": released.json]
            }
            if let resource = request["resource"] as? String, !resource.isEmpty {
                let tabID = (request["tabID"] as? String).flatMap(UUID.init(uuidString:))
                let all = request["all"] as? Bool ?? (tabID == nil)
                let released = releaseByResource(resource, ownerTabID: tabID, all: all)
                return ["ok": true, "releasedCount": released.count, "released": released.map(\.json)]
            }
            if let tabRaw = request["tabID"] as? String, let tabID = UUID(uuidString: tabRaw) {
                let count = releaseAll(forTabID: tabID)
                return ["ok": true, "releasedCount": count]
            }
            return ["error": "Provide a lease UUID, resource name, or --tab ID to release."]
        case "renew":
            guard let rawID = request["id"] as? String, let uuid = UUID(uuidString: rawID) else {
                return ["error": "Provide a lease UUID to renew."]
            }
            let ttl = request["ttl"] as? Int
            guard let renewed = renew(id: uuid, ttlSeconds: ttl) else {
                return ["error": "No active lease with id \(rawID)."]
            }
            return ["ok": true, "lease": renewed.json]
        default:
            return ["error": "Unknown lease action '\(action)'."]
        }
    }

    private func load() {
        guard let fileURL else { return }
        do {
            guard let saved = try PrivateFile.read(PersistedState.self, from: fileURL) else { return }
            for def in saved.definitions {
                if let name = ResourceDefinition.normalizedName(def.name) {
                    definitions[name] = def
                }
            }
            for gate in saved.hardwareGates ?? [] {
                if let name = ResourceDefinition.normalizedName(gate.resource) {
                    var copy = gate
                    copy.resource = name
                    hardwareGates[name] = copy
                }
            }
            leases = saved.leases
            _ = reapExpiredAndDead()
        } catch {
            Log.write("resource-leases: could not read state: \(error.localizedDescription)")
        }
    }

    private func persist() {
        stateRevision = UUID()
        NotificationCenter.default.post(name: .cantripHomeSectionsDidChange, object: nil)
        guard let fileURL else { return }
        let state = PersistedState(
            definitions: allDefinitions(),
            leases: leases,
            hardwareGates: hardwareGates.keys.sorted().compactMap { hardwareGates[$0] }
        )
        do {
            try PrivateFile.write(state, to: fileURL)
        } catch {
            Log.write("resource-leases: could not write state: \(error.localizedDescription)")
        }
    }
}
