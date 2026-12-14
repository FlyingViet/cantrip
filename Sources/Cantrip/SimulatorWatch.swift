import Foundation

/// Swift CLI bridge for `cantrip sim watch` (60fps simulator video recording, automated
/// flicker/jump/reversal/blank frame analysis, and labeled 4x3 contact-sheet PNG generation).
/// Delegates frame processing to the bundled or checkout `sim-watch.py` script.
enum SimulatorWatch {
    enum WatchError: LocalizedError {
        case scriptNotFound([String])
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .scriptNotFound(let checked):
                return "Could not find sim-watch.py (checked: \(checked.joined(separator: ", ")))."
            case .launchFailed(let message):
                return "Could not launch sim-watch.py: \(message)"
            }
        }
    }

    static func resolveScriptURL(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath
    ) -> (url: URL?, checked: [String]) {
        let fm = FileManager.default
        var candidates: [URL] = [
            bundleURL.appendingPathComponent("Contents/Resources/bin/sim-watch.py"),
            URL(fileURLWithPath: currentDirectoryPath).appendingPathComponent("Scripts/sim-watch.py"),
        ]
        if let exec = executableURL?.resolvingSymlinksInPath() {
            // Inside `Cantrip.app/Contents/MacOS/Cantrip` -> check `../Resources/bin/sim-watch.py`
            // and checkout sibling `Scripts/sim-watch.py`.
            let macOSDir = exec.deletingLastPathComponent()
            let contentsDir = macOSDir.deletingLastPathComponent()
            let appDir = contentsDir.deletingLastPathComponent()
            let repoDir = appDir.deletingLastPathComponent()
            candidates.append(contentsDir.appendingPathComponent("Resources/bin/sim-watch.py"))
            candidates.append(repoDir.appendingPathComponent("Scripts/sim-watch.py"))
        }
        var seen: Set<String> = []
        var checked: [String] = []
        for candidate in candidates {
            let path = candidate.standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            checked.append(path)
            if fm.isReadableFile(atPath: path) {
                return (candidate, checked)
            }
        }
        return (nil, checked)
    }

    static func pythonExecutable() -> String {
        let fm = FileManager.default
        for candidate in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"] {
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return "/usr/bin/python3"
    }

    static func run(arguments: [String]) throws -> Int32 {
        let resolved = resolveScriptURL()
        guard let scriptURL = resolved.url else {
            throw WatchError.scriptNotFound(resolved.checked)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: pythonExecutable())
        process.arguments = [scriptURL.path] + arguments
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let currentPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !currentPath.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(currentPath)"
        }
        process.environment = env
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        do {
            try process.run()
        } catch {
            throw WatchError.launchFailed(error.localizedDescription)
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
