import Foundation

/// Which tabs run on another device, readable from any thread (design section 7). The cluster fills
/// it in; on a single device it stays empty and every check is one flag.
enum TabPlacements {
    /// A tab of this list that another device runs, as that device last described it.
    struct Away {
        var deviceID: String, deviceName: String
        var index: Int
        var sectionID: String?
        var online = true
        var row: [String: Any]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var active = false
    nonisolated(unsafe) private static var away: [UUID: Away] = [:]
    /// Tabs another device gave this one to run; their list, order and name belong to that device.
    nonisolated(unsafe) private static var guests: [UUID: String] = [:]
    /// Tabs that left and haven't come back: their old copy here isn't history to reopen.
    nonisolated(unsafe) private static var left: [UUID: String] = [:]
    nonisolated(unsafe) private static var notes: [UUID: [String: Any]] = [:]
    /// Tabs on their way: no request may change them.
    nonisolated(unsafe) private static var moving: [UUID: String] = [:]
    /// Tabs whose copy is made and on its way: a Private switch would miss that copy.
    nonisolated(unsafe) private static var leaving: Set<UUID> = []
    /// New tabs whose device is being chosen; their first message waits.
    nonisolated(unsafe) private static var placing: Set<UUID> = []
    /// Tabs of another device's list that wait, after a launch here, to hear that they are still this device's.
    nonisolated(unsafe) private static var unconfirmed: Set<UUID> = []
    nonisolated(unsafe) private static var devices: [[String: Any]] = []

    private static func read<T>(_ empty: T, _ body: () -> T) -> T { active ? lock.withLock(body) : empty }
    private static func change(_ body: () -> Void) {
        lock.withLock {
            body()
            active = !(away.isEmpty && guests.isEmpty && left.isEmpty && notes.isEmpty && devices.isEmpty && moving.isEmpty && placing.isEmpty && leaving.isEmpty && unconfirmed.isEmpty)
        }
    }

    static func setAway(_ all: [UUID: Away]) { change { away = all } }
    static func setGuests(_ all: [UUID: String]) { change { guests = all } }
    static func setLeft(_ all: [UUID: String]) { change { left = all } }
    static func setDevices(_ all: [[String: Any]]) { change { devices = all } }
    /// What a tab's row says about its device while it moves, or after a move failed.
    static func setNote(_ id: UUID, _ note: [String: Any]?) { change { notes[id] = note } }

    static func setMoving(_ id: UUID, to device: String?) { change { moving[id] = device } }

    static func movingTo(_ id: UUID) -> String? { read(nil) { moving[id] } }

    static func setLeaving(_ id: UUID, _ on: Bool) { change { if on { leaving.insert(id) } else { leaving.remove(id) } } }
    static func isLeaving(_ id: UUID) -> Bool { read(false) { leaving.contains(id) } }

    static func setPlacing(_ id: UUID, _ on: Bool) { change { if on { placing.insert(id) } else { placing.remove(id) } } }
    static func isPlacing(_ id: UUID) -> Bool { read(false) { placing.contains(id) } }

    /// Why `childMergeHold` keeps a message waiting.
    static func holdReason(_ id: UUID) -> String {
        movingTo(id).map { "This tab is moving to \($0)." } ?? (isPlacing(id) ? "Cantrip is choosing a device for this tab." : nil)
            ?? (isUnconfirmed(id) ? "This tab waits for the main device to say that it still runs here." : nil) ?? "A child tab's work is merging into this tab's checkout."
    }

    static func setUnconfirmed(_ all: Set<UUID>) { change { unconfirmed = all } }
    static func isUnconfirmed(_ id: UUID) -> Bool { read(false) { unconfirmed.contains(id) } }

    static func away(_ id: UUID) -> Away? { read(nil) { away[id] } }
    static func isGuest(_ id: UUID) -> Bool { read(false) { guests[id] != nil } }
    static func hasLeft(_ id: UUID) -> String? { read(nil) { left[id] } }
    static var hasGuests: Bool { read(false) { !guests.isEmpty } }
    static var hasAway: Bool { read(false) { !away.isEmpty } }

    /// Changes one tab's entry, unless it came back meanwhile.
    static func updateAway(_ id: UUID, _ body: (inout Away) -> Void) { change { if var tab = away[id] { body(&tab); away[id] = tab } } }
    static var allAway: [UUID: Away] { read([:]) { away } }

    /// The device's answer to a request says whether the tab works, before its next row does. A device that is
    /// lost in between was working: without this its turn would wait there, and nobody would be told.
    static func answered(_ id: UUID, by device: String, _ body: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return }
        let said = json["session"] as? [String: Any] ?? json
        guard ((said["id"] ?? said["sessionID"]) as? String).flatMap(UUID.init(uuidString:)) == id, let working = said["isStreaming"] as? Bool, let seq = seq(said) else { return }
        updateAway(id) { tab in
            guard tab.deviceID == device, seq >= self.seq(tab.row) ?? 0 else { return }
            tab.row["isStreaming"] = working
            tab.row["latestSeq"] = seq
        }
    }

    /// A row that was written before such an answer doesn't undo it.
    static func newer(_ row: [String: Any], than old: [String: Any]) -> [String: Any] {
        guard let was = seq(old), let now = seq(row), now < was else { return row }
        var row = row
        row["isStreaming"] = old["isStreaming"]
        row["latestSeq"] = was
        return row
    }

    /// The number of a tab's last event, as another device says it. No tab gets near the limit, and past 2^53 a
    /// client written in JavaScript can't tell two numbers apart; -1 would read as the largest number there is.
    static let largestSeq: UInt64 = 1 << 52
    static func seq(_ row: [String: Any]) -> UInt64? {
        guard let said = (row["latestSeq"] as? NSNumber)?.doubleValue, said >= 0, said <= Double(largestSeq) else { return nil }
        return UInt64(said)
    }
    /// A row as it arrives, without a number that can't be one.
    static func sound(_ row: [String: Any]) -> [String: Any] {
        guard row["latestSeq"] != nil, seq(row) == nil else { return row }
        return row.filter { $0.key != "latestSeq" }
    }

    /// Where a tab is going, for a request that would change it.
    static func blocked(_ method: String, _ path: String) -> String? {
        guard active, method != "GET", let id = tab(path) else { return nil }
        return lock.withLock { moving[id] }
    }

    private static func tab(_ path: String) -> UUID? {
        guard path.hasPrefix("/api/v1/sessions/") else { return nil }
        let parts = path.dropFirst("/api/v1/sessions/".count).split(separator: "/")
        return parts.count > 1 && parts[1] == "placement" ? nil : parts.first.flatMap { UUID(uuidString: String($0)) }
    }

    /// The tab a request is about, when another device runs it. `/placement` is answered here.
    static func proxied(_ path: String) -> UUID? {
        guard active, let id = tab(path) else { return nil }
        return away(id) == nil ? nil : id
    }

    static func device(_ id: UUID) -> [String: Any]? { read(nil) { notes[id] } }

    /// What this device adds to a tab another one runs.
    private static func mark(_ row: inout [String: Any], _ tab: Away, _ note: [String: Any]?) {
        row["sectionID"] = tab.sectionID
        // Tab order, child tabs and merges are this device's; the other one only runs the tab.
        row["supportsTabReordering"] = false
        row["supportsChildTabs"] = false
        row["supportsTabSections"] = false
        var device: [String: Any] = ["id": tab.deviceID, "name": tab.deviceName, "online": tab.online]
        device.merge(note ?? [:]) { $1 }
        row["device"] = device
    }

    /// An answer about the tab itself. A client shows its row from it too, so it says the same as the list.
    static func marked(_ id: UUID, _ body: Data) -> Data {
        let (tab, note) = lock.withLock { (away[id], notes[id]) }
        guard let tab, var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], var session = json["session"] as? [String: Any],
              (session["id"] as? String).flatMap(UUID.init(uuidString:)) == id else { return body }
        mark(&session, tab, note)
        json["session"] = session
        return (try? JSONSerialization.data(withJSONObject: json, options: [.withoutEscapingSlashes])) ?? body
    }

    /// What every tab's row has. A tab whose device hasn't described it to this one yet has only a title, and the iPhone,
    /// iPad and Mac apps can't read a list in which one row lacks any of these.
    nonisolated(unsafe) private static let blank: [String: Any] = ["title": "", "workdir": "", "isStreaming": false, "canResume": false, "councilMode": false, "queuedCount": 0]

    /// The coordinator's tab list with the tabs other devices run, each where it was.
    static func merge(into rows: [[String: Any]]) -> [[String: Any]] {
        guard active else { return rows }
        let (tabs, said) = lock.withLock { (away, notes) }
        guard !tabs.isEmpty else { return rows }
        var out = rows
        for (id, tab) in tabs.sorted(by: { ($0.value.index, $0.key.uuidString) < ($1.value.index, $1.key.uuidString) }) {
            var row = blank.merging(tab.row) { $1 }
            row["id"] = id.uuidString
            mark(&row, tab, said[id])
            if !tab.online {
                row["isStreaming"] = false
                row["status"] = "\(tab.deviceName) is offline"
            }
            out.insert(row, at: min(max(tab.index, 0), out.count))
        }
        return out
    }

    private static let statusKeys = ["id", "isStreaming", "queuedCount", "pendingInputCount", "isWaiting", "activeWaitCount", "latestSeq", "historyRevision", "status"]

    /// The same tabs for the `sessionsStatus` event, which never carries titles or folders.
    static func mergeStatus(into rows: [[String: Any]]) -> [[String: Any]] {
        guard hasAway else { return rows }
        let known = Set(rows.compactMap { $0["id"] as? String })
        return rows + merge(into: []).filter { !known.contains($0["id"] as? String ?? "") }.map { row in
            var item = row.filter { statusKeys.contains($0.key) }
            item["isWaiting"] = item["isWaiting"] ?? false
            item["activeWaitCount"] = item["activeWaitCount"] ?? 0
            return item
        }
    }

    /// Devices a tab can be moved between, for clients' menus; nothing with a single device.
    /// `clusterClients`: an app may give this device a key of its own, to go on with another one of them later.
    static var listing: [String: Any] { read([:]) { devices.count > 1 ? ["devices": devices, "clusterClients": true] : [:] } }
}

extension SessionManager {
    /// Takes a tab that now runs on another device out of this list. Its transcript stays on disk
    /// until the tab comes back; nothing here writes to it any more.
    func detach(_ id: UUID) -> (index: Int, sectionID: UUID?)? {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        let session = sessions[index], selected = active.id, section = session.tabMetadata.sectionID
        RemoteMVCCSnapshotHub.revokeSessionAcrossAllHubs(id)
        RemoteSSEBroker.shared.disconnectAndClear(sessionID: id)
        session.isParkedForMove ? session.leaveParkedRun() : session.cancel(keepQueue: true)
        StateStore.shared.waitForTranscriptSaves(of: id)
        StateStore.shared.revokeSession(id)
        sessions.remove(at: index)
        MainTabGateRuntimeStore.shared.clear(sessionID: id)
        WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: id)
        LSPManager.shared.workspaceClosed(session.workdir, remainingOpenWorkdirs: sessions.map(\.workdir))
        if sessions.isEmpty { adopt(ChatSession()) }
        activeIndex = sessions.firstIndex { $0.id == selected } ?? min(index, sessions.count - 1)
        persistOpenSessions()
        return (index, section)
    }

    /// Adds a tab another device handed over, where it was if it was here before. The selected tab stays.
    func attach(_ session: ChatSession, at index: Int?) {
        let selected = sessions.isEmpty ? nil : active.id
        adopt(session)
        if let index, index < sessions.count - 1 { sessions.insert(sessions.removeLast(), at: max(0, index)) }
        if let selected, let at = sessions.firstIndex(where: { $0.id == selected }), at != activeIndex { activeIndex = at }
        persistOpenSessions()
        RemoteControlServer.notifySessionMutated(session, unrevoke: true)
    }
}
