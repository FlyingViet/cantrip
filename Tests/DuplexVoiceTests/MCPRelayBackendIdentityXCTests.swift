import XCTest
@testable import Cantrip

/// Regression for 2026-12-19: every relayed MCP server in a Claude Code session failed with
/// "MCP relay rejected spoofed backend identity (claimed Claude Code)" because the relay's
/// authoritative backend was the tab's *configured* backend (Copilot), while the host had
/// actually launched Claude Code for that tab (Copilot quota skip / failover / smart route).
final class MCPRelayBackendIdentityXCTests: XCTestCase {
    private let tab = UUID()
    private let resolver: (pid_t) -> CLIServer.VerifiedCaller = { _ in .tab(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!) }

    private func authenticate(_ backend: String?, registry: WorkspaceSandboxRuntimeRegistry, tab: UUID,
                              stamped: String? = nil) -> Result<MCPRelay.VerifiedPeer, MCPRelay.PeerAuthError> {
        MCPRelay.authenticatePeer(
            MCPRelay.Hello(server: "sentry", tab: tab.uuidString, backend: backend),
            peerPID: 4242, hostPID: 9999,
            resolveCaller: { _ in .tab(tab) },
            resolveBackend: { _ in stamped },
            tabState: { registry.state(for: $0) },
            resolutionForTab: { id, dir in registry.resolution(for: id, workdir: dir) }
        )
    }

    func testFailoverBackendLaunchedByHostIsAccepted() {
        let registry = WorkspaceSandboxRuntimeRegistry()
        // The tab is configured for Copilot …
        registry.syncTab(id: tab, override: nil, workdir: "/tmp/ws", backend: .copilot)
        // … but Copilot is out of quota, so the host starts Claude Code for this tab.
        registry.recordBackendLaunch(tabID: tab, backend: .claudeCode)

        switch authenticate("Claude Code", registry: registry, tab: tab) {
        case .success(let peer): XCTAssertEqual(peer.hello.backend, "Claude Code")
        case .failure(let error): XCTFail("Host-launched failover backend must authenticate: \(error.message)")
        }
        // The configured backend's own processes (still alive from earlier turns) keep working.
        if case .failure(let error) = authenticate("Copilot", registry: registry, tab: tab) {
            XCTFail("Configured backend must still authenticate: \(error.message)")
        }
    }

    func testBackendTheHostNeverLaunchedForTheTabIsStillRefused() {
        let registry = WorkspaceSandboxRuntimeRegistry()
        registry.syncTab(id: tab, override: nil, workdir: "/tmp/ws", backend: .copilot)
        registry.recordBackendLaunch(tabID: tab, backend: .claudeCode)
        for spoof in ["Codex", "Antigravity", "Cantrip views", "made-up"] {
            if case .success = authenticate(spoof, registry: registry, tab: tab) {
                XCTFail("\(spoof) was never launched for this tab and must be refused")
            }
        }
        // Another tab's launches never leak into this one.
        let other = UUID()
        registry.syncTab(id: other, override: nil, workdir: "/tmp/ws2", backend: .copilot)
        if case .success = authenticate("Claude Code", registry: registry, tab: other) {
            XCTFail("A launch recorded for one tab must not authorize another")
        }
    }

    func testUnclaimedBackendResolvesToTheOneRunningNow() {
        let registry = WorkspaceSandboxRuntimeRegistry()
        registry.syncTab(id: tab, override: nil, workdir: "/tmp/ws", backend: .copilot)
        registry.recordBackendLaunch(tabID: tab, backend: .claudeCode)
        switch authenticate(nil, registry: registry, tab: tab) {
        case .success(let peer): XCTAssertEqual(peer.hello.backend, "Claude Code")
        case .failure(let error): XCTFail(error.message)
        }
        // A later sync of the configured backend (tab metadata change) doesn't drop the live launch.
        registry.syncTab(id: tab, override: nil, workdir: "/tmp/ws", backend: .copilot)
        if case .failure(let error) = authenticate("Claude Code", registry: registry, tab: tab) {
            XCTFail("Re-syncing tab config must not revoke a live launch: \(error.message)")
        }
        registry.removeTab(id: tab)
        XCTAssertTrue(registry.state(for: tab).launchedBackends.isEmpty)
    }

    /// Review finding: inside one tab, a process may not borrow another backend the tab also ran.
    /// The host's `CANTRIP_BACKEND` stamp on the process tree decides.
    func testStampedProcessCannotClaimAnotherLaunchedBackend() {
        let registry = WorkspaceSandboxRuntimeRegistry()
        registry.syncTab(id: tab, override: nil, workdir: "/tmp/ws", backend: .copilot)
        registry.recordBackendLaunch(tabID: tab, backend: .claudeCode)
        if case .success = authenticate("Claude Code", registry: registry, tab: tab, stamped: "Copilot") {
            XCTFail("A Copilot process must not pass as Claude Code even though Claude Code ran in this tab")
        }
        switch authenticate(nil, registry: registry, tab: tab, stamped: "Copilot") {
        case .success(let peer): XCTAssertEqual(peer.hello.backend, "Copilot", "the stamp, not the running default")
        case .failure(let error): XCTFail(error.message)
        }
        if case .failure(let error) = authenticate("Claude Code", registry: registry, tab: tab, stamped: "Claude Code") {
            XCTFail(error.message)
        }
    }

    func testOutermostBackendStampWins() {
        // host 5 -> backend 10 (stamped Claude Code) -> shell 11 (sets Copilot) -> relay 12
        let parents: [pid_t: pid_t] = [12: 11, 11: 10, 10: 5]
        let stamps: [pid_t: String] = [10: "Claude Code", 11: "Copilot"]
        XCTAssertEqual(CLIServer.resolveVerifiedBackend(peerPID: 12, hostPID: 5, parentPID: { parents[$0] }, backendForPID: { stamps[$0] }), "Claude Code")
        // Not a descendant of the host: nothing.
        XCTAssertNil(CLIServer.resolveVerifiedBackend(peerPID: 12, hostPID: 99, parentPID: { parents[$0] }, backendForPID: { stamps[$0] }))
    }

    func testRefusalLogLineIsSanitized() {
        XCTAssertEqual(MCPRelay.logSafe("evil\n[10:00] forged"), "evil [10:00] forged")
        XCTAssertEqual(MCPRelay.logSafe(String(repeating: "a", count: 100)).count, 81)
    }

    /// The live path: `ChatSession` records whichever backend it actually starts a run on.
    @MainActor
    func testChatSessionRecordsTheBackendItRunsOn() {
        let id = UUID()
        let session = ChatSession(id: id)
        defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: id) }
        session.runningBackendKind = .claudeCode
        XCTAssertTrue(WorkspaceSandboxRuntimeRegistry.shared.state(for: id).launchedBackends.contains(.claudeCode))
        XCTAssertEqual(WorkspaceSandboxRuntimeRegistry.shared.state(for: id).runningBackend, .claudeCode)
    }

    /// Cantrip's own relay entries read back from a backend's config carry that backend's
    /// `--backend` (cantrip_code came back from Copilot as `--backend Copilot`), which the relay
    /// then refuses in every other backend. The registry must not keep them as plain servers.
    func testImportDropsCantripsOwnRelayEntries() {
        let relay = "/Applications/Cantrip.app/Contents/Resources/bin/cantrip-mcp-relay"
        let imported = [
            MCPServer(name: "cantrip_code", command: relay, args: ["cantrip_code", "--backend", "Copilot"]),
            MCPServer(name: "sentry", command: "/opt/script/cantrip-mcp", args: ["sentry", "--backend", "Copilot"]),
            MCPServer(name: "homelab", command: "/usr/bin/python3", args: ["server.py"]),
        ]
        let kept = MCPRegistry.droppingCantripRelayEntries(imported)
        XCTAssertEqual(kept.map(\.name), ["homelab"])
    }
}
