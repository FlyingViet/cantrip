import Foundation

/// Confirms that a headless host comes back after it exits unexpectedly, and repairs the
/// background engine's login agent when it doesn't.
///
/// launchd restarts the engine (KeepAlive), but it refuses to spawn it once Cantrip.app's
/// executable no longer matches the launch constraint macOS recorded when the agent was
/// registered, which is what a rebuild in place leaves behind. Every spawn then fails
/// ("Launch Constraint Violation"), `launchctl kickstart` still reports success ("launch already
/// in progress") and SMAppService still says the agent is enabled, so nothing notices. Only
/// registering the agent again refreshes the constraint.
///
/// Nothing here touches launchd: what to do is decided by `nextAction` and done through
/// `Environment`, so the decisions run in tests against a simulated launchd.
enum EngineRecovery {
    enum Action: String, Equatable {
        /// A host holds the lock again.
        case done
        case wait
        /// Boot the agent out of launchd and register it again from the bundle on disk.
        case reregister
        /// Start the engine from the bundle without launchd, when registering didn't bring it back.
        case launchDirectly
        case giveUp
    }

    struct Policy: Equatable {
        /// How long the supervisor gets to bring a host back before a repair is tried.
        var confirmWithin: TimeInterval = 30
        /// How long a repair gets to show a running host before the next one is tried.
        var repairSettles: TimeInterval = 20
        var poll: TimeInterval = 0.5
        static let standard = Policy()
    }

    /// What to do now. `elapsed` counts from the exit, `sinceLastRepair` from the latest of the
    /// `repairsTried` repairs; `repairs` are the ones this host has, in the order to try them.
    static func nextAction(hostRunning: Bool, elapsed: TimeInterval, repairsTried: Int, sinceLastRepair: TimeInterval,
                           repairs: [Action], policy: Policy = .standard) -> Action {
        if hostRunning { return .done }
        let waited = repairsTried == 0 ? elapsed : sinceLastRepair
        let limit = repairsTried == 0 ? policy.confirmWithin : policy.repairSettles
        if waited < limit { return .wait }
        return repairsTried < repairs.count ? repairs[repairsTried] : .giveUp
    }

    /// The window app's side: with the engine down this long, kickstarts haven't worked, so the
    /// agent is registered again (and again every `retry` seconds while it stays down).
    static func appRepairDue(downFor: TimeInterval, sinceLastRepair: TimeInterval?, policy: Policy = .standard,
                             retry: TimeInterval = 60) -> Bool {
        guard downFor >= policy.confirmWithin else { return false }
        return sinceLastRepair.map { $0 >= retry } ?? true
    }

    /// How long the window app waits before its next repair: registering again shows a macOS
    /// notification, so a Mac where it doesn't help is not asked every minute.
    static func appRetryInterval(after repairs: Int) -> TimeInterval {
        switch repairs {
        case ...1: return 60
        case 2: return 300
        default: return 1800
        }
    }

    struct Host: Equatable {
        let pid: Int32
        /// "engine", "headless" or "app" (`HostLock`).
        let mode: String

        var name: String {
            switch mode {
            case "engine": return "the background engine"
            case "headless": return "the headless host"
            default: return "the Cantrip app"
            }
        }
    }

    struct Environment {
        /// The live host holding the host lock, if any.
        var host: () -> Host?
        /// The repairs available, in order: none for `cantrip daemon`, whose plist has no constraint.
        var repairs: [Action]
        /// False once the user turned the host off: nothing is repaired then.
        var shouldRecover: () -> Bool
        /// Runs one repair and says what happened, for the log.
        var perform: (Action) -> String
        var now: () -> TimeInterval
        var sleep: (TimeInterval) -> Void
        /// One `recovery: …` line.
        var log: (String) -> Void
        /// The user's login session is gone (macOS restarted WindowServer, or a log-out). The engine is a
        /// login agent: nothing here can start it, and outside a session the Keychain is locked, so one
        /// started anyway couldn't read its pairing key or the agents' sign-ins.
        var sessionEnded: () -> Bool = { false }
    }

    struct Outcome: Equatable {
        let host: Host?
        let seconds: TimeInterval
        let tried: [Action]
    }

    static func describe(_ action: Action) -> String {
        switch action {
        case .reregister: return "registering its login agent again"
        case .launchDirectly: return "starting it directly"
        default: return action.rawValue
        }
    }

    /// Waits for a host after `exited` (the pid that went away), repairing as `nextAction` says.
    /// Returns once a host runs again, or when everything was tried.
    @discardableResult
    static func run(exited: Host, policy: Policy = .standard, environment: Environment) -> Outcome {
        let start = environment.now()
        var tried: [Action] = []
        var lastRepair = start
        func seconds() -> Int { Int((environment.now() - start).rounded()) }

        while true {
            let host = environment.host()
            let now = environment.now()
            let action = nextAction(hostRunning: host != nil, elapsed: now - start, repairsTried: tried.count,
                                    sinceLastRepair: now - lastRepair, repairs: environment.repairs, policy: policy)
            if action != .done, action != .wait, environment.sessionEnded() {
                environment.log("recovery: the login session ended, and \(exited.name) with it; it starts at the next login. "
                    + "A Mac that logs in by itself can restart for that: docs/headless.md, \"A lost login session\"")
                return Outcome(host: nil, seconds: now - start, tried: tried)
            }
            switch action {
            case .done:
                let how = tried.last.map { " (after \(describe($0)))" } ?? ""
                let running = host.map { "\($0.name) is running again as pid \($0.pid)" } ?? "a host is running again"
                environment.log("recovery: \(running), \(seconds()) s after pid \(exited.pid) exited\(how)")
                return Outcome(host: host, seconds: now - start, tried: tried)
            case .wait:
                environment.sleep(policy.poll)
            case .reregister, .launchDirectly:
                guard environment.shouldRecover() else {
                    environment.log("recovery: \(exited.name) is turned off; leaving it stopped")
                    return Outcome(host: nil, seconds: now - start, tried: tried)
                }
                environment.log("recovery: no host \(seconds()) s after pid \(exited.pid) exited; \(describe(action))")
                let result = environment.perform(action)
                environment.log("recovery: \(describe(action)): \(result)")
                tried.append(action)
                lastRepair = environment.now()
            case .giveUp:
                let attempts = tried.isEmpty
                    ? "its supervisor has not restarted it"
                    : "tried " + tried.map(describe).joined(separator: ", then ")
                let hint = exited.mode == "engine" ? "Open Cantrip to start it." : "Check `cantrip daemon status`."
                environment.log("recovery: \(exited.name) is still down \(seconds()) s after pid \(exited.pid) exited; "
                    + "\(attempts). \(hint)")
                return Outcome(host: nil, seconds: now - start, tried: tried)
            }
        }
    }
}
