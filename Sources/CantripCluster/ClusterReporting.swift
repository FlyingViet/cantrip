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
