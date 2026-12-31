import XCTest
@testable import Cantrip

/// After a headless host exits unexpectedly, something must check that it came back. These tests
/// run the real `EngineRecovery` against a simulated launchd: nothing here talks to launchd or
/// SMAppService, and no process is started or stopped.
final class EngineRecoveryXCTests: XCTestCase {
    /// launchd and the engine, as far as recovery can see them.
    private final class FakeLaunchd {
        var clock: TimeInterval = 0
        var enginePID: Int32?
        /// The engine holds the host lock from this time on.
        var engineUpAt: TimeInterval?
        var lines: [String] = []
        var performed: [EngineRecovery.Action] = []

        /// KeepAlive respawns the engine this long after the exit (10 s is launchd's throttle).
        var respawnAfter: TimeInterval? = 10
        /// The executable no longer matches the agent's launch constraint: every spawn fails
        /// until the agent is registered again.
        var staleConstraint = false
        var registeringWorks = true
        var directLaunchWorks = true
        var enabled = true
        var sessionEnded = false
        var kickstarts = 0

        func tick() {
            if !staleConstraint, enginePID == nil, engineUpAt == nil, let respawnAfter { engineUpAt = respawnAfter }
            if let engineUpAt, clock >= engineUpAt, enginePID == nil { enginePID = 9001 }
        }

        /// What the window app did before the fix, every 10 s: launchd says "launch already in
        /// progress" (a success) and starts nothing.
        func kickstart() -> Bool {
            kickstarts += 1
            return true
        }

        func environment(repairs: [EngineRecovery.Action]) -> EngineRecovery.Environment {
            EngineRecovery.Environment(
                host: { [self] in
                    tick()
                    return enginePID.map { EngineRecovery.Host(pid: $0, mode: "engine") }
                },
                repairs: repairs,
                shouldRecover: { [self] in enabled },
                perform: { [self] action in
                    performed.append(action)
                    switch action {
                    case .reregister:
                        guard registeringWorks else { return "bootout: ok; unregister: ok; register: Operation not permitted" }
                        staleConstraint = false
                        engineUpAt = clock + 1
                        return "bootout: ok; unregister: ok; register: ok"
                    case .launchDirectly:
                        guard directLaunchWorks else { return "couldn't start it" }
                        engineUpAt = clock + 2
                        return "started pid 9001 from /Applications/Example.app"
                    default:
                        return "nothing to do"
                    }
                },
                now: { [self] in clock },
                sleep: { [self] in clock += $0 },
                log: { [self] in lines.append($0) },
                sessionEnded: { [self] in sessionEnded })
        }
    }

    private let exited = EngineRecovery.Host(pid: 4242, mode: "engine")
    private let engineRepairs: [EngineRecovery.Action] = [.reregister, .launchDirectly]

    // MARK: - The driver

    func testEngineThatLaunchdRespawnsIsConfirmedWithoutRepair() {
        let launchd = FakeLaunchd()
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))
        XCTAssertEqual(outcome.host, EngineRecovery.Host(pid: 9001, mode: "engine"))
        XCTAssertEqual(outcome.tried, [])
        XCTAssertEqual(launchd.lines, ["recovery: the background engine is running again as pid 9001, 10 s after pid 4242 exited"])
    }

    /// The incident: Cantrip.app was rebuilt in place while the engine ran, so launchd could not
    /// spawn the new executable under the old launch constraint, and nothing registered it again.
    func testEngineComesBackAfterTheBundleBinaryChanged() {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = true
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))

        XCTAssertEqual(outcome.host?.pid, 9001)
        XCTAssertEqual(outcome.tried, [.reregister])
        XCTAssertGreaterThanOrEqual(outcome.seconds, 30, "launchd gets its 30 s before the agent is touched")
        XCTAssertLessThanOrEqual(outcome.seconds, 30 + EngineRecovery.Policy.standard.repairSettles)
        XCTAssertEqual(launchd.lines, [
            "recovery: no host 30 s after pid 4242 exited; registering its login agent again",
            "recovery: registering its login agent again: bootout: ok; unregister: ok; register: ok",
            "recovery: the background engine is running again as pid 9001, 31 s after pid 4242 exited (after registering its login agent again)",
        ])
        print("EngineRecoveryXCTests incident replay:\n  " + launchd.lines.joined(separator: "\n  "))
    }

    /// Before the fix the watcher logged one line and left, and the window app kickstarted the
    /// agent every 10 s. launchd called each kickstart a success, so in 20 minutes nothing changed.
    func testKickstartsAloneNeverBringItBack() {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = true
        let environment = launchd.environment(repairs: [])
        while launchd.clock < 1200 {
            XCTAssertNil(environment.host())
            XCTAssertTrue(launchd.kickstart())
            launchd.clock += 10
        }
        XCTAssertEqual(launchd.kickstarts, 120)
        XCTAssertNil(launchd.enginePID)
    }

    func testStartsTheEngineDirectlyWhenRegisteringAgainDoesNotHelp() {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = true
        launchd.registeringWorks = false
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))
        XCTAssertEqual(outcome.host?.pid, 9001)
        XCTAssertEqual(outcome.tried, [.reregister, .launchDirectly])
        XCTAssertEqual(outcome.seconds, 52, accuracy: 0.01)
        XCTAssertEqual(launchd.lines.last,
                       "recovery: the background engine is running again as pid 9001, 52 s after pid 4242 exited (after starting it directly)")
    }

    func testSaysSoWhenNothingBringsItBack() {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = true
        launchd.registeringWorks = false
        launchd.directLaunchWorks = false
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))
        XCTAssertNil(outcome.host)
        XCTAssertEqual(outcome.tried, [.reregister, .launchDirectly])
        XCTAssertEqual(outcome.seconds, 70, accuracy: 0.01)
        XCTAssertEqual(launchd.lines.last,
                       "recovery: the background engine is still down 70 s after pid 4242 exited; tried registering its "
                       + "login agent again, then starting it directly. Open Cantrip to start it.")
    }

    func testAnEngineThatWasTurnedOffIsLeftStopped() {
        let launchd = FakeLaunchd()
        launchd.staleConstraint = true
        launchd.enabled = false
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))
        XCTAssertNil(outcome.host)
        XCTAssertEqual(launchd.performed, [])
        XCTAssertEqual(launchd.lines, ["recovery: the background engine is turned off; leaving it stopped"])
    }

    /// 2026-12-31: macOS restarted WindowServer, which ended the login session. The setting couldn't be
    /// read any more, and the log said the engine had been turned off.
    func testALostLoginSessionIsNamedAndNothingIsStartedOutsideIt() {
        let launchd = FakeLaunchd()
        launchd.respawnAfter = nil
        launchd.sessionEnded = true
        let outcome = EngineRecovery.run(exited: exited, environment: launchd.environment(repairs: engineRepairs))
        XCTAssertNil(outcome.host)
        XCTAssertEqual(launchd.performed, [])
        XCTAssertEqual(launchd.lines.count, 1)
        XCTAssertTrue(launchd.lines[0].hasPrefix("recovery: the login session ended, and the background engine with it; it starts at the next login."))

        let back = FakeLaunchd() // Logged in again at once: launchd starts it, whatever happened before.
        back.sessionEnded = true
        XCTAssertEqual(EngineRecovery.run(exited: exited, environment: back.environment(repairs: engineRepairs)).host?.pid, 9001)

        XCTAssertTrue(BackgroundEngine.sessionEnded(domainFound: false, consoleOwner: 0))
        XCTAssertFalse(BackgroundEngine.sessionEnded(domainFound: true, consoleOwner: 0), "another user is at the screen")
        XCTAssertFalse(BackgroundEngine.sessionEnded(domainFound: false, consoleOwner: getuid()))
        XCTAssertFalse(BackgroundEngine.sessionEnded(domainFound: false, consoleOwner: nil))
    }

    func testAnUnreadableSettingIsNotTurnedOff() throws {
        func file(_ values: [String: Any]) throws -> Data {
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        }
        XCTAssertFalse(BackgroundEngine.isTurnedOff(value: true) { nil })
        XCTAssertTrue(BackgroundEngine.isTurnedOff(value: false) { nil })
        let on = try file([BackgroundEngine.defaultsKey: true]), off = try file([BackgroundEngine.defaultsKey: false]), never = try file(["other": 1])
        XCTAssertFalse(BackgroundEngine.isTurnedOff(value: nil) { on }, "no answer, but the file says it's on")
        XCTAssertTrue(BackgroundEngine.isTurnedOff(value: nil) { off })
        XCTAssertTrue(BackgroundEngine.isTurnedOff(value: nil) { never })
        XCTAssertFalse(BackgroundEngine.isTurnedOff(value: nil) { nil })
    }

    /// `cantrip daemon`: a plain launchd plist with no launch constraint. Its return is confirmed
    /// and a failure is reported, but there is nothing of Cantrip's to register again.
    func testADaemonIsConfirmedAndNeverRegisteredAgain() {
        let launchd = FakeLaunchd()
        launchd.respawnAfter = nil
        let daemon = EngineRecovery.Host(pid: 77, mode: "headless")
        let outcome = EngineRecovery.run(exited: daemon, environment: launchd.environment(repairs: []))
        XCTAssertNil(outcome.host)
        XCTAssertEqual(launchd.performed, [])
        XCTAssertEqual(launchd.lines, ["recovery: the headless host is still down 30 s after pid 77 exited; "
            + "its supervisor has not restarted it. Check `cantrip daemon status`."])
    }

    // MARK: - The window app and launchd's answers

    func testWindowAppRegistersAgainAfterThirtySecondsAndBacksOff() {
        XCTAssertFalse(EngineRecovery.appRepairDue(downFor: 29.9, sinceLastRepair: nil))
        XCTAssertTrue(EngineRecovery.appRepairDue(downFor: 30, sinceLastRepair: nil))
        XCTAssertFalse(EngineRecovery.appRepairDue(downFor: 80, sinceLastRepair: 59, retry: EngineRecovery.appRetryInterval(after: 1)))
        XCTAssertTrue(EngineRecovery.appRepairDue(downFor: 90, sinceLastRepair: 60, retry: EngineRecovery.appRetryInterval(after: 1)))
        XCTAssertFalse(EngineRecovery.appRepairDue(downFor: 300, sinceLastRepair: 200, retry: EngineRecovery.appRetryInterval(after: 2)))
        XCTAssertEqual([0, 1, 2, 3, 9].map(EngineRecovery.appRetryInterval(after:)), [60, 60, 300, 1800, 1800])
    }

    func testLaunchdPrintIsReadForARunningJobOnly() {
        let running = "gui/501/example.engine = {\n\tactive count = 1\n\tstate = running\n\n\truns = 1\n\tpid = 29875\n"
            + "\tendpoints = {\n\t\tstate = active\n\t}\n}\n"
        let failing = "gui/501/example.engine = {\n\tactive count = 0\n\tstate = spawn scheduled\n\truns = 130\n"
            + "\tlast exit code = 78: EX_CONFIG\n\tendpoints = {\n\t\tstate = running\n\t\tpid = 5\n\t}\n}\n"
        XCTAssertEqual(BackgroundEngine.launchdRunningPID(printOutput: running), 29875)
        XCTAssertNil(BackgroundEngine.launchdRunningPID(printOutput: failing))
        XCTAssertNil(BackgroundEngine.launchdRunningPID(printOutput: "Could not find service \"example.engine\" in domain for user gui: 501\n"))
    }

    /// The gate runs these tests under a temporary home that shares the user's launchd: the real
    /// repair must refuse to run there. Without that home this test does not call it at all.
    func testTheRealRepairRefusesToRunUnderATestHome() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil,
                      "only meaningful (and only safe) under a test home")
        XCTAssertEqual(BackgroundEngine.repairRegistration(), "skipped under a test home (CFFIXED_USER_HOME)")
        XCTAssertEqual(BackgroundEngine.launchDirectly(bundlePath: "/nonexistent/Example.app"),
                       "skipped under a test home (CFFIXED_USER_HOME)")
        let environment = BackgroundEngine.watcherEnvironment(exited: exited, bundlePath: "/nonexistent/Example.app")
        XCTAssertEqual(environment.repairs, [])
    }

    // MARK: - Recordings for the verification gate

    private static let outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let url = env.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-verify-traces-\(getpid())")
            : URL(fileURLWithPath: env)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Every decision of the real `nextAction` over a grid of times and repairs (compared with the
    /// reference by the gate), and the real driver's run of the ledger fixture's incident.
    func testRecordDecisionsAndTheIncidentReplay() throws {
        let repairSets: [[EngineRecovery.Action]] = [[], [.reregister], [.reregister, .launchDirectly]]
        var rows: [[String: Any]] = []
        for running in [false, true] {
            for elapsed in [0, 1, 10, 29, 30, 31, 45, 49, 50, 51, 60, 69, 70, 71, 120] {
                for tried in 0...3 {
                    for since in [0, 1, 19, 20, 21, 40] {
                        for repairs in repairSets {
                            let action = EngineRecovery.nextAction(
                                hostRunning: running, elapsed: TimeInterval(elapsed), repairsTried: tried,
                                sinceLastRepair: TimeInterval(since), repairs: repairs)
                            rows.append(["hostRunning": running, "elapsed": elapsed, "repairsTried": tried,
                                         "sinceLastRepair": since, "repairs": repairs.map(\.rawValue),
                                         "action": action.rawValue])
                        }
                    }
                }
            }
        }
        XCTAssertEqual(rows.count, 2160)

        let fixtureURL = Self.repoRoot.appendingPathComponent("Verification/fixtures/traces/engine_stale_launch_constraint.json")
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
        let scenario = try XCTUnwrap(fixture["scenario"] as? [String: Any])
        let launchd = FakeLaunchd()
        launchd.staleConstraint = try XCTUnwrap(scenario["spawn_fails_until_registered_again"] as? Bool)
        let outcome = EngineRecovery.run(exited: EngineRecovery.Host(pid: 1000, mode: "engine"),
                                         environment: launchd.environment(repairs: engineRepairs))
        var replay: [String: Any] = ["repairs": outcome.tried.map(\.rawValue), "log": launchd.lines]
        if outcome.host != nil { replay["running_after_s"] = outcome.seconds }
        let policy = EngineRecovery.Policy.standard
        let recording: [String: Any] = [
            "policy": ["confirm_within": policy.confirmWithin, "repair_settles": policy.repairSettles],
            "decisions": rows,
            "replay": replay,
        ]
        let data = try JSONSerialization.data(withJSONObject: recording, options: [.sortedKeys])
        try data.write(to: Self.outputDirectory.appendingPathComponent("engine_recovery.json"), options: .atomic)
    }
}
