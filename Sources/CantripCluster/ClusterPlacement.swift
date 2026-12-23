import Foundation

// Placement reads the registry (design section 7.2). Mirrors placement.ts, including the
// mulberry32 generator, so the randomised property and the shared corpus agree byte for byte.

public enum DeviceState: String, Codable, Sendable {
    case joining, canary, ready, cordoned, draining, drained, offline, removed
}

public enum SigninState: String, Codable, Sendable {
    case verified
    case signedOut = "signed-out"
    case expired
    case unknown
}

public struct PlacementDevice: Codable, Equatable, Sendable {
    public var id: String
    public var tier: DeviceTier
    public var state: DeviceState
    public var roles: [ClusterRole]
    public var capabilities: [String]
    public var signins: [String: SigninState]
    public var freeRamGB: Double
    public var totalRamGB: Double
    public var slotsFree: Int
    public var slotsTotal: Int
}

public struct WorkUnit: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case session, job, service }
    public var kind: Kind
    public var requires: [String]
    public var backend: String?
    public var minFreeRamGB: Double?
    /// Devices that already have its project: worth a tenth of the scale, so a much freer device still wins.
    public var near: [String]?
    public init(kind: Kind, requires: [String], backend: String? = nil, minFreeRamGB: Double? = nil, near: [String]? = nil) {
        self.kind = kind
        self.requires = requires
        self.backend = backend
        self.minFreeRamGB = minFreeRamGB
        self.near = near
    }
}

public enum ClusterPlacement {
    public static func ineligibility(_ d: PlacementDevice, _ work: WorkUnit, exclusive: Set<String> = []) -> String? {
        if d.state != .ready { return "state \(d.state.rawValue)" }
        if exclusive.contains(d.id) { return "exclusive lease held" }
        let role: ClusterRole = work.kind == .session ? .runner : work.kind == .service ? .service : .executor
        if !d.roles.contains(role) { return "no \(role.rawValue) role" }
        if work.kind == .session && d.tier == .linuxMember { return "Linux members take no AI sessions" }
        for need in work.requires {
            if ClusterCapabilities.isForbidden(need, for: d.tier) { return "\(need) never runs on a Linux member" }
            if !d.capabilities.contains(need) { return "missing \(need)" }
        }
        if work.kind == .session {
            guard let backend = work.backend else { return "session names no backend" }
            if d.signins[backend] != .verified { return "\(backend) sign-in not verified on this device" }
        }
        if (work.minFreeRamGB ?? 0) > d.freeRamGB { return "not enough free memory" }
        // A service waits for callers; it takes no build or session slot.
        if work.kind != .service, d.slotsFree <= 0 { return "no free slot" }
        return nil
    }

    static func score(_ d: PlacementDevice, _ work: WorkUnit) -> Int {
        let ram = d.totalRamGB > 0 ? d.freeRamGB / d.totalRamGB : 0
        let slots = d.slotsTotal > 0 ? Double(d.slotsFree) / Double(d.slotsTotal) : 0
        // Math.round in JavaScript rounds half up.
        return Int((ram * 0.5 + slots * 0.5) * 1_000_000 + 0.5) + (work.near?.contains(d.id) == true ? 100_000 : 0)
    }

    public static func place(_ devices: [PlacementDevice], _ work: WorkUnit, exclusive: Set<String> = []) -> String? {
        let candidates = devices.filter { ineligibility($0, work, exclusive: exclusive) == nil }
        return candidates.sorted { a, b in
            let sa = score(a, work), sb = score(b, work)
            if sa != sb { return sa > sb }
            return a.id.utf8.lexicographicallyPrecedes(b.id.utf8)
        }.first?.id
    }
}

/// mulberry32, identical to placement.ts.
public struct Mulberry32 {
    var a: UInt32
    public init(seed: UInt32) { a = seed }
    public mutating func next() -> Double {
        a = a &+ 0x6D2B_79F5
        var t = a
        t = (t ^ (t >> 15)) &* (t | 1)
        t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
        return Double(t ^ (t >> 14)) / 4_294_967_296
    }
}
