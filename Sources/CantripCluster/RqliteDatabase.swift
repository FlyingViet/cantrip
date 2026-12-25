import Foundation

/// This device's own voter, asked over loopback (design section 6.3). Calls wait for the answer: a change of the
/// kernel counts only with it.
public final class RqliteDatabase: StoreDatabase, @unchecked Sendable {
    public let port: Int
    private let auth: String
    private let session: URLSession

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
        let (data, status) = try send("POST", "\(path)&timeout=\(Int(seconds * 1000) - 300)ms", body, seconds: seconds)
        guard status == 200, let list = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["results"] as? [[String: Any]], list.count == statements.count || path.hasPrefix("/db/query") else {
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

    /// The other voters forget this one.
    public func remove(_ id: String) throws {
        let (_, status) = try send("DELETE", "/remove", JSONSerialization.data(withJSONObject: ["id": id]), seconds: 10)
        guard status == 200 else { throw Failure(description: "the store answered \(status)") }
    }
}
