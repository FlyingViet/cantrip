import CryptoKit
import Foundation

/// The verification gate's stamp inside a source-built app (`Scripts/verify-gate --embed-stamp`,
/// run by `make app`). A restart that would install a staged build reads it first and refuses a
/// build the gate did not pass, unless the caller gives a reason, which is logged.
///
/// This keeps a process honest; it is not a security boundary. Whoever can write the build folder
/// or the gate's cache can write a stamp. Release installs are outside it: their updates are
/// notarized Developer ID builds checked by `PendingUpdate`.
enum VerificationStamp {
    static let schema = 1
    static let resourcePath = "Contents/Resources/verification-stamp.json"
    static let overrideVariable = "CANTRIP_VERIFY_OVERRIDE"

    struct OverrideRequired: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Where the gate keeps stamps, build records and the override log (Verification/gate/store.py).
    static func cacheRoot(environment: [String: String] = ProcessInfo.processInfo.environment,
                          home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        let custom = environment["CANTRIP_VERIFY_CACHE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return custom.isEmpty ? home.appendingPathComponent(".cache/Cantrip/verify-gate", isDirectory: true)
            : URL(fileURLWithPath: custom, isDirectory: true)
    }

    /// Why `bundle` isn't a verified build, or nil when the gate passed for the sources it was built
    /// from and the stamp was made for this very binary. A build made under a logged override at
    /// build time counts as verified here: that decision is already on record.
    static func problem(in bundle: URL, cacheRoot: URL = cacheRoot()) -> String? {
        guard let stamp = json(at: bundle.appendingPathComponent(resourcePath)) else {
            return "it has no verification stamp (it was built without the verification gate)"
        }
        guard stamp["schema"] as? Int == schema else {
            return "its verification stamp has an unknown format"
        }
        guard let source = (stamp["source"] as? [String: Any])?["sha256"] as? String, !source.isEmpty else {
            return "its verification stamp names no source fingerprint"
        }
        let overridden = !((stamp["override"] as? [String: Any])?["reason"] as? String ?? "").isEmpty
        guard stamp["passed"] as? Bool == true || overridden else {
            return "its verification stamp records a gate that did not pass"
        }
        let name = (NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"]
            as? String) ?? "Cantrip"
        guard let binary = sha256(of: bundle.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)) else {
            return "its executable can't be read"
        }
        guard let record = json(at: cacheRoot.appendingPathComponent("builds/\(binary).json")) else {
            return "its executable (sha256 \(binary.prefix(12))) has no build record, so the stamp was not made for it"
        }
        guard record["source_sha256"] as? String == source else {
            return "its executable was built from different sources than its stamp vouches for"
        }
        return nil
    }

    /// The problem with the build the next launch of `app` would install, if any. Nil when nothing
    /// is staged, and for release installs.
    static func stagedBuildProblem(app: URL = Bundle.main.bundleURL, cacheRoot: URL = cacheRoot()) -> String? {
        guard app.pathExtension == "app", !CantripInstall.isRelease(app) else { return nil }
        let staged = PendingUpdate.nextLaunchBundle(for: app)
        guard staged != app else { return nil }
        return problem(in: staged, cacheRoot: cacheRoot)
    }

    /// Fails closed on `problem` unless the caller gave a reason, which is logged before going on.
    static func require(problem: String?, override: String?, action: String, cacheRoot: URL = cacheRoot()) throws {
        guard let problem else { return }
        let reason = override?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reason.isEmpty else {
            throw OverrideRequired(message: """
            Refusing to install the staged build: \(problem).
            Run `Scripts/verify-gate` in the checkout and rebuild with `make app`. \
            In an emergency, repeat this with --unverified "WHY"; the reason is logged.
            """)
        }
        logOverride(action: action, reason: reason, problem: problem, cacheRoot: cacheRoot)
    }

    static func logOverride(action: String, reason: String, problem: String, cacheRoot: URL = cacheRoot()) {
        let entry: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()), "action": action, "reason": reason,
            "blocked_because": problem,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        let log = cacheRoot.appendingPathComponent("overrides.log")
        try? FileManager.default.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data + Data("\n".utf8))
    }

    private static func json(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
