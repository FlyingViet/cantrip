import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// How the coordinator reaches a tab on another device (design section 7.3). The member asks for
/// work with one waiting request, so nothing new listens on it: the coordinator answers with calls
/// (a client's request for a tab the member runs, or a step of a move) and the member sends what
/// they gave. Every request is signed by the member, every list of calls by the coordinator.
final class ClusterRelay: @unchecked Sendable {
    static let shared = ClusterRelay()
    static let prefixes = ["/cluster/v1/relay/", "/cluster/v1/transfer/"]
    static let chunk = 4_000_000

    struct Chunk { var status: Int, contentType: String, data: Data, end: Bool }
    private struct Call {
        var number: Int, device: String, body: [String: Any]
        /// False stops the call on the member.
        var sink: (Chunk) -> Bool
        /// Instead of `sink`: says when the next part may come, so a slow client isn't sent more than it takes.
        var later: ((Chunk, @escaping (Bool) -> Void) -> Void)?
        var next = 0
        var stopped = false
    }
    private struct Device {
        var waiter: (([String: Any]) -> Void)?
        var timer: DispatchSourceTimer?
        var seen = Date.distantPast
        var busy: String?
        /// It knew the names to look for when it said so.
        var looked = false
    }
    private struct Transfer { var writer: String, reader: String, sizes: [String: Int] = [:] }

    var host: ClusterHost = .shared
    var waitSeconds = 20.0, graceSeconds = 8.0
    /// Names of processes no tab may disturb.
    var protected: () -> [String] = { [] }
    /// A member told what it runs, which tabs changed, or that one was closed there.
    var onReport: ((_ device: String, _ hosted: [String: Int], _ staged: [String: Int]) -> Void)?
    /// Tabs it keeps from working, for a move.
    var onHeld: ((_ device: String, _ held: [String]) -> Void)?
    var onRows: ((_ device: String, _ rows: [(id: UUID, epoch: Int, row: [String: Any])]) -> Void)?
    var onCards: ((_ device: String, _ cards: [[String: Any]]) -> Void)?
    var onPrompts: ((_ device: String, _ prompts: [[String: Any]]) -> Void)?
    var onNotice: ((_ device: String, _ notice: [String: Any]) -> Void)?
    var onOnline: (() -> Void)?

    private let lock = NSLock()
    private let session = UUID().uuidString
    private var devices: [String: Device] = [:]
    private var calls: [String: Call] = [:]
    private var transfers: [String: Transfer] = [:]
    private var number = 0

    func isOnline(_ device: String) -> Bool {
        lock.withLock { devices[device].map { $0.waiter != nil || Date().timeIntervalSince($0.seen) < graceSeconds } ?? false }
    }

    /// The protected process a device said it runs.
    func busy(_ device: String) -> String? { lock.withLock { devices[device]?.busy } }

    /// Whether `busy` can be trusted. A device learns the names with its first answer, so what it says before that, or
    /// before it asked at all, is nothing.
    func knowsBusy(_ device: String) -> Bool { protected().isEmpty || isOnline(device) && lock.withLock { devices[device]?.looked == true } }

    // MARK: Calls

    /// Sends a call; `sink` gets its answer in order, off the main thread.
    @discardableResult
    func start(_ device: String, _ body: [String: Any], later: ((Chunk, @escaping (Bool) -> Void) -> Void)? = nil, sink: @escaping (Chunk) -> Bool = { _ in true }) -> String {
        let id = UUID().uuidString
        let answer = lock.withLock { () -> (() -> Void)? in
            number += 1
            calls[id] = Call(number: number, device: device, body: body.merging(["call": id, "n": number]) { $1 }, sink: sink, later: later)
            return answerLocked(device, seen: 0)
        }
        answer?()
        return id
    }

    /// Stops a call: a client went away.
    func stop(_ id: String) { lock.withLock { calls[id]?.stopped = true } }

    /// One step of a move on another device.
    func step(_ device: String, _ op: String, _ arguments: [String: Any], seconds: Double) async throws -> [String: Any] {
        final class Once: @unchecked Sendable {
            let lock = NSLock()
            var continuation: CheckedContinuation<(Int, Data), Error>?
            var data = Data()
            func finish(_ result: Result<(Int, Data), Error>) { lock.withLock { () -> CheckedContinuation<(Int, Data), Error>? in defer { continuation = nil }; return continuation }?.resume(with: result) }
        }
        guard isOnline(device) else { throw ClusterError(code: "offline", message: "That device isn't connected right now.", status: 503) }
        let once = Once(), timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        defer { timer.cancel() }
        let (status, data) = try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Int, Data), Error>) in
            once.continuation = c
            let id = start(device, ["kind": "step", "op": op, "arguments": arguments]) { chunk in
                once.data.append(chunk.data)
                if chunk.end { once.finish(.success((chunk.status, once.data))) }
                return true
            }
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler { [weak self] in
                self?.stop(id)
                once.finish(.failure(ClusterError(code: "unknown", message: "That device didn't answer in time.", status: 504)))
            }
            timer.resume()
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else {
            throw ClusterError(code: json["code"] as? String ?? "failed", message: json["error"] as? String ?? "That device couldn't do it.", status: status)
        }
        return json
    }

    private func answerLocked(_ device: String, seen: Int) -> (() -> Void)? {
        guard let waiter = devices[device]?.waiter else { return nil }
        let due = calls.values.filter { $0.device == device && $0.number > seen && $0.next == 0 && !$0.stopped }.sorted { $0.number < $1.number }
        guard !due.isEmpty else { return nil }
        devices[device]?.waiter = nil
        expectLocked(device)
        let bodies = due.map(\.body)
        return { waiter(["calls": bodies]) }
    }

    /// Files of a move that `writer` may send and `reader` may fetch, until `endTransfer`.
    func beginTransfer(_ move: String, writer: String, reader: String) { lock.withLock { transfers[move] = Transfer(writer: writer, reader: reader) } }
    func endTransfer(_ move: String) {
        lock.withLock { transfers[move] = nil }
        try? FileManager.default.removeItem(at: ClusterRunner.file(move, "tab").deletingLastPathComponent())
    }

    // MARK: Requests from members

    static func takes(_ path: String) -> Bool { prefixes.contains(where: path.hasPrefix) }

    func handle(method: String, path: String, headers: [String: String], body: Data, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
                onGone: @escaping (@escaping () -> Void) -> Void = { _ in }, reply: @escaping (ClusterHost.Reply) -> Void) {
        do {
            guard let k = host.openKernel(), k.clusterId != nil else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
            let device = try host.authenticate(k, method: method, path: path, headers: headers, body: body, now: now)
            guard device.tier == .member, device.state != .removed else { throw ClusterError(code: "tier", message: "Only full members run tabs.", status: 403) }
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            let parts = path.split(separator: "/").dropFirst(2).map(String.init)
            switch (method, parts.first, parts.count) {
            case ("POST", "relay", 2) where parts[1] == "poll": try poll(device.id, json, reply)
            case ("POST", "relay", 2) where parts[1] == "rows":
                onRows?(device.id, (json["rows"] as? [[String: Any]] ?? []).compactMap { r in
                    guard let row = r["row"] as? [String: Any], let id = (r["id"] as? String).flatMap(UUID.init(uuidString:)), let epoch = r["epoch"] as? Int else { return nil }
                    return (id, epoch, row)
                })
                if let cards = json["cards"] as? [[String: Any]] { onCards?(device.id, cards) }
                if let prompts = json["prompts"] as? [[String: Any]] { onPrompts?(device.id, prompts) }
                reply(.init(status: 200, body: [:]))
            case ("POST", "relay", 2) where parts[1] == "notice":
                onNotice?(device.id, json)
                reply(.init(status: 200, body: [:]))
            case ("POST", "relay", 3) where parts[1] == "result": result(device.id, parts[2], json) { more in reply(.init(status: 200, body: ["stop": !more])) }
            case ("POST", "relay", 2) where parts[1] == "intent":
                // It read private data, so it never goes on elsewhere, and what it does now can't happen twice. Its copy goes
                // before the action is written down: a take-over sees that it is gone, or this device is refused.
                if json["op"] as? String == "begin", json["private"] as? Bool == true, let tab = (json["session"] as? String).flatMap(UUID.init(uuidString:)), let epoch = json["epoch"] as? Int {
                    guard try host.withKernel({ try $0.checkSession(tab.uuidString, deviceId: device.id, epoch: epoch) }) != nil else { throw ClusterHost.noCluster }
                    TabShips.remove(tab, host: host, relay: self)
                }
                guard let written = try host.withKernel({ try OutsideActions.handle($0, device: device.id, json, now: now) }) else { throw ClusterHost.noCluster }
                reply(.init(status: 200, body: written))
            case ("POST", "relay", 2) where parts[1] == "ship":
                let host = host
                // It reads this device's copy of the project and checks files: not on the connection's queue.
                DispatchQueue.global(qos: .utility).async {
                    do { reply(.init(status: 200, body: try TabShips.handle(host, relay: self, device: device.id, json, now: now))) } catch {
                        let e = error as? ClusterError
                        reply(.init(status: e?.status ?? 500, body: ["error": e?.message ?? "The copy couldn't be kept.", "code": e?.code ?? "failed"]))
                    }
                }
            case ("POST", "relay", 2) where parts[1] == "tool":
                let host = host, isPublic = HomeCopy.isPublic(headers)
                // Starting a server and reading its credentials takes a moment: not on the connection's queue.
                DispatchQueue.global(qos: .userInitiated).async {
                    do { try ClusterTools.shared.handle(host, device: device.id, json, isPublic: isPublic, onGone: onGone, reply: reply) } catch {
                        let e = error as? ClusterError
                        reply(.init(status: e?.status ?? 500, body: ["error": e?.message ?? "The tool call failed.", "code": e?.code ?? "failed"]))
                    }
                }
            case (_, "transfer", 4): reply(.init(status: 200, body: try transfer(method, device.id, parts, json)))
            default: throw ClusterError(code: "not-found", message: "Unknown cluster route.", status: 404)
            }
        } catch let e as ClusterError {
            reply(.init(status: e.status, body: ["error": e.message, "code": e.code]))
        } catch {
            reply(.init(status: 500, body: ["error": "cluster request failed"]))
        }
    }

    static func signedText(_ device: String, _ nonce: String, _ payload: String) throws -> String {
        try ClusterText.canonical("relay", [("device", device), ("nonce", nonce), ("body", ClusterCrypto.hashHex(payload))])
    }

    private func poll(_ device: String, _ json: [String: Any], _ reply: @escaping (ClusterHost.Reply) -> Void) throws {
        guard let nonce = json["nonce"] as? String, nonce.count <= 128 else { throw ClusterError(code: "bad-request", message: "Malformed poll.") }
        let key = try host.deviceKey().secretKey, names = protected(), session = session
        let hosted = json["hosted"] as? [String: Int] ?? [:], host = host
        let send: ([String: Any]) -> Void = { body in
            // Which of its tabs are still its own, as of this answer: one that restarted waits for that.
            let current = host.withKernel { k in hosted.filter { (try? k.checkSession($0.key, deviceId: device, epoch: $0.value)) != nil }.keys.sorted() } ?? []
            let full = body.merging(["session": session, "protected": names, "current": current]) { $1 }
            guard let data = try? JSONSerialization.data(withJSONObject: full, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
            let payload = String(decoding: data, as: UTF8.self)
            guard let text = try? Self.signedText(device, nonce, payload) else { return }
            reply(.init(status: 200, body: ["payload": payload, "signature": ClusterCrypto.sign(text, secretKey: key)]))
        }
        let known = json["session"] as? String == session, seen = known ? json["seen"] as? Int ?? 0 : 0
        let wasOnline = isOnline(device)
        let busy = json["busy"] as? String
        let (old, answer, changed) = lock.withLock { () -> ((([String: Any]) -> Void)?, (() -> Void)?, Bool) in
            var d = devices[device] ?? Device()
            let old = d.waiter, changed = d.busy != busy
            d.timer?.cancel()
            (d.waiter, d.seen, d.busy, d.looked) = (send, Date(), busy, known)
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + (known ? waitSeconds : 0))
            timer.setEventHandler { [weak self] in self?.pollEnded(device) }
            d.timer = timer
            devices[device] = d
            timer.resume()
            return (old, answerLocked(device, seen: seen), changed)
        }
        old?(["calls": [[String: Any]]()])
        onReport?(device, json["hosted"] as? [String: Int] ?? [:], json["staged"] as? [String: Int] ?? [:])
        if let held = json["held"] as? [String], !held.isEmpty { onHeld?(device, held) }
        answer?()
        if !wasOnline || changed { onOnline?() }
    }

    /// Nothing came up while the member waited. It asks again at once, unless it is gone.
    private func pollEnded(_ device: String) {
        let waiter = lock.withLock { () -> (([String: Any]) -> Void)? in
            guard let waiter = devices[device]?.waiter else { return nil }
            devices[device]?.waiter = nil
            expectLocked(device)
            return waiter
        }
        waiter?(["calls": [[String: Any]]()])
    }

    /// It was answered, with calls or without, and asks again at once. One that doesn't is lost, with every call it has.
    private func expectLocked(_ device: String) {
        devices[device]?.timer?.cancel()
        devices[device]?.seen = Date()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + graceSeconds + 0.1)
        timer.setEventHandler { [weak self] in
            guard let self, !isOnline(device) else { return }
            lostDevice(device)
        }
        devices[device]?.timer = timer
        timer.resume()
    }

    private func lostDevice(_ device: String) {
        let lost = lock.withLock { () -> [Call] in
            let ids = calls.filter { $0.value.device == device }.map(\.key)
            return ids.compactMap { calls.removeValue(forKey: $0) }
        }
        let body = Data(#"{"code":"unknown","error":"That device isn't connected right now."}"#.utf8)
        for call in lost {
            let chunk = Chunk(status: 503, contentType: "application/json; charset=utf-8", data: body, end: true)
            if let later = call.later { later(chunk) { _ in } } else { _ = call.sink(chunk) }
        }
        onOnline?()
    }

    /// Whether the member should go on.
    private func result(_ device: String, _ id: String, _ json: [String: Any], _ done: @escaping (Bool) -> Void) {
        guard let seq = json["seq"] as? Int, let status = json["status"] as? Int else { return done(false) }
        let end = json["end"] as? Bool ?? true
        let found = lock.withLock { () -> (Call, Bool)? in
            guard let call = calls[id], call.device == device else { return nil }
            guard seq == call.next else { return (call, false) } // Sent again: its answer was lost.
            calls[id]?.next += 1
            if end || call.stopped { calls[id] = nil }
            return (call, true)
        }
        guard let (call, new) = found, !call.stopped else { return done(false) }
        guard new else { return done(true) }
        let data = (json["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        let chunk = Chunk(status: status, contentType: json["contentType"] as? String ?? "application/json; charset=utf-8", data: data, end: end)
        let finish = { [self] (more: Bool) in
            if !more { lock.withLock { calls[id] = nil } }
            done(more)
        }
        if let later = call.later { later(chunk, finish) } else { finish(call.sink(chunk)) }
    }

    private func transfer(_ method: String, _ device: String, _ parts: [String], _ json: [String: Any]) throws -> [String: Any] {
        let move = parts[1], part = parts[2]
        guard ClusterRunner.isMove(move), ClusterRunner.parts.contains(part), let index = Int(parts[3]), (0..<100_000).contains(index),
              let t = lock.withLock({ transfers[move] }), device == (method == "POST" ? t.writer : t.reader) else {
            throw ClusterError(code: "no-transfer", message: "No such file.", status: 404)
        }
        let file = ClusterRunner.file(move, part), offset = index * Self.chunk
        if method == "POST" {
            guard let data = (json["data"] as? String).flatMap({ Data(base64Encoded: $0) }), data.count <= Self.chunk,
                  offset + data.count <= (part == "data" ? ServiceFolder.largest : ClusterWorkspace.largestBundle + TabBundle.largestAttachments * 2) else { throw ClusterError(code: "bad-request", message: "Malformed file.") }
            if index == 0 { try PrivateFile.write(Data(), to: file) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            guard try handle.seekToEnd() >= UInt64(offset) else { throw ClusterError(code: "bad-request", message: "A part is missing.") }
            try handle.truncate(atOffset: UInt64(offset))
            try handle.write(contentsOf: data)
            return [:]
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: UInt64(offset))
        let data = offset < size ? try handle.read(upToCount: Self.chunk) ?? Data() : Data()
        return ["data": data.base64EncodedString(), "end": UInt64(offset + data.count) >= size]
    }
}

/// The member's end: waits at the coordinator for calls and answers them.
final class ClusterLink: @unchecked Sendable {
    static let shared = ClusterLink()
    var member: ClusterMember = .shared
    var runner: ClusterRunner = .shared
    /// This device's own server, which answers clients' requests for the tabs it runs.
    var server: @MainActor () -> (port: Int, token: String)? = { RemoteControlServer.activeServer.flatMap { s in s.activePort.map { ($0, s.token) } } }

    /// Tests: a step, "rows" or "ship" that never arrives (`done` false), or whose answer is lost (`done` true).
    var loses: (_ op: String, _ done: Bool) -> Bool = { _, _ in false }

    private let lock = NSLock()
    private var loop: Task<Void, Never>?
    private var session = "", seen = 0
    private var names: [String] = []
    private var rows: [UUID: Data] = [:], sentRows: [UUID: Data] = [:]
    private var rowsScheduled = false
    /// Open action cards of the tabs run here for the cluster; nil until the coordinator has them.
    private var cards = Data("[]".utf8), sentCards: Data?
    /// Their other waiting prompts, the same way (`WaitingPrompts`).
    private var prompts = Data("[]".utf8), sentPrompts: Data?
    private var running: [String: Task<Void, Never>] = [:]

    func start() {
        lock.withLock {
            guard loop == nil else { return }
            runner.protected = { [weak self] in self?.lock.withLock { self?.names ?? [] } ?? [] }
            loop = Task.detached(priority: .utility) { [weak self] in await self?.run() }
        }
    }

    func stop() {
        lock.withLock {
            loop?.cancel()
            loop = nil
            running.values.forEach { $0.cancel() }
            running = [:]
        }
    }

    private func run() async {
        var pause = 1.0
        while !Task.isCancelled {
            let outcome = await poll()
            if outcome == 200 { pause = 1; continue }
            // An older coordinator has no such route.
            let wait = outcome == 404 ? 60 : pause
            pause = min(pause * 2, 15)
            try? await Task.sleep(for: .seconds(wait)) // check:allow-timer: the coordinator is away; bounded backoff before asking again
        }
    }

    func post(_ path: String, _ body: [String: Any], timeout: TimeInterval = 30) async throws -> (json: [String: Any], status: Int) {
        guard let m = member.membership else { throw ClusterError(code: "not-member", message: "This device left the cluster.") }
        return try await member.request(m.address, "POST", "/cluster/v1/\(path)", body: try JSONSerialization.data(withJSONObject: body), signedAs: m.deviceId, timeout: timeout)
    }

    /// The HTTP status, 0 when nobody answered.
    func poll() async -> Int {
        guard let m = member.membership else { return 0 }
        let state = runner.state, nonce = ClusterCrypto.randomNonceText()
        let (known, last, names) = lock.withLock { (session, seen, self.names) }
        var body: [String: Any] = ["nonce": nonce, "session": known, "seen": last,
                                   "hosted": state.hosted.mapValues(\.epoch), "staged": state.staged.mapValues(\.epoch), "held": runner.held.map(\.uuidString)]
        body["busy"] = runner.runningProcess(names)
        guard let reply = try? await post("relay/poll", body, timeout: 45) else { return 0 }
        guard reply.status == 200 else { return reply.status }
        guard let payload = reply.json["payload"] as? String, let signature = reply.json["signature"] as? String,
              let text = try? ClusterRelay.signedText(m.deviceId, nonce, payload), ClusterCrypto.verify(text, signature: signature, publicKey: m.coordinatorKey),
              let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
            Log.write("cluster: refused calls the coordinator didn't sign")
            return 0
        }
        let calls = json["calls"] as? [[String: Any]] ?? [], now = json["session"] as? String ?? ""
        let new = lock.withLock { () -> [[String: Any]] in
            if session != now { // The coordinator started again: it knows none of our rows.
                (session, seen, sentRows, sentCards, sentPrompts) = (now, 0, [:], nil, nil)
            }
            self.names = json["protected"] as? [String] ?? []
            let new = calls.filter { ($0["n"] as? Int ?? 0) > seen }
            seen = max(seen, new.compactMap { $0["n"] as? Int }.max() ?? 0)
            return new
        }
        // An older coordinator doesn't say, and takes no tab over either.
        runner.confirm(json["current"].map { Set(($0 as? [String] ?? []).compactMap(UUID.init(uuidString:))) })
        TabShipper.shared.pump()
        flushRowsSoon() // Also what an earlier report couldn't deliver.
        for call in new {
            guard let id = call["call"] as? String else { continue }
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                await self?.answer(id, call)
                self?.lock.withLock { self?.running[id] = nil }
            }
            lock.withLock { running[id] = task }
        }
        return 200
    }

    // MARK: Answers

    private func answer(_ id: String, _ call: [String: Any]) async {
        if call["kind"] as? String == "http" { return await replay(id, call) }
        if call["kind"] as? String == "service" { return await service(id, call) }
        guard call["kind"] as? String == "step", let op = call["op"] as? String else { return }
        if loses(op, false) { return }
        var status = 200, body: [String: Any]
        do {
            let arguments = call["arguments"] as? [String: Any] ?? [:]
            body = op.hasPrefix("service.") ? try await ServiceRunner.shared.perform(op, arguments, files: files) : try await runner.perform(op, arguments, files: files)
        } catch let e as ClusterError {
            (status, body) = (max(400, e.status), ["error": e.message, "code": e.code])
        } catch {
            Log.write("cluster-move: \(op) failed: \(error.localizedDescription)")
            (status, body) = (500, ["error": "\(error.localizedDescription)", "code": "failed"])
        }
        if loses(op, true) { return }
        await send(id, status, "application/json; charset=utf-8", (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8))
    }

    func send(_ id: String, _ status: Int, _ type: String, _ data: Data) async {
        var seq = 0, offset = 0
        repeat {
            let piece = data.subdata(in: offset..<min(offset + ClusterRelay.chunk, data.count))
            offset += piece.count
            guard await sendChunk(id, seq, status, type, piece, end: offset >= data.count) else { return }
            seq += 1
        } while offset < data.count
    }

    /// Tried again when the way is lost: the coordinator takes each number once.
    func sendChunk(_ id: String, _ seq: Int, _ status: Int, _ type: String, _ data: Data, end: Bool) async -> Bool {
        let body: [String: Any] = ["seq": seq, "status": status, "contentType": type, "data": data.base64EncodedString(), "end": end]
        for attempt in 0..<5 where !Task.isCancelled {
            if let reply = try? await post("relay/result/\(id)", body) { return reply.status == 200 && reply.json["stop"] as? Bool != true }
            try? await Task.sleep(for: .milliseconds(300 << attempt)) // check:allow-timer: bounded retry of one lost answer
        }
        return false
    }

    private static let withheld: Set<String> = ["authorization", "host", "content-length", "connection", "accept-encoding", "transfer-encoding", LocalClientKey.header.lowercased()]

    /// The tab a request is about: by its own path, or through the action card it raised.
    @MainActor
    private static func tab(of path: String) -> UUID? {
        let parts = path.split(separator: "/")
        guard parts.count > 3, parts[0] == "api", parts[1] == "v1", let id = UUID(uuidString: String(parts[3])) else { return nil }
        return parts[2] == "sessions" ? id : parts[2] == "actions" ? ActionBroker.shared.card(id: id)?.originSessionID : nil
    }

    /// A client's request for a tab this device runs, on this device's own server.
    private func replay(_ id: String, _ call: [String: Any]) async {
        let json = "application/json; charset=utf-8"
        if let no = await member.host.clients.refusal(of: call["client"]) {
            Log.write("cluster-clients: refused a forwarded request: \(no.code)")
            return await send(id, no.status, json, (try? JSONSerialization.data(withJSONObject: ["error": no.message, "code": no.code])) ?? Data())
        }
        guard let target = call["target"] as? String, let method = call["method"] as? String, let url = URLComponents(string: target),
              url.scheme == nil, url.host == nil, let tab = await Self.tab(of: url.path), !url.path.contains("/.."), let server = await server(), let full = URL(string: "http://127.0.0.1:\(server.port)\(target)"),
              case let presence = await runner.presence(tab), presence != .absent else {
            return await send(id, 404, json, Data(#"{"error":"session not found"}"#.utf8))
        }
        // It arrived and isn't open yet: "not found" would make a client drop the tab.
        guard presence == .open else { return await send(id, 503, json, Data(#"{"error":"This tab is still opening. Try again in a moment."}"#.utf8)) }
        var request = URLRequest(url: full, timeoutInterval: 180)
        request.httpMethod = method
        for (key, value) in call["headers"] as? [String: String] ?? [:] where !Self.withheld.contains(key.lowercased()) { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("Bearer \(server.token)", forHTTPHeaderField: "authorization")
        if let body = (call["body"] as? String).flatMap({ Data(base64Encoded: $0) }), !body.isEmpty { request.httpBody = body }
        do {
            guard url.path.hasSuffix("/events") else {
                let (data, response) = try await URLSession.shared.data(for: request)
                let http = response as? HTTPURLResponse
                return await send(id, http?.statusCode ?? 502, http?.value(forHTTPHeaderField: "content-type") ?? json, data)
            }
            try await relayEvents(id, request)
        } catch {
            await send(id, 502, json, Data(#"{"error":"The tab's device couldn't answer."}"#.utf8))
        }
    }

    /// Server-sent events, whole frames at a time; what piles up while one post is on its way goes with the next.
    private func relayEvents(_ id: String, _ request: URLRequest) async throws {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        guard status == 200 else {
            var body = Data()
            for try await byte in bytes { body.append(byte) }
            return await send(id, status, "application/json; charset=utf-8", body)
        }
        let frames = AsyncStream<Data>.makeStream()
        let reader = Task {
            var frame = Data()
            do {
                for try await byte in bytes {
                    frame.append(byte)
                    if byte == 10, frame.suffix(2) == Data([10, 10]) {
                        if !Self.isHostWide(frame) { frames.continuation.yield(frame) }
                        frame = Data()
                    }
                }
            } catch {}
            frames.continuation.finish()
        }
        defer { reader.cancel() }
        let pending = PendingFrames()
        let collector = Task {
            for await frame in frames.stream { await pending.add(frame) }
            await pending.finish()
        }
        defer { collector.cancel() }
        var seq = 0
        while let data = await pending.next() {
            guard await sendChunk(id, seq, 200, "text/event-stream; charset=utf-8", data, end: false) else { return }
            seq += 1
        }
        _ = await sendChunk(id, seq, 200, "text/event-stream; charset=utf-8", Data(), end: true)
    }

    /// Ticks about this device's own tabs and Home: the coordinator sends its own.
    static func isHostWide(_ frame: Data) -> Bool {
        ["event: sessionsStatus\n", "event: homeRevisions\n"].contains { frame.starts(with: Data($0.utf8)) }
    }

    private actor PendingFrames {
        private var data = Data(), done = false
        private var waiter: CheckedContinuation<Data?, Never>?
        func add(_ frame: Data) {
            data.append(frame)
            if let waiter { self.waiter = nil; let out = data; data = Data(); waiter.resume(returning: out) }
        }
        func finish() { done = true; waiter?.resume(returning: nil); waiter = nil }
        func next() async -> Data? {
            if !data.isEmpty { let out = data; data = Data(); return out }
            if done { return nil }
            return await withCheckedContinuation { waiter = $0 }
        }
    }

    // MARK: Files of a move

    var files: ClusterRunner.Files {
        .init(get: { [self] move, part, hash in
            let file = ClusterRunner.file(move, part)
            guard let m = member.membership else { throw ClusterError(code: "not-member", message: "This device left the cluster.") }
            try PrivateFile.write(Data(), to: file)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            var index = 0, end = false
            while !end {
                let reply = try await member.request(m.address, "GET", "/cluster/v1/transfer/\(move)/\(part)/\(index)", signedAs: m.deviceId, timeout: 60)
                guard reply.status == 200, let data = (reply.json["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
                    throw ClusterError(code: "transfer", message: "The tab's files couldn't be copied. Try again.", status: 409)
                }
                try handle.write(contentsOf: data)
                end = reply.json["end"] as? Bool ?? true
                index += 1
            }
            guard try ClusterRunner.hash(file) == hash else { throw ClusterError(code: "damaged", message: "The tab didn't arrive whole. Nothing was changed.", status: 409) }
            return file
        }, put: { [self] move, part, file in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var index = 0
            while let data = try handle.read(upToCount: ClusterRelay.chunk), !data.isEmpty {
                let reply = try await post("transfer/\(move)/\(part)/\(index)", ["data": data.base64EncodedString()], timeout: 60)
                guard reply.status == 200 else { throw ClusterError(code: "transfer", message: "The tab's files couldn't be copied. Try again.", status: 409) }
                index += 1
            }
        })
    }

    // MARK: What the coordinator's list shows

    /// Called with every published snapshot; only the tabs this device runs for the cluster count.
    func publish(_ all: [UUID: Data]) {
        let mine = all.filter { TabPlacements.isGuest($0.key) }
        let changed = lock.withLock { () -> Bool in
            guard mine != rows else { return false }
            rows = mine
            return true
        }
        if changed { flushRowsSoon() }
    }

    /// A card says what it would do, so only a tab that may leave this device has its cards and prompts listed elsewhere.
    @MainActor
    func publishCards() {
        func mayLeave(_ id: Any?) -> Bool { (id as? String).flatMap(UUID.init(uuidString:)).map { TabPlacements.isGuest($0) && TabPin.reason($0) == nil } == true }
        let mine = ActionBroker.shared.openSnapshot(onThisMac: false).filter { mayLeave($0["originSessionID"]) }
        let waiting = runner.manager().map { WaitingPrompts.list(manager: $0) }?.filter { mayLeave($0["sessionID"]) } ?? []
        guard let data = try? JSONSerialization.data(withJSONObject: mine, options: .sortedKeys),
              let more = try? JSONSerialization.data(withJSONObject: waiting, options: .sortedKeys) else { return }
        let changed = lock.withLock { () -> Bool in defer { (cards, prompts) = (data, more) }; return cards != data || prompts != more }
        if changed { flushRowsSoon() }
    }

    private func flushRowsSoon() {
        guard lock.withLock({ () -> Bool in if rowsScheduled || loop == nil { return false }; rowsScheduled = true; return true }) else { return }
        Task.detached { [self] in
            try? await Task.sleep(for: .milliseconds(250)) // check:allow-timer: one report for a burst of changes
            let (now, sent, cards, cardsSent, prompts, promptsSent) = lock.withLock { rowsScheduled = false; return (rows.filter { !StateStore.shared.isRevoked($0.key) }, sentRows, self.cards, sentCards, self.prompts, sentPrompts) } // Not one that turned private in this moment.
            let epochs = runner.state.hosted
            let due = now.filter { sent[$0.key] != $0.value }.compactMap { id, data -> [String: Any]? in
                guard let epoch = epochs[id.uuidString]?.epoch, let row = try? JSONSerialization.jsonObject(with: data) else { return nil }
                return ["id": id.uuidString, "epoch": epoch, "row": row]
            }
            guard !due.isEmpty || cards != cardsSent || prompts != promptsSent else { return }
            if loses("rows", false) { return }
            var body: [String: Any] = ["rows": due]
            if cards != cardsSent { body["cards"] = try? JSONSerialization.jsonObject(with: cards) }
            if prompts != promptsSent { body["prompts"] = try? JSONSerialization.jsonObject(with: prompts) }
            guard let reply = try? await post("relay/rows", body), reply.status == 200 else { return }
            lock.withLock { sentRows = now; sentCards = cards; sentPrompts = prompts } // One that is back after it was private is sent again.
        }
    }

    /// News about a tab this device runs goes to the coordinator, whose clients are the user's.
    func notice(_ body: [String: Any]) {
        Task.detached { [self] in
            for attempt in 0..<4 {
                if let reply = try? await post("relay/notice", body), reply.status == 200 { return }
                try? await Task.sleep(for: .seconds(1 << attempt)) // check:allow-timer: bounded retry of one notice
            }
        }
    }

    /// This device is about to sleep: asks the main device to take its working tabs, and waits until it has, or `seconds`.
    @discardableResult
    func handOver(seconds: Double) async -> Int {
        @Sendable @MainActor func working() -> Int { runner.manager()?.sessions.filter { TabPlacements.isGuest($0.id) && $0.isStreaming && TabPin.quick($0) == nil }.count ?? 0 }
        let before = await working(), end = Date().addingTimeInterval(seconds)
        guard before > 0 else { return 0 }
        guard let reply = try? await post("relay/notice", ["kind": "sleep", "seconds": seconds], timeout: min(8, seconds)), reply.status == 200 else {
            Log.write("cluster-sleep: the main device didn't answer; \(before) tab(s) go on there from their last copy")
            return before
        }
        while Date() < end, await working() > 0 { try? await Task.sleep(for: .milliseconds(100)) } // check:allow-timer: macOS sleeps when this returns
        let left = await working()
        Log.write("cluster-sleep: \(before - left) of \(before) working tab(s) went on elsewhere before this device sleeps")
        return left
    }

    func closed(_ id: UUID) { notice(["kind": "closed", "id": id.uuidString]) }
}
#endif
