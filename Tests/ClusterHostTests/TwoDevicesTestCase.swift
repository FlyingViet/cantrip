import CantripCluster
import XCTest
@testable import Cantrip

/// Two devices, each a process with its own home, server and tabs, joined into a throwaway cluster
/// over the real routes.
@MainActor
class TwoDevicesTestCase: XCTestCase {
    /// One cluster for all of these tests: each uses tabs of its own.
    @MainActor
    final class Cluster {
        let dir = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil))).appendingPathComponent("two-devices-\(UUID().uuidString)")
        let device: TestDevice
        private(set) var second = Process()
        private let address: (port: Int, coordinator: String)
        let defaults = "cantrip-two-devices-\(UUID().uuidString)"
        private let restore: () -> Void

        init() throws {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("b"), withIntermediateDirectories: true)
            let s = AppSettings.shared
            let before = (s.copilotPath, s.claudePath, s.codexPath, s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork, s.claudeWorkdir, s.memoryPath)
            let hooks = (ClusterSettings.signins, ClusterSettings.probe, ClusterSettings.confirmOwner, ClusterSettings.checkBackend, TabMoves.shared.fleet, TabMoves.shared.leases)
            restore = {
                (s.copilotPath, s.claudePath, s.codexPath, s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork, s.claudeWorkdir, s.memoryPath) = before
                (ClusterSettings.signins, ClusterSettings.probe, ClusterSettings.confirmOwner, ClusterSettings.checkBackend, TabMoves.shared.fleet, TabMoves.shared.leases) = hooks
            }
            ClusterHost.shared.eraseForTests()
            ClusterSettings.confirmOwner = { _ in true }
            ClusterSettings.checkBackend = { _ in }
            ClusterRelay.shared.waitSeconds = 1.5
            TabMoves.shared.leases = { [] }
            TabMoves.shared.fleet = { FleetConfigFile(workers: [TwoDevicesTestCase.worker]) }
            let port = Int.random(in: 22_000...43_000)
            setenv("CANTRIP_STORE_ADDRESS", "127.0.0.1:\(port + 3)", 1)
            device = try TestDevice(folder: dir.appendingPathComponent("a"), name: "desk-a", port: port, token: UUID().uuidString) { nil }
            ClusterSettings.start()
            address = (port + 1, "http://127.0.0.1:\(port)")
            try start()
        }

        /// Power off, not a quit: nothing on it gets to say goodbye.
        func kill() {
            Darwin.kill(second.processIdentifier, SIGKILL)
            second.waitUntilExit()
            // Its store is a program of its own, and would outlive it.
            let all = FileManager.default.enumerator(at: dir.appendingPathComponent("b"), includingPropertiesForKeys: nil)
            while let url = all?.nextObject() as? URL {
                guard url.lastPathComponent == "running.json", let pid = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["pid"] as? Int32, pid > 1 else { continue }
                Darwin.kill(pid, SIGKILL)
            }
        }

        /// Asleep: nothing on it runs, and nothing on it knows.
        func sleep() { Darwin.kill(second.processIdentifier, SIGSTOP) }
        func wake() { limit(nil); Darwin.kill(second.processIdentifier, SIGCONT) }

        /// How many steps the scripted task may do on a device before the test interrupts it; nil: all of them.
        func limit(_ steps: Int?, on device: String = "b") {
            let file = dir.appendingPathComponent("\(device)/limit")
            if let steps { try? "\(steps)".write(to: file, atomically: true, encoding: .utf8) } else { try? FileManager.default.removeItem(at: file) }
        }

        /// A test that stopped halfway leaves nothing behind for the next one.
        func revive() throws {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("b/lose"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("b/benchmark"))
            limit(nil, on: "a"); limit(nil)
            if second.isRunning { wake() } else { try start() }
        }

        /// Also starts it again after `kill`, with the same home.
        func start() throws {
            let there = dir.appendingPathComponent("b").path, (port, coordinator) = address
            limit(nil)
            if second.processIdentifier != 0 { second = Process() }
            second.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            second.arguments = ["xctest", "-XCTest", "ClusterHostTests.ClusterSecondDevice", Bundle(for: TwoDevicesTestCase.self).bundlePath]
            second.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") }
                .merging(["HOME": there, "CFFIXED_USER_HOME": there, "CANTRIP_TWO_DEVICES_FOLDER": there,
                          "CANTRIP_TWO_DEVICES_PORT": "\(port)", "CANTRIP_TWO_DEVICES_DEFAULTS": defaults, "CANTRIP_TWO_DEVICES_COORDINATOR": coordinator, "CANTRIP_XCTEST_HOME_NAME": "b", "CANTRIP_STORE_ADDRESS": "127.0.0.1:\(port + 1)"]) { $1 }
            let log = dir.appendingPathComponent("b.log")
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
            let out = try FileHandle(forWritingTo: log)
            try out.seekToEnd()
            (second.standardOutput, second.standardError) = (out, out)
            try second.run()
        }

        private var looks = 0

        /// What both processes are doing right now, for a wait that gave up: where the second one's threads are, what it
        /// logged, its connections, and what else the Mac is busy with. The first few only: each takes seconds.
        func look() -> String {
            looks += 1
            guard looks <= 4 else { return "" }
            func run(_ tool: String, _ arguments: [String]) -> String {
                let p = Process(), file = dir.appendingPathComponent("look-\(UUID().uuidString)")
                FileManager.default.createFile(atPath: file.path, contents: nil)
                guard let out = try? FileHandle(forWritingTo: file) else { return "" }
                (p.executableURL, p.arguments, p.standardOutput, p.standardError) = (URL(fileURLWithPath: tool), arguments, out, out)
                guard (try? p.run()) != nil else { return "\(tool) didn't start" }
                let end = Date().addingTimeInterval(20)
                while p.isRunning, Date() < end { usleep(50_000) }
                if p.isRunning { p.terminate() }
                return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            }
            let pid = "\(second.processIdentifier)"
            let busy = run("/bin/ps", ["-Aro", "pid,pri,stat,pcpu,time,comm"]).split(separator: "\n").prefix(16).joined(separator: "\n")
            var text = "running \(second.isRunning), load \(run("/usr/sbin/sysctl", ["-n", "vm.loadavg", "hw.ncpu"]))\n\(busy)\n"
            text += run("/usr/sbin/lsof", ["-nP", "-a", "-p", pid, "-iTCP"]) + "\n"
            // The call tree, without the list of loaded libraries.
            let sample = dir.appendingPathComponent("sample.txt")
            _ = run("/usr/bin/sample", [pid, "1", "-mayDie", "-file", sample.path])
            text += (((try? String(contentsOf: sample, encoding: .utf8)) ?? "").components(separatedBy: "Binary Images:").first ?? "").prefix(60_000) + "\n"
            for home in ((try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("b"), includingPropertiesForKeys: nil)) ?? []).sorted(by: { $0.path < $1.path }) {
                guard let log = try? String(contentsOf: home.appendingPathComponent("Library/Logs/Cantrip.log"), encoding: .utf8) else { continue }
                let cluster = log.split(separator: "\n").filter { $0.contains("cluster-") }.suffix(60).joined(separator: "\n") // Requests crowd them out of the end.
                text += "\(home.lastPathComponent):\n\(cluster)\n…\n\(log.suffix(6_000))\n"
            }
            return text
        }

        func end() {
            try? Data().write(to: dir.appendingPathComponent("b/finish"))
            let end = Date().addingTimeInterval(8)
            while second.isRunning, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            if second.isRunning { second.terminate() }
            UserDefaults.standard.removePersistentDomain(forName: defaults)
            device.server.stop()
            ClusterRelay.shared.waitSeconds = 20
            ClusterHost.shared.eraseForTests()
            // A test may end with this process as a member: it would send the next class's joins to a device that is gone.
            ClusterSettings.member.stop()
            ClusterSettings.member.reload()
            restore()
            ClusterSettings.refresh()
            try? FileManager.default.removeItem(at: dir)
        }
    }

    static var shared: Cluster?
    var dir: URL { Self.shared!.dir }
    var device: TestDevice { Self.shared!.device }
    var there: URL { dir.appendingPathComponent("b") }
    var me: String { ClusterHost.shared.withKernel { $0.coordinatorId ?? "" } ?? "" }
    let other = "desk-b"

    override func setUp() async throws {
        if Self.shared == nil {
            Self.shared = try Cluster()
            try await wait("the second device's code") { FileManager.default.fileExists(atPath: self.there.appendingPathComponent("code").path) }
            let code = try String(contentsOf: there.appendingPathComponent("code"), encoding: .utf8)
            let action = try XCTUnwrap(TestCluster.fields(SettingsManifest.manifest(local: true)).keys.first { $0.hasPrefix("cluster.approve.") })
            _ = try await SettingsManifest.handle(["action": action, "approval": ["code": code]], local: true)
        } else { try Self.shared!.revive() }
        try await wait("the second device") {
            ClusterRelay.shared.isOnline(self.other) && ClusterHost.shared.withKernel { $0.placementView().contains { $0.id == self.other && $0.capabilities.contains(TabMoves.capability) } } == true
        }
    }

    override func tearDown() async throws {
        if let run = testRun, run.totalFailureCount > 0, Self.shared != nil { print("SECOND DEVICE:", (try? String(contentsOf: dir.appendingPathComponent("b.log"), encoding: .utf8))?.suffix(6_000) ?? "") }
    }

    override class func tearDown() {
        MainActor.assumeIsolated { shared?.end(); shared = nil }
        super.tearDown()
    }

    static let worker = try! JSONDecoder().decode(FleetWorkerConfig.self, from: Data(#"{"id":"desk-b","transport":"ssh","os":"macos","sshTarget":"desk-b","arch":"arm64","maxSlots":1,"capabilities":["swift"],"neverInterruptProcesses":["example-bench"]}"#.utf8))

    struct TimedOut: Error { var what: String }
    func wait(_ what: String, seconds: Double = 40, _ done: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(50)) // check:allow-timer: polls the state under test
        }
        print("WAITED IN VAIN for \(what):", Self.shared?.look() ?? "")
        XCTFail("timed out waiting for \(what): online \(ClusterRelay.shared.isOnline(other)), devices \(ClusterHost.shared.withKernel { $0.placementView().map { "\($0.id) \($0.capabilities)" } } ?? [])")
        throw TimedOut(what: what)
    }

    // MARK: A client

    func request(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any]) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port)/api/v1/\(path)")!, timeoutInterval: 60)
        r.httpMethod = method
        r.setValue("Bearer \(device.token)", forHTTPHeaderField: "authorization")
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "content-type") }
        let (data, response) = try await URLSession.shared.data(for: r)
        return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }
}
