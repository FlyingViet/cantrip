import Darwin
import Foundation

/// A cluster upgrade's trial period on this device (design section 14.2, item 6): the build before stays
/// beside the app, and a small process started from it puts it back when the new one doesn't start, stops
/// reporting or is sent back. It exists only from the restart into a cluster upgrade until that is settled.
struct UpgradeTrial: Codable, Equatable {
    enum Phase: String, Codable {
        /// The new build is unpacked beside the app's data.
        case fetched
        /// Staged for the next launch, which waits until nothing runs here.
        case armed
        /// Installed; the build before is kept and the guard watches.
        case trial
        /// The coordinator, or this device, wants the build before.
        case revert
        case reverted, failed, committed
        var isSettled: Bool { self == .reverted || self == .failed || self == .committed }
    }
    /// The rollout and which try of it on this device.
    var rollout: String
    var attempt: Int
    var build: String
    var from: String
    var app: String
    var phase: Phase
    var detail = ""
    /// How this host was started, to start the build before the same way.
    var headless = false
    var arguments: [String] = []
    /// The first sign of life may take longer than the ones after it.
    var startSeconds = 180.0
    var silentSeconds = 120.0
    var goneSeconds = 20.0

    // MARK: Files

    static var folder: URL { CantripPaths.appSupport("cluster/upgrade") }
    static var file: URL { folder.appendingPathComponent("trial.json") }
    private static var alive: URL { folder.appendingPathComponent("alive") }
    private static var verdict: URL { folder.appendingPathComponent("verdict.json") }
    private static var lock: URL { folder.appendingPathComponent("guard.lock") }

    static func load(_ file: URL = file) -> UpgradeTrial? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(UpgradeTrial.self, from: data)
    }

    /// What the guard did, which outlives it: the build before reads this when it is back.
    static func settled() -> UpgradeTrial? { load(verdict) }

    func save(_ file: URL = file) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
        chmod(file.path, 0o600)
    }

    static func forget() {
        for f in [file, alive, verdict] { try? FileManager.default.removeItem(at: f) }
    }

    /// The new build works as far as this device can tell: it said so to the cluster just now.
    static func touch(build: String) { try? Data("\(getpid()) \(build)".utf8).write(to: alive, options: .atomic) }

    // MARK: Install

    /// At launch, before a staged build goes in: whether the one it replaces has to be kept.
    static func keeps(app: URL, pending: String?) -> Bool {
        guard let t = load(), t.phase == .armed else { return false }
        return t.app == app.path && t.build == pending
    }

    /// Right after the swap, still in the old build: the guard starts from the copy that is kept.
    static func installed(app: URL, previous: URL) {
        guard var t = load(), t.phase == .armed else { return }
        try? FileManager.default.removeItem(at: alive)
        try? FileManager.default.removeItem(at: verdict)
        t.phase = .trial
        t.headless = HostMode.isHeadless
        t.arguments = Array(CommandLine.arguments.dropFirst())
        do {
            try t.save()
            try startGuard(previous: previous)
        } catch { Log.write("upgrade: no guard for this trial: \(error.localizedDescription)") }
    }

    static let guardArgument = "--cantrip-upgrade-guard"

    /// Also when a new build finds its trial without a guard: the device restarted in the middle.
    static func ensureGuard() {
        guard let t = load(), t.phase == .trial || t.phase == .revert else { return }
        let previous = PendingUpdate.previousURL(for: URL(fileURLWithPath: t.app))
        guard FileManager.default.fileExists(atPath: previous.path), let fd = WindowLock.lock(lock, wait: 0) else { return }
        close(fd)
        do { try startGuard(previous: previous) } catch { Log.write("upgrade: no guard for this trial: \(error.localizedDescription)") }
    }

    /// In a session of its own: when launchd ends the host it ends the host's process group too.
    private static func startGuard(previous: URL) throws {
        let name = (NSDictionary(contentsOf: previous.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String) ?? "Cantrip"
        _ = try spawn(previous.appendingPathComponent("Contents/MacOS/\(name)").path, [guardArgument])
    }

    @discardableResult
    private static func spawn(_ path: String, _ arguments: [String]) throws -> pid_t {
        var attributes: posix_spawnattr_t?, files: posix_spawn_file_actions_t?
        posix_spawnattr_init(&attributes)
        posix_spawn_file_actions_init(&files)
        defer { posix_spawnattr_destroy(&attributes); posix_spawn_file_actions_destroy(&files) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        for fd in [Int32(0), 1, 2] { posix_spawn_file_actions_addopen(&files, fd, "/dev/null", O_RDWR, 0) }
        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, path, &files, &attributes, &argv, environ)
        guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return pid
    }

    // MARK: The guard

    /// Time that stands still while the Mac sleeps.
    private static func awake() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000 }

    /// `Cantrip --cantrip-upgrade-guard`: waits until the trial is settled, or ends it.
    static func runGuard() {
        guard let held = WindowLock.lock(lock, wait: 2) else { return } // Another one watches.
        defer { if held >= 0 { close(held) } }
        guard let first = load(), first.phase == .trial || first.phase == .revert else { return }
        var heard = false, last = awake(), sign: Date?, ran = awake()
        while true {
            usleep(500_000)
            guard let t = load(), t.rollout == first.rollout, t.attempt == first.attempt else { return }
            if t.phase == .committed {
                try? FileManager.default.removeItem(at: PendingUpdate.previousURL(for: URL(fileURLWithPath: t.app)))
                return
            }
            if t.phase == .revert { return putBack(t, t.detail) }
            guard t.phase == .trial else { return }
            let at = (try? FileManager.default.attributesOfItem(atPath: alive.path))?[.modificationDate] as? Date
            if let at, at != sign, ((try? String(contentsOf: alive, encoding: .utf8)) ?? "").hasSuffix(" \(t.build)") { (sign, last, heard) = (at, awake(), true) }
            // One that ends at once needn't wait for the rest of its time.
            if !running(URL(fileURLWithPath: t.app)).isEmpty { ran = awake() }
            if awake() - ran > t.goneSeconds { return putBack(t, "The new build ended") }
            if awake() - last > (heard ? t.silentSeconds : t.startSeconds) {
                return putBack(t, heard ? "The new build stopped reaching the cluster" : "The new build didn't start")
            }
        }
    }

    private static func putBack(_ t: UpgradeTrial, _ why: String) {
        var t = t
        let app = URL(fileURLWithPath: t.app), previous = PendingUpdate.previousURL(for: app)
        Log.write("upgrade: \(why); putting \(t.from) back")
        // The files first: launchd may start the app again the moment the bad build ends.
        guard renamex_np(previous.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            (t.phase, t.detail) = (.failed, "\(why), and the build before couldn't be put back: \(String(cString: strerror(errno)))")
            try? t.save(verdict)
            return
        }
        (t.phase, t.detail) = (.reverted, why)
        try? t.save(verdict)
        try? t.save()
        end(app)
        try? FileManager.default.removeItem(at: previous)
        let supervised = t.arguments.contains("--supervised") || t.arguments.contains("--engine")
        for _ in 0..<(supervised ? 40 : 0) { // launchd starts it again.
            if HostLock.holder() != nil { return }
            usleep(500_000)
        }
        let name = (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String) ?? "Cantrip"
        do {
            if t.headless, !t.arguments.contains("--engine") { try spawn(app.appendingPathComponent("Contents/MacOS/\(name)").path, t.arguments) }
            else { try spawn("/usr/bin/open", ["-n", app.path]) }
        } catch { Log.write("upgrade: couldn't start \(t.from): \(error.localizedDescription)") }
        Log.flush()
    }

    /// Ends the host that runs the bad build. One that never took the lock is found by the pid it was started with.
    private static func end(_ app: URL) {
        var pids = Set([HostLock.holder()?.pid].compactMap { $0 })
        if let pid = (try? String(contentsOf: alive, encoding: .utf8))?.split(separator: " ").first.flatMap({ pid_t($0) }) { pids.insert(pid) }
        pids.formUnion(running(PendingUpdate.previousURL(for: app)))
        pids.remove(getpid())
        for pid in pids { kill(pid, SIGTERM) }
        for _ in 0..<50 where pids.contains(where: { kill($0, 0) == 0 }) { usleep(100_000) }
        for pid in pids where kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    /// This user's processes that run this copy of the app, by the file they run.
    private static func running(_ app: URL) -> [pid_t] {
        // The kernel names a program by its real path.
        let folder = (realpath(app.path, nil).map { p in defer { free(p) }; return String(cString: p) } ?? app.path) + "/Contents/MacOS/"
        var pids = [pid_t](repeating: 0, count: 8192)
        let count = Int(proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))) / MemoryLayout<pid_t>.size
        return pids.prefix(count).filter { pid in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            return pid > 0 && proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path).hasPrefix(folder)
        }
    }
}
