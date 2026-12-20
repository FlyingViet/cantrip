import XCTest
@testable import Cantrip

/// The Upcoming list reads `ps` and launchd. Home's poll, the 15 s timer and `cantrip schedule`
/// ask for it on the main thread, so those reads must have a timeout and be made elsewhere.
final class UpcomingMachineReadsXCTests: XCTestCase {
    /// Stand-ins for `ps` and launchd that say where they ran and wait until they're let go.
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var _onMain: [Bool] = []
        private var _processReads = 0
        private var _macReads = 0
        var rows: [Int32: MachineJobs.ProcessRow]? = [41: Probe.row(41)]
        var jobs = [MacLaunchJobs.Job(label: "com.example.nightly", path: "/tmp/nightly.plist", calendar: [["Hour": 3]], interval: nil)]
        var state: MacLaunchJobs.State? = MacLaunchJobs.State(disabled: [], loaded: ["com.example.nightly"])
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        var blocks = false

        static func row(_ pid: Int32) -> MachineJobs.ProcessRow {
            MachineJobs.ProcessRow(pid: pid, ppid: 1, group: pid, uid: 501, state: "S", age: 60, cpu: 0, memory: 0,
                                   arguments: "/bin/sleep 600", name: "sleep")
        }

        var onMain: [Bool] { lock.withLock { _onMain } }
        var processReads: Int { lock.withLock { _processReads } }
        var macReads: Int { lock.withLock { _macReads } }

        private func ran(process: Bool) {
            lock.withLock {
                _onMain.append(Thread.isMainThread)
                if process { _processReads += 1 } else { _macReads += 1 }
            }
            guard blocks else { return }
            entered.signal()
            // Bounded, so a read made on the caller's thread fails the test instead of hanging it.
            _ = release.wait(timeout: .now() + 4)
        }

        var probes: UpcomingProbes {
            UpcomingProbes(processes: { [self] in ran(process: true); return lock.withLock { rows } },
                           macJobs: { [self] in ran(process: false); return lock.withLock { (jobs, state) } })
        }
    }

    @MainActor
    private func reads(_ probe: Probe) -> UpcomingMachineReads {
        let reads = UpcomingMachineReads()
        reads.probes = probe.probes
        return reads
    }

    /// The list's reads happen off the main thread; the work runs on it afterwards and finds them.
    @MainActor
    func testListReadsAreMadeOffTheMainThread() async {
        let probe = Probe()
        probe.blocks = true
        let reads = reads(probe)
        let done = expectation(description: "the work ran")
        var found: (rows: [Int32], jobs: [String], onMain: Bool)?
        let began = Date()
        reads.prepared(reads: [.processes, .macJobs], now: Date.init) {
            found = (reads.processes(now: Date()).keys.sorted(), reads.macJobs(now: Date()).jobs.map(\.label), Thread.isMainThread)
            done.fulfill()
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "prepared waited for the reads")
        XCTAssertNil(found, "the work ran before the reads were in")
        XCTAssertEqual(probe.entered.wait(timeout: .now() + 4), .success, "nothing was read")
        probe.release.signal()
        probe.release.signal()
        await fulfillment(of: [done], timeout: 8)

        XCTAssertEqual(probe.onMain, [false, false], "a read was made on the main thread")
        XCTAssertEqual(found?.rows, [41])
        XCTAssertEqual(found?.jobs, ["com.example.nightly"])
        XCTAssertEqual(found?.onMain, true)
        XCTAssertEqual(reads.inlineReads, 0)
        XCTAssertEqual(reads.backgroundReads, 2)

        // Recent enough: the next list runs at once and reads nothing.
        probe.blocks = false
        var ranAtOnce = false
        reads.prepared(reads: [.processes, .macJobs], now: Date.init) { ranAtOnce = true }
        XCTAssertTrue(ranAtOnce)
        XCTAssertEqual(probe.processReads + probe.macReads, 2)
    }

    /// Several clients poll the list: those arriving while a read is on its way share it.
    @MainActor
    func testPollsShareTheReadThatIsOnItsWay() async {
        let probe = Probe()
        probe.blocks = true
        let reads = reads(probe)
        let done = expectation(description: "every poll was answered")
        done.expectedFulfillmentCount = 3
        for _ in 0..<3 { reads.prepared(reads: [.processes, .macJobs], now: Date.init) { done.fulfill() } }
        XCTAssertEqual(probe.entered.wait(timeout: .now() + 4), .success)
        probe.release.signal()
        probe.release.signal()
        await fulfillment(of: [done], timeout: 8)
        XCTAssertEqual(probe.processReads, 1)
        XCTAssertEqual(probe.macReads, 1)
        XCTAssertEqual(reads.inlineReads, 0)
    }

    /// Each read is good for its own time: `ps` for 10 s, launchd for 30 s.
    @MainActor
    func testEachReadIsMadeAgainWhenItIsTooOld() async {
        let probe = Probe()
        let reads = reads(probe)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        func list() async {
            let done = expectation(description: "listed")
            reads.prepared(reads: [.processes, .macJobs], now: { clock }) { done.fulfill() }
            await fulfillment(of: [done], timeout: 8)
        }
        await list()
        XCTAssertEqual([probe.processReads, probe.macReads], [1, 1])
        clock += 9
        await list()
        XCTAssertEqual([probe.processReads, probe.macReads], [1, 1])
        clock += 2
        await list()
        XCTAssertEqual([probe.processReads, probe.macReads], [2, 1])
        clock += 20
        await list()
        XCTAssertEqual([probe.processReads, probe.macReads], [3, 2])
        XCTAssertEqual(reads.inlineReads, 0)
    }

    /// Stopping a process takes a `ps` made for it, however recent the last one: read off the
    /// main thread for the work, which then finds it without reading again.
    @MainActor
    func testAFreshReadIsMadeAgainForTheWorkThatNeedsIt() async {
        let probe = Probe()
        let reads = reads(probe)
        let listed = expectation(description: "listed")
        reads.prepared(reads: [.processes, .macJobs], now: Date.init) { listed.fulfill() }
        await fulfillment(of: [listed], timeout: 8)

        probe.rows = [41: Probe.row(41), 42: Probe.row(42)]
        let stopped = expectation(description: "the stop ran")
        var rows: [Int32] = []
        reads.prepared(reads: [], fresh: [.processes], now: Date.init) {
            rows = reads.processes(fresh: true, now: Date()).keys.sorted()
            stopped.fulfill()
        }
        XCTAssertTrue(rows.isEmpty, "the work ran before the fresh read")
        await fulfillment(of: [stopped], timeout: 8)
        XCTAssertEqual(rows, [41, 42], "the stop used the list's older read")
        XCTAssertEqual(probe.processReads, 2)
        XCTAssertEqual(probe.macReads, 1)
        XCTAssertEqual(reads.inlineReads, 0)
        XCTAssertEqual(probe.onMain, [false, false, false])

        // Outside prepared work a fresh read is still fresh: made here, with the probe's timeout.
        probe.rows = [43: Probe.row(43)]
        XCTAssertEqual(reads.processes(fresh: true, now: Date()).keys.sorted(), [43])
        XCTAssertEqual(reads.inlineReads, 1)

        // A paused or resumed job is read again by the next list.
        reads.forgetMacJobs()
        let again = expectation(description: "listed again")
        reads.prepared(reads: [.processes, .macJobs], now: Date.init) { again.fulfill() }
        await fulfillment(of: [again], timeout: 8)
        XCTAssertEqual(probe.macReads, 2)
        XCTAssertEqual(reads.inlineReads, 1)
    }

    /// The real route on a running server, with stand-ins for the two commands: Home's poll and a
    /// stop are answered from reads made off the main thread, never on it.
    @MainActor
    func testTheRouteAnswersFromReadsMadeOffTheMainThread() async throws {
        let probe = Probe()
        let upcoming = HomeUpcoming.shared
        let saved = upcoming.machine
        upcoming.machine = reads(probe)
        let homeWasOn = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        // The server holds its manager weakly.
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, sseBroker: RemoteSSEBroker())
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer {
            server.stop()
            upcoming.machine = saved
            AppSettings.shared.cantripHomeEnabled = homeWasOn
            _ = manager
        }
        for _ in 0..<250 where !server.isHTTPListenerReady { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(server.isHTTPListenerReady)

        func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            request.timeoutInterval = 10
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, json)
        }

        let list = try await call("GET", "/api/v1/home/upcoming")
        XCTAssertEqual(list.status, 200, "\(list.json)")
        let items = list.json["items"] as? [[String: Any]] ?? []
        let job = try XCTUnwrap(items.first { $0["id"] as? String == "mac:com.example.nightly" }, "the Mac's job isn't listed")
        XCTAssertEqual(job["state"] as? String, "scheduled")
        XCTAssertEqual([probe.processReads, probe.macReads], [1, 1])
        XCTAssertEqual(probe.onMain, [false, false], "the list read a command on the main thread")
        XCTAssertEqual(upcoming.machine.inlineReads, 0)

        // The poll that follows is answered from the same reads, and says nothing changed.
        let revision = try XCTUnwrap(list.json["revision"] as? String)
        let poll = try await call("GET", "/api/v1/home/upcoming?revision=\(revision)")
        XCTAssertEqual(poll.json["unchanged"] as? Bool, true)
        XCTAssertEqual([probe.processReads, probe.macReads], [1, 1])

        // Stopping a job reads `ps` again for it, off the main thread too.
        let stop = try await call("POST", "/api/v1/home/upcoming/cancel", body: ["id": "job:41:1"])
        XCTAssertEqual(stop.status, 404)
        XCTAssertEqual([probe.processReads, probe.macReads], [2, 1])
        XCTAssertEqual(probe.onMain, [false, false, false])
        XCTAssertEqual(upcoming.machine.inlineReads, 0)
    }

    /// A command that didn't answer leaves the last read in place, and isn't run again at once.
    @MainActor
    func testAReadThatFailsKeepsTheLastOne() {
        let probe = Probe()
        let reads = reads(probe)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        // Nothing says which jobs are paused yet: none are listed, rather than all as paused.
        probe.state = nil
        XCTAssertEqual(reads.macJobs(now: clock).jobs, [])
        probe.state = MacLaunchJobs.State(disabled: ["com.example.nightly"], loaded: [])
        clock += 31
        XCTAssertEqual(reads.macJobs(now: clock).state.disabled, ["com.example.nightly"])
        XCTAssertEqual(reads.processes(now: clock).keys.sorted(), [41])

        probe.rows = nil
        probe.state = nil
        clock += 31
        XCTAssertEqual(reads.processes(now: clock).keys.sorted(), [41])
        XCTAssertEqual(reads.macJobs(now: clock).jobs.map(\.label), ["com.example.nightly"])
        XCTAssertEqual(reads.macJobs(now: clock).state.disabled, ["com.example.nightly"])
        let made = [probe.processReads, probe.macReads]
        clock += 5
        _ = reads.processes(now: clock)
        _ = reads.macJobs(now: clock)
        XCTAssertEqual([probe.processReads, probe.macReads], made, "a failed read was retried before it was due")
    }

    /// The real readers against a command that never answers: given up on at the timeout. With
    /// the pipe read to its end first, as before, each of these took the command's 30 s.
    func testACommandThatNeverAnswersIsGivenUpOn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("upcoming-reads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let silent = folder.appendingPathComponent("never-answers").path
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(toFile: silent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: silent)

        let began = Date()
        XCTAssertNil(UpcomingProbes.readProcesses(executable: silent, timeout: 0.3))
        let stalled = MacLaunchJobs.launchctl(["list"], executable: silent, timeout: 0.3)
        XCTAssertEqual(stalled.status, -1)
        XCTAssertTrue(stalled.output.contains("didn't answer"), stalled.output)
        XCTAssertNil(MacLaunchJobs.readState(executable: silent, timeout: 0.3))
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
    }

    /// And against the real commands: this process is in `ps`, and a command's output and exit
    /// status come back as they did.
    func testTheRealCommandsStillAnswer() throws {
        let rows = try XCTUnwrap(UpcomingProbes.readProcesses())
        XCTAssertEqual(rows[getpid()]?.ppid, getppid())
        let echoed = MacLaunchJobs.launchctl(["  two words \n"], executable: "/bin/echo")
        XCTAssertEqual(echoed.status, 0)
        XCTAssertEqual(echoed.output, "two words")
        XCTAssertEqual(MacLaunchJobs.launchctl([], executable: "/usr/bin/false").status, 1)
        XCTAssertEqual(MacLaunchJobs.launchctl([], executable: "/nonexistent/launchctl").status, -1)
    }
}
