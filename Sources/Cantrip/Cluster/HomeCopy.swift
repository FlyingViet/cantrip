import CryptoKit
import Foundation
import SQLite3
#if canImport(CantripCluster)
import CantripCluster

/// Home's conversation, tasks and memory on every device that may coordinate one day (docs/cluster.md, "Home's data on
/// every main device"). The coordinator writes a numbered log of sealed objects; every head-capable device keeps
/// them all and can open them, a storage-only member keeps them without the key. Off until the owner turns it on.
enum HomeCopy {
    static let setting = "homeCopy"
    static let route = "/cluster/v1/home"
    static let chunk = 1_000_000
    /// What a path in the log may start with.
    static let roots: Set<String> = ["memory", "home", "blobs"]
    /// Never copied from Home's folder: rebuilt, or about processes of this device.
    static let skipped: Set<String> = ["runs", "thumbnails", "waits", "shots", "schedule-edits", "task-edits", "incidents", "firewall-allowlist.json"]
    static let largestFile = 200_000_000

    struct Table { var name: String, keys: [String], when: String? = nil, unless: String? = nil }
    /// Tables of state.sqlite that go along, parents first. Of the event journal only the queue does: what a person sent
    /// and nobody worked on yet is nowhere else.
    static let tables: [Table] = [
        .init(name: "sessions", keys: ["id"], unless: "NEW.updated_at IS OLD.updated_at AND NEW.title IS OLD.title AND NEW.custom_title IS OLD.custom_title"),
        .init(name: "messages", keys: ["id"]), .init(name: "tasks", keys: ["id"]), .init(name: "workspace_records", keys: ["id"]), .init(name: "artifacts", keys: ["id"]),
        .init(name: "handoffs", keys: ["id"]), .init(name: "background_runs", keys: ["id"]), .init(name: "background_jobs", keys: ["id"]),
        .init(name: "session_events", keys: ["session_id", "seq"], when: "kind LIKE 'queue_%'"),
        .init(name: "idempotency_keys", keys: ["session_id", "client_message_id"]),
    ]
    static let blobColumns = ["payload_blob_hash", "values_blob_hash"]

    /// Only between the owner's own devices: this device itself, the home network, or Tailscale's encrypted link.
    static func isOwnNetwork(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" || h.hasSuffix(".ts.net") || h.hasSuffix(".local") || h.hasPrefix("fd") && h.contains(":") || h.hasPrefix("fe80:") { return true }
        let p = h.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
        return p[0] == 127 || p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168) || (p[0] == 100 && (64...127).contains(p[1])) || (p[0] == 169 && p[1] == 254)
    }

    /// Whether a request came in from the internet, through Tailscale Funnel or another proxy.
    static func isPublic(_ headers: [String: String]) -> Bool {
        if headers["tailscale-funnel-request"] != nil { return true }
        return (headers["x-forwarded-for"] ?? "").split(separator: ",").contains { !isOwnNetwork($0.trimmingCharacters(in: .whitespaces)) }
    }

    static func isSafe(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count > 1 && roots.contains(parts[0]) && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") }
    }

    /// One object as the outside sees it: no name, no path, no kind.
    struct Record: Codable, Equatable {
        var n: Int
        var size: Int
        var hash: String
        /// Older objects that this one replaces.
        var drops: [Int]
    }

    struct Meta: Codable, Equatable {
        var log: String
        /// The coordinator's epoch when it began this log, and which of its logs this is.
        var epoch: Int
        var serial: Int
        /// Before this object the log isn't a whole copy yet; 0 while that isn't known.
        var whole: Int
        /// The log's key, sealed to each full host.
        var keys: [String: String]
        /// The coordinator that began it, and its word for all of the above: a storage-only member could seal a key too.
        var by: String
        var signature = ""

        var text: String { (["cantrip-home-log", log, "\(epoch)", "\(serial)", "\(whole)", by] + keys.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }).joined(separator: "\n") }
        func isSigned(_ publicKey: String) -> Bool { ClusterCrypto.verify(text, signature: signature, publicKey: publicKey) }
    }

    /// How new a copy is. Only a whole one counts.
    struct Report: Codable, Equatable {
        var log: String, epoch: Int, serial: Int, n: Int, whole: Bool
        func isNewer(than o: Report?) -> Bool {
            guard whole else { return false }
            guard let o, o.whole else { return true }
            return (epoch, serial, n) > (o.epoch, o.serial, o.n)
        }
    }

    enum Item: Equatable {
        case file(path: String, mode: Int, modified: Double, Data)
        case gone(path: String)
        case rows(Data)
    }

    private struct Header: Codable { var kind: String, path: String? = nil, mode: Int? = nil, modified: Double? = nil, drops: [Int], live: Int }

    private static func bound(_ log: String, _ n: Int) -> Data { Data("cantrip-home|\(log)|\(n)".utf8) }

    /// The object's number, its log and what it replaces are part of the seal, so nobody without the key can swap or reorder objects.
    /// `live` is how many objects the log has with this one, so that nobody can leave one out unnoticed.
    static func seal(_ item: Item, _ n: Int, drops: [Int], live: Int, log: String, key: SymmetricKey) throws -> Data {
        var header = Header(kind: "rows", drops: drops, live: live), body = Data()
        switch item {
        case .file(let path, let mode, let modified, let data): (header.kind, header.path, header.mode, header.modified, body) = ("file", path, mode, modified, data)
        case .gone(let path): (header.kind, header.path) = ("gone", path)
        case .rows(let data): body = data
        }
        return try ChaChaPoly.seal(try JSONEncoder().encode(header) + Data("\n".utf8) + body, using: key, authenticating: bound(log, n)).combined
    }

    static func open(_ sealed: Data, _ record: Record, log: String, key: SymmetricKey) throws -> Item { try openCounted(sealed, record, log: log, key: key).item }

    static func openCounted(_ sealed: Data, _ record: Record, log: String, key: SymmetricKey) throws -> (item: Item, live: Int) {
        let damaged = ClusterError(code: "damaged", message: "A part of Home's copy can't be opened.", status: 409)
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed), let plain = try? ChaChaPoly.open(box, using: key, authenticating: bound(log, record.n)),
              let end = plain.firstIndex(of: 10), let header = try? JSONDecoder().decode(Header.self, from: plain[..<end]), header.drops == record.drops else { throw damaged }
        let body = Data(plain[(end + 1)...])
        switch (header.kind, header.path) {
        case ("rows", _): return (.rows(body), header.live)
        case ("gone", let path?) where isSafe(path): return (.gone(path: path), header.live)
        case ("file", let path?) where isSafe(path): return (.file(path: path, mode: header.mode ?? 0o600, modified: header.modified ?? 0, body), header.live)
        default: throw damaged
        }
    }

    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func openKey(_ meta: Meta, _ device: String, _ pair: DeviceKeyPair) -> SymmetricKey? {
        guard let sealed = meta.keys[device], var bytes = ClusterCrypto.openSealed(sealed, device: pair), bytes.count == 32 else { return nil }
        defer { ClusterCrypto.wipe(&bytes) }
        return SymmetricKey(data: bytes)
    }
}

/// One log on disk: `meta.json`, one line per object in `objects.jsonl`, and the sealed objects themselves.
final class HomeCopyObjects {
    let folder: URL
    private(set) var meta: HomeCopy.Meta?
    private(set) var records: [Int: HomeCopy.Record] = [:]
    private(set) var head = 0

    init(_ folder: URL) {
        self.folder = folder
        meta = (try? PrivateFile.read(HomeCopy.Meta.self, from: folder.appendingPathComponent("meta.json"))) ?? nil
        guard meta != nil, let text = try? String(contentsOf: list, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") { if let r = try? JSONDecoder().decode(HomeCopy.Record.self, from: Data(line.utf8)) { take(r) } } // A cut-off last line was never announced.
    }

    private var list: URL { folder.appendingPathComponent("objects.jsonl") }
    func file(_ n: Int) -> URL { folder.appendingPathComponent("o/\(n)") }
    var report: HomeCopy.Report? { meta.map { .init(log: $0.log, epoch: $0.epoch, serial: $0.serial, n: head, whole: $0.whole > 0 && head >= $0.whole) } }

    private func take(_ r: HomeCopy.Record) {
        for old in r.drops { records[old] = nil }
        records[r.n] = r
        head = max(head, r.n)
    }

    func begin(_ meta: HomeCopy.Meta) throws {
        try? FileManager.default.removeItem(at: folder)
        (records, head) = ([:], 0)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("o"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFile.write(Data(), to: list)
        try set(meta)
    }

    func set(_ meta: HomeCopy.Meta) throws {
        try PrivateFile.write(meta, to: folder.appendingPathComponent("meta.json"))
        self.meta = meta
    }

    func append(_ r: HomeCopy.Record, _ data: Data) throws {
        try PrivateFile.write(data, to: file(r.n))
        try note(r)
    }

    /// The object's file is there already.
    func note(_ r: HomeCopy.Record) throws {
        let handle = try FileHandle(forWritingTo: list)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: try JSONEncoder().encode(r) + Data("\n".utf8))
        take(r)
        for old in r.drops { try? FileManager.default.removeItem(at: file(old)) }
    }

    func after(_ n: Int, most: Int = 500) -> [HomeCopy.Record] { records.values.filter { $0.n > n }.sorted { $0.n < $1.n }.prefix(most).map { $0 } }
    /// Opens every object. False when all do and one is missing; throws when one doesn't.
    func verify(_ key: SymmetricKey) throws -> Bool {
        guard let meta else { return false }
        var live = 0
        for r in after(0, most: .max) { live = try autoreleasepool { try HomeCopy.openCounted(Data(contentsOf: file(r.n)), r, log: meta.log, key: key).live } }
        return live == records.count
    }
    var bytes: Int { records.values.reduce(0) { $0 + $1.size } }

    func read(_ n: Int, _ index: Int) throws -> (data: Data, end: Bool) {
        guard let r = records[n], (0...100_000).contains(index) else { throw ClusterError(code: "no-copy", message: "That part was replaced.", status: 404) }
        let handle = try FileHandle(forReadingFrom: file(n))
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(index * HomeCopy.chunk))
        let data = try handle.read(upToCount: HomeCopy.chunk) ?? Data()
        return (data, index * HomeCopy.chunk + data.count >= r.size)
    }
}

/// Rows of state.sqlite as JSON, and back. Columns that the other side doesn't have are left out.
enum HomeCopyRows {
    static func columns(_ db: StateDatabase, _ table: String) throws -> Set<String> {
        var out: Set<String> = []
        try db.query("PRAGMA table_info(\(table))") { out.insert(StateDatabase.columnText($0, 1)) }
        return out
    }

    static func row(_ s: OpaquePointer) -> [String: Any] {
        var out: [String: Any] = [:]
        for i in 0..<sqlite3_column_count(s) {
            let name = String(cString: sqlite3_column_name(s, i))
            switch sqlite3_column_type(s, i) {
            case SQLITE_INTEGER: out[name] = sqlite3_column_int64(s, i)
            case SQLITE_FLOAT: out[name] = sqlite3_column_double(s, i)
            case SQLITE_NULL: out[name] = NSNull()
            default: out[name] = StateDatabase.columnText(s, i)
            }
        }
        return out
    }

    static func match(_ t: HomeCopy.Table) -> String { t.keys.map { "\($0) = ?" }.joined(separator: " AND ") }
    static func values(_ key: String, _ t: HomeCopy.Table) -> [StateDatabase.BindValue] { key.split(separator: " ", maxSplits: t.keys.count - 1).map { .text(String($0)) } }

    /// `[{"t": table, "k": key, "r": row}]`, without `r` for a deleted one.
    static func apply(_ data: Data, to db: StateDatabase) throws {
        guard let all = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw ClusterError(code: "damaged", message: "Home's copy holds unreadable rows.", status: 409) }
        var known: [String: Set<String>] = [:]
        try db.inTransaction {
            for item in all {
                guard let name = item["t"] as? String, let key = item["k"] as? String, let table = HomeCopy.tables.first(where: { $0.name == name }) else { continue }
                let keys = values(key, table)
                guard let row = item["r"] as? [String: Any] else {
                    try db.run("DELETE FROM \(name) WHERE \(match(table))", keys)
                    continue
                }
                let have = try known[name] ?? columns(db, name)
                known[name] = have
                let fields = row.keys.filter(have.contains).sorted()
                let values: [StateDatabase.BindValue] = fields.map { f in
                    switch row[f] {
                    case let s as String: return .text(s)
                    case let n as NSNumber: return CFNumberIsFloatType(n) ? .double(n.doubleValue) : .int64(n.int64Value)
                    default: return .null
                    }
                }
                try db.run("INSERT OR REPLACE INTO \(name)(\(fields.joined(separator: ","))) VALUES (\(fields.map { _ in "?" }.joined(separator: ",")))", values)
            }
        }
    }
}

/// The coordinator's side: turns what changed on this device into objects. One caller at a time (`HomeCopyFeed`'s queue).
final class HomeCopySource {
    private struct Seen: Codable { var size: Int, modified: Double, hash: String, n: Int, before: [Int] }
    /// What the log holds, and how many bytes of rows it had when it was whole and got since.
    private struct State: Codable { var seen: [String: Seen] = [:], base = 0, rows = 0, count = 0 }
    let host: ClusterHost, objects: HomeCopyObjects
    var memory: () -> URL
    var home: URL = CantripPaths.homeDirectory
    var state: () -> StateStore = { .shared }
    private var known = State()
    private var key: (log: String, key: SymmetricKey)?
    private var watching = false
    private(set) var tooLarge: [String] = []

    init(_ host: ClusterHost, memory: @escaping () -> URL) {
        (self.host, self.memory) = (host, memory)
        objects = HomeCopyObjects(host.folder.appendingPathComponent("home-log"))
        known = ((try? PrivateFile.read(State.self, from: stateFile)) ?? nil) ?? State()
    }

    private var stateFile: URL { objects.folder.appendingPathComponent("state.json") }

    // MARK: Changes of the database

    private static func trigger(_ t: HomeCopy.Table, _ event: String) -> String {
        let row = event == "DELETE" ? "OLD" : "NEW", key = t.keys.map { "\(row).\($0)" }.joined(separator: " || ' ' || ")
        let when = [t.when.map { "\(row).\($0)" }, event == "UPDATE" ? t.unless.map { "NOT (\($0))" } : nil].compactMap { $0 }.joined(separator: " AND ")
        return "CREATE TRIGGER IF NOT EXISTS home_copy_\(t.name)_\(event.lowercased()) AFTER \(event) ON \(t.name) \(when.isEmpty ? "" : "WHEN \(when) ")BEGIN INSERT INTO home_copy_log(t, k) VALUES ('\(t.name)', \(key)); END"
    }

    /// From here on each change of a copied row is noted, whoever makes it. Without the copy there is no trigger.
    func watch() throws {
        guard !watching else { return }
        let db = state().database
        try db.inTransaction {
            try db.execute("CREATE TABLE IF NOT EXISTS home_copy_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, t TEXT NOT NULL, k TEXT NOT NULL)")
            for t in HomeCopy.tables { for event in ["INSERT", "UPDATE", "DELETE"] { try db.execute(Self.trigger(t, event)) } }
        }
        watching = true
    }

    static func unwatch(_ db: StateDatabase) throws {
        var there = false
        try db.query("SELECT 1 FROM sqlite_master WHERE name = 'home_copy_log'") { _ in there = true }
        guard there else { return }
        try db.inTransaction {
            for t in HomeCopy.tables { for event in ["insert", "update", "delete"] { try db.execute("DROP TRIGGER IF EXISTS home_copy_\(t.name)_\(event)") } }
            try db.execute("DROP TABLE home_copy_log")
        }
    }

    /// Whether a row changed since the last look. Cheap: one read of the table's end.
    func hasRows() -> Bool {
        var any = false
        try? state().database.readQuery("SELECT 1 FROM home_copy_log LIMIT 1") { _ in any = true }
        return any
    }

    // MARK: The log

    /// A log of this coordinator's epoch that exactly the cluster's full hosts can open.
    private func prepare() throws -> (HomeCopy.Meta, SymmetricKey) {
        let pair = try host.deviceKey()
        guard let (epoch, me, full) = host.withKernel({ k in (k.coordinatorEpoch, k.coordinatorId ?? "", k.devices().filter { $0.tier == .member && $0.state != .removed }) }) else { throw ClusterHost.noCluster }
        if var meta = objects.meta, meta.epoch == epoch, Set(meta.keys.keys).isSubset(of: full.map(\.id)),
           let open = key?.log == meta.log ? key?.key : HomeCopy.openKey(meta, me, pair) {
            key = (meta.log, open)
            let missing = full.filter { meta.keys[$0.id] == nil }
            if !missing.isEmpty {
                let bytes = open.withUnsafeBytes { [UInt8]($0) }
                for d in missing { meta.keys[d.id] = ClusterCrypto.seal(bytes, to: d.publicKey) }
                try sign(&meta)
            }
            return (meta, open)
        }
        // The first one, another coordinator's, or a device left: nothing new is sealed with a key it knows.
        // Read beside the writer: the journal is large, and this may take seconds.
        var queue: [String] = []
        try state().database.readQuery("SELECT session_id || ' ' || seq FROM session_events WHERE kind LIKE 'queue_%'") { queue.append(StateDatabase.columnText($0, 0)) }
        var bytes = ClusterCrypto.randomKey()
        defer { ClusterCrypto.wipe(&bytes) }
        var keys: [String: String] = [:]
        for d in full { keys[d.id] = ClusterCrypto.seal(bytes, to: d.publicKey) }
        guard keys[me] != nil else { throw ClusterError(code: "seal", message: "Couldn't make a key for Home's copy.", status: 500) }
        let serial = objects.meta.map { $0.epoch == epoch || $0.epoch < 0 ? $0.serial + 1 : 1 } ?? 1
        let meta = HomeCopy.Meta(log: UUID().uuidString.lowercased(), epoch: epoch, serial: serial, whole: 0, keys: keys, by: me), made = SymmetricKey(data: bytes)
        let db = state().database
        try db.inTransaction {
            try db.execute("DELETE FROM home_copy_log")
            for t in HomeCopy.tables where t.when == nil { try db.execute("INSERT INTO home_copy_log(t, k) SELECT '\(t.name)', \(t.keys.joined(separator: " || ' ' || ")) FROM \(t.name)") }
            for k in queue { try db.run("INSERT INTO home_copy_log(t, k) VALUES ('session_events', ?)", [.text(k)]) }
        }
        // After the rows are noted: cut off in between, the next look starts over.
        try objects.begin(meta)
        (key, known) = ((meta.log, made), State())
        Log.write("home-copy: a new copy begins, for \(keys.count) device(s)")
        return (meta, made)
    }

    private func sign(_ meta: inout HomeCopy.Meta) throws {
        meta.signature = try host.sign(meta.text)
        try objects.set(meta)
    }

    private func add(_ item: HomeCopy.Item, drops: [Int], _ meta: HomeCopy.Meta, _ key: SymmetricKey) throws -> HomeCopy.Record {
        let n = objects.head + 1, sealed = try HomeCopy.seal(item, n, drops: drops, live: objects.records.count + 1 - drops.filter { objects.records[$0] != nil }.count, log: meta.log, key: key)
        let record = HomeCopy.Record(n: n, size: sealed.count, hash: HomeCopy.hash(sealed), drops: drops)
        try objects.append(record, sealed)
        return record
    }

    enum Files { case none, few, all }

    /// Everything that changed is in the log when this returns: rows always, of the files the memory and Home's own
    /// lists (`few`) or all of them.
    func pump(_ files: Files) throws {
        try watch()
        // Rows that were written again and again: start over rather than keep every version.
        if known.rows > 64_000_000, known.rows > 3 * max(known.base, 1) || known.count > 50_000, var old = objects.meta { old.epoch = -1; try objects.set(old) }
        var (meta, key) = try prepare()
        let before = objects.head
        defer { if objects.head != before { try? PrivateFile.write(known, to: stateFile) } }
        try rows(meta, key)
        if files != .none || meta.whole == 0 { try self.files(meta, key, all: files == .all || meta.whole == 0) }
        if meta.whole == 0 {
            (meta.whole, known.base, known.rows, known.count) = (objects.head, known.rows, 0, 0)
            try sign(&meta)
            Log.write("home-copy: whole at \(meta.whole), \(objects.bytes / 1_000_000) MB")
        }
    }

    private func rows(_ meta: HomeCopy.Meta, _ key: SymmetricKey) throws {
        let store = state(), db = store.database
        store.flushAllStreamedText()
        while true {
            var upTo: Int64 = 0, changed: [(String, String)] = []
            try db.query("SELECT t, k, MAX(seq) FROM (SELECT * FROM home_copy_log ORDER BY seq LIMIT 2000) GROUP BY t, k") {
                changed.append((StateDatabase.columnText($0, 0), StateDatabase.columnText($0, 1)))
                upTo = max(upTo, StateDatabase.columnInt64($0, 2))
            }
            guard !changed.isEmpty else { return }
            let order = Dictionary(uniqueKeysWithValues: HomeCopy.tables.enumerated().map { ($1.name, $0) })
            changed.sort { (order[$0.0] ?? 99, $0.1) < (order[$1.0] ?? 99, $1.1) }
            var batch: [Data] = [], size = 0
            func flush() throws {
                guard !batch.isEmpty else { return }
                known.count += 1
                known.rows += try add(.rows(Data("[".utf8) + Data(batch.joined(separator: Data(",".utf8))) + Data("]".utf8)), drops: [], meta, key).size
                (batch, size) = ([], 0)
            }
            for (name, k) in changed {
                guard let table = HomeCopy.tables.first(where: { $0.name == name }) else { continue }
                var item: [String: Any] = ["t": name, "k": k]
                try db.query("SELECT * FROM \(name) WHERE \(HomeCopyRows.match(table))\(table.when.map { " AND \($0)" } ?? "")", HomeCopyRows.values(k, table)) { item["r"] = HomeCopyRows.row($0) }
                if var row = item["r"] as? [String: Any], let column = HomeCopy.blobColumns.first(where: { row[$0] is String }), let hash = row[column] as? String {
                    if table.when != nil { // Of the journal only a few rows go along, so their blobs aren't looked after.
                        (row["payload_json"], row[column]) = (String(decoding: try db.loadBlob(hash: hash), as: UTF8.self), NSNull())
                        item["r"] = row
                    } else { try blob(hash, meta, key) }
                }
                let data = try JSONSerialization.data(withJSONObject: item)
                batch.append(data)
                size += data.count
                if size > 1_000_000 { try flush() }
            }
            try flush()
            try db.run("DELETE FROM home_copy_log WHERE seq <= ?", [.int64(upTo)])
        }
    }

    /// Regular files only: a link could lead outside.
    static func list(_ folder: URL, _ root: String, skipping: Set<String> = []) -> [String: URL] {
        // By relative path: the system's temporary folder has two names, and full ones would mix them.
        let base = folder.resolvingSymlinksInPath()
        guard let all = FileManager.default.enumerator(atPath: base.path) else { return [:] }
        var out: [String: URL] = [:]
        while let relative = all.nextObject() as? String {
            let name = (relative as NSString).lastPathComponent
            if skipping.contains(relative) || name == ".DS_Store" || name == ".git" { all.skipDescendants(); continue }
            if all.fileAttributes?[.type] as? FileAttributeType == .typeRegular, HomeCopy.isSafe("\(root)/\(relative)") { out["\(root)/\(relative)"] = base.appendingPathComponent(relative) }
        }
        return out
    }

    /// The large values of rows are files of their own, in the log ahead of the row that names them.
    private func blob(_ hash: String, _ meta: HomeCopy.Meta, _ key: SymmetricKey) throws {
        guard known.seen["blobs/\(hash)"] == nil, let data = try? state().database.loadBlob(hash: hash) else { return }
        let record = try add(.file(path: "blobs/\(hash)", mode: 0o600, modified: 0, data), drops: [], meta, key)
        known.seen["blobs/\(hash)"] = Seen(size: data.count, modified: 0, hash: "", n: record.n, before: [])
    }

    /// Home's own lists lie at the top of its folder.
    private func lists() -> [String: URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? []
        return Dictionary(all.filter { $0.pathExtension == "json" && !HomeCopy.skipped.contains($0.lastPathComponent) && Self.stat($0) != nil }.map { ("home/\($0.lastPathComponent)", $0) }) { a, _ in a }
    }

    private static func stat(_ url: URL) -> (size: Int, modified: Double, mode: Int)? {
        var s = Darwin.stat()
        guard lstat(url.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
        return (Int(s.st_size), Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9, Int(s.st_mode & 0o777))
    }

    private func files(_ meta: HomeCopy.Meta, _ key: SymmetricKey, all: Bool) throws {
        let notes = Self.list(memory(), "memory"), here = notes.merging(all ? Self.list(home, "home", skipping: HomeCopy.skipped) : lists()) { a, _ in a }
        if all { tooLarge = [] }
        for (path, url) in here.sorted(by: { $0.key < $1.key }) {
            guard let now = Self.stat(url) else { continue }
            guard now.size <= HomeCopy.largestFile else { if !tooLarge.contains(path) { tooLarge.append(path) }; continue }
            let old = known.seen[path]
            if let old, old.size == now.size, old.modified == now.modified { continue }
            guard let data = try? Data(contentsOf: url), let after = Self.stat(url), after.modified == now.modified, data.count == now.size else { continue } // Being written: the next look takes it.
            let hash = HomeCopy.hash(data)
            if let old, old.hash == hash { known.seen[path] = Seen(size: now.size, modified: now.modified, hash: hash, n: old.n, before: old.before); continue }
            let drops = old.map { Array(([$0.n] + $0.before).prefix(50)) } ?? []
            let record = try add(.file(path: path, mode: now.mode, modified: now.modified, data), drops: drops, meta, key)
            known.seen[path] = Seen(size: now.size, modified: now.modified, hash: hash, n: record.n, before: drops)
        }
        // An unreadable folder isn't an empty one.
        let gone = known.seen.filter { path, _ in here[path] == nil && (path.hasPrefix("memory/") ? !notes.isEmpty : all && path.hasPrefix("home/")) }
        for (path, old) in gone {
            _ = try add(.gone(path: path), drops: Array(([old.n] + old.before).prefix(50)), meta, key)
            known.seen[path] = nil
        }
    }
}
#endif
