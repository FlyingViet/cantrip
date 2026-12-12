import Foundation

/// Finds the CLIs Cantrip runs (copilot, claude, gh, tailscale) the same way everywhere.
///
/// A configured path wins when it's executable; a configured bare name is looked up instead of the
/// default name. Otherwise: the PATH Cantrip gives the tools it starts (ToolPath), then the tool's
/// own install folders, then deterministic macOS user/package-manager directories — directly via
/// executable checks without ever invoking a login shell (`/bin/zsh -l`) or running user dotfiles.
/// Found paths are remembered while they stay executable; a miss isn't, so a CLI installed later
/// is found on the next lookup.
final class ToolLocator: @unchecked Sendable {
    static let shared = ToolLocator()

    private let home: String
    private let inheritedPATH: String?
    private let fallbackLookup: (String) -> String?
    private let lock = NSLock()
    private var found: [String: String] = [:]

    init(home: String = NSHomeDirectory(),
         inheritedPATH: String? = ProcessInfo.processInfo.environment["PATH"],
         loginShell: ((String) -> String?)? = nil) {
        self.home = home
        self.inheritedPATH = inheritedPATH
        self.fallbackLookup = loginShell ?? { name in
            ToolLocator.directFallbackPath(name, home: home, inheritedPATH: inheritedPATH)
        }
    }

    static let copilotFolders = ["~/.npm-global/bin"]
    static let claudeFolders = ["~/.claude/local"]

    var copilot: String? { copilot(configured: "") }
    func copilot(configured: String, askLoginShell: Bool = true) -> String? {
        path(for: "copilot", configured: configured, extraFolders: Self.copilotFolders, askLoginShell: askLoginShell)
    }

    /// What to run for Copilot without extra fallback scanning: the located path, or the configured
    /// value (`copilot` when blank) for the CLI's own lookup to resolve or report missing.
    func copilotCommand(configured: String) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespaces)
        return copilot(configured: trimmed, askLoginShell: false) ?? (trimmed.isEmpty ? "copilot" : trimmed)
    }

    var claude: String? { claude(configured: "") }
    func claude(configured: String, askLoginShell: Bool = true) -> String? {
        path(for: "claude", configured: configured, extraFolders: Self.claudeFolders, askLoginShell: askLoginShell)
    }

    static let codexFolders = ["~/.local/bin", "~/.npm-global/bin"]
    var codex: String? { codex(configured: "") }
    func codex(configured: String, askLoginShell: Bool = true) -> String? {
        path(for: "codex", configured: configured, extraFolders: Self.codexFolders, askLoginShell: askLoginShell)
    }

    var gh: String? { path(for: "gh") }

    var tailscale: String? {
        let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        return Self.isExecutable(app) ? app : path(for: "tailscale")
    }

    /// `extraFolders` may start with `~/` for the home folder.
    func path(for name: String, configured: String = "", extraFolders: [String] = [],
              askLoginShell: Bool = true) -> String? {
        let configured = configured.trimmingCharacters(in: .whitespaces)
        if configured.contains("/") { return Self.isExecutable(configured) ? configured : nil }
        let name = configured.isEmpty ? name : configured
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("/") else { return nil }
        if let cached = lock.withLock({ found[name] }), Self.isExecutable(cached) { return cached }

        let folders = ToolPath.value(inherited: inheritedPATH, home: home).split(separator: ":").map(String.init)
            + extraFolders.map { $0.hasPrefix("~/") ? home + $0.dropFirst() : $0 }
        var path = folders.lazy.map { "\($0)/\(name)" }.first(where: Self.isExecutable)
        if path == nil, askLoginShell {
            path = fallbackLookup(name).flatMap { $0.hasPrefix("/") && Self.isExecutable($0) ? $0 : nil }
        }
        if let path { lock.withLock { found[name] = path } }
        return path
    }

    /// Direct executable/PATH lookup across deterministic macOS user and package-manager directories.
    /// Never spawns `/bin/zsh -l` or executes user shell startup files (`.zshrc` / `.zprofile`).
    static func loginShellPath(_ name: String) -> String? {
        directFallbackPath(name, home: NSHomeDirectory(), inheritedPATH: ProcessInfo.processInfo.environment["PATH"])
    }

    static func directFallbackPath(_ name: String, home: String, inheritedPATH: String?) -> String? {
        guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("/") else { return nil }
        var folders: [String] = []
        var seen: Set<String> = []
        func add(_ dir: String) {
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            folders.append(trimmed)
        }
        for dir in ToolPath.value(inherited: inheritedPATH, home: home).split(separator: ":").map(String.init) {
            add(dir)
        }
        for rel in [
            ".local/bin",
            ".npm-global/bin",
            ".claude/local",
            ".volta/bin",
            ".asdf/shims",
            ".mise/shims",
            ".local/share/mise/shims",
            ".cargo/bin",
            "go/bin",
            "Library/pnpm",
        ] {
            add("\(home)/\(rel)")
        }
        for dir in nvmNodeBinDirectories(home: home) { add(dir) }
        for dir in [
            "/opt/homebrew/bin", "/opt/homebrew/sbin",
            "/usr/local/bin", "/usr/local/sbin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin",
        ] {
            add(dir)
        }
        return folders.lazy.map { "\($0)/\(name)" }.first(where: isExecutable)
    }

    /// Scans `~/.nvm/versions/node/*/bin` directly via `FileManager` (newest semver first) without
    /// invoking nvm's shell scripts.
    private static func nvmNodeBinDirectories(home: String) -> [String] {
        let root = "\(home)/.nvm/versions/node"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: root) else { return [] }
        let sorted = entries.sorted { lhs, rhs in
            compareSemverDescending(lhs, rhs)
        }
        return sorted.map { "\(root)/\($0)/bin" }
    }

    private static func compareSemverDescending(_ lhs: String, _ rhs: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            let trimmed = s.hasPrefix("v") ? String(s.dropFirst()) : s
            return trimmed.split(separator: ".").map { Int($0) ?? 0 }
        }
        let a = parts(lhs), b = parts(rhs)
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return lhs > rhs
    }

    private static func isExecutable(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}
