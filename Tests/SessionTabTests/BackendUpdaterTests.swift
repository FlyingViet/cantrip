import Foundation

extension SessionTabTests {
    /// Keeping the backend CLIs current (`BackendUpdater`, docs/backends.md) with fake CLIs laid out like the real
    /// installs: Claude Code's `bin/claude` → `versions/X`, Codex's `current` → `releases/X`, Antigravity's single binary
    /// and Copilot (which keeps its own versions). A healthy update is kept; one that fails --version or loses the
    /// sign-in goes back to the old version (link or saved copy), alerts and is skipped for a day; scheduled checks
    /// keep to 9 AM–9 PM and wait for a backend's run; Update now and a too-old CLI don't wait for the day.
    @MainActor
    static func testBackendUpdates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("backend-updates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func write(_ path: URL, _ text: String) throws {
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: path, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        /// A fake CLI at `version`: `--version` prints it (or fails when `broken`); `update` runs the layout's updater.
        func cli(_ version: String, home: URL, broken: Bool = false) -> String {
            """
            #!/bin/sh
            case "$1" in
              --version) \(broken ? "echo 'dyld: missing symbol' >&2; exit 1" : "echo '\(version) (Fake CLI)'") ;;
              update) exec /bin/sh '\(home.path)/updater.sh' ;;
            esac
            """
        }
        // The next version `update` installs (none: already current), and whether it's broken.
        func offer(_ home: URL, _ version: String?, broken: Bool = false) throws {
            try (version.map { "\($0)\(broken ? " broken" : "")" } ?? "").write(to: home.appendingPathComponent("next"), atomically: true, encoding: .utf8)
        }
        func install(_ home: URL, _ make: String) throws {
            try write(home.appendingPathComponent("updater.sh"), """
                #!/bin/sh
                set -e
                read -r next broken < '\(home.path)/next' || true
                [ -n "$next" ] || { echo "Already up to date."; exit 0; }
                cd '\(home.path)'
                \(make)
                echo "Updated to $next"
                """)
        }

        // Claude Code: bin/claude → versions/X.
        let claude = root.appendingPathComponent("claude")
        try write(claude.appendingPathComponent("versions/1.0.0"), cli("1.0.0", home: claude))
        try fm.createDirectory(at: claude.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: claude.appendingPathComponent("bin/claude").path, withDestinationPath: claude.appendingPathComponent("versions/1.0.0").path)
        try install(claude, #"""
            if [ -n "$broken" ]; then printf '#!/bin/sh\nexit 1\n' > "versions/$next"; else sed "s/1\.0\.0/$next/" versions/1.0.0 > "versions/$next"; fi
            chmod +x "versions/$next"; ln -sfn "$PWD/versions/$next" bin/claude
            """#)
        // Codex: bin/codex → current/bin/codex, current → releases/X.
        let codex = root.appendingPathComponent("codex")
        try write(codex.appendingPathComponent("releases/0.1.0/bin/codex"), cli("0.1.0", home: codex))
        try fm.createSymbolicLink(atPath: codex.appendingPathComponent("current").path, withDestinationPath: "releases/0.1.0")
        try fm.createDirectory(at: codex.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: codex.appendingPathComponent("bin/codex").path, withDestinationPath: codex.appendingPathComponent("current/bin/codex").path)
        try install(codex, #"""
            mkdir -p "releases/$next/bin"; sed "s/0\.1\.0/$next/" releases/0.1.0/bin/codex > "releases/$next/bin/codex"
            chmod +x "releases/$next/bin/codex"; ln -sfn "releases/$next" current
            """#)
        // Antigravity: one binary, replaced in place.
        let agy = root.appendingPathComponent("agy")
        try write(agy.appendingPathComponent("bin/agy"), cli("1.5.0", home: agy))
        try install(agy, #"""
            if [ -n "$broken" ]; then printf '#!/bin/sh\nexit 1\n' > bin/agy.new; else sed "s/1\.5\.0/$next/" bin/agy > bin/agy.new; fi
            chmod +x bin/agy.new; mv bin/agy.new bin/agy
            """#)
        // Copilot: the command stays; it reports the newest version it downloaded.
        let copilot = root.appendingPathComponent("copilot")
        try write(copilot.appendingPathComponent("bin/copilot"), #"""
            #!/bin/sh
            case "$1" in
              --version) cat '\#(copilot.path)/installed' ;;
              update) read -r next broken < '\#(copilot.path)/next' || true
                      [ -n "$next" ] && echo "GitHub Copilot CLI $next." > '\#(copilot.path)/installed'; echo done ;;
            esac
            """#)
        try "GitHub Copilot CLI 1.0.0.".write(to: copilot.appendingPathComponent("installed"), atomically: true, encoding: .utf8)
        let homes: [MonitoredBackend: URL] = [.claude: claude, .codex: codex, .antigravity: agy, .copilot: copilot]
        let paths: [MonitoredBackend: String] = [
            .claude: claude.appendingPathComponent("bin/claude").path, .codex: codex.appendingPathComponent("bin/codex").path,
            .antigravity: agy.appendingPathComponent("bin/agy").path, .copilot: copilot.appendingPathComponent("bin/copilot").path]

        var now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        var signedIn: [MonitoredBackend: Bool] = [:]
        var busy: [MonitoredBackend: String] = [:]
        var alerts: [String] = []
        var finished: [MonitoredBackend] = []
        var hooks = BackendUpdater.Hooks()
        hooks.enabled = { true }
        hooks.executable = { paths[$0] }
        hooks.probe = { backend, done in done(BackendProbe(installed: true, signedIn: signedIn[backend] ?? true)) }
        hooks.signedIn = { _ in true }
        hooks.busy = { busy[$0] }
        hooks.clock = { now }
        hooks.alert = { title, _ in alerts.append(title) }
        hooks.changed = { backend, done in if done { finished.append(backend) } }
        let store = root.appendingPathComponent("state/backend-updates.json")
        let updater = BackendUpdater(store: store, copies: root.appendingPathComponent("copies"), hooks: hooks)
        let saved = BackendUpdater.recheckDelay
        BackendUpdater.recheckDelay = 0.05
        defer { BackendUpdater.recheckDelay = saved }
        func version(_ backend: MonitoredBackend) -> String {
            let result = try? ProcessRunner.run(paths[backend]!, ["--version"], timeout: 10)
            return result.map { BackendProbes.parseVersion($0.text) ?? "none" } ?? "none"
        }
        func settle(_ count: Int) async throws {
            try await waitForJournalTest(timeout: 30) { finished.count >= count }
        }
        func status(_ backend: MonitoredBackend) -> BackendStatus.Update { updater.status(backend, installed: true) }

        // A scheduled round at noon: Claude Code updates; Codex loses its sign-in and Antigravity breaks, so both go
        // back; Copilot is up to date.
        try offer(claude, "1.1.0")
        try offer(codex, "0.2.0")
        signedIn[.codex] = false
        try offer(agy, "1.6.0", broken: true)
        try offer(copilot, nil)
        updater.tick()
        try await settle(4)
        precondition(version(.claude) == "1.1.0" && status(.claude).outcome == "updated" && status(.claude).message == "Updated 1.0.0 → 1.1.0",
                     "\(status(.claude))")
        precondition(version(.codex) == "0.1.0" && status(.codex).outcome == "rolledBack"
                     && (try? fm.destinationOfSymbolicLink(atPath: codex.appendingPathComponent("current").path)) == "releases/0.1.0",
                     "Codex points back at its old release: \(status(.codex))")
        precondition(status(.codex).message?.contains("0.2.0 failed its check (it's signed out), so Cantrip went back to 0.1.0") == true)
        precondition(version(.antigravity) == "1.5.0" && status(.antigravity).outcome == "rolledBack",
                     "Antigravity's saved copy is back: \(status(.antigravity))")
        precondition(status(.copilot).outcome == "upToDate" && status(.copilot).message == "Up to date at 1.0.0")
        precondition(alerts.sorted() == ["Antigravity went back to 1.5.0", "Codex went back to 0.1.0"], "\(alerts)")
        precondition(BackendStatusText.updateLine(status(.codex))?.warning == true
                     && BackendStatusText.updateLine(status(.claude))?.text.hasPrefix("Last update: Updated 1.0.0 → 1.1.0 (") == true)

        // Nothing is due again for 6 hours; then the ones that went back wait a day.
        finished.removeAll()
        updater.tick()
        precondition(status(.claude).state == "idle" && finished.isEmpty)
        now = now.addingTimeInterval(7 * 3_600)
        signedIn[.codex] = true
        try offer(claude, "1.2.0")
        updater.tick()
        try await settle(2)
        precondition(Set(finished) == [.claude, .copilot] && version(.claude) == "1.2.0" && version(.codex) == "0.1.0",
                     "failed versions are skipped for a day: \(finished)")

        // Outside 9 AM–9 PM a scheduled check waits; Update now doesn't wait for the day, only for a run.
        finished.removeAll()
        now = Calendar.current.date(bySettingHour: 23, minute: 0, second: 0, of: now)!.addingTimeInterval(24 * 3_600)
        updater.tick()
        precondition(status(.claude).state == "waiting" && status(.claude).message == "Next update check once it's between 9 AM and 9 PM",
                     "\(status(.claude))")
        busy[.codex] = "a tab's Codex run"
        let asked = updater.request(.codex, .manual)
        precondition(asked == "Codex updates once a tab's Codex run finishes." && status(.codex).state == "waiting", asked)
        busy[.codex] = nil
        updater.tick()
        try await settle(1)
        precondition(finished == [.codex] && version(.codex) == "0.2.0" && status(.codex).outcome == "updated",
                     "Update now ran once the run finished, at night: \(finished)")

        // A run saying its CLI is too old updates it at once, even at night.
        finished.removeAll()
        try offer(agy, "1.6.1")
        precondition(BackendUpdater.saysOutdated("Error: This version of Antigravity is no longer supported. Please update."))
        precondition(!BackendUpdater.saysOutdated("TypeError: fetch failed") && !BackendUpdater.saysOutdated("Not logged in. Run /login"))
        precondition(BackendUpdater.saysOutdated("Please upgrade to the latest version of the CLI."))
        precondition(!BackendUpdater.saysOutdated(
            "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s."),
            "a plan upsell in a usage-limit error isn't an outdated CLI")
        updater.request(.antigravity, .outdated)
        try await settle(1)
        precondition(version(.antigravity) == "1.6.1" && status(.antigravity).outcome == "updated")

        // What it did survives a relaunch.
        let relaunched = BackendUpdater(store: store, copies: root.appendingPathComponent("copies"), hooks: hooks)
        precondition(relaunched.status(.antigravity, installed: true).message == "Updated 1.5.0 → 1.6.1")
        try await waitForJournalTest {
            let log = (try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? ""
            return log.contains("backend-update: claude: updated 1.0.0 -> 1.1.0; its check passed")
                && log.contains("backend-update: codex: 0.2.0 failed its check (it's signed out); went back to 0.1.0")
                && log.contains("backend-update: antigravity: The new version failed its check")
                && log.contains("backend-update: copilot: up to date at 1.0.0")
        }
        print("Backend updates: update, check, go back (links and a saved copy), skip a day, day hours, waiting for runs, Update now and too-old CLIs passed")
    }
}
