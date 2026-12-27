import CantripCluster
import XCTest
@testable import Cantrip

/// Three devices, each a signed Cantrip.app in a process and home of its own, upgraded for real: the build goes
/// over the cluster's routes, is swapped in by the app's own staged update, and a bad one is put back by the
/// guard. Only how long each trial lasts is shorter (`UpgradeHost`).
@MainActor
final class ClusterUpgradeRolloutXCTests: XCTestCase {
    final class Device {
        let name: String, home: URL, port: Int, token = UUID().uuidString, defaults = "cantrip-upgrade-\(UUID().uuidString)"
        var app: URL { home.appendingPathComponent("install/Cantrip.app") }
        init(_ name: String, in dir: URL, port: Int) { (self.name, home, self.port) = (name, dir.appendingPathComponent(name), port) }
        var installed: String { PendingUpdate.buildIdentity(of: app) ?? "" }
        var launches: [String] { ((try? String(contentsOf: home.appendingPathComponent("launches"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func exists(_ file: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(file).path) }
    }

    struct Failed: Error { var what: String }
    nonisolated(unsafe) static var dir: URL!
    nonisolated(unsafe) static var program: URL!
    nonisolated(unsafe) static var devices: [Device] = []
    nonisolated(unsafe) static var made = 0
    var a: Device { Self.devices[0] }
    var b: Device { Self.devices[1] }
    var c: Device { Self.devices[2] }

    // MARK: Builds

    static func run(_ tool: String, _ arguments: [String]) throws {
        let r = try ProcessRunner.run(tool, arguments, errorOutput: .merge, timeout: 60)
        guard r.succeeded else { throw Failed(what: "\(tool): \(r.text)") }
    }

    /// The next version, signed, with the stamp and build record `make app` leaves.
    static func make(_ app: URL, home: URL, behaviour: String = "") throws -> String {
        made += 1
        let id = "v9.0.0-\(made)-g0a1b2c\(made)", fm = FileManager.default, contents = app.appendingPathComponent("Contents")
        for f in ["MacOS", "Resources"] { try fm.createDirectory(at: contents.appendingPathComponent(f), withIntermediateDirectories: true) }
        try fm.copyItem(at: program, to: contents.appendingPathComponent("MacOS/Cantrip"))
        let info: NSDictionary = ["CFBundleIdentifier": "com.example.cantrip-upgrade", "CFBundleExecutable": "Cantrip", "CFBundlePackageType": "APPL",
                                  "CantripBuildIdentity": id, "CantripBuildDate": "2026-01-01T00:00:\(String(format: "%02d", made))Z"]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        try Data(behaviour.utf8).write(to: contents.appendingPathComponent("Resources/behaviour"))
        try Data(#"{"schema":1,"passed":true,"source":{"sha256":"\#(id)"}}"#.utf8).write(to: app.appendingPathComponent(VerificationStamp.resourcePath))
        try run("/usr/bin/codesign", ["-s", "-", "--force", app.path])
        let records = home.appendingPathComponent(".cache/Cantrip/verify-gate/builds"), binary = try XCTUnwrap(VerificationStamp.sha256(of: contents.appendingPathComponent("MacOS/Cantrip")))
        try fm.createDirectory(at: records, withIntermediateDirectories: true)
        try Data(#"{"source_sha256":"\#(id)"}"#.utf8).write(to: records.appendingPathComponent("\(binary).json"))
        return id
    }

    /// A new build staged beside the coordinator's app, as `make app` does while Cantrip runs.
    func stage(_ behaviour: String = "") throws -> String {
        let made = Self.dir.appendingPathComponent("made/Cantrip.app")
        defer { try? FileManager.default.removeItem(at: made) }
        let id = try Self.make(made, home: a.home, behaviour: behaviour)
        try FileManager.default.moveItem(at: made, to: PendingUpdate.pendingURL(for: a.app))
        return id
    }

    // MARK: The cluster

    static func start() throws {
        dir = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil))).appendingPathComponent("upgrade-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("made"), withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("host.c"), sdk = try ProcessRunner.run("/usr/bin/xcrun", ["--show-sdk-platform-path"], errorOutput: .merge, timeout: 20).text.trimmingCharacters(in: .whitespacesAndNewlines)
        program = dir.appendingPathComponent("host")
        try Data(##"""
        #include <dlfcn.h>
        #include <stdio.h>
        #include <stdlib.h>
        int main(void) {
            void *code = dlopen(getenv("CANTRIP_UPGRADE_CODE"), RTLD_NOW);
            void (*run)(void) = code ? (void (*)(void))dlsym(code, "cantrip_upgrade_host") : 0;
            if (!run) { fprintf(stderr, "%s\n", dlerror()); return 7; }
            run();
            return 0;
        }
        """##.utf8).write(to: source)
        try run("/usr/bin/xcrun", ["clang", "-o", program.path, source.path, "-Wl,-rpath,\(sdk)/Developer/Library/Frameworks", "-Wl,-rpath,\(sdk)/Developer/usr/lib"])
        let port = Int.random(in: 22_000...43_000)
        devices = ["desk-a", "desk-b", "desk-c"].enumerated().map { Device($1, in: dir, port: port + $0) }
        let first = dir.appendingPathComponent("made/Cantrip.app")
        _ = try make(first, home: devices[0].home)
        for d in devices {
            let install = d.app.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: install.appendingPathComponent(".git"), withIntermediateDirectories: true)
            try Data().write(to: install.appendingPathComponent("Makefile"))
            try FileManager.default.copyItem(at: first, to: d.app)
            try launch(d)
        }
        try FileManager.default.removeItem(at: first)
    }

    static func launch(_ d: Device) throws {
        let p = Process()
        p.executableURL = d.app.appendingPathComponent("Contents/MacOS/Cantrip")
        p.arguments = ["--headless"]
        p.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") && !$0.key.hasPrefix("CANTRIP_") }.merging([
            "HOME": d.home.path, "CFFIXED_USER_HOME": d.home.path, "CANTRIP_UPGRADE_HOME": d.home.path, "CANTRIP_UPGRADE_NAME": d.name, "CANTRIP_UPGRADE_PORT": "\(d.port)",
            "CANTRIP_UPGRADE_TOKEN": d.token, "CANTRIP_UPGRADE_DEFAULTS": d.defaults, "CANTRIP_UPGRADE_BREAK": ProcessInfo.processInfo.environment["CANTRIP_UPGRADE_BREAK"] ?? "", "CANTRIP_UPGRADE_CODE": try XCTUnwrap(Bundle(for: Self.self).executablePath)]) { $1 }
        let log = d.home.appendingPathComponent("out.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let out = try FileHandle(forWritingTo: log)
        (p.standardOutput, p.standardError) = (out, out)
        try p.run()
    }

    func ask(_ d: Device, _ what: [String: Any]) async throws -> [String: Any] {
        let answer = d.home.appendingPathComponent("answer")
        try? FileManager.default.removeItem(at: answer)
        try JSONSerialization.data(withJSONObject: what).write(to: d.home.appendingPathComponent("ask"), options: .atomic)
        try await wait("\(d.name) to answer \(what.keys)", seconds: 20) { FileManager.default.fileExists(atPath: answer.path) }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: answer)) as? [String: Any])
        if let error = json["error"] as? String { throw Failed(what: error) }
        return json
    }

    func kernel<T>(_ body: (ClusterKernel) throws -> T) throws -> T {
        let path = a.home.appendingPathComponent("Library/Application Support/Cantrip/cluster/kernel.sqlite").path
        guard ClusterKernel.exists(path) else { throw Failed(what: "no kernel") }
        return try body(ClusterKernel(path: path))
    }

    var upgrade: ClusterUpgrade? { try? kernel { $0.upgrade() } }
    func id(_ d: Device) throws -> String { try kernel { k in try XCTUnwrap(k.devices().first { $0.name == d.name || ($0.id == k.coordinatorId && d.name == "desk-a") }?.id) } }
    func step(_ d: Device) -> UpgradeDevice? { (try? id(d)).flatMap { upgrade?.devices[$0] } }

    override func setUp() async throws {
        guard Self.devices.isEmpty else { return }
        try Self.start()
        for d in Self.devices { try await wait("\(d.name) to serve", seconds: 40) { await self.get(d) == 200 } }
        for d in [b, c] {
            let code = try await ask(d, ["join": "http://127.0.0.1:\(a.port)"])["code"] as? String ?? ""
            let request = try kernel { try XCTUnwrap($0.pendingRequests(now: ClusterSettings.now()).first?.id) }
            _ = try await ask(a, ["settings": ["action": "cluster.approve.\(request)", "approval": ["code": code]]])
            let state = try await ask(d, ["poll": true])["state"] as? String
            XCTAssertEqual(state, "admitted")
        }
        try await ready()
    }

    /// Every device answers and says which build it runs.
    func ready() async throws {
        try await wait("three devices") { (try? self.kernel { k in k.devices().filter { $0.state == .ready && !UpgradeKeeper.probe($0).build.isEmpty }.count }) == 3 }
    }

    override func tearDown() async throws {
        guard let run = testRun, run.totalFailureCount > 0 else { return }
        for d in Self.devices {
            let log = d.home.appendingPathComponent("Library/Logs/Cantrip.log")
            print("DEVICE \(d.name) \(d.installed) \(d.launches):", (try? String(contentsOf: log, encoding: .utf8))?.suffix(3_000) ?? "", (try? String(contentsOf: d.home.appendingPathComponent("out.log"), encoding: .utf8))?.suffix(1_500) ?? "")
        }
        print("UPGRADE:", upgrade as Any)
    }

    override class func tearDown() {
        for d in devices {
            // Every process that runs from this device's folder: the host, and a guard if one is left.
            // By the folder's own name: a process may show /var for /private/var.
            _ = try? ProcessRunner.run("/usr/bin/pkill", ["-KILL", "-f", "\(d.home.deletingLastPathComponent().lastPathComponent)/\(d.name)/"], errorOutput: .merge, timeout: 5)
            UserDefaults.standard.removePersistentDomain(forName: d.defaults)
            try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(d.defaults).plist")
        }
        let left = (try? ProcessRunner.run("/usr/bin/pgrep", ["-f", "\(dir?.lastPathComponent ?? "-")/desk-"], errorOutput: .merge, timeout: 5).text) ?? ""
        XCTAssertEqual(left, "", "hosts were left running")
        devices = []
        if let dir { try? FileManager.default.removeItem(at: dir) }
        super.tearDown()
    }

    func wait(_ what: String, seconds: Double = 60, _ done: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(50)) // check:allow-timer: polls the state under test
        }
        XCTFail("timed out waiting for \(what)")
        throw Failed(what: what)
    }

    /// The status of a signed-in client's request; nil when nothing answers.
    nonisolated func get(_ d: Device) async -> Int? {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(d.port)/api/v1/sessions")!, timeoutInterval: 5)
        r.setValue("Bearer \(d.token)", forHTTPHeaderField: "authorization")
        return (try? await URLSession.shared.data(for: r)).flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
    }

    func begin(_ build: String) async throws {
        _ = try await ask(a, ["settings": ["action": "cluster.upgrade"]])
        XCTAssertEqual(upgrade?.build.id, build)
    }

    /// The owner's tap on a paired phone; the same tap without its key starts nothing.
    func beginFromAPhone(_ build: String) async throws {
        let phone = TestCluster.Phone()
        _ = try await ask(a, ["remote": true, "settings": ["action": "cluster.enroll", "approver": ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey]]])
        _ = try await ask(a, ["settings": ["action": "cluster.trust.\(phone.id)"]])
        let page = try await ask(a, ["remote": true, "page": true])
        let field = try XCTUnwrap(TestCluster.fields(page)["cluster.upgrade"]), signed = try XCTUnwrap(field["signed"] as? [String: Any])
        for approval in [nil, try TestCluster.approval(signed, by: TestCluster.Phone())] {
            var tap: [String: Any] = ["action": "cluster.upgrade"]
            tap["approval"] = approval
            do {
                _ = try await ask(a, ["remote": true, "settings": tap])
                XCTFail("started without an owner")
            } catch is Failed {}
            XCTAssertNotEqual(upgrade?.build.id, build)
        }
        _ = try await ask(a, ["remote": true, "settings": ["action": "cluster.upgrade", "approval": try TestCluster.approval(signed, by: phone)]])
        XCTAssertEqual(upgrade?.build.id, build)
    }

    func hold(_ d: Device, _ on: Bool) throws {
        let store = DeployHoldStore(url: d.home.appendingPathComponent(".cache/Cantrip/deploy-holds.json"))
        try store.save(on ? [DeployHoldRecord(title: "Example measurement")] : [])
    }

    func turn(_ d: Device, _ name: String) async throws -> String {
        let id = try await ask(d, ["turn": name])["id"] as? String ?? ""
        try await wait("the turn on \(d.name)") { d.exists("turn-\(name)-began") }
        return id
    }
    func release(_ d: Device, _ name: String) throws { try Data().write(to: d.home.appendingPathComponent("turn-\(name)-release")) }

    // MARK: Tests, in this order

    /// Done when 1: nothing restarts under a turn, every turn is kept, and a client of the coordinator is cut off only for its restart.
    func testAUpgradesEveryDeviceUnderLongTurnsAndLosesNone() async throws {
        let old = a.installed
        var tabs: [String: String] = [:]
        for d in Self.devices { tabs[d.name] = try await turn(d, "long") }
        let build = try stage()
        final class Seen: @unchecked Sendable { var down = 0.0, longest = 0.0, other: [Int] = [], stop = false }
        let seen = Seen(), a = a
        let client = Task.detached {
            var since: Date?
            while !seen.stop {
                let status = await self.get(a)
                if status == nil { since = since ?? Date() } else {
                    if let s = since { let gap = Date().timeIntervalSince(s); seen.down += gap; seen.longest = max(seen.longest, gap); since = nil }
                    if status != 200 { seen.other.append(status!) }
                }
                try? await Task.sleep(for: .milliseconds(20)) // check:allow-timer: a client that asks all the time
            }
        }
        try await begin(build)
        for (d, before) in [(b, [b, c, a]), (c, [c, a]), (a, [a])] {
            // It has the build and waits, for as long as the turn runs.
            try await wait("\(d.name) to wait for its turn") { self.step(d)?.step == .installing && (d.name == "desk-a" || self.step(d)?.detail.isEmpty == false) }
            try await Task.sleep(for: .seconds(3)) // check:allow-timer: a restart under the turn would show in this time
            for other in before {
                XCTAssertEqual(other.installed, old, "\(other.name) was replaced before its turn ended")
                XCTAssertEqual(other.launches.count, 1)
            }
            XCTAssertFalse(d.exists("turn-long-ended"))
            try release(d, "long")
            try await wait("\(d.name) to be done", seconds: 90) { self.step(d)?.step == .done }
            XCTAssertEqual(d.installed, build)
        }
        try await wait("the rollout to end") { self.upgrade?.state == .done }
        seen.stop = true
        await client.value
        for d in Self.devices {
            XCTAssertTrue(d.exists("turn-long-ended"))
            XCTAssertFalse(d.exists("turn-cancelled"))
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(d.port)/api/v1/sessions/\(tabs[d.name]!)")!)
            r.setValue("Bearer \(d.token)", forHTTPHeaderField: "authorization")
            let text = String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
            XCTAssertTrue(text.contains("Finished long."), "\(d.name) lost its turn: \(text.prefix(400))")
        }
        print(String(format: "UPGRADE: 3 devices, 3 turns kept; client cut off %.2f s in total, %.2f s at the longest", seen.down, seen.longest))
        XCTAssertGreaterThan(seen.down, 0, "the coordinator never restarted")
        XCTAssertLessThan(seen.down, 60)
        XCTAssertEqual(seen.other, [])
        try await ready()
        try await wait("the builds before to be deleted") { Self.devices.allSatisfy { !FileManager.default.fileExists(atPath: PendingUpdate.previousURL(for: $0.app).path) } }
    }

    /// Done when 3.
    func testBSkipsAHeldDeviceAndFinishesWhenTheHoldLifts() async throws {
        try hold(c, true)
        let old = c.installed, launches = c.launches.count, build = try stage()
        try await beginFromAPhone(build)
        try await wait("the others", seconds: 120) { self.step(self.b)?.step == .done && self.step(self.a)?.step == .done }
        XCTAssertEqual(step(c)?.step, .held)
        XCTAssertEqual(upgrade?.state, .running)
        XCTAssertEqual(c.installed, old)
        XCTAssertEqual(c.launches.count, launches)
        let page = String(decoding: try JSONSerialization.data(withJSONObject: try await ask(a, ["page": true])), as: UTF8.self)
        XCTAssertTrue(page.contains("Skipped while it is held") && page.contains("Example measurement"), page)
        try hold(c, false)
        try await wait("the held device") { self.upgrade?.state == .done }
        XCTAssertEqual(c.installed, build)
        try await ready()
    }

    // Done when 2: a build that ends at once, one that never reports, and one that loses a capability.
    func testCABuildThatEndsAtOnceStopsAtTheFirstDeviceWhichGoesBack() async throws { try await bad("crash", "The new build ended") }
    func testDABuildThatNeverReportsStopsAtTheFirstDeviceWhichGoesBack() async throws { try await bad("hang", "The new build didn't start") }
    func testEABuildThatLosesACapabilityStopsAtTheFirstDeviceWhichGoesBack() async throws { try await bad("loses", "It lost xcode") }

    /// Stopped while a device waits for its turn to end: the build never goes in there.
    func testFStoppingItCallsOffARestartThatWaits() async throws {
        _ = try await turn(b, "stopped")
        _ = try await turn(c, "stopped")
        let old = Self.devices.map(\.installed), launches = Self.devices.map(\.launches.count)
        let build = try stage()
        try await begin(build)
        try await wait("a device to have it staged") { [self.b, self.c].contains { PendingUpdate.stagedBuild(for: $0.app) != nil } }
        _ = try await ask(a, ["settings": ["action": "cluster.upgradeAbort"]])
        try await wait("it to be taken away") { [self.b, self.c].allSatisfy { PendingUpdate.stagedBuild(for: $0.app) == nil } }
        for d in [b, c] { try release(d, "stopped") }
        try await wait("the turns to end") { [self.b, self.c].allSatisfy { $0.exists("turn-stopped-ended") } }
        try await Task.sleep(for: .seconds(3)) // check:allow-timer: a restart would show in this time
        XCTAssertEqual(Self.devices.map(\.installed), old)
        XCTAssertEqual(Self.devices.map(\.launches.count), launches)
        try await offeredAgain(build)
        try await ready()
    }

    /// Stopped while the coordinator, the last one, waits for its own turn to end.
    func testGStoppingItAtTheCoordinatorLeavesItsUpdateAsItWas() async throws {
        _ = try await turn(a, "last")
        let old = a.installed, launches = a.launches.count, build = try stage()
        try await begin(build)
        try await wait("the coordinator to have it staged") { self.step(self.a)?.step == .installing && PendingUpdate.stagedBuild(for: self.a.app) != nil }
        _ = try await ask(a, ["settings": ["action": "cluster.upgradeAbort"]])
        try await offeredAgain(build)
        try release(a, "last")
        try await wait("the turn to end") { self.a.exists("turn-last-ended") }
        try await Task.sleep(for: .seconds(3)) // check:allow-timer: a restart would show in this time
        XCTAssertEqual(a.installed, old)
        XCTAssertEqual(a.launches.count, launches)
        try await ready()
    }

    /// The coordinator got a newer build while the rollout was open: when it ends, the older one isn't staged there again.
    func testHARolloutThatEndsLeavesNoOlderBuildStagedOnADeviceThatMovedOn() async throws {
        for d in [b, c] { try hold(d, true) }
        let build = try stage(), pending = PendingUpdate.pendingURL(for: a.app)
        try await begin(build)
        try await wait("the rollout to keep the build") { !self.packages().isEmpty && !FileManager.default.fileExists(atPath: pending.path) && self.step(self.b)?.step == .held && self.step(self.c)?.step == .held }
        let newer = try stage()
        try Self.run("/usr/bin/pkill", ["-KILL", "-f", "\(Self.dir.lastPathComponent)/\(a.name)/"])
        try Self.launch(a)
        try await wait("the coordinator to run the newer build") { self.a.launches.last?.hasSuffix(newer) == true }
        try await wait("it to serve") { await self.get(self.a) == 200 }
        XCTAssertEqual(a.installed, newer)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        for d in [b, c] { try hold(d, false) }
        try await wait("the rollout to end", seconds: 120) { self.upgrade?.state == .done }
        XCTAssertEqual(step(a)?.step, .separate)
        XCTAssertEqual([b.installed, c.installed], [build, build])
        try await wait("the rollout's files to be cleared") { self.packages().isEmpty }
        XCTAssertNil(PendingUpdate.buildIdentity(of: pending), "a build older than the running one is staged")
        XCTAssertEqual(a.installed, newer)
        try await ready()
    }

    /// The update the owner had staged is back beside the coordinator's app, and nothing else of the rollout is left.
    func offeredAgain(_ build: String) async throws {
        try await wait("the rollout's files to be cleared") { self.packages().isEmpty }
        XCTAssertEqual(PendingUpdate.stagedBuild(for: a.app)?.identity, build)
        if [b, c].contains(where: { $0.installed != build }) {
            let page = try await ask(a, ["remote": true, "page": true])
            XCTAssertNotNil(TestCluster.fields(page)["cluster.upgrade"], "it can't be started again")
        }
        try FileManager.default.removeItem(at: PendingUpdate.pendingURL(for: a.app))
    }

    func packages() -> [String] {
        let folder = a.home.appendingPathComponent("Library/Application Support/Cantrip/cluster/upgrade").path
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix("build-") }
    }

    func bad(_ behaviour: String, _ why: String) async throws {
        let old = Self.devices.map(\.installed), launches = Self.devices.map(\.launches.count), build = try stage(behaviour)
        try await begin(build)
        try await wait("the rollout to stop") { self.upgrade?.state == .paused && self.upgrade?.active == nil }
        // Which of the two goes first depends on who reported last; it is never the coordinator, and only one.
        let first = try XCTUnwrap([b, c].first { step($0)?.step == .failed }), index = first === b ? 1 : 2
        XCTAssertTrue(step(first)?.detail.contains(why) == true, step(first)?.detail ?? "")
        try await wait("the build before") { await self.get(first) == 200 }
        XCTAssertEqual(Self.devices.map(\.installed), old)
        XCTAssertTrue(first.launches.contains { $0.hasSuffix(build) }, "the bad build never ran, so nothing was proven")
        XCTAssertTrue(first.launches.last?.hasSuffix(old[index]) == true)
        for (i, d) in Self.devices.enumerated() where d !== first {
            XCTAssertEqual(d.launches.count, launches[i], "\(d.name) was touched")
            XCTAssertNotEqual(step(d)?.step, .done)
        }
        print("UPGRADE: \(behaviour): \(first.name) went back to \(old[index]) (\(step(first)?.detail ?? ""))")
        _ = try await ask(a, ["settings": ["action": "cluster.upgradeAbort"]])
        try await wait("the rollout's files to be cleared") { self.packages().isEmpty }
        XCTAssertNil(PendingUpdate.stagedBuild(for: a.app), "a build that failed would go in here at the next launch")
        try await ready()
    }
}
