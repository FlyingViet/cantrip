import Foundation

/// Whether to ask the store once more after a refusal. The host stands still meanwhile and must renew its lease in time,
/// so the questions of one outage share three seconds: later ones are given up at once, until the store answers again or
/// ten seconds are over.
struct StorePatience {
    private var since = -Double.infinity
    mutating func again(refused: Bool, answered: Bool, now: Double) -> Bool {
        guard refused else {
            if answered { since = -.infinity }
            return false
        }
        if now - since >= 10 { since = now }
        return now - since < 3
    }
}

/// This device's own voter, asked over loopback (design section 6.3). Calls wait for the answer: a change of the
/// kernel counts only with it.
public final class RqliteDatabase: StoreDatabase, @unchecked Sendable {
    public let port: Int
    private let auth: String
    private let session: URLSession
    private let lock = NSLock()
    private var patience = StorePatience()

    public init(port: Int, password: String) {
        self.port = port
        auth = "Basic " + Data("cantrip:\(password)".utf8).base64EncodedString()
        let c = URLSessionConfiguration.ephemeral
        c.connectionProxyDictionary = [:]
        c.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: c)
    }

    deinit { session.invalidateAndCancel() }

    private struct Failure: Error, CustomStringConvertible { var description: String }

    private func send(_ method: String, _ path: String, _ body: Data?, seconds: Double) throws -> (Data, Int) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!, timeoutInterval: seconds)
        r.httpMethod = method
        r.httpBody = body
        r.setValue(auth, forHTTPHeaderField: "authorization")
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var answer: Result<(Data, Int), Error> = .failure(Failure(description: "no answer")) }
        let box = Box()
        let task = session.dataTask(with: r) { data, response, error in
            box.answer = error.map { .failure($0) } ?? .success((data ?? Data(), (response as? HTTPURLResponse)?.statusCode ?? 0))
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + seconds + 0.5) == .success else {
            task.cancel()
            throw Failure(description: "no answer")
        }
        return try box.answer.get()
    }

    /// While one voter hands the lead to another, the store refuses writes and agreed reads: for about 50 ms, or up to
    /// three seconds where the disk is slow (each hand-over saves votes). These refusals, and "leader not found", come before a write is in its log, so asking
    /// again can't write twice. `lost` may have written, so only a read is asked again after it.
    private static let refusals: Set<String> = ["leadership transfer in progress", "not leader", "store not ready"]
    private static let lost = "leadership lost while committing log"

    private func again(_ data: Data, _ status: Int, reading: Bool) -> Bool {
        let small = data.count <= 1_000
        let error = status == 200 && small ? ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String : nil
        let leaderless = status == 503 && small && String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "leader not found"
        let refused = leaderless || error.map { e in Self.refusals.contains(e) || (reading && e == Self.lost) } == true
        return lock.withLock { patience.again(refused: refused, answered: status == 200 && error == nil, now: ProcessInfo.processInfo.systemUptime) }
    }

    private func results(_ path: String, _ statements: [StoreStatement]) throws -> [[String: Any]] {
        let body = try JSONSerialization.data(withJSONObject: statements.map { s in
            [s.sql] + s.args.map { a -> Any in
                switch a {
                case .text(let t): return t
                case .int(let n): return n
                case .null: return NSNull()
                }
            }
        })
        // A whole kernel takes longer than one entry.
        let seconds = body.count > 262_144 ? 15.0 : 2.5
        func ask() throws -> (Data, Int) { try send("POST", "\(path)&timeout=\(Int(seconds * 1000) - 300)ms", body, seconds: seconds) }
        var (data, status) = try ask()
        // A read of this voter's own copy needs no leader, so it says nothing about one either.
        while !path.hasSuffix("level=none"), again(data, status, reading: path.hasPrefix("/db/query")) {
            Thread.sleep(forTimeInterval: 0.05)
            (data, status) = try ask()
        }
        let answer = status == 200 ? (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] : nil
        // When the voter that leads is lost, the store says 200 with an error beside no results: that isn't an answer,
        // least of all "no rows".
        if let e = answer?["error"] as? String { throw Failure(description: String(e.prefix(200))) }
        guard let list = answer?["results"] as? [[String: Any]], list.count == statements.count else {
            throw Failure(description: "the store answered \(status)")
        }
        for r in list { if let e = r["error"] as? String { throw Failure(description: e) } }
        return list
    }

    public func execute(_ statements: [StoreStatement]) throws -> [Int] {
        try results("/db/execute?transaction", statements).map { ($0["rows_affected"] as? NSNumber)?.intValue ?? 0 }
    }

    public func query(_ statement: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
        try (results("/db/query?level=\(agreed ? "linearizable" : "none")", [statement]).first?["values"] as? [[Any]] ?? []).map { row in
            row.map { v in
                switch v {
                case let s as String: return .text(s)
                case let n as NSNumber: return .int(n.int64Value)
                default: return .null
                }
            }
        }
    }

    /// Whether it has joined the others and knows a leader.
    public var isReady: Bool { (try? send("GET", "/readyz", nil, seconds: 1.5))?.1 == 200 }

    /// This voter's own name, and the voter that leads the store.
    private func who() throws -> (me: String, leader: String)? {
        let (data, status) = try send("GET", "/status", nil, seconds: 1.5)
        guard status == 200, let store = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["store"] as? [String: Any], let me = store["node_id"] as? String else { return nil }
        return (me, (store["leader"] as? [String: Any])?["node_id"] as? String ?? "")
    }
    public var leader: String? { ((try? who()) ?? nil)?.leader }

    /// The voters elect any of themselves to order the writes, and losing that one stops them for some seconds. So it is
    /// best the coordinator, without which nothing is written anyway. Only the one that has the part can pass it on.
    public func handOver(to id: String) throws -> Bool {
        guard let now = try who(), now.leader == now.me, now.me != id else { return false }
        let (_, said) = try send("POST", "/leader?wait&timeout=1500ms", JSONSerialization.data(withJSONObject: ["id": id]), seconds: 2)
        guard said == 200 else { throw Failure(description: "the store answered \(said)") }
        return true
    }

    /// The other voters forget this one.
    public func remove(_ id: String) throws {
        let (_, status) = try send("DELETE", "/remove", JSONSerialization.data(withJSONObject: ["id": id]), seconds: 10)
        guard status == 200 else { throw Failure(description: "the store answered \(status)") }
    }
}
