import Foundation

// The coordination kernel with its local SQLite backing, macOS host (design sections 6.1,
// 10, 11, 13 and 19.5). Same schema and rules as kernel.ts, so a kernel file written by
// either host reads the same on the other. Opened only once a cluster exists.

public struct DeviceRecord: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var publicKey: String
    public var tier: DeviceTier
    public var roles: [ClusterRole]
    public var state: DeviceState
    public var owner: Bool
    public var capabilities: [String]
    public var probeJSON: String
    public var signins: [String: SigninState]
    public var proto: Int
    public var joinedAt: Int64
    public var lastSeen: Int64

    /// Whether this version and that device's understand each other. One that doesn't gets no work, but can still be upgraded.
    public var speaks: Bool { ClusterText.checkProtocol(local: ClusterProtocol.version, remote: proto, remoteName: name).isOK }
}

public struct JoinRequest: Equatable, Sendable {
    public var id: String
    public var deviceId: String
    public var name: String
    public var publicKey: String
    public var tier: DeviceTier
    public var requestedRoles: [ClusterRole]
    public var nonce: String
    public var tailnetNode: String
    public var code: String
    public var attempts: Int
    public var expiresAt: Int64
    public var proto: Int
    public var state: String
}

public struct LeaseGrant: Equatable, Sendable {
    public var resource: String
    public var holder: String
    public var deviceId: String
    public var generation: Int
    public var expiresAt: Int64
}

public struct DeployHold: Equatable, Sendable {
    public var id: String
    public var scope: String
    public var source: String
    public var reason: String
    public var until: Int64?
}

public struct SecretEnvelope: Codable, Equatable, Sendable {
    public var name: String
    public var version: Int
    public var scope: SecretScope
    public var nonce: String
    public var cipher: String
    public var sealed: [String: String]
    public var signerId: String
    public var signature: String
}

public struct AuditEntry: Codable, Equatable, Sendable {
    public var seq: Int
    public var prev: String
    public var secret: String
    public var version: Int
    public var device: String
    public var job: String
    public var at: Int64
    public var hash: String
    public var signature: String
}

public enum ClusterSecrets {
    public static func envelopeText(_ e: SecretEnvelope) throws -> String {
        let recipients = e.sealed.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            .map { "\($0):\(ClusterCrypto.hashHex(e.sealed[$0]!))" }
            .joined(separator: ",")
        return try ClusterText.secretEnvelope(name: e.name, version: e.version, scope: ClusterText.scope(e.scope),
                                              cipherHash: ClusterCrypto.hashHex("\(e.nonce).\(e.cipher)"),
                                              recipients: recipients, signerId: e.signerId)
    }

    /// Refuses a rollback, a bad signature or non-member signer (swap), and a reader outside the scope.
    public static func open(_ env: SecretEnvelope, reader: (id: String, key: DeviceKeyPair), signerKey: String?, seenVersion: Int) throws -> [UInt8] {
        if env.version < seenVersion {
            throw ClusterError(code: "rollback", message: "Secret \(env.name) was rolled back from version \(seenVersion) to \(env.version).", status: 409)
        }
        guard let signerKey else {
            throw ClusterError(code: "bad-signer", message: "Secret \(env.name) was written by a device that is not a member.", status: 409)
        }
        guard ClusterCrypto.verify(try envelopeText(env), signature: env.signature, publicKey: signerKey) else {
            throw ClusterError(code: "tampered", message: "Secret \(env.name) failed its signature check.", status: 409)
        }
        guard let sealedKey = env.sealed[reader.id] else {
            throw ClusterError(code: "out-of-scope", message: "This device is outside the scope of \(env.name).", status: 403)
        }
        guard var dataKey = ClusterCrypto.openSealed(sealedKey, device: reader.key) else {
            throw ClusterError(code: "out-of-scope", message: "This device cannot open \(env.name).", status: 403)
        }
        defer { ClusterCrypto.wipe(&dataKey) }
        guard let plain = ClusterCrypto.secretboxDecrypt(cipher: env.cipher, nonce: env.nonce, key: dataKey) else {
            throw ClusterError(code: "tampered", message: "Secret \(env.name) failed to decrypt.", status: 409)
        }
        return plain
    }
}

public final class ClusterKernel {
    public static let joinRequestTTL: Int64 = 5 * 60_000
    public static let codeAttempts = 3
    /// Setting keys that can make code run or widen what agents may do (design 19.2).
    public static let signedSettingPrefixes = ["agentPolicy", "mcp.", "hooks.", "skills.", "services.", "upgrade.", "permissionMode", "allowActions",
                                                "claudePermissionMode", "codexPermissionMode", "agyPermissionMode", "copilotAllowTools"]

    /// Raised with a table change, which takes two releases (design section 14.1): first both shapes are written
    /// and read, then the old one goes. So a kernel one step newer still works here, and two steps don't.
    public static let schema = 1

    let db: ClusterSQLite
    /// Set while this kernel's changes count only in the replicated store.
    var committer: StoreCommitter?
    public let path: String

    public static func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        db = try ClusterSQLite(path: path)
        if path != ":memory:" { chmod(path, 0o600) }
        try db.exec("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);")
        let schema = Int(meta("schema") ?? "") ?? 0
        guard schema <= Self.schema + 1 else {
            throw ClusterError(code: "newer-kernel", message: "This cluster's records were written by a newer Cantrip. Update Cantrip on this device.", status: 426)
        }
        if schema < Self.schema { try setMeta("schema", String(Self.schema)) }
        try db.exec("""
        CREATE TABLE IF NOT EXISTS devices (
          id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, tier TEXT NOT NULL,
          roles TEXT NOT NULL, state TEXT NOT NULL, owner INTEGER NOT NULL, capabilities TEXT NOT NULL,
          probe TEXT NOT NULL, signins TEXT NOT NULL, protocol INTEGER NOT NULL, joined_at INTEGER NOT NULL,
          last_seen INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS revoked_keys (public_key TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS join_requests (
          id TEXT PRIMARY KEY, device_id TEXT NOT NULL, name TEXT NOT NULL, public_key TEXT NOT NULL, tier TEXT NOT NULL,
          requested_roles TEXT NOT NULL, nonce TEXT NOT NULL, tailnet_node TEXT NOT NULL, code TEXT NOT NULL,
          attempts INTEGER NOT NULL, expires_at INTEGER NOT NULL, protocol INTEGER NOT NULL, state TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS used_nonces (nonce TEXT PRIMARY KEY, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS recovery_keys (public_key TEXT PRIMARY KEY, created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS leases (resource TEXT PRIMARY KEY, holder TEXT NOT NULL, device_id TEXT NOT NULL, generation INTEGER NOT NULL, expires_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS lease_generations (resource TEXT PRIMARY KEY, generation INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS holds (id TEXT PRIMARY KEY, scope TEXT NOT NULL, source TEXT NOT NULL, reason TEXT NOT NULL, until INTEGER);
        CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, state TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS drains (device_id TEXT PRIMARY KEY, deadline INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS secrets (name TEXT PRIMARY KEY, envelope TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS seen_versions (device_id TEXT NOT NULL, name TEXT NOT NULL, version INTEGER NOT NULL, PRIMARY KEY (device_id, name));
        CREATE TABLE IF NOT EXISTS audit (seq INTEGER PRIMARY KEY, prev TEXT NOT NULL, secret TEXT NOT NULL, version INTEGER NOT NULL,
          device TEXT NOT NULL, job TEXT NOT NULL, at INTEGER NOT NULL, hash TEXT NOT NULL, signature TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, signer TEXT, signature TEXT, revision INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS blobs (hash TEXT PRIMARY KEY, body TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS approvers (id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, nonce TEXT NOT NULL,
          signer TEXT NOT NULL, signature TEXT NOT NULL, created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS approver_requests (id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL, nonce TEXT NOT NULL, expires_at INTEGER NOT NULL,
          attested INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS device_settings (device_id TEXT PRIMARY KEY, manifest TEXT NOT NULL, revision TEXT NOT NULL, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS device_commands (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, body TEXT NOT NULL, result TEXT, expires_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS attached_workers (id TEXT PRIMARY KEY, entry TEXT NOT NULL, source TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS role_grants (device_id TEXT PRIMARY KEY, public_key TEXT NOT NULL, roles TEXT NOT NULL, epoch INTEGER NOT NULL, signer TEXT NOT NULL, signature TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS clients (id TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, via TEXT NOT NULL, main INTEGER NOT NULL, push TEXT,
          created_at INTEGER NOT NULL, revoked_at INTEGER);
        """)
        try db.exec(Self.sessionTables)
        try db.exec(Self.serviceTables)
        // A kernel from before phones could prove themselves.
        if try !db.rows("PRAGMA table_info(approver_requests)").contains(where: { $0["name"]?.string == "attested" }) {
            try db.run("ALTER TABLE approver_requests ADD COLUMN attested INTEGER NOT NULL DEFAULT 0")
        }
        // The coordinator's own, whose changes count only with a majority: nothing changes before `attach`.
        if isReplicated, copied == nil { db.hooks = (begin: { throw KernelStore.unavailable }, commit: { throw KernelStore.unavailable }) }
    }

    // MARK: meta

    func meta(_ key: String) -> String? {
        (try? db.rows("SELECT value FROM meta WHERE key = ?", [.text(key)]))?.first?["value"]?.string
    }

    func setMeta(_ key: String, _ value: String) throws {
        try db.run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [.text(key), .text(value)])
    }

    public var clusterId: String? { meta("cluster_id") }
    public var clusterName: String { meta("cluster_name") ?? "Cantrip" }
    public var coordinatorId: String? { meta("coordinator") }
    /// New tabs may start on whichever device suits them best. Off until the owner turns it on.
    public var autoPlace: Bool { meta("auto_place") == "1" }
    public func setAutoPlace(_ on: Bool) throws { try setMeta("auto_place", on ? "1" : "0") }
    public var epoch: Int { Int(meta("membership_epoch") ?? "0") ?? 0 }
    public var settingsRevision: Int { Int(meta("settings_revision") ?? "0") ?? 0 }

    @discardableResult
    func bumpEpoch() throws -> Int {
        let next = epoch + 1
        try setMeta("membership_epoch", String(next))
        return next
    }

    @discardableResult
    public func found(clusterName: String, id: String, name: String, publicKey: String, capabilities: [String], now: Int64) throws -> DeviceRecord {
        if clusterId != nil { throw ClusterError(code: "exists", message: "This device already belongs to a cluster.") }
        try setMeta("cluster_id", UUID().uuidString.lowercased())
        try setMeta("cluster_name", clusterName)
        try setMeta("membership_epoch", "1")
        try setMeta("coordinator", id)
        let record = DeviceRecord(id: id, name: name, publicKey: publicKey, tier: .member, roles: DeviceTier.member.allowedRoles,
                                  state: .ready, owner: true, capabilities: ClusterCapabilities.sanitize(capabilities, tier: .member),
                                  probeJSON: "{}", signins: [:], proto: ClusterProtocol.version, joinedAt: now, lastSeen: now)
        try insert(record)
        return record
    }

    // MARK: devices

    static func json<T: Encodable>(_ v: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        return (try? String(data: enc.encode(v), encoding: .utf8)) ?? "null"
    }

    static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(text.utf8))
    }

    func insert(_ d: DeviceRecord) throws {
        try db.run("""
        INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [.text(d.id), .text(d.name), .text(d.publicKey), .text(d.tier.rawValue), .text(Self.json(d.roles.map(\.rawValue))),
              .text(d.state.rawValue), .int(d.owner ? 1 : 0), .text(Self.json(d.capabilities)), .text(d.probeJSON),
              .text(Self.json(d.signins.mapValues(\.rawValue))), .int(Int64(d.proto)), .int(d.joinedAt), .int(d.lastSeen)])
    }

    func device(from r: [String: ClusterSQLite.Value]) -> DeviceRecord? {
        guard let tier = DeviceTier(rawValue: r["tier"]?.string ?? ""), let state = DeviceState(rawValue: r["state"]?.string ?? "") else { return nil }
        let roles = (Self.decode([String].self, r["roles"]?.string ?? "[]") ?? []).compactMap(ClusterRole.init(rawValue:))
        let signins = (Self.decode([String: String].self, r["signins"]?.string ?? "{}") ?? [:]).compactMapValues(SigninState.init(rawValue:))
        return DeviceRecord(id: r["id"]!.string, name: r["name"]!.string, publicKey: r["public_key"]!.string, tier: tier, roles: roles,
                            state: state, owner: r["owner"]?.int == 1, capabilities: Self.decode([String].self, r["capabilities"]?.string ?? "[]") ?? [],
                            probeJSON: r["probe"]?.string ?? "{}", signins: signins, proto: Int(r["protocol"]?.int ?? 0),
                            joinedAt: r["joined_at"]?.int ?? 0, lastSeen: r["last_seen"]?.int ?? 0)
    }

    public func devices(includeRemoved: Bool = false) -> [DeviceRecord] {
        ((try? db.rows("SELECT * FROM devices ORDER BY joined_at, id")) ?? []).compactMap(device(from:))
            .filter { includeRemoved || $0.state != .removed }
    }

    public func device(_ id: String) -> DeviceRecord? {
        ((try? db.rows("SELECT * FROM devices WHERE id = ?", [.text(id)])) ?? []).first.flatMap(device(from:))
    }

    public func isKeyRevoked(_ publicKey: String) -> Bool {
        !((try? db.rows("SELECT 1 FROM revoked_keys WHERE public_key = ?", [.text(publicKey)])) ?? []).isEmpty
    }

    public func revokedKeys() -> [String] {
        ((try? db.rows("SELECT public_key FROM revoked_keys ORDER BY public_key")) ?? []).map { $0["public_key"]!.string }
    }

    public func liveDevice(_ id: String) throws -> DeviceRecord {
        guard let d = device(id), d.state != .removed else {
            throw ClusterError(code: "unknown-device", message: "No current member named \(id).", status: 404)
        }
        return d
    }

    func setState(_ id: String, _ state: DeviceState) throws {
        try db.run("UPDATE devices SET state = ? WHERE id = ?", [.text(state.rawValue), .text(id)])
    }

    /// Records a probe. Capabilities pass through the tier filter, so a Linux member cannot claim signing or a backend.
    @discardableResult
    public func recordProbe(_ id: String, capabilities: [String], signins: [String: SigninState], detailsJSON: String, proto: Int, now: Int64) throws -> DeviceRecord {
        let d = try liveDevice(id)
        let caps = ClusterCapabilities.sanitize(capabilities, tier: d.tier)
        let s = d.tier == .member ? signins : [:]
        try db.run("UPDATE devices SET capabilities = ?, signins = ?, probe = ?, protocol = ?, last_seen = ? WHERE id = ?",
                   [.text(Self.json(caps)), .text(Self.json(s.mapValues(\.rawValue))), .text(detailsJSON), .int(Int64(proto)), .int(now), .text(id)])
        return device(id)!
    }

    @discardableResult
    public func cordon(_ id: String) throws -> DeviceRecord {
        let d = try liveDevice(id)
        if d.state == .ready || d.state == .canary { try setState(id, .cordoned) }
        return device(id)!
    }

    @discardableResult
    public func uncordon(_ id: String) throws -> DeviceRecord {
        let d = try liveDevice(id)
        if d.state == .cordoned || d.state == .drained {
            try setState(id, .ready)
            try db.run("DELETE FROM drains WHERE device_id = ?", [.text(id)])
        }
        return device(id)!
    }

    // MARK: jobs and drain

    public func startJob(_ deviceId: String, jobId: String = UUID().uuidString) throws {
        let d = try liveDevice(deviceId)
        guard d.state == .ready || d.state == .canary else {
            throw ClusterError(code: "not-placeable", message: "\(d.name) takes no new work (\(d.state.rawValue)).", status: 409)
        }
        try db.run("INSERT INTO jobs (id, device_id, state) VALUES (?, ?, 'running')", [.text(jobId), .text(deviceId)])
    }

    public func finishJob(_ jobId: String) throws {
        try db.run("UPDATE jobs SET state = 'done' WHERE id = ? AND state = 'running'", [.text(jobId)])
    }

    public func runningJobs(_ deviceId: String) -> [String] {
        ((try? db.rows("SELECT id FROM jobs WHERE device_id = ? AND state = 'running'", [.text(deviceId)])) ?? []).map { $0["id"]!.string }
    }

    @discardableResult
    public func drain(_ id: String, deadline: Int64, now: Int64) throws -> DeviceRecord {
        _ = try liveDevice(id)
        try setState(id, .draining)
        try db.run("INSERT INTO drains (device_id, deadline) VALUES (?, ?) ON CONFLICT(device_id) DO UPDATE SET deadline = excluded.deadline", [.text(id), .int(deadline)])
        try db.run("DELETE FROM leases WHERE device_id = ?", [.text(id)])
        try tick(now)
        return device(id)!
    }

    public func tick(_ now: Int64) throws {
        for row in try db.rows("SELECT device_id, deadline FROM drains") {
            let id = row["device_id"]!.string
            guard let d = device(id), d.state == .draining else { continue }
            if now >= row["deadline"]!.int {
                try db.run("UPDATE jobs SET state = 'cancelled' WHERE device_id = ? AND state = 'running'", [.text(id)])
                try releaseServices(of: id, now: now, detail: "")
            }
            // Its services and its tabs leave first; the coordinator moves them (`ServiceKeeper`, `TabMoves`). A tab that can't leave in time stays there.
            let tabsLeft = now < row["deadline"]!.int && placedSessions().contains { $0.deviceId == id }
            if runningJobs(id).isEmpty, !hasServices(id), !tabsLeft { try setState(id, .drained) }
        }
        try db.run("DELETE FROM leases WHERE expires_at <= ?", [.int(now)])
        try db.run("DELETE FROM holds WHERE until <= ?", [.int(now)])
        try pruneLog()
    }

    // MARK: join, approval, removal

    public func requestJoin(deviceId: String, name: String, publicKey: String, tier: DeviceTier, requestedRoles: [ClusterRole],
                            nonce: String, tailnetNode: String?, proto: Int, now: Int64, adopted: (id: String, code: String, expiresAt: Int64)? = nil) throws -> JoinRequest {
        guard clusterId != nil else { throw ClusterError(code: "no-cluster", message: "This device is not a coordinator.", status: 404) }
        if case .refused(let message) = ClusterText.checkProtocol(local: ClusterProtocol.version, remote: proto, remoteName: name.isEmpty ? deviceId : name) {
            throw ClusterError(code: "protocol", message: message, status: 426)
        }
        if isKeyRevoked(publicKey) {
            throw ClusterError(code: "revoked-key", message: "This device key was revoked. Remove the device's cluster data and create a new key.", status: 403)
        }
        guard deviceId.range(of: "^[A-Za-z0-9._-]{1,64}$", options: .regularExpression) != nil else {
            throw ClusterError(code: "bad-id", message: "Device ID must be 1-64 letters, digits, dot, dash or underscore.")
        }
        guard ClusterCrypto.bytes(publicKey)?.count == 32 else { throw ClusterError(code: "bad-key", message: "Malformed device key.") }
        if let existing = device(deviceId), existing.state != .removed {
            throw ClusterError(code: "exists", message: "\(deviceId) is already a member.", status: 409)
        }
        try db.run("UPDATE join_requests SET state = 'expired' WHERE device_id = ? AND state = 'pending'", [.text(deviceId)])
        let recent = try db.rows("SELECT COUNT(*) AS n FROM join_requests WHERE expires_at > ?", [.int(now - Self.joinRequestTTL)])
        if (recent.first?["n"]?.int ?? 0) >= 20 {
            throw ClusterError(code: "rate-limited", message: "Too many join requests. Try again in a few minutes.", status: 429)
        }
        let code = adopted?.code ?? String(format: "%06d", Int.random(in: 0..<1_000_000))
        let request = JoinRequest(id: adopted?.id ?? UUID().uuidString.lowercased(), deviceId: deviceId, name: Self.plainName(name), publicKey: publicKey,
                                  tier: tier, requestedRoles: requestedRoles.filter { tier.allowedRoles.contains($0) }, nonce: nonce,
                                  tailnetNode: tailnetNode ?? "", code: code, attempts: 0, expiresAt: adopted?.expiresAt ?? now + Self.joinRequestTTL,
                                  proto: proto, state: "pending")
        try db.run("""
        INSERT INTO join_requests (id, device_id, name, public_key, tier, requested_roles, nonce, tailnet_node, code, attempts, expires_at, protocol, state)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, 'pending')
        """, [.text(request.id), .text(deviceId), .text(request.name), .text(publicKey), .text(tier.rawValue),
              .text(Self.json(request.requestedRoles.map(\.rawValue))), .text(nonce), .text(request.tailnetNode), .text(code),
              .int(request.expiresAt), .int(Int64(proto))])
        return request
    }

    public func joinRequest(_ id: String) -> JoinRequest? {
        guard let r = ((try? db.rows("SELECT * FROM join_requests WHERE id = ?", [.text(id)])) ?? []).first,
              let tier = DeviceTier(rawValue: r["tier"]!.string) else { return nil }
        return JoinRequest(id: r["id"]!.string, deviceId: r["device_id"]!.string, name: r["name"]!.string, publicKey: r["public_key"]!.string,
                           tier: tier, requestedRoles: (Self.decode([String].self, r["requested_roles"]!.string) ?? []).compactMap(ClusterRole.init(rawValue:)),
                           nonce: r["nonce"]!.string, tailnetNode: r["tailnet_node"]!.string, code: r["code"]!.string,
                           attempts: Int(r["attempts"]!.int), expiresAt: r["expires_at"]!.int, proto: Int(r["protocol"]!.int), state: r["state"]!.string)
    }

    public func pendingRequests(now: Int64) -> [JoinRequest] {
        ((try? db.rows("SELECT id FROM join_requests WHERE state = 'pending' AND expires_at > ? ORDER BY expires_at", [.int(now)])) ?? [])
            .compactMap { joinRequest($0["id"]!.string) }
    }

    /// Current owner devices and registered recovery keys may sign approvals and removals.
    func approverKey(_ signerId: String) -> String? {
        if signerId.hasPrefix("recovery:") {
            let key = String(signerId.dropFirst("recovery:".count))
            return ((try? db.rows("SELECT 1 FROM recovery_keys WHERE public_key = ?", [.text(key)])) ?? []).isEmpty ? nil : key
        }
        if signerId.hasPrefix(Self.clientPrefix) {
            guard let a = approver(signerId), !isKeyRevoked(a.publicKey) else { return nil }
            return a.publicKey
        }
        guard let d = device(signerId), d.owner, d.state != .removed, !isKeyRevoked(d.publicKey) else { return nil }
        return d.publicKey
    }

    public func approvalFor(_ r: JoinRequest, signerId: String, roles: [ClusterRole], now: Int64, code: String = "") -> JoinApproval {
        JoinApproval(requestId: r.id, publicKey: r.publicKey, tailnetNode: r.tailnetNode, tier: r.tier, roles: roles.sorted(),
                     nonce: r.nonce, expiresAt: min(r.expiresAt, now + Self.joinRequestTTL), code: code, signerId: signerId)
    }

    func nonceUsed(_ nonce: String) -> Bool {
        !((try? db.rows("SELECT 1 FROM used_nonces WHERE nonce = ?", [.text(nonce)])) ?? []).isEmpty
    }

    /// A current owner device signed exactly this, and it wasn't used before. An adoption checks this before
    /// it contacts the new device, so nobody else can spend a guess at its code.
    public func checkSigned(_ approval: JoinApproval) throws {
        if nonceUsed(approval.nonce) { throw ClusterError(code: "replayed", message: "This approval was already used.", status: 403) }
        guard let signerKey = approverKey(approval.signerId) else {
            throw ClusterError(code: "bad-approver", message: "The approval is not from a current owner device.", status: 403)
        }
        guard ClusterCrypto.verify(try ClusterText.approval(approval), signature: approval.signature, publicKey: signerKey) else {
            throw ClusterError(code: "bad-signature", message: "The approval signature does not verify.", status: 403)
        }
    }

    /// Admits a device only with a valid, unexpired, unreplayed approval signed by a current owner device.
    @discardableResult
    public func admit(_ approval: JoinApproval?, now: Int64) throws -> DeviceRecord {
        guard let approval else { throw ClusterError(code: "no-approval", message: "A join needs an approval from a paired owner device.", status: 403) }
        guard let request = joinRequest(approval.requestId), request.state == "pending" else {
            if nonceUsed(approval.nonce) { throw ClusterError(code: "replayed", message: "This approval was already used.", status: 403) }
            throw ClusterError(code: "no-request", message: "No pending join request matches this approval.", status: 404)
        }
        if now > request.expiresAt {
            try db.run("UPDATE join_requests SET state = 'expired' WHERE id = ?", [.text(request.id)])
            throw ClusterError(code: "expired", message: "The join request expired. Start the join again.", status: 410)
        }
        try checkSigned(approval)
        guard approval.publicKey == request.publicKey, approval.tailnetNode == request.tailnetNode,
              approval.nonce == request.nonce, approval.tier == request.tier else {
            throw ClusterError(code: "mismatch", message: "The approval was signed for a different request.", status: 403)
        }
        if now > approval.expiresAt { throw ClusterError(code: "expired", message: "The approval expired.", status: 410) }
        for role in approval.roles where !request.tier.allowedRoles.contains(role) || !request.requestedRoles.contains(role) {
            throw ClusterError(code: "widened", message: "The approval grants \(role.rawValue), which this \(request.tier.rawValue) request did not ask for or may not hold.", status: 403)
        }
        if request.tailnetNode.isEmpty, approval.code != request.code {
            let attempts = request.attempts + 1
            try db.run("UPDATE join_requests SET attempts = ?, state = ? WHERE id = ?",
                       [.int(Int64(attempts)), .text(attempts >= Self.codeAttempts ? "refused" : "pending"), .text(request.id)])
            throw ClusterError(code: "wrong-code", message: attempts >= Self.codeAttempts ? "Wrong code three times; the request was refused." : "Wrong code.", status: 403)
        }
        if isKeyRevoked(request.publicKey) { throw ClusterError(code: "revoked-key", message: "This device key was revoked.", status: 403) }
        try db.run("INSERT INTO used_nonces (nonce, at) VALUES (?, ?)", [.text(approval.nonce), .int(now)])
        try db.run("UPDATE join_requests SET state = 'admitted' WHERE id = ?", [.text(request.id)])
        try db.run("DELETE FROM devices WHERE id = ? AND state = 'removed'", [.text(request.deviceId)])
        let record = DeviceRecord(id: request.deviceId, name: request.name, publicKey: request.publicKey, tier: request.tier,
                                  roles: approval.roles.sorted(), state: .ready, owner: false, capabilities: [], probeJSON: "{}",
                                  signins: [:], proto: request.proto, joinedAt: now, lastSeen: now)
        try insert(record)
        try bumpEpoch()
        return record
    }

    /// Revokes the device's key, raises the epoch, cancels its work and lists the secrets it could read for rotation.
    @discardableResult
    public func remove(_ id: String, signerId: String, signature: String, lost: Bool, now: Int64) throws -> (device: DeviceRecord, rotate: [String]) {
        let d = try liveDevice(id)
        guard let signerKey = approverKey(signerId) else {
            throw ClusterError(code: "bad-approver", message: "Removal must be signed by a current owner device or the recovery key.", status: 403)
        }
        let text = try ClusterText.removal(deviceId: id, publicKey: d.publicKey, epoch: epoch, signerId: signerId, lost: lost)
        guard ClusterCrypto.verify(text, signature: signature, publicKey: signerKey) else {
            throw ClusterError(code: "bad-signature", message: "The removal signature does not verify.", status: 403)
        }
        if d.owner, devices().filter(\.owner).count == 1, !signerId.hasPrefix("recovery:") {
            throw ClusterError(code: "last-owner", message: "This is the last owner device. Dissolve the cluster or use the recovery key.", status: 409)
        }
        let newEpoch = try bumpEpoch()
        try db.run("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)",
                   [.text(d.publicKey), .text(id), .int(Int64(newEpoch)), .int(now)])
        try dropDevice(id, now: now)
        let rotate = envelopes().filter { $0.sealed[id] != nil }.map(\.name)
        return (device(id)!, rotate)
    }

    /// What a removed device had: its work, its tabs, its services, and its say in who coordinates.
    func dropDevice(_ id: String, now: Int64) throws {
        try db.run("UPDATE jobs SET state = 'cancelled' WHERE device_id = ? AND state = 'running'", [.text(id)])
        try db.run("DELETE FROM leases WHERE device_id = ?", [.text(id)])
        try returnSessions(of: id)
        try releaseServices(of: id, now: now, detail: "")
        try setState(id, .removed)
        try db.run("DELETE FROM device_settings WHERE device_id = ?", [.text(id)])
        try db.run("DELETE FROM device_commands WHERE device_id = ?", [.text(id)])
        try db.run("DELETE FROM role_grants WHERE device_id = ?", [.text(id)])
        if meta("standby") == id { try setStandby(nil) }
        if preferredCoordinator == id { try setMeta("coordinator.preferred", "") }
        // It votes no more. The coordinator's next step takes it off the voters' list (`VoterChange.next`).
        let voters = wantedVoters
        if voters.contains(id) { try setMeta("voters.want", Self.json(voters.count > 3 ? voters.filter { $0 != id } : [])) }
    }

    public func addRecoveryKey(_ publicKey: String, now: Int64) throws {
        try db.run("INSERT OR IGNORE INTO recovery_keys (public_key, created_at) VALUES (?, ?)", [.text(publicKey), .int(now)])
    }

    public var hasRecoveryKey: Bool {
        !((try? db.rows("SELECT 1 FROM recovery_keys LIMIT 1")) ?? []).isEmpty
    }

    /// Verifies a signed member request; refuses removed devices and revoked keys.
    @discardableResult
    public func authenticate(_ deviceId: String, text: String, signature: String, now: Int64) throws -> DeviceRecord {
        guard let d = device(deviceId), d.state != .removed, !isKeyRevoked(d.publicKey) else {
            throw ClusterError(code: "revoked", message: "This device is not a member of the cluster.", status: 401)
        }
        guard ClusterCrypto.verify(text, signature: signature, publicKey: d.publicKey) else {
            throw ClusterError(code: "bad-signature", message: "Request signature does not verify.", status: 401)
        }
        try db.run("UPDATE devices SET last_seen = ? WHERE id = ?", [.int(now), .text(deviceId)])
        return d
    }

    // MARK: leases with generations

    public enum LeaseResult: Equatable { case granted(LeaseGrant), held(LeaseGrant) }

    public func acquireLease(_ resource: String, holder: String, deviceId: String, ttlMs: Int64, now: Int64) throws -> LeaseResult {
        try tick(now)
        if let cur = lease(resource), cur.expiresAt > now, cur.holder != holder { return .held(cur) }
        let current = try db.rows("SELECT generation FROM lease_generations WHERE resource = ?", [.text(resource)]).first?["generation"]?.int ?? 0
        let generation = Int(current) + 1
        try db.run("INSERT INTO lease_generations (resource, generation) VALUES (?, ?) ON CONFLICT(resource) DO UPDATE SET generation = excluded.generation",
                   [.text(resource), .int(Int64(generation))])
        let grant = LeaseGrant(resource: resource, holder: holder, deviceId: deviceId, generation: generation, expiresAt: now + ttlMs)
        try db.run("""
        INSERT INTO leases (resource, holder, device_id, generation, expires_at) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(resource) DO UPDATE SET holder = excluded.holder, device_id = excluded.device_id, generation = excluded.generation, expires_at = excluded.expires_at
        """, [.text(resource), .text(holder), .text(deviceId), .int(Int64(generation)), .int(grant.expiresAt)])
        return .granted(grant)
    }

    public func lease(_ resource: String) -> LeaseGrant? {
        guard let r = ((try? db.rows("SELECT * FROM leases WHERE resource = ?", [.text(resource)])) ?? []).first else { return nil }
        return LeaseGrant(resource: resource, holder: r["holder"]!.string, deviceId: r["device_id"]!.string,
                          generation: Int(r["generation"]!.int), expiresAt: r["expires_at"]!.int)
    }

    public func leases(now: Int64) -> [LeaseGrant] {
        try? tick(now)
        return ((try? db.rows("SELECT resource FROM leases WHERE expires_at > ? ORDER BY resource", [.int(now)])) ?? []).compactMap { lease($0["resource"]!.string) }
    }

    /// Fencing: an action under a lease must carry the newest generation of an unexpired lease.
    public func checkLease(_ resource: String, generation: Int, now: Int64) throws {
        let newest = Int(try db.rows("SELECT generation FROM lease_generations WHERE resource = ?", [.text(resource)]).first?["generation"]?.int ?? 0)
        if generation < newest {
            throw ClusterError(code: "stale-generation", message: "Stale lease generation \(generation); the newest is \(newest).", status: 409)
        }
        guard let cur = lease(resource), cur.generation == generation, cur.expiresAt > now else {
            throw ClusterError(code: "no-lease", message: "The lease is not held.", status: 409)
        }
    }

    public func releaseLease(_ resource: String, generation: Int) throws {
        try db.run("DELETE FROM leases WHERE resource = ? AND generation = ?", [.text(resource), .int(Int64(generation))])
    }

    // MARK: deploy holds

    @discardableResult
    public func setHold(scope: String, source: String, reason: String, until: Int64?) throws -> DeployHold {
        guard scope == "cluster" || scope == "role:coordinator" || scope.range(of: "^device:[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw ClusterError(code: "bad-scope", message: "Hold scope is cluster, device:<id> or role:coordinator.")
        }
        let hold = DeployHold(id: UUID().uuidString.lowercased(), scope: scope, source: source, reason: reason, until: until)
        try db.run("INSERT INTO holds (id, scope, source, reason, until) VALUES (?, ?, ?, ?, ?)",
                   [.text(hold.id), .text(scope), .text(source), .text(reason), until.map { .int($0) } ?? .null])
        return hold
    }

    public func liftHold(_ id: String) throws {
        try db.run("DELETE FROM holds WHERE id = ?", [.text(id)])
    }

    public func holds(now: Int64) -> [DeployHold] {
        // Only a read: it must also be right while nothing can change.
        return ((try? db.rows("SELECT * FROM holds WHERE until IS NULL OR until > ? ORDER BY scope, id", [.int(now)])) ?? []).map {
            DeployHold(id: $0["id"]!.string, scope: $0["scope"]!.string, source: $0["source"]!.string, reason: $0["reason"]!.string,
                       until: $0["until"]!.isNull ? nil : $0["until"]!.int)
        }
    }

    public func holdsFor(_ deviceId: String, now: Int64) -> [DeployHold] {
        let isCoordinator = coordinatorId == deviceId
        return holds(now: now).filter { $0.scope == "cluster" || $0.scope == "device:\(deviceId)" || ($0.scope == "role:coordinator" && isCoordinator) }
    }

    // MARK: placement view

    public func placementView() -> [PlacementDevice] {
        devices().map { d in
            let probe = (try? JSONSerialization.jsonObject(with: Data(d.probeJSON.utf8))) as? [String: Any] ?? [:]
            func num(_ k: String, _ fallback: Double) -> Double { (probe[k] as? NSNumber)?.doubleValue ?? fallback }
            return PlacementDevice(id: d.id, tier: d.tier, state: d.speaks ? d.state : .cordoned, roles: d.roles, capabilities: d.capabilities, signins: d.signins,
                                   freeRamGB: num("freeRamGB", 0), totalRamGB: num("totalRamGB", 0),
                                   slotsFree: Int(num("slotsFree", 1)) - runningJobs(d.id).count, slotsTotal: Int(num("slotsTotal", 1)))
        }
    }

    // MARK: sealed secret store

    /// `allMembers` never includes a Linux member; it is in a scope only by ID or the `linux-member` role.
    public func resolveScope(_ scope: SecretScope) -> [DeviceRecord] {
        var out: [String: DeviceRecord] = [:]
        for d in devices() where d.state != .removed && d.tier != .witness { // A witness is given no secret, not even by name.
            if scope.devices?.contains(d.id) == true { out[d.id] = d }
            if scope.allMembers == true, d.tier == .member { out[d.id] = d }
            for role in scope.roles ?? [] where role == d.tier.rawValue || d.roles.map(\.rawValue).contains(role) || d.capabilities.contains(role) {
                if d.tier == .linuxMember, role != DeviceTier.linuxMember.rawValue { continue }
                out[d.id] = d
            }
        }
        return out.values.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }
    }

    func envelopes() -> [SecretEnvelope] {
        ((try? db.rows("SELECT envelope FROM secrets ORDER BY name")) ?? []).compactMap { Self.decode(SecretEnvelope.self, $0["envelope"]!.string) }
    }

    public func envelope(_ name: String) -> SecretEnvelope? {
        ((try? db.rows("SELECT envelope FROM secrets WHERE name = ?", [.text(name)])) ?? []).first.flatMap { Self.decode(SecretEnvelope.self, $0["envelope"]!.string) }
    }

    public struct SecretSummary: Equatable { public var name: String; public var version: Int; public var scope: SecretScope; public var recipients: [String]; public var pending: [String] }

    /// Names, scopes and versions only; values are never listed.
    public func secretList() -> [SecretSummary] {
        envelopes().map { e in
            let want = resolveScope(e.scope).map(\.id)
            return SecretSummary(name: e.name, version: e.version, scope: e.scope, recipients: e.sealed.keys.sorted(), pending: want.filter { e.sealed[$0] == nil })
        }
    }

    @discardableResult
    public func putSecret(_ name: String, value: [UInt8], scope: SecretScope, writer: (id: String, key: DeviceKeyPair)) throws -> SecretEnvelope {
        guard name.range(of: "^[A-Za-z0-9._-]{1,128}$", options: .regularExpression) != nil else {
            throw ClusterError(code: "bad-name", message: "Secret names are letters, digits, dot, dash and underscore.")
        }
        let w = try liveDevice(writer.id)
        guard w.publicKey == writer.key.publicKey else { throw ClusterError(code: "bad-writer", message: "Writer key does not match its record.", status: 403) }
        let recipients = resolveScope(scope)
        guard w.owner || recipients.contains(where: { $0.id == w.id }) else {
            throw ClusterError(code: "out-of-scope", message: "Only an owner or a device in scope may write this secret.", status: 403)
        }
        let version = (envelope(name)?.version ?? 0) + 1
        var dataKey = ClusterCrypto.randomKey()
        defer { ClusterCrypto.wipe(&dataKey) }
        let box = ClusterCrypto.secretboxEncrypt(value, key: dataKey)
        var sealed: [String: String] = [:]
        for d in recipients {
            guard let s = ClusterCrypto.seal(dataKey, to: d.publicKey) else { throw ClusterError(code: "seal", message: "Could not seal to \(d.id).", status: 500) }
            sealed[d.id] = s
        }
        var env = SecretEnvelope(name: name, version: version, scope: scope, nonce: box.nonce, cipher: box.cipher, sealed: sealed, signerId: w.id, signature: "")
        env.signature = ClusterCrypto.sign(try ClusterSecrets.envelopeText(env), secretKey: writer.key.secretKey)
        try db.run("INSERT INTO secrets (name, envelope) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET envelope = excluded.envelope", [.text(name), .text(Self.json(env))])
        return env
    }

    public func openSecret(_ name: String, reader: (id: String, key: DeviceKeyPair), envelope given: SecretEnvelope? = nil) throws -> [UInt8] {
        guard let env = given ?? envelope(name) else { throw ClusterError(code: "no-secret", message: "No secret named \(name).", status: 404) }
        let seen = Int(try db.rows("SELECT version FROM seen_versions WHERE device_id = ? AND name = ?", [.text(reader.id), .text(name)]).first?["version"]?.int ?? 0)
        let signer = device(env.signerId)
        let signerKey = (signer == nil || signer!.state == .removed || isKeyRevoked(signer!.publicKey)) ? nil : signer!.publicKey
        let plain = try ClusterSecrets.open(env, reader: reader, signerKey: signerKey, seenVersion: seen)
        try db.run("INSERT INTO seen_versions (device_id, name, version) VALUES (?, ?, ?) ON CONFLICT(device_id, name) DO UPDATE SET version = MAX(version, excluded.version)",
                   [.text(reader.id), .text(name), .int(Int64(env.version))])
        return plain
    }

    // MARK: audit chain

    @discardableResult
    public func appendAudit(secret: String, version: Int, job: String, at: Int64, device: (id: String, key: DeviceKeyPair)) throws -> AuditEntry {
        let last = try db.rows("SELECT seq, hash FROM audit ORDER BY seq DESC LIMIT 1").first
        let seq = Int(last?["seq"]?.int ?? 0) + 1
        let prev = last?["hash"]?.string ?? "genesis"
        let text = try ClusterText.audit(seq: seq, prev: prev, secret: secret, version: version, device: device.id, job: job, at: at)
        let entry = AuditEntry(seq: seq, prev: prev, secret: secret, version: version, device: device.id, job: job, at: at,
                               hash: ClusterCrypto.hashHex(text), signature: ClusterCrypto.sign(text, secretKey: device.key.secretKey))
        try db.run("INSERT INTO audit (seq, prev, secret, version, device, job, at, hash, signature) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   [.int(Int64(seq)), .text(prev), .text(secret), .int(Int64(version)), .text(device.id), .text(job), .int(at), .text(entry.hash), .text(entry.signature)])
        return entry
    }

    public func auditEntries() -> [AuditEntry] {
        ((try? db.rows("SELECT * FROM audit ORDER BY seq")) ?? []).map {
            AuditEntry(seq: Int($0["seq"]!.int), prev: $0["prev"]!.string, secret: $0["secret"]!.string, version: Int($0["version"]!.int),
                       device: $0["device"]!.string, job: $0["job"]!.string, at: $0["at"]!.int, hash: $0["hash"]!.string, signature: $0["signature"]!.string)
        }
    }

    /// The first entry that breaks the chain, or nil when intact. `keyFor` resolves a device's public key.
    public static func verifyAudit(_ entries: [AuditEntry], keyFor: (String) -> String?) -> (seq: Int, reason: String)? {
        var prev = "genesis"
        var expected = 1
        for e in entries {
            if e.seq != expected { return (e.seq, "missing entry") }
            if e.prev != prev { return (e.seq, "chain broken") }
            guard let text = try? ClusterText.audit(seq: e.seq, prev: e.prev, secret: e.secret, version: e.version, device: e.device, job: e.job, at: e.at) else {
                return (e.seq, "unreadable")
            }
            if ClusterCrypto.hashHex(text) != e.hash { return (e.seq, "entry edited") }
            guard let key = keyFor(e.device), ClusterCrypto.verify(text, signature: e.signature, publicKey: key) else { return (e.seq, "bad signature") }
            prev = e.hash
            expected += 1
        }
        return nil
    }

    public func verifyAudit() -> (seq: Int, reason: String)? {
        Self.verifyAudit(auditEntries()) { self.device($0)?.publicKey }
    }

    // MARK: cluster settings

    public static func isSignedSetting(_ key: String) -> Bool {
        signedSettingPrefixes.contains { key == $0 || key.hasPrefix($0) }
    }

    /// A stale base revision gets 409 (no last-writer-wins); a signed setting needs an owner signature over the new revision.
    @discardableResult
    public func setClusterSetting(_ key: String, value: String, baseRevision: Int, signerId: String? = nil, signature: String? = nil) throws -> Int {
        guard baseRevision == settingsRevision else {
            throw ClusterError(code: "stale-revision", message: "Settings changed since this screen loaded. Reload and try again.", status: 409)
        }
        let next = settingsRevision + 1
        if Self.isSignedSetting(key) {
            guard let signerId, let signature else {
                throw ClusterError(code: "unsigned", message: "\(key) can make code run; changing it needs an owner device's approval.", status: 403)
            }
            guard let signerKey = approverKey(signerId),
                  ClusterCrypto.verify(try ClusterText.setting(key: key, value: value, revision: next, signerId: signerId), signature: signature, publicKey: signerKey) else {
                throw ClusterError(code: "unsigned", message: "\(key) was not signed by a current owner device.", status: 403)
            }
        }
        try db.run("INSERT INTO settings (key, value, signer, signature, revision) VALUES (?, ?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, signer = excluded.signer, signature = excluded.signature, revision = excluded.revision",
                   [.text(key), .text(value), signerId.map { .text($0) } ?? .null, signature.map { .text($0) } ?? .null, .int(Int64(next))])
        try setMeta("settings_revision", String(next))
        return next
    }

    /// What every member runs before applying synced settings: returns the keys it refuses.
    public func refusedSignedSettings(_ rows: [(key: String, value: String, revision: Int, signerId: String?, signature: String?)]) -> [String] {
        rows.filter { Self.isSignedSetting($0.key) }.filter { row in
            guard let signerId = row.signerId, let signature = row.signature, let key = approverKey(signerId),
                  let text = try? ClusterText.setting(key: row.key, value: row.value, revision: row.revision, signerId: signerId) else { return true }
            return !ClusterCrypto.verify(text, signature: signature, publicKey: key)
        }.map(\.key)
    }
}
