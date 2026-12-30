import Foundation

/// Where Home lives when a cluster keeps copies of it (docs/cluster.md, "Home's data on every main device"): one device
/// writes its conversation, tasks and memory at a time. Without the copy, and on a single device, that is always this one.
enum HomeRole {
    private struct State {
        /// The device that has Home instead of this one.
        var away: String?
        /// This device took over and Home isn't here yet.
        var opening: String?
    }
    private static let lock = NSLock()
    /// Shut from the first moment on a device that had such a copy when it stopped: only the cluster knows who has Home now.
    nonisolated(unsafe) private static var state = State(opening: ["home-log", "home-copy-on"].contains {
        FileManager.default.fileExists(atPath: CantripPaths.appSupport("cluster/\($0)").path)
    } ? "This device" : nil)
    /// A main device that was cut off can't know whether another one took over. Set once, by the cluster.
    nonisolated(unsafe) static var cutOff: () -> String? = { nil }
    /// Takes an exchange for the main device's memory, on one that only has a copy.
    nonisolated(unsafe) static var forward: ((_ day: String, _ entry: String) -> Void)?

    /// Something of Home's was to go on here and couldn't.
    nonisolated(unsafe) private static var held = false

    static func set(away: String?, opening: String?) { lock.withLock { state = State(away: away, opening: opening) } }

    static func hold() { lock.withLock { held = true } }
    static var isHolding: Bool { lock.withLock { held } }
    /// Whether something was held since the last call.
    static func takeHeld() -> Bool { lock.withLock { defer { held = false }; return held } }

    /// Another device writes the memory; here it is a copy to read.
    static var memoryIsCopy: Bool { lock.withLock { state.away != nil || state.opening != nil } }

    /// Whether a change sent to `path` is one to Home's own lists.
    static func isHomes(_ path: String) -> Bool {
        ["home", "agents", "rules", "familiar/team", "familiar/roundups"].contains { path == "/api/v1/\($0)" || path.hasPrefix("/api/v1/\($0)/") }
    }

    /// Why Home can't take anything here now, or nil when this is its device.
    static var refusal: String? {
        let s = lock.withLock { state }
        if let away = s.away { return "Home is on \(away) now. Talk to it there." }
        if let name = s.opening { return "\(name) just took over and is still bringing Home here. Try again in a moment." }
        return cutOff()
    }
}

extension ChatSession {
    /// Another device may be Home now, so no turn of it begins here: what was queued or interrupted waits, and goes on
    /// when Home is this device's again. Otherwise both would do it.
    var isHomeElsewhere: Bool {
        guard HomeRole.refusal != nil, SessionManager.isCantripHomeReserved(self) else { return false }
        HomeRole.hold()
        return true
    }
}
