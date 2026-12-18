import Foundation
import XCTest
@testable import Cantrip

final class FleetSSHRouteXCTests: XCTestCase {
    private typealias Kind = FleetSSHRoute.Kind
    private static func fixture(node: UInt8) -> FleetSSHRoutes {
        FleetSSHRoutes(alias: "render", bonjour: "render.local",
                       ethernet: "10.0.0.\(node)", tailscale: "100.64.0.\(node)")
    }
    private let profile = fixture(node: 8)
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var now = 100.0
    private var peer = "169.254.40.8"
    private var announced: String? = "169.254.40.8"
    private var online: Set<Kind> = [.thunderbolt, .ethernet, .tailscale]
    private var probes = [Kind]()
    private var discoveries = 0
    private var router: FleetSSHRouter {
        FleetSSHRouter(directory: root, clock: { self.now }, identity: { _ in "trusted.example" },
            discover: { name, bridge in
                XCTAssertEqual(name, "render.local")
                XCTAssertEqual(bridge, "bridge0")
                self.discoveries += 1
                return self.announced
            },
            interface: { address in
                if address.hasPrefix("169.254.") { return "bridge0" }
                return address.hasPrefix("10.") ? "en0" : "utun7"
            },
            authenticate: { route, _ in
                self.probes.append(route.route)
                guard self.online.contains(route.route),
                      route.route != .thunderbolt || route.address == self.peer else { return nil }
                return .init(peerBridge: self.peer)
            })
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    func testFallbackAndPreferredRouteRecoveryHaveFixedDeadlines() throws {
        online = [.tailscale]
        XCTAssertEqual(try router.select(profile).route, .tailscale)
        XCTAssertEqual(probes, [.thunderbolt, .ethernet, .tailscale])
        online.insert(.ethernet)
        now += 6
        XCTAssertEqual(try router.select(profile).route, .tailscale)
        now += 7
        XCTAssertEqual(try router.select(profile).route, .ethernet)
        online.insert(.thunderbolt)
        now += 13
        XCTAssertEqual(try router.select(profile).route, .thunderbolt)
        XCTAssertEqual(discoveries, 3)
    }

    func testStaleEndpointRediscoveredFromBonjourAndAuthenticatedPeer() throws {
        let first = try router.select(profile)
        XCTAssertEqual(first.address, peer)
        peer = "169.254.41.9"
        announced = peer
        now += 3
        XCTAssertEqual(try router.select(profile).address, peer)
        XCTAssertEqual(discoveries, 2)
        peer = "169.254.42.9"
        now += 3
        let fresh = try router.select(profile)
        XCTAssertEqual(fresh.address, peer)
        XCTAssertEqual(probes.suffix(3), [.thunderbolt, .ethernet, .thunderbolt])
        router.invalidate(first, profile: profile)
        let count = probes.count
        XCTAssertEqual(try router.select(profile), fresh)
        XCTAssertEqual(probes.count, count)
        router.invalidate(fresh, profile: profile)
        XCTAssertEqual(try router.select(profile).address, peer)
        XCTAssertGreaterThan(probes.count, count)
    }

    func testAllDownIsExplicitAndNegativeCacheLimitsProbes() throws {
        online = []
        XCTAssertThrowsError(try router.select(profile)) { XCTAssertTrue($0.localizedDescription.contains("No authenticated")) }
        XCTAssertThrowsError(try router.select(profile))
        XCTAssertEqual(probes, [.thunderbolt, .ethernet, .tailscale])
        now += 5
        online = [.ethernet]
        XCTAssertEqual(try router.select(profile).route, .ethernet)
        XCTAssertThrowsError(try router.select(profile, via: .thunderbolt))
        XCTAssertEqual(try router.select(profile).route, .ethernet)
    }

    func testWrongInterfaceOrUntrustedDiscoveryNeverWins() throws {
        var mismatch = router
        mismatch.interface = { _ in "en0" }
        XCTAssertEqual(try mismatch.select(profile).route, .ethernet)
        XCTAssertEqual(probes, [.ethernet])
        announced = "203.0.113.8"
        peer = "169.254.1.1; bad"
        XCTAssertThrowsError(try router.select(profile, via: .thunderbolt))
        var invalid = profile
        invalid.peerBridge = "bridge0;echo"
        XCTAssertThrowsError(try router.select(invalid))
        var missing = router
        missing.identity = { _ in nil }
        XCTAssertThrowsError(try missing.select(profile))
        XCTAssertEqual(probes, [.ethernet])
    }

    func testTrustComesFromTheOriginalSSHIdentity() {
        XCTAssertEqual(FleetSSHRouter.hostIdentity("hostname worker.example\nport 22\nhostkeyalias none\n"), "worker.example")
        XCTAssertEqual(FleetSSHRouter.hostIdentity("hostname worker.example\nhostkeyalias pinned.example\n"), "pinned.example")
        XCTAssertNil(FleetSSHRouter.hostIdentity("hostname worker.example\nport 2222\n"))
        XCTAssertNil(FleetSSHRouter.hostIdentity("hostkeyalias none\n"))
    }

    func testChangedWorkerProfileOrTrustIdentityBypassesHealthyCache() throws {
        online = [.ethernet]
        XCTAssertEqual(try router.select(profile).address, profile.ethernet)
        let replacement = Self.fixture(node: 9)
        XCTAssertEqual(try router.select(replacement).address, replacement.ethernet)
        var changed = router
        changed.identity = { _ in "replacement.example" }
        XCTAssertEqual(try changed.select(replacement).hostKeyAlias, "replacement.example")
        XCTAssertEqual(probes.filter { $0 == .ethernet }.count, 3)
    }

    func testOverrideIsolatedAndAllConsumersUseTrustedIdentity() throws {
        let automatic = try router.select(profile)
        let forced = try router.select(profile, via: .tailscale)
        XCTAssertEqual(forced.route, .tailscale)
        XCTAssertEqual(try router.select(profile), automatic)
        XCTAssertEqual(discoveries, 1)
        for route in [automatic, forced, try router.select(profile, via: .ethernet)] {
            let ssh = try FleetRouteCLI.invocation("ssh", operands: ["python3", "-", "x y"], route: route)
            XCTAssertEqual(ssh.suffix(2), ["render", "'python3' '-' 'x y'"])
            XCTAssertEqual(ssh.suffix(3).first, "--")
            let scp = try FleetRouteCLI.invocation("scp", operands: [":file", "path with spaces"], route: route)
            let rsync = try FleetRouteCLI.invocation("rsync", operands: ["file", ":remote"], route: route)
            XCTAssertEqual(scp.suffix(2), ["render:file", "path with spaces"])
            XCTAssertEqual(rsync.last, "render:remote")
            for args in [ssh, scp, rsync] {
                let flags = args.joined(separator: " ")
                for flag in ["-oHostKeyAlias=trusted.example", "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no",
                             "-oControlPath=none", "-oHostName=\(route.address)"] { XCTAssertTrue(flags.contains(flag)) }
            }
            XCTAssertThrowsError(try FleetRouteCLI.invocation("scp", operands: ["other:file", ":file"], route: route))
            XCTAssertThrowsError(try FleetRouteCLI.invocation("rsync", operands: ["local", "::module"], route: route))
        }
        var worker = FleetWorkerConfig(id: "node", transport: .ssh, sshTarget: "render", os: .macos,
                                       arch: "arm64", maxSlots: 1, capabilities: ["python"], sshRoutes: profile)
        XCTAssertEqual(worker.activeRoutes, profile)
        worker.sshTarget = "other-alias"
        XCTAssertNil(worker.activeRoutes)
    }

    func testParallelColdCallersShareOneAuthenticatedDecision() throws {
        let instance = router
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                let route = try instance.select(self.profile)
                XCTAssertEqual(route.route, .thunderbolt)
            }
            catch { XCTFail(error.localizedDescription) }
        }
        XCTAssertEqual(discoveries, 1)
        XCTAssertEqual(probes, [.thunderbolt])
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("worker-render/route.json").path)
        XCTAssertEqual(mode[.posixPermissions] as? Int, 0o600)
    }
}
