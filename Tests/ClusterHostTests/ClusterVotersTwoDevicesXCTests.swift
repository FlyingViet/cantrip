import CantripCluster
import XCTest
@testable import Cantrip

/// Phase 3 items 1, 3 and 4, with two hosts and the real `cantrip-witness`: three stores that agree, a main device that is
/// lost and replaced without anyone's help, and a witness that goes away. `CANTRIP_STORE_BINARY` and `CANTRIP_WITNESS_BINARY`
/// name the programs that `Scripts/cluster-store` builds.
@MainActor
final class ClusterVotersTwoDevicesXCTests: TwoDevicesTestCase {
    private var host: ClusterHost { .shared }
    private var witness = Process(), witnessName = "witness"
    private var witnessDir: URL { dir.appendingPathComponent(witnessName) }

    private var theirs: URL { there.appendingPathComponent("b/Library/Application Support/Cantrip/cluster") }
    private var folderOfB: URL {
        let all = FileManager.default.enumerator(at: there, includingPropertiesForKeys: nil)
        while let url = all?.nextObject() as? URL { if url.lastPathComponent == "device-key.json", url.deletingLastPathComponent().lastPathComponent == "cluster" { return url.deletingLastPathComponent() } }
        return theirs
    }
    private lazy var clusterOfB = folderOfB
    private func kernelOfB() -> ClusterKernel? {
        let file = clusterOfB.appendingPathComponent("kernel.sqlite").path
        return ClusterKernel.exists(file) ? try? ClusterKernel(path: file) : nil
    }

    private func startWitness() throws {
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
    private var witnessLog: String { (try? String(contentsOf: dir.appendingPathComponent("\(witnessName).log"), encoding: .utf8)) ?? "" }

    /// The witness joins as the owner approves it.
    private func joinWitness() async throws {
        try startWitness()
        try await wait("the witness's code") { self.witnessLog.contains("confirmation code: ") }
        let code = witnessLog.components(separatedBy: "confirmation code: ")[1].prefix { !$0.isNewline }
        let action = try XCTUnwrap(TestCluster.fields(SettingsManifest.manifest(local: true)).keys.first { $0.hasPrefix("cluster.approve.") })
        _ = try await SettingsManifest.handle(["action": action, "approval": ["code": String(code)]], local: true)
        try await wait("the witness's probe") { self.host.withKernel { $0.device(self.witnessName)?.capabilities == ["voter"] } == true }
    }

    /// The store's folder and process exist only where somebody votes (item 6).
    private func assertNoStore(_ when: String, file: StaticString = #filePath, line: UInt = #line) {
        for f in [host.folder, clusterOfB] { XCTAssertFalse(FileManager.default.fileExists(atPath: f.appendingPathComponent("voter").path), "\(when): \(f.path)", file: file, line: line) }
        XCTAssertNil(host.voting.status, when, file: file, line: line)
        XCTAssertEqual(stores(), [], when, file: file, line: line)
    }
    /// Store processes of this test's hosts, by the folder in their arguments.
    private func stores() -> [String] {
        let all = (try? ProcessRunner.run("/bin/ps", ["-axww", "-o", "pid=,command="], errorOutput: .merge, timeout: 10))?.text ?? ""
        return all.split(separator: "\n").map(String.init).filter { l in l.contains("-raft-addr") && [host.folder, clusterOfB].contains { l.contains($0.appendingPathComponent("voter").path) } }
    }

    /// All three keep the records from then on.
    private func convert() async throws {
        assertNoStore("a coordinator and its helper")
        try await joinWitness()
        assertNoStore("a paired witness alone changes nothing")
        try host.withKernel { try $0.requestProbe(self.other) }
        try await wait("the witness and desk-b's address") {
            self.host.withKernel { k in k.device("witness")?.capabilities == ["voter"] && k.device(self.other).flatMap(Succession.address) != nil && k.device(self.other)?.capabilities.contains("voter") == true } == true
        }
        await ClusterSettings.probeSelf()
        // Two alone are refused, with the reason and the two ways out (item 7).
        let k = try XCTUnwrap(host.openKernel())
        XCTAssertThrowsError(try ClusterCLI.wantedVoters(k, ["add", other])) {
            let said = ($0 as? CantripCLI.Failure)?.message ?? ""
            XCTAssertTrue(said.contains("a majority of two is two") && said.contains("Pair a witness") && said.contains("a standby that you promote yourself"), said)
        }
        XCTAssertTrue(k.wantedVoters.isEmpty)
        try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["add", self.other, "witness"]), me: self.me(k), sign: self.host.sign) }
        let began = Date()
        ClusterSettings.refresh()
        try await wait("three voters", seconds: 90) { self.host.voting.status?.isWhole == true }
        XCTAssertEqual(stores().count, 2, "control: this is how a store looks")
        print("VOTERS: three voters after \(Int(Date().timeIntervalSince(began) * 1000)) ms: \(host.voting.status!.line)")
    }

    // MARK: Turns that run meanwhile (item 4)

    private func steps(_ folder: String) -> Int { ((try? String(contentsOfFile: folder + "/steps.txt", encoding: .utf8)) ?? "").split(separator: "\n").count }
    private func sent(_ side: String, _ name: String) -> [[String: Any]] {
        ScriptedBackend.prompts(dir.appendingPathComponent("\(side)/prompts.jsonl")).filter { "\($0["prompt"] ?? "")\($0["user"] ?? "")".contains(name) }
    }
    private func newTab(_ name: String) throws -> ChatSession {
        let url = dir.appendingPathComponent("a/projects/\(name)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "remember \(name)\n".write(to: url.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { _ = try ClusterWorkspace.git(url.path, arguments) }
        return try device.tab(in: url)
    }
    /// It took two steps before the loss, takes two more while nobody coordinates and the rest after.
    private func assertUninterrupted(_ side: String, _ name: String, _ folder: String, _ when: String) async throws {
        Self.shared!.limit(nil, on: side)
        try await wait("the end of the turn, \(when)") { self.steps(folder) == 6 }
        let text = try String(contentsOfFile: folder + "/steps.txt", encoding: .utf8)
        XCTAssertEqual(text, (1...6).map { "step \($0)\n" }.joined(), when)
        XCTAssertEqual(sent(side, name).count, 1, "\(when): the same turn, not started again")
    }

    private func me(_ k: ClusterKernel) -> String { k.coordinatorId ?? "" }

    override func tearDown() async throws {
        if let run = testRun, run.totalFailureCount > 0, Self.shared != nil {
            print("WITNESS:", witnessLog.suffix(3_000))
            print("THIS DEVICE:", ((try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("cluster-") }.suffix(40).joined(separator: "\n"))
        }
        if witness.isRunning { witness.terminate(); witness.waitUntilExit() }
        host.voting.halt()
        try await super.tearDown()
    }

    /// Throws when it isn't written, also because this device has already stepped down and has no kernel left to write to.
    private func hold(_ reason: String) throws {
        guard try host.withKernel({ try $0.setHold(scope: "cluster", source: "person", reason: reason, until: nil) }) != nil else {
            throw ClusterError(code: "no-cluster", message: "This device doesn't coordinate a cluster.", status: 404)
        }
    }
    private func reasons(_ k: ClusterKernel?) -> Set<String> { Set(k?.holds(now: ClusterSettings.now()).map(\.reason) ?? []) }

    func testTheOthersGoOnWhenTheMainDeviceOrTheWitnessIsLost() async throws {
        let me = me
        try await convert()
        XCTAssertTrue(host.withKernel { $0.isReplicated }!)
        // Whichever voter leads the store, it is the coordinator again soon, so losing another one stops no change.
        let store = host.voting.store
        try await wait("the coordinator to lead the store", seconds: 20) { store.leader == me }
        for voter in ["witness", other] {
            XCTAssertTrue(try store.handOver(to: voter))
            XCTAssertFalse(try store.handOver(to: voter), "only the one that leads can")
            try await wait("\(voter) to lead the store") { store.leader == voter }
            try await wait("\(voter) to hand it back", seconds: 20) { store.leader == me }
        }
        try hold("before")
        let moved = try newTab("runs-there")
        try await TabMoves.shared.move(moved.id, to: other)
        Self.shared!.limit(2)
        let change = there.appendingPathComponent("change")
        try JSONSerialization.data(withJSONObject: ["id": moved.id.uuidString, "send": "Do the six steps inside for runs-there"]).write(to: change, options: .atomic)
        try await wait("two steps there") { self.sent("b", "runs-there").first.map { self.steps($0["workdir"] as? String ?? "") } == 2 }
        let folder = try XCTUnwrap(sent("b", "runs-there").first?["workdir"] as? String)

        // The main device loses its network and its store at once.
        device.server.stop()
        host.voting.halt()
        ClusterSettings.refresh() // Something always changes at that moment: it must not start the vote again.
        let lost = Date()
        Self.shared!.limit(4)
        try await wait("steps while nobody coordinates") { self.steps(folder) == 4 }
        XCTAssertNil(kernelOfB(), "control: desk-b hasn't taken over yet")
        XCTAssertEqual(stores().filter { $0.contains(host.folder.appendingPathComponent("voter").path) }, [], "a halted store stays halted")
        try await wait("desk-b to take over", seconds: 40) { self.kernelOfB()?.coordinatorId == self.other }
        let took = Date().timeIntervalSince(lost)
        print("VOTERS: a new coordinator after \(Int(took * 1000)) ms")
        XCTAssertLessThan(took, 30)
        XCTAssertEqual(reasons(kernelOfB()), ["before"], "nothing acknowledged is lost")
        XCTAssertEqual(kernelOfB()?.coordinatorEpoch, 2)
        try await assertUninterrupted("b", "runs-there", folder, "on the device that took over")
        XCTAssertNil(kernelOfB()?.voterPlan.flatMap { $0.nodes.count == 3 ? nil : "not three" })

        // Back again: it can't write under its old epoch, and joins the new one.
        host.voting.resume()
        ClusterSettings.refresh()
        device.server.start(port: device.port, token: device.token, servesLAN: false)
        // Refused, or it has stepped down by now and has no records to write to. Either way "late" is written nowhere.
        do {
            let written = try host.withKernel { k in try k.setHold(scope: "cluster", source: "person", reason: "late", until: nil); return true }
            XCTAssertNil(written, "it wrote under its old epoch")
            print("VOTERS: the old main device had stepped down before its late change")
        } catch { print("VOTERS: the old main device's late change was refused: \(error)") }
        try await wait("this device to step down", seconds: 40) { !self.host.hasCluster && ClusterSettings.membership?.coordinatorId == self.other && ClusterSettings.member.online }
        XCTAssertTrue(SplitSnapshot.all(host, now: ClusterSettings.now()).isEmpty, "with voters nothing is changed alone")
        XCTAssertEqual(reasons(kernelOfB()), ["before"], "the late change reached nobody")
        try await wait("three voters under desk-b", seconds: 60) { ((try? PrivateFile.read(ClusterVoting.Status.self, from: self.clusterOfB.appendingPathComponent("voter/status.json"))) ?? nil)?.isWhole == true }
        XCTAssertThrowsError(try hold("later"), "nor once it has stepped down")

        // Now desk-b loses power, while a turn runs here.
        let mine = try newTab("runs-here")
        Self.shared!.limit(2, on: "a")
        mine.submit("Do the six steps inside for runs-here")
        try await wait("two steps here") { self.steps(mine.workdir ?? "") == 2 }
        Self.shared!.kill()
        let killed = Date()
        Self.shared!.limit(4, on: "a")
        try await wait("this device to take over", seconds: 40) { self.host.withKernel { $0.coordinatorId } == me && self.host.voting.leads }
        print("VOTERS: this device took over \(Int(Date().timeIntervalSince(killed) * 1000)) ms after the kill")
        XCTAssertLessThan(Date().timeIntervalSince(killed), 30)
        try await assertUninterrupted("a", "runs-here", mine.workdir ?? "", "on the device that took over from a killed one")
        XCTAssertEqual(reasons(host.openKernel()), ["before"])
        try hold("two of three")
        XCTAssertEqual(host.withKernel { $0.coordinatorEpoch }, 3)

        try Self.shared!.start()
        try await wait("desk-b to vote again", seconds: 90) { ClusterRelay.shared.isOnline(self.other) && self.host.voting.status?.isWhole == true }

        XCTAssertNil(refusal(other), "control: with three voters one may restart")

        // Without the witness everything goes on, and says so; no second voter may restart (item 3).
        witness.terminate()
        witness.waitUntilExit()
        try await wait("the degraded status", seconds: 40) { self.host.voting.status?.isWhole == false }
        try hold("without the witness")
        XCTAssertEqual(host.voting.status?.leads, true)
        XCTAssertTrue(host.voting.status!.line.hasPrefix("degraded, 2 of 3 voters · missing witness"), host.voting.status!.line)
        XCTAssertFalse(host.voting.isReady("witness"))
        XCTAssertTrue(host.voting.isReady(other))
        XCTAssertEqual(refusal(other), "Restarting it now would leave 1 of 3 voters, and 2 are needed")

        // The witness is gone for good: the owner replaces it by another one.
        witnessName = "witness-2"
        try await joinWitness()
        let k = try XCTUnwrap(host.openKernel()), ids = try ClusterCLI.wantedVoters(k, ["add", "witness-2", "--replace", "witness"])
        XCTAssertEqual(Set(ids), [me, other, "witness-2"])
        try host.withKernel { k in try ClusterCLI.setVoters(k, ids, me: me, sign: self.host.sign) }
        let began = Date()
        try await wait("the new witness to vote", seconds: 90) { self.host.voting.status.map { $0.isWhole && Set($0.voters) == Set(ids) } == true }
        print("VOTERS: a lost witness was replaced after \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        XCTAssertNil(refusal(other))
        XCTAssertEqual(host.withKernel { $0.coordinatorEpoch }, 3, "it stayed the coordinator all along")
        try hold("with the new witness")

        // Fewer than three: this device keeps the records alone again, and no store is left.
        try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["remove", "witness-2"]), me: me, sign: self.host.sign) }
        try await wait("one device's records", seconds: 60) { self.host.withKernel { !$0.isReplicated && $0.voterPlan == nil } == true }
        XCTAssertEqual(reasons(host.openKernel()), ["before", "two of three", "without the witness", "with the new witness"])
        // Each device ends its store's process first and removes the folder after it.
        try await wait("the stores to go", seconds: 30) {
            self.stores().isEmpty && [self.host.folder, self.clusterOfB].allSatisfy { !FileManager.default.fileExists(atPath: $0.appendingPathComponent("voter").path) }
        }
        assertNoStore("voters off")
        try hold("alone again")

        // Three once more, and the witness is stolen: removing it from the cluster ends its vote, though it still answers.
        try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["add", self.other, "witness-2"]), me: me, sign: self.host.sign) }
        try await wait("three voters again", seconds: 90) { self.host.voting.status?.isWhole == true }
        try host.withKernel { k in
            let d = try XCTUnwrap(k.device("witness-2")), text = try ClusterText.removal(deviceId: d.id, publicKey: d.publicKey, epoch: k.epoch, signerId: me, lost: true)
            try k.remove(d.id, signerId: me, signature: self.host.sign(text), lost: true, now: ClusterSettings.now())
        }
        XCTAssertTrue(witness.isRunning, "control: nobody stopped it")
        try await wait("its vote to end", seconds: 60) { self.host.withKernel { !$0.isReplicated && $0.voterPlan == nil } == true && self.stores().isEmpty }
        try hold("without the stolen one")
    }

    /// What an upgrade says about restarting this device now, from what the coordinator really knows.
    private func refusal(_ id: String) -> String? {
        let build = UpgradeBuild(id: "example", date: "", digest: "", platform: "macos"), now = ClusterSettings.now()
        return host.withKernel { k in ClusterUpgrade.quorumRefusal(id, UpgradeKeeper.shared.facts(k, ClusterUpgrade(id: "u", build: build, now: now), now: now)) } ?? nil
    }
}
