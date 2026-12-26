import CantripCluster
import XCTest
@testable import Cantrip

/// Phase 3 item 1, measured: three voters, each a process of its own, whose coordinator is killed again and again while it
/// writes. `CANTRIP_KILL_LAB=<kills>` runs it (`Scripts/cluster-kill-lab`); `CANTRIP_KILL_LAB_WITNESS=1` with two hosts and a witness.
/// `CANTRIP_KILL_LAB_PAIR=1` is item 8: a main device and its standby, which the owner promotes by hand after each kill.
final class ClusterKillLabXCTests: XCTestCase {
    private struct Node {
        var name: String, port: Int, process: Process? = nil
    }
    private struct Failure: Error { var what: String }
    private let dir = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil))).appendingPathComponent("kill-lab-\(UUID().uuidString)")
    private var nodes: [Node] = []
    /// Real clients follow along (`CANTRIP_KILL_LAB_CLIENTS=<folder>`): each writes "<ms> <device>" for every answer it got.
    private let clients = ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB_CLIENTS"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    private let kinds = (ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB_KINDS"] ?? "").split(separator: " ").map(String.init)
    private let token = UUID().uuidString
    private let pair = ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB_PAIR"] == "1"
    private let kills = ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB"].flatMap(Int.init) ?? 0

    private func folder(_ n: Node) -> URL { dir.appendingPathComponent(n.name) }
    private func log(_ n: Node) -> String { (try? String(contentsOf: dir.appendingPathComponent("\(n.name).log"), encoding: .utf8)) ?? "" }

    private func start(_ i: Int) throws {
        let n = nodes[i], home = folder(n), p = Process(), env = ProcessInfo.processInfo.environment
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if n.name == "witness" {
            p.executableURL = URL(fileURLWithPath: env["CANTRIP_WITNESS_BINARY"]!)
            p.arguments = ["run"]
            p.environment = ["CANTRIP_WITNESS_DIR": home.path, "CANTRIP_WITNESS_ADDRESS": "127.0.0.1:\(n.port + 1)", "CANTRIP_WITNESS_HEALTH": "127.0.0.1:\(n.port)", "CANTRIP_WITNESS_NAME": "witness",
                             "CANTRIP_JOIN_ADDRESS": "http://127.0.0.1:\(nodes[0].port)", "CANTRIP_STORE_BINARY": env["CANTRIP_STORE_BINARY"]!, "HOME": home.path, "PATH": "/usr/bin:/bin"]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["xctest", "-XCTest", "ClusterHostTests.ClusterSecondDevice", Bundle(for: Self.self).bundlePath]
            p.environment = env.filter { !$0.key.hasPrefix("XCTest") }.merging([
                "HOME": home.path, "CFFIXED_USER_HOME": home.path, "CANTRIP_TWO_DEVICES_FOLDER": home.path, "CANTRIP_TWO_DEVICES_PORT": "\(n.port)", "CANTRIP_TWO_DEVICES_NAME": n.name,
                "CANTRIP_TWO_DEVICES_DEFAULTS": "cantrip-kill-lab-\(n.name)-\(n.port)", "CANTRIP_TWO_DEVICES_COORDINATOR": i == 0 ? "none" : "http://127.0.0.1:\(nodes[0].port)",
                "CANTRIP_XCTEST_HOME_NAME": n.name, "CANTRIP_KILL_LAB_TOKEN": token, "CANTRIP_STORE_ADDRESS": "127.0.0.1:\(n.port + 1)"]) { $1 }
        }
        let file = dir.appendingPathComponent("\(n.name).log")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let out = try FileHandle(forWritingTo: file)
        try out.seekToEnd()
        (p.standardOutput, p.standardError) = (out, out)
        try p.run()
        nodes[i].process = p
    }

    /// Power off: the host and its store at once.
    private func kill(_ i: Int) {
        guard let p = nodes[i].process else { return }
        Darwin.kill(p.processIdentifier, SIGKILL)
        if let pid = json(files(nodes[i], "running.json"))?["pid"] as? Int32, pid > 1 { Darwin.kill(pid, SIGKILL) }
        p.waitUntilExit()
    }

    private var found: [String: URL] = [:]
    private func files(_ n: Node, _ name: String) -> URL? {
        if let known = found[n.name + name] { return known }
        let all = FileManager.default.enumerator(at: folder(n), includingPropertiesForKeys: nil)
        while let url = all?.nextObject() as? URL { if url.lastPathComponent == name { found[n.name + name] = url; return url } }
        return nil
    }
    private func json(_ url: URL?) -> [String: Any]? { url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] }

    private func wait(_ what: String, _ seconds: Double, _ done: () throws -> Bool) throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if try done() { return }; usleep(20_000) }
        keepLogs()
        throw Failure(what: what)
    }
    /// Everything each device wrote, for a run that failed: `CANTRIP_KILL_LAB_LOGS` names the folder.
    private func keepLogs() {
        guard let to = ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB_LOGS"].map({ URL(fileURLWithPath: $0) }) else { return }
        try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        for n in nodes {
            try? log(n).write(to: to.appendingPathComponent("\(n.name).out"), atomically: true, encoding: .utf8)
            let all = FileManager.default.enumerator(at: folder(n), includingPropertiesForKeys: nil)
            var i = 0
            while let url = all?.nextObject() as? URL {
                // No keys, though this cluster is thrown away.
                guard url.lastPathComponent == "Cantrip.log" || url.path.contains("/cluster/") && ["kernel.sqlite", "replica.sqlite", "membership.json", "status.json"].contains(url.lastPathComponent) else { continue }
                i += 1
                try? FileManager.default.copyItem(at: url, to: to.appendingPathComponent("\(n.name)-\(i)-\(url.lastPathComponent)"))
            }
        }
    }
    private func tell(_ i: Int, _ what: [String: Any]) throws {
        let file = folder(nodes[i]).appendingPathComponent("change")
        try JSONSerialization.data(withJSONObject: what).write(to: file, options: .atomic)
        try wait("\(what)", 60) { !FileManager.default.fileExists(atPath: file.path) }
    }
    private struct Write { var epoch: Int, number: Int, at: Int64 }
    private func acknowledged(_ n: Node) -> [Write] {
        ((try? String(contentsOf: folder(n).appendingPathComponent("acknowledged"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            let p = $0.split(separator: " ").compactMap { Int64($0) }
            return p.count == 3 ? Write(epoch: Int(p[0]), number: Int(p[1]), at: p[2]) : nil
        }
    }

    /// When a client got its first answer from that device after `since`; nil while it has none.
    private func served(_ kind: String, by device: String, since: Double) -> Double? {
        let all = (try? String(contentsOf: clients!.appendingPathComponent("\(kind).seen"), encoding: .utf8)) ?? ""
        for line in all.split(separator: "\n") {
            let p = line.split(separator: " ")
            guard p.count == 2, p[1] == device, let ms = Double(p[0]) else { continue }
            if ms / 1_000 > since { return ms / 1_000 }
        }
        return nil
    }
    private func startClients() throws {
        guard let clients else { return }
        func url(_ n: Node) -> String { "http://127.0.0.1:\(n.port)" }
        let hosts = nodes.filter { $0.name != "witness" }
        try JSONSerialization.data(withJSONObject: ["url": url(nodes[0]), "token": token, "home": nodes[0].name, "devices": Dictionary(uniqueKeysWithValues: hosts.map { ($0.name, url($0)) })] as [String: Any])
            .write(to: clients.appendingPathComponent("cluster.json"), options: .atomic)
        for kind in kinds { try wait("the \(kind) client", 900) { served(kind, by: nodes[0].name, since: 0) != nil } }
        usleep(3_000_000) // Each has the list of devices by now, or it would not follow.
    }

    /// A device's own records, or the copy it keeps as the standby.
    private func records(_ i: Int, _ name: String) -> ClusterKernel? {
        guard let file = files(nodes[i], "device-key.json")?.deletingLastPathComponent().appendingPathComponent(name).path, ClusterKernel.exists(file) else { return nil }
        return try? ClusterKernel(path: file)
    }
    /// The other device keeps a copy of what this one records, no more than a second or so behind.
    private func copied(from i: Int) -> Bool {
        guard let main = records(i, "kernel.sqlite"), main.standbyId != nil, records(1 - i, "kernel.sqlite") == nil,
              let head = main.logHead?.seq, let copy = records(1 - i, "standby.sqlite")?.copied, copy.log == main.logHead?.log else { return false }
        return head - copy.seq < 20
    }

    /// Section 5.1's budget, with nothing going on: the shim and its store together, over a minute.
    private func measureWitness() throws {
        let shim = nodes[2].process!.processIdentifier, text = try String(contentsOf: XCTUnwrap(files(nodes[2], "store.pid")), encoding: .utf8)
        let store = try XCTUnwrap(text.split(separator: " ").first.flatMap { Int32($0) })
        func look() -> (rss: Double, cpu: Double) {
            [shim, store].reduce((0, 0)) { sum, pid in
                var i = rusage_info_v4(), t = mach_timebase_info_data_t()
                _ = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
                mach_timebase_info(&t)
                return (sum.0 + Double(i.ri_resident_size) / 1_048_576, sum.1 + Double(i.ri_user_time + i.ri_system_time) * Double(t.numer) / Double(t.denom) / 1e9)
            }
        }
        usleep(5_000_000) // The start is over.
        let before = look(), began = Date()
        XCTAssertGreaterThan(before.rss, 20, "control: both processes were read")
        var most = before.rss
        while Date().timeIntervalSince(began) < 60 { usleep(1_000_000); most = max(most, look().rss) }
        let cpu = (look().cpu - before.cpu) / Date().timeIntervalSince(began) * 100
        var disk = 0
        let env = ProcessInfo.processInfo.environment
        for f in ["CANTRIP_WITNESS_BINARY", "CANTRIP_STORE_BINARY"] { disk += (try FileManager.default.attributesOfItem(atPath: URL(fileURLWithPath: env[f]!).resolvingSymlinksInPath().path)[.size] as? Int) ?? 0 }
        let all = FileManager.default.enumerator(at: folder(nodes[2]), includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        while let url = all?.nextObject() as? URL { disk += (try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0 }
        func f(_ x: Double) -> String { String(format: "%.2f", x) }
        let mb = Double(disk) / 1_048_576
        print("LAB witness idle: at most \(f(most)) MB resident with its store, \(f(cpu))% of a core, \(f(mb)) MB on disk")
        XCTAssertLessThan(most, 64)
        XCTAssertLessThan(cpu, 1)
        XCTAssertLessThan(mb, 200)
    }

    override func tearDown() {
        if let clients { try? Data().write(to: clients.appendingPathComponent("finish")) }
        // The witness ends its own store.
        if let w = nodes.first(where: { $0.name == "witness" })?.process, w.isRunning { w.terminate(); w.waitUntilExit() }
        for i in nodes.indices { if nodes[i].process?.isRunning == true { kill(i) } else if let pid = json(files(nodes[i], "running.json"))?["pid"] as? Int32, pid > 1, Darwin.kill(pid, 0) == 0 { Darwin.kill(pid, SIGKILL) } }
        for n in nodes { UserDefaults.standard.removePersistentDomain(forName: "cantrip-kill-lab-\(n.name)-\(n.port)") }
        try? FileManager.default.removeItem(at: dir)
    }

    func testAKilledCoordinatorIsReplacedAndNothingAcknowledgedIsLost() throws {
        let env = ProcessInfo.processInfo.environment
        guard kills > 0, env["CANTRIP_STORE_BINARY"] != nil, env["CANTRIP_WITNESS_BINARY"] != nil else { throw XCTSkip("Scripts/cluster-kill-lab runs this.") }
        let withWitness = env["CANTRIP_KILL_LAB_WITNESS"] == "1", port = Int.random(in: 22_000...43_000)
        nodes = [Node(name: "desk-a", port: port), Node(name: "desk-b", port: port + 10)] + (pair ? [] : [Node(name: withWitness ? "witness" : "desk-c", port: port + 20)])
        try start(0)
        usleep(3_000_000)
        for i in nodes.indices.dropFirst() {
            try start(i)
            var code = ""
            try wait("a code from \(nodes[i].name)", 60) {
                code = nodes[i].name == "witness" ? String((log(nodes[i]).components(separatedBy: "confirmation code: ").dropFirst().first ?? "").prefix { !$0.isNewline }) : (try? String(contentsOf: folder(nodes[i]).appendingPathComponent("code"), encoding: .utf8)) ?? ""
                return !code.isEmpty
            }
            try tell(0, ["approve": code])
        }
        try tell(0, pair ? ["standby": nodes[1].name] : ["voters": nodes.dropFirst().map(\.name)])
        func whole(_ i: Int) -> Bool {
            if pair { return copied(from: i) }
            guard let file = files(nodes[i], "status.json"), let at = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date, Date().timeIntervalSince(at) < 15 else { return false }
            let s = json(file)
            return s?["replicated"] as? Bool == true && s?["leads"] as? Bool == true && (s?["ready"] as? [String])?.count == 3
        }
        func leader() -> Int? { nodes.indices.filter { nodes[$0].process?.isRunning == true }.max { (acknowledged(nodes[$0]).last?.epoch ?? 0) < (acknowledged(nodes[$1]).last?.epoch ?? 0) } }
        try wait(pair ? "the standby's copy" : "three voters", 90) { whole(0) }
        if withWitness { try measureWitness() }
        for n in nodes where n.name != "witness" { try Data().write(to: folder(n).appendingPathComponent("writes")) }
        try wait("the first writes", 30) { leader().map { !acknowledged(nodes[$0]).isEmpty } == true }

        try startClients()
        var times: [Double] = [], waits: [String: [Double]] = [:], behind: [Int] = []
        for round in 1...kills {
            usleep(UInt32.random(in: 500_000...2_500_000))
            let old = leader()!
            var at = Date()
            kill(old)
            if pair {
                usleep(UInt32.random(in: 1_000_000...6_000_000)) // The owner notices, and nothing took over by itself.
                XCTAssertNil(records(1 - old, "kernel.sqlite"), "a pair never promotes itself")
                at = Date() // From here on it is the owner's promotion that is measured.
                try tell(1 - old, ["promote": true])
            }
            let last = acknowledged(nodes[old]).last!
            var next = old
            try wait("a new coordinator in round \(round)", 60) {
                guard let i = nodes.indices.first(where: { $0 != old && (acknowledged(nodes[$0]).last?.epoch ?? 0) > last.epoch }) else { return false }
                next = i
                return true
            }
            let first = acknowledged(nodes[next]).first { $0.epoch > last.epoch }!
            times.append(Double(first.at) / 1_000 - at.timeIntervalSince1970)
            // A pair goes on from the last change that reached the standby; what came after it is kept for review.
            if pair { behind.append(max(0, last.number + 1 - first.number)); XCTAssertEqual(first.epoch, last.epoch + 1) } else { XCTAssertGreaterThan(first.number, last.number, "an acknowledged write is lost") }
            print("LAB round \(round): \(nodes[old].name) killed after write \(last.number); \(nodes[next].name) wrote \(first.number) in epoch \(first.epoch) after \(String(format: "%.1f", times.last!)) s")
            for kind in kinds {
                var again: Double?
                try wait("the \(kind) client in round \(round)", 90) { again = served(kind, by: nodes[next].name, since: at.timeIntervalSince1970); return again != nil }
                waits[kind, default: []].append(again! - at.timeIntervalSince1970)
            }
            if !kinds.isEmpty { print("LAB round \(round) clients: " + kinds.map { "\($0) \(String(format: "%.1f", waits[$0]!.last!)) s" }.joined(separator: ", ")) }
            try start(old)
            try wait("all of them again in round \(round)", 90) { whole(next) }
        }
        // Over the whole run: each number was given once, and a later epoch only has later ones.
        let all = nodes.flatMap(acknowledged).sorted { $0.number < $1.number }
        if !pair {
            XCTAssertEqual(Set(all.map(\.number)).count, all.count, "a number was acknowledged twice")
            XCTAssertEqual(all.map(\.epoch), all.map(\.epoch).sorted(), "an old epoch wrote after a new one")
        }
        let sorted = times.sorted(), p95 = sorted[min(sorted.count - 1, Int((Double(sorted.count) * 0.95).rounded(.up)) - 1)]
        if pair { print("LAB pair: at most \(behind.max()!) of the last writes hadn't reached the standby, in \(behind.filter { $0 > 0 }.count) of \(kills) rounds") }
        print("LAB \(pair ? "a pair, promoted by hand" : withWitness ? "two hosts and a witness" : "three hosts"): \(kills) kills, \(all.count) acknowledged writes, median \(String(format: "%.1f", sorted[sorted.count / 2])) s, p95 \(String(format: "%.1f", p95)) s, longest \(String(format: "%.1f", sorted.last!)) s")
        XCTAssertLessThan(p95, 30)
        for kind in kinds {
            let all = waits[kind]!.sorted()
            print("LAB client \(kind): served again after a median of \(String(format: "%.1f", all[all.count / 2])) s and at most \(String(format: "%.1f", all.last!)) s in \(all.count) rounds")
            XCTAssertLessThan(all.last!, 60, kind)
        }
    }
}
