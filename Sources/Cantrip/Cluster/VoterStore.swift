import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// This device's vote: the replicated store (rqlite) as a program of its own, started with exactly the voters the
/// coordinator signed for (design section 6.3). `cantrip-witness` does the same in store.go. Nothing here runs, and
/// the folder doesn't exist, on a device that doesn't vote.
final class VoterStore: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var process: Process?
    private var started = Date.distantPast, pause = 1.0
    private var client: (port: Int, database: RqliteDatabase)?

    /// How others in this device's processes (`cantrip cluster`) find the running store.
    private struct Running: Codable { var pid: Int32, port: Int, password: String, generation: Int }

    init(folder: URL) { self.folder = folder }

    static let port = 7788

    /// The store that comes with the app; nil in a build without one, which then never offers to vote.
    static var binary: URL? {
        if let path = ProcessInfo.processInfo.environment["CANTRIP_STORE_BINARY"], !path.isEmpty { return URL(fileURLWithPath: path) }
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/cantrip-store")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Where the other voters reach this one: its address on the tailnet, else on the local network.
    static func address() -> String? {
        if let set = ProcessInfo.processInfo.environment["CANTRIP_STORE_ADDRESS"], !set.isEmpty { return set }
        func rank(_ ip: String) -> Int? {
            let p = ip.split(separator: ".").compactMap { Int($0) }
            guard p.count == 4 else { return nil }
            if p[0] == 100, (64..<128).contains(p[1]) { return 0 }
            return p[0] == 192 && p[1] == 168 || p[0] == 10 || p[0] == 172 && (16..<32).contains(p[1]) ? 1 : nil
        }
        let all = addresses().compactMap { ip in rank(ip).map { ($0, ip) } }
        return all.min { $0 < $1 }.map { "\($0.1):\(port)" }
    }

    private static func addresses() -> [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { item in
            guard let a = item?.pointee, let address = a.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), a.ifa_flags & UInt32(IFF_UP) != 0, a.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { return nil }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(cString: text)
        }
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    /// What this device offers when asked to vote. The key is made once and never leaves the folder.
    func node(_ me: String) throws -> VoterNode? {
        guard Self.binary != nil, let address = Self.address() else { return nil }
        if let cert = try? String(contentsOf: file("voter.crt"), encoding: .utf8), FileManager.default.fileExists(atPath: file("voter.key").path) { return VoterNode(id: me, address: address, cert: cert) }
        let made = VoterCertificate.make()
        try PrivateFile.write(Data(made.key.utf8), to: file("voter.key"))
        try PrivateFile.write(Data(made.cert.utf8), to: file("voter.crt"))
        return VoterNode(id: me, address: address, cert: made.cert)
    }

    // MARK: The list this device votes with

    var plan: VoterPlan? { (try? PrivateFile.read(VoterPlan.self, from: file("plan.json"))) ?? nil }
    func keep(_ p: VoterPlan) throws { if plan != p { try PrivateFile.write(p, to: file("plan.json")) } }

    // MARK: The process

    private var halted = false
    private var running: Running? { (try? PrivateFile.read(Running.self, from: file("running.json"))) ?? nil }

    /// Called every second while this device votes: starts the store, and again when it ended or the list is another one.
    func run(_ p: VoterPlan, me: String) throws {
        try lock.withLock {
            guard !halted else { return }
            let now = running
            if let process, process.isRunning, now?.generation == p.generation {
                if Date().timeIntervalSince(started) > 60 { pause = 1 }
                return
            }
            guard now?.generation != p.generation || Date().timeIntervalSince(started) >= pause else { return }
            guard let binary = Self.binary else { throw ClusterError(code: "no-store", message: "This build of Cantrip comes without the cluster's store.", status: 501) }
            end()
            let port = try Self.freePort(), log = StoreLog(), child = Process()
            child.executableURL = binary
            child.arguments = try arguments(p, me: me, port: port)
            child.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("RQLITE_") }.merging(["GOMEMLIMIT": "48MiB"]) { $1 }
            (child.standardInput, child.standardOutput, child.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, log.pipe)
            pause = min(pause * 2, 30)
            started = Date()
            try child.run()
            process = child
            try PrivateFile.write(Running(pid: child.processIdentifier, port: port, password: p.password, generation: p.generation), to: file("running.json"))
            Log.write("cluster-voter: the store runs with \(p.nodes.count) voters, list \(p.generation)")
        }
    }

    private func arguments(_ p: VoterPlan, me: String, port: Int) throws -> [String] {
        guard let own = p.nodes.first(where: { $0.id == me }), let colon = own.address.lastIndex(of: ":") else { throw ClusterError(code: "bad-voters", message: "The voters' list doesn't name this device.") }
        try PrivateFile.write(Data(p.nodes.map(\.cert).joined().utf8), to: file("trusted.pem"))
        try PrivateFile.write(try JSONSerialization.data(withJSONObject: [["username": "cantrip", "password": p.password, "perms": ["all"]] as [String: Any]]), to: file("auth.json"))
        let host = own.address[..<colon], others = p.nodes.filter { $0.id != me }.map(\.address)
        let listen = host == "127.0.0.1" || host == "[::1]" ? own.address : "0.0.0.0:\(own.address[own.address.index(after: colon)...])"
        func f(_ name: String) -> String { file(name).path }
        var a = ["-node-id", me, "-http-addr", "127.0.0.1:\(port)", "-raft-addr", listen, "-raft-adv-addr", own.address, "-auth", f("auth.json"), "-join-as", "cantrip",
                 "-node-cert", f("voter.crt"), "-node-key", f("voter.key"), "-node-ca-cert", f("trusted.pem"), "-node-verify-client", "-node-verify-server-name", VoterCertificate.name,
                 "-raft-log-level", "WARN", "-join-interval", "2s", "-join-attempts", "1000000"]
        // The first voters start the store together; later ones join it.
        a += p.generation == 1 ? ["-bootstrap-expect", "\(p.nodes.count)", "-bootstrap-expect-timeout", "10m", "-join", (others + [own.address]).joined(separator: ",")] : ["-join", others.joined(separator: ",")]
        return a + [f("data")]
    }

    /// Ends the store, also one that a Cantrip before this one left behind when it was killed.
    private func end() {
        var pid = process.flatMap { $0.isRunning ? $0.processIdentifier : nil }
        if pid == nil, let old = running?.pid, old > 1, Self.isStore(old) { pid = old }
        process = nil
        client = nil
        guard let pid else { return }
        kill(pid, SIGTERM)
        let give = Date().addingTimeInterval(5)
        while Self.isStore(pid), Date() < give { usleep(20_000) }
        if Self.isStore(pid) { kill(pid, SIGKILL) }
    }

    /// A process number is used again after a while, so its program is checked too.
    private static func isStore(_ pid: Int32) -> Bool {
        var path = [CChar](repeating: 0, count: 4_096)
        guard let binary, proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        return URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath().lastPathComponent == binary.resolvingSymlinksInPath().lastPathComponent
    }

    /// Cantrip quits: the vote pauses with it, and nothing starts the store again.
    func halt() { lock.withLock { halted = true; end() } }
    func resume() { lock.withLock { halted = false } }

    /// This device votes no more: the store ends, and everything it held goes.
    func erase() {
        lock.withLock {
            guard FileManager.default.fileExists(atPath: folder.path) else { return }
            end()
            try? FileManager.default.removeItem(at: folder)
            Log.write("cluster-voter: this device votes no more")
        }
    }

    private static func freePort() throws -> Int {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(s) }
        var a = sockaddr_in(), n = socklen_t(MemoryLayout<sockaddr_in>.size)
        (a.sin_family, a.sin_addr.s_addr) = (sa_family_t(AF_INET), inet_addr("127.0.0.1"))
        let ok = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, n) == 0 && getsockname(s, $0, &n) == 0 } }
        guard ok else { throw ClusterError(code: "no-port", message: "No port is free for the cluster's store.", status: 500) }
        return Int(UInt16(bigEndian: a.sin_port))
    }

    // MARK: Asking it

    private var database: RqliteDatabase? {
        lock.withLock {
            guard let r = running else { return nil }
            if client?.port != r.port { client = (r.port, RqliteDatabase(port: r.port, password: r.password)) }
            return client?.database
        }
    }

    /// Which list the store runs with, and whether it has joined the others.
    var state: (generation: Int, ready: Bool) {
        guard let r = lock.withLock({ running }) else { return (0, false) }
        return (r.generation, database?.isReady ?? false)
    }

    /// This voter passes the store's own lead on to the coordinator, if it has it.
    func handOver(to id: String) throws -> Bool {
        if let hook = lock.withLock({ onHandOverForTests }) { return hook(id) }
        return try database?.handOver(to: id) ?? false
    }

    var overrideDatabase: StoreDatabase?
    var onHandOverForTests: ((String) -> Bool)?

    var leader: String? { database?.leader }

    func forget(_ id: String) throws {
        guard let database else { throw KernelStore.unavailable }
        try database.remove(id)
    }

    /// The store through whichever process runs it now.
    var store: KernelStore { KernelStore(Door(self)) }
    private struct Door: StoreDatabase {
        let voter: VoterStore
        init(_ voter: VoterStore) { self.voter = voter }
        func execute(_ statements: [StoreStatement]) throws -> [Int] {
            if let override = voter.overrideDatabase { return try override.execute(statements) }
            guard let d = voter.database else { throw KernelStore.unavailable }
            return try d.execute(statements)
        }
        func query(_ statement: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
            if let override = voter.overrideDatabase { return try override.query(statement, agreed: agreed) }
            guard let d = voter.database else { throw KernelStore.unavailable }
            return try d.query(statement, agreed: agreed)
        }
    }
}

/// The store's own warnings, one line a second at most.
private final class StoreLog: @unchecked Sendable {
    let pipe = Pipe()
    private var last = Date.distantPast
    init() {
        pipe.fileHandleForReading.readabilityHandler = { [self] h in
            let data = h.availableData
            guard !data.isEmpty else { return h.readabilityHandler = nil }
            guard Date().timeIntervalSince(last) > 1, let line = String(decoding: data, as: UTF8.self).split(separator: "\n").first else { return }
            last = Date()
            Log.write("cluster-voter: store: \(line.prefix(200))")
        }
    }
}
#endif
