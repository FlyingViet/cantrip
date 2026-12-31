import Foundation

/// Whether a device still reports to its coordinator. Members report every 2 seconds, so the kernel's last-seen time
/// says when one stopped; its stored state and probe stay as they were. Windows: `reporting.ts`. Both hosts: `reporting.json`.
public enum ClusterReporting {
    public static let silentAfterMs: Int64 = 60_000
    /// A member saves when its coordinator last answered once a minute.
    public static let coordinatorSilentAfterMs: Int64 = 180_000
    public static let notReporting = "not-reporting"

    /// The coordinator keeps the records and reports to nobody.
    public static func reports(_ d: DeviceRecord, coordinator: String?, now: Int64) -> Bool { reports(d.id, d.lastSeen, coordinator: coordinator, now: now) }
    static func reports(_ id: String, _ lastSeen: Int64, coordinator: String?, now: Int64) -> Bool { id == coordinator || now - lastSeen <= silentAfterMs }

    /// The state to show. A device the owner cordoned or drained keeps that state; whether it reports is shown next to it.
    public static func state(_ d: DeviceRecord, coordinator: String?, now: Int64) -> String {
        !reports(d, coordinator: coordinator, now: now) && (d.state == .ready || d.state == .canary) ? notReporting : d.state.rawValue
    }

    /// What `cantrip cluster status --json` adds per device.
    public static func fields(_ d: DeviceRecord, coordinator: String?, now: Int64) -> [String: Any] {
        ["state": state(d, coordinator: coordinator, now: now), "reporting": reports(d, coordinator: coordinator, now: now), "lastReportAt": d.lastSeen, "lastReport": iso(d.lastSeen)]
    }

    static func iso(_ ms: Int64) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// "2026-01-02 03:04 (5 min ago)", in the reader's time zone.
    public static func lastReport(_ d: DeviceRecord, coordinator: String?, now: Int64, zone: TimeZone = .current) -> String {
        d.id == coordinator ? "coordinator" : time(d.lastSeen, now: now, zone: zone)
    }

    /// What a member says about its coordinator, once it hasn't answered for a while.
    public static func coordinatorIsSilent(lastHeartbeat: Int64, now: Int64) -> Bool { lastHeartbeat > 0 && now - lastHeartbeat > coordinatorSilentAfterMs }

    public static func time(_ at: Int64, now: Int64, zone: TimeZone = .current) -> String {
        let f = DateFormatter()
        (f.locale, f.timeZone, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), zone, "yyyy-MM-dd HH:mm")
        return "\(f.string(from: Date(timeIntervalSince1970: Double(at) / 1000))) (\(ClusterDevicesPage.ago(now - at)))"
    }
}

/// Tells the owner once when a device stops reporting. The coordinator keeps what it has told in the kernel, so
/// neither its own restart nor a takeover tells it again. Windows: `reporting.ts`. Both hosts: `reporting.json`.
public struct ClusterOutages: Codable, Equatable, Sendable {
    /// Why a device said it would be quiet.
    public enum Away: String, Codable, Sendable { case restart, sleep }
    public struct Leave: Codable, Equatable, Sendable {
        public var kind: Away
        public var at: Int64
    }

    /// A restart by hand or a short network gap is over by then.
    public static let alertAfterMs: Int64 = 5 * 60_000
    /// Cantrip restarting or updating itself. One that still isn't back is an outage.
    public static let restartMs: Int64 = 15 * 60_000
    /// Requests that were under way still arrive after a device said it goes.
    static let leavingMs: Int64 = 60_000

    /// Device → when the owner was told.
    public var told: [String: Int64] = [:]
    public var away: [String: Leave] = [:]

    public init() {}

    /// The devices to tell the owner about now. `since`: when this coordinator began to listen without a break.
    public mutating func check(_ devices: [DeviceRecord], coordinator: String?, upgrading: String? = nil, since: Int64, now: Int64) -> [DeviceRecord] {
        let known = Set(devices.map(\.id))
        told = told.filter { known.contains($0.key) }
        away = away.filter { known.contains($0.key) }
        if let upgrading, known.contains(upgrading), now - (away[upgrading]?.at ?? 0) > Self.leavingMs { away[upgrading] = Leave(kind: .restart, at: now) }
        return devices.filter { d in
            if let at = told[d.id], d.lastSeen > at { told[d.id] = nil }
            if let leave = away[d.id], d.lastSeen > leave.at + Self.leavingMs { away[d.id] = nil }
            guard d.id != coordinator, told[d.id] == nil, [.ready, .canary, .cordoned].contains(d.state), away[d.id]?.kind != .sleep else { return false }
            guard now - max(d.lastSeen, since) >= (away[d.id] == nil ? Self.alertAfterMs : Self.restartMs) else { return false }
            told[d.id] = now
            return true
        }
    }

    public static func title(_ devices: [DeviceRecord]) -> String {
        devices.count == 1 ? "\(devices[0].name) stopped reporting" : "\(devices.count) devices stopped reporting"
    }

    public static func text(_ devices: [DeviceRecord], now: Int64, zone: TimeZone = .current) -> String {
        let when = devices.map { d in (devices.count == 1 ? "Last report: " : "\(d.name): last report ") + ClusterReporting.time(d.lastSeen, now: now, zone: zone) + "." }
        return (when + ["Check that \(devices.count == 1 ? "it is" : "they are") on and that Cantrip is running there."]).joined(separator: " ")
    }
}

/// When the coordinator began to listen. A Mac that slept heard nobody, so it starts again from there.
public struct ClusterListening: Sendable {
    public static let everyMs: Int64 = 30_000
    public private(set) var since: Int64
    private var last: Int64

    public init(now: Int64) { (since, last) = (now, now) }

    public mutating func tick(now: Int64) {
        if now - last > 3 * Self.everyMs || now < last { since = now }
        last = now
    }
}

extension ClusterKernel {
    public internal(set) var outages: ClusterOutages {
        get { meta("outages").flatMap { Self.decode(ClusterOutages.self, $0) } ?? ClusterOutages() }
        set { if newValue != outages { try? setMeta("outages", Self.json(newValue)) } }
    }

    /// A member said it restarts or sleeps.
    public func leaves(_ id: String, _ kind: ClusterOutages.Away, now: Int64) { outages.away[id] = .init(kind: kind, at: now) }

    /// Saved before anyone is told: a coordinator that dies in between stays silent rather than tell it twice.
    public func newOutages(since: Int64, now: Int64) throws -> [DeviceRecord] {
        var next = outages
        let found = next.check(devices(), coordinator: coordinatorId, upgrading: upgrade()?.active, since: since, now: now)
        if next != outages { try setMeta("outages", Self.json(next)) }
        return found
    }
}

/// On one member: whether the main device went quiet, and whether to tell the owner now (docs/cluster.md).
public struct HeadOutage: Codable, Equatable, Sendable {
    /// Answering this long ends an outage. Less is the same one, and that is told once an hour at most.
    public static let backAfterMs: Int64 = 10 * 60_000
    public static let repeatAfterMs: Int64 = 60 * 60_000

    public private(set) var head = ""
    public private(set) var heardAt: Int64 = 0
    public private(set) var toldAt: Int64?
    private var backSince: Int64?
    private var away: ClusterOutages.Away?

    public init() {}

    /// It answered. `leaving`: it said that it restarts or sleeps.
    public mutating func heard(_ id: String, leaving: ClusterOutages.Away?, now: Int64) {
        if id != head { self = HeadOutage(); head = id }
        (heardAt, away) = (now, leaving)
        guard let told = toldAt else { return }
        let back = backSince ?? now
        backSince = back
        if now - told >= Self.repeatAfterMs || now - back >= Self.backAfterMs { (toldAt, backSince) = (nil, nil) }
    }

    /// It didn't answer. `since`: when this device began to ask without a break. True once per outage.
    public mutating func missed(since: Int64, now: Int64) -> Bool {
        let quiet = now - max(heardAt, since)
        if quiet > ClusterReporting.silentAfterMs { backSince = nil }
        guard heardAt > 0, toldAt == nil, away != .sleep, quiet >= (away == nil ? ClusterOutages.alertAfterMs : ClusterOutages.restartMs) else { return false }
        toldAt = now
        return true
    }

    /// The owner was told, and it hasn't answered since.
    public var isOut: Bool { toldAt.map { heardAt < $0 } ?? false }

    public static func title(_ name: String) -> String { "\(name) stopped reporting" }

    public func text(from device: String, now: Int64, zone: TimeZone = .current) -> String {
        "\(device) last heard from it at \(ClusterReporting.time(heardAt, now: now, zone: zone)). Check that it is on and that Cantrip is running there."
    }
}
