import CantripCluster
import XCTest
@testable import Cantrip

/// Two hosts and the real `cantrip-witness`, which the owner lets in. `CANTRIP_STORE_BINARY` and `CANTRIP_WITNESS_BINARY`
/// name the programs that `Scripts/cluster-store` builds.
@MainActor
class VotersTestCase: TwoDevicesTestCase {
    var host: ClusterHost { .shared }
    var witness = Process(), witnessName = "witness"
    var witnessDir: URL { dir.appendingPathComponent(witnessName) }

    func startWitness() throws {
        guard let binary = ProcessInfo.processInfo.environment["CANTRIP_WITNESS_BINARY"], VoterStore.binary != nil else { throw XCTSkip("Scripts/cluster-store builds the store and the witness this needs.") }
        try FileManager.default.createDirectory(at: witnessDir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("\(witnessName).log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let out = try FileHandle(forWritingTo: log)
        try out.seekToEnd()
        witness = Process()
        witness.executableURL = URL(fileURLWithPath: binary)
        witness.arguments = ["run"]
        witness.environment = ["CANTRIP_WITNESS_DIR": witnessDir.path, "CANTRIP_WITNESS_ADDRESS": "127.0.0.1:\(device.port + (witnessName == "witness" ? 4 : 6))", "CANTRIP_WITNESS_HEALTH": "127.0.0.1:\(device.port + (witnessName == "witness" ? 5 : 7))", "CANTRIP_WITNESS_NAME": witnessName,
                               "CANTRIP_JOIN_ADDRESS": "http://127.0.0.1:\(device.port)", "CANTRIP_STORE_BINARY": VoterStore.binary!.path, "HOME": witnessDir.path, "PATH": "/usr/bin:/bin"]
        (witness.standardOutput, witness.standardError) = (out, out)
        try witness.run()
    }
    var witnessLog: String { (try? String(contentsOf: dir.appendingPathComponent("\(witnessName).log"), encoding: .utf8)) ?? "" }

    /// The witness joins as the owner approves it.
    func joinWitness() async throws {
        try startWitness()
        try await wait("the witness's code") { self.witnessLog.contains("confirmation code: ") }
        let code = witnessLog.components(separatedBy: "confirmation code: ")[1].prefix { !$0.isNewline }
        let action = try XCTUnwrap(TestCluster.fields(SettingsManifest.manifest(local: true)).keys.first { $0.hasPrefix("cluster.approve.") })
        _ = try await SettingsManifest.handle(["action": action, "approval": ["code": String(code)]], local: true)
        try await wait("the witness's probe") { self.host.withKernel { $0.device(self.witnessName)?.capabilities == ["voter"] } == true }
    }

    override func setUp() async throws {
        host.voting.resume() // The class before this one, in the same process, ended with `halt`.
        try await super.setUp()
    }

    override func tearDown() async throws {
        if witness.isRunning { witness.terminate(); witness.waitUntilExit() }
        host.voting.halt()
        try await super.tearDown()
    }
}
