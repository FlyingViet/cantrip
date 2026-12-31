import CantripCluster
import XCTest
@testable import Cantrip

/// The owner's whole sequence from docs/cluster.md in one run, and the way back: a witness joins, three vote, Home is copied,
/// the private tool servers are shared, the main device is lost, Home answers on the other one without anyone's help, the lost
/// one is back as a member and takes Home again when the other loses power, and everything is switched off again.
@MainActor
final class ClusterHomeTakeoverTwoDevicesXCTests: VotersTestCase {
    private static let server = """
    import json, sys
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m: continue
        r = {}
        if m["method"] == "initialize": r = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "homelab", "version": "1"}}
        elif m["method"] == "tools/list": r = {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}
        elif m["method"] == "tools/call": r = {"content": [{"type": "text", "text": "homelab on desk-a"}]}
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": r}) + "\\n"); sys.stdout.flush()
    """
    private var restore: () -> Void = {}
    private var theirs: URL { there.appendingPathComponent("cantrip-xctest-home-b/Library/Application Support/Cantrip/cluster") }
    private var memoryHere: URL { dir.appendingPathComponent("a/memory") }
    private var memoryThere: URL { there.appendingPathComponent("memory") }
    private var tokenThere: String { text(theirs.deletingLastPathComponent().appendingPathComponent("remote-token")).trimmingCharacters(in: .whitespacesAndNewlines) }

    override func setUp() async throws {
        try await super.setUp()
        let script = dir.appendingPathComponent("a/homelab.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
        let all = [MCPServer(name: "homelab", command: "/usr/bin/python3", args: ["-u", script.path])]
        let head = ClusterTools.shared, before = (head.registry, head.secrets, head.processes, ClusterSettings.bundles.registry, AppSettings.shared.cantripHomeEnabled)
        restore = { (head.registry, head.secrets, head.processes, ClusterSettings.bundles.registry, AppSettings.shared.cantripHomeEnabled) = before }
        (head.registry, head.secrets, head.processes) = ({ all }, .memory(), MCPSharedProcesses())
        ClusterSettings.bundles.registry = { all }
        AppSettings.shared.cantripHomeEnabled = true
    }

    override func tearDown() async throws {
        if let run = testRun, run.totalFailureCount > 0, Self.shared != nil {
            print("WITNESS:", witnessLog.suffix(3_000))
            let homes = (try? FileManager.default.contentsOfDirectory(at: there, includingPropertiesForKeys: nil)) ?? [] // Its log's folder has its process's number.
            for home in homes.filter({ $0.lastPathComponent.hasPrefix("cantrip-xctest-home-") }) {
                print("TAKEOVER LOG:", text(home.appendingPathComponent("Library/Logs/Cantrip.log")).split(separator: "\n").filter { $0.contains("home-copy") || $0.contains("cluster-") }.suffix(40).joined(separator: "\n"))
            }
        }
        ClusterTools.shared.letGo(now: .distantFuture)
        restore()
        try await super.tearDown()
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private func kernelThere() -> ClusterKernel? {
        let file = theirs.appendingPathComponent("kernel.sqlite").path
        return ClusterKernel.exists(file) ? try? ClusterKernel(path: file) : nil
    }
    private var copyThere: HomeCopyObjects { HomeCopyObjects(theirs.appendingPathComponent("home-copy")) } // Read anew each time.
    private func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }

    /// Home as an app asks for it, on either device.
    private func home(_ there: Bool, _ words: String? = nil) async throws -> (status: Int, text: String, json: [String: Any]) {
        let id = ChatSession.cantripHomeID.uuidString
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port + (there ? 1 : 0))/api/v1/sessions/\(id)\(words == nil ? "" : "/messages?ack=compact")")!, timeoutInterval: 60)
        r.setValue("Bearer \(there ? tokenThere : device.token)", forHTTPHeaderField: "authorization")
        if let words {
            r.httpMethod = "POST"
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            r.httpBody = try JSONSerialization.data(withJSONObject: ["text": words, "clientMessageID": UUID().uuidString])
        }
        let (data, response) = try await URLSession.shared.data(for: r)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self), (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func askThere(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any]) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port + 1)/api/v1/\(path)")!, timeoutInterval: 60)
        r.httpMethod = method
        r.setValue("Bearer \(tokenThere)", forHTTPHeaderField: "authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "content-type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: r)
        return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }
    /// Why desk-b doesn't take the tab, as an app shows it. It lists itself once it knows the tab.
    private func refusalThere(_ tab: String) async throws -> String? {
        let all = try await askThere("GET", "sessions/\(tab)/placement").json["devices"] as? [[String: Any]] ?? []
        guard let own = all.first(where: { $0["id"] as? String == other }) else { return "not listed" }
        return own["reason"] as? String
    }

    /// What a tab on desk-b gets from the shared server.
    private func homelabFromDeskB() async throws -> String {
        let name = "called-\(UUID().uuidString).json", file = there.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: ["calls": [["server": "homelab", "params": ["name": "echo", "arguments": [:]]]], "answer": name]).write(to: there.appendingPathComponent("change"), options: .atomic)
        try await wait("desk-b's answer", seconds: 90) { FileManager.default.fileExists(atPath: file.path) }
        let all = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], answer = (all?["answers"] as? [[String: Any]])?.first ?? [:]
        return answer["error"] as? String ?? ((answer["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "\(answer)"
    }
    private func shareWithAllDevices() async throws {
        ClusterSettings.forgetBundles()
        _ = TestCluster.fields(SettingsManifest.manifest(local: true))
        _ = try await SettingsManifest.handle(["action": "cluster.share"], local: true)
    }

    func testTheOwnersSequenceATakeoverAndTheWayBack() async throws {
        let me = me, k = try XCTUnwrap(host.openKernel())
        try FileManager.default.createDirectory(at: memoryHere, withIntermediateDirectories: true)
        try "The boat is called Marigold.\n".write(to: memoryHere.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        let first = try await home(false, "Remember the word periwinkle")
        XCTAssertEqual(first.status, 202)
        try await wait("its answer") { !self.device.manager.homeSession.isStreaming && self.device.manager.homeSession.messages.count >= 2 }

        // 1. The witness joins and the owner approves its code. 2. Three vote.
        try await joinWitness()
        print("REHEARSAL 1: the witness joined after its code was approved")
        try host.withKernel { try $0.requestProbe(self.other) }
        try await wait("desk-b's address") { k.device(self.other).flatMap(Succession.address) != nil && k.device(self.other)?.capabilities.contains("voter") == true }
        await ClusterSettings.probeSelf()
        try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["add", self.other, "witness"]), me: me, sign: self.host.sign) }
        ClusterSettings.refresh()
        try await wait("three voters", seconds: 90) { self.host.voting.status?.isWhole == true }
        print("REHEARSAL 2: voters: \(host.voting.status!.line)")

        // 3. Home is copied.
        try host.withKernel { try $0.setHomeCopy(true) }
        ClusterSettings.refresh()
        try await wait("Home's copy on desk-b", seconds: 60) { copyThere.report?.whole == true && FileManager.default.fileExists(atPath: self.memoryThere.appendingPathComponent("MEMORY.md").path) }
        let second = try await home(false, "Remember the word heliotrope")
        XCTAssertEqual(second.json["copied"] as? Bool, true, second.text)
        print("REHEARSAL 3: home-copy on: desk-b has everything; a new message is acknowledged with copied=\(second.json["copied"] ?? "nil")")

        // 4. The private tool servers are shared, then sent with "Share Changes With All Devices".
        try host.withKernel { try $0.setSharedPrivateServers(["homelab"]) }
        try await shareWithAllDevices()
        var answer = ""
        try await wait("homelab on desk-b", seconds: 60) { answer = try await self.homelabFromDeskB(); return answer == "homelab on desk-a" }
        print("REHEARSAL 4: share-tools homelab: a tab on desk-b gets \"\(answer)\"")
        try await wait("Home to be idle") { !self.device.manager.homeSession.isStreaming }

        // A tab of desk-a, and a benchmark that is running on desk-b when it takes over.
        let project = dir.appendingPathComponent("a/projects/waits")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "x\n".write(to: project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { _ = try ClusterWorkspace.git(project.path, arguments) }
        let tab = try device.tab(in: project), waits = tab.id.uuidString, benchmark = there.appendingPathComponent("benchmark")
        tab.submit("What do the notes say?")
        try await wait("the tab's turn") { !tab.isStreaming && tab.messages.count >= 2 }
        try await wait("the tab's copy on desk-b", seconds: 60) { FileManager.default.fileExists(atPath: self.theirs.appendingPathComponent("standby/\(waits)/ship.json").path) }
        XCTAssertEqual(TabMoves.recordedNames(k), ["example-bench"], "the cluster's records name the benchmark")
        try Data().write(to: benchmark)

        // The main device is lost: its network and its vote at once.
        let lost = Date()
        device.server.stop()
        host.voting.halt()
        try await wait("Home on desk-b", seconds: 90) { self.kernelThere().map { $0.coordinatorId == self.other && $0.homeCopyEpoch == $0.coordinatorEpoch } == true }
        try await wait("Home to answer there", seconds: 30) { try await self.home(true).text.contains("heliotrope") }
        let took = Date().timeIntervalSince(lost)
        XCTAssertLessThan(took, 60, "within a minute")
        let shown = try await home(true).text
        XCTAssertTrue(shown.contains("periwinkle") && shown.contains("heliotrope"), shown)
        XCTAssertTrue(text(memoryThere.appendingPathComponent("MEMORY.md")).contains("Marigold"))
        let third = try await home(true, "Remember the word vermilion")
        XCTAssertEqual(third.status, 202, third.text)
        print("REHEARSAL 5: main device lost: Home answers on desk-b after \(Int(took * 1000)) ms with both messages and the memory; a new message there gets \(third.status), copied=\(third.json["copied"] ?? "nil")")
        // Home went on at once. A tab may go on there only after the benchmark, whose name only the cluster's records had.
        try await wait("desk-b to refuse the tab") { try await self.refusalThere(waits) == "A benchmark is running on desk-b." }
        XCTAssertEqual(kernelThere()?.session(waits).deviceId, me, "it stays where it was")
        try FileManager.default.removeItem(at: benchmark)
        try await wait("the end of the benchmark") { try await self.refusalThere(waits) == nil }
        let asked = try await askThere("POST", "sessions/\(waits)/placement", ["deviceID": other])
        XCTAssertLessThan(asked.status, 300, "\(asked.json)")
        try await wait("the tab to go on there after the benchmark", seconds: 60) { self.kernelThere()?.session(waits).deviceId == self.other }
        print("REHEARSAL 5b: Home answered during a benchmark on desk-b; a tab of desk-a was refused there until it ended, then went on")
        answer = try await homelabFromDeskB()
        XCTAssertNotEqual(answer, "homelab on desk-a", "it runs on the lost device")
        print("REHEARSAL 6: homelab while desk-a is gone: \"\(answer)\"")

        // It is back: a member with a copy of its own, and only desk-b takes messages for Home.
        host.voting.resume()
        ClusterSettings.refresh()
        device.server.start(port: device.port, token: device.token, servesLAN: false)
        try await wait("this device as a member", seconds: 60) { !self.host.hasCluster && ClusterSettings.membership?.coordinatorId == self.other && ClusterSettings.member.online && HomeRole.refusal != nil }
        try await wait("three voters under desk-b", seconds: 90) { ((try? PrivateFile.read(ClusterVoting.Status.self, from: self.theirs.appendingPathComponent("voter/status.json"))) ?? nil)?.isWhole == true }
        try await wait("a copy of desk-b's Home here", seconds: 90) {
            let o = HomeCopyObjects(HomeCopyReceiver.folder(self.host))
            return o.meta?.by == self.other && o.report?.whole == true
        }
        let shut = try await home(false, "Is anybody here?")
        XCTAssertEqual(shut.status, 503, shut.text)
        let fourth = try await home(true, "Remember the word saffron")
        XCTAssertEqual(fourth.json["copied"] as? Bool, true, fourth.text)
        print("REHEARSAL 7: desk-a is back as a member; Home there answers \(shut.status), three voters again, copied=\(fourth.json["copied"] ?? "nil")")

        // The role returns the same way: desk-b loses power.
        Self.shared!.kill()
        let killed = Date()
        try await wait("Home here again", seconds: 90) { self.host.voting.leads && self.host.withKernel { $0.coordinatorId == me && $0.homeCopyEpoch == $0.coordinatorEpoch } == true && HomeRole.refusal == nil }
        let back = try await home(false).text
        for word in ["periwinkle", "heliotrope", "vermilion", "saffron"] { XCTAssertTrue(back.contains(word), "\(word): \(back)") }
        XCTAssertLessThan(Date().timeIntervalSince(killed), 60, "within a minute")
        print("REHEARSAL 8: desk-b killed: Home is on desk-a again after \(ms(killed)) ms with all four messages")
        try Self.shared!.start()
        try await wait("desk-b as a member", seconds: 90) { ClusterRelay.shared.isOnline(self.other) && self.kernelThere() == nil && self.host.voting.status?.isWhole == true }
        try await wait("its copy", seconds: 90) { copyThere.meta?.by == me && copyThere.report?.whole == true }

        // The way back: the copy, the shared servers and the votes, in that order.
        try host.withKernel { try $0.setHomeCopy(false) }
        ClusterSettings.refresh()
        try await wait("the copy on desk-b to go", seconds: 60) { !FileManager.default.fileExists(atPath: copyThere.folder.path) && FileManager.default.isWritableFile(atPath: self.memoryThere.appendingPathComponent("MEMORY.md").path) }
        print("REHEARSAL 9: home-copy off: desk-b's copy is gone, its memory folder stays and is writable")
        try host.withKernel { try $0.setSharedPrivateServers([]) }
        try await shareWithAllDevices()
        try await wait("homelab to be taken back", seconds: 60) { try await self.homelabFromDeskB() != "homelab on desk-a" }
        print("REHEARSAL 10: share-tools none: desk-b can't use homelab")
        try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["off"]), me: me, sign: self.host.sign) }
        try await wait("one device's records", seconds: 60) { self.host.withKernel { !$0.isReplicated && $0.voterPlan == nil } == true }
        try await wait("the stores to go", seconds: 30) { [self.host.folder, self.theirs].allSatisfy { !FileManager.default.fileExists(atPath: $0.appendingPathComponent("voter").path) } }
        XCTAssertEqual(host.withKernel { $0.coordinatorId }, me)
        let last = try await home(false, "Remember the word cobalt")
        XCTAssertEqual(last.status, 202)
        XCTAssertNil(last.json["copied"], "nothing is copied, nothing is said about it")
        print("REHEARSAL 11: voters off: one device keeps the records, no store is left, Home takes messages as before")
    }
}
