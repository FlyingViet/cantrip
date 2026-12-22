import Foundation

// Adopting a device on the local network (design section 10.2): the messages, what the new device
// allows, and what counts as local. No sockets here, so the tests drive both sides directly.
// Mirrors adoption.ts; both are checked against Tests/Fixtures/cluster/adoption.json.

/// What a device showing *Ready to adopt* answers a hello with. Never the code.
public struct AdoptionOffer: Codable, Equatable, Sendable {
    public var deviceId, name, system, publicKey, nonce, tier: String
    public var roles: [String]
    public var `protocol`: Int
    public var expiresAt: Int64

    public init(deviceId: String, name: String, system: String, publicKey: String, nonce: String, tier: String = DeviceTier.member.rawValue,
                roles: [String] = ["runner", "executor", "service", "storage"], protocol proto: Int = ClusterProtocol.version, expiresAt: Int64) {
        (self.deviceId, self.name, self.system, self.publicKey, self.nonce) = (deviceId, name, system, publicKey, nonce)
        (self.tier, self.roles, self.protocol, self.expiresAt) = (tier, roles, proto, expiresAt)
    }

    static let usualRoles: Set<String> = ["runner", "executor", "service", "storage"]

    /// Worth showing: it asks for no more than a device that joins from a terminal does.
    public var isPlausible: Bool {
        func plain(_ s: String, _ most: Int) -> Bool { !s.isEmpty && s.count <= most && !s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) } }
        return tier == DeviceTier.member.rawValue && !roles.isEmpty && Self.usualRoles.isSuperset(of: roles) && ClusterCrypto.bytes(publicKey)?.count == 32
            && deviceId.range(of: "^[A-Za-z0-9._-]{1,64}$", options: .regularExpression) != nil && plain(name, 64) && plain(system, 64) && plain(nonce, 64)
    }

    /// Everything the owner saw and signed, plus the main device's key. A change on the way makes the proof fail.
    func context(mainKey: String) -> [UInt8] {
        ClusterPAKE.context([ClusterAdoption.version, mainKey, publicKey, nonce, String(expiresAt), deviceId, name, system, tier,
                             ClusterText.sortedList(roles), String(self.protocol)])
    }
}

/// Where the new device finishes its join, sent only once both sides proved the code.
public struct AdoptionInvitation: Codable, Equatable, Sendable {
    public var address, requestId, mainKey: String
}

/// One message. Which fields it has depends on `type`.
public struct AdoptionMessage: Codable, Equatable, Sendable {
    public var type: String
    public var offer: AdoptionOffer?
    public var nonce, key, sid, message, proof, sealed, code, error: String?

    public init(_ type: String) { self.type = type }

    static func refusal(_ e: ClusterError) -> AdoptionMessage {
        var m = AdoptionMessage("refused")
        (m.code, m.error) = (e.code, e.message)
        return m
    }

    /// The other side's refusal, as an error here. Its words are fixed: the network's text is never shown.
    func expect(_ type: String) throws -> AdoptionMessage {
        if self.type == type { return self }
        throw ClusterAdoption.error(self.type == "refused" ? code ?? "" : "")
    }
}

public enum ClusterAdoption {
    static let version = "cantrip-adopt-v1"
    public static let service = "_cantrip-adopt._tcp"
    public static let maximumFrame = 16_384
    /// Longest wait for one message.
    public static let timeout: TimeInterval = 10
    public static let codeTTL: Int64 = 300_000
    static let wrongPerCode = 3, wrongPerScreen = 10

    public static func error(_ code: String) -> ClusterError {
        switch code {
        case "wrong-code": return ClusterError(code: code, message: "Wrong code. Check the code on the new device and try again.", status: 403)
        case "stale": return ClusterError(code: code, message: "The code on the new device changed. Find it again and use the new code.", status: 409)
        case "busy": return ClusterError(code: code, message: "Someone else is adopting that device right now. Try again in a moment.", status: 409)
        case "unreachable": return ClusterError(code: code, message: "The new device can't reach this one over Tailscale. Sign in to Tailscale on it, then try again.", status: 502)
        case "not-local": return ClusterError(code: code, message: "Both devices have to be on the same network.", status: 403)
        case "closed": return ClusterError(code: code, message: "That device no longer shows Ready to adopt.", status: 410)
        default: return ClusterError(code: "adoption", message: "The adoption didn't finish. Try again.", status: 502)
        }
    }

    // MARK: Frames

    /// Four bytes of length, then JSON.
    public static func frame(_ m: AdoptionMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(m)
        guard body.count <= maximumFrame else { throw error("") }
        return withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body
    }

    /// The length a header announces; nil when it's more than anything we send.
    public static func length(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        let n = header.reduce(0) { $0 << 8 | Int($1) }
        return (1...maximumFrame).contains(n) ? n : nil
    }

    public static func read(_ body: Data) throws -> AdoptionMessage {
        guard let m = try? JSONDecoder().decode(AdoptionMessage.self, from: body) else { throw error("") }
        return m
    }

    static func base64(_ bytes: [UInt8]) -> String { Data(bytes).base64EncodedString() }
    static func bytes(_ text: String?, _ count: Int) throws -> [UInt8] {
        guard let text, let data = Data(base64Encoded: text), data.count == count else { throw error("") }
        return [UInt8](data)
    }

    static func seal<T: Encodable>(_ type: String, _ value: T, _ session: ClusterPAKESession) throws -> AdoptionMessage {
        var m = AdoptionMessage(type)
        m.sealed = base64(try session.seal(try JSONEncoder().encode(value)))
        return m
    }

    static func open<T: Decodable>(_ type: T.Type, _ m: AdoptionMessage, _ session: ClusterPAKESession) throws -> T {
        guard let text = m.sealed, let data = Data(base64Encoded: text) else { throw error("") }
        guard let value = try? JSONDecoder().decode(type, from: session.open([UInt8](data))) else { throw error("") }
        return value
    }

    /// The new device signs this with the key it offered, so nobody can enroll a key they don't hold.
    static func possession(sid: String, mainKey: String, publicKey: String, requestId: String) throws -> String {
        try ClusterText.canonical("adopt", [("sid", sid), ("main", mainKey), ("key", publicKey), ("request", requestId)])
    }

    // MARK: Local only

    /// An address of a Wi-Fi or Ethernet interface, with its subnet.
    public struct Interface: Equatable, Sendable {
        public var address: [UInt8]
        public var prefix: Int
        public init(address: [UInt8], prefix: Int) { (self.address, self.prefix) = (address, prefix) }
    }

    /// Four or sixteen bytes; an IPv4 address inside IPv6 counts as IPv4.
    public static func address(_ text: String) -> [UInt8]? {
        let plain = String(text.split(separator: "%", omittingEmptySubsequences: false)[0])
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, plain, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        guard inet_pton(AF_INET6, plain, &v6) == 1 else { return nil }
        let b = withUnsafeBytes(of: &v6) { Array($0) }
        return b.prefix(12).elementsEqual([UInt8](repeating: 0, count: 10) + [255, 255]) ? Array(b.suffix(4)) : b
    }

    /// Loopback, and what Tailscale gives out (100.64/10 and fd7a:115c:a1e0::/48).
    static func isRefused(_ a: [UInt8]) -> Bool {
        if a.count == 4 { return a[0] == 127 || a[0] == 0 || (a[0] == 100 && a[1] & 0xc0 == 64) }
        return a.dropLast().allSatisfy { $0 == 0 } || a.starts(with: [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0])
    }

    static func matches(_ a: [UInt8], _ b: [UInt8], bits: Int) -> Bool {
        guard a.count == b.count, bits > 0, bits <= a.count * 8 else { return false }
        for i in 0..<a.count {
            let left = bits - i * 8
            if left <= 0 { break }
            let mask: UInt8 = left >= 8 ? 255 : ~(255 >> UInt8(left))
            if a[i] & mask != b[i] & mask { return false }
        }
        return true
    }

    /// Whether a connection between `own` and `peer` stays on the local network: `own` is a Wi-Fi or
    /// Ethernet address of this device and `peer` is in that address's subnet.
    public static func isLocal(own: String, peer: String, interfaces: [Interface]) -> Bool {
        guard let own = address(own), let peer = address(peer), !isRefused(own), !isRefused(peer) else { return false }
        return interfaces.contains { $0.address == own && matches(own, peer, bits: $0.prefix) }
    }
}

/// The new device while its *Ready to adopt* screen is open: the code, and how many guesses are left.
/// Not thread-safe; one queue owns it.
public final class AdoptableDevice {
    public private(set) var code = ""
    public private(set) var offer: AdoptionOffer
    /// False after too many wrong codes: the screen closes.
    public private(set) var isOpen = true
    private var wrongForCode = 0, wrong = 0
    private weak var current: Attempt?
    /// The code or the open state changed.
    public var onChange: (() -> Void)?
    let sign: (String) throws -> String

    public init(offer: AdoptionOffer, now: Int64, sign: @escaping (String) throws -> String) {
        self.offer = offer
        self.sign = sign
        renew(now)
    }

    private func renew(_ now: Int64) {
        code = String(format: "%06d", Int.random(in: 0..<1_000_000))
        offer.nonce = UUID().uuidString.lowercased()
        offer.expiresAt = now + ClusterAdoption.codeTTL
        wrongForCode = 0
        onChange?()
    }

    /// A new code when the old one ran out, but not under an adoption that is under way.
    public func refresh(_ now: Int64) { if isOpen, current == nil, now >= offer.expiresAt { renew(now) } }

    /// A main device is typing the code, or finishing with it.
    public var isBusy: Bool { current != nil }

    /// A fresh code when this one runs out too soon to be read somewhere else and typed.
    public func renew(ifUnder ms: Int64, _ now: Int64) { if isOpen, current == nil, offer.expiresAt - now < ms { renew(now) } }

    public func close() {
        isOpen = false
        code = ""
        onChange?()
    }

    public func attempt() -> Attempt { Attempt(self) }

    /// One connection from a main device.
    public final class Attempt {
        private let device: AdoptableDevice
        private var session: ClusterPAKESession?
        private var sid = "", mainKey = "", mainMessage: [UInt8] = []
        public private(set) var invitation: AdoptionInvitation?
        /// The main device admitted this one.
        public private(set) var isDone = false
        private var counted = false

        init(_ device: AdoptableDevice) { self.device = device }

        /// The reply to one message; nil when there is none, or when `invitation` waits for `accept` or `refuse`.
        /// After a refusal the connection closes.
        public func receive(_ m: AdoptionMessage, now: Int64) -> (reply: AdoptionMessage?, close: Bool) {
            do {
                guard device.isOpen else { throw ClusterAdoption.error("closed") }
                switch m.type {
                case "hello":
                    device.refresh(now)
                    var reply = AdoptionMessage("offer")
                    reply.offer = device.offer
                    return (reply, false)
                case "start":
                    guard session == nil, !counted else { throw ClusterAdoption.error("") }
                    device.refresh(now)
                    guard m.nonce == device.offer.nonce, now < device.offer.expiresAt else { throw ClusterAdoption.error("stale") }
                    guard device.current == nil else { throw ClusterAdoption.error("busy") }
                    guard let key = m.key, let sid = m.sid else { throw ClusterAdoption.error("") }
                    _ = try ClusterAdoption.bytes(key, 32)
                    let ya = try ClusterAdoption.bytes(m.message, ClusterPAKE.pointBytes)
                    let pake = try ClusterPAKE(side: .device, code: device.code, context: device.offer.context(mainKey: key), sid: ClusterAdoption.bytes(sid, 16))
                    let session = try pake.finish(ya)
                    // The proof below tells the other side whether its guess was right, so it counts from here.
                    device.current = self
                    counted = true
                    device.wrongForCode += 1
                    device.wrong += 1
                    (self.session, self.sid, mainKey) = (session, sid, key)
                    var reply = AdoptionMessage("answer")
                    reply.message = ClusterAdoption.base64(pake.message)
                    reply.proof = ClusterAdoption.base64(session.proof)
                    return (reply, false)
                case "invite":
                    guard let session, invitation == nil else { throw ClusterAdoption.error("") }
                    try session.check(ClusterAdoption.bytes(m.proof, ClusterPAKE.macBytes))
                    let invitation = try ClusterAdoption.open(AdoptionInvitation.self, m, session)
                    guard invitation.mainKey == mainKey else { throw ClusterAdoption.error("") }
                    self.invitation = invitation
                    // Only someone who read the code gets here.
                    counted = false
                    device.wrongForCode -= 1
                    device.wrong -= 1
                    return (nil, false)
                case "done":
                    guard let session, invitation != nil, try ClusterAdoption.open(String.self, m, session) == "admitted" else { throw ClusterAdoption.error("") }
                    isDone = true
                    return (nil, true)
                default: throw ClusterAdoption.error("")
                }
            } catch {
                end(now)
                return (.refusal(error as? ClusterError ?? ClusterAdoption.error("")), true)
            }
        }

        /// The invited device can reach the main one and saved where to finish.
        public func accept() throws -> AdoptionMessage {
            guard let session, let invitation else { throw ClusterAdoption.error("") }
            let text = try ClusterAdoption.possession(sid: sid, mainKey: mainKey, publicKey: device.offer.publicKey, requestId: invitation.requestId)
            return try ClusterAdoption.seal("accept", try device.sign(text), session)
        }

        public func refuse(_ code: String, now: Int64) -> AdoptionMessage {
            end(now)
            return .refusal(ClusterAdoption.error(code))
        }

        /// The connection is over, however it ended. A wrong code costs what `receive` already counted.
        public func end(_ now: Int64) {
            guard device.current === self else { return }
            device.current = nil
            guard counted, device.isOpen else { return }
            counted = false
            if device.wrong >= ClusterAdoption.wrongPerScreen { device.close() }
            else if device.wrongForCode >= ClusterAdoption.wrongPerCode { device.renew(now) }
        }
    }
}

/// The main device's side of one adoption, after the owner's approval was checked.
public final class AdoptionByMain {
    private let offer: AdoptionOffer
    private let mainKey: String
    private let pake: ClusterPAKE
    private let sid: String
    private var session: ClusterPAKESession?
    private var requestId = ""

    public init(offer: AdoptionOffer, code: String, mainKey: String) throws {
        let sid = (0..<16).map { _ in UInt8.random(in: 0...255) }
        (self.offer, self.mainKey, self.sid) = (offer, mainKey, ClusterAdoption.base64(sid))
        pake = try ClusterPAKE(side: .main, code: code, context: offer.context(mainKey: mainKey), sid: sid)
    }

    public func start() -> AdoptionMessage {
        var m = AdoptionMessage("start")
        (m.nonce, m.key, m.sid, m.message) = (offer.nonce, mainKey, sid, ClusterAdoption.base64(pake.message))
        return m
    }

    /// Checks that the device knows the code, then proves it back and says where to finish.
    public func invite(_ answer: AdoptionMessage, address: String, requestId: String) throws -> AdoptionMessage {
        let answer = try answer.expect("answer")
        let session = try pake.finish(ClusterAdoption.bytes(answer.message, ClusterPAKE.pointBytes))
        do { try session.check(ClusterAdoption.bytes(answer.proof, ClusterPAKE.macBytes)) } catch { throw ClusterAdoption.error("wrong-code") }
        (self.session, self.requestId) = (session, requestId)
        var m = try ClusterAdoption.seal("invite", AdoptionInvitation(address: address, requestId: requestId, mainKey: mainKey), session)
        m.proof = ClusterAdoption.base64(session.proof)
        return m
    }

    /// The device accepted, and holds the key it offered.
    public func accepted(_ m: AdoptionMessage) throws {
        guard let session else { throw ClusterAdoption.error("") }
        let signature = try ClusterAdoption.open(String.self, m.expect("accept"), session)
        let text = try ClusterAdoption.possession(sid: sid, mainKey: mainKey, publicKey: offer.publicKey, requestId: requestId)
        guard ClusterCrypto.verify(text, signature: signature, publicKey: offer.publicKey) else { throw ClusterAdoption.error("") }
    }

    public func done() throws -> AdoptionMessage {
        guard let session else { throw ClusterAdoption.error("") }
        return try ClusterAdoption.seal("done", "admitted", session)
    }
}

/// *Add a device* on the Devices page (design section 19.4). Mirrors adoptionSection in adoption.ts.
public struct AdoptionView: Codable {
    public struct Found: Codable { public var id: String; public var offer: AdoptionOffer
        public init(id: String, offer: AdoptionOffer) { (self.id, self.offer) = (id, offer) } }
    /// This host's own window; otherwise a paired device.
    public var local: Bool
    /// This device is in no cluster, so it could be adopted itself.
    public var alone: Bool
    /// "Allow adopting this device".
    public var allowed: Bool
    /// The device showing the page can sign, or can be set up to.
    public var clustered: Bool
    public var host: String
    /// What goes with the approval, by name.
    public var also: [ClusterShareItem]
    public var found: [Found]
    /// "ready", "joining" or why it stopped, while this device offers itself or just did.
    public var offering: String?
    /// The phone its code went to.
    public var sentTo: String?

    public init(local: Bool, alone: Bool, allowed: Bool, clustered: Bool, host: String, also: [ClusterShareItem], found: [Found], offering: String? = nil, sentTo: String? = nil) {
        (self.local, self.alone, self.allowed, self.clustered, self.host, self.also, self.found) = (local, alone, allowed, clustered, host, also, found)
        (self.offering, self.sentTo) = (offering, sentTo)
    }
}

extension ClusterDevicesPage {
    public static let adoptionID = "adoption"

    public static func adoptionSection(_ v: AdoptionView) -> [String: Any] {
        var fields: [[String: Any]] = []
        for f in v.found {
            let o = f.offer
            var signed: [String: Any] = ["kind": "join", "adopt": true, "requestId": f.id, "name": o.name, "publicKey": o.publicKey, "tailnetNode": "", "tier": o.tier,
                                         "roles": o.roles.sorted(), "nonce": o.nonce, "expiresAt": o.expiresAt, "needsCode": true, "also": v.also.map(\.json)]
            var field = action("cluster.adopt.\(f.id)", "Adopt \(o.name)…", help: "\(o.system) · shows Ready to adopt")
            if v.local {
                signed["byHost"] = true
            } else {
                field["readOnly"] = true
                field["readOnlyReason"] = v.clustered ? signedReason : "Set up this device to approve first, or adopt it on \(v.host)."
            }
            field["signed"] = signed
            fields.append(field)
        }
        // Right under what it unlocks, also in a cluster, where Who can approve is far down the page.
        if !v.local, !v.found.isEmpty {
            var enroll = action("cluster.enroll", "Use This Device to Approve…")
            enroll["signed"] = ["kind": "enroll", "host": v.host]
            if v.clustered { (enroll["readOnly"], enroll["readOnlyReason"]) = (true, signedReason) }
            fields.append(enroll)
        }
        fields.append(action("cluster.find", "Find a Device to Adopt", help: "Looks for devices on \(v.host)'s network that show Ready to adopt."))
        if v.alone, let offering = v.offering {
            switch offering {
            case "ready":
                let sent = v.sentTo.map { " · code sent to \($0)" } ?? ""
                fields.append(info("cluster.adoptable.state", "This device", "Ready to adopt\(sent) · stops by itself after 15 minutes"))
                fields.append(action("cluster.adoptable.stop", "Stop Offering This Device"))
            case "joining": fields.append(info("cluster.adoptable.state", "This device", "Joining…"))
            default: fields.append(info("cluster.adoptable.state", "This device", offering, tone: "warning"))
            }
        }
        if v.local, v.alone {
            if v.allowed {
                fields.append(action("cluster.adoptable.show", "Get This Device Adopted…", help: "Shows a code to type on the device it should join."))
                fields.append(action("cluster.adoptable.off", "Don't Allow Adopting This Device"))
            } else {
                fields.append(action("cluster.adoptable.on", "Allow Adopting This Device"))
            }
        } else if v.alone, v.allowed {
            // Live only in Cantrip on an iPhone or iPad, which can prove what it is.
            var code = action("cluster.adoptable.code", "Get This Device Adopted…", help: "Shows a code to type on the device it should join.")
            (code["readOnly"], code["readOnlyReason"]) = (true, "Use Cantrip on your iPhone, or do this on \(v.host).")
            code["signed"] = ["kind": "code", "host": v.host]
            fields.append(code)
        }
        return ["id": adoptionID, "title": "Add a device", "fields": fields,
                "footer": "On the new device, open Cantrip and choose Get This Device Adopted. The two devices have to be on the same network; you can be anywhere."]
    }
}
