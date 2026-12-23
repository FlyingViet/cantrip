import CantripCluster
import XCTest
@testable import Cantrip

/// Two real hosts with one service, for the clients' UI tests and for looking at: it writes {url, token} to the
/// file `CANTRIP_SERVICE_DEMO` names and serves until that file is gone, 9 minutes at most (the second host stops after 10).
///   CANTRIP_SERVICE_DEMO=/tmp/services.json swift test --filter ServiceDemoHost
@MainActor
final class ServiceDemoHost: TwoDevicesTestCase {
    private static var file: String? { ProcessInfo.processInfo.environment["CANTRIP_SERVICE_DEMO"] }

    override func setUp() async throws {
        guard Self.file != nil else { throw XCTSkip("Only for the clients' UI tests: set CANTRIP_SERVICE_DEMO") }
        try await super.setUp()
    }

    func testServe() async throws {
        let answer = URL(fileURLWithPath: try XCTUnwrap(Self.file))
        let program = dir.appendingPathComponent("example-service.py")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cluster/example-service.py"), to: program)
        let folder = URL(fileURLWithPath: ServiceDefinition.home).appendingPathComponent("Sites/example-builds")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for n in 1...3 { try Data(repeating: UInt8(n), count: 100_000).write(to: folder.appendingPathComponent("build-\(n).ipa")) }
        let builds = ServiceDefinition(title: "Builds", port: try XCTUnwrap(ServiceRunner.freePort()), command: "/usr/bin/python3",
                                       args: [program.path, "builds", "{port}", "~/Sites/example-builds"], requires: ["macos"], data: .init(kind: .folder, path: "~/Sites/example-builds"))
        let draft = ClusterSettings.bundles.servicesFile
        XCTAssertTrue(draft.path.hasPrefix(ServiceDefinition.home))
        try FileManager.default.createDirectory(at: draft.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(["builds": builds]).write(to: draft)
        ClusterSettings.forgetBundles()
        _ = try await SettingsManifest.handle(["action": "cluster.share"], local: true)
        try await wait("the service") { ServiceKeeper.shared.view().first?.targets == [self.other] }
        try JSONEncoder().encode(["url": "http://127.0.0.1:\(device.port)", "token": device.token]).write(to: answer)
        chmod(answer.path, 0o600)
        let end = Date().addingTimeInterval(540)
        while Date() < end, FileManager.default.fileExists(atPath: answer.path) {
            try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: serves until the caller removes its file
        }
        try Data("{}".utf8).write(to: draft)
        ClusterSettings.forgetBundles()
        _ = try await SettingsManifest.handle(["action": "cluster.share"], local: true)
        try await wait("the service to stop") { ServiceRunner.shared.reports.isEmpty }
    }
}
