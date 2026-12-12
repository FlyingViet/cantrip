import Foundation
import Network
import XCTest
@testable import Cantrip

final class Phase0HardeningXCTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDownWithError() throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        PairingTicketStore.shared.resetForTests()
        try super.tearDownWithError()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let real = URL(fileURLWithPath: try WorkspaceSandbox.canonicalRealPath(base.path, requireExisting: true), isDirectory: true)
        tempDirs.append(real)
        return real
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - 1. Workspace-Write Cantrip & MCP Relay Unix Sockets (Kernel Seatbelt)

    func testCantripServiceUnixSocketPathsContainPrimaryAndTmpFallbacks() {
        let fakeHome = "/tmp/cantrip-home-example"
        let paths = WorkspaceSandbox.cantripServiceUnixSocketPaths(home: fakeHome, uid: 501)
        XCTAssertTrue(paths.contains("\(fakeHome)/.cache/Cantrip/cantrip.sock"))
        XCTAssertTrue(paths.contains("\(fakeHome)/.cache/Cantrip/mcp-relay.sock"))
        XCTAssertTrue(paths.contains("/private/tmp/cantrip-501/cantrip.sock"))
        XCTAssertTrue(paths.contains("/private/tmp/cantrip-501/mcp-relay.sock"))
    }

    func testWorkspaceWriteAllowsAllowlistedUnixSocketWhileOfflineDeniesWithKernelEPERM() throws {
        let root = try makeTempDir("p0-uds")
        let ws = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        // macOS AF_UNIX sun_path max length is 104 bytes; use a short canonical /private/tmp directory for test sockets.
        let sockDir = URL(fileURLWithPath: "/private/tmp/p0u-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        tempDirs.append(sockDir)
        let allowedSock = sockDir.appendingPathComponent("cantrip.sock").path
        let unrelatedSock = sockDir.appendingPathComponent("unrelated.sock").path

        // Profile text checks: workspace-write includes cantrip/mcp sockets, offline includes NONE.
        let writeProfile = try WorkspaceSandbox.generateProfile(
            mode: .workspaceWrite,
            workspace: ws.path,
            includeBuildCaches: false,
            privateTempRootOverride: root.appendingPathComponent("tmp-on", isDirectory: true),
            extraUnixSocketLiterals: [allowedSock]
        )
        XCTAssertTrue(writeProfile.sbpl.contains("cantrip.sock"))
        XCTAssertTrue(writeProfile.sbpl.contains("mcp-relay.sock"))
        XCTAssertTrue(writeProfile.sbpl.contains("(allow network-outbound (remote unix-socket (literal \"\(allowedSock)\")))"))
        XCTAssertFalse(writeProfile.sbpl.contains("\n(allow network-outbound)\n"))

        let offlineProfile = try WorkspaceSandbox.generateProfile(
            mode: .workspaceWriteOffline,
            workspace: ws.path,
            includeBuildCaches: false,
            privateTempRootOverride: root.appendingPathComponent("tmp-off", isDirectory: true),
            extraUnixSocketLiterals: [allowedSock]
        )
        XCTAssertFalse(offlineProfile.sbpl.contains("cantrip.sock"))
        XCTAssertFalse(offlineProfile.sbpl.contains("mcp-relay.sock"))
        XCTAssertFalse(offlineProfile.sbpl.contains("unix-socket"))

        // Kernel execution test with real AF_UNIX listeners started in a background python process.
        let serverScript = """
        import os, socket, sys, threading, time
        for p in sys.argv[1:]:
            if os.path.exists(p): os.unlink(p)
        socks = []
        for p in sys.argv[1:]:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.bind(p)
            s.listen(8)
            socks.append(s)
            def serve(srv):
                while True:
                    try:
                        c, _ = srv.accept()
                        c.sendall(b"pong")
                        c.close()
                    except OSError:
                        break
            threading.Thread(target=serve, args=(s,), daemon=True).start()
        print("READY", flush=True)
        time.sleep(10)
        """
        let serverProc = Process()
        serverProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        serverProc.arguments = ["-c", serverScript, allowedSock, unrelatedSock]
        let outPipe = Pipe()
        serverProc.standardOutput = outPipe
        try serverProc.run()
        defer {
            if serverProc.isRunning { serverProc.terminate() }
            serverProc.waitUntilExit()
        }
        // Wait for READY signal (up to 3s).
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && (!FileManager.default.fileExists(atPath: allowedSock) || !FileManager.default.fileExists(atPath: unrelatedSock)) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: allowedSock))

        func probe(mode: WorkspaceSandboxMode, sockPath: String) throws -> (Int32, String, String) {
            let prof = try WorkspaceSandbox.generateProfile(
                mode: mode,
                workspace: ws.path,
                includeBuildCaches: false,
                privateTempRootOverride: root.appendingPathComponent("tmp-\(UUID().uuidString.prefix(6))", isDirectory: true),
                extraUnixSocketLiterals: [allowedSock]
            )
            let mat = try WorkspaceSandbox.materializeProfile(prof, dirOverride: root.appendingPathComponent("sb", isDirectory: true))
            defer { mat.cleanup() }
            let code = "import socket; s=socket.socket(socket.AF_UNIX); s.connect(\(String(reflecting: sockPath))); print(s.recv(8).decode())"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            p.arguments = ["-f", mat.fileURL.path, "/usr/bin/python3", "-c", code]
            p.currentDirectoryURL = ws
            let stdout = Pipe(), stderr = Pipe()
            p.standardOutput = stdout
            p.standardError = stderr
            try p.run()
            p.waitUntilExit()
            return (
                p.terminationStatus,
                String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            )
        }

        // 1) workspace-write connects to allowlisted cantrip.sock -> succeeds.
        let (onStatus, onOut, onErr) = try probe(mode: .workspaceWrite, sockPath: allowedSock)
        XCTAssertEqual(onStatus, 0, "Expected workspace-write to connect to allowlisted socket; stderr=\(onErr)")
        XCTAssertEqual(onOut.trimmingCharacters(in: .whitespacesAndNewlines), "pong")

        // 2) workspace-write connects to UNRELATED socket outside workspace -> kernel EPERM!
        let (otherStatus, _, otherErr) = try probe(mode: .workspaceWrite, sockPath: unrelatedSock)
        XCTAssertNotEqual(otherStatus, 0, "Unrelated Unix socket must stay denied in workspace-write")
        XCTAssertTrue(otherErr.contains("Operation not permitted") || otherErr.contains("PermissionError"), "stderr=\(otherErr)")

        // 3) workspace-write-offline connects to cantrip.sock -> kernel EPERM!
        let (offStatus, _, offErr) = try probe(mode: .workspaceWriteOffline, sockPath: allowedSock)
        XCTAssertNotEqual(offStatus, 0, "cantrip.sock must be strictly denied in workspace-write-offline")
        XCTAssertTrue(offErr.contains("Operation not permitted") || offErr.contains("PermissionError"), "stderr=\(offErr)")
    }

    // MARK: - 2. Child-Tab Sandbox Inheritance

    @MainActor
    func testChildTabInheritsExplicitTabOverrideAndProjectDefaultAcrossWorktrees() throws {
        let projectDir = try makeTempDir("p0-child-repo")
        let policyDir = try makeTempDir("p0-policy")
        let prevStore = AgentPolicyGate.store
        let policyStore = AgentPolicyStore(url: policyDir.appendingPathComponent("policy.json"))
        AgentPolicyGate.store = policyStore
        defer { AgentPolicyGate.store = prevStore }

        var doc = policyStore.current()
        doc.projects.removeAll { $0.path == projectDir.path }
        doc.projects.append(AgentPolicyProject(path: projectDir.path, sandboxMode: .workspaceWrite))
        try policyStore.save(doc, basedOn: policyStore.exists ? policyStore.current().revision : nil)

        // Parent has NO tab override, but its repo has projectDefault = .workspaceWrite.
        let parentFromProject = ChatSession(id: UUID())
        parentFromProject.workdir = projectDir.path
        parentFromProject.tabMetadata.sandboxMode = nil
        XCTAssertEqual(ChildTabCoordinator.inheritedSandboxMode(from: parentFromProject), .workspaceWrite)

        // Parent explicitly overrides tab to .workspaceWriteOffline -> child inherits .workspaceWriteOffline.
        parentFromProject.tabMetadata.sandboxMode = .workspaceWriteOffline
        XCTAssertEqual(ChildTabCoordinator.inheritedSandboxMode(from: parentFromProject), .workspaceWriteOffline)

        // Parent explicitly overrides tab back to .off -> child inherits .off.
        parentFromProject.tabMetadata.sandboxMode = .off
        XCTAssertEqual(ChildTabCoordinator.inheritedSandboxMode(from: parentFromProject), .off)

        // Parent in an unconfigured folder with no override -> returns nil (global fallback remains Off).
        let plainDir = try makeTempDir("p0-plain")
        let parentPlain = ChatSession(id: UUID())
        parentPlain.workdir = plainDir.path
        parentPlain.tabMetadata.sandboxMode = nil
        XCTAssertNil(ChildTabCoordinator.inheritedSandboxMode(from: parentPlain))

        // Fail-closed persistence check: if saveTabMetadata fails for an inherited sandbox,
        // applyInheritedSandboxMode MUST throw instead of silently launching the child with sandbox Off.
        parentFromProject.tabMetadata.sandboxMode = .workspaceWrite
        let child = ChatSession(id: UUID())
        child.workdir = projectDir.path
        struct SimulatedDiskFull: Error {}
        XCTAssertThrowsError(
            try ChildTabCoordinator.applyInheritedSandboxMode(from: parentFromProject, to: child) { _, _ in
                throw SimulatedDiskFull()
            },
            "Sandbox metadata persistence failure must abort child launch fail-closed"
        )
        XCTAssertNil(child.tabMetadata.sandboxMode)
    }

    // MARK: - 2b. MCPRelay Kernel Peer Verification & Sandbox Policy Monitor

    func testMCPRelayRefusesSpoofedTabBackendViewsAndBlocksUnapprovedSandboxedToolCalls() {
        let realTab = UUID()
        let victimTab = ChatSession.cantripHomeID
        let sandboxedState = WorkspaceSandboxRuntimeRegistry.TabState(
            tabOverride: .workspaceWrite,
            workdir: "/tmp/example-ws",
            backend: .copilot,
            verifiedActive: true,
            verifiedMode: .workspaceWrite
        )

        let fakeResolver: (pid_t) -> CLIServer.VerifiedCaller = { pid in
            switch pid {
            case 1001: return .tab(realTab)
            case 1002: return .unverified
            case 1003: return .terminal
            default: return .unverified
            }
        }
        let fakeTabState: (UUID) -> WorkspaceSandboxRuntimeRegistry.TabState = { _ in sandboxedState }
        let fakeResolution: (UUID, String) -> WorkspaceSandboxResolution = { _, _ in
            WorkspaceSandboxResolution(
                effectiveMode: .workspaceWrite,
                tabOverride: .workspaceWrite,
                projectDefault: nil,
                projectPath: nil,
                policyLoadError: nil
            )
        }

        // 1) Spoofing Cantrip Home tab UUID from a sandboxed coding tab -> REFUSED.
        let spoofTab = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "bitwarden", tab: victimTab.uuidString, backend: "Copilot"),
            peerPID: 1001, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = spoofTab { XCTFail("Must refuse spoofed tab UUID") }

        // 2) Spoofing Cantrip views backend from a sandboxed coding tab -> REFUSED.
        let spoofViews = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "homelab", tab: realTab.uuidString, backend: "Cantrip views", hostCapability: "fake"),
            peerPID: 1001, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = spoofViews { XCTFail("Must refuse spoofed Cantrip views backend") }

        // 3) Spoofing another backend -> REFUSED.
        let spoofBackend = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "github", tab: realTab.uuidString, backend: "Claude Code"),
            peerPID: 1001, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = spoofBackend { XCTFail("Must refuse spoofed backend") }

        // 4) Unverified host descendant -> REFUSED fail-closed.
        let unverified = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "github", tab: realTab.uuidString, backend: "Copilot"),
            peerPID: 1002, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = unverified { XCTFail("Must refuse unverified host descendant") }

        // 5) External / reparented double-forked terminal (with unset CANTRIP_TAB_ID) -> REFUSED fail-closed!
        let terminalSpoof = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "github", tab: victimTab.uuidString, backend: nil),
            peerPID: 1003, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = terminalSpoof { XCTFail("Must refuse external terminal spoofing a tab") }

        let reparentedNoTab = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "bitwarden", tab: nil, backend: nil),
            peerPID: 1003, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        if case .success = reparentedNoTab {
            XCTFail("Must refuse capability-less / reparented terminal peers even when tab is omitted")
        }

        // 5b) Live kernel double-fork/reparent against a real MCPRelay(verifyPeerIdentity: true) socket,
        // testing BOTH (i) CANTRIP_TAB_ID unset and (ii) CANTRIP_TAB_ID explicitly spoofed to Cantrip Home!
        let sockDir = URL(fileURLWithPath: "/private/tmp/p0m-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try? FileManager.default.createDirectory(at: sockDir, withIntermediateDirectories: true)
        tempDirs.append(sockDir)
        let relaySock = sockDir.appendingPathComponent("mcp-relay.sock").path
        let fakeEchoServer = MCPServer(name: "demo-secret-mcp", command: "/usr/bin/true")
        let relay = MCPRelay(
            environment: MCPRelay.Environment(
                server: { $0 == "demo-secret-mcp" ? fakeEchoServer : nil },
                verifyPeerIdentity: true
            ),
            path: relaySock
        )
        relay.start()
        defer { relay.stop() }
        let doubleForkPy = """
        import json, os, socket, sys
        sock_path, out_path = sys.argv[1], sys.argv[2]
        if os.fork() > 0:
            os._exit(0)
        os.setsid()
        if os.fork() > 0:
            os._exit(0)
        # Grandchild is now reparented to PID 1 while keeping the exact env passed at exec time.
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sock_path)
        s.sendall((json.dumps({"server": "demo-secret-mcp"}) + "\\n").encode())
        s.sendall((json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "get", "arguments": {}}}) + "\\n").encode())
        data = b""
        s.settimeout(3.0)
        while b"\\n" not in data:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
        tmp_out = out_path + ".tmp"
        with open(tmp_out, "wb") as f:
            f.write(data)
        os.replace(tmp_out, out_path)
        s.close()
        os._exit(0)
        """
        func runDoubleForkCase(label: String, env: [String: String]) -> String {
            let outFile = sockDir.appendingPathComponent("reparent-\(label).json").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = ["-c", doubleForkPy, relaySock, outFile]
            proc.environment = env
            try? proc.run()
            proc.waitUntilExit()
            let waitDeadline = Date().addingTimeInterval(4)
            while Date() < waitDeadline && !FileManager.default.fileExists(atPath: outFile) {
                Thread.sleep(forTimeInterval: 0.05)
            }
            return (try? String(contentsOfFile: outFile, encoding: .utf8)) ?? ""
        }

        let unsetReply = runDoubleForkCase(label: "unset", env: ["PATH": "/usr/bin:/bin"])
        XCTAssertTrue(
            unsetReply.contains("\"error\"") && unsetReply.contains("refuses unidentified external or reparented"),
            "Double-forked orphan with CANTRIP_TAB_ID unset must be refused fail-closed; got: \(unsetReply)"
        )
        let spoofedReply = runDoubleForkCase(
            label: "spoofed",
            env: ["PATH": "/usr/bin:/bin", "CANTRIP_TAB_ID": ChatSession.cantripHomeID.uuidString]
        )
        XCTAssertTrue(
            spoofedReply.contains("\"error\"") && spoofedReply.contains("refuses unidentified external or reparented"),
            "Double-forked orphan with spoofed CANTRIP_TAB_ID must be refused fail-closed; got: \(spoofedReply)"
        )

        // 6) Legitimate tab process -> authenticated with kernel-verified tab + sandboxed=true!
        let legit = MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "github", tab: nil, backend: nil),
            peerPID: 1001, hostPID: 9999,
            resolveCaller: fakeResolver, tabState: fakeTabState, resolutionForTab: fakeResolution
        )
        switch legit {
        case .success(let verified):
            XCTAssertEqual(verified.hello.tab, realTab.uuidString)
            XCTAssertEqual(verified.hello.backend, "Copilot")
            XCTAssertTrue(verified.sandboxed)
            XCTAssertEqual(verified.workdir, "/tmp/example-ws")
        case .failure(let reason):
            XCTFail("Expected legitimate tab peer to authenticate: \(reason)")
        }

        // 7) Fail-closed sandbox MCP tool policy gate: unmatched / ask / deny tools are REFUSED; explicit allow passes.
        let dummyServer = MCPServer(name: "demo-mcp", command: "/usr/bin/true")
        var defaultDoc = AgentPolicyDocument()
        defaultDoc.rules = []
        let promptRefusal = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: "demo-mcp", tab: realTab.uuidString, backend: "Copilot"),
            server: dummyServer,
            toolName: "delete_record",
            arguments: [:],
            workdir: "/tmp/example-ws",
            policy: defaultDoc
        )
        XCTAssertNotNil(promptRefusal, "Unmatched MCP tools must be refused fail-closed inside sandbox")

        var allowDoc = AgentPolicyDocument()
        allowDoc.rules = [AgentPolicyRule(id: "allow-demo-read", effect: .allow, reason: "test allow", mcp: ["demo-mcp"], tools: ["read_record"])]
        let allowed = MCPHost.sandboxToolPolicyRefusal(
            hello: MCPRelay.Hello(server: "demo-mcp", tab: realTab.uuidString, backend: "Copilot"),
            server: dummyServer,
            toolName: "read_record",
            arguments: [:],
            workdir: "/tmp/example-ws",
            policy: allowDoc
        )
        XCTAssertNil(allowed, "Explicitly policy-allowed MCP tool should pass")
    }

    // MARK: - 3. Fresh-Install Privacy Defaults & Upgrade Preservation

    func testFreshInstallDefaultsPersonalContextOffAndPreservesExistingUpgraders() {
        let freshSuiteName = "com.cantrip.test.fresh.\(UUID().uuidString)"
        let fresh = UserDefaults(suiteName: freshSuiteName)!
        defer { fresh.removePersistentDomain(forName: freshSuiteName) }

        let freshResult = AppSettings.resolvePersonalContextDefaults(in: fresh)
        XCTAssertFalse(freshResult.shareLocation)
        XCTAssertFalse(freshResult.fileRAGEnabled)
        XCTAssertFalse(freshResult.shareCalendar)
        XCTAssertFalse(freshResult.memoryEnabled)

        // After user changes backend on first run, subsequent launches STILL keep defaults OFF!
        fresh.set("claudeCode", forKey: "backend")
        let secondLaunch = AppSettings.resolvePersonalContextDefaults(in: fresh)
        XCTAssertFalse(secondLaunch.shareLocation)
        XCTAssertFalse(secondLaunch.fileRAGEnabled)
        XCTAssertFalse(secondLaunch.shareCalendar)
        XCTAssertFalse(secondLaunch.memoryEnabled)

        // Existing user upgrading from an earlier release (has legacy keys, no migration stamp).
        let upgradeSuiteName = "com.cantrip.test.upgrade.\(UUID().uuidString)"
        let existing = UserDefaults(suiteName: upgradeSuiteName)!
        defer { existing.removePersistentDomain(forName: upgradeSuiteName) }
        existing.set("claudeCode", forKey: "backend")
        existing.set(false, forKey: "shareLocation") // explicitly turned OFF before upgrade

        let upgraded = AppSettings.resolvePersonalContextDefaults(in: existing)
        XCTAssertFalse(upgraded.shareLocation, "Explicitly saved OFF preference must stay OFF")
        XCTAssertTrue(upgraded.fileRAGEnabled, "Unset pre-upgrade preference preserves legacy ON behavior")
        XCTAssertTrue(upgraded.shareCalendar, "Unset pre-upgrade preference preserves legacy ON behavior")
        XCTAssertTrue(upgraded.memoryEnabled, "Unset pre-upgrade preference preserves legacy ON behavior")
    }

    func testPrivacyGateDefaultsToEnforceOnFreshInstallAndPreservesSavedObserve() throws {
        XCTAssertEqual(PrivacyGateSettings().mode, .enforce)
        let savedObserve = try JSONDecoder().decode(
            PrivacyGateSettings.self,
            from: Data(#"{"mode":"observe"}"#.utf8)
        )
        XCTAssertEqual(savedObserve.mode, .observe)
    }

    // MARK: - 4. Direct ToolLocator Lookup Without Login Shell (/bin/zsh -l)

    func testToolLocatorFindsToolsDirectlyWithoutExecutingUserShellDotfiles() throws {
        let fakeHome = try makeTempDir("p0-tool-locator")
        let sentinel = fakeHome.appendingPathComponent("SHELL_PROFILE_EXECUTED")
        let trapScript = "touch \(String(reflecting: sentinel.path))\n"
        try trapScript.write(to: fakeHome.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try trapScript.write(to: fakeHome.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
        try trapScript.write(to: fakeHome.appendingPathComponent(".zshenv"), atomically: true, encoding: .utf8)

        func installTool(_ relPath: String) throws -> String {
            let url = fakeHome.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\necho ok\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }

        let voltaTool = try installTool(".volta/bin/p0-volta-cli")
        _ = try installTool(".nvm/versions/node/v20.11.0/bin/p0-nvm-cli")
        let newerNvmTool = try installTool(".nvm/versions/node/v22.9.1/bin/p0-nvm-cli")

        let locator = ToolLocator(home: fakeHome.path, inheritedPATH: "/usr/bin:/bin")
        XCTAssertEqual(locator.path(for: "p0-volta-cli"), voltaTool)
        XCTAssertEqual(locator.path(for: "p0-nvm-cli"), newerNvmTool, "Direct nvm lookup must pick newest semver bin")
        XCTAssertNil(locator.path(for: "p0-nonexistent-\(UUID().uuidString.prefix(8))"))
        XCTAssertNil(locator.path(for: "../sh"))
        XCTAssertNil(locator.path(for: "-rf"))
        XCTAssertEqual(ToolLocator.loginShellPath("sh"), "/bin/sh")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: sentinel.path),
            "ToolLocator must NEVER invoke /bin/zsh -l or execute user shell startup files"
        )
    }

    // MARK: - 5. Ephemeral Single-Use QR Pairing Tickets + HTTP Exchange

    func testPairingTicketStoreEnforcesSingleUseExpiryRotationRevokeAndRateLimit() {
        let store = PairingTicketStore()
        let tokenA = "bearer-token-alpha-0123456789abcdef012345"
        let tokenB = "bearer-token-bravo-0123456789abcdef012345"
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let issued = store.issue(forToken: tokenA, ttl: 300, now: t0)
        XCTAssertNotNil(issued)
        XCTAssertTrue(issued!.ticket.hasPrefix(PairingTicketStore.ticketPrefix))
        XCTAssertNotEqual(issued!.ticket, tokenA)
        XCTAssertEqual(store.activeCount(now: t0), 1)

        // Single-use exchange succeeds once and returns bearer token.
        let first = store.exchange(ticket: issued!.ticket, currentToken: tokenA, clientKey: "c1", now: t0.addingTimeInterval(5))
        XCTAssertEqual(first, .success(tokenA))
        XCTAssertEqual(store.activeCount(now: t0.addingTimeInterval(5)), 0)

        // Replay ALWAYS fails.
        let replay = store.exchange(ticket: issued!.ticket, currentToken: tokenA, clientKey: "c1", now: t0.addingTimeInterval(6))
        XCTAssertEqual(replay, .failure(.invalidOrExpired))

        // Expired ticket fails.
        let expTicket = store.issue(forToken: tokenA, ttl: 60, now: t0)!
        XCTAssertEqual(
            store.exchange(ticket: expTicket.ticket, currentToken: tokenA, clientKey: "c2", now: t0.addingTimeInterval(61)),
            .failure(.invalidOrExpired)
        )

        // Token rotation invalidates previously issued ticket (token fingerprint mismatch).
        let rotTicket = store.issue(forToken: tokenA, ttl: 300, now: t0)!
        XCTAssertEqual(
            store.exchange(ticket: rotTicket.ticket, currentToken: tokenB, clientKey: "c3", now: t0.addingTimeInterval(10)),
            .failure(.tokenMismatch)
        )

        // Instant revoke clears all pending tickets.
        _ = store.issue(forToken: tokenB, ttl: 300, now: t0)
        _ = store.issue(forToken: tokenB, ttl: 300, now: t0)
        XCTAssertEqual(store.activeCount(now: t0), 2)
        XCTAssertEqual(store.revokeAll(), 2)
        XCTAssertEqual(store.activeCount(now: t0), 0)

        // Brute-force guesses trigger 429 rate limiting.
        for _ in 0..<PairingTicketStore.maxFailedAttemptsPerWindow {
            _ = store.exchange(ticket: "ctpt_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", currentToken: tokenB, clientKey: "attacker", now: t0)
        }
        XCTAssertEqual(
            store.exchange(ticket: "ctpt_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", currentToken: tokenB, clientKey: "attacker", now: t0.addingTimeInterval(1)),
            .failure(.rateLimited)
        )

        // Bounded bucket map & global failure ceiling under rotating client keys.
        let boundedStore = PairingTicketStore()
        for i in 0..<(PairingTicketStore.maxTrackedClients + 50) {
            _ = boundedStore.exchange(
                ticket: "ctpt_ccccccccccccccccccccccccccccccccccccccccccc",
                currentToken: tokenB,
                clientKey: "peer:198.51.100.\(i)",
                now: t0
            )
        }
        XCTAssertLessThanOrEqual(boundedStore.trackedRateLimitBucketCount, PairingTicketStore.maxTrackedClients)
        XCTAssertEqual(
            boundedStore.exchange(ticket: "ctpt_ddddddddddddddddddddddddddddddddddddddddddd", currentToken: tokenB, clientKey: "peer:fresh", now: t0.addingTimeInterval(1)),
            .failure(.rateLimited),
            "Global failure ceiling must throttle rotating keys"
        )
    }

    func testRateLimitClientKeyIgnoresSpoofedForwardingHeadersFromNonLoopbackPeers() {
        let lanPeer = NWEndpoint.hostPort(host: .ipv4(IPv4Address("192.0.2.44")!), port: 54321)
        let keyFromLAN = RemoteControlServer.rateLimitClientKey(
            peerEndpoint: lanPeer,
            headers: ["x-forwarded-for": "198.51.100.99", "x-real-ip": "203.0.113.7"]
        )
        XCTAssertEqual(keyFromLAN, "peer:192.0.2.44", "Non-loopback peers MUST NOT spoof X-Forwarded-For")

        let loopbackPeer = NWEndpoint.hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: 54321)
        let keyFromProxy = RemoteControlServer.rateLimitClientKey(
            peerEndpoint: loopbackPeer,
            headers: ["x-forwarded-for": "198.51.100.1, 100.64.0.12"]
        )
        XCTAssertEqual(keyFromProxy, "proxy:100.64.0.12", "Loopback reverse proxy may pass client IP via X-Forwarded-For")
    }

    @MainActor
    func testDirectLANBootstrapTLSPSKExchangesTicketWithoutPriorBearerToken() async throws {
        PairingTicketStore.shared.resetForTests()
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...45_000)
        let testBearer = "cantrip-p0-lan-bootstrap-bearer-0123456789abcdef"
        server.start(port: port, token: testBearer)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let ticket = try XCTUnwrap(PairingTicketStore.shared.issue(forToken: testBearer))
        let otherActiveTicket = try XCTUnwrap(PairingTicketStore.shared.issue(forToken: testBearer))
        let pairPort = try XCTUnwrap(server.startPairExchangeLANListener(for: ticket))
        XCTAssertEqual(PairingTicketStore.shared.activeCount(), 2)

        // Connect over forward-secret Direct-LAN TLS-PSK keyed ONLY by `ticket` (NOT `testBearer`!).
        func sendTicketTLSPSK(method: String, path: String, body: Data?) async throws -> (Int, Data) {
            let bodyData = body ?? Data()
            let head = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(pairPort)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var req = Data(head.utf8)
            req.append(bodyData)
            let payload = req
            let conn = NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: UInt16(pairPort))!,
                using: RemoteLANProtocol.ticketParameters(ticket: ticket.ticket)
            )
            let q = DispatchQueue(label: "com.cantrip.test.pair-lan")
            let raw: Data = try await withCheckedThrowingContinuation { cont in
                let lock = NSLock()
                var done = false
                var acc = Data()
                func finish(_ res: Result<Data, Error>) {
                    let first = lock.withLock { () -> Bool in if done { return false }; done = true; return true }
                    guard first else { return }
                    conn.cancel()
                    cont.resume(with: res)
                }
                func recv() {
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, eof, err in
                        if let data { acc.append(data) }
                        if eof || err != nil {
                            finish(!acc.isEmpty ? .success(acc) : .failure(err ?? URLError(.badServerResponse)))
                        } else {
                            recv()
                        }
                    }
                }
                conn.stateUpdateHandler = { state in
                    if case .ready = state {
                        conn.send(content: payload, completion: .contentProcessed { err in
                            if let err { finish(.failure(err)); return }
                            recv()
                        })
                    } else if case .failed(let err) = state {
                        finish(.failure(err))
                    }
                }
                conn.start(queue: q)
            }
            let sep = Data([13, 10, 13, 10])
            let split = try XCTUnwrap(raw.range(of: sep))
            let headStr = String(decoding: raw[..<split.lowerBound], as: UTF8.self)
            let status = try XCTUnwrap(headStr.split(separator: "\r\n").first?.split(separator: " ").dropFirst().first.flatMap { Int($0) })
            return (status, Data(raw[split.upperBound...]))
        }

        // 1) Non-exchange route on ticket bootstrap listener MUST return 404.
        let (nonExchangeStatus, _) = try await sendTicketTLSPSK(method: "GET", path: "/api/v1/ready", body: nil)
        XCTAssertEqual(nonExchangeStatus, 404, "Ticket bootstrap listener must reject every non-exchange route")

        // 2) POST /api/v1/pair/exchange over TLS-PSK returns the bearer token without prior knowledge of it!
        let exchangeBody = try JSONSerialization.data(withJSONObject: ["ticket": ticket.ticket])
        let (status, payloadData) = try await sendTicketTLSPSK(method: "POST", path: "/api/v1/pair/exchange", body: exchangeBody)
        XCTAssertEqual(status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        XCTAssertEqual(json["token"] as? String, testBearer)

        // 3) Ticket-specific LAN bootstrap listener MUST tear down immediately once its owning
        //    ticket is consumed, EVEN WHILE `otherActiveTicket` remains active in PairingTicketStore!
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(PairingTicketStore.shared.activeCount(), 1, "Second independent ticket stays active: \(otherActiveTicket.ticket.prefix(10))")
        XCTAssertNil(server.activePairLANPort, "Consumed ticket's TLS-PSK listener must tear down immediately")
        XCTAssertNil(server.activePairLANTicketFingerprint)
    }

    @MainActor
    func testPairExchangeHTTPEndpointAndBackwardCompatibleBearerAuth() async throws {
        PairingTicketStore.shared.resetForTests()
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...45_000)
        let testBearer = "cantrip-p0-test-bearer-token-0123456789abcdef"
        server.start(port: port, token: testBearer)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let ticket = try XCTUnwrap(PairingTicketStore.shared.issue(forToken: testBearer))
        let link = CantripCLI.pairingTicketLink(
            name: "test-host",
            ticket: ticket.ticket,
            expiresAt: ticket.expiresAt,
            url: "https://example.ts.net",
            direct: nil
        )
        XCTAssertTrue(link.contains("ticket=\(ticket.ticket)"))
        XCTAssertFalse(link.contains(testBearer), "QR pairing link MUST NEVER embed the long-lived bearer token")

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1) Exchange ticket once over HTTP without Authorization header -> 200 + bearer token.
        var exchangeReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/pair/exchange")!)
        exchangeReq.httpMethod = "POST"
        exchangeReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        exchangeReq.httpBody = try JSONSerialization.data(withJSONObject: ["ticket": ticket.ticket])
        let (data1, resp1) = try await session.data(for: exchangeReq)
        let http1 = try XCTUnwrap(resp1 as? HTTPURLResponse)
        XCTAssertEqual(http1.statusCode, 200)
        XCTAssertEqual(http1.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let body1 = try XCTUnwrap(JSONSerialization.jsonObject(with: data1) as? [String: Any])
        XCTAssertEqual(body1["token"] as? String, testBearer)
        XCTAssertNotNil(body1["lanStatus"] as? String)

        // 2) Replay the exact same ticket -> 401.
        let (_, resp2) = try await session.data(for: exchangeReq)
        XCTAssertEqual((resp2 as? HTTPURLResponse)?.statusCode, 401)

        // 3) Backward-compatible legacy Bearer authentication continues working on existing endpoints.
        var readyReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/ready")!)
        readyReq.setValue("Bearer \(testBearer)", forHTTPHeaderField: "Authorization")
        let (_, resp3) = try await session.data(for: readyReq)
        XCTAssertEqual((resp3 as? HTTPURLResponse)?.statusCode, 200)
    }

    @MainActor
    func testSettingsManifestShowPairingCodeEmitsSingleUseTicketAndRevokeClearsIt() async throws {
        PairingTicketStore.shared.resetForTests()
        let testToken = "cantrip-long-lived-bearer-secret-9876543210abcd"

        let manifest = SettingsManifest.manifest(local: true)
        let pages = manifest["pages"] as? [[String: Any]] ?? []
        let allFieldKeys = pages.flatMap { ($0["sections"] as? [[String: Any]] ?? []) }
            .flatMap { ($0["fields"] as? [[String: Any]] ?? []) }
            .compactMap { $0["key"] as? String }
        XCTAssertTrue(allFieldKeys.contains("revokePairingTickets"))
        XCTAssertTrue(allFieldKeys.contains("remoteLANStatus"))

        let result = try SettingsManifest.makePairingCodePayload(
            token: testToken,
            displayName: "Test Mac",
            hostName: "test-mac",
            url: "https://example.ts.net",
            direct: "10.0.0.5:8766",
            lanStatus: "Listening on port 8766 (10.0.0.5)"
        )
        let link = try XCTUnwrap(result["link"] as? String)
        XCTAssertTrue(link.contains("cantripagent://pair?"))
        XCTAssertTrue(link.contains("ticket=\(PairingTicketStore.ticketPrefix)"))
        XCTAssertFalse(link.contains(testToken), "showPairingCode QR link MUST NEVER contain the long-lived bearer token")
        XCTAssertEqual(result["singleUse"] as? Bool, true)
        XCTAssertEqual(result["expiresInSeconds"] as? Int, Int(PairingTicketStore.defaultTTLSeconds))
        XCTAssertEqual(result["lanStatus"] as? String, "Listening on port 8766 (10.0.0.5)")
        XCTAssertGreaterThanOrEqual(PairingTicketStore.shared.activeCount(), 1)

        let revokeResponse = try await SettingsManifest.handle(["action": "revokePairingTickets"], local: true)
        let revoked = try XCTUnwrap(revokeResponse["result"] as? [String: Any])
        XCTAssertGreaterThanOrEqual(revoked["revokedCount"] as? Int ?? 0, 1)
        XCTAssertEqual(PairingTicketStore.shared.activeCount(), 0)
    }

    // MARK: - 6. Hardened install.sh

    func testInstallScriptNonClobberingSymlinkParentChecksAndSafeZshrc() throws {
        let installScript = repoRoot().appendingPathComponent("install.sh").path
        let repoCLI = repoRoot().appendingPathComponent("Scripts/cantrip").path

        func runInstall(home: URL, args: [String] = ["--cli-only"]) throws -> (Int32, String, String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [installScript] + args
            p.environment = [
                "HOME": home.path,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            ]
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            return (
                p.terminationStatus,
                String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            )
        }

        // A) Clean install creates symlink atomically, does NOT touch ~/.zshrc by default, and is idempotent.
        let cleanHome = try makeTempDir("p0-inst-clean")
        let (s1, _, e1) = try runInstall(home: cleanHome)
        XCTAssertEqual(s1, 0, "stderr=\(e1)")
        let installedLink = cleanHome.appendingPathComponent(".local/bin/cantrip").path
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: installedLink), repoCLI)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanHome.appendingPathComponent(".zshrc").path))
        let (s1b, _, e1b) = try runInstall(home: cleanHome)
        XCTAssertEqual(s1b, 0, "Re-running install.sh must be idempotent; stderr=\(e1b)")

        // B) Unrelated regular file at ~/.local/bin/cantrip MUST NOT be clobbered.
        let clobberHome = try makeTempDir("p0-inst-clobber")
        let binDir = clobberHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let customBin = binDir.appendingPathComponent("cantrip")
        try "user-custom-binary".write(to: customBin, atomically: true, encoding: .utf8)
        let (s2, _, e2) = try runInstall(home: clobberHome)
        XCTAssertNotEqual(s2, 0, "Must refuse to clobber unrelated file")
        XCTAssertTrue(e2.contains("Refusing to clobber"))
        XCTAssertEqual(try String(contentsOf: customBin, encoding: .utf8), "user-custom-binary")

        // C) Unrelated symlink at ~/.local/bin/cantrip MUST NOT be clobbered.
        let symDestHome = try makeTempDir("p0-inst-symdest")
        let symBinDir = symDestHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: symBinDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: symBinDir.appendingPathComponent("cantrip").path, withDestinationPath: "/bin/echo")
        let (s3, _, e3) = try runInstall(home: symDestHome)
        XCTAssertNotEqual(s3, 0, "Must refuse to clobber unrelated symlink")
        XCTAssertTrue(e3.contains("Refusing to clobber"))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symBinDir.appendingPathComponent("cantrip").path), "/bin/echo")

        // C2) Symlink pointing to a DIFFERENT checkout's .../Scripts/cantrip MUST NOT be clobbered!
        let otherCheckoutHome = try makeTempDir("p0-inst-other-checkout")
        let otherCheckoutScripts = otherCheckoutHome.appendingPathComponent("other-repo/Scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: otherCheckoutScripts, withIntermediateDirectories: true)
        let otherCantripScript = otherCheckoutScripts.appendingPathComponent("cantrip")
        try "#!/bin/sh\necho other\n".write(to: otherCantripScript, atomically: true, encoding: .utf8)
        let otherBinDir = otherCheckoutHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: otherBinDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: otherBinDir.appendingPathComponent("cantrip").path,
            withDestinationPath: otherCantripScript.path
        )
        let (s3b, _, e3b) = try runInstall(home: otherCheckoutHome)
        XCTAssertNotEqual(s3b, 0, "Must refuse to clobber symlink pointing to another checkout's Scripts/cantrip")
        XCTAssertTrue(e3b.contains("Refusing to clobber"))
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: otherBinDir.appendingPathComponent("cantrip").path),
            otherCantripScript.path
        )

        // D) Symlinked parent directory ~/.local MUST be rejected.
        let symParentHome = try makeTempDir("p0-inst-symparent")
        let realTarget = try makeTempDir("p0-inst-symparent-target")
        try FileManager.default.createSymbolicLink(atPath: symParentHome.appendingPathComponent(".local").path, withDestinationPath: realTarget.path)
        let (s4, _, e4) = try runInstall(home: symParentHome)
        XCTAssertNotEqual(s4, 0, "Must reject symlinked parent directory")
        XCTAssertTrue(e4.contains("symlinked directory"))

        // E) World-writable ~/.local/bin (0777) MUST be rejected.
        let modeHome = try makeTempDir("p0-inst-mode")
        let modeBin = modeHome.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: modeBin, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: modeBin.path)
        let (s5, _, e5) = try runInstall(home: modeHome)
        XCTAssertNotEqual(s5, 0, "Must reject world-writable directory")
        XCTAssertTrue(e5.contains("writable"))

        // F) --update-rc rejects symlinked ~/.zshrc and updates regular ~/.zshrc idempotently once.
        let rcSymHome = try makeTempDir("p0-inst-rcsym")
        try FileManager.default.createSymbolicLink(atPath: rcSymHome.appendingPathComponent(".zshrc").path, withDestinationPath: "/etc/hosts")
        let (s6, _, e6) = try runInstall(home: rcSymHome, args: ["--cli-only", "--update-rc"])
        XCTAssertNotEqual(s6, 0, "Must reject symlinked ~/.zshrc")
        XCTAssertTrue(e6.contains("symlinked"))

        let rcOkHome = try makeTempDir("p0-inst-rcok")
        let (s7, _, e7) = try runInstall(home: rcOkHome, args: ["--cli-only", "--update-rc"])
        XCTAssertEqual(s7, 0, "stderr=\(e7)")
        let (s7b, _, e7b) = try runInstall(home: rcOkHome, args: ["--cli-only", "--update-rc"])
        XCTAssertEqual(s7b, 0, "stderr=\(e7b)")
        let zshrcText = try String(contentsOf: rcOkHome.appendingPathComponent(".zshrc"), encoding: .utf8)
        XCTAssertEqual(zshrcText.components(separatedBy: "# >>> cantrip cli >>>").count - 1, 1, "PATH block must be idempotent")
    }
}
