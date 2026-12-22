import Foundation

extension TabInsight {
    /// What the database says about saved tabs, read off the main thread before a command that asks
    /// about them is answered (`HostControl.prepare`).
    struct SavedTabs {
        /// Every session with a row, Home's runs too: `StateStore.sessionExists`.
        let all: Set<UUID>
        /// The ones that are tabs: `StateStore.listSessionIDs(includeHomeRuns: false)`.
        let tabs: [UUID]
        /// Messages of the closed tabs the request's reference matches.
        let messages: [UUID: [ChatMessage]]

        enum Need: Equatable {
            /// Only which tabs exist.
            case names
            /// Also the messages of the closed tab with this ID, or these first characters of one.
            case tab(String)
        }

        /// Nil for a request that asks nothing about saved tabs.
        static func need(for request: [String: Any]) -> Need? {
            let reference: String?
            switch request["command"] as? String {
            case "handoffs":
                // `fork` and `fork-status` name one handoff; anything else is the report.
                return ["fork", "fork-status"].contains(request["action"] as? String) ? nil : .names
            case "tab":
                // `reply` looks its question up in memory.
                if request["action"] as? String == "reply" { return nil }
                reference = request["id"] as? String
            case "queue":
                reference = request["tab"] as? String
            default:
                return nil
            }
            return reference.map(Need.tab) ?? .names
        }

        static func read(_ need: Need, open: Set<UUID>, store: StateStore = .shared) -> SavedTabs {
            let all = Set(store.listSessionIDs(includeHomeRuns: true))
            let tabs = store.listSessionIDs(includeHomeRuns: false)
            var messages: [UUID: [ChatMessage]] = [:]
            if case .tab(let reference) = need {
                let key = TabInsight.key(reference)
                let matches = key.count >= 6 ? all.filter { !open.contains($0) && !isReservedID($0) && $0.uuidString.hasPrefix(key) } : []
                // More than one match is an error that shows no messages.
                if matches.count == 1, let id = matches.first { messages[id] = SessionManager.loadArchivedMessages(id: id) }
            }
            return SavedTabs(all: all, tabs: tabs, messages: messages)
        }
    }

    /// Set only while a prepared command is being answered.
    static var savedTabs: SavedTabs?

    /// A tab reference as IDs are written: without quotes and spaces, in capitals.
    nonisolated static func key(_ reference: String) -> String {
        reference.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'“”<>")).uppercased()
    }
}
