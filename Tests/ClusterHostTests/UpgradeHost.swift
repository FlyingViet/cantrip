import CantripCluster
import XCTest
@testable import Cantrip

// One device of `ClusterUpgradeRolloutXCTests`: a signed Cantrip.app with its own home, whose program is a
// few lines that load this test bundle and call `cantrip_upgrade_host`. The bundle, its swap, the restart in
// place, the guard, the kernel and the routes are the real ones; what a whole Cantrip would also start
// (sign-ins, updaters, the Keychain) isn't, so nothing here reaches this Mac's own Cantrip.

/// A turn that lasts until the test lets it end, and says in a file when it began and ended.
final class GatedBackend: Backend, @unchecked Sendable {
    let folder: URL
    init(_ folder: URL) { self.folder = folder }
    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        let name = request.userMessage, note = { [folder] (what: String) in try? Data("\(getpid())".utf8).write(to: folder.appendingPathComponent("turn-\(name)-\(what)")) }
        DispatchQueue.global().async { [folder] in
            note("began")
            onEvent(.textDelta("Working. "))
            while !FileManager.default.fileExists(atPath: folder.appendingPathComponent("turn-\(name)-release").path) { usleep(50_000) }
            onEvent(.textDelta("Finished \(name)."))
            onEvent(.done)
            note("ended")
        }
    }
    func cancel() { try? Data().write(to: folder.appendingPathComponent("turn-cancelled")) }
    func reset() {}
}

private extension UserDefaults {
    @objc class func cantripUpgradeHost() -> UserDefaults { upgradeHostDefaults! }
}
nonisolated(unsafe) private var upgradeHostDefaults: UserDefaults?

@_cdecl("cantrip_upgrade_host")
public func cantripUpgradeHost() {
    let env = ProcessInfo.processInfo.environment
    guard let folder = env["CANTRIP_UPGRADE_HOME"].map({ URL(fileURLWithPath: $0) }), env["CFFIXED_USER_HOME"] == folder.path,
          FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() == folder.resolvingSymlinksInPath(), !CantripPaths.isXCTestHost else {
        FileHandle.standardError.write(Data("not a home of its own: \(FileManager.default.homeDirectoryForCurrentUser.path)\n".utf8))
        exit(9)
    }
    if CommandLine.arguments.dropFirst().first == UpgradeTrial.guardArgument {
        if env["CANTRIP_UPGRADE_BREAK"] == "guard" { exit(0) }
        UpgradeTrial.runGuard()
        Log.flush()
        exit(0)
    }
    // Preferences follow the user, not the home folder.
    upgradeHostDefaults = UserDefaults(suiteName: env["CANTRIP_UPGRADE_DEFAULTS"]!)
    method_exchangeImplementations(class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard))!,
                                   class_getClassMethod(UserDefaults.self, #selector(UserDefaults.cantripUpgradeHost))!)
    // As main.swift starts a headless host.
    HostMode.isHeadless = true
    guard HostLock.acquire() else { exit(75) }
    if env["CANTRIP_UPGRADE_BREAK"] != "holds" { PendingUpdate.launchHold = { DeployHolds.launchHold() } }
    PendingUpdate.installIfReady()
    PendingUpdate.recordLaunchedExecutable()
    let behaviour = (try? String(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/behaviour"), encoding: .utf8)) ?? ""
    try? Data("\(getpid()) \(PendingUpdate.buildIdentity(of: Bundle.main.bundleURL) ?? "")\n".utf8).append(to: folder.appendingPathComponent("launches"))
    if behaviour == "crash" { abort() }
    if behaviour == "hang" { while true { sleep(1) } }
    MainActor.assumeIsolated {
        do { UpgradeHost.shared = try UpgradeHost(folder: folder, name: env["CANTRIP_UPGRADE_NAME"]!, port: Int(env["CANTRIP_UPGRADE_PORT"]!)!, token: env["CANTRIP_UPGRADE_TOKEN"]!, behaviour: behaviour) } catch {
            Log.write("upgrade-host: \(error)")
            exit(8)
        }
    }
    while true { RunLoop.main.run() }
}

private extension Data {
    func append(to url: URL) throws {
        try ((try? Data(contentsOf: url)) ?? Data() + Data()).appending(self).write(to: url)
    }
    func appending(_ other: Data) -> Data { var d = self; d.append(other); return d }
}

@MainActor
private final class UpgradeHost {
    static var shared: UpgradeHost?
    let device: TestDevice, folder: URL, name: String
    private var timer: DispatchSourceTimer?

    init(folder: URL, name: String, port: Int, token: String, behaviour: String) throws {
        (self.folder, self.name) = (folder, name)
        device = try TestDevice(folder: folder, name: name, port: port, token: token) { nil }
        let make: @MainActor (UUID) -> ChatSession = { id in
            let backend = GatedBackend(folder)
            return ChatSession(id: id, backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
        }
        ClusterRunner.shared.makeSession = make
        let build = PendingUpdate.buildIdentity(of: Bundle.main.bundleURL) ?? "", date = PendingUpdate.buildDate(of: Bundle.main.bundleURL) ?? ""
        ClusterSettings.probe = {
            ClusterProbe(capabilities: ["macos", "backend:claude"] + (behaviour == "loses" ? [] : ["xcode"]), signins: ["claude": .verified],
                         details: ["os": "macOS", "arch": "arm64", "totalRamGB": 16, "freeRamGB": 8, "build": build, "buildDate": date])
        }
        ClusterSettings.confirmOwner = { _ in true }
        ClusterSettings.checkBackend = { _ in }
        TabMoves.shared.leases = { [] }
        TabMoves.shared.fleet = { FleetConfigFile(workers: []) }
        let restart = GracefulRestartCoordinator.shared, server = device.server
        restart.attachForTesting(manager: device.manager)
        restart.deployReadiness = { DeployHoldMonitor.shared.readiness() }
        (restart.pollInterval, restart.replyGraceDelay) = (0.2, 0.05)
        restart.relaunchHandler = { _ in
            server.stop()
            StateStore.shared.waitForTranscriptSaves()
            CrashRecovery.markCleanExit()
            HeadlessHost.restartInPlace(gracefulRestart: true, alreadyCheckpointed: true)
        }
        // The real rollout waits ten minutes on the first device; the order of things is the same.
        UpgradeAgent.shared.patience = (15, 10, 4)
        // Negative controls, by hand: CANTRIP_UPGRADE_BREAK=turns|guard|holds has to make this suite fail.
        switch ProcessInfo.processInfo.environment["CANTRIP_UPGRADE_BREAK"] {
        case "turns": UpgradeAgent.shared.restart = { try restart.request(mode: .now, reason: "Negative control", from: nil) }
        case "holds": (UpgradeAgent.shared.readiness, restart.deployReadiness) = ({ .clear }, { .clear })
        default: break
        }
        let t = UpgradeKeeper.shared
        (t.timing.canarySoakMs, t.timing.soakMs, t.timing.returnMs, t.timing.checkMs, t.timing.awayMs) = (3_000, 1_500, 30_000, 6_000, 5_000)
        ClusterSettings.start()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 0.05)
        timer.setEventHandler { MainActor.assumeIsolated { UpgradeHost.shared?.step() } }
        timer.resume()
        self.timer = timer
    }

    /// The test asks in a file and reads the answer from another.
    private func step() {
        let file = folder.appendingPathComponent("ask")
        guard let data = try? Data(contentsOf: file), let ask = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        try? FileManager.default.removeItem(at: file)
        Task { @MainActor in
            var out: [String: Any] = [:]
            do {
                if let settings = ask["settings"] as? [String: Any] { out = try await SettingsManifest.handle(settings, local: ask["remote"] == nil) }
                if let address = ask["join"] as? String { out["code"] = try await ClusterSettings.member.requestJoin(address, name: name) }
                if ask["poll"] != nil {
                    out["state"] = try await ClusterSettings.member.pollJoin()
                    ClusterSettings.refresh()
                }
                if ask["page"] != nil { out = SettingsManifest.manifest(local: ask["remote"] == nil) }
                if let turn = ask["turn"] as? String {
                    let tab = try device.tab(in: folder.appendingPathComponent("projects"))
                    tab.submit(turn)
                    out["id"] = tab.id.uuidString
                }
            } catch { out = ["error": (error as? ClusterError)?.message ?? (error as? SettingsManifestError)?.message ?? "\(error)"] }
            try? JSONSerialization.data(withJSONObject: out).write(to: folder.appendingPathComponent("answer"), options: .atomic)
        }
    }
}
