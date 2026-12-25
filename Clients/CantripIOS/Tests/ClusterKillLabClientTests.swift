import XCTest
@testable import Hermes

/// The whole app model against the kill lab's real devices (`Scripts/cluster-kill-lab`, CANTRIP_KILL_LAB_CLIENTS), on the
/// iPhone, iPad and Mac. It polls by itself as in the app and writes "<ms> <device>" for every answer it got; the lab reads
/// how long it was without one after a kill. `TEST_RUNNER_CANTRIP_KILL_LAB_CLIENTS=<folder>` runs it.
@MainActor
final class ClusterKillLabClientTests: XCTestCase {
    private struct Lab: Decodable { var url: String, token: String, home: String }

    func testFollowsEveryTakeoverByItself() async throws {
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_KILL_LAB_CLIENTS"] else { throw XCTSkip("Scripts/cluster-kill-lab runs this.") }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        func over() -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent("finish").path) }
        #if os(macOS)
        let kind = "mac"
        #else
        let kind = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
        var found: Lab?
        while found == nil {
            if over() { return XCTFail("The lab ended first.") }
            found = (try? Data(contentsOf: folder.appendingPathComponent("cluster.json"))).flatMap { try? JSONDecoder().decode(Lab.self, from: $0) }
            try await Task.sleep(for: .milliseconds(200))
        }
        let lab = try XCTUnwrap(found), suite = "ClusterKillLabClientTests.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: ServerCredentialStore(read: { secrets[$0] }, write: { secrets[$0] = $1 }, remove: { secrets[$0] = nil }))
        let model = CantripRemoteModel(servers: servers)
        defer { model.setAppActive(false) }
        model.setAppActive(true)
        try await model.selectServer(try servers.add(ServerDraft(name: "Desk", url: lab.url, credential: lab.token, tailscaleOnly: true)))
        let file = folder.appendingPathComponent("\(kind).seen")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        var last: Date?, count = 0
        while !over() {
            // An answer counts once the app follows the cluster and shows itself as connected.
            if let at = model.lastAuthenticatedAt, at != last, model.isConnected, model.clusterFollower?.saved?.main == true {
                last = at
                count += 1
                try out.write(contentsOf: Data("\(Int64(at.timeIntervalSince1970 * 1000)) \(model.followedDevice ?? lab.home)\n".utf8))
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(count, 0)
    }
}
