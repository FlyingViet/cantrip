import AppKit
import ServiceManagement

/// "Keep agents running when Cantrip quits": the engine (this app's own binary with `--headless
/// --engine`) runs as a login agent registered from Cantrip.app (`Contents/Library/LaunchAgents`,
/// written by Scripts/assemble-app.sh), and the app becomes its client (`ClientAppDelegate`): the
/// Home and Settings windows on loopback, ⌥Space and the menu bar. Quitting or updating the app
/// leaves tabs running; the engine restarts into a new build once its tabs are idle (`HeadlessHost`).
enum BackgroundEngine {
    /// UserDefaults keys, in the domain the app and the engine share.
    static let defaultsKey = "backgroundEngine"
    static let errorKey = "backgroundEngineError"
    /// Relaunch arguments: the window to open once the app is back.
    static let openHomeArgument = "--open-home-window"
    static let openSettingsArgument = "--open-settings-window"

    static var bundleIdentifier: String { Bundle.main.bundleIdentifier ?? "com.cantrip" }
    static var label: String { bundleIdentifier + ".engine" }
    static var plistName: String { label + ".plist" }
    static var service: SMAppService { SMAppService.agent(plistName: plistName) }

    /// Whether this Mac runs its agents in the background engine instead of the app.
    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// Whether the user turned background mode off, for the crash watcher: after the login session
    /// ended, macOS' preferences service may not answer, which reads like a setting never made. Then
    /// the preferences file decides, and one that can't be read isn't a "no".
    static func isTurnedOff(value: Any?, file: () -> Data?) -> Bool {
        if let on = value as? Bool { return !on }
        guard let data = file(), let saved = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return false }
        return saved[defaultsKey] as? Bool != true
    }

    private static var isTurnedOff: Bool {
        isTurnedOff(value: UserDefaults.standard.object(forKey: defaultsKey)) {
            try? Data(contentsOf: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(bundleIdentifier).plist"))
        }
    }

    /// This user has no login session: launchd has no `gui` domain for them and someone else, or
    /// nobody, owns the screen. Both, because either alone can be wrong for a moment.
    static func sessionEnded(domainFound: Bool, consoleOwner: uid_t?) -> Bool {
        !domainFound && consoleOwner.map { $0 != getuid() } == true
    }

    private static var sessionEnded: Bool {
        let found = (try? ProcessRunner.run("/bin/launchctl", ["print", "gui/\(getuid())"], errorOutput: .merge, timeout: 15))?.succeeded == true
        var console = stat()
        return sessionEnded(domainFound: found, consoleOwner: stat("/dev/console", &console) == 0 ? console.st_uid : nil)
    }

    /// Why the app couldn't start the engine last time, for Settings.
    static var lastError: String? {
        get { UserDefaults.standard.string(forKey: errorKey) }
        set {
            guard newValue != lastError else { return }
            if let newValue { UserDefaults.standard.set(newValue, forKey: errorKey) }
            else { UserDefaults.standard.removeObject(forKey: errorKey) }
        }
    }

    /// The host app switches when the setting changes (`AppDelegate`); the engine's app polls it.
    @MainActor static var onSettingChange: (() -> Void)?

    /// Settings › About & Updates.
    @MainActor
    static func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        lastError = nil
        Log.write("engine: background agents turned \(on ? "on" : "off")")
        onSettingChange?()
    }

    /// Why background mode can't be used on this Mac, or nil when it can.
    @MainActor
    static var unavailableReason: String? {
        unavailableReason(homeWindow: HomeWindow.unavailableReason,
                          agentBundled: FileManager.default.fileExists(atPath: Bundle.main.bundleURL
                              .appendingPathComponent("Contents/Library/LaunchAgents/\(plistName)").path),
                          daemonInstalled: Daemon.isInstalled)
    }

    static func unavailableReason(homeWindow: String?, agentBundled: Bool, daemonInstalled: Bool) -> String? {
        if let homeWindow { return "Background agents use the Home window. \(homeWindow)" }
        guard agentBundled else { return "This Cantrip build doesn't include the background agent. Rebuild it (make app) or update." }
        if daemonInstalled {
            return "Cantrip already runs as a background service (cantrip daemon). Stop it with `cantrip daemon stop` first."
        }
        return nil
    }

    /// The app starts as the engine's client: background mode is on, or the engine still runs
    /// (it was turned off while the app was closed; the app hands its tabs back once idle).
    @MainActor
    static var appRunsAsClient: Bool {
        unavailableReason == nil && (isEnabled || runningPID != nil)
    }

    /// The engine holding the host lock, if it's running.
    static var runningPID: Int32? {
        guard let holder = HostLock.holder(), holder.mode == "engine" else { return nil }
        return holder.pid
    }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let approvalMessage = "Allow Cantrip in System Settings › General › Login Items & Extensions."

    /// Registers the login agent (launchd starts it right away, and at every login).
    static func register() throws {
        let service = service
        switch service.status {
        case .enabled:
            return
        case .requiresApproval:
            throw Failure("macOS is holding Cantrip's background agent for approval. \(approvalMessage)")
        default:
            do { try service.register() } catch {
                if service.status == .requiresApproval {
                    throw Failure("macOS is holding Cantrip's background agent for approval. \(approvalMessage)")
                }
                throw Failure("macOS didn't register Cantrip's background agent: \(error.localizedDescription)")
            }
            Log.write("engine: registered the background agent \(label)")
        }
    }

    /// Registers the login agent if needed and starts the engine if it isn't running.
    static func start() throws {
        try register()
        guard runningPID == nil else { return }
        // Registered earlier and exited since (a clean stop, or the app still held the host lock).
        let result = try? ProcessRunner.run("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(label)"],
                                            errorOutput: .merge, timeout: 15)
        guard result?.succeeded != true else { return }
        Log.write("engine: kickstart \(label): \(result?.text ?? "failed")")
        // macOS still lists the agent as registered, but launchd no longer has it (removed with
        // `launchctl bootout`, say): registering it again loads and starts it.
        if result?.text.contains("Could not find service") == true, service.status == .enabled {
            try? service.unregister()
            Log.write("engine: launchd had lost \(label); registering it again")
            try register()
        }
    }

    // MARK: - Recovery

    /// `Cantrip --cantrip-engine-repair`: `repairRegistration` in a process started from the
    /// bundle on disk, for the crash watcher (which still runs the build that crashed).
    static let repairArgument = "--cantrip-engine-repair"

    /// launchd's own view of the agent: its pid when the job is running.
    static func launchdRunningPID(printOutput: String) -> Int32? {
        // Only the job's own keys (one tab deep); nested blocks have a `state` too.
        let lines = printOutput.split(separator: "\n").filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.contains("state = running") else { return nil }
        return lines.first { $0.hasPrefix("pid = ") }.flatMap { Int32($0.dropFirst("pid = ".count)) }
    }

    /// Loads the login agent again from this bundle as it is on disk: boots the stale job out of
    /// launchd, unregisters and registers it, which also refreshes the launch constraint that a
    /// rebuilt executable no longer matches. Says what happened, for the log. One process at a
    /// time; does nothing while a host runs or launchd reports the agent running.
    static func repairRegistration() -> String {
        // A test home shares this user's launchd: its engine must never touch the real agent.
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil else {
            return "skipped under a test home (CFFIXED_USER_HOME)"
        }
        let service = service
        let lockURL = CantripPaths.cache("recovery").appendingPathComponent("engine-repair.lock")
        try? FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        if let holder = HostLock.holder() { return "skipped: Cantrip is already running (pid \(holder.pid), \(holder.mode))" }
        // Registering again can't approve it, and would only show the macOS prompt again.
        if service.status == .requiresApproval { return "skipped: \(approvalMessage)" }
        if let stamp = try? String(contentsOf: lockURL, encoding: .utf8), let last = TimeInterval(stamp.trimmingCharacters(in: .whitespacesAndNewlines)),
           case let age = Date().timeIntervalSince1970 - last, age >= 0, age < EngineRecovery.Policy.standard.repairSettles {
            return "skipped: another Cantrip process registered it \(Int(age)) s ago"
        }
        let target = "gui/\(getuid())/\(label)"
        func launchctl(_ arguments: [String]) -> ProcessRunner.Result? {
            try? ProcessRunner.run("/bin/launchctl", arguments, errorOutput: .merge, timeout: 15)
        }
        func brief(_ result: ProcessRunner.Result?) -> String {
            guard let result else { return "could not run" }
            if result.succeeded { return "ok" }
            return result.text.split(separator: "\n").first.map(String.init) ?? "failed"
        }
        if let pid = launchdRunningPID(printOutput: launchctl(["print", target])?.text ?? "") {
            return "skipped: launchd reports \(label) running as pid \(pid)"
        }

        var notes = ["bootout: " + brief(launchctl(["bootout", target]))]
        do {
            try service.unregister()
            notes.append("unregister: ok")
        } catch {
            notes.append("unregister: \(error.localizedDescription)")
        }
        do {
            try service.register()
            notes.append("register: ok")
        } catch {
            notes.append("register: \(error.localizedDescription)")
            // Still registered as far as macOS is concerned: ask launchd to start what it has.
            notes.append("kickstart: " + brief(launchctl(["kickstart", target])))
        }
        if service.status == .requiresApproval { notes.append(approvalMessage) }
        try? String(Date().timeIntervalSince1970).write(to: lockURL, atomically: false, encoding: .utf8)
        return notes.joined(separator: "; ")
    }

    /// Starts the engine from `bundlePath` without launchd, when registering it again didn't
    /// bring it back. It takes the host lock like any engine; launchd's own copy, once it can
    /// start again, finds the lock held and exits cleanly.
    static func launchDirectly(bundlePath: String) -> String {
        guard ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil else {
            return "skipped under a test home (CFFIXED_USER_HOME)"
        }
        guard let executable = bundledExecutable(in: bundlePath) else {
            return "no executable in \(bundlePath)"
        }
        let engine = Process()
        engine.executableURL = URL(fileURLWithPath: executable)
        engine.arguments = ["--headless", "--engine"]
        engine.standardInput = FileHandle.nullDevice
        engine.standardOutput = FileHandle.nullDevice
        engine.standardError = FileHandle.nullDevice
        do {
            try engine.run()
            return "started pid \(engine.processIdentifier) from \(bundlePath)"
        } catch {
            return "couldn't start \(executable): \(error.localizedDescription)"
        }
    }

    /// The bundle's executable, waiting a little for one (a rebuild replaces it in place).
    private static func bundledExecutable(in bundlePath: String, wait: TimeInterval = 15) -> String? {
        let name = Bundle.main.executableURL?.lastPathComponent ?? "Cantrip"
        let path = (bundlePath as NSString).appendingPathComponent("Contents/MacOS/\(name)")
        let deadline = Date().addingTimeInterval(wait)
        while !FileManager.default.isExecutableFile(atPath: path) {
            guard Date() < deadline else { return nil }
            usleep(500_000)
        }
        return path
    }

    /// What the crash watcher uses to confirm a headless host came back (`EngineRecovery.run`).
    /// The watcher is the build that crashed, so the agent is registered by a fresh process from
    /// the bundle on disk, whose signature is the one macOS will check.
    static func watcherEnvironment(exited: EngineRecovery.Host, bundlePath: String) -> EngineRecovery.Environment {
        let isEngine = exited.mode == "engine"
        let testHome = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil
        return EngineRecovery.Environment(
            host: { HostLock.holder().map { EngineRecovery.Host(pid: $0.pid, mode: $0.mode) } },
            repairs: isEngine && !testHome ? [.reregister, .launchDirectly] : [],
            shouldRecover: { !isTurnedOff },
            perform: { action in
                switch action {
                case .reregister:
                    guard let executable = bundledExecutable(in: bundlePath) else { return "no executable in \(bundlePath)" }
                    let result = try? ProcessRunner.run(executable, [repairArgument], errorOutput: .merge, timeout: 90)
                    let text = result?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return text.isEmpty ? "the repair helper \(result == nil ? "could not run" : "said nothing")" : text
                case .launchDirectly:
                    return launchDirectly(bundlePath: bundlePath)
                default:
                    return "nothing to do"
                }
            },
            now: { Date().timeIntervalSince1970 },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            log: { CrashRecovery.appendLog($0) },
            sessionEnded: { sessionEnded })
    }

    /// Stops the engine and keeps it from starting at login.
    static func stop() {
        do {
            try service.unregister()
            Log.write("engine: unregistered the background agent \(label)")
        } catch {
            Log.write("engine: couldn't unregister \(label): \(error.localizedDescription)")
        }
        if let pid = runningPID { kill(pid, SIGTERM) }
    }

    /// Quits this app and opens it again (the host and client roles are picked at launch),
    /// optionally with a window open.
    @MainActor
    static func relaunchApp(opening argument: String? = nil) {
        var open = ["-n"]
        // A test home (CFFIXED_USER_HOME, which `cantrip daemon start` keeps too) survives it.
        let environment = ProcessInfo.processInfo.environment
        if let fixed = environment["CFFIXED_USER_HOME"] {
            open += ["--env", "CFFIXED_USER_HOME=\(fixed)", "--env", "HOME=\(environment["HOME"] ?? fixed)"]
        }
        open.append(Bundle.main.bundlePath)
        if let argument { open += ["--args", argument] }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Waits for this exact process to exit; never touches another Cantrip.
        helper.arguments = ["-c", """
            pid="$1"; shift
            for attempt in $(/usr/bin/seq 1 120); do
                if ! /bin/kill -0 "$pid" 2>/dev/null; then exec /usr/bin/open "$@"; fi
                /bin/sleep 0.5
            done
            """, "cantrip-relaunch", String(getpid())] + open
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do { try helper.run() } catch {
            Log.write("engine: couldn't reopen Cantrip: \(error.localizedDescription)")
            return
        }
        Log.write("engine: reopening Cantrip\(argument.map { " (\($0))" } ?? "")")
        NSApplication.shared.terminate(nil)
    }

    /// What the app needs to reach the engine like Cantrip's own window: its loopback port, the
    /// pairing token and the engine's local key. Only this user can use the socket it comes over.
    struct Connection: Equatable {
        let port: Int
        let token: String
        let localKey: String
        let pid: Int32
        let build: String
    }

    /// One `app-connection` answer: how to connect, the setting as the engine sees it, the work a
    /// switch would interrupt and notifications after `after` in outbox `outbox`.
    struct Sync {
        let connection: Connection
        let enabled: Bool
        let busy: Int
        let outbox: String
        let seq: Int
        let notices: [(seq: Int, entry: MacNoticeOutbox.Entry)]
    }

    static func sync(after cursor: Int?, outbox: String?, timeout: Int = 3) throws -> Sync {
        var request: [String: Any] = ["command": "app-connection"]
        if let cursor, let outbox {
            request["after"] = cursor
            request["outbox"] = outbox
        }
        let reply = try CantripCLI.request(request, timeout: timeout)
        guard let port = reply["port"] as? Int, let token = reply["token"] as? String, !token.isEmpty,
              let localKey = reply["localKey"] as? String, !localKey.isEmpty else {
            throw Failure((reply["error"] as? String) ?? "The background agents didn't say how to connect.")
        }
        return Sync(connection: Connection(port: port, token: token, localKey: localKey,
                                           pid: Int32((reply["pid"] as? Int) ?? 0), build: (reply["build"] as? String) ?? ""),
                    enabled: (reply["enabled"] as? Bool) ?? true, busy: (reply["busy"] as? Int) ?? 0,
                    outbox: (reply["outbox"] as? String) ?? "", seq: (reply["seq"] as? Int) ?? 0,
                    notices: MacNoticeOutbox.parse((reply["notices"] as? [[String: Any]]) ?? []))
    }

    /// Settings' line under the toggle: a switch waiting for tabs, or what went wrong.
    @MainActor
    static func status(busy: Int) -> (text: String, tone: String?)? {
        if let lastError { return (lastError, "error") }
        let working = busy == 1 ? "1 tab or task is working" : "\(busy) tabs or tasks are working"
        if HostMode.isEngine, !isEnabled {
            return (busy > 0 ? "Turns off when nothing is working (\(working))." : "Turning off…", nil)
        }
        if !HostMode.isHeadless, isEnabled {
            if let reason = unavailableReason { return (reason, "warning") }
            return (busy > 0 ? "Turns on when nothing is working (\(working))." : "Turning on…", nil)
        }
        return nil
    }
}
