import CryptoKit
import Foundation
import Security
#if canImport(CantripCluster)
import CantripCluster

/// One signed build on its way to the other devices (design section 14.2, item 1). The owner's approval
/// names its digest; a device installs only an app with that digest, an unbroken signature and the same
/// signer as the app it runs.
enum UpgradePackage {
    static let part = 4_000_000

    static var folder: URL { UpgradeTrial.folder }
    static func home(_ digest: String) -> URL { folder.appendingPathComponent("build-\(digest.prefix(32))") }
    static func app(_ digest: String, name: String = Bundle.main.bundleURL.lastPathComponent) -> URL { home(digest).appendingPathComponent(name.hasSuffix(".app") ? name : "Cantrip.app") }
    static func archive(_ digest: String) -> URL { home(digest).appendingPathComponent("app.zip") }

    /// What an approval signs. The app's own seal lists every other file in it, and its signature covers that
    /// seal, so these two hashes stand for the whole app.
    static func digest(_ app: URL) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")), let name = info["CFBundleExecutable"] as? String,
              let binary = VerificationStamp.sha256(of: app.appendingPathComponent("Contents/MacOS/\(name)")),
              let seal = VerificationStamp.sha256(of: app.appendingPathComponent("Contents/_CodeSignature/CodeResources")) else { return nil }
        return ClusterCrypto.hashHex("\(binary)\n\(seal)")
    }

    static func build(_ app: URL) -> UpgradeBuild? {
        guard let id = PendingUpdate.buildIdentity(of: app), let date = PendingUpdate.buildDate(of: app), let digest = digest(app) else { return nil }
        return UpgradeBuild(id: id, date: date, digest: digest, platform: "macos")
    }

    /// The rule this app's own signature sets for its next version; nil for one signed without an identity.
    static func ownRequirement(_ app: URL = Bundle.main.bundleURL) -> String? {
        if CantripInstall.isRelease(app), let id = Bundle(url: app)?.bundleIdentifier { return PendingUpdate.releaseRequirement(bundleIdentifier: id) }
        var code: SecStaticCode?, info: CFDictionary?, requirement: SecRequirement?, text: CFString?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32, flags & SecCodeSignatureFlags.adhoc.rawValue == 0,
              SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess else { return nil }
        return text as String?
    }

    /// Why this device must not install `app` for `build`; nil when it may.
    static func problem(_ app: URL, _ build: UpgradeBuild, running: URL = Bundle.main.bundleURL) -> String? {
        guard digest(app) == build.digest, PendingUpdate.buildIdentity(of: app) == build.id else { return "The build isn't the one that was approved" }
        if let problem = PendingUpdate.signatureProblem(in: app, bundleIdentifier: Bundle(url: running)?.bundleIdentifier, requirement: ownRequirement(running)) {
            return "The build can't be trusted here: \(problem)"
        }
        guard let mine = PendingUpdate.buildDate(of: running), mine < build.date else { return "This device already has a newer build" }
        return nil
    }

    // MARK: On the coordinator

    /// The app and the gate's record of its binary, which a device needs to check the stamp.
    static func pack(_ app: URL, _ digest: String) throws {
        let fm = FileManager.default, out = archive(digest), stage = home(digest).appendingPathComponent("pack")
        guard !fm.fileExists(atPath: out.path) else { return }
        try? fm.removeItem(at: stage)
        defer { try? fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: app, to: stage.appendingPathComponent("Cantrip.app")) // A clone.
        if let record = record(of: app), fm.fileExists(atPath: record.path) { try fm.copyItem(at: record, to: stage.appendingPathComponent("record.json")) }
        let part = out.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        let result = try ProcessRunner.run("/usr/bin/ditto", ["-c", "-k", stage.path, part.path], errorOutput: .merge, timeout: 1800)
        guard result.succeeded else { throw ClusterError(code: "pack", message: "The build couldn't be packed.", status: 500) }
        try fm.moveItem(at: part, to: out)
    }

    private static func record(of app: URL) -> URL? {
        guard let name = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleExecutable"] as? String,
              let binary = VerificationStamp.sha256(of: app.appendingPathComponent("Contents/MacOS/\(name)")) else { return nil }
        return VerificationStamp.cacheRoot().appendingPathComponent("builds/\(binary).json")
    }

    /// One part for a member, or nil while it isn't packed yet.
    static func read(_ digest: String, _ index: Int) throws -> (data: Data, parts: Int)? {
        guard digest.allSatisfy(\.isHexDigit), let handle = try? FileHandle(forReadingFrom: archive(digest)) else { return nil }
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd()), parts = max(1, (size + part - 1) / part)
        guard (0..<parts).contains(index) else { throw ClusterError(code: "no-part", message: "No such part.", status: 404) }
        try handle.seek(toOffset: UInt64(index * part))
        return (try handle.read(upToCount: part) ?? Data(), parts)
    }

    // MARK: On a device that gets it

    /// Unpacks what was fetched and checks it; afterwards `app(digest)` is ready to install.
    static func unpack(_ build: UpgradeBuild) throws {
        let fm = FileManager.default, stage = home(build.digest).appendingPathComponent("unpack")
        try? fm.removeItem(at: stage)
        defer { try? fm.removeItem(at: stage) }
        let result = try ProcessRunner.run("/usr/bin/ditto", ["-x", "-k", archive(build.digest).path, stage.path], errorOutput: .merge, timeout: 1800)
        let new = stage.appendingPathComponent("Cantrip.app")
        guard result.succeeded, fm.fileExists(atPath: new.path) else { throw ClusterError(code: "damaged", message: "The build didn't arrive whole", status: 409) }
        if let problem = problem(new, build) { throw ClusterError(code: "refused", message: problem, status: 409) }
        let sent = stage.appendingPathComponent("record.json")
        if let mine = record(of: new), !fm.fileExists(atPath: mine.path), fm.fileExists(atPath: sent.path) {
            try fm.createDirectory(at: mine.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: sent, to: mine)
        }
        if !CantripInstall.isRelease(), let problem = VerificationStamp.problem(in: new) { throw ClusterError(code: "stamp", message: "The build isn't verified: \(problem)", status: 409) }
        let to = app(build.digest)
        try? fm.removeItem(at: to)
        try fm.moveItem(at: new, to: to)
        try? fm.removeItem(at: archive(build.digest))
    }

    /// Deletes every build kept here except this one.
    static func prune(keep digest: String?) {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where url.lastPathComponent.hasPrefix("build-") && url != digest.map(home) {
            try? fm.removeItem(at: url)
        }
    }
}
#endif
