import Foundation
import Network
#if canImport(CantripCluster)
import CantripCluster

/// What one device does with the cluster's services (design sections 7 and 16, phase 4): runs the
/// ones it was given, on a port only this device can reach, and stops them when it is told to or
/// when it hasn't reached the coordinator for `ClusterServices.fenceMs`. The program comes from the
/// registry an owner signed, never from the message that starts it. Nothing runs without a service.
final class ServiceRunner: @unchecked Sendable {
    static let shared = ServiceRunner()

    struct Report: Equatable {
        var epoch: Int
        var port: Int?
        var healthy: Bool
        var failures: Int
        var error: String

        var json: [String: Any] { ["epoch": epoch, "healthy": healthy, "failures": failures, "error": error] }
        init(epoch: Int, port: Int? = nil, healthy: Bool = false, failures: Int = 0, error: String = "") {
            (self.epoch, self.port, self.healthy, self.failures, self.error) = (epoch, port, healthy, failures, error)
        }
        init?(json: [String: Any]) {
            guard let epoch = json["epoch"] as? Int, let healthy = json["healthy"] as? Bool else { return nil }
            self.init(epoch: epoch, healthy: healthy, failures: json["failures"] as? Int ?? 0, error: String((json["error"] as? String ?? "").prefix(200)))
        }
    }

    private final class Running {
        let epoch: Int
        /// When this device was told to run it: an older answer of the coordinator doesn't stop it.
        let since: UInt64
        var report: Report
        var process: Process?
        var alive: Pipe?
        var builtIn: OpenAIEndpoint?
        var retry: DispatchWorkItem?
        init(epoch: Int, since: UInt64) { (self.epoch, self.since, report) = (epoch, since, Report(epoch: epoch)) }
    }

    /// The verified registry, with this device's own paths.
    var registry: () -> [String: ServiceDefinition] = { [:] }
    /// On a member only: the coordinator itself has nobody to lose.
    var fenced: () -> Bool = { false }
    var home = ServiceDefinition.home
    /// Cantrip's own API as a service.
    var makeEndpoint: () -> OpenAIEndpoint = { OpenAIEndpoint() }
    var folder: () -> URL = { ClusterHost.shared.folder }
    var onChange: (() -> Void)?

    private let queue = DispatchQueue(label: "cantrip.services")
    private var running: [String: Running] = [:]
    /// What `running` says, for readers that can't wait while a program ends.
    private let lock = NSLock()
    private var shown: [String: Report] = [:]
    private var lastContact = ServiceRunner.clock()

    /// Keeps counting while the device sleeps.
    static func clock() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000 }

    // MARK: What to run

    var reports: [String: Report] { lock.withLock { shown } }
    private func show() { lock.withLock { shown = running.mapValues(\.report) } }

    /// The local port of a service this device runs under exactly this number.
    func port(_ name: String, epoch: Int) -> Int? { reports[name].flatMap { $0.epoch == epoch && $0.healthy ? $0.port : nil } }

    /// The coordinator's list, asked for at `asked`. Starts what is missing and stops the rest.
    func apply(_ wanted: [String: Int], asked: UInt64) {
        queue.sync {
            lastContact = max(lastContact, asked)
            for (name, r) in running where wanted[name] != r.epoch && r.since <= asked { stopLocked(name) }
            for (name, epoch) in wanted where running[name] == nil { startLocked(name, epoch) }
            running.values.forEach(renewLocked)
        }
    }

    func start(_ name: String, epoch: Int) {
        queue.sync {
            if let r = running[name] {
                guard r.epoch < epoch else { return }
                stopLocked(name)
            }
            startLocked(name, epoch)
        }
    }

    func stop(_ name: String) { queue.sync { stopLocked(name) } }

    func restart(_ name: String, epoch: Int) {
        queue.sync {
            guard running[name]?.epoch == epoch else { return }
            stopLocked(name)
            startLocked(name, epoch)
        }
    }

    func stopAll() { queue.sync { running.keys.forEach(stopLocked) } }
    func stopAllSoon() { queue.async { [self] in running.keys.forEach(stopLocked) } }

    /// Every heartbeat's turn, answered or not: without the coordinator another device may start these.
    func fence(now: UInt64 = ServiceRunner.clock()) {
        guard fenced() else { return }
        queue.sync {
            guard !running.isEmpty, now >= lastContact, now - lastContact >= UInt64(ClusterServices.fenceMs) else { return }
            Log.write("cluster-service: no coordinator for \((now - lastContact) / 1000) s; stopped \(running.keys.sorted().joined(separator: ", "))")
            running.keys.forEach(stopLocked)
        }
    }

    // MARK: Processes

    static func freePort() -> Int? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        return withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0 }
        } ? Int(UInt16(bigEndian: address.sin_port)) : nil
    }

    /// Runs the program in a process group of its own. Each heartbeat sends the seconds it may go on; the group ends
    /// when they run out or Cantrip is gone, so a Cantrip that hangs can't keep it alive either.
    private static let keeper = """
    set -m; "$@" </dev/null & c=$!; { t=20; while read -t $t n; do t=$n; done; kill -TERM -$c; sleep 4; kill -KILL -$c; } 2>/dev/null <&3 & w=$!; exec 3<&-; wait $c; s=$?; kill -KILL -$c -$w 2>/dev/null; exit $s
    """

    /// The coordinator's answer to a request sent at `lastContact` gives every program its time from then.
    private func renewLocked(_ r: Running) {
        guard let fd = r.alive?.fileHandleForWriting.fileDescriptor else { return }
        let left = Int64(ClusterServices.fenceMs) - (fenced() ? Int64(Self.clock() - min(Self.clock(), lastContact)) : 0)
        let line = "\(max(1, left / 1000))\n"
        _ = line.withCString { write(fd, $0, strlen($0)) }
    }

    private var overdueLocked: Bool { fenced() && Self.clock() >= lastContact + UInt64(ClusterServices.fenceMs) }

    private func startLocked(_ name: String, _ epoch: Int, failures: Int = 0) {
        let r = Running(epoch: epoch, since: Self.clock())
        r.report.failures = failures
        running[name] = r
        defer { show() }
        func failed(_ why: String) { r.report.error = why; ended(name, r) }
        guard let port = Self.freePort() else { return failed("no free port") }
        r.report.port = port
        if name == ClusterServices.modelAPI {
            let endpoint = makeEndpoint()
            r.builtIn = endpoint
            endpoint.start(port: port, key: nil)
            return check(name, r, "/v1/models", began: Date())
        }
        guard let d = registry()[name], let command = d.command else { return failed("not in the registry this device has") }
        if let missing = missing(d) { return failed(missing) }
        // From here on its folder may hold what no other device has.
        if d.data.kind == .folder { do { try setHanded(name, false) } catch { return failed("couldn't save its state") } }
        func filled(_ text: String) -> String { text.replacingOccurrences(of: "{port}", with: String(port)) }
        let process = Process(), alive = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "exec 3<&0; " + Self.keeper, "service-\(name)", command] + d.args.map(filled)
        process.currentDirectoryURL = URL(fileURLWithPath: d.cwd ?? home)
        // Cantrip's own environment may hold credentials; a service gets the basics and what it declares.
        var env = ["HOME": home, "USER": NSUserName(), "LANG": "en_US.UTF-8", "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"]
        env.merge(d.env.mapValues(filled)) { $1 }
        process.environment = env
        process.standardInput = alive
        let log = logFile(name)
        try? PrivateFile.write(Data(), to: log)
        let out = try? FileHandle(forWritingTo: log)
        (process.standardOutput, process.standardError) = (out ?? FileHandle.nullDevice, out ?? FileHandle.nullDevice)
        process.terminationHandler = { [weak self] p in
            try? out?.close()
            self?.queue.async {
                guard let self, self.running[name] === r else { return }
                r.report.error = "stopped by itself (\(p.terminationStatus))"
                self.ended(name, r)
            }
        }
        do { try process.run() } catch { return failed("couldn't start: \(error.localizedDescription)") }
        (r.process, r.alive) = (process, alive)
        _ = fcntl(alive.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        renewLocked(r)
        try? alive.fileHandleForReading.close()
        check(name, r, d.health, began: Date())
    }

    func logFile(_ name: String) -> URL { folder().appendingPathComponent("services/\(name).log") }

    /// What a registered service needs and this device doesn't have. Also decides `service:<name>`.
    func missing(_ d: ServiceDefinition) -> String? {
        let fm = FileManager.default
        guard let command = d.command, fm.isExecutableFile(atPath: command) else { return "its program isn't installed here" }
        if let file = d.args.first(where: { $0.hasPrefix("/") && !$0.contains("{port}") && !fm.fileExists(atPath: $0) && $0 != d.data.path }) { return "\((file as NSString).lastPathComponent) isn't here" }
        if let cwd = d.cwd, !fm.fileExists(atPath: cwd) { return "its folder isn't here" }
        if d.data.kind == .shared, let gone = d.data.paths?.first(where: { !fm.isReadableFile(atPath: $0) }) { return "\((gone as NSString).lastPathComponent) isn't mounted here" }
        return nil
    }

    /// `service:<name>` for each registered service this device could run.
    func capabilities() -> [String] {
        (registry().filter { missing($0.value) == nil }.map(\.key) + [ClusterServices.modelAPI]).sorted().map { "service:\($0)" }
    }

    /// Ready once it answers; a service that stops answering is started again.
    private func check(_ name: String, _ r: Running, _ path: String, began: Date, misses: Int = 0) {
        guard running[name] === r, let port = r.report.port, let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue("close", forHTTPHeaderField: "connection")
        URLSession.shared.dataTask(with: request) { [weak self] _, response, _ in
            guard let self else { return }
            let ok = (response as? HTTPURLResponse).map { $0.statusCode < 500 } ?? false
            self.queue.async {
                guard self.running[name] === r else { return }
                if ok, !r.report.healthy {
                    r.report.healthy = true
                    r.report.error = ""
                    self.show()
                    Log.write("cluster-service: \(name) answers here (epoch \(r.epoch))")
                    self.onChange?()
                }
                let bad = ok ? 0 : misses + 1
                if r.report.healthy ? bad >= 3 : Date().timeIntervalSince(began) > 40 {
                    r.report.error = r.report.healthy ? "stopped answering" : "never answered"
                    return self.ended(name, r)
                }
                let wait = r.report.healthy ? 10.0 : 0.25
                self.queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.check(name, r, path, began: began, misses: bad) } // check:allow-timer: health of a running service
            }
        }.resume()
    }

    /// It is gone though it should run: again after a pause that grows, while the coordinator looks for another device.
    private func ended(_ name: String, _ r: Running) {
        halt(r)
        r.report.healthy = false
        r.report.failures += 1
        show()
        Log.write("cluster-service: \(name) \(r.report.error); attempt \(r.report.failures)")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running[name] === r else { return }
            if self.overdueLocked { return self.stopLocked(name) } // Another device may have it by now.
            self.startLocked(name, r.epoch, failures: r.report.failures)
        }
        r.retry = work
        queue.asyncAfter(deadline: .now() + min(60, pow(2, Double(r.report.failures)) / 2), execute: work) // check:allow-timer: the growing pause between attempts to start a program that ended
        onChange?()
    }

    private func stopLocked(_ name: String) {
        guard let r = running.removeValue(forKey: name) else { return }
        show()
        halt(r)
        Log.write("cluster-service: stopped \(name) (epoch \(r.epoch))")
    }

    /// Returns once the program is gone, so whoever reads its folder next reads all of it.
    private func halt(_ r: Running) {
        r.retry?.cancel()
        r.builtIn?.stop()
        try? r.alive?.fileHandleForWriting.close()
        if let p = r.process {
            let end = Date().addingTimeInterval(8)
            while p.isRunning, Date() < end { usleep(20_000) }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        (r.process, r.alive, r.builtIn) = (nil, nil, nil)
    }

    // MARK: Data

    /// Services whose folder here was handed over whole; anything else in its place is kept, not replaced.
    private var handedFile: URL { folder().appendingPathComponent("services/handed-over.json") }
    private var handed: Set<String> { Set((try? PrivateFile.read([String].self, from: handedFile)) ?? []) }
    private func setHanded(_ name: String, _ on: Bool) throws {
        var all = handed
        if on ? all.insert(name).inserted : all.remove(name) != nil { try PrivateFile.write(all.sorted(), to: handedFile) }
    }

    private func dataFolder(_ name: String) throws -> URL {
        guard let d = registry()[name], d.data.kind == .folder, let path = d.data.path else { throw ClusterError(code: "no-data", message: "This service has no data folder here.", status: 404) }
        return URL(fileURLWithPath: path)
    }

    func perform(_ op: String, _ a: [String: Any], files: ClusterRunner.Files = .here) async throws -> [String: Any] {
        guard let name = a["name"] as? String, ClusterServices.isName(name) else { throw ClusterError(code: "bad-request", message: "Malformed service.") }
        switch op {
        case "service.start":
            guard let epoch = a["epoch"] as? Int else { throw ClusterError(code: "bad-request", message: "Malformed service.") }
            start(name, epoch: epoch)
            return [:]
        case "service.restart":
            restart(name, epoch: a["epoch"] as? Int ?? -1)
            return [:]
        case "service.stop":
            stop(name)
            return [:]
        case "service.have":
            let json = try JSONEncoder().encode(try ServiceFolder.manifest(try dataFolder(name)))
            return ["have": String(decoding: json, as: UTF8.self)]
        case "service.pack":
            guard let move = a["move"] as? String, ClusterRunner.isMove(move) else { throw ClusterError(code: "bad-request", message: "Malformed move.") }
            let have = try JSONDecoder().decode(ServiceFolder.Manifest.self, from: Data((a["have"] as? String ?? "{}").utf8)), file = ClusterRunner.file(move, "data")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try ServiceFolder.pack(try dataFolder(name), have: have, to: file)
            let hash = try ClusterRunner.hash(file)
            try await files.put(move, "data", file)
            if a["final"] as? Bool == true { try setHanded(name, true) }
            return ["hash": hash]
        case "service.unpack":
            guard let move = a["move"] as? String, ClusterRunner.isMove(move), let hash = a["hash"] as? String else { throw ClusterError(code: "bad-request", message: "Malformed move.") }
            guard queue.sync(execute: { running[name] == nil }) else { throw ClusterError(code: "busy", message: "The service runs on that device.", status: 409) }
            let target = try dataFolder(name)
            try ServiceFolder.unpack(try await files.get(move, "data", hash), into: target, replace: handed.contains(name))
            // A copy until the service starts here; from then on what is in it exists nowhere else.
            try setHanded(name, true)
            return [:]
        default: throw ClusterError(code: "bad-request", message: "This device doesn't know that step. Update Cantrip on it.")
        }
    }
}
#endif
