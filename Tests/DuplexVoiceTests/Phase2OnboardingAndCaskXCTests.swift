import Darwin
import Foundation
import XCTest
@testable import Cantrip

final class Phase2OnboardingAndCaskXCTests: XCTestCase {

    // MARK: - 1. Fresh-Install Detection & "Finish Later" Deferral

    func testOnboardingShowsOnlyOnGenuineFreshInstallAndRespectsSkip() {
        let suite = "com.cantrip.test.onboarding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(MacOnboardingState.shouldShowOnLaunch(defaults: defaults),
                      "Fresh install with no prior keys must show onboarding")

        // Explicit 'Finish later' suppresses re-showing on launch without altering settings.
        MacOnboardingState.markDeferred(defaults: defaults)
        XCTAssertFalse(MacOnboardingState.shouldShowOnLaunch(defaults: defaults))

        MacOnboardingState.reset(defaults: defaults)
        XCTAssertTrue(MacOnboardingState.shouldShowOnLaunch(defaults: defaults))

        // Completion suppresses future auto-launch.
        MacOnboardingState.markCompleted(defaults: defaults)
        XCTAssertFalse(MacOnboardingState.shouldShowOnLaunch(defaults: defaults))

        // Existing upgraded user (has prior persisted Cantrip preferences) must NOT be ambushed on upgrade.
        MacOnboardingState.reset(defaults: defaults)
        defaults.set("claude", forKey: "backend")
        XCTAssertFalse(MacOnboardingState.shouldShowOnLaunch(defaults: defaults),
                       "Upgraded installs with existing preferences must not auto-pop first-run onboarding")
    }

    // MARK: - 2. Step 1 Direct CLI Detection (NO Login Shell, Zero Telemetry)

    func testDirectCLIDetectionFindsExecutablesWithoutSpawningLoginShell() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-onboard-cli-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        // Plant a .zshrc trap that would create a sentinel file if any login shell were spawned.
        let trapMarker = tempHome.appendingPathComponent("shell-ran.txt")
        let zshrc = tempHome.appendingPathComponent(".zshrc")
        try "echo pwned > '\(trapMarker.path)'\n".write(to: zshrc, atomically: true, encoding: .utf8)

        // Create fake executable `claude` and `codex` in ~/.local/bin.
        for name in ["claude", "codex"] {
            let file = binDir.appendingPathComponent(name)
            try "#!/bin/sh\necho ok\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }

        let detected = MacOnboardingDiscovery.detectCLIs(
            home: tempHome.path,
            inheritedPATH: binDir.path,
            cachedStatuses: ["claude": .ready, "codex": .signedOut]
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: trapMarker.path),
                       "Direct CLI detection must NEVER execute /bin/zsh -l or user dotfiles")

        let claude = try XCTUnwrap(detected.first { $0.id == "claude" })
        XCTAssertEqual(claude.readiness, .ready)
        XCTAssertEqual(claude.executablePath, binDir.appendingPathComponent("claude").path)

        let codex = try XCTUnwrap(detected.first { $0.id == "codex" })
        XCTAssertEqual(codex.readiness, .needsSignIn)

        // Auto-select picks the first Ready backend.
        let recommended = MacOnboardingDiscovery.recommendedBackend(clis: detected, localEndpoints: [])
        XCTAssertEqual(recommended, .claudeCode)
    }

    // MARK: - 3. Step 1 Localhost-Only (`127.0.0.1`) Probing Safety

    func testProbeURLAllowlistRejectsNonLoopbackAndNonAllowlistedPorts() {
        XCTAssertTrue(MacOnboardingLocalProbe.isAllowedProbeURL(URL(string: "http://127.0.0.1:11434/api/tags")!))
        XCTAssertTrue(MacOnboardingLocalProbe.isAllowedProbeURL(URL(string: "http://127.0.0.1:11434/v1/models")!))
        XCTAssertTrue(MacOnboardingLocalProbe.isAllowedProbeURL(URL(string: "http://127.0.0.1:8000/v1/models")!))

        // Must reject DNS hostnames, LAN IPs, other ports, arbitrary paths, credentials, queries, HTTPS redirects.
        let forbidden = [
            "http://localhost:11434/v1/models",
            "http://0.0.0.0:11434/v1/models",
            "http://198.51.100.10:8000/v1/models",
            "http://169.254.169.254:80/latest/meta-data",
            "http://127.0.0.1:9000/v1/models",
            "http://127.0.0.1:8000/admin",
            "http://user:pass@127.0.0.1:8000/v1/models",
            "http://127.0.0.1:8000/v1/models?x=1",
            "https://127.0.0.1:8000/v1/models",
        ]
        for raw in forbidden {
            XCTAssertFalse(MacOnboardingLocalProbe.isAllowedProbeURL(URL(string: raw)!),
                           "Must reject forbidden probe URL: \(raw)")
        }
    }

    func testProbeHardenedSessionDisablesProxiesCookiesAndClampsTimeout() {
        let (session, _) = MacOnboardingLocalProbe.makeHardenedSession(timeout: 99)
        defer { session.invalidateAndCancel() }
        XCTAssertEqual(session.configuration.connectionProxyDictionary?.isEmpty, true,
                       "Localhost probe must explicitly disable proxies")
        XCTAssertFalse(session.configuration.httpShouldSetCookies)
        XCTAssertEqual(session.configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(session.configuration.urlCache)
        XCTAssertLessThanOrEqual(session.configuration.timeoutIntervalForRequest, 2.0)
        XCTAssertGreaterThanOrEqual(session.configuration.timeoutIntervalForRequest, 0.5)
    }

    func testLiveLoopbackProberValidatesOpenAIAndOllamaAndBlocksRedirectOversizeAndGenericPort8000() async throws {
        // 1. Valid /v1/models local model server on loopback -> accepted
        let validOpenAI = try LoopbackMockHTTPServer { path in
            if path == "/v1/models" {
                return (200, "application/json", Data(#"{"object":"list","data":[{"id":"qwen2.5-coder-14b"}]}"#.utf8), [:])
            }
            return (404, "text/plain", Data("not found".utf8), [:])
        }
        defer { validOpenAI.stop() }
        let foundOpenAI = await MacOnboardingLocalProbe.probeSingleEndpoint(
            port: validOpenAI.port,
            allowedPorts: [validOpenAI.port],
            allowOllamaTags: false,
            timeout: 1.5
        )
        XCTAssertEqual(foundOpenAI?.defaultModel, "qwen2.5-coder-14b")
        XCTAssertEqual(foundOpenAI?.modelCount, 1)

        // 2. Valid Ollama /api/tags server -> accepted when Ollama tags allowed
        let validOllama = try LoopbackMockHTTPServer { path in
            if path == "/api/tags" {
                return (200, "application/json", Data(#"{"models":[{"name":"llama3.2:latest"}]}"#.utf8), [:])
            }
            return (404, "text/plain", Data("not found".utf8), [:])
        }
        defer { validOllama.stop() }
        let foundOllama = await MacOnboardingLocalProbe.probeSingleEndpoint(
            port: validOllama.port,
            allowedPorts: [validOllama.port],
            allowOllamaTags: true,
            timeout: 1.5
        )
        XCTAssertEqual(foundOllama?.defaultModel, "llama3.2:latest")
        XCTAssertEqual(foundOllama?.serviceKind, "Ollama")

        // 3. Generic non-LLM server on port 8000 (HTML or arbitrary JSON) -> REJECTED!
        let genericServer = try LoopbackMockHTTPServer { _ in
            (200, "application/json", Data(#"{"service":"django-dev","ok":true}"#.utf8), [:])
        }
        defer { genericServer.stop() }
        let foundGeneric = await MacOnboardingLocalProbe.probeSingleEndpoint(
            port: genericServer.port,
            allowedPorts: [genericServer.port],
            allowOllamaTags: false,
            timeout: 1.5
        )
        XCTAssertNil(foundGeneric, "Generic non-LLM web server on port 8000 must NEVER be registered")

        // 4. HTTP 302 redirect (SSRF attempt) -> REJECTED!
        let redirectServer = try LoopbackMockHTTPServer { _ in
            (302, "text/plain", Data(), ["Location": "http://127.0.0.1:\(validOpenAI.port)/v1/models"])
        }
        defer { redirectServer.stop() }
        let foundRedirect = await MacOnboardingLocalProbe.probeSingleEndpoint(
            port: redirectServer.port,
            allowedPorts: [redirectServer.port],
            allowOllamaTags: false,
            timeout: 1.5
        )
        XCTAssertNil(foundRedirect, "HTTP 302 redirect must NEVER be followed")

        // 5. Oversized payload (>64 KiB cap) -> REJECTED!
        let bigModelID = String(repeating: "a", count: 70_000)
        let bigJSON = Data("{\"object\":\"list\",\"data\":[{\"id\":\"\(bigModelID)\"}]}".utf8)
        let bigServer = try LoopbackMockHTTPServer { _ in
            (200, "application/json", bigJSON, [:])
        }
        defer { bigServer.stop() }
        let foundOversized = await MacOnboardingLocalProbe.probeSingleEndpoint(
            port: bigServer.port,
            allowedPorts: [bigServer.port],
            allowOllamaTags: false,
            timeout: 1.5
        )
        XCTAssertNil(foundOversized, "Responses larger than 64 KiB cap must be rejected")
    }

    // MARK: - 4. Step 2 Conservative Preset Security Invariants

    func testAllPresetsNeverEscalatePermissionsOrEnableSilentSharingOrRemoteControl() {
        for preset in MacOnboardingPreset.allCases {
            let plan = MacOnboardingPresetPlan.build(preset: preset, backend: .claudeCode)
            XCTAssertFalse(plan.allowActions, "\(preset) must NEVER enable Act on my behalf")
            XCTAssertEqual(plan.claudePermissionMode, "default", "\(preset) must NEVER enable Claude bypass")
            XCTAssertFalse(plan.copilotAllowTools, "\(preset) must NEVER enable Copilot Allow All Tools")
            XCTAssertEqual(plan.codexPermissionMode, "default", "\(preset) must NEVER enable Codex full access")
            XCTAssertEqual(plan.agyPermissionMode, "default", "\(preset) must NEVER enable Antigravity bypass")
            XCTAssertFalse(plan.remoteControlEnabled, "\(preset) must NEVER silently enable Remote Control")
            XCTAssertTrue(plan.policyEnabled, "\(preset) must keep Agent Policy enabled")
            XCTAssertEqual(plan.privacyGateMode, .enforce, "\(preset) must keep Privacy Gate Enforce")
            XCTAssertFalse(plan.memoryEnabled, "\(preset) must keep Memory OFF until opted in")
            XCTAssertFalse(plan.fileRAGEnabled, "\(preset) must keep Spotlight RAG OFF until opted in")
            XCTAssertFalse(plan.shareCalendar, "\(preset) must keep Calendar OFF until opted in")
            XCTAssertFalse(plan.shareLocation, "\(preset) must keep Location OFF until opted in")
            XCTAssertFalse(plan.installCLISymlink, "\(preset) must require explicit CLI symlink opt-in")
            XCTAssertFalse(plan.enableBackgroundEngine, "\(preset) must require explicit Background Engine opt-in")
        }
    }

    func testCodingHarnessIgnoresPersonalOptInsAndValidatesWorkspaceWriteProjectFolder() throws {
        let tempProject = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempProject, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempProject) }

        var optIns = MacOnboardingOptIns()
        optIns.memoryVault = true
        optIns.calendarContext = true
        optIns.macLocation = true
        optIns.enableWorkspaceWriteSandbox = true
        optIns.workspaceWriteProjectPath = tempProject.path

        let codingPlan = try MacOnboardingPresetPlan.validateAndBuild(preset: .codingHarness, backend: .codex, optIns: optIns)
        XCTAssertFalse(codingPlan.memoryEnabled, "Coding Harness keeps personal context OFF")
        XCTAssertFalse(codingPlan.shareCalendar)
        XCTAssertFalse(codingPlan.shareLocation)
        XCTAssertNotNil(codingPlan.workspaceWriteProjectPath, "Valid project subfolder accepted for Seatbelt Workspace Write")

        // Empty, nonexistent, and broad root/home/system/Data-volume paths MUST throw fail-closed when Workspace Write is opted in!
        for invalid in [
            "",
            "/nonexistent/cantrip/project/path",
            "/",
            "/Users/Shared",
            "/System/Volumes/Data",
            "/System/Volumes/Data/Users",
            NSHomeDirectory(),
            (NSHomeDirectory() as NSString).appendingPathComponent("Documents"),
        ] {
            if invalid.isEmpty || invalid.hasPrefix("/nonexistent") || FileManager.default.fileExists(atPath: invalid) {
                optIns.workspaceWriteProjectPath = invalid
                XCTAssertThrowsError(
                    try MacOnboardingPresetPlan.validateAndBuild(preset: .codingHarness, backend: .codex, optIns: optIns),
                    "Invalid/broad Workspace Write path '\(invalid)' must fail closed instead of silently dropping sandbox"
                )
            }
        }

        // 'Both' preset honors ONLY individually checked opt-ins while still forbidding permission escalation.
        var bothOptIns = MacOnboardingOptIns()
        bothOptIns.memoryVault = true
        bothOptIns.installCLISymlink = true
        let bothPlan = MacOnboardingPresetPlan.build(preset: .both, backend: .claudeCode, optIns: bothOptIns)
        XCTAssertTrue(bothPlan.memoryEnabled)
        XCTAssertFalse(bothPlan.fileRAGEnabled)
        XCTAssertFalse(bothPlan.shareCalendar)
        XCTAssertFalse(bothPlan.shareLocation)
        XCTAssertTrue(bothPlan.installCLISymlink)
        XCTAssertFalse(bothPlan.updateShellRC, "Shell rc editing must remain OFF unless separately opted in")
        XCTAssertFalse(bothPlan.enableBackgroundEngine)
        XCTAssertFalse(bothPlan.allowActions)
        XCTAssertFalse(bothPlan.remoteControlEnabled)
    }

    @MainActor
    func testPresetApplyFailsClosedWhenPolicySaveFailsLeavingPersonalContextOff() throws {
        // Point AgentPolicyStore at a path whose parent is a regular file so save() deterministically fails.
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-policy-blocker-\(UUID().uuidString)")
        try Data("block".utf8).write(to: blocker)
        defer { try? FileManager.default.removeItem(at: blocker) }

        let brokenStore = AgentPolicyStore(url: blocker.appendingPathComponent("policy.json"))
        let settings = AppSettings.shared
        let prevMemory = settings.memoryEnabled
        let prevCalendar = settings.shareCalendar
        defer {
            settings.memoryEnabled = prevMemory
            settings.shareCalendar = prevCalendar
        }
        settings.memoryEnabled = false
        settings.shareCalendar = false

        var optIns = MacOnboardingOptIns()
        optIns.memoryVault = true
        optIns.calendarContext = true
        let plan = MacOnboardingPresetPlan.build(preset: .personalAssistant, backend: .claudeCode, optIns: optIns)

        XCTAssertThrowsError(try plan.apply(to: settings, policyStore: brokenStore),
                             "Failing to save Privacy Gate Enforce must throw rather than fail open")
        XCTAssertFalse(settings.memoryEnabled, "Personal context must stay OFF if policy persistence fails")
        XCTAssertFalse(settings.shareCalendar, "Calendar sharing must stay OFF if policy persistence fails")
    }

    func testCantripInstallRejectsSymlinkedBinAndDanglingForeignLinksAndSkipsZshrcByDefault() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-install-home-\(UUID().uuidString)", isDirectory: true)
        let fakeApp = tempHome.appendingPathComponent("Cantrip.app", isDirectory: true)
        let bundledBin = fakeApp.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bundledBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let bundledCLI = bundledBin.appendingPathComponent("cantrip")
        try "#!/bin/sh\necho ok\n".write(to: bundledCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledCLI.path)

        // 1. Default symlink-only install creates ~/.local/bin/cantrip without touching ~/.zshrc.
        let msg = try CantripInstall.installCommandLineTool(app: fakeApp, home: tempHome, updateShellRC: false)
        XCTAssertTrue(msg.contains("~/.local/bin/cantrip"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.appendingPathComponent(".zshrc").path),
                       "Default installCommandLineTool must NOT silently create or edit ~/.zshrc")

        // 2. Arbitrary dangling foreign symlink must be treated as .blocked (never replaced).
        let link = tempHome.appendingPathComponent(".local/bin/cantrip")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/other-tool")
        XCTAssertEqual(CantripInstall.commandLineTool(app: fakeApp, home: tempHome), .blocked)
        XCTAssertThrowsError(try CantripInstall.installCommandLineTool(app: fakeApp, home: tempHome, updateShellRC: false))

        // 3. Symlinked ~/.local/bin directory must be rejected.
        let binDir = tempHome.appendingPathComponent(".local/bin")
        let decoyDir = tempHome.appendingPathComponent("decoy")
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: binDir)
        try FileManager.default.createSymbolicLink(atPath: binDir.path, withDestinationPath: decoyDir.path)
        XCTAssertThrowsError(try CantripInstall.installCommandLineTool(app: fakeApp, home: tempHome, updateShellRC: false))
    }

    // MARK: - 5. Step 3 Two-Stage Ephemeral Single-Use QR Pairing & Skip

    @MainActor
    func testTwoStagePairingKeepsRemoteControlOffUntilExplicitStage1ConfirmAndRollsBackOnFailure() async {
        let store = PairingTicketStore()
        let controller = MacOnboardingPairingController(store: store)
        var remoteControlEnabled = false
        let secretBearerToken = "ct_live_secret_bearer_token_do_not_put_in_qr_123456"

        XCTAssertEqual(controller.stage, .off)
        XCTAssertFalse(remoteControlEnabled)

        // Stage 1 intent does NOT enable Remote Control yet.
        controller.beginPairIntent()
        XCTAssertEqual(controller.stage, .confirmingListener)
        XCTAssertFalse(remoteControlEnabled, "Stage 1 prompt must NOT enable Remote Control before confirmation")

        // Cancelling returns to .off with Remote Control still OFF.
        controller.cancelPairIntent()
        XCTAssertEqual(controller.stage, .off)
        XCTAssertFalse(remoteControlEnabled)

        // Configured Tailscale URL with an unready/occupied loopback HTTP listener MUST fail closed & roll back!
        controller.beginPairIntent()
        await controller.confirmEnableListenerAndMintTicket(
            tokenProvider: { secretBearerToken },
            enableRemoteControl: { remoteControlEnabled = true },
            disableRemoteControl: { remoteControlEnabled = false },
            waitForListenerReady: {
                MacOnboardingListenerReadiness(
                    lanReady: false,
                    httpListenerReady: false,
                    lanStatus: "",
                    tailscaleURL: "https://example.ts.net",
                    direct: nil
                )
            },
            hostName: "TestMac"
        )
        XCTAssertFalse(remoteControlEnabled, "Unready loopback HTTP listener must roll back Remote Control OFF even when Tailscale is configured")
        XCTAssertEqual(controller.stage, .off)
        XCTAssertEqual(store.activeCount(), 0, "Failed pairing start must revoke minted tickets")
        XCTAssertNotNil(controller.errorMessage)

        // Verified listener readiness exposes QR with single-use ticket (NEVER embedding bearer token!).
        controller.beginPairIntent()
        await controller.confirmEnableListenerAndMintTicket(
            tokenProvider: { secretBearerToken },
            enableRemoteControl: { remoteControlEnabled = true },
            disableRemoteControl: { remoteControlEnabled = false },
            waitForListenerReady: {
                MacOnboardingListenerReadiness(
                    lanReady: true,
                    httpListenerReady: true,
                    lanStatus: "Direct LAN ready on port 8766",
                    tailscaleURL: nil,
                    direct: "198.51.100.10:8766"
                )
            },
            pairDirectProvider: { _ in "198.51.100.10:8767" },
            hostName: "TestMac"
        )
        XCTAssertTrue(remoteControlEnabled)
        guard case .showingQR(let link, _, let listenerBanner, let activeTickets) = controller.stage else {
            return XCTFail("Expected .showingQR stage")
        }
        XCTAssertTrue(link.contains("ticket=ctpt_"), "QR link must contain a short-lived single-use ticket")
        XCTAssertFalse(link.contains(secretBearerToken), "QR link must NEVER embed the long-lived bearer token")
        XCTAssertTrue(listenerBanner.contains("LAN listener active"))
        XCTAssertEqual(activeTickets, 1)

        // Instant revoke clears active tickets.
        controller.revokePendingTickets()
        XCTAssertEqual(store.activeCount(), 0)
        XCTAssertEqual(controller.stage, .confirmingListener)
    }

    @MainActor
    func testOccupiedLoopbackPortPreventsTailscaleReadinessAndRollsBackPairing() async throws {
        // Occupy an ephemeral loopback port so RemoteControlServer cannot bind HTTP on it.
        let occupant = try LoopbackMockHTTPServer { _ in (200, "text/plain", Data("busy".utf8), [:]) }
        defer { occupant.stop() }

        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        defer { server.stop() }
        server.start(port: occupant.port, token: "test-token-occupied-port-1234567890", servesLAN: false)
        // Brief pause for NWListener to attempt binding the occupied loopback port.
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertNil(server.readyHTTPPort, "Occupied loopback port must NEVER report readyHTTPPort")
        let store = PairingTicketStore()
        let controller = MacOnboardingPairingController(store: store)
        var remoteControlEnabled = false
        controller.beginPairIntent()
        await controller.confirmEnableListenerAndMintTicket(
            tokenProvider: { "test-token-occupied-port-1234567890" },
            enableRemoteControl: { remoteControlEnabled = true },
            disableRemoteControl: { remoteControlEnabled = false },
            waitForListenerReady: {
                MacOnboardingListenerReadiness(
                    lanReady: false,
                    httpListenerReady: server.readyHTTPPort == occupant.port,
                    lanStatus: "",
                    tailscaleURL: "https://example.ts.net",
                    direct: nil
                )
            },
            hostName: "TestMac"
        )
        XCTAssertFalse(remoteControlEnabled, "Occupied loopback port must roll back Remote Control OFF")
        XCTAssertEqual(controller.stage, .off)
        XCTAssertEqual(store.activeCount(), 0, "Occupied loopback port rollback must revoke minted ticket")
        XCTAssertNotNil(controller.errorMessage)
    }

    // MARK: - 6. Homebrew Cask Validation (Immutable URL, Exact SHA-256, Standard Stanzas, Zero Installer Scripts)

    func testHomebrewCaskIsValidSafeAndPinned() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let caskURL = repoRoot.appendingPathComponent("Casks/cantrip.rb")
        let content = try String(contentsOf: caskURL, encoding: .utf8)

        XCTAssertTrue(content.contains(##"cask "cantrip" do"##))
        XCTAssertTrue(content.contains(##"url "https://github.com/FlyingViet/cantrip/releases/download/v#{version}/Cantrip-#{version}.dmg""##),
                      "Cask must use an immutable versioned GitHub Releases DMG URL")
        XCTAssertTrue(content.contains(##"app "Cantrip.app""##))
        XCTAssertTrue(content.contains(##"binary "#{appdir}/Cantrip.app/Contents/Resources/bin/cantrip""##))

        // Must have a pinned 64-hex lowercase SHA-256 (never :no_check).
        XCTAssertFalse(content.contains(":no_check"), "Cask must never use sha256 :no_check")
        let shaRegex = try NSRegularExpression(pattern: #"sha256 "[0-9a-f]{64}""#)
        XCTAssertEqual(shaRegex.numberOfMatches(in: content, range: NSRange(content.startIndex..., in: content)), 1,
                       "Cask must pin an exact 64-hex SHA-256 checksum")

        // Must NEVER run downloaded installer scripts or preflight/postflight shell hooks.
        for forbidden in ["curl ", "wget ", "preflight", "postflight", "installer script:", "system_command"] {
            XCTAssertFalse(content.contains(forbidden), "Cask must not contain '\(forbidden)'")
        }

        // Verify Ruby syntax parses cleanly.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ruby")
        proc.arguments = ["-c", caskURL.path]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = out
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "Casks/cantrip.rb must pass `ruby -c`")
    }
}

/// Minimal POSIX loopback (`127.0.0.1:0`) HTTP server for testing `MacOnboardingLocalProbe` without external deps.
private final class LoopbackMockHTTPServer: @unchecked Sendable {
    let port: Int
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "com.cantrip.test.loopback-http")
    private var stopped = false

    init(handler: @escaping @Sendable (String) -> (status: Int, contentType: String, body: Data, headers: [String: String])) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "LoopbackMock", code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw NSError(domain: "LoopbackMock", code: Int(errno))
        }

        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = Int(UInt16(bigEndian: actual.sin_port))

        queue.async { [weak self] in
            while let self, !self.stopped {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(fd, $0, &clientLen)
                    }
                }
                if clientFD < 0 { break }
                var buf = [UInt8](repeating: 0, count: 4096)
                let n = read(clientFD, &buf, buf.count)
                let reqStr = n > 0 ? String(bytes: buf[0..<n], encoding: .utf8) ?? "" : ""
                let firstLine = reqStr.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let resp = handler(path)
                var headerText = "HTTP/1.1 \(resp.status) OK\r\nContent-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\nConnection: close\r\n"
                for (k, v) in resp.headers { headerText += "\(k): \(v)\r\n" }
                headerText += "\r\n"
                var payload = Data(headerText.utf8)
                payload.append(resp.body)
                payload.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        var sent = 0
                        while sent < payload.count {
                            let w = write(clientFD, base.advanced(by: sent), payload.count - sent)
                            if w <= 0 { break }
                            sent += w
                        }
                    }
                }
                close(clientFD)
            }
        }
    }

    func stop() {
        stopped = true
        shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }
}
