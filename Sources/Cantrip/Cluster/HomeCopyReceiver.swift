import CryptoKit
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A device that keeps Home's copy: it waits at the main device for the next object, stores it as it came, sealed, and
/// opens only the memory, for the agents here to read. `home-copy.new` takes the place of `home-copy` once it is whole.
final class HomeCopyReceiver: @unchecked Sendable {
    private struct Out: Codable { var id: String, day: String, entry: String }
    let member: ClusterMember
    private var host: ClusterHost { member.host }
    private let lock = NSLock()
    private var loop: Task<Void, Never>?, sending = false
    // Only in the loop, which is one task at a time.
    private var objects: HomeCopyObjects?, next: HomeCopyObjects?
    /// Where this device keeps its memory.
    var memory: () -> URL = { URL(fileURLWithPath: AppSettings.shared.memoryPath) }

    init(_ member: ClusterMember) { self.member = member }

    static func folder(_ host: ClusterHost) -> URL { host.folder.appendingPathComponent("home-copy") }
    private static func flag(_ host: ClusterHost) -> URL { host.folder.appendingPathComponent("home-copy-on") }
    private var newer: URL { host.folder.appendingPathComponent("home-copy.new") }
    private var outbox: URL { host.folder.appendingPathComponent("home-outbox.json") }

    /// Whether the cluster keeps copies, as this device last heard.
    static func isOn(_ host: ClusterHost) -> Bool { FileManager.default.fileExists(atPath: flag(host).path) }

    /// The main device stepped down: its own log is the copy it has now.
    static func becomeCopy(_ host: ClusterHost) {
        let log = host.folder.appendingPathComponent("home-log"), fm = FileManager.default
        guard fm.fileExists(atPath: log.path) else { return }
        try? fm.removeItem(at: folder(host))
        try? fm.moveItem(at: log, to: folder(host))
        try? fm.removeItem(at: folder(host).appendingPathComponent("state.json"))
        try? PrivateFile.write(Data(), to: flag(host))
    }

    /// What each heartbeat's answer says. True when it changed.
    func set(_ on: Bool) -> Bool {
        guard on != Self.isOn(host) else { return false }
        if on { try? PrivateFile.write(Data(), to: Self.flag(host)); return true }
        stop()
        Self.erase(host, memory())
        return true
    }

    static func erase(_ host: ClusterHost, _ memory: URL) {
        HomeCopyMemory.unlock(memory, cluster: host.folder)
        for name in ["home-copy", "home-copy.new", "home-copy-on", "home-outbox.json"] { try? FileManager.default.removeItem(at: host.folder.appendingPathComponent(name)) }
    }

    func start() {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task.detached(priority: .utility) { [weak self] in
                var pause = 1.0
                self?.open()
                while !Task.isCancelled, let self {
                    if await self.poll() { pause = 1; continue }
                    pause = min(pause * 2, 10)
                    try? await Task.sleep(for: .seconds(pause)) // check:allow-timer: the main device is away; bounded backoff before asking again
                }
            }
        }
        send()
    }

    func stop() { lock.withLock { loop?.cancel(); loop = nil } }

    private func open() {
        objects = HomeCopyObjects(Self.folder(host))
        next = FileManager.default.fileExists(atPath: newer.path) ? HomeCopyObjects(newer) : nil
        if next?.meta == nil { next = nil }
    }

    private static func json<T: Encodable>(_ v: T) -> Any { (try? JSONEncoder().encode(v)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull() }
    private static func decode<T: Decodable>(_ type: T.Type, _ v: Any?) -> T? { v.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder().decode(type, from: $0) } }

    private func poll() async -> Bool {
        guard let m = member.membership, let host = URL(string: m.address)?.host, HomeCopy.isOwnNetwork(host), let objects else { return false }
        let nonce = ClusterCrypto.randomNonceText(), at = next ?? objects
        var body: [String: Any] = ["nonce": nonce, "log": at.meta?.log ?? "", "n": at.head]
        if let has = objects.report { body["has"] = Self.json(has) }
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let reply = try? await member.request(m.address, "POST", HomeCopy.route, body: data, signedAs: m.deviceId, timeout: 45), reply.status == 200,
              let payload = reply.json["payload"] as? String, let signature = reply.json["signature"] as? String,
              let text = try? StandbyFeed.signedText(m.deviceId, nonce, payload), ClusterCrypto.verify(text, signature: signature, publicKey: m.coordinatorKey),
              !Task.isCancelled, let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { return false }
        do {
            if json["want"] as? Bool == true { try await give(m) }
            if json["wait"] as? Bool == true { return false } // Asked again a little later.
            guard let meta = Self.decode(HomeCopy.Meta.self, json["meta"]), let new = Self.decode([HomeCopy.Record].self, json["objects"]) else { return true }
            try await take(meta, new, m)
            return true
        } catch {
            if !(error is CancellationError) { Log.write("home-copy: a part didn't arrive: \((error as? ClusterError)?.code ?? error.localizedDescription)") }
            return false
        }
    }

    private func take(_ meta: HomeCopy.Meta, _ new: [HomeCopy.Record], _ m: ClusterMember.Membership) async throws {
        // The coordinator that answers began it, so nobody else's log is ever taken from here.
        guard meta.by == m.coordinatorId, meta.isSigned(m.coordinatorKey), let objects else { throw ClusterError(code: "bad-signature", message: "Home's copy isn't signed by the main device.", status: 409) }
        let current = objects.meta?.log == meta.log, to: HomeCopyObjects
        if current { to = objects } else if let next, next.meta?.log == meta.log { to = next } else {
            to = HomeCopyObjects(newer)
            try to.begin(meta)
            next = to
        }
        if to.meta != meta { try to.set(meta) }
        for r in new where r.n > to.head {
            do { try await fetch(meta.log, r, to: to.file(r.n), m) } catch let e as ClusterError where e.code == "no-copy" {
                continue // Replaced meanwhile: the next answer names the newer one.
            }
            guard !Task.isCancelled else { throw CancellationError() }
            try to.note(r)
        }
        if current { return try remember(new) }
        guard meta.whole > 0, to.head >= meta.whole else { return }
        try? FileManager.default.removeItem(at: Self.folder(host))
        try FileManager.default.moveItem(at: newer, to: Self.folder(host))
        open()
        Log.write("home-copy: whole here, \((self.objects?.bytes ?? 0) / 1_000_000) MB")
        try remember(nil)
    }

    private func fetch(_ log: String, _ r: HomeCopy.Record, to file: URL, _ m: ClusterMember.Membership) async throws {
        guard r.size <= HomeCopy.largestFile + 10_000 else { throw ClusterError(code: "too-large", message: "A part of Home's copy is too large.", status: 413) }
        var all = Data(), index = 0, end = false
        while !end {
            let reply = try await member.request(m.address, "GET", "\(HomeCopy.route)/\(log)/\(r.n)/\(index)", signedAs: m.deviceId, timeout: 60)
            guard reply.status == 200, let data = (reply.json["data"] as? String).flatMap({ Data(base64Encoded: $0) }), all.count + data.count <= r.size else {
                throw ClusterError(code: reply.json["code"] as? String ?? "transfer", message: "A part of Home's copy didn't arrive.", status: 409)
            }
            all += data
            end = reply.json["end"] as? Bool ?? true
            index += 1
        }
        guard HomeCopy.hash(all) == r.hash else { throw ClusterError(code: "damaged", message: "A part of Home's copy didn't arrive whole.", status: 409) }
        try PrivateFile.write(all, to: file)
    }

    /// The memory as the main device has it, for the agents here. Nil: everything, after a new copy.
    private func remember(_ new: [HomeCopy.Record]?) throws {
        guard let objects, let meta = objects.meta, let me = member.membership?.deviceId, let key = HomeCopy.openKey(meta, me, try host.deviceKey()) else { return }
        let memory = HomeCopyMemory(memory(), cluster: host.folder)
        var all: Set<String> = []
        // By size, a database row never being one: what a file is called is sealed too.
        for r in (new ?? objects.after(0, most: .max)) where objects.records[r.n] != nil {
            switch try HomeCopy.open(Data(contentsOf: objects.file(r.n)), r, log: meta.log, key: key) {
            case .file(let path, _, let modified, let data) where path.hasPrefix("memory/"):
                try memory.write(path, data, modified: modified)
                all.insert(path)
            case .gone(let path) where path.hasPrefix("memory/"):
                try memory.remove(path)
                all.remove(path)
            default: break
            }
        }
        if new == nil { try memory.finish(all) } else { try memory.save() }
    }

    /// A new main device lacks what this one has.
    private func give(_ m: ClusterMember.Membership) async throws {
        guard let objects, let meta = objects.meta else { return }
        let body = try JSONSerialization.data(withJSONObject: ["meta": Self.json(meta), "objects": Self.json(objects.after(0, most: .max))])
        while true {
            let reply = try await member.request(m.address, "POST", "\(HomeCopy.route)/give", body: body, signedAs: m.deviceId, timeout: 60)
            guard reply.status == 200, let missing = reply.json["missing"] as? [Int] else { throw ClusterError(code: reply.json["code"] as? String ?? "transfer", message: "The copy wasn't taken.", status: 409) }
            guard !missing.isEmpty else { return Log.write("home-copy: gave \(m.coordinatorId) its copy") }
            for n in missing {
                var index = 0, end = false
                while !end {
                    let part = try objects.read(n, index)
                    let answer = try await member.request(m.address, "POST", "\(HomeCopy.route)/give/\(n)/\(index)", body: try JSONSerialization.data(withJSONObject: ["data": part.data.base64EncodedString(), "end": part.end]), signedAs: m.deviceId, timeout: 60)
                    guard answer.status == 200 else { throw ClusterError(code: answer.json["code"] as? String ?? "transfer", message: "The copy wasn't taken.", status: 409) }
                    (index, end) = (index + 1, part.end)
                }
            }
        }
    }

    // MARK: What the tabs here said

    private func waiting() -> [Out] { ((try? PrivateFile.read([Out].self, from: outbox)) ?? nil) ?? [] }

    /// For the main device's memory: kept here until that one has it.
    func forward(_ day: String, _ entry: String) {
        lock.withLock { try? PrivateFile.write(waiting() + [Out(id: UUID().uuidString, day: day, entry: entry)], to: outbox) }
        send()
    }

    func send() {
        guard lock.withLock({ () -> Bool in if sending { return false }; sending = true; return true }) else { return }
        Task.detached(priority: .utility) { [self] in
            while let first = lock.withLock({ waiting().first }), let m = member.membership, HomeCopy.isOwnNetwork(URL(string: m.address)?.host ?? ""),
                  let data = try? JSONSerialization.data(withJSONObject: ["id": first.id, "day": first.day, "entry": first.entry]),
                  let reply = try? await member.request(m.address, "POST", "\(HomeCopy.route)/exchange", body: data, signedAs: m.deviceId, timeout: 30), reply.status == 200 || reply.status == 400 {
                lock.withLock { try? PrivateFile.write(waiting().filter { $0.id != first.id }, to: outbox) }
            }
            lock.withLock { sending = false }
        }
    }

    /// This device is the main one now: what it still had to say goes into its own memory.
    static func keepOwn(_ host: ClusterHost, _ memory: URL) {
        let file = host.folder.appendingPathComponent("home-outbox.json")
        for o in ((try? PrivateFile.read([Out].self, from: file)) ?? nil) ?? [] {
            do { try HomeCopyExchanges.add(["id": o.id, "day": o.day, "entry": o.entry], to: memory, host) } catch { return }
        }
        try? FileManager.default.removeItem(at: file)
    }
}
#endif
