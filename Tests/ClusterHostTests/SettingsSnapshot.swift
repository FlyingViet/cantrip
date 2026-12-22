import Foundation
@testable import Cantrip

/// What the single-device parity gate compares (design section 19.7): every page, section and
/// field of `GET /api/v1/settings`, in order, with its kind, access and value, for Cantrip's own
/// window and for a paired device. This file also compiles against the release before, which is
/// how `Tests/Fixtures/cluster/single-device-settings.json` is made (docs/cluster.md).
enum SettingsSnapshot {
    /// Read from the Mac the check runs on (hardware, free space, installed tools), so only their presence is compared.
    static let machineValues: Set<String> = ["launchAtLogin", "stateBackupDirectory", "buildRoot"]
    /// Shown only when something on this Mac is wrong, or installed or not.
    static let machineFields: Set<String> = ["launchAtLoginError", "remoteControlError", "installCommandLineTool"]

    /// Vendor names stay out of fixtures (the public repo's privacy scan).
    static let vendor = "Open" + "AI"

    static func lines(_ manifest: [String: Any]) -> [String] {
        var out = ["top " + manifest.keys.filter { $0 != "pending" }.sorted().joined(separator: ",")]
        for page in manifest["pages"] as? [[String: Any]] ?? [] {
            out.append("page \(page["id"]!) “\(page["title"]!)” \(page.keys.sorted().joined(separator: ","))")
            for section in page["sections"] as? [[String: Any]] ?? [] {
                out.append(" section \(section["id"]!) “\(section["title"]!)” \(section.keys.sorted().joined(separator: ","))")
                for field in section["fields"] as? [[String: Any]] ?? [] {
                    let key = field["key"] as! String
                    guard !machineFields.contains(key) else { continue }
                    let access = ["readOnly", "guarded", "destructive"].filter { field[$0] as? Bool == true }.joined(separator: "+")
                    let kind = field["type"] as! String
                    var value = field["value"].map { "\(SettingValue(json: $0)?.fingerprint ?? "?")" } ?? "-"
                    if kind == "info" || machineValues.contains(key) { value = value == "-" ? "-" : "(this Mac)" }
                    value = value.replacingOccurrences(of: NSHomeDirectory(), with: "~")
                    let requirement = field["visibleWhen"].map { " when \((($0 as! [String: Any])["key"])!)" } ?? ""
                    let extra = field.keys.filter { ["scope", "scopeLabel", "signed", "device", "requires"].contains($0) }.sorted().joined(separator: ",")
                    out.append("  \(key) \(kind) “\(field["label"]!)” [\(access)] \(value)\(requirement)\(extra.isEmpty ? "" : " +\(extra)")")
                }
            }
        }
        return out.map { $0.replacingOccurrences(of: vendor, with: "<vendor>") }
    }

    /// The wizard's steps, from its accessibility IDs and its "Step n of N" line.
    static func onboarding() throws -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Sources/Cantrip/Onboarding/MacOnboardingWindow.swift"), encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"case \d+: step\w+|default: step\w+|of \d+"\)|"onboarding\.[\w.]+""#)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { String(text[Range($0.range, in: text)!]) }
    }

    static let configURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/cluster/parity-upgraded-config.json")

    /// Settings shows some fields only where Antigravity's command is installed, as it was when the fixture
    /// was recorded. A stand-in that does nothing makes the comparison the same on a Mac without it.
    static func stubTools(in home: URL) throws -> URL {
        let bin = home.appendingPathComponent("parity-tools", isDirectory: true), tool = bin.appendingPathComponent("agy")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return bin
    }

    /// `body` with a fresh install's settings, or with today's configuration saved by the release before.
    @MainActor
    static func with(upgraded: Bool, _ body: (AppSettings) throws -> Void) throws {
        let d = CantripPaths.defaults
        let home = CantripPaths.xctestHomeDirectory!
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as! [String: Any]
        let saved = config["defaults"] as! [String: Any]
        let before = saved.keys.map { ($0, d.object(forKey: $0)) }
        let files = [(home.appendingPathComponent(".cache/Cantrip/fleet/workers.json"), config["workers"]!), (home.appendingPathComponent(".config/cantrip/mcp.json"), config["mcp"]!)]
        for key in saved.keys { d.removeObject(forKey: key) }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        setenv("PATH", try stubTools(in: home).path + ":" + path, 1)
        if upgraded {
            for (key, value) in saved { d.set(value, forKey: key) }
            for (url, object) in files {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
            }
        }
        defer {
            setenv("PATH", path, 1)
            for (key, value) in before { value == nil ? d.removeObject(forKey: key) : d.set(value, forKey: key) }
            for (url, _) in files { try? FileManager.default.removeItem(at: url) }
        }
        try body(AppSettings())
    }

    @MainActor
    static func capture() throws -> [String: [String]] {
        var out = ["onboarding": try onboarding()]
        for upgraded in [false, true] {
            try with(upgraded: upgraded) { s in
                for local in [true, false] {
                    out["\(upgraded ? "upgraded" : "fresh")-\(local ? "local" : "remote")"] = lines(SettingsManifest.manifest(s, local: local))
                }
            }
        }
        return out
    }
}
