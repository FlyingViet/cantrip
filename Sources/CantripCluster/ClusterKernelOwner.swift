import Foundation

// Paired clients that may sign approvals with their own biometric key, signed config bundles,
// and each member's own settings (design sections 10.2, 10.3, 19.4 and 19.5). Mirrors the same
// parts of kernel.ts.

/// A paired client (a phone, a tablet, a PC) whose own key an owner device enrolled.
public struct ClusterApprover: Equatable, Sendable {
    public var id: String
    public var name: String
    public var publicKey: String
    public var nonce: String
    public var signerId: String
    public var signature: String
    public init(id: String, name: String, publicKey: String, nonce: String, signerId: String, signature: String) {
        self.id = id
        self.name = name
        self.publicKey = publicKey
        self.nonce = nonce
        self.signerId = signerId
        self.signature = signature
    }
}

public struct ApproverRequest: Equatable, Sendable {
    public var id: String
    public var name: String
    public var publicKey: String
    public var nonce: String
    public var expiresAt: Int64
}

public struct ClusterSettingRow: Equatable, Sendable {
    public var key: String
    public var value: String
    public var revision: Int
    public var signerId: String?
    public var signature: String?
    public init(key: String, value: String, revision: Int, signerId: String? = nil, signature: String? = nil) {
        self.key = key
        self.value = value
        self.revision = revision
        self.signerId = signerId
        self.signature = signature
    }
}

public extension ClusterKernel {
    static let clientPrefix = "client:"
    static let approverRequestTTL: Int64 = 10 * 60_000

    /// Device-supplied text: one line, no control characters, at most 64 characters.
    static func plainName(_ text: String) -> String {
        let cleaned = text.replacingOccurrences(of: "[\\u0000-\\u001f\\u007f\\u2028\\u2029\\u202a-\\u202e\\u2066-\\u2069]+", with: " ", options: .regularExpression)
        return String(cleaned.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    }

    // MARK: approvers

    @discardableResult
    func requestApprover(id: String, name: String, publicKey: String, now: Int64) throws -> ApproverRequest {
        guard id.range(of: "^client:[A-Za-z0-9-]{8,64}$", options: .regularExpression) != nil else { throw ClusterError(code: "bad-id", message: "Malformed client ID.") }
        guard ClusterCrypto.bytes(publicKey)?.count == 65 else { throw ClusterError(code: "bad-key", message: "Malformed approval key.") }
        if isKeyRevoked(publicKey) { throw ClusterError(code: "revoked-key", message: "This approval key was revoked.", status: 403) }
        if approver(id)?.publicKey == publicKey { throw ClusterError(code: "exists", message: "This device can already approve.", status: 409) }
        try db.run("DELETE FROM approver_requests WHERE expires_at <= ? OR id = ?", [.int(now), .text(id)])
        if (try db.rows("SELECT COUNT(*) AS n FROM approver_requests").first?["n"]?.int ?? 0) >= 5 {
            throw ClusterError(code: "rate-limited", message: "Too many devices are waiting. Try again in a few minutes.", status: 429)
        }
        let plain = Self.plainName(name)
        let r = ApproverRequest(id: id, name: plain.isEmpty ? "Device" : plain, publicKey: publicKey, nonce: UUID().uuidString.lowercased(), expiresAt: now + Self.approverRequestTTL)
        try db.run("INSERT INTO approver_requests (id, name, public_key, nonce, expires_at) VALUES (?, ?, ?, ?, ?)",
                   [.text(r.id), .text(r.name), .text(r.publicKey), .text(r.nonce), .int(r.expiresAt)])
        return r
    }

    func approverRequests(now: Int64) -> [ApproverRequest] {
        ((try? db.rows("SELECT * FROM approver_requests WHERE expires_at > ? ORDER BY expires_at", [.int(now)])) ?? []).map {
            ApproverRequest(id: $0["id"]!.string, name: $0["name"]!.string, publicKey: $0["public_key"]!.string, nonce: $0["nonce"]!.string, expiresAt: $0["expires_at"]!.int)
        }
    }

    func dropApproverRequest(_ id: String) throws {
        try db.run("DELETE FROM approver_requests WHERE id = ?", [.text(id)])
    }

    /// Enrolls a waiting client. Only a current owner device's signature over its exact key counts.
    @discardableResult
    func addApprover(_ id: String, signerId: String, signature: String, now: Int64) throws -> ClusterApprover {
        guard let r = approverRequests(now: now).first(where: { $0.id == id }) else {
            throw ClusterError(code: "no-request", message: "That device is no longer waiting. Ask again on it.", status: 404)
        }
        guard !signerId.hasPrefix(Self.clientPrefix), let key = approverKey(signerId) else {
            throw ClusterError(code: "bad-approver", message: "Only an owner device can let another device approve.", status: 403)
        }
        guard ClusterCrypto.verify(try ClusterText.approver(id: r.id, name: r.name, publicKey: r.publicKey, nonce: r.nonce, signerId: signerId), signature: signature, publicKey: key) else {
            throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 403)
        }
        try db.run("INSERT OR REPLACE INTO approvers (id, name, public_key, nonce, signer, signature, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                   [.text(r.id), .text(r.name), .text(r.publicKey), .text(r.nonce), .text(signerId), .text(signature), .int(now)])
        try dropApproverRequest(id)
        return approver(id)!
    }

    func approver(_ id: String) -> ClusterApprover? { approvers().first { $0.id == id } }

    func approvers() -> [ClusterApprover] {
        ((try? db.rows("SELECT * FROM approvers ORDER BY created_at, id")) ?? []).map {
            ClusterApprover(id: $0["id"]!.string, name: $0["name"]!.string, publicKey: $0["public_key"]!.string, nonce: $0["nonce"]!.string,
                            signerId: $0["signer"]!.string, signature: $0["signature"]!.string)
        }
    }

    /// Revoking raises the epoch and refuses the key for good.
    func revokeApprover(_ id: String, signerId: String, signature: String, now: Int64) throws {
        guard let a = approver(id) else { throw ClusterError(code: "no-approver", message: "No such device.", status: 404) }
        guard let key = approverKey(signerId),
              ClusterCrypto.verify(try ClusterText.approverRevoke(id: id, publicKey: a.publicKey, epoch: epoch, signerId: signerId), signature: signature, publicKey: key) else {
            throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 403)
        }
        let next = try bumpEpoch()
        try db.run("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)", [.text(a.publicKey), .text(id), .int(Int64(next)), .int(now)])
        try db.run("DELETE FROM approvers WHERE id = ?", [.text(id)])
    }

    /// The owner turned the request down. Nothing is admitted and the device has to ask again.
    func refuseRequest(_ id: String) throws {
        try db.run("UPDATE join_requests SET state = 'refused' WHERE id = ? AND state = 'pending'", [.text(id)])
    }

    // MARK: settings rows and signed bundles

    func clusterSettings() -> [String: String] {
        Dictionary(settingRows().map { ($0.key, $0.value) }, uniquingKeysWith: { $1 })
    }

    func settingRows(since: Int = 0) -> [ClusterSettingRow] {
        ((try? db.rows("SELECT * FROM settings WHERE revision > ? ORDER BY revision", [.int(Int64(since))])) ?? []).map {
            ClusterSettingRow(key: $0["key"]!.string, value: $0["value"]!.string, revision: Int($0["revision"]!.int),
                              signerId: $0["signer"]!.isNull ? nil : $0["signer"]!.string, signature: $0["signature"]!.isNull ? nil : $0["signature"]!.string)
        }
    }

    /// Content of a signed bundle. The signed setting carries only its digest.
    @discardableResult
    func putBlob(_ body: String) throws -> String {
        let hash = ClusterCrypto.hashHex(body)
        try db.run("INSERT OR IGNORE INTO blobs (hash, body) VALUES (?, ?)", [.text(hash), .text(body)])
        return hash
    }

    func blob(_ hash: String) -> String? {
        (try? db.rows("SELECT body FROM blobs WHERE hash = ?", [.text(hash)]))?.first?["body"]?.string
    }

    /// Drops bundles no setting names any more, except the ones offered for signing now.
    func pruneBlobs(keep: [String]) throws {
        let used = Set(keep).union(clusterSettings().values)
        for r in try db.rows("SELECT hash FROM blobs") where !used.contains(r["hash"]!.string) {
            try db.run("DELETE FROM blobs WHERE hash = ?", [r["hash"]!])
        }
    }

    // MARK: a member's own settings, reported in its heartbeat

    func saveDeviceSettings(_ deviceId: String, manifest: String, revision: String, now: Int64) throws {
        try db.run("INSERT OR REPLACE INTO device_settings (device_id, manifest, revision, at) VALUES (?, ?, ?, ?)", [.text(deviceId), .text(manifest), .text(revision), .int(now)])
    }

    func deviceSettings(_ deviceId: String) -> (manifest: String, revision: String, at: Int64)? {
        guard let r = (try? db.rows("SELECT * FROM device_settings WHERE device_id = ?", [.text(deviceId)]))?.first else { return nil }
        return (r["manifest"]!.string, r["revision"]!.string, r["at"]!.int)
    }

    /// A change for a member, delivered in its next heartbeat reply. Expires unread: writes are never kept for later.
    func queueCommand(_ deviceId: String, body: String, now: Int64, ttlMs: Int64 = 10_000) throws -> String {
        _ = try liveDevice(deviceId)
        let id = UUID().uuidString.lowercased()
        try db.run("DELETE FROM device_commands WHERE expires_at <= ?", [.int(now - 60_000)])
        try db.run("INSERT INTO device_commands (id, device_id, body, expires_at) VALUES (?, ?, ?, ?)", [.text(id), .text(deviceId), .text(body), .int(now + ttlMs)])
        return id
    }

    func pendingCommands(_ deviceId: String, now: Int64) -> [(id: String, body: String)] {
        ((try? db.rows("SELECT id, body FROM device_commands WHERE device_id = ? AND result IS NULL AND expires_at > ? ORDER BY expires_at", [.text(deviceId), .int(now)])) ?? [])
            .map { ($0["id"]!.string, $0["body"]!.string) }
    }

    func answerCommand(_ deviceId: String, id: String, result: String) throws {
        try db.run("UPDATE device_commands SET result = ? WHERE id = ? AND device_id = ? AND result IS NULL", [.text(result), .text(id), .text(deviceId)])
    }

    func commandResult(_ id: String) -> String? {
        guard let v = (try? db.rows("SELECT result FROM device_commands WHERE id = ?", [.text(id)]))?.first?["result"], !v.isNull else { return nil }
        return v.string
    }

    func cancelCommand(_ id: String) throws { try db.run("DELETE FROM device_commands WHERE id = ?", [.text(id)]) }

    // MARK: probes on request, attached workers, leases

    func requestProbe(_ deviceId: String) throws {
        _ = try liveDevice(deviceId)
        try setMeta("probe:\(deviceId)", "1")
    }

    func takeProbeRequest(_ deviceId: String) throws -> Bool {
        let asked = meta("probe:\(deviceId)") == "1"
        if asked { try setMeta("probe:\(deviceId)", "0") }
        return asked
    }

    func saveAttachedWorkers(_ entries: [[String: Any]], source: String) throws {
        try db.run("DELETE FROM attached_workers", [])
        for e in entries {
            guard let id = e["id"] as? String else { continue }
            let text = String(decoding: try JSONSerialization.data(withJSONObject: e, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            try db.run("INSERT INTO attached_workers (id, entry, source) VALUES (?, ?, ?)", [.text(id), .text(text), .text(source)])
        }
    }

    func attachedWorkers() -> [[String: Any]] {
        ((try? db.rows("SELECT entry FROM attached_workers ORDER BY id")) ?? []).compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0["entry"]!.string.utf8))) as? [String: Any]
        }
    }

    /// Destructive: the current holder is fenced off, because the next grant has a newer generation.
    func breakLease(_ resource: String) throws { try db.run("DELETE FROM leases WHERE resource = ?", [.text(resource)]) }

    /// Re-seals every secret in scope for a device that just joined, using a reader that can open them.
    @discardableResult
    func resealFor(_ newDeviceId: String, reader: (id: String, key: DeviceKeyPair)) -> (sealed: [String], pending: [String]) {
        var sealed: [String] = [], pending: [String] = []
        for env in envelopes() where env.sealed[newDeviceId] == nil && resolveScope(env.scope).contains(where: { $0.id == newDeviceId }) {
            do {
                var value = try openSecret(env.name, reader: reader)
                defer { ClusterCrypto.wipe(&value) }
                try putSecret(env.name, value: value, scope: env.scope, writer: reader)
                sealed.append(env.name)
            } catch { pending.append(env.name) }
        }
        return (sealed, pending)
    }
}
