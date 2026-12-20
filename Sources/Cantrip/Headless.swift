import Foundation

/// `Cantrip --headless`: sessions, Remote, Cantrip Home and the CLI socket with no window, menu
/// bar item or hotkey, for remote desktops, cloud Macs and SSH-only Macs. Set up and pair it with
/// `cantrip daemon` / `cantrip pair`.
enum HeadlessHost {
    /// Runs until SIGTERM/SIGINT/SIGHUP. The caller has taken the host lock.
    @MainActor
    static func run(recoveryReport: CrashRecovery.Report?) -> Never {
        let services = HostServices(manager: SessionManager())
        current = services
        // Cantrip.app shows the background engine's finished runs (`MacNotices`).
        if HostMode.isEngine { services.onRunFinished = { MacNotices.post(HostServices.runFinishedNotice($0)) } }
        services.start(recoveryReport: recoveryReport)
        services.continueRestoredWork()
        let stop = { (signal: Int32) in
            Log.write("headless: stopping on signal \(signal)")
            services.stop()
            exit(0)
        }
        for code in [SIGTERM, SIGINT, SIGHUP] {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { stop(code) } }
            source.resume()
            signalSources.append(source)
        }
        // SIGUSR1 restarts in place (`cantrip daemon restart` for a host started with `daemon run`).
        signal(SIGUSR1, SIG_IGN)
        let restart = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        restart.setEventHandler {
            MainActor.assumeIsolated { () -> Void in
                Self.restartInPlace()
            }
        }
        restart.resume()
        signalSources.append(restart)
        if HostMode.isEngine { watchForUpdates(services) }
        MainThreadWatch.install()
        Log.write("\(HostMode.isEngine ? "engine" : "headless"): started pid=\(getpid())")
        while true { RunLoop.main.run() }
    }

    /// The background engine restarts into a new build once nothing is running: the bundle it runs
    /// from was replaced (a new copy in Applications), or an update is staged beside it (`make app`,
    /// the release updater), which the restart installs.
    /// Idle means no tab streaming, queued or running a shell command, no Home background job and
    /// no deploy hold (`DeployHolds`), twice in a row 30 seconds apart.
    @MainActor
    private static func watchForUpdates(_ services: HostServices) {
        let app = Bundle.main.bundleURL
        var idleChecks = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler {
            MainActor.assumeIsolated {
                let replaced = PendingUpdate.launchedExecutableReplaced()
                let staged = PendingUpdate.stagedBuild(for: app)
                guard replaced || staged != nil else {
                    services.updateHold.check(build: nil, sessions: [], homeJobs: 0)
                    idleChecks = 0
                    return
                }
                // A deploy hold (a measurement on this build, a benchmark, a sweep) keeps the
                // update staged like running work does.
                let deploy = DeployHoldMonitor.shared.readiness()
                services.updateHold.check(build: replaced ? "a new Cantrip.app" : staged?.identity,
                                          sessions: services.manager.sessions,
                                          homeJobs: CantripHomeStore.shared.runner.jobs.count,
                                          deployHolds: UpdateHold.deployHolders(deploy))
                idleChecks = idleChecksAfter(idleChecks, busyWork: services.busyWork, deploy: deploy)
                guard idleChecks >= idleChecksNeeded else { return }
                Log.write("engine: \(replaced ? "Cantrip.app was updated" : "an update is staged"); restarting into it now that nothing is running")
                restartInPlace()
            }
        }
        timer.resume()
        updateTimer = timer
    }

    /// Idle checks in a row before the engine moves to an update.
    static let idleChecksNeeded = 2

    /// The count of idle checks after one more: running work, a deploy hold, or a fleet check that
    /// hasn't answered starts the count again.
    static func idleChecksAfter(_ checks: Int, busyWork: Int, deploy: DeployHoldMonitor.Readiness) -> Int {
        busyWork > 0 || deploy != .clear ? 0 : checks + 1
    }

    @MainActor private static var updateTimer: DispatchSourceTimer?
    @MainActor private static var signalSources: [DispatchSourceSignal] = []
    @MainActor private static var current: HostServices?

    /// Restarts with the same arguments (Remote maintenance "restart"): a staged update installs on
    /// the way, and a supervisor keeps watching the same process.
    @MainActor
    static func restartInPlace(gracefulRestart: Bool = false, alreadyCheckpointed: Bool = false) -> Never {
        Log.write("headless: restarting in place\(gracefulRestart ? " (graceful)" : "")")
        MainThreadWatch.uninstall()
        current?.stop(gracefulRestart: gracefulRestart, alreadyCheckpointed: alreadyCheckpointed)
        HostLock.release()
        Log.flush()
        // Listening sockets and journals must not leak into the new image (they'd keep port 8765 bound).
        for descriptor in 3..<min(getdtablesize(), 65_536) {
            let flags = fcntl(descriptor, F_GETFD)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        execv(executable, CommandLine.unsafeArgv)
        Log.write("headless: restart failed (\(String(cString: strerror(errno)))); exiting for the supervisor")
        Log.flush()
        exit(1) // non-zero, so launchd's KeepAlive starts it again
    }
}
