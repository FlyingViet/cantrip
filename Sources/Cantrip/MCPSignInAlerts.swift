import Foundation

/// Which sign-in problems were already alerted, so one state alerts once: the ten-minute refresh and
/// every tool call find the same expired sign-in again. Kept in a file, so a restart doesn't repeat
/// them either. A cause is forgotten once it's over, and then alerts again.
final class MCPSignInAlerts: @unchecked Sendable {
    enum Cause: Hashable {
        case locked
        /// macOS refuses the saved item.
        case unreadable
        /// The sign-in ran out, or there is none.
        case expired
        /// The server refuses a sign-in that is still current.
        case refused
        /// The server wants more scopes; other scopes are another cause.
        case access(String)

        init(message: String) {
            if message == MCPSecrets.Failure.locked.localizedDescription { self = .locked }
            else if message.contains("keychain") { self = .unreadable }
            else if message.contains("needs more access") { self = .access(message) }
            else if message.contains("refused the sign-in") { self = .refused }
            else { self = .expired }
        }

        var key: String {
            switch self {
            case .locked: "locked"
            case .unreadable: "unreadable"
            case .expired: "expired"
            case .refused: "refused"
            case .access(let message): "access: \(message)"
            }
        }
    }

    private let lock = NSLock()
    private let file: URL?
    private var alerted: [String: Set<String>]

    /// Without a file (tests), alerts are remembered until this object goes.
    init(file: URL? = nil) {
        self.file = file
        alerted = file.flatMap { try? PrivateFile.read([String: Set<String>].self, from: $0) } ?? [:]
    }

    /// Whether this is news; it isn't the next time.
    func isNew(_ server: String, _ cause: Cause) -> Bool {
        lock.withLock {
            guard alerted[server, default: []].insert(cause.key).inserted else { return false }
            save()
            return true
        }
    }

    /// These causes are over for `server`; nil means all of them.
    func forget(_ server: String, _ causes: Set<Cause>? = nil) {
        lock.withLock {
            guard let before = alerted[server] else { return }
            let left = causes.map { before.subtracting($0.map(\.key)) } ?? []
            guard left != before else { return }
            alerted[server] = left.isEmpty ? nil : left
            save()
        }
    }

    private func save() {
        guard let file else { return }
        do { try PrivateFile.write(alerted, to: file) } catch {
            Log.write("mcp: couldn't save which sign-in alerts were sent: \(error.localizedDescription)")
        }
    }
}
