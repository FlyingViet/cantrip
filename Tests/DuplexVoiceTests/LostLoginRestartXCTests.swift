import Foundation
import XCTest
@testable import Cantrip

/// `Scripts/lost-login-restart.sh`, minute by minute, on a Mac made of small commands in a folder:
/// it reads nothing of this Mac and its restart only writes a line.
final class LostLoginRestartXCTests: XCTestCase {
    private var folder: URL!
    private var clock = 1_800_000_000
    private static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Scripts/lost-login-restart.sh").path

    private struct Mac {
        var booted = 1_799_990_000
        var loggedIn = true
        var console = "sam"
        var automaticLogin: String? = "sam"
        var fileVault = "FileVault is Off."
    }
    private var mac = Mac()

    override func setUpWithError() throws {
        try XCTSkipIf(getuid() == 0, "as root the script ignores the test's commands")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-lost-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try command("id", "echo 501")
        try command("shutdown", "echo \"$*\" >> '\(folder.path)/restarts'")
    }

    override func tearDown() { if let folder { try? FileManager.default.removeItem(at: folder) } }

    private func command(_ name: String, _ body: String) throws {
        let url = folder.appendingPathComponent("bin/\(name)")
        try "#!/bin/bash\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The job's next `minutes` runs.
    private func run(minutes: Int) throws {
        try command("sysctl", "echo '{ sec = \(mac.booted), usec = 5 } Thu Dec 31 05:00:00 2026'")
        try command("launchctl", "[ \"$2\" = gui/501 ] && exit \(mac.loggedIn ? 0 : 113); exit 64")
        try command("stat", "echo \(mac.console)")
        try command("defaults", mac.automaticLogin.map { "echo \($0)" } ?? "exit 1")
        try command("fdesetup", "echo '\(mac.fileVault)'")
        for _ in 0..<minutes {
            clock += 60
            try command("date", "[ \"$1\" = +%s ] && echo \(clock) || echo '2026-12-31 05:35:13'")
            let result = try ProcessRunner.run("/bin/bash", [Self.script, "tick"],
                                               environment: ["LOST_LOGIN_TEST_DIR": folder.path], errorOutput: .merge, timeout: 30)
            XCTAssertEqual(result.text, "")
        }
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    private var restarts: Int { lines("restarts").count }

    private func loseSession() { (mac.loggedIn, mac.console) = (false, "root") }

    func testALostSessionRestartsTheMacOnceAfterTenMinutes() throws {
        try run(minutes: 2)
        loseSession()
        try run(minutes: 10)
        XCTAssertEqual(restarts, 0, "someone may still log in")
        try run(minutes: 1)
        XCTAssertEqual(lines("restarts"), ["-r now"])
        try run(minutes: 3)
        XCTAssertEqual(restarts, 1, "not again while it goes down")

        // It's up again and logged in by itself: all quiet.
        mac = Mac(booted: clock)
        try run(minutes: 15)
        XCTAssertEqual(restarts, 1)

        // The session is lost again within six hours: it says so and leaves it to a person.
        func said() -> Int { lines("log").filter { $0.contains("already restarted this Mac") }.count }
        let before = said()
        loseSession()
        try run(minutes: 20)
        XCTAssertEqual(restarts, 1)
        XCTAssertEqual(said(), before + 1, "said once for this loss")
    }

    func testASessionThatComesBackOrWasNeverThereRestartsNothing() throws {
        try run(minutes: 1)
        loseSession()
        try run(minutes: 9)
        mac = Mac()
        try run(minutes: 1)
        loseSession()
        try run(minutes: 9)
        XCTAssertEqual(restarts, 0, "each loss counts from its own start")

        // A restart that ended at the login window must not repeat.
        mac = Mac(booted: clock, loggedIn: false, console: "root")
        try run(minutes: 30)
        XCTAssertEqual(restarts, 0)
    }

    func testItRestartsNothingThatWouldStopAtAPasswordOrInterruptSomeone() throws {
        let macs: [(String, Mac, String?)] = [
            ("no automatic login", Mac(automaticLogin: nil), "automatic login is off"),
            ("FileVault", Mac(fileVault: "FileVault is On."), "FileVault isn't off"),
            ("FileVault unknown", Mac(fileVault: ""), "FileVault isn't off"),
            ("someone else at the screen", Mac(loggedIn: false, console: "alex"), nil),
        ]
        for (what, other, reason) in macs {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("state"))
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("log"))
            mac = Mac()
            try run(minutes: 1)
            mac = other
            if reason != nil { loseSession() }
            try run(minutes: 13)
            XCTAssertEqual(restarts, 0, what)
            if let reason { XCTAssertEqual(lines("log").filter { $0.contains("not restarting: \(reason)") }.count, 1, what) }
        }
    }

    func testInstallingNeedsAnAdministratorAndTheJobRunsItsOwnCopy() throws {
        for action in ["install", "uninstall"] {
            let result = try ProcessRunner.run("/bin/bash", [Self.script, action], errorOutput: .merge, timeout: 30)
            XCTAssertEqual(result.status, 1)
            XCTAssertTrue(result.text.hasPrefix("This needs an administrator"), result.text)
        }
        let text = try ProcessRunner.run("/bin/bash", [Self.script, "plist"], errorOutput: .merge, timeout: 30).text
        let job = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any])
        XCTAssertEqual(job["ProgramArguments"] as? [String], ["/bin/bash", "/usr/local/libexec/com.cantrip.lost-login-restart", "tick"])
        XCTAssertEqual(job["StartInterval"] as? Int, 60)
        XCTAssertNil(job["KeepAlive"])
    }
}
