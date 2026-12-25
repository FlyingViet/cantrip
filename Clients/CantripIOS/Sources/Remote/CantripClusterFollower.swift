import CryptoKit
import Foundation
import Network
import Security
#if canImport(UIKit)
import UIKit
#endif

/// How this app stays connected when another device takes over a cluster (design section 12.5). Once it is paired
/// with a device of a cluster it makes a key of its own and enrols it, signs in with it, and when the device that
/// coordinates is gone it asks the others and goes on with the one that coordinates now. Without a cluster nothing
/// changes: the pairing token is used, as before. Mirrors clusterClient.ts of the Windows app.
struct CantripClusterPairing: Codable, Equatable {
    struct Member: Codable, Equatable {
        let id: String
        let name: String
        /// Empty when this app would not use the address it was given.
        let url: String
        let direct: [String]
        /// This app's key for that device's LAN port.
        var lan: String?
    }

    let client: String
    /// The Secure Enclave's own wrapping of the key, or a software key where there is none.
    let key: Data
    let software: Bool
    let cluster: String
    /// The device this app paired with.
    let home: String
    /// It coordinated then, so this app follows whichever device coordinates.
    let main: Bool
    /// Newest coordinator seen: an older one never counts again.
    var epoch: Int
    var at: String
    var members: [Member]
    /// Who may coordinate, as the device in use said last. Any other device's word counts for nothing.
    var knows: CantripClusterKnowledge?
}

/// What proves this app to the device that answers, over HTTPS and on its LAN port.
struct CantripClusterProof: Equatable, Sendable {
    let bearer: String
    let lanIdentity: String
    let lanSecret: String

    static func token(_ token: String) -> Self {
        Self(bearer: token, lanIdentity: CantripLANProtocol.remoteIdentity, lanSecret: token)
    }
}

/// P-256, never leaves this device, usable after its first unlock so that a wake in the background works too.
enum CantripClusterClientKey {
    static func create() throws -> (key: Data, software: Bool, publicKey: String) {
        #if !targetEnvironment(simulator)
        if SecureEnclave.isAvailable {
            var failure: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                                               .privateKeyUsage, &failure) else {
                throw failure?.takeRetainedValue() ?? CantripRemoteError.keychain("This device couldn't make a key.") as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
            return (key.dataRepresentation, false, key.publicKey.x963Representation.base64EncodedString())
        }
        #endif
        let key = P256.Signing.PrivateKey()
        return (key.rawRepresentation, true, key.publicKey.x963Representation.base64EncodedString())
    }

    static func sign(_ text: String, key: Data, software: Bool) throws -> String {
        let data = Data(text.utf8)
        let signature = software ? try P256.Signing.PrivateKey(rawRepresentation: key).signature(for: data)
            : try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: key).signature(for: data)
        return signature.rawRepresentation.base64EncodedString()
    }

    static func enrollText(cluster: String, member: String, name: String, kind: String, publicKey: String,
                           challenge: String) throws -> String {
        try ClusterSigned.canonical("client-enroll", [("cluster", cluster), ("member", member), ("name", name),
                                                      ("kind", kind), ("key", publicKey), ("challenge", challenge)])
    }

    static func sessionText(cluster: String, member: String, client: String, challenge: String) throws -> String {
        try ClusterSigned.canonical("client-session", [("cluster", cluster), ("member", member), ("client", client),
                                                       ("challenge", challenge)])
    }

    /// What a device signs so that this app knows who answers: a LAN key says less, since every device that coordinated has held it.
    static func answerText(cluster: String, member: String, client: String, nonce: String, said: String) throws -> String {
        let hash = SHA256.hash(data: Data(said.utf8)).map { String(format: "%02x", $0) }.joined()
        return try ClusterSigned.canonical("client-answer", [("cluster", cluster), ("member", member), ("client", client), ("nonce", nonce), ("said", hash)])
    }
}

@MainActor
final class CantripClusterFollower {
    struct Dependencies {
        var token: String
        var name: String
        var kind: String
        var tailscaleOnly = false
        /// How this app reaches the device it paired with, best first.
        var homeRoutes: () -> [CantripTransport]
        /// One POST to one address; throws only when no answer came.
        var ask: (CantripTransport, CantripClusterProof, String, Data) async throws -> (status: Int, body: Data)
        var save: (CantripClusterPairing?) -> Void
        /// Another device coordinates now, or the pairing with the cluster ended.
        var onMove: () -> Void
        /// `offer` changed.
        var onOffer: () -> Void = {}
        var now: () -> Date = Date.init
        var settle: Duration = .milliseconds(1500)
    }

    struct Refused: Error { let code: String; let message: String }

    static let askAgain: TimeInterval = 10 * 60
    /// The follower of each pairing token in use. Requests carry the token; this finds what to show instead of it.
    private static var active: [String: Weak] = [:]
    private struct Weak { weak var follower: CantripClusterFollower? }

    private(set) var saved: CantripClusterPairing?
    private let d: Dependencies
    private var passes: [String: (pass: String, until: Date)] = [:]
    private var signing: [String: (id: UUID, task: Task<Void, Error>)] = [:]
    private struct Lead { let epoch: Int; let members: [CantripClusterPairing.Member]; let knows: CantripClusterKnowledge }
    private var leaders: [String: Lead] = [:]
    /// Standbys that could take over, with the key each one proved.
    private var offers: [String: (takeover: CantripClusterTakeover, key: String)] = [:] {
        didSet { if oldValue.mapValues({ $0.takeover }) != offers.mapValues({ $0.takeover }) { d.onOffer() } }
    }
    /// Only the standby offers itself, so there is one; the order just keeps it steady.
    var offer: CantripClusterTakeover? { lost ? offers.values.map { $0.takeover }.min { $0.id < $1.id } : nil }
    private var search: Task<Bool, Never>?
    private var enrolling: Task<Void, Never>?
    private var asked = Date.distantPast
    /// Counts pairings, so that an answer for one that ended changes nothing.
    private var pairing = 0
    /// The device this app used is gone, and no other one coordinates yet.
    private(set) var lost = false { didSet { if oldValue != lost, !offers.isEmpty { d.onOffer() } } }
    /// Of the device list that the device in use last gave.
    private var digest = ""

    init(saved: CantripClusterPairing?, _ dependencies: Dependencies) {
        self.saved = saved
        d = dependencies
        Self.active = Self.active.filter { $0.value.follower != nil }
        Self.active[d.token] = Weak(follower: self)
    }

    static func following(_ token: String) -> CantripClusterFollower? {
        guard let follower = active[token]?.follower, follower.saved != nil else { return nil }
        return follower
    }

    /// Ends it: requests under way go on with what they have.
    func stop() {
        pairing += 1
        if Self.active[d.token]?.follower === self { Self.active[d.token] = nil }
        search?.cancel()
        enrolling?.cancel()
        signing.values.forEach { $0.task.cancel() }
    }

    // MARK: Where

    var isAway: Bool { saved.map { $0.at != $0.home } ?? false }

    /// The device in use; nil for the one this app paired with.
    var device: String? {
        guard let saved, isAway else { return nil }
        return saved.members.first { $0.id == saved.at }?.name ?? saved.at
    }

    /// HTTPS address of the device in use when it isn't the one this app paired with.
    var awayURL: URL? {
        guard let saved, isAway else { return nil }
        return saved.members.first { $0.id == saved.at }.flatMap { URL(string: $0.url) }
    }

    /// The routes to the device in use.
    var routes: [CantripTransport] { saved.map { routes(to: $0.at) } ?? d.homeRoutes() }

    private func routes(to id: String) -> [CantripTransport] {
        guard let saved else { return d.homeRoutes() }
        let member = saved.members.first { $0.id == id }
        let direct = d.tailscaleOnly || member?.lan == nil ? [] : (member?.direct ?? []).compactMap(CantripDirectAddress.endpoint)
        if id == saved.home {
            let home = d.homeRoutes()
            return home + direct.map(CantripTransport.lan).filter { !home.contains($0) }
        }
        return (URL(string: member?.url ?? "").map { [.remote($0)] } ?? []) + direct.map(CantripTransport.lan)
    }

    /// Whose address it is. A route that is no other device's was made from this app's own settings.
    private func owner(of transport: CantripTransport) -> String {
        guard let saved else { return "" }
        let others = saved.members.map(\.id).filter { $0 != saved.home }
        if saved.at != saved.home, routes(to: saved.at).contains(transport) { return saved.at }
        if d.homeRoutes().contains(transport) { return saved.home }
        return others.first { routes(to: $0).contains(transport) } ?? saved.home
    }

    // MARK: What to show

    /// Never the pairing token to another device than the one that made it.
    func proof(for transport: CantripTransport) async throws -> CantripClusterProof {
        guard let held = saved else { return .token(d.token) }
        let id = owner(of: transport), now = pairing
        do {
            if passes[id].map({ $0.until > d.now() }) != true { try await signIn(id) }
            guard now == pairing, let pass = passes[id]?.pass else { throw CantripRemoteError.transport("The pairing changed.") }
            return access(id, pass)
        } catch let refused as Refused {
            guard now == pairing else { throw CantripRemoteError.transport(refused.message) }
            if refused.code == "revoked" || (id == held.home && ["no-cluster", "unknown-client"].contains(refused.code)) {
                // Removed, or the device this app paired with is in no cluster any more: the token decides again.
                asked = refused.code == "revoked" ? d.now() : .distantPast
                keep(nil)
                if id == held.home { return .token(d.token) }
            } else {
                lost = held.main
            }
            throw CantripRemoteError.transport(refused.message)
        } catch is CancellationError where !Task.isCancelled {
            throw CantripRemoteError.transport("\(device ?? "The device") doesn't answer.")
        }
    }

    /// Without waiting, for a request that has to be made at once; nil when a new pass is needed.
    func heldProof(for transport: CantripTransport) -> CantripClusterProof? {
        let id = owner(of: transport)
        guard let pass = passes[id], pass.until > d.now() else { return nil }
        return access(id, pass.pass)
    }

    /// The device forgot its passes, as after a restart.
    func forget(_ proof: CantripClusterProof) {
        passes = passes.filter { $0.value.pass != proof.bearer }
    }

    private func access(_ id: String, _ pass: String) -> CantripClusterProof {
        guard let saved, let lan = saved.members.first(where: { $0.id == id })?.lan else {
            // Only the device this app paired with has a LAN port that takes the token; `routes` has none for the others.
            return CantripClusterProof(bearer: pass, lanIdentity: CantripLANProtocol.remoteIdentity,
                                       lanSecret: id == saved?.home ? d.token : "")
        }
        return CantripClusterProof(bearer: pass, lanIdentity: CantripLANProtocol.clientIdentityPrefix + saved.client, lanSecret: lan)
    }

    // MARK: Enrolling

    /// The device's list says whether it keeps paired apps' keys, so a single device gets no extra request.
    func enrollIfOffered(_ offered: Bool) {
        guard offered, saved == nil, enrolling == nil, d.now().timeIntervalSince(asked) > Self.askAgain else { return }
        asked = d.now()
        enrolling = Task { [weak self] in
            try? await self?.enroll()
            self?.enrolling = nil
        }
    }

    func settled() async {
        await enrolling?.value
        _ = await search?.value
    }

    private func enroll() async throws {
        let now = pairing, routes = d.homeRoutes(), token = CantripClusterProof.token(d.token)
        let c = try await call(routes, token, "/api/v1/clients/challenge", [:])
        let made = try CantripClusterClientKey.create(), name = Self.plain(d.name)
        let challenge = c["challenge"] as? String ?? ""
        let text = try CantripClusterClientKey.enrollText(
            cluster: c["cluster"] as? String ?? "", member: c["member"] as? String ?? "", name: name, kind: d.kind,
            publicKey: made.publicKey, challenge: challenge)
        let e = try await call(routes, token, "/api/v1/clients", [
            "name": name, "kind": d.kind, "publicKey": made.publicKey, "challenge": challenge,
            "signature": try CantripClusterClientKey.sign(text, key: made.key, software: made.software),
        ])
        guard now == pairing, saved == nil, let client = e["client"] as? String, let cluster = e["cluster"] as? String,
              let member = e["member"] as? String else { return }
        saved = CantripClusterPairing(client: client, key: made.key, software: made.software, cluster: cluster, home: member,
                                      main: e["main"] as? Bool == true, epoch: 0, at: member, members: [], knows: nil)
        do { try await signIn(member) } catch {
            if now == pairing { saved = nil }
            throw error
        }
        d.save(saved)
    }

    static func plain(_ name: String) -> String {
        let clean = name.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
        let words = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? "Cantrip" : String(words.prefix(64)).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Signing in

    private func keep(_ next: CantripClusterPairing?) {
        saved = next
        if next == nil {
            pairing += 1
            passes = [:]
            leaders = [:]
            offers = [:]
            lost = false
        }
        d.save(next)
        if next == nil { d.onMove() }
    }

    /// One at a time for each device.
    private func signIn(_ id: String) async throws {
        if let running = signing[id] { return try await running.task.value }
        let mark = UUID(), task = Task {
            do { try await self.signInNow(id) } catch {
                if !(error is CancellationError) { self.offers[id] = nil }
                throw error
            }
        }
        signing[id] = (mark, task)
        defer { if signing[id]?.id == mark { signing[id] = nil } }
        try await task.value
    }

    private func signInNow(_ id: String) async throws {
        guard let s = saved else { throw CancellationError() }
        let now = pairing, routes = routes(to: id), way = access(id, "")
        leaders[id] = nil
        let c = try await call(routes, way, "/api/v1/clients/challenge", [:])
        guard c["cluster"] as? String == s.cluster, c["member"] as? String == id else {
            throw Refused(code: id == s.home ? "no-cluster" : "elsewhere", message: "That address belongs to another device now.")
        }
        let challenge = c["challenge"] as? String ?? ""
        let text = try CantripClusterClientKey.sessionText(cluster: s.cluster, member: id, client: s.client, challenge: challenge)
        let nonce = Data((0..<24).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let answer = try await call(routes, way, "/api/v1/clients/session", [
            "client": s.client, "challenge": challenge, "nonce": nonce,
            "signature": try CantripClusterClientKey.sign(text, key: s.key, software: s.software),
        ])
        guard now == pairing, var next = saved else { throw CancellationError() }
        let said = answer["said"] as? String ?? "", r = (try? JSONSerialization.jsonObject(with: Data(said.utf8))) as? [String: Any] ?? [:]
        // The device in use is the one this app believes. Another one has to show that an owner let it coordinate. Either
        // way it answers with its own key; only the first answer of all comes before this app knows any.
        let key = next.knows?.mayCoordinate(cluster: s.cluster, proof: id == next.at ? nil : r["proof"])[id]
        if let key {
            let text = try CantripClusterClientKey.answerText(cluster: s.cluster, member: id, client: s.client, nonce: nonce, said: said)
            guard CantripClusterGrant.verify(text, signature: answer["signature"] as? String ?? "", publicKey: key) else {
                throw Refused(code: "unproven", message: "That device couldn't prove which one it is.")
            }
        }
        guard let pass = r["pass"] as? String, !pass.isEmpty, let epoch = r["epoch"] as? Int else { throw CantripRemoteError.invalidResponse }
        passes[id] = (pass, d.now().addingTimeInterval(Double(max(0, (r["seconds"] as? Int ?? 0) - 60))))
        if id == next.at || key != nil {
            let members = Self.members(r["members"], old: next.members)
            let knows = r["leads"] as? Bool == true ? CantripClusterKnowledge(r["knows"]) : nil
            if let knows { leaders[id] = Lead(epoch: epoch, members: members, knows: knows) }
            var offered: (CantripClusterTakeover, String)?
            if let key, id != next.at, let t = r["takeover"] as? [String: Any], t["from"] as? String == next.at, epoch >= next.epoch {
                func name(_ id: String) -> String { next.members.first { $0.id == id }?.name ?? id }
                offered = (CantripClusterTakeover(id: id, name: name(id), from: next.at, fromName: name(next.at)), key)
            }
            offers[id] = offered.map { ($0.0, $0.1) }
            // An older coordinator knows less than this app does.
            if epoch >= next.epoch {
                if !members.isEmpty { next.members = members }
                if let knows, id == next.at { next.knows = knows }
                if next != saved { saved = next; d.save(next) }
            }
        }
        if id == next.at {
            digest = r["digest"] as? String ?? ""
            notice("\(epoch);\(r["leader"] as? String ?? "")")
        }
    }

    /// Only what this app can use safely: https (or this machine itself, as `normalizedBaseURL` has it), or a LAN port that
    /// needs this app's own key.
    static func members(_ value: Any?, old: [CantripClusterPairing.Member]) -> [CantripClusterPairing.Member] {
        (value as? [[String: Any]] ?? []).prefix(32).compactMap { m in
            guard let id = m["id"] as? String, let name = m["name"] as? String else { return nil }
            let url = (m["url"] as? String).flatMap { try? CantripRemoteModel.normalizedBaseURL($0) }
            let direct = (m["direct"] as? [String] ?? []).prefix(4).compactMap { (try? CantripDirectAddress.normalized($0)) ?? nil }
            return .init(id: id, name: plain(name), url: url?.absoluteString ?? "",
                         direct: Array(direct), lan: m["lan"] as? String ?? old.first { $0.id == id }?.lan)
        }
    }

    /// Over each route until one answers. Nothing it asks for changes anything twice.
    private func call(_ routes: [CantripTransport], _ proof: CantripClusterProof, _ path: String,
                      _ body: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: body)
        var last: Error = CantripRemoteError.transport("No address of that device is known.")
        for route in routes {
            try Task.checkCancellation()
            let answer: (status: Int, body: Data)
            do { answer = try await d.ask(route, proof, path, data) } catch {
                guard CantripRemoteError.isRouteFailure(error) else { throw error }
                last = error
                continue
            }
            let json = (try? JSONSerialization.jsonObject(with: answer.body)) as? [String: Any]
            if answer.status == 200, let json { return json }
            // Not Cantrip's own answer: a proxy on the way says that nobody is there.
            guard let json, let message = json["error"] as? String else {
                last = CantripRemoteError.transport("The device doesn't answer (HTTP \(answer.status)).")
                continue
            }
            // A Cantrip from before clusters had clients answers 401 or 404 without a code.
            let code = json["code"] as? String ?? ([401, 404].contains(answer.status) ? "no-cluster" : "refused")
            throw Refused(code: code, message: message)
        }
        throw last
    }

    // MARK: Following

    /// `X-Cantrip-Coordinator` of an answer: what that device says about who coordinates. Newer than what this app
    /// knows means it should look.
    func heard(_ rank: String?, from transport: CantripTransport) {
        guard let rank, let saved, owner(of: transport) == saved.at else { return }
        notice(rank)
    }

    private func notice(_ rank: String) {
        guard var s = saved, s.main else { return }
        let parts = rank.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        // A device joined, left or moved: signing in again brings the new list.
        if parts.count > 2, !parts[2].isEmpty, parts[2] != digest, signing[s.at] == nil {
            let at = s.at
            Task { try? await self.signIn(at) }
        }
        guard parts.count > 1, !parts[1].isEmpty, let epoch = Int(parts[0]), epoch >= s.epoch,
              parts[1] != s.at || epoch != s.epoch else { return }
        if parts[1] == s.at {
            s.epoch = epoch
            saved = s
            d.save(s)
        } else {
            Task { await self.findLeader() }
        }
    }

    /// Before a request, when the last one found nobody.
    func recover() async {
        if lost { await findLeader() }
    }

    /// Asks every device at once, and goes on with the newest that says it coordinates itself. True when that is
    /// another device than before.
    @discardableResult
    func findLeader() async -> Bool {
        guard saved?.main == true else { return false }
        if let search { return await search.value }
        lost = true
        let task = Task { await self.look() }
        search = task
        defer { search = nil }
        return await task.value
    }

    private enum Heard { case one, settled }

    private func look() async -> Bool {
        guard let s = saved, s.main else { return false }
        let now = pairing
        let ids = ([s.at, s.home] + s.members.map(\.id)).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .filter { !routes(to: $0).isEmpty }
        // The one that is gone may take long to not answer: once one coordinates, the others have a moment to say
        // they do since later.
        await withTaskGroup(of: Heard.self) { group in
            for id in ids {
                group.addTask {
                    try? await self.signIn(id)
                    return .one
                }
            }
            var settling = false
            for await heard in group {
                if heard == .settled { break }
                guard !settling, leaders.values.contains(where: { $0.epoch >= s.epoch }) else { continue }
                settling = true
                let settle = d.settle
                group.addTask {
                    // check:allow-timer: bounded wait for the other devices' answers once one coordinates
                    try? await Task.sleep(for: settle)
                    return .settled
                }
            }
            for id in ids where leaders[id] == nil { signing[id]?.task.cancel() }
            group.cancelAll()
        }
        guard now == pairing, var next = saved else { return false }
        let best = ids.filter { (leaders[$0]?.epoch ?? -1) >= next.epoch }.max { leaders[$0]!.epoch < leaders[$1]!.epoch }
        guard let best, let lead = leaders[best] else {
            // The device in use may only now have said where the next one is.
            return next.members != s.members ? await look() : false
        }
        let moved = best != next.at
        lost = false
        offers = [:]
        (next.epoch, next.at, next.knows) = (lead.epoch, best, lead.knows)
        if !lead.members.isEmpty { next.members = lead.members }
        saved = next
        d.save(next)
        if moved { d.onMove() }
        return moved
    }

    // MARK: Taking over

    /// The owner lets the standby of `offer` coordinate: `sign` is this device's approval key, behind Face ID.
    /// It signs only for the device this app checked, only in place of the one it used, and with every removal it knows of.
    func takeOver(_ takeover: CantripClusterTakeover, signer: String,
                  sign: (_ text: String) async throws -> String) async throws {
        guard let s = saved, let known = offers[takeover.id], known.takeover == takeover, s.at == takeover.from else {
            throw Refused(code: "gone", message: "That's no longer needed. Check which device coordinates now.")
        }
        let now = pairing, id = takeover.id, path = "/api/v1/cluster/takeover"
        func ask(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
            if passes[id].map({ $0.until > d.now() }) != true { try await signIn(id) }
            return try await call(routes(to: id), access(id, passes[id]?.pass ?? ""), path, body)
        }
        let asked = try await ask(path, ["signerId": signer])
        guard now == pairing, let mine = saved else { throw CancellationError() }
        guard let p = asked["promotion"].flatMap({ CantripClusterGrant.read(CantripClusterPromotion.self, $0) }),
              p.clusterId == s.cluster, p.deviceId == id, p.publicKey == known.key, p.fromHolder == s.at, p.signerId == signer,
              p.fromEpoch >= mine.epoch, p.fromEpoch < Int.max, p.toEpoch == p.fromEpoch + 1 else {
            throw Refused(code: "mismatch", message: "\(takeover.name) asked for something else than taking over, so nothing was signed.")
        }
        var signed = p.knowing(mine.knows ?? .init())
        signed.signature = try await sign(try signed.text())
        guard now == pairing else { throw CancellationError() }
        let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(signed))
        do { _ = try await ask("\(path)/approve", ["promotion": body]) } catch let refused as Refused {
            // The answer got lost on one route, and the next one came while it was being done or after.
            guard ["coordinates", "busy"].contains(refused.code) else { throw refused }
        } catch { guard CantripRemoteError.isRouteFailure(error) else { throw error } }
        // Whatever arrived, only the device itself can say that it coordinates.
        for attempt in 0..<6 {
            if attempt > 0 { try await Task.sleep(for: d.settle) } // check:allow-timer: bounded wait for a takeover whose answer was lost
            await findLeader()
            guard now == pairing else { throw CancellationError() }
            if saved?.at == id { return }
        }
        throw CantripRemoteError.transport("\(takeover.name) hasn't said that it took over. This app keeps looking.")
    }

    // MARK: This device

    static var deviceKind: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "phone"
        #else
        return "mac"
        #endif
    }

    /// The app's name too: Cantrip and Familiar on one phone are two entries that can be removed apart.
    static var deviceName: String {
        #if os(iOS)
        let device = UIDevice.current.name
        #else
        let device = Host.current().localizedName ?? "Mac"
        #endif
        let app = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Cantrip"
        return "\(device) (\(app))"
    }
}

extension CantripRemoteAPI {
    /// `attempt` with what proves this app to the device behind `transport`. A pass that device no longer knows is
    /// replaced once: it did nothing with that request.
    func proven<T>(_ attempt: (CantripRemoteAPI) async throws -> T) async throws -> T {
        guard proof == nil, let follower = await CantripClusterFollower.following(token) else { return try await attempt(self) }
        var api = self
        let first = try await follower.proof(for: transport)
        api.proof = first
        do { return try await attempt(api) } catch CantripRemoteError.authentication {
            guard first.bearer != token else { throw CantripRemoteError.authentication }
            await follower.forget(first)
            api.proof = try await follower.proof(for: transport)
            return try await attempt(api)
        }
    }

    /// Tells the follower what an answer says about who coordinates.
    func heard(_ rank: String?) async {
        guard let rank else { return }
        await CantripClusterFollower.following(token)?.heard(rank, from: transport)
    }

    /// One POST for `CantripClusterFollower`, whose answer it reads itself whatever the status is.
    func ask(_ path: String, body: Data) async throws -> (status: Int, body: Data) {
        switch transport {
        case .lan(let endpoint):
            let answer = try await CantripLANRequest(endpoint: endpoint, token: token, method: "POST", path: path, body: body,
                                                     networkProfile: networkProfile, proof: proof, timeout: 5).run()
            return (answer.statusCode, answer.body)
        case .remote(let baseURL), .fallbackRemote(let baseURL):
            let url = try endpoint(path: path, baseURL: baseURL)
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.httpBody = body
            if !bearer.isEmpty { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (header, value) in accessToken?.headers(for: url) ?? [:] { request.setValue(value, forHTTPHeaderField: header) }
            do {
                let (data, response) = try await (urlSession ?? (networkProfile.usesWeakSignalTuning ? Self.cellularProbeSession : Self.probeSession)).data(for: request)
                guard let http = response as? HTTPURLResponse else { throw CantripRemoteError.invalidResponse }
                return (http.statusCode, data)
            } catch let error as URLError {
                if error.code == .cancelled { throw CancellationError() }
                throw CantripRemoteError.transport(error.localizedDescription)
            }
        }
    }
}
