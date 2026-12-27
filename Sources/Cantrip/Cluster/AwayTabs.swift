import Foundation

/// Tabs other devices run, for the parts of this app that look tabs up in its own list: the quick
/// panel, mentions, live status, `cantrip tab` and the open approvals. Built from the rows those
/// devices send (`TabPlacements`), so nothing here waits for a device; empty on a single one.
enum AwayTabs {
    struct Tab: Identifiable {
        let id: UUID, title: String, workdir: String
        let deviceName: String, online: Bool
        let isStreaming: Bool, needsAnswer: Bool, isWaiting: Bool, queued: Int
        let mentionable: Bool

        /// The words `TabInsight.state(of:)` uses for a tab of this device.
        var state: String {
            guard online else { return "\(deviceName) is offline" }
            let more = queued == 0 ? "" : ", \(queued) queued"
            if needsAnswer { return "waiting for the user's answer" }
            return (isStreaming ? "busy" : isWaiting ? "waiting" : "idle") + more
        }
    }

    static func tab(_ id: UUID, _ away: TabPlacements.Away) -> Tab {
        let row = away.row, custom = row["customTitle"] as? String ?? ""
        return Tab(id: id, title: custom.isEmpty ? row["title"] as? String ?? "Tab on \(away.deviceName)" : custom,
                   workdir: row["workdir"] as? String ?? "", deviceName: away.deviceName, online: away.online,
                   isStreaming: away.online && row["isStreaming"] as? Bool == true, needsAnswer: away.online && (row["pendingInputCount"] as? Int ?? 0) > 0,
                   isWaiting: row["isWaiting"] as? Bool == true, queued: row["queuedCount"] as? Int ?? 0, mentionable: row["mentionable"] as? Bool != false)
    }

    /// In the order of the tab list.
    static var all: [Tab] {
        guard TabPlacements.hasAway else { return [] }
        return TabPlacements.allAway.sorted { ($0.value.index, $0.key.uuidString) < ($1.value.index, $1.key.uuidString) }.map { tab($0.key, $0.value) }
    }

    static func tab(_ id: UUID) -> Tab? { TabPlacements.away(id).map { tab(id, $0) } }

    /// By full ID or first characters, as `TabInsight.resolve` finds a tab of this device.
    static func find(_ reference: String) -> Tab? {
        guard TabPlacements.hasAway else { return nil }
        let key = reference.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard key.count >= 6 else { return nil }
        let found = all.filter { $0.id.uuidString.hasPrefix(key) }
        return found.count == 1 ? found[0] : nil
    }

    // MARK: Live status

    static var liveStatus: [LiveStatusSession] {
        all.map { t in
            let row = TabPlacements.away(t.id)?.row ?? [:]
            var outcome: LiveStatusRunOutcome?
            if let o = row["lastRunOutcome"] as? [String: Any], let state = (o["status"] as? String).flatMap(LiveStatusTabState.init(rawValue:)), let at = o["finishedAt"] as? Double {
                outcome = LiveStatusRunOutcome(status: state, finishedAt: Date(timeIntervalSince1970: at))
            }
            return LiveStatusSession(id: t.id, title: t.title, isStreaming: t.isStreaming, statusText: row["status"] as? String, queued: t.queued,
                                     pendingInputs: t.needsAnswer ? [LiveStatusInput(title: row["pendingInputTitle"] as? String ?? "Needs your answer", kind: row["pendingInputKind"] as? String ?? "question")] : [],
                                     currentRunStartedAt: (row["runStartedAt"] as? Double).map(Date.init(timeIntervalSince1970:)), lastRunOutcome: outcome)
        }
    }

    // MARK: Approvals

    private static let lock = NSLock()
    /// Open action cards of tabs other devices run, as each device last sent them. Never their one-time value.
    nonisolated(unsafe) private static var cards: [String: [[String: Any]]] = [:]
    nonisolated(unsafe) private static var revision: UUID?

    /// Their other waiting prompts (`WaitingPrompts`), the same way.
    nonisolated(unsafe) private static var prompts: [String: [[String: Any]]] = [:]

    static func setCards(_ list: [[String: Any]], of device: String) {
        lock.withLock {
            guard !(list.isEmpty && cards[device] == nil) else { return }
            cards[device] = list.isEmpty ? nil : list
            // With no card left the list is this device's own again, and so is its revision.
            revision = cards.isEmpty ? nil : UUID()
        }
    }

    /// No revision of their own: `WaitingPrompts.revision` covers the merged list.
    static func setPrompts(_ list: [[String: Any]], of device: String) {
        lock.withLock { prompts[device] = list.isEmpty ? nil : list }
    }

    /// The tab's device answers it at the tab's own routes, which this device passes on.
    static func mergePrompts(into own: [[String: Any]]) -> [[String: Any]] {
        let sent = lock.withLock { prompts }
        guard !sent.isEmpty else { return own }
        return own + sent.sorted { $0.key < $1.key }.flatMap { device, list in
            list.compactMap { prompt in
                guard ["input", "child"].contains(prompt["type"] as? String), let id = (prompt["sessionID"] as? String).flatMap(UUID.init(uuidString:)),
                      let away = TabPlacements.away(id), away.deviceID == device, away.online else { return nil }
                var prompt = prompt
                prompt["originTitle"] = "\(tab(id, away).title) on \(away.deviceName)"
                return prompt
            }
        }
    }

    /// The approvals' revision: this device's own while no other one has a card open.
    static func approvalsRevision(_ own: UUID) -> String { lock.withLock { revision.map { "\(own.uuidString).\($0.uuidString.prefix(8))" } } ?? own.uuidString }

    /// This device's open cards with the other devices', newest first. Only a card of a tab that runs there now counts.
    static func mergeCards(into own: [[String: Any]]) -> [[String: Any]] {
        let sent = lock.withLock { cards }
        guard !sent.isEmpty else { return own }
        var others: [[String: Any]] = []
        for (device, list) in sent {
            for var card in list {
                guard let id = (card["originSessionID"] as? String).flatMap(UUID.init(uuidString:)), let away = TabPlacements.away(id), away.deviceID == device, away.online else { continue }
                card["approvalNonce"] = nil
                card["originTitle"] = "\(tab(id, away).title) on \(away.deviceName)"
                card["device"] = ["id": away.deviceID, "name": away.deviceName]
                others.append(card)
            }
        }
        return (own + others).sorted { ($0["createdAt"] as? Double ?? 0) > ($1["createdAt"] as? Double ?? 0) }
    }

    /// The device a card's request goes to, and the tab it came from. The proof is checked there, by its own rules.
    static func cardOwner(_ path: String) -> (tab: UUID, away: TabPlacements.Away)? {
        guard TabPlacements.hasAway, path.hasPrefix("/api/v1/actions/"), let id = path.dropFirst("/api/v1/actions/".count).split(separator: "/").first else { return nil }
        let named = lock.withLock {
            cards.flatMap { device, list in
                list.filter { ($0["id"] as? String)?.caseInsensitiveCompare(id) == .orderedSame }.map { (device, ($0["originSessionID"] as? String).flatMap(UUID.init(uuidString:))) }
            }
        }
        // Two devices naming one card: one of them isn't its owner, so neither gets the approval.
        guard named.count == 1, let tab = named[0].1, let away = TabPlacements.away(tab), away.deviceID == named[0].0 else { return nil }
        return (tab, away)
    }
}

#if canImport(CantripCluster)
import CantripCluster

/// `cantrip tab` for a tab another device runs: the command goes to that device and answers as if it
/// ran here. The rules on who may ask are this device's, checked before anything is sent.
@MainActor
enum AwayTabCommands {
    /// Questions asked there, so `tab reply` knows whom to ask.
    private static var asked: [UUID: UUID] = [:]

    /// Nil when the request is about a tab of this device.
    static func device(for request: [String: Any]) -> (id: String, name: String, tab: AwayTabs.Tab)? {
        guard TabPlacements.hasAway, request["command"] as? String == "tab" else { return nil }
        if request["action"] as? String == "reply" {
            guard let id = (request["askID"] as? String).flatMap(UUID.init(uuidString:)), let tab = asked[id].flatMap(AwayTabs.tab), let away = TabPlacements.away(tab.id) else { return nil }
            return (away.deviceID, away.deviceName, tab)
        }
        guard ["read", "notes", "ask", "steer", "pause", "resume", "model"].contains(request["action"] as? String), let tab = (request["id"] as? String).flatMap(AwayTabs.find), let away = TabPlacements.away(tab.id) else { return nil }
        return (away.deviceID, away.deviceName, tab)
    }

    /// Why this caller may not: the same limits as for a tab here.
    static func refusal(_ request: [String: Any], manager: SessionManager) -> String? {
        let action = request["action"] as? String, caller = request["_verifiedCaller"] as? String, from = (request["from"] as? String).flatMap(UUID.init(uuidString:))
        if action == "reply" { return nil }
        if let from {
            let asker = manager.managedSession(id: from), agent = asker?.specialistAgentID.flatMap { SpecialistAgentStore.shared.agent(id: $0) }
            if from == ChatSession.familiarID || agent?.canAccessCodingProjects == false { return "Coding project tabs are isolated from personal agents (Personal Agents firewall)." }
            if from == ChatSession.privateLocalID || asker?.isPrivate == true || asker?.isLocalPrivate == true { return "Private tabs can't use tabs on another device: what they send would leave this one." }
            if TabAskChild.running.contains(from), action != "read", action != "notes" { return "A temporary copy can't ask another tab." }
        }
        if action == "read" || action == "notes" { return nil }
        if let from, from != ChatSession.cantripHomeID, SessionManager.isCantripHomeReserved(from), manager.managedSession(id: from)?.isSpecialistAgent != true {
            return "Cantrip Home background runs don't ask tabs. Read one with `tab read`."
        }
        if action == "ask" { return request["steer"] as? Bool == true ? "--steer is for a tab's own running child tabs; ask again without --steer." : nil }
        // Changing a tab: Home, the terminal or the tab itself.
        guard caller == "terminal" || from == ChatSession.cantripHomeID else { return "Only Cantrip Home, the terminal or the tab itself can change a tab on another device." }
        return nil
    }

    static func run(_ request: [String: Any], on device: (id: String, name: String, tab: AwayTabs.Tab), manager: SessionManager) async -> [String: Any] {
        if let refusal = refusal(request, manager: manager) { return ["error": refusal] }
        let sent = request.filter { ["action", "turns", "all", "full", "question", "askID", "message", "reason", "model", "effort", "backend", "revision"].contains($0.key) }
        do {
            let reply = try await ClusterRelay.shared.step(device.id, "tab", ["id": device.tab.id.uuidString, "request": sent], seconds: 60)
            if request["action"] as? String == "ask", let id = (reply["askID"] as? String).flatMap(UUID.init(uuidString:)) { asked[id] = device.tab.id }
            if let text = reply["text"] as? String, request["action"] as? String == "read" { return reply.merging(["text": "Runs on \(device.name).\n\(text)"]) { $1 } }
            return reply
        } catch { return ["error": (error as? ClusterError)?.code == "offline" ? "\(device.name) is offline. This tab runs there." : (error as? ClusterError)?.message ?? error.localizedDescription] }
    }
}
#endif
