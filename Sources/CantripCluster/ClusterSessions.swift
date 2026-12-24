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
    CREATE TABLE IF NOT EXISTS repositories (key TEXT PRIMARY KEY, remote TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS repository_paths (key TEXT NOT NULL, device_id TEXT NOT NULL, path TEXT NOT NULL, PRIMARY KEY (key, device_id));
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
        try db.run("UPDATE sessions SET device_id = ?, epoch = epoch + 1 WHERE device_id = ?", [.text(coordinatorId ?? ""), .text(deviceId)])
        try db.run("DELETE FROM repository_paths WHERE device_id = ?", [.text(deviceId)])
    }

    /// Devices a benchmark or another exclusive job holds.
    public func exclusiveDevices(now: Int64) -> Set<String> {
        let prefix = "fleet-exclusive:"
        return Set(leases(now: now).filter { $0.resource.hasPrefix(prefix) }.map { String($0.resource.dropFirst(prefix.count)) })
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
