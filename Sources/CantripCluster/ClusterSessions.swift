import Foundation

// Which device runs a tab, and which repositories the devices share (design sections 6.1, 7.3 and 9).
// Mirrors sessions.ts. A row holds an opaque ID, a device and an epoch: never a title or any text.
// No row means the coordinator runs the tab, as before there was a cluster.

public struct SessionPlacement: Equatable, Sendable {
    public var id: String
    public var deviceId: String
    public var epoch: Int
    public var closed: Bool
}

/// One action outside a tab's device (a push, a deploy, a message). `key` is a hash; the text stays on the device.
public struct SessionIntent: Equatable, Sendable {
    public var id: String, deviceId: String, epoch: Int, kind: String, key: String, state: String, at: Int64
}

public struct RepositoryRemote: Codable, Equatable, Sendable {
    /// The same for every address of one repository: `host/owner/name`.
    public var key: String
    /// Where to clone from, without credentials.
    public var remote: String

    /// Nil for a folder on one device, which no other device can clone.
    public init?(_ text: String) {
        let url = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !url.utf8.contains(where: { $0 < 32 }), !url.hasPrefix("-") else { return nil }
        let host: String, path: String, prefix: String
        if let r = url.range(of: "://") {
            let scheme = url[..<r.lowerBound].lowercased()
            guard ["https", "http", "ssh", "git"].contains(scheme) else { return nil }
            var rest = String(url[r.upperBound...])
            var user = ""
            let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
            if let at = rest[..<authorityEnd].lastIndex(of: "@") {
                user = String(rest[..<at].split(separator: ":", omittingEmptySubsequences: false).first ?? "")
                rest = String(rest[rest.index(after: at)...])
            }
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            host = rest[..<slash].lowercased()
            path = String(rest[rest.index(after: slash)...])
            prefix = "\(scheme)://\(scheme == "ssh" && !user.isEmpty ? "\(user)@" : "")\(host)/"
        } else {
            guard let colon = url.firstIndex(of: ":"), !url[..<colon].contains("/") else { return nil }
            let authority = url[..<colon]
            let at = authority.lastIndex(of: "@")
            host = authority[(at.map { authority.index(after: $0) } ?? authority.startIndex)...].lowercased()
            path = String(url[url.index(after: colon)...])
            prefix = "\(at.map { "\(authority[..<$0])@" } ?? "")\(host):"
        }
        // `ext::command` and the like make git run something; one letter is a Windows drive.
        guard prefix.range(of: "^([a-z]+://)?([A-Za-z0-9._-]+@)?[a-z0-9.-]{2,}(:[0-9]+)?[:/]$", options: .regularExpression) != nil,
              !path.hasPrefix(":"), path.range(of: "[?#\\s\\\\]", options: .regularExpression) == nil else { return nil }
        var name = path
        while name.hasPrefix("/") { name.removeFirst() }
        while name.hasSuffix("/") { name.removeLast() }
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard !host.isEmpty, !name.isEmpty else { return nil }
        var plainHost = host
        if let port = plainHost.range(of: ":[0-9]+$", options: .regularExpression) { plainHost.removeSubrange(port) }
        // GitHub ignores case in names; other hosts may not.
        key = "\(plainHost)/\(plainHost == "github.com" ? name.lowercased() : name)"
        remote = prefix + path
    }
}

extension ClusterKernel {
    static let sessionTables = """
    CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, state TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS session_homes (id TEXT PRIMARY KEY, epoch INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS repositories (key TEXT PRIMARY KEY, remote TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS repository_paths (key TEXT NOT NULL, device_id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (key, device_id));
    CREATE TABLE IF NOT EXISTS intents (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, kind TEXT NOT NULL, key TEXT NOT NULL, state TEXT NOT NULL, at INTEGER NOT NULL);
    CREATE INDEX IF NOT EXISTS intents_by_session ON intents (session_id, state);
    """

    func sessionPlacement(from r: [String: ClusterSQLite.Value]) -> SessionPlacement {
        SessionPlacement(id: r["id"]!.string, deviceId: r["device_id"]!.string, epoch: Int(r["epoch"]!.int), closed: r["state"]!.string == "closed")
    }

    /// Where a tab runs. The coordinator, at epoch 0, until it is moved.
    public func session(_ id: String) -> SessionPlacement {
        ((try? db.rows("SELECT * FROM sessions WHERE id = ?", [.text(id)])) ?? []).first.map(sessionPlacement(from:))
            ?? SessionPlacement(id: id, deviceId: coordinatorId ?? "", epoch: 0, closed: false)
    }

    /// Open tabs that run on another device.
    public func placedSessions() -> [SessionPlacement] {
        ((try? db.rows("SELECT * FROM sessions WHERE state = 'open' AND device_id <> ? ORDER BY id", [.text(coordinatorId ?? "")])) ?? []).map(sessionPlacement(from:))
    }

    /// Hands a tab to another device: only from the device and epoch the caller saw, so of two moves one wins.
    /// The epoch rises, and what the old device still sends under the old one is refused.
    @discardableResult
    public func moveSession(_ id: String, from: String, to: String, epoch: Int) throws -> Int {
        try moveSession(id, from: from, to: to, epoch: epoch, lostSince: nil)
    }

    /// Gives a tab whose device is lost to another one, which starts from the copy sent at `shippedAt`.
    /// What the lost device began and never reported, or saw no result of, is `unknown`; what it finished after that copy is `known`.
    @discardableResult
    public func recoverSession(_ id: String, from: String, to: String, epoch: Int, shippedAt: Int64) throws -> Int {
        try moveSession(id, from: from, to: to, epoch: epoch, lostSince: shippedAt)
    }

    private func moveSession(_ id: String, from: String, to: String, epoch: Int, lostSince: Int64?) throws -> Int {
        guard id.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil else { throw ClusterError(code: "bad-session", message: "Malformed tab ID.") }
        try db.exec("BEGIN IMMEDIATE")
        do {
            let target = try liveDevice(to)
            let current = session(id)
            guard current.deviceId == from, current.epoch == epoch, !current.closed else {
                throw ClusterError(code: "stale-session", message: "This tab was moved or closed in the meantime.", status: 409)
            }
            guard to != from else { throw ClusterError(code: "same-device", message: "This tab already runs on \(target.name).", status: 409) }
            guard target.state == .ready else { throw ClusterError(code: "not-placeable", message: "\(target.name) takes no new work (\(target.state.rawValue)).", status: 409) }
            guard target.speaks else { throw ClusterError(code: "not-placeable", message: "Update Cantrip on \(target.name) first.", status: 409) }
            try db.run("INSERT INTO sessions (id, device_id, epoch, state) VALUES (?, ?, ?, 'open') ON CONFLICT(id) DO UPDATE SET device_id = excluded.device_id, epoch = excluded.epoch",
                       [.text(id), .text(to), .int(Int64(epoch + 1))])
            // What the coordinator keeps of the tab is from this epoch.
            if from == coordinatorId { try db.run("INSERT INTO session_homes (id, epoch) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET epoch = excluded.epoch", [.text(id), .int(Int64(epoch))]) }
            if let lostSince {
                try db.run("UPDATE intents SET state = 'known' WHERE session_id = ? AND state = 'done' AND at >= ?", [.text(id), .int(lostSince)])
                try db.run("UPDATE intents SET state = 'unknown' WHERE session_id = ? AND (state = 'open' OR state = 'ended' AND at >= ?)", [.text(id), .int(lostSince)])
            }
            try db.exec("COMMIT")
            return epoch + 1
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    /// Fencing: whoever acts for a tab must be the device that runs it now, under the newest epoch.
    public func checkSession(_ id: String, deviceId: String, epoch: Int) throws {
        let current = session(id)
        guard current.deviceId == deviceId, current.epoch == epoch, !current.closed else {
            throw ClusterError(code: "stale-session", message: "This tab no longer runs on this device.", status: 409)
        }
    }

    public func setSessionClosed(_ id: String, _ closed: Bool) throws {
        try db.run("UPDATE sessions SET state = ? WHERE id = ?", [.text(closed ? "closed" : "open"), .text(id)])
    }

    /// A removed device's tabs go back to the coordinator, one epoch on: it keeps what it had when they left.
    func returnSessions(of deviceId: String) throws {
        // Nothing done since is in that, by this device or by another one the tab was on before.
        let since = "session_id IN (SELECT id FROM sessions WHERE device_id = ?) AND epoch > COALESCE((SELECT epoch FROM session_homes WHERE session_homes.id = session_id), -1)"
        try db.run("UPDATE intents SET state = 'known' WHERE state = 'done' AND \(since)", [.text(deviceId)])
        try db.run("UPDATE intents SET state = 'unknown' WHERE state IN ('open', 'ended') AND \(since)", [.text(deviceId)])
        try db.run("UPDATE intents SET state = 'unknown' WHERE state = 'open' AND device_id = ?", [.text(deviceId)])
        try db.run("UPDATE sessions SET device_id = ?, epoch = epoch + 1 WHERE device_id = ?", [.text(coordinatorId ?? ""), .text(deviceId)])
        try db.run("DELETE FROM repository_paths WHERE device_id = ?", [.text(deviceId)])
    }

    /// Devices a benchmark or another exclusive job holds.
    public func exclusiveDevices(now: Int64) -> Set<String> {
        let prefix = "fleet-exclusive:"
        return Set(leases(now: now).filter { $0.resource.hasPrefix(prefix) }.map { String($0.resource.dropFirst(prefix.count)) })
    }

    // MARK: intents

    /// Says that a tab is about to act outside its device, before it does. Only from the device that
    /// runs the tab under its newest epoch: a lost runner gets no intent, so it doesn't act. Asked for
    /// twice with one ID, it is one. Returns the state of an earlier one that looks the same and may
    /// have happened already: `unknown` or `known`.
    public func beginIntent(_ id: String, session: String, deviceId: String, epoch: Int, kind: String, key: String, now: Int64) throws -> String? {
        guard id.range(of: "^[A-Za-z0-9-]{1,64}$", options: .regularExpression) != nil, key.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              kind.range(of: "^[a-z-]{1,32}$", options: .regularExpression) != nil else { throw ClusterError(code: "bad-intent", message: "Malformed action record.") }
        try checkSession(session, deviceId: deviceId, epoch: epoch)
        try db.run("DELETE FROM intents WHERE at < ? AND state NOT IN ('open', 'unknown', 'known')", [.int(now - 30 * 86_400_000)])
        try db.run("INSERT INTO intents (id, session_id, device_id, epoch, kind, key, state, at) VALUES (?, ?, ?, ?, ?, ?, 'open', ?) ON CONFLICT(id) DO NOTHING",
                   [.text(id), .text(session), .text(deviceId), .int(Int64(epoch)), .text(kind), .text(key), .int(now)])
        guard try db.rows("SELECT session_id FROM intents WHERE id = ?", [.text(id)]).first?["session_id"]?.string == session else {
            throw ClusterError(code: "bad-intent", message: "Malformed action record.") // Another tab's record.
        }
        return ((try? db.rows("SELECT state FROM intents WHERE session_id = ? AND key = ? AND state IN ('unknown', 'known') ORDER BY state DESC LIMIT 1", [.text(session), .text(key)])) ?? []).first?["state"]?.string
    }

    /// How it went: `done`, `failed`, or `ended` when its turn ended without a result. Only from the device it was written for.
    public func finishIntent(_ id: String, session: String, deviceId: String, state: String, now: Int64) throws {
        guard ["done", "failed", "ended"].contains(state) else { throw ClusterError(code: "bad-intent", message: "Malformed action record.") }
        guard let row = intents(session).first(where: { $0.id == id }), row.deviceId == deviceId, row.state == "open" else {
            throw ClusterError(code: "no-intent", message: "No open action with that ID.", status: 409)
        }
        try db.run("UPDATE intents SET state = ?, at = ? WHERE id = ?", [.text(state), .int(now), .text(id)])
        // The owner let it happen again: the earlier one is settled.
        if state == "done" { try db.run("UPDATE intents SET state = 'ended' WHERE session_id = ? AND key = ? AND state IN ('unknown', 'known')", [.text(session), .text(row.key)]) }
    }

    /// Whether something a lost or removed device did may still be done a second time.
    public func hasUnsettledIntents() -> Bool {
        ((try? db.rows("SELECT 1 AS one FROM intents WHERE state IN ('unknown', 'known') LIMIT 1", [])) ?? []).isEmpty == false
    }

    public func intents(_ session: String) -> [SessionIntent] {
        ((try? db.rows("SELECT * FROM intents WHERE session_id = ? ORDER BY at, id", [.text(session)])) ?? []).map {
            SessionIntent(id: $0["id"]!.string, deviceId: $0["device_id"]!.string, epoch: Int($0["epoch"]!.int), kind: $0["kind"]!.string, key: $0["key"]!.string, state: $0["state"]!.string, at: $0["at"]!.int)
        }
    }

    // MARK: repositories

    /// Remembers where a device has a repository. `remote` is stored without credentials.
    public func recordRepository(_ key: String, remote: String?, deviceId: String, path: String) throws {
        if let clean = remote.flatMap(RepositoryRemote.init)?.remote {
            try db.run("INSERT INTO repositories (key, remote) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET remote = excluded.remote", [.text(key), .text(clean)])
        }
        try db.run("INSERT INTO repository_paths (key, device_id, path) VALUES (?, ?, ?) ON CONFLICT(key, device_id) DO UPDATE SET path = excluded.path",
                   [.text(key), .text(deviceId), .text(path)])
    }

    public func repository(_ key: String) -> (remote: String?, paths: [String: String]) {
        let remote = ((try? db.rows("SELECT remote FROM repositories WHERE key = ?", [.text(key)])) ?? []).first?["remote"]?.string
        let rows = (try? db.rows("SELECT device_id, path FROM repository_paths WHERE key = ?", [.text(key)])) ?? []
        return (remote, Dictionary(uniqueKeysWithValues: rows.map { ($0["device_id"]!.string, $0["path"]!.string) }))
    }
}
