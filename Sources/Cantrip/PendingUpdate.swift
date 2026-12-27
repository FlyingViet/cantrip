import Darwin
import Foundation
import Security

/// macOS checks privacy grants such as Screen Recording and Accessibility
/// against the running app's files, so replacing the bundle under a live
/// Cantrip makes those checks fail until it is reopened. While Cantrip is
/// running, `make app` therefore stages the signed build beside it
/// (`.Cantrip.app.pending`), and the next launch installs it before anything
/// else starts.
enum PendingUpdate {
    enum Outcome: Equatable {
        case none
        case installed
        case discarded(String)
        case deferred(String)
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private static var launchedExecutable: FileIdentity?

    static func pendingURL(for app: URL) -> URL {
        app.deletingLastPathComponent()
            .appendingPathComponent(".\(app.lastPathComponent).pending", isDirectory: true)
    }

    static func previousURL(for app: URL) -> URL {
        app.deletingLastPathComponent()
            .appendingPathComponent(".\(app.lastPathComponent).previous", isDirectory: true)
    }

    /// The bundle that the next launch will run.
    static func nextLaunchBundle(for app: URL) -> URL {
        let pending = pendingURL(for: app)
        return isDirectory(pending) ? pending : app
    }

    struct StagedBuild: Equatable {
        let identity: String
        let date: String?
    }

    /// The staged build that the next launch will install. Builds the next
    /// launch would discard as not newer are left out.
    static func stagedBuild(for app: URL) -> StagedBuild? {
        let pending = pendingURL(for: app)
        guard isDirectory(pending), let identity = buildIdentity(of: pending),
              notNewerProblem(pending: pending, installed: app) == nil else { return nil }
        return StagedBuild(identity: identity, date: buildDate(of: pending))
    }

    /// Runs first at launch. When a staged build is installed, this process
    /// hands off to a fresh launch of the updated app before the app starts.
    static func installIfReady() {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return }
        if let hold = heldAtLaunch(app: app, hold: launchHold) {
            Log.write("update: kept staged build because \(hold)")
            return
        }
        let bundleIdentifier = Bundle.main.bundleIdentifier
        // A release install takes only Cantrip's notarized Developer ID build, as its updater staged it:
        // /Applications is writable by any admin process, and this swap bypasses Gatekeeper.
        let requirement = CantripInstall.isRelease(app) ? releaseRequirement(bundleIdentifier: bundleIdentifier ?? "") : nil
        let outcome = install(
            app: app,
            validate: { signatureProblem(in: $0, bundleIdentifier: bundleIdentifier, requirement: requirement) },
            otherInstanceRunning: { CrashRecovery.hasRunningInstance(from: app.path) },
            keepsPrevious: UpgradeTrial.keeps(app: app, pending: buildIdentity(of: pendingURL(for: app)))
        )
        switch outcome {
        case .none:
            return
        case .discarded(let reason), .deferred(let reason):
            Log.write("update: \(reason)")
        case .installed:
            Log.write("update: installed staged build \(buildIdentity(of: app) ?? "unknown"); starting it")
            UpgradeTrial.installed(app: app, previous: previousURL(for: app))
            Log.flush()
            HostLock.release()
            // Relaunch through Launch Services: macOS hides the menu bar icon of
            // a process that exec'd a new image after launch. A headless host has no
            // menu bar icon and must keep its arguments, so it execs in place.
            if !HostMode.isHeadless, open(app) {
                exit(EXIT_SUCCESS)
            }
            if !HostMode.isHeadless {
                Log.write("update: could not open the installed build; starting it in this process")
            }
            Log.flush()
            let executable = app.appendingPathComponent("Contents/MacOS")
                .appendingPathComponent(Bundle.main.executableURL?.lastPathComponent ?? "Cantrip").path
            execv(executable, CommandLine.unsafeArgv)
            Log.write("update: could not start the installed build (\(String(cString: strerror(errno)))); continuing with the previous process")
        }
    }

    /// Why a staged build may not be installed at this launch (a deploy hold); nil when it may.
    /// The host sets it before `installIfReady`. The build stays staged and installs once the
    /// hold has ended and nothing is running.
    static var launchHold: () -> String? = { nil }

    /// The hold that keeps `app`'s staged build where it is; nil with nothing staged or no hold.
    static func heldAtLaunch(app: URL, hold: () -> String?) -> String? {
        isDirectory(pendingURL(for: app)) ? hold() : nil
    }

    static func install(app: URL,
                        validate: (URL) -> String?,
                        otherInstanceRunning: () -> Bool,
                        keepsPrevious: Bool = false,
                        waitTimeout: TimeInterval = 15,
                        pollInterval: TimeInterval = 0.25) -> Outcome {
        let fileManager = FileManager.default
        let pending = pendingURL(for: app)
        guard isDirectory(pending) else { return .none }

        if let problem = validate(pending) ?? notNewerProblem(pending: pending, installed: app) {
            try? fileManager.removeItem(at: pending)
            return .discarded("discarded staged build: \(problem)")
        }

        // Quit and reopen can overlap briefly; never swap files under a live instance.
        let deadline = Date().addingTimeInterval(waitTimeout)
        while otherInstanceRunning() {
            guard Date() < deadline else {
                return .deferred("kept staged build because another Cantrip from \(app.path) is still running")
            }
            Thread.sleep(forTimeInterval: pollInterval)
        }

        let previous = previousURL(for: app)
        try? fileManager.removeItem(at: previous)
        if isDirectory(app) {
            guard renamex_np(pending.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
                return .deferred("could not install staged build: \(String(cString: strerror(errno)))")
            }
            // The old bundle now sits at the pending path. Move it away first so
            // a failed deletion can never be mistaken for a newer staged build.
            if rename(pending.path, previous.path) == 0 {
                if !keepsPrevious { try? fileManager.removeItem(at: previous) }
            } else {
                try? fileManager.removeItem(at: pending)
            }
        } else {
            guard rename(pending.path, app.path) == 0 else {
                return .deferred("could not install staged build: \(String(cString: strerror(errno)))")
            }
        }
        return .installed
    }

    /// Release builds' Developer ID team.
    static let releaseTeamIdentifier = "9M3XNFG4J7"

    /// Cantrip's release build: Developer ID Application from Apple's Developer ID CA, this team and
    /// bundle, notarized (stapled or online).
    static func releaseRequirement(bundleIdentifier: String) -> String {
        "anchor apple generic and identifier \"\(bundleIdentifier)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(releaseTeamIdentifier)\" and notarized"
    }

    /// Why `bundle` can't be installed: missing metadata, another app, or an invalid signature, or
    /// one that doesn't meet `requirement` when given.
    static func signatureProblem(in bundle: URL, bundleIdentifier: String?, requirement text: String? = nil) -> String? {
        guard let info = NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let identifier = info["CFBundleIdentifier"] as? String else {
            return "missing app metadata"
        }
        if let bundleIdentifier, identifier != bundleIdentifier {
            return "bundle identifier \(identifier) does not match \(bundleIdentifier)"
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else {
            return "unreadable code signature"
        }
        var requirement: SecRequirement?
        if let text {
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess else {
                return "invalid signing requirement"
            }
        }
        let flags = SecCSFlags(rawValue: UInt32(kSecCSCheckAllArchitectures)
            | UInt32(kSecCSStrictValidate) | UInt32(kSecCSCheckNestedCode))
        let status = SecStaticCodeCheckValidity(code, flags, requirement)
        if status == errSecCSReqFailed { return "not Cantrip's notarized Developer ID build" }
        guard status == errSecSuccess else { return "invalid code signature (\(status))" }
        return nil
    }

    /// Records the executable this process started from.
    static func recordLaunchedExecutable(_ path: String? = Bundle.main.executablePath) {
        launchedExecutable = identity(of: path)
    }

    /// True when this process's executable was replaced or removed after
    /// launch. macOS privacy checks are then unreliable until Cantrip reopens.
    static func launchedExecutableReplaced(_ path: String? = Bundle.main.executablePath) -> Bool {
        guard let launchedExecutable else { return false }
        return identity(of: path) != launchedExecutable
    }

    /// Why the next launch would discard `pending` as no newer than `installed`; nil when it would take it.
    static func notNewerProblem(pending: URL, installed: URL) -> String? {
        guard let pendingDate = buildDate(of: pending),
              let installedDate = buildDate(of: installed),
              pendingDate <= installedDate else { return nil }
        return "build \(pendingDate) is not newer than installed build \(installedDate)"
    }

    static func buildDate(of bundle: URL) -> String? {
        info(of: bundle)?["CantripBuildDate"] as? String
    }

    static func buildIdentity(of bundle: URL) -> String? {
        info(of: bundle)?["CantripBuildIdentity"] as? String
    }

    private static func info(of bundle: URL) -> NSDictionary? {
        NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    private static func identity(of path: String?) -> FileIdentity? {
        guard let path else { return nil }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    private static func open(_ app: URL) -> Bool {
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = ["-n", app.path]
        opener.standardInput = FileHandle.nullDevice
        opener.standardOutput = FileHandle.nullDevice
        opener.standardError = FileHandle.nullDevice
        do {
            try opener.run()
            opener.waitUntilExit()
            return opener.terminationStatus == 0
        } catch {
            return false
        }
    }
}
