import Foundation

/// Why a tab stays on this Mac (design section 7.4): it read Mail, Messages, Calendar, Contacts or
/// another private source, or it is private itself. Fails closed: what can't be checked stays.
enum TabPin {
    /// Tools run after this moment are checked as they run (`note`), so a journal cleaned up since hides nothing.
    /// Unset means tools were never checked as they ran.
    private static let sinceKey = "devicePinSince"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: Set<UUID> = []

    static func begin(_ d: UserDefaults = CantripPaths.defaults, now: Date = Date()) {
        if d.object(forKey: sinceKey) == nil { d.set(now.timeIntervalSince1970, forKey: sinceKey) }
    }

    static func reason(_ id: UUID) -> String? { UserDefaults.standard.string(forKey: TabDefaults.devicePin(id)) }

    static func pin(_ id: UUID, _ reason: String) {
        guard !StateStore.isExcludedSession(id) else { return } // It stays anyway, and leaves no trace.
        guard !lock.withLock({ known.contains(id) }) else { return }
        // Written first: whoever finds it known must also find the reason.
        if self.reason(id) == nil { UserDefaults.standard.set(reason, forKey: TabDefaults.devicePin(id)) }
        lock.withLock { _ = known.insert(id) }
        TabShipper.progressed(id, now: true) // An earlier copy on the main device or the standby goes now, not when the next one is due.
    }

    /// The device this tab came from checked everything up to `date`.
    static func setChecked(_ id: UUID, _ date: Date) { UserDefaults.standard.set(date.timeIntervalSince1970, forKey: TabDefaults.devicePinChecked(id)) }

    static func forget(_ id: UUID) { lock.withLock { _ = known.remove(id) } }

    /// Remembers a private tool the moment it ran.
    static func note(_ activity: ToolActivity, tab id: UUID) {
        guard !lock.withLock({ known.contains(id) }) else { return }
        guard let why = reason(activity) else {
            // It reads another tab, which may have read private data before this was kept track of.
            let others = tabsRead(activity).filter { $0 != id }
            if !others.isEmpty { Task.detached(priority: .utility) { if others.contains(where: { scan($0) != nil }) { pin(id, readPrivateTab) } } }
            return
        }
        if reason(id) == nil { Log.write("cluster: tab \(id.uuidString.prefix(8)) stays on this Mac from now on") }
        pin(id, why)
    }

    private static func reason(_ a: ToolActivity) -> String? {
        reason(tool: a.toolName, input: [a.input, a.terminalCommand].compactMap { $0 }.joined(separator: "\n")) ?? a.children.lazy.compactMap { reason($0) }.first
    }

    /// A step that still runs isn't noted yet, and may have written what it read to a file.
    static func readsPrivateNow(_ a: ToolActivity) -> Bool { a.state == .running && reason(a) != nil }

    private static func reason(_ a: RunJournal.Activity) -> String? {
        reason(tool: a.toolName, input: [a.input, a.terminalCommand].compactMap { $0 }.joined(separator: "\n")) ?? a.children.lazy.compactMap { reason($0) }.first
    }

    static let gateways: Set<String> = ["cantrip_code", "cantrip_connectors"]
    static let readPrivateTab = "It read another tab that holds private data."
    /// Tools whose input is a file's text or name, never a command.
    private static let fileTools: Set<String> = ["edit", "multiedit", "write", "read", "create", "view", "str_replace", "apply_patch", "grep", "glob", "notebookedit", "todowrite"]
    /// Commands that read or send private data, as they are typed: "Cantrip Home" in a commit message isn't one.
    private static let privateCommand = try! NSRegularExpression(pattern: #"messages-send|mail-refresh|\b[Cc]antrip["']?\s+(?:records|home)\b|(?s:\bosascript\b.*\b(?i:mail|messages|calendar|contacts|reminders|notes)\b)"#)
    private static let tabCommand = try! NSRegularExpression(pattern: #"\b[Cc]antrip["']?\s+tab\s+(?:read|ask)\b([^\n;|&]*)"#)

    private static func isCommand(_ tool: String) -> Bool { !fileTools.contains(PrivacyContentSources.split(tool).tool) }

    /// The tabs a command reads: nil for one that can't be told from its text.
    private static func tabsRead(_ command: String) -> [UUID?] {
        tabCommand.matches(in: command, range: NSRange(command.startIndex..., in: command)).map { match in
            let words = Range(match.range(at: 1), in: command).map { command[$0].split(separator: " ") } ?? []
            return words.lazy.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }.first { !$0.hasPrefix("-") && Int($0) == nil }.flatMap(UUID.init(uuidString:))
        }
    }

    private static func tabsRead(_ a: ToolActivity) -> [UUID] {
        (isCommand(a.toolName) ? tabsRead([a.input, a.terminalCommand].compactMap { $0 }.joined(separator: "\n")).compactMap { $0 } : []) + a.children.flatMap { tabsRead($0) }
    }

    /// Tool servers with private data.
    static func withheld(_ policy: PrivacyGateSettings = AgentPolicyStore.shared.current().privacyGate) -> Set<String> {
        Set(policy.cloudRuns.excludeMCP.map { $0.lowercased() } + ["personal"])
    }

    /// What one tool call says about the tab, or nil when it read nothing private.
    static func reason(tool: String, input: String?, policy: PrivacyGateSettings = AgentPolicyStore.shared.current().privacyGate) -> String? {
        if let source = PrivacyContentSources.sources(tool: tool, input: input, settings: policy.contentRouting).min() {
            return "It used \(label(source)), which stays on this device."
        }
        let (server, name) = PrivacyContentSources.split(tool)
        if server == AgentWindowsMCP.serverName { return "It used apps on this Mac, which stay on this device." }
        let withheld = withheld(policy)
        let full = tool.lowercased()
        if withheld.contains(server) { return "It used the private tool server \(server), which stays on this device." }
        if full.hasPrefix("mcp__") || !server.isEmpty, let word = ["gmail", "calendar", "contacts", "imessage", "outlook", "mail"].first(where: full.contains) {
            return "It used \(word == "imessage" ? "Messages" : word.capitalized), which stays on this device."
        }
        guard let text = input?.lowercased(), !text.isEmpty else { return nil }
        // A script that calls tools through Cantrip names the server it wants.
        if gateways.contains(server) || gateways.contains(where: { full.contains($0) }) || name == "run_tool_script" {
            let words = Set(text.split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init))
            if let hit = withheld.union(["gmail", "calendar", "contacts", "bitwarden"]).first(where: words.contains) {
                return "It used the private tool server \(hit), which stays on this device."
            }
        }
        guard isCommand(tool), let input else { return nil }
        if privateCommand.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)) != nil { return "It used a command that reads private data." }
        let home = [ChatSession.cantripHomeID, ChatSession.familiarID, ChatSession.cantripHomeBackgroundID]
        if tabsRead(input).contains(where: { other in other.map { home.contains($0) || reason($0) != nil } ?? true }) { return readPrivateTab }
        return nil
    }

    private static func label(_ source: PrivateSource) -> String {
        switch source {
        case .mail: "Mail"
        case .messages: "Messages"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .finance: "your finances"
        case .documents: "your documents"
        case .home: "your home devices"
        case .passwords: "your passwords"
        }
    }

    /// What is certain without reading the conversation.
    @MainActor
    static func quick(_ s: ChatSession) -> String? {
        if SessionManager.isCantripHomeReserved(s) { return "Home and its agents stay on this device." }
        if s.isPrivate || s.isLocalPrivate { return "Private tabs stay on this device." }
        if s.isMuseTab || s.isWatchVoice { return "This tab belongs to this device." }
        if ChildTabStore.shared.isActiveChild(s.id) { return "A child tab stays with the tab that started it." }
        return reason(s.id)
    }

    static let unreadable = "Cantrip couldn't check what this tab read, so it stays here."
    static let unknown = "Some of its tools ran before Cantrip kept track of private data, so it stays here."
    /// Replies have kept the names of their tools since this day.
    static let timelineSince = Date(timeIntervalSince1970: 1_797_120_000) // 2026-12-13 UTC

    /// Reads the whole conversation and every saved step; slow, so off the main thread.
    /// Any text returned means the tab stays.
    static func scan(_ id: UUID, store: StateStore = .shared) -> String? {
        if let known = reason(id) { return known }
        guard !StateStore.isExcludedSession(id) else { return "Private tabs stay on this device." }
        let found = search(id, store)
        // A check that failed isn't remembered: it may work next time.
        if let found, found != unreadable, found != unknown { pin(id, found) }
        return found
    }

    private static func search(_ id: UUID, _ store: StateStore) -> String? {
        let messages: [ChatMessage], events: [StateStore.StoredSessionEvent]
        do {
            messages = try store.loadMessages(sessionID: id)
            guard messages.count == store.countMessages(sessionID: id) else { return unreadable }
            events = try store.sessionEvents(sessionID: id)
        } catch { return unreadable }
        var journaled: Set<UUID> = []
        for event in events where event.kind == RunJournal.EventKind.toolActivity.rawValue {
            guard let activity = decode(event.payload)?.activity else { return unreadable }
            if let why = reason(activity) { return why }
            if let message = event.messageID { journaled.insert(message) }
        }
        let d = UserDefaults.standard
        let tracked = CantripPaths.defaults.object(forKey: sinceKey) as? Double ?? .infinity
        let checked = d.object(forKey: TabDefaults.devicePinChecked(id)) as? Double ?? 0
        for m in messages {
            if m.consolidatedLocalOnly == true || m.privacy.map({ ["local", "redactApprove"].contains($0.route) }) == true {
                return "It holds a reply that Cantrip kept on this device."
            }
            for step in m.activityTimeline {
                if let tool = step.toolName, let why = reason(tool: tool, input: [step.title, step.detail].compactMap { $0 }.joined(separator: "\n")) { return why }
            }
            let created = m.createdAt ?? .distantPast, at = created.timeIntervalSince1970
            guard m.role == .assistant, at >= checked, at < tracked, !journaled.contains(m.id) else { continue }
            // A subagent's own steps are only in the journal.
            if created < timelineSince || m.activityTimeline.contains(where: { $0.kind == .subagent }) { return unknown }
        }
        return nil
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func decode(_ payload: Data) -> RunJournal.Event? { try? decoder.decode(RunJournal.Event.self, from: payload) }
}
