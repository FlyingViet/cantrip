import Foundation

// Publishing Spaces from a project tab: the owner's per-tab permission, `cantrip space publish`,
// and who published each revision. Home and Familiar keep their `cantrip-space` block; both go
// through `HomeSpaces.apply`, so they get the same checks. Docs: spaces-and-familiar.md.

// MARK: - Who published a revision

struct HomeSpacePublisher: Codable, Equatable, Sendable {
    /// `home`, `familiar`, `agent`, `background`, `bot`, `canvas` or `tab`.
    var kind: String
    var name: String
    var tabID: UUID? = nil

    static let home = HomeSpacePublisher(kind: "home", name: "Cantrip Home")
    static let canvas = HomeSpacePublisher(kind: "canvas", name: "Saved from chat")

    @MainActor
    static func chat(_ session: ChatSession) -> HomeSpacePublisher {
        if session.isCantripHomeBackground { return .init(kind: "background", name: "Background run") }
        if session.isFamiliar { return .init(kind: "familiar", name: "Familiar") }
        if session.isSpecialistAgent {
            return .init(kind: session.isFamiliarBot ? "bot" : "agent", name: session.specialistAgent?.name ?? "Agent", tabID: session.id)
        }
        return .home
    }
}

/// One entry of a Space's history: the revisions it left behind, when, by whom, and what changed.
struct HomeSpaceRevision: Codable, Equatable, Sendable {
    var bundleRevision: UUID
    var stateRevision: UUID
    var at: Date
    var by: HomeSpacePublisher
    /// `created`, `page`, `details`, `data`, `actions`, `state`.
    var changes: [String]
}

extension HomeSpace {
    static let historyLimit = 30

    /// Adds this version to the history. Repeated state-only updates by one publisher (a task's
    /// refresh each morning) stay one entry, so they don't push out who changed the page.
    mutating func record(by publisher: HomeSpacePublisher, replacing old: HomeSpace?, at now: Date) {
        var changes: [String] = []
        if let old {
            if old.bundle.revision != bundle.revision { changes.append("page") }
            if (old.name, old.subtitle, old.icon, old.accent) != (name, subtitle, icon, accent) || old.ownerAgentID != ownerAgentID {
                changes.append("details")
            }
            if old.data != data || old.refresh != refresh { changes.append("data") }
            if old.actions != actions { changes.append("actions") }
            if old.stateRevision != stateRevision { changes.append("state") }
        } else {
            changes = ["created"]
        }
        guard !changes.isEmpty else { return }
        var entries = history ?? []
        if changes == ["state"], entries.last?.changes == changes, entries.last?.by == publisher { entries.removeLast() }
        entries.append(.init(bundleRevision: bundle.revision, stateRevision: stateRevision, at: now, by: publisher, changes: changes))
        history = Array(entries.suffix(Self.historyLimit))
    }
}

// MARK: - The owner's permission

/// Tabs the owner lets publish Spaces (`space-publishers.json` in Home's folder, 0600). Off for every
/// tab until the owner asks for it in a paired app and says yes on this Mac's screen. The pairing token
/// alone isn't enough: an agent on this Mac can read it (`cantrip pair --legacy-token`).
@MainActor
final class HomeSpacePublishers {
    static let shared = HomeSpacePublishers()

    struct Grant: Codable, Equatable, Sendable {
        var tabID: UUID
        /// The tab's title when it was allowed, for a tab that has since closed.
        var title: String
        var grantedAt: Date
        var lastPublishedAt: Date?
    }

    private var loaded: [Grant]?
    private(set) var storageError: String?

    /// The question on this Mac's screen, one at a time.
    private(set) var asking: (tabID: UUID, title: String)?
    /// The dialog itself, which blocks its thread until someone answers. Tests replace it.
    var presencePrompt: @Sendable (String) -> Bool = HomeSpacePublishers.askOnScreen

    var fileURL: URL { CantripHomeStore.rootDirectory.appendingPathComponent("space-publishers.json") }

    var grants: [Grant] {
        if let loaded { return loaded }
        do {
            loaded = try PrivateFile.read([Grant].self, from: fileURL) ?? []
        } catch {
            // Unreadable means nobody is allowed, and nothing overwrites the file.
            storageError = "Cantrip couldn't read which tabs may publish Spaces."
            Log.write("spaces: space-publishers.json unreadable: \(error.localizedDescription)")
            loaded = []
        }
        return loaded ?? []
    }

    func reset() {
        loaded = nil
        storageError = nil
    }

    func isAllowed(_ tabID: UUID) -> Bool { grants.contains { $0.tabID == tabID } }

    private func projectTab(_ tabID: UUID, _ manager: SessionManager) throws -> ChatSession {
        guard let tab = manager.sessions.first(where: { $0.id == tabID }), tab.isCodingProjectTab else {
            throw CantripHomeError(404, "Only an open project tab can be allowed to publish Spaces.")
        }
        return tab
    }

    /// `POST /api/v1/home/spaces/publishers`: asks on this Mac's screen and returns at once. Only a yes
    /// there allows the tab. True when it's asking, false when the tab was already allowed.
    func requestAllow(_ tabID: UUID, manager: SessionManager) throws -> Bool {
        let tab = try projectTab(tabID, manager)
        guard !isAllowed(tabID) else { return false }
        if let storageError { throw CantripHomeError(503, storageError + " Nothing was changed.") }
        guard asking == nil else {
            throw CantripHomeError(409, "\(SettingsManifest.displayName) is already asking about a tab. Answer that first.")
        }
        asking = (tabID, tab.title)
        let prompt = presencePrompt
        let question = """
        Let the tab “\(TabInsight.oneLine(tab.title, 60))” publish Spaces itself?

        Folder: \(TabInsight.oneLine(tab.workdir, 120))
        Tab ID: \(tabID.uuidString)

        It could create Spaces and change their pages, data and actions. It couldn't delete, pin or unpin one. \
        Choose Allow only if you just asked for this.
        """
        Task {
            let yes = await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: prompt(question)) }
            }
            asking = nil
            guard yes else {
                Log.write("spaces: tab \(tabID.uuidString) wasn't allowed to publish: no yes on this Mac")
                return
            }
            do { try allow(tabID, manager: manager) } catch {
                Log.write("spaces: confirmed on this Mac but not saved: \(error.localizedDescription)")
            }
        }
        return true
    }

    nonisolated static func askOnScreen(_ question: String) -> Bool {
        let script = """
        on run argv
            activate
            set choice to button returned of (display dialog (item 1 of argv) with title "Cantrip — Tabs That Can Publish" buttons {"Don’t Allow", "Allow"} default button "Don’t Allow" cancel button "Don’t Allow" with icon caution giving up after 90)
            return choice
        end run
        """
        guard let answer = try? ProcessRunner.run("/usr/bin/osascript", ["-", question], input: Data(script.utf8),
                                                  errorOutput: .capture, timeout: 100), answer.succeeded else { return false }
        return answer.text == "Allow"
    }

    /// Saves the permission. Only a yes on this Mac's screen reaches this (`requestAllow`).
    func allow(_ tabID: UUID, manager: SessionManager, now: Date = Date()) throws {
        let tab = try projectTab(tabID, manager)
        guard !isAllowed(tabID) else { return }
        try save(grants + [Grant(tabID: tabID, title: tab.title, grantedAt: now)])
        Log.write("spaces: the owner allowed tab \(tabID.uuidString) to publish")
    }

    func revoke(_ tabID: UUID) throws {
        guard isAllowed(tabID) else { return }
        try save(grants.filter { $0.tabID != tabID })
        Log.write("spaces: the owner no longer allows tab \(tabID.uuidString) to publish")
    }

    func published(_ tabID: UUID, at now: Date) {
        var next = grants
        guard let index = next.firstIndex(where: { $0.tabID == tabID }) else { return }
        next[index].lastPublishedAt = now
        do { try save(next) } catch { Log.write("spaces: couldn't note when a tab published: \(error.localizedDescription)") }
    }

    private func save(_ next: [Grant]) throws {
        _ = grants
        if let storageError { throw CantripHomeError(503, storageError + " Nothing was changed.") }
        try PrivateFile.write(next, to: fileURL)
        loaded = next
        HomeSpaces.shared.publishersChanged()
    }

    /// `{"publishers": [...]}`: who may publish, for the apps' list.
    func payload(manager: SessionManager) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        var result: [String: Any] = ["publishers": grants.map { grant -> [String: Any] in
            let tab = manager.sessions.first { $0.id == grant.tabID }
            var entry: [String: Any] = ["tabID": grant.tabID.uuidString, "title": tab?.title ?? grant.title,
                                        "open": tab != nil, "grantedAt": iso.string(from: grant.grantedAt)]
            if let at = grant.lastPublishedAt { entry["lastPublishedAt"] = iso.string(from: at) }
            return entry
        }]
        if let storageError { result["error"] = storageError }
        if let asking {
            result["asking"] = ["tabID": asking.tabID.uuidString, "title": asking.title, "on": SettingsManifest.displayName]
        }
        return result
    }
}

// MARK: - Publishing from a tab

enum HomeSpaceTabPublishing {
    static let notAllowed = "This tab isn't allowed to publish Spaces. The owner can allow it in Cantrip: Home, Spaces, "
        + "Tabs That Can Publish. Nothing was published."

    /// What an allowed tab still may not do, or nil. `existing` is the Space it names.
    static func refusal(_ proposal: HomeSpaceProposal, existing: HomeSpace?) -> CantripHomeError? {
        if proposal.delete == true {
            return CantripHomeError(403, "A tab can't delete a Space. Only the owner or Cantrip Home can. Nothing was changed.")
        }
        if let existing, let pinned = proposal.pinned, pinned != existing.pinned {
            return CantripHomeError(403, "A tab can't \(pinned ? "pin" : "unpin") a Space. Only the owner or Cantrip Home can. "
                                    + "Leave `pinned` out. Nothing was changed.")
        }
        if proposal.ownerAgentID != nil, proposal.ownerAgentID != existing?.ownerAgentID {
            return CantripHomeError(403, "A tab can't change which agent owns a Space. Leave `ownerAgentID` out. Nothing was changed.")
        }
        return nil
    }

    /// Added to each message of an allowed tab, so it knows from the message after it was allowed
    /// and stops being told once it's revoked.
    @MainActor
    static func guidance(command: String = TabInsight.command) -> String {
        """
        (Spaces: the owner allows this tab to publish Spaces itself, so publish finished work in the same turn instead of \
        reporting that Cantrip Home must. Write the page to \(HomeSpaces.shared.bundlesDirectory.path)/NAME.html, then run \
        `\(command) space publish '{"id":"SPACE UUID, or null for a new one","bundlePath":"NAME.html","css":"","js":""}'` \
        (or give it a JSON file, or `-` for stdin). It takes the JSON of Home's `cantrip-space` block (`\(command) protocol space`) \
        and makes the same checks. Fields you leave out stay as they are; leave out `initialState` to keep what the user saved, \
        and use `statePatch` to change single keys. It prints the revisions before and after: quote them as the proof. \
        `\(command) space list` shows the Spaces and `\(command) space history ID` who published each revision. Deleting, \
        pinning and unpinning stay with the owner and Home. A `cantrip-space` block in this tab's reply does nothing.)
        """
    }
}

extension HomeSpaces {
    /// A tab's publish: allowed tabs only, never a delete, pin or owner change, then exactly what Home's block gets.
    func publish(_ input: HomeSpaceProposal, from tab: ChatSession, now: Date = Date()) throws -> (before: HomeSpace?, saved: Saved) {
        guard tab.isCodingProjectTab, HomeSpacePublishers.shared.isAllowed(tab.id) else {
            throw CantripHomeError(403, HomeSpacePublishers.shared.storageError ?? HomeSpaceTabPublishing.notAllowed)
        }
        let before = input.id.flatMap(UUID.init(uuidString:)).flatMap(find)
        if let refusal = HomeSpaceTabPublishing.refusal(input, existing: before) { throw refusal }
        var proposal = input
        // The same value as now: without it, `apply` doesn't take the block for a pin change alone.
        if before != nil { proposal.pinned = nil }
        let saved = try apply(proposal, activities: tab.messages.last { $0.role == .assistant }?.activities ?? [],
                              allowCodeEdit: true, by: .init(kind: "tab", name: tab.title, tabID: tab.id), now: now)
        HomeSpacePublishers.shared.published(tab.id, at: now)
        return (before, saved)
    }

    /// `{"command": "space", "action": "publish|list|history"}` from the CLI socket. The caller is
    /// the tab the host found from the process that connected, never one named in the request.
    func handleCLI(_ request: [String: Any], manager: SessionManager) -> [String: Any] {
        do {
            let caller = (request["_verifiedCaller"] as? String).flatMap(UUID.init(uuidString:))
            let tab = caller.flatMap { id in manager.sessions.first { $0.id == id } }
            let terminal = request["_verifiedCaller"] as? String == "terminal"
            let action = request["action"] as? String
            guard action == "publish" || terminal || tab.map({ HomeSpacePublishers.shared.isAllowed($0.id) }) == true else {
                throw CantripHomeError(403, HomeSpaceTabPublishing.notAllowed)
            }
            switch action {
            case "publish":
                if caller == ChatSession.cantripHomeID || caller == ChatSession.familiarID {
                    throw CantripHomeError(403, "Cantrip Home and Familiar publish with a `cantrip-space` block in their reply.")
                }
                guard let tab else {
                    throw CantripHomeError(403, "Only a project tab the owner allowed can publish Spaces, with this command run in "
                                           + "that tab. Nothing was published.")
                }
                let proposal: HomeSpaceProposal
                do {
                    proposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: request["payload"] as? String ?? "")
                } catch {
                    throw CantripHomeError(400, "That isn't a Space's JSON (see `cantrip protocol space`): "
                                           + CantripHomeProtocol.describe(error))
                }
                let result = try publish(proposal, from: tab)
                guard let space = result.saved.space else { throw CantripHomeError(500, "The Space wasn't saved.") }
                return Self.report(space, before: result.before, tab: tab)
            case "list":
                return ["spaces": all.map { space -> [String: Any] in
                    var entry: [String: Any] = ["id": space.id.uuidString, "name": space.name, "pinned": space.pinned,
                                                "bundleRevision": space.bundle.revision.uuidString,
                                                "stateRevision": space.stateRevision.uuidString,
                                                "updatedAt": ISO8601DateFormatter().string(from: space.updatedAt)]
                    if let last = space.history?.last { entry["publishedBy"] = last.by.name }
                    return entry
                }]
            case "history":
                guard let id = (request["id"] as? String).flatMap(UUID.init(uuidString:)) else {
                    throw CantripHomeError(400, "Give the Space's full ID from `cantrip space list`.")
                }
                return try historyPayload(id)
            default:
                throw CantripHomeError(400, "Unknown space command. Run `cantrip help`.")
            }
        } catch {
            Log.write("spaces: refused a command from \(request["_verifiedCaller"] as? String ?? "unknown"): \(error.localizedDescription)")
            return ["error": error.localizedDescription]
        }
    }

    private static func report(_ space: HomeSpace, before: HomeSpace?, tab: ChatSession) -> [String: Any] {
        func change(_ old: UUID?, _ new: UUID) -> String {
            guard let old else { return "\(new.uuidString) (new)" }
            return old == new ? "\(new.uuidString) (unchanged)" : "\(old.uuidString) -> \(new.uuidString)"
        }
        let changes = space.history == before?.history ? [] : space.history?.last?.changes ?? []
        let text = """
        \(before == nil ? "Space created" : changes.isEmpty ? "Nothing changed" : "Space updated"): \(space.name) (\(space.id.uuidString))
        Page revision: \(change(before?.bundle.revision, space.bundle.revision))
        State revision: \(change(before?.stateRevision, space.stateRevision))
        Changed: \(changes.isEmpty ? "nothing" : changes.joined(separator: ", "))
        Published by: \(tab.title) (\(tab.id.uuidString)) at \(ISO8601DateFormatter().string(from: space.updatedAt))
        """
        var reply: [String: Any] = ["text": text, "id": space.id.uuidString, "name": space.name, "created": before == nil,
                                    "bundleRevision": space.bundle.revision.uuidString,
                                    "stateRevision": space.stateRevision.uuidString, "changes": changes]
        if let before {
            reply["previousBundleRevision"] = before.bundle.revision.uuidString
            reply["previousStateRevision"] = before.stateRevision.uuidString
        }
        return reply
    }

    /// Newest first.
    func historyPayload(_ id: UUID) throws -> [String: Any] {
        guard let space = find(id) else { throw CantripHomeError(404, "space not found") }
        let iso = ISO8601DateFormatter()
        return ["id": space.id.uuidString, "name": space.name, "history": (space.history ?? []).reversed().map { entry -> [String: Any] in
            var by: [String: Any] = ["kind": entry.by.kind, "name": entry.by.name]
            if let tabID = entry.by.tabID { by["tabID"] = tabID.uuidString }
            return ["bundleRevision": entry.bundleRevision.uuidString, "stateRevision": entry.stateRevision.uuidString,
                    "at": iso.string(from: entry.at), "by": by, "changes": entry.changes]
        }]
    }

    /// For Home's index: whose Space work it needn't relay.
    static var publishersLine: String {
        let grants = HomeSpacePublishers.shared.grants
        guard !grants.isEmpty else { return "" }
        return "\nTabs the owner lets publish Spaces themselves (hand them Space work whole; don't publish it for them): "
            + grants.map { "\($0.tabID.uuidString) “\(TabInsight.oneLine($0.title, 60))”" }.joined(separator: ", ")
    }
}

// MARK: - CLI

extension CantripCLI {
    static let spaceUsage = """
    Usage:
      cantrip space publish JSON|FILE|- [--json]
                                  Create or update a Space from a project tab the owner allowed (Home, Spaces, Tabs
                                  That Can Publish). Takes the JSON of Home's cantrip-space block (`cantrip protocol
                                  space`) with the same checks, and prints the revisions before and after
      cantrip space list [--json] The Spaces, their revisions and who published last
      cantrip space history ID [--json]
                                  Who published each revision, newest first
    """

    /// The JSON to publish: written out, in a file, or on stdin.
    static func spacePayload(_ argument: String?, stdin: () -> Data) throws -> String {
        guard let argument, argument != "-" else { return String(decoding: stdin(), as: UTF8.self) }
        if argument.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") { return argument }
        guard let data = FileManager.default.contents(atPath: argument) else {
            throw Failure(message: "Can't read \(argument).", code: 2)
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func space(_ arguments: [String]) throws -> Int32 {
        let json = arguments.contains("--json")
        let words = arguments.filter { $0 != "--json" }
        switch words.first {
        case "publish" where words.count <= 2:
            let payload = try spacePayload(words.dropFirst().first, stdin: FileHandle.standardInput.readDataToEndOfFile)
            guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(message: spaceUsage, code: 2) }
            // The socket takes requests of up to 1 MB, JSON escapes included.
            guard payload.utf8.count <= 600_000 else {
                throw Failure(message: "That's too large. Put the page in the spaces folder and send its `bundlePath`.", code: 2)
            }
            let reply = try request(["command": "space", "action": "publish", "payload": payload], timeout: 30)
            json ? printJSON(reply) : print(reply["text"] as? String ?? "")
        case "list" where words.count == 1:
            let reply = try request(["command": "space", "action": "list"])
            if json { printJSON(reply); return 0 }
            for space in reply["spaces"] as? [[String: Any]] ?? [] {
                print("\(space["id"] ?? "")  \(space["name"] ?? "")\(space["pinned"] as? Bool == true ? " (pinned)" : "")"
                      + "  page \(space["bundleRevision"] ?? "")" + (space["publishedBy"].map { "  by \($0)" } ?? ""))
            }
        case "history" where words.count == 2:
            let reply = try request(["command": "space", "action": "history", "id": words[1]])
            if json { printJSON(reply); return 0 }
            let entries = reply["history"] as? [[String: Any]] ?? []
            print("\(reply["name"] ?? ""): " + (entries.isEmpty ? "nothing recorded yet." : "newest first"))
            for entry in entries {
                let by = entry["by"] as? [String: Any] ?? [:]
                print("\(entry["at"] ?? "")  \(by["name"] ?? "")\(by["tabID"].map { " (\($0))" } ?? "")"
                      + "  \((entry["changes"] as? [String] ?? []).joined(separator: ", "))  page \(entry["bundleRevision"] ?? "")")
            }
        default:
            throw Failure(message: spaceUsage, code: 2)
        }
        return 0
    }
}
