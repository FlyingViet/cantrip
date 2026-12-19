import CryptoKit
import Darwin
import Foundation

/// A configured Agent Client Protocol (ACP) coding agent CLI profile that runs over stdio JSON-RPC 2.0.
/// Examples: OpenCode (`opencode acp`), Gemini CLI (`gemini --experimental-acp`),
/// Cursor Agent (`cursor-agent acp`), Kiro (`kiro-cli acp`), or any custom ACP binary.
struct ACPAgentProfile: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var executable: String
    var arguments: [String]
    var environment: [String: String]
    var workingDirectory: String?
    var presetID: String?
    var enabled: Bool

    init(
        id: String = UUID().uuidString,
        name: String,
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        presetID: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.presetID = presetID
        self.enabled = enabled
    }

    var commandSummary: String {
        let exeName = URL(fileURLWithPath: executable).lastPathComponent
        let tail = arguments.isEmpty ? "" : " " + arguments.joined(separator: " ")
        return "\(exeName)\(tail)"
    }

    /// JSON representation for `/api/v1/acp/profiles` — redacts env values to key names + `hasValue`
    /// so paired clients never receive raw user-configured API keys over REST snapshots.
    func remoteSnapshot(resolvedExecutable: String?) -> [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "name": name,
            "executable": executable,
            "arguments": arguments,
            "envKeys": environment.keys.sorted(),
            "enabled": enabled,
            "available": resolvedExecutable != nil,
            "commandSummary": commandSummary,
        ]
        if let resolvedExecutable { obj["resolvedExecutable"] = resolvedExecutable }
        if let workingDirectory, !workingDirectory.isEmpty { obj["workingDirectory"] = workingDirectory }
        if let presetID, !presetID.isEmpty { obj["presetID"] = presetID }
        return obj
    }
}

/// Built-in preset definition for well-known ACP-compatible CLIs.
struct ACPPreset: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let binaryNames: [String]
    let arguments: [String]
    let installHint: String
}

/// Validation errors for ACP profile CRUD.
struct ACPProfileError: LocalizedError, Equatable {
    let status: Int
    let message: String
    init(_ status: Int = 400, _ message: String) {
        self.status = status
        self.message = message
    }
    var errorDescription: String? { message }
}

/// Durable, symlink-safe store for user-configured ACP agent profiles under
/// `~/Library/Application Support/Cantrip/acp-profiles.json` (mode `0600`), plus preset
/// auto-detection and strict allowlisted child-process environment construction.
final class ACPAgentProfileStore: @unchecked Sendable {
    static let shared = ACPAgentProfileStore()

    /// Well-known ACP-compatible coding agents auto-detected on the Mac.
    static let builtInPresets: [ACPPreset] = [
        ACPPreset(
            id: "opencode",
            name: "OpenCode",
            binaryNames: ["opencode"],
            arguments: ["acp"],
            installHint: "brew install opencode"
        ),
        ACPPreset(
            id: "gemini-cli",
            name: "Gemini CLI",
            binaryNames: ["gemini"],
            arguments: ["--experimental-acp"],
            installHint: "npm install -g @google/gemini-cli"
        ),
        ACPPreset(
            id: "cursor-acp",
            name: "Cursor Agent",
            binaryNames: ["cursor-agent", "agent"],
            arguments: ["acp"],
            installHint: "Install Cursor CLI (`cursor-agent`)"
        ),
        ACPPreset(
            id: "kiro",
            name: "Kiro",
            binaryNames: ["kiro-cli"],
            arguments: ["acp"],
            installHint: "Install Kiro CLI (`kiro-cli`)"
        ),
    ]

    /// Safe baseline environment keys forwarded to spawned ACP subprocesses.
    /// Deliberately excludes unrelated host secrets/tokens (`*_SECRET`, `*_TOKEN`, `*_KEY`, etc.)
    /// unless explicitly configured on that specific ACP profile's `environment` map.
    static let allowlistedHostEnvKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "LC_CTYPE",
        "TERM", "TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME",
        "XDG_STATE_HOME", "SSH_AUTH_SOCK", "SSL_CERT_FILE", "SSL_CERT_DIR",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
    ]

    /// Keys an ACP profile may never override because they can hijack dynamic linking or Cantrip internals.
    static let blockedProfileEnvKeys: Set<String> = [
        "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH",
        "DYLD_FALLBACK_LIBRARY_PATH", "LD_PRELOAD", "LD_LIBRARY_PATH",
        "CANTRIP_TAB_ID", "CANTRIP_POLICY_HOST", "SUDO_ASKPASS", "SSH_ASKPASS",
    ]

    private let lock = NSLock()
    private let fileURL: URL
    private var cachedProfiles: [ACPAgentProfile]?

    init(fileURL: URL = CantripPaths.appSupport("acp-profiles.json")) {
        self.fileURL = fileURL
    }

    /// Loads saved custom/preset profiles from disk (empty if none saved yet).
    func loadProfiles() -> [ACPAgentProfile] {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedProfiles { return cached }
        let loaded = readFromDiskLocked()
        cachedProfiles = loaded
        return loaded
    }

    /// Saves `profiles` atomically with `0600` permissions (refusing symlink targets).
    func saveProfiles(_ profiles: [ACPAgentProfile]) throws {
        for profile in profiles {
            try Self.validate(profile)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profiles)

        lock.lock()
        defer { lock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var st = stat()
        if lstat(fileURL.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw ACPProfileError(500, "Refusing to overwrite symlink ACP profiles file.")
        }
        let tmp = dir.appendingPathComponent(".acp-profiles-\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ACPProfileError(500, "Could not save ACP profiles (errno \(errno)).")
        }
        var ok = true
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress, !buf.isEmpty {
                ok = (write(fd, base, buf.count) == buf.count)
            }
        }
        _ = fchmod(fd, 0o600)
        _ = fsync(fd)
        Darwin.close(fd)
        guard ok else {
            unlink(tmp.path)
            throw ACPProfileError(500, "Could not write ACP profiles file.")
        }
        if rename(tmp.path, fileURL.path) != 0 {
            unlink(tmp.path)
            throw ACPProfileError(500, "Could not commit ACP profiles file.")
        }
        cachedProfiles = profiles
    }

    /// Inserts or replaces one profile by `id`.
    @discardableResult
    func upsert(_ profile: ACPAgentProfile) throws -> [ACPAgentProfile] {
        try Self.validate(profile)
        var list = loadProfiles()
        if let idx = list.firstIndex(where: { $0.id == profile.id }) {
            list[idx] = profile
        } else {
            guard list.count < 32 else {
                throw ACPProfileError(400, "Maximum of 32 ACP agent profiles reached.")
            }
            list.append(profile)
        }
        try saveProfiles(list)
        return list
    }

    @discardableResult
    func delete(id: String) throws -> [ACPAgentProfile] {
        var list = loadProfiles()
        list.removeAll { $0.id == id }
        try saveProfiles(list)
        return list
    }

    /// Scans `ToolPath` for installed built-in ACP presets without overwriting user-edited profiles.
    func detectInstalledPresets(searchPATH: String? = nil) -> [ACPAgentProfile] {
        var detected: [ACPAgentProfile] = []
        for preset in Self.builtInPresets {
            for binary in preset.binaryNames {
                if let resolved = Self.resolveExecutable(binary, searchPATH: searchPATH) {
                    detected.append(ACPAgentProfile(
                        id: "preset:\(preset.id)",
                        name: preset.name,
                        executable: resolved,
                        arguments: preset.arguments,
                        environment: [:],
                        workingDirectory: nil,
                        presetID: preset.id,
                        enabled: true
                    ))
                    break
                }
            }
        }
        return detected
    }

    /// Adds any newly detected built-in presets not already saved, returning the full saved list.
    @discardableResult
    func mergeDetectedPresets(searchPATH: String? = nil) throws -> (profiles: [ACPAgentProfile], added: Int) {
        var list = loadProfiles()
        let detected = detectInstalledPresets(searchPATH: searchPATH)
        var added = 0
        for candidate in detected {
            let exists = list.contains {
                $0.id == candidate.id || ($0.presetID != nil && $0.presetID == candidate.presetID)
            }
            if !exists {
                list.append(candidate)
                added += 1
            }
        }
        if added > 0 {
            try saveProfiles(list)
        }
        return (list, added)
    }

    /// Effective selectable profiles: saved enabled profiles first, plus any installed built-in
    /// presets that haven't been saved or explicitly disabled yet.
    func effectiveProfiles(searchPATH: String? = nil) -> [ACPAgentProfile] {
        let saved = loadProfiles()
        var out = saved.filter(\.enabled)
        let savedIDs = Set(saved.map(\.id))
        let savedPresetIDs = Set(saved.compactMap(\.presetID))
        for preset in detectInstalledPresets(searchPATH: searchPATH) {
            if !savedIDs.contains(preset.id),
               preset.presetID.map({ !savedPresetIDs.contains($0) }) ?? true {
                out.append(preset)
            }
        }
        return out
    }

    func profile(id: String?, defaultID: String? = nil, searchPATH: String? = nil) -> ACPAgentProfile? {
        let all = effectiveProfiles(searchPATH: searchPATH)
        if let id, !id.isEmpty, let match = all.first(where: { $0.id == id }) {
            return match
        }
        if let defaultID, !defaultID.isEmpty, let match = all.first(where: { $0.id == defaultID }) {
            return match
        }
        return all.first
    }

    /// Resolves `executable` to an absolute executable path (never shell-interpolated).
    /// Accepts absolute paths (including `~/...`) or bare binary names found on `ToolPath`.
    static func resolveExecutable(_ raw: String, searchPATH: String? = nil) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let fm = FileManager.default
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            let clean = URL(fileURLWithPath: expanded).standardizedFileURL.path
            return isRegularExecutable(clean, fm: fm) ? clean : nil
        }
        guard !trimmed.contains("/") else { return nil }
        let pathValue = searchPATH ?? ToolPath.value(inherited: ProcessInfo.processInfo.environment["PATH"])
        for dir in pathValue.split(separator: ":").map(String.init) where dir.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(trimmed).standardizedFileURL.path
            if isRegularExecutable(candidate, fm: fm) {
                return candidate
            }
        }
        return nil
    }

    private static func isRegularExecutable(_ path: String, fm: FileManager) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        return fm.isExecutableFile(atPath: path)
    }

    /// Builds a strict, least-privilege environment for an ACP subprocess:
    /// allowlisted host keys + `ToolPath` + `EnvironmentProfiles` + profile's explicit env map
    /// (blocking `DYLD_*`/`LD_*`/Cantrip-internal overrides) + `CANTRIP_TAB_ID`.
    static let allowedTerminalEnvKeys: Set<String> = [
        "TERM", "LANG", "NO_COLOR", "CLICOLOR", "COLORTERM", "FORCE_COLOR",
        "CI", "TZ", "COLUMNS", "LINES", "PAGER",
    ]

    /// Strict allowlist of non-code-injection environment variables an ACP agent may pass via `terminal/create`.
    static func isSafeTerminalEnvKey(_ rawKey: String) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidEnvKey(key) else { return false }
        let upper = key.uppercased()
        if allowedTerminalEnvKeys.contains(upper) { return true }
        return upper.hasPrefix("LC_")
    }

    /// Deterministic SHA-256 digest of a profile's environment dictionary (used in `launchSignature`
    /// so rotating, adding, or removing any secret restarts the ACP subprocess without logging values).
    static func environmentDigest(_ env: [String: String]) -> String {
        guard !env.isEmpty else { return "empty" }
        var hasher = SHA256()
        for key in env.keys.sorted() {
            hasher.update(data: Data(key.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data((env[key] ?? "").utf8))
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func buildChildEnvironment(
        profile: ACPAgentProfile,
        workdir: String,
        tabID: UUID?,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env: [String: String] = [:]
        for key in allowlistedHostEnvKeys {
            if let value = inherited[key] { env[key] = value }
        }
        env["PATH"] = ToolPath.value(inherited: inherited["PATH"])
        if let envProfile = EnvironmentProfiles.resolved(for: workdir) {
            EnvironmentProfiles.apply(envProfile, to: &env)
        }
        for (rawKey, value) in profile.environment {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty,
                  !blockedProfileEnvKeys.contains(key.uppercased()),
                  !key.uppercased().hasPrefix("DYLD_"),
                  !key.uppercased().hasPrefix("LD_"),
                  isValidEnvKey(key) else { continue }
            env[key] = value
        }
        env["NO_COLOR"] = "1"
        if let tabID {
            env[TabInsight.tabIDVariable] = tabID.uuidString
        }
        env[TabInsight.backendVariable] = BackendKind.acp.rawValue
        return env
    }

    static func validate(_ profile: ACPAgentProfile) throws {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80 else {
            throw ACPProfileError(400, "Profile name must be between 1 and 80 characters.")
        }
        let exe = profile.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !exe.isEmpty, exe.count <= 512,
              !exe.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw ACPProfileError(400, "Provide a valid executable name or absolute path.")
        }
        if exe.contains("/"), !exe.hasPrefix("/"), !exe.hasPrefix("~/") {
            throw ACPProfileError(400, "Executable path must be an absolute path or a bare command name on PATH.")
        }
        guard profile.arguments.count <= 64 else {
            throw ACPProfileError(400, "Too many arguments (max 64).")
        }
        for arg in profile.arguments where arg.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" }) {
            throw ACPProfileError(400, "Arguments cannot contain NUL or newline characters.")
        }
        if let dir = profile.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/"),
                  !expanded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw ACPProfileError(400, "Working directory override must be an absolute path.")
            }
            do {
                _ = try WorkspaceSandbox.validatedWorkspaceRoot(expanded)
            } catch {
                throw ACPProfileError(400, "Working directory override cannot be a broad root (such as / or ~): \(error.localizedDescription)")
            }
        }
        guard profile.environment.count <= 64 else {
            throw ACPProfileError(400, "Too many environment variables (max 64).")
        }
        for (key, value) in profile.environment {
            guard isValidEnvKey(key),
                  !blockedProfileEnvKeys.contains(key.uppercased()),
                  !key.uppercased().hasPrefix("DYLD_"),
                  !key.uppercased().hasPrefix("LD_"),
                  value.count <= 8_192,
                  !value.unicodeScalars.contains(where: { $0 == "\0" }) else {
                throw ACPProfileError(400, "Invalid or restricted environment variable '\(key)'.")
            }
        }
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.count <= 128 else { return false }
        let scalars = key.unicodeScalars
        guard let first = scalars.first,
              (first >= "A" && first <= "Z") || (first >= "a" && first <= "z") || first == "_" else {
            return false
        }
        return scalars.allSatisfy {
            ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "_"
        }
    }

    private func readFromDiskLocked() -> [ACPAgentProfile] {
        let fd = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= 1_048_576 else { return [] }
        var data = Data(count: Int(st.st_size))
        let n = data.withUnsafeMutableBytes { buf -> Int in
            guard let base = buf.baseAddress else { return -1 }
            return read(fd, base, buf.count)
        }
        guard n == Int(st.st_size) else { return [] }
        return (try? JSONDecoder().decode([ACPAgentProfile].self, from: data)) ?? []
    }
}
