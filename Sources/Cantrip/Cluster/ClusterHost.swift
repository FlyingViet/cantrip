import Foundation
import Security
#if canImport(CantripCluster)
import CantripCluster

/// The macOS host's side of the cluster (design sections 10-12): the member routes on the
/// existing server, the protocol fields in `/health`, and the device key in the Keychain.
/// A single device never opens the kernel: every entry point first checks that the file exists.
final class ClusterHost: @unchecked Sendable {
    static let shared = ClusterHost()

    static let routePrefix = "/cluster/v1/"
    static let clockSkewMs: Int64 = 60_000

    let kernelPath: String
    private let lock = NSLock()
    private var kernel: ClusterKernel?
    private var seenNonces: [String: Int64] = [:]
    private let keyStore: ClusterKeyStore
    private let deviceName: () -> String
    /// This device's vote. Idle, without a file or a timer, until an owner wants voters.
    let voting = ClusterVoting()
    /// The member that alerts when this device goes quiet.
    let headWatch = HeadWatchOffer()
    /// Paired clients with a key of their own.
    let clients = ClusterClientKeys()

    init(kernelPath: String = CantripPaths.appSupport("cluster/kernel.sqlite").path,
         keyStore: ClusterKeyStore = .standard,
         deviceName: @escaping () -> String = { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }) {
        self.kernelPath = kernelPath
        self.keyStore = keyStore
        self.deviceName = deviceName
        voting.host = self
        clients.host = self
        clients.takeover.host = self
    }

    var hasCluster: Bool { ClusterKernel.exists(kernelPath) }
    /// This Mac's name, as a cluster it founds or joins knows it.
    var ownName: String { deviceName() }

    /// Opens the kernel only when a cluster exists.
    /// It may end as soon as this returns: to write, use `withKernel`, or `locked` for one looked up earlier.
    func openKernel() -> ClusterKernel? { lock.withLock { current() } }

    /// The kernel, for a caller that holds the lock.
    private func current() -> ClusterKernel? {
        if let kernel { return kernel }
        guard ClusterKernel.exists(kernelPath) else { return nil }
        kernel = try? ClusterKernel(path: kernelPath)
        if let kernel, kernel.isReplicated { voting.attach(kernel, sign: sign) }
        return kernel
    }

    static let noCluster = ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404)

    /// `body` on a kernel looked up earlier, refused once this device retired it: SQLite still says yes to a write whose
    /// files are gone.
    private func locked<T>(_ k: ClusterKernel, _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard k === kernel else { throw Self.noCluster }
            return try body()
        }
    }

    /// Tests: closes the kernel and deletes the cluster's files.
    func eraseForTests() {
        lock.withLock { kernel = nil }
        precondition(CantripPaths.isXCTestHost)
        try? FileManager.default.removeItem(at: folder)
    }

    func deviceKey() throws -> DeviceKeyPair {
        try keyStore.loadOrCreate()
    }

    /// The folder with the kernel (on the coordinator) or the membership (on a member).
    var folder: URL { URL(fileURLWithPath: kernelPath).deletingLastPathComponent() }

    /// One caller at a time on the kernel; nil when there is none. It is looked up under the same lock `body` runs under:
    /// between two locks it could be retired, and a write to it would be acknowledged and lost. A caller that writes must
    /// not take nil for done.
    func withKernel<T>(_ body: (ClusterKernel) throws -> T) rethrows -> T? {
        var ran = false
        defer { if ran { StandbyFeed.shared.changed(self) } } // After the lock: it reads the kernel again.
        return try lock.withLock {
            guard let k = current(), k.clusterId != nil else { return nil }
            ran = true
            return try body(k)
        }
    }

    /// Ends this device's own kernel: `body` saves what must stay, and only then its files go.
    func retireKernel<T>(_ body: (ClusterKernel) throws -> T) throws -> T {
        try lock.withLock {
            guard let k = current() else { throw Self.noCluster }
            let value = try body(k)
            kernel = nil
            for f in [kernelPath, kernelPath + "-wal", kernelPath + "-shm"] where FileManager.default.fileExists(atPath: f) { try FileManager.default.removeItem(atPath: f) }
            return value
        }
    }

    /// Called after a request that changes what Settings show (a join, a probe, an answered command).
    var onChange: (@Sendable () -> Void)?
    /// A member said which services it runs; the answer is what it should run, nil when it has none.
    var onServices: ((_ device: String, _ said: [String: Any]?, _ k: ClusterKernel) -> [String: Int]?)?

    /// What a member says about a cluster upgrade; the answer is its order, nil when there is none.
    var onUpgrade: ((_ device: String, _ said: [String: Any]?, _ k: ClusterKernel) -> [String: Any]?)?

    /// Signs an approval as this device. Callers confirm with the owner first (Touch ID or password).
    func sign(_ text: String) throws -> String { ClusterCrypto.sign(text, secretKey: try deviceKey().secretKey) }

    /// After this Mac left or was removed: the next cluster gets a new key.
    func forgetDeviceKey() throws { try keyStore.delete() }

    /// The answer to a queued command, or nil after `seconds`. No timer runs unless one is waited for.
    func result(of id: String, seconds: Double) async -> [String: Any]? {
        await withCheckedContinuation { (continuation: CheckedContinuation<[String: Any]?, Never>) in
            let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            timeout.schedule(deadline: .now() + seconds)
            timeout.setEventHandler { [weak self] in self?.finish(id, nil) }
            waitLock.withLock { waiters[id] = (continuation, timeout) }
            timeout.resume()
            // Answered before this started waiting.
            if let saved = withKernel({ $0.commandResult(id) }) ?? nil {
                finish(id, (try? JSONSerialization.jsonObject(with: Data(saved.utf8))) as? [String: Any])
            }
        }
    }

    /// Whether the member already received the command.
    func wasDelivered(_ id: String) -> Bool { waitLock.withLock { delivered.contains(id) } }

    private func finish(_ id: String, _ result: [String: Any]?) {
        guard let waiter = waitLock.withLock({ waiters.removeValue(forKey: id) }) else { return }
        waiter.1.cancel()
        waiter.0.resume(returning: result)
    }

    private let waitLock = NSLock()
    private var waiters: [String: (CheckedContinuation<[String: Any]?, Never>, DispatchSourceTimer)] = [:]
    private var delivered: [String] = []

    static func deviceID(_ name: String) -> String {
        let lowered = name.lowercased().replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
        let trimmed = lowered.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(trimmed.prefix(64)).isEmpty ? "mac" : String(trimmed.prefix(64))
    }

    /// Founds the cluster when the first join request arrives: this device becomes the owner member with every role.
    func foundIfNeeded(now: Int64) throws -> ClusterKernel {
        if let k = openKernel(), k.clusterId != nil { return k }
        // One device is in one cluster: joins go to its coordinator. A second kernel here would also keep this device
        // from ever coordinating the first one.
        if let m = try PrivateFile.read(ClusterMember.Membership.self, from: folder.appendingPathComponent("membership.json")) {
            throw ClusterError(code: "member", message: "This device is in a cluster coordinated by \(m.coordinatorName). Join there.", status: 409)
        }
        let key = try deviceKey()
        return try lock.withLock {
            let k = try kernel ?? ClusterKernel(path: kernelPath)
            if k.clusterId == nil {
                let name = deviceName()
                try k.found(clusterName: name, id: Self.deviceID(name), name: name, publicKey: key.publicKey, capabilities: ["macos"], now: now)
            }
            kernel = k
            return k
        }
    }

    // MARK: /health

    /// Single device: `{"status":"ok","protocol":1}`. In a cluster the response also names the cluster, the
    /// member list revision and the leader. Additive: clients ignore fields they don't know.
    func healthBody() -> Data {
        var body: [String: Any] = ["status": "ok", "protocol": ClusterProtocol.version]
        if hasCluster, let k = openKernel(), let id = k.clusterId {
            body["clusterId"] = id
            body["memberRevision"] = k.epoch
            body["leader"] = k.coordinatorId ?? NSNull()
        }
        return (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data(#"{"status":"ok"}"#.utf8)
    }

    // MARK: member routes

    struct Reply {
        var status: Int
        var body: [String: Any]
        var data: Data { (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8) }
    }

    func handle(method: String, path: String, headers: [String: String], body: Data, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Reply {
        defer { StandbyFeed.shared.changed(self) }
        do {
            return try route(method.uppercased(), path, headers, body, now)
        } catch let e as ClusterError {
            return Reply(status: e.status, body: ["error": e.message, "code": e.code])
        } catch {
            return Reply(status: 500, body: ["error": "cluster request failed"])
        }
    }

    private func route(_ method: String, _ path: String, _ headers: [String: String], _ raw: Data, _ now: Int64) throws -> Reply {
        let sub = String(path.dropFirst(Self.routePrefix.count))
        let json = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] ?? [:]
        if method == "GET", sub == "discovery" {
            guard let k = openKernel(), let id = k.clusterId else { return Reply(status: 200, body: ["cluster": false, "protocol": ClusterProtocol.version]) }
            return Reply(status: 200, body: ["cluster": true, "clusterId": id, "name": k.clusterName, "protocol": ClusterProtocol.version,
                                             "supported": [ClusterProtocol.version - 1, ClusterProtocol.version + 1]])
        }
        if method == "POST", sub == "join" {
            let k = try foundIfNeeded(now: now)
            let tier = (json["tier"] as? String).flatMap(DeviceTier.init(rawValue:)) ?? .member
            let roles = ((json["roles"] as? [String]) ?? []).compactMap(ClusterRole.init(rawValue:))
            let (request, cluster) = try locked(k) {
                (try k.requestJoin(deviceId: json["deviceId"] as? String ?? "", name: json["name"] as? String ?? "",
                                   publicKey: json["publicKey"] as? String ?? "", tier: tier, requestedRoles: roles,
                                   nonce: json["nonce"] as? String ?? UUID().uuidString, tailnetNode: nil,
                                   proto: (json["protocol"] as? NSNumber)?.intValue ?? 0, now: now), k.clusterId ?? "")
            }
            onChange?()
            return Reply(status: 202, body: ["requestId": request.id, "code": request.code, "expiresAt": request.expiresAt, "clusterId": cluster])
        }
        guard let k = openKernel(), k.clusterId != nil else { throw Self.noCluster }
        // "I coordinate", with proof, for a device that lost its coordinator. It says nothing a member doesn't know.
        if method == "GET", sub.hasPrefix("leader/") {
            let nonce = String(sub.dropFirst("leader/".count))
            guard nonce.range(of: "^[a-z0-9-]{16,64}$", options: .regularExpression) != nil else { throw ClusterError(code: "bad-request", message: "Malformed question.") }
            let claim = try locked(k) { try k.leaderClaim(nonce: nonce, sign: sign) }
            return Reply(status: 200, body: try JSONSerialization.jsonObject(with: JSONEncoder().encode(claim)) as? [String: Any] ?? [:])
        }
        if method == "GET", sub.hasPrefix("join/") {
            return try locked(k) {
                guard let r = k.joinRequest(String(sub.dropFirst("join/".count))) else { throw ClusterError(code: "no-request", message: "No such join request.", status: 404) }
                var device: Any = NSNull()
                if r.state == "admitted", let d = k.device(r.deviceId) { device = ["id": d.id, "roles": d.roles.map(\.rawValue), "tier": d.tier.rawValue] }
                let founder = k.coordinatorId.flatMap(k.device)
                return Reply(status: 200, body: ["state": r.state, "device": device, "clusterId": k.clusterId ?? "", "epoch": k.epoch, "clusterName": k.clusterName,
                                                 "coordinator": founder?.id ?? "", "coordinatorName": founder?.name ?? "", "coordinatorKey": founder?.publicKey ?? ""])
            }
        }
        let device = try authenticate(k, method: method, path: path, headers: headers, body: raw, now: now)
        if method == "POST", sub == "handover" {
            let requested = (json["target"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? device.id
            let requireHomeCopy = (json["requireHomeCopy"] as? Bool) ?? true
            let currentCoordinator = try locked(k) { k.coordinatorId }
            guard device.tier == .member, device.owner || device.id == currentCoordinator || requested == device.id else {
                throw ClusterError(code: "forbidden", message: "Only an owner device, the current coordinator, or the target successor itself can request leadership handover.", status: 403)
            }
            let moved = try voting.handOver(to: requested, requireHomeCopyCaughtUp: requireHomeCopy)
            return Reply(status: 200, body: ["from": moved.from, "to": moved.to, "epoch": moved.epoch])
        }
        if method == "GET", sub.hasPrefix("upgrade/") {
            let parts = sub.split(separator: "/")
            guard device.tier == .member, parts.count == 3, let index = Int(parts[2]), try locked(k, { k.approvedBuild()?.digest }) == String(parts[1]),
                  let got = try UpgradePackage.read(String(parts[1]), index) else { throw ClusterError(code: "no-build", message: "No such build.", status: 404) }
            return Reply(status: 200, body: ["data": got.data.base64EncodedString(), "parts": got.parts])
        }
        var clientsChanged = false
        defer { if clientsChanged { clients.changed() } } // After the lock: it reads the kernel again.
        return try locked(k) {
            // A client that paired with this member brings its key: it is taken on that member only.
            if method == "POST", sub == "client" {
                guard device.tier == .member else { throw ClusterError(code: "tier", message: "Only full members have paired devices.", status: 403) }
                guard let grant = json["grant"] as? String, grant.range(of: "^[0-9a-f]{24}$", options: .regularExpression) != nil else {
                    throw ClusterError(code: "bad-request", message: "Malformed request.")
                }
                try k.enrollClient(ClusterClients.checkEnroll(json, cluster: k.clusterId ?? "", member: device.id), via: .init(member: device.id, grant: grant), now: now)
                clientsChanged = true
                return Reply(status: 200, body: [:])
            }
            if method == "POST", sub == "away" {
                guard let kind = (json["kind"] as? String).flatMap(ClusterOutages.Away.init(rawValue:)) else { throw ClusterError(code: "bad-request", message: "Malformed request.") }
                k.leaves(device.id, kind, now: now)
                return Reply(status: 200, body: [:])
            }
            if method == "POST", sub == "heartbeat" {
                if let probe = json["probe"] as? [String: Any] {
                    let details = (try? JSONSerialization.data(withJSONObject: probe["details"] ?? [:])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                    let signins = ((probe["signins"] as? [String: String]) ?? [:]).compactMapValues(SigninState.init(rawValue:))
                    defer { onChange?() }
                    try k.recordProbe(device.id, capabilities: probe["capabilities"] as? [String] ?? [], signins: signins, detailsJSON: details,
                                      proto: (probe["protocol"] as? NSNumber)?.intValue ?? device.proto, now: now)
                }
                if device.tier == .member, let own = json["settings"] as? [String: Any], let revision = own["revision"] as? String,
                   let manifest = own["manifest"] as? [String: Any],
                   let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]), data.count <= 1_048_576 {
                    try k.saveDeviceSettings(device.id, manifest: String(decoding: data, as: UTF8.self), revision: revision, now: now)
                }
                for case let result as [String: Any] in json["results"] as? [Any] ?? [] {
                    guard let id = result["id"] as? String, let data = try? JSONSerialization.data(withJSONObject: result) else { continue }
                    try k.answerCommand(device.id, id: id, result: String(decoding: data, as: UTF8.self))
                    // Only the device the command was for can finish it.
                    if k.commandResult(id) != nil { finish(id, result) }
                }
                if device.tier == .member { clientsChanged = try clients.heard(device.id, json["clients"], k, now: now) }
                try k.tick(now)
                let me = k.device(device.id)!
                let secrets = k.secretList().filter { $0.recipients.contains(device.id) }.map { ["name": $0.name, "version": $0.version] as [String: Any] }
                let members = k.devices().map { ["id": $0.id, "publicKey": $0.publicKey, "state": $0.state.rawValue] }
                let holds = k.holdsFor(device.id, now: now).map { ["id": $0.id, "scope": $0.scope, "reason": $0.reason, "source": $0.source] }
                var body: [String: Any] = ["epoch": k.epoch, "members": members, "state": me.state.rawValue, "roles": me.roles.map(\.rawValue),
                                           "revoked": k.revokedKeys(), "holds": holds, "secrets": secrets,
                                           "coordinator": k.coordinatorId ?? "", "protocol": ClusterProtocol.version]
                body["coordinatorEpoch"] = k.coordinatorEpoch
                body["successors"] = k.successors().compactMap { g in k.device(g.deviceId).flatMap { d in Succession.address(d).map { ["id": d.id, "key": d.publicKey, "name": d.name, "address": $0] } } }
                body["standby"] = k.standbyId == device.id
                if HomeCopyFeed.mayKeep(me) { body["home"] = k.homeCopy }
                if let store = voting.heard(device.id, json["store"], k) { body["store"] = store }
                if k.deposedId == device.id { try k.heardDeposed() }
                if try k.takeProbeRequest(device.id) { body["probe"] = true }
                if let watch = headWatch.offer(me, json["watches"], now: now) { body["watch"] = watch }
                // Settings, approval keys and commands go to full members only.
                if me.tier == .member {
                    if let services = onServices?(device.id, json["services"] as? [String: Any], k) { body["services"] = services }
                    if let order = onUpgrade?(device.id, json["upgrade"] as? [String: Any], k) { body["upgrade"] = order }
                    body["clusterName"] = k.clusterName
                    body["coordinatorName"] = k.coordinatorId.flatMap(k.device)?.name ?? ""
                    body["settingsRevision"] = k.settingsRevision
                    let since = (json["settingsRevision"] as? NSNumber)?.intValue ?? 0
                    body["settings"] = k.settingRows(since: since > k.settingsRevision ? 0 : since).map { row -> [String: Any] in
                        ["key": row.key, "value": row.value, "revision": row.revision, "signerId": row.signerId ?? NSNull(), "signature": row.signature ?? NSNull()]
                    }
                    body["approvers"] = k.approvers().map { ["id": $0.id, "name": $0.name, "publicKey": $0.publicKey, "nonce": $0.nonce, "signerId": $0.signerId, "signature": $0.signature] }
                    body["clients"] = k.clients().map(\.json)
                    body["hosts"] = k.clientHosts().map(\.json)
                    body["commands"] = k.pendingCommands(device.id, now: now).compactMap { command -> [String: Any]? in
                        guard let inner = (try? JSONSerialization.jsonObject(with: Data(command.body.utf8))) as? [String: Any] else { return nil }
                        waitLock.withLock { delivered = delivered.suffix(50) + [command.id] }
                        return inner.merging(["id": command.id]) { $1 }
                    }
                }
                return Reply(status: 200, body: body)
            }
            if method == "GET", sub.hasPrefix("secret/") {
                let name = String(sub.dropFirst("secret/".count)).removingPercentEncoding ?? ""
                guard let env = k.envelope(name), env.sealed[device.id] != nil else {
                    throw ClusterError(code: "no-secret", message: "No such secret for this device.", status: 404)
                }
                let envJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(env))
                return Reply(status: 200, body: ["envelope": envJSON])
            }
            if method == "GET", sub.hasPrefix("blob/") {
                guard device.tier == .member, let text = k.blob(String(sub.dropFirst("blob/".count))) else {
                    throw ClusterError(code: "no-blob", message: "No such bundle.", status: 404)
                }
                return Reply(status: 200, body: ["body": text])
            }
            if method == "POST", sub == "drained" {
                for job in k.runningJobs(device.id) { try k.finishJob(job) }
                try k.tick(now)
                return Reply(status: 200, body: ["state": k.device(device.id)!.state.rawValue])
            }
            throw ClusterError(code: "not-found", message: "Unknown cluster route.", status: 404)
        }
    }

    func authenticate(_ k: ClusterKernel, method: String, path: String, headers: [String: String], body: Data, now: Int64) throws -> DeviceRecord {
        guard let id = headers["x-cantrip-device"], let sig = headers["x-cantrip-signature"], let nonce = headers["x-cantrip-nonce"],
              let ts = headers["x-cantrip-ts"].flatMap(Int64.init) else {
            throw ClusterError(code: "unsigned", message: "Signed request required.", status: 401)
        }
        guard abs(now - ts) <= Self.clockSkewMs else { throw ClusterError(code: "clock", message: "Request timestamp is too far from the coordinator's clock.", status: 401) }
        let text = try ClusterText.requestAuth(deviceId: id, method: method, path: path, timestamp: ts, nonce: nonce,
                                               bodyHash: ClusterCrypto.hashHex(String(decoding: body, as: UTF8.self)))
        return try locked(k) {
            let nonceKey = "\(id):\(nonce)"
            if seenNonces[nonceKey] != nil { throw ClusterError(code: "replayed", message: "Request replayed.", status: 401) }
            let device = try k.authenticate(id, text: text, signature: sig, now: now)
            seenNonces[nonceKey] = now
            seenNonces = seenNonces.filter { now - $0.value <= 2 * Self.clockSkewMs }
            return device
        }
    }
}

/// Where this Mac keeps its device key: the login Keychain, readable without a prompt only by
/// Cantrip's own signed binary (design section 11.2 item 5). Tests use a file in a temporary folder.
struct ClusterKeyStore {
    var load: () throws -> Data?
    var save: (Data) throws -> Void
    var delete: () throws -> Void

    func loadOrCreate() throws -> DeviceKeyPair {
        if let data = try load(), let key = try? JSONDecoder().decode(DeviceKeyPair.self, from: data) { return key }
        let key = ClusterCrypto.generateDeviceKey()
        try save(try JSONEncoder().encode(key))
        return key
    }

    static let keychainService = "Cantrip Cluster"
    static let keychainAccount = "device-key"

    /// The Keychain belongs to the Mac, so a Cantrip with its own home folder (a test's second
    /// device) keeps its key there and never sees the real one.
    static var standard: ClusterKeyStore {
        let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] ?? ""
        let real = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? ""
        let relocated = CantripPaths.isXCTestHost || (!home.isEmpty && URL(fileURLWithPath: home).standardizedFileURL.path != real)
        return relocated ? .file(CantripPaths.appSupport("cluster/device-key.json")) : .keychain
    }

    static let keychain = ClusterKeyStore(load: {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
                                    kSecAttrAccount as String: keychainAccount, kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ClusterError(code: "keychain", message: "Can't read this Mac's cluster key (\(status)).", status: 500) }
        return result as? Data
    }, save: { data in
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
                                   kSecAttrAccount as String: keychainAccount, kSecValueData as String: data,
                                   kSecAttrLabel as String: "Cantrip cluster device key",
                                   kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw ClusterError(code: "keychain", message: "Can't store this Mac's cluster key (\(status)).", status: 500) }
    }, delete: {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService,
                                    kSecAttrAccount as String: keychainAccount] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ClusterError(code: "keychain", message: "Can't erase this Mac's cluster key (\(status)).", status: 500)
        }
    })

    static func file(_ url: URL) -> ClusterKeyStore {
        ClusterKeyStore(load: { try? Data(contentsOf: url) }, save: { data in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
            chmod(url.path, 0o600)
        }, delete: { if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) } })
    }
}
#else
/// Standalone `swiftc` test binaries compile Sources/Cantrip without the libsodium-backed
/// CantripCluster module; they get the single-device behaviour only.
final class ClusterHost: @unchecked Sendable {
    static let shared = ClusterHost()
    static let routePrefix = "/cluster/v1/"
    struct Reply {
        var status: Int
        var body: [String: Any]
        var data: Data { (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data("{}".utf8) }
    }
    var hasCluster: Bool { false }
    func healthBody() -> Data { RemoteControlServer.healthBody }
    func handle(method: String, path: String, headers: [String: String], body: Data) -> Reply {
        Reply(status: 404, body: ["error": "This build has no cluster support.", "code": "no-cluster"])
    }
}
#endif
