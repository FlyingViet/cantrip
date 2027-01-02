import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// Phase 3 item 8, on two devices: the standby takes over from a main device that is cut off, then hands back after a kill.
@MainActor
final class ClusterStandbyTwoDevicesXCTests: TwoDevicesTestCase {
    private var host: ClusterHost { .shared }

    private func repository(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent("a/projects/\(name)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "remember \(name)\n".write(to: url.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { _ = try ClusterWorkspace.git(url.path, arguments) }
        return url
    }

    /// What `cantrip cluster standby desk-b` does after the owner confirmed it.
    private func makeStandby(_ id: String) throws {
        let key = try host.deviceKey()
        try host.withKernel { k in
            var g = try k.grantFor(id, roles: Array(Set(k.device(id)!.roles + [.coordinator])).sorted(), signerId: k.coordinatorId!)
            g.signature = ClusterCrypto.sign(try ClusterText.roleGrant(g, clusterId: k.clusterId!), secretKey: key.secretKey)
            try k.grantRoles(g)
            try k.setStandby(id)
        }
        ClusterSettings.refresh()
    }

    private var theirs: URL {
        let base = there.appendingPathComponent("Library/Application Support/Cantrip/cluster")
        if FileManager.default.fileExists(atPath: base.path) { return base }
        let all = FileManager.default.enumerator(at: there, includingPropertiesForKeys: nil)
        while let url = all?.nextObject() as? URL { if url.lastPathComponent == "cluster", FileManager.default.fileExists(atPath: url.appendingPathComponent("device-key.json").path) { return url } }
        return base
    }
    private func read(_ name: String) -> ClusterKernel? {
        let file = theirs.appendingPathComponent(name).path
        return ClusterKernel.exists(file) ? try? ClusterKernel(path: file) : nil
    }

    /// The alerts a device has sent: whom to, and what the app recognises them by.
    private func alerts(_ device: String) -> [(to: String, mark: String, body: String)] {
        ((try? String(contentsOf: dir.appendingPathComponent("\(device)/alerts.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line in
            guard let cut = line.firstIndex(of: " "), let json = try? JSONSerialization.jsonObject(with: Data(line[cut...].utf8)) as? [String: Any],
                  let mark = (json["cantrip"] as? [String: String])?["fingerprint"] else { return nil }
            return (String(line[..<cut]), mark, ((json["aps"] as? [String: Any])?["alert"] as? [String: String])?["body"] ?? "")
        }
    }

    /// A phone pairs with this device and turns its alerts on.
    private func phoneWithAlerts(_ address: String, mark: String) async throws {
        let app = ClientApp()
        func post(_ path: String, _ body: [String: Any], bearer: String) async throws -> [String: Any] {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port)/api/v1/\(path)")!, timeoutInterval: 20)
            (r.httpMethod, r.httpBody) = ("POST", try JSONSerialization.data(withJSONObject: body))
            r.setValue("Bearer \(bearer)", forHTTPHeaderField: "authorization")
            let (data, response) = try await URLSession.shared.data(for: r)
            XCTAssertEqual((response as! HTTPURLResponse).statusCode, 200, "\(path): \(String(decoding: data, as: UTF8.self))")
            return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        }
        _ = try await post("clients", try app.enrolment(try await post("clients/challenge", [:], bearer: "")), bearer: device.token)
        let session = try await post("clients/session", try app.session(try await post("clients/challenge", [:], bearer: "")), bearer: "")
        let said = try await post("notifications", ["installationID": UUID().uuidString, "serverID": UUID().uuidString, "deviceToken": address, "environment": "production",
                                                    "topic": RemotePushTopic.cantripAgent, "inputNeeded": true, "mark": mark], bearer: try XCTUnwrap(session["pass"] as? String))
        XCTAssertEqual(said["configured"] as? Bool, true)
    }

    func testTheStandbyTakesOverAndTheOldOneStepsDownWithItsOwnChangesKept() async throws {
        let me = me
        let file = RemotePushConfiguration.file, pem = file.deletingLastPathComponent().appendingPathComponent("key.p8")
        XCTAssertTrue(file.path.contains("cantrip-xctest-home-"), "never this Mac's own key")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try P256.Signing.PrivateKey().pemRepresentation.write(to: pem, atomically: true, encoding: .utf8)
        try JSONSerialization.data(withJSONObject: ["keyID": "TESTKEY123", "teamID": "TESTTEAM12", "privateKeyPath": pem.path]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let phone = String(repeating: "ab", count: 32), mark = "0123456789abcdef"
        try await phoneWithAlerts(phone, mark: mark)
        XCTAssertFalse(host.withKernel { $0.isLogging }!, "no standby, nothing recorded")
        XCTAssertNil(read("standby.sqlite"))
        let tab = try device.tab(in: try repository("standby")), secret = try device.tab(in: try repository("private")), priv = try device.tab(in: try repository("truly-private"))
        TabPin.pin(secret.id, "It used Mail, which stays on this device.")
        priv.isPrivate = true
        tab.submit("What do the notes say?")
        try await wait("the turn") { !tab.isStreaming && tab.messages.count >= 2 }
        try await wait("its alert", seconds: 10) { self.alerts("a").contains { $0.to == phone && $0.mark == mark } }

        // The probe that says where desk-b is, then the copy.
        try host.withKernel { try $0.requestProbe(self.other) }
        try await wait("its address") { self.host.withKernel { $0.device(self.other).flatMap(Succession.address) } ?? nil != nil }
        try makeStandby(other)
        XCTAssertEqual(host.withKernel { $0.envelope(ClusterClientKeys.pushSecret)?.sealed.keys.sorted() }, [me, other].sorted(), "Apple's key, for the two that can coordinate")
        try FileManager.default.removeItem(at: file) // From here on only the cluster has it.
        await ClusterSettings.probeSelf()
        try await wait("the tab's copy there") { TabShips.manifest(self.host).keys.contains(tab.id.uuidString) && FileManager.default.fileExists(atPath: self.theirs.appendingPathComponent("standby/\(tab.id.uuidString)/ship.json").path) }
        try await wait("the pinned tab's placement recorded") { TabShips.loadPin(secret.id, host: self.host) != nil }
        XCTAssertNil(TabShips.load(secret.id, host: host), "what read private data never ships a copy")
        XCTAssertFalse(FileManager.default.fileExists(atPath: theirs.appendingPathComponent("standby/\(secret.id.uuidString)/ship.json").path), "pinned tab never ships a copy to standby")
        XCTAssertFalse(FileManager.default.fileExists(atPath: theirs.appendingPathComponent("standby/\(secret.id.uuidString)/tab").path), "pinned tab transcript never leaves")
        XCTAssertNil(TabShips.manifest(host)[priv.id.uuidString], "truly private tab never enters manifest")
        _ = try host.withKernel { try $0.setHold(scope: "cluster", source: "person", reason: "before the split", until: nil) }
        let began = Date()
        // Both as they are now: other changes, a probe's say, may follow the hold.
        try await wait("every change there", seconds: 5) {
            guard let copy = self.read("standby.sqlite"), copy.holds(now: ClusterSettings.now()).map(\.reason) == ["before the split"] else { return false }
            return try copy.contentDigest() == self.host.withKernel { try $0.contentDigest() }
        }
        print("STANDBY: a change was there after \(Int(Date().timeIntervalSince(began) * 1000)) ms")

        // Cut off, not dead: desk-a goes on alone and doesn't know.
        device.server.stop()
        _ = try host.withKernel { try $0.setHold(scope: "cluster", source: "person", reason: "after the split", until: nil) }
        try JSONSerialization.data(withJSONObject: ["promote": true]).write(to: there.appendingPathComponent("change"), options: .atomic)
        try await wait("the promotion") { self.read("kernel.sqlite")?.coordinatorId == self.other }
        try await wait("the tab going on there", seconds: 60) { self.read("kernel.sqlite")?.session(tab.id.uuidString).deviceId == self.other }
        XCTAssertTrue(device.manager.sessions.contains { $0.id == tab.id })
        XCTAssertTrue(alerts("b").isEmpty, "nothing finished there yet: \(alerts("b"))")
        try JSONSerialization.data(withJSONObject: ["id": tab.id.uuidString, "send": "And now?"]).write(to: there.appendingPathComponent("change"), options: .atomic)
        try await wait("an alert from desk-b", seconds: 30) { self.alerts("b").contains { $0.to == phone && $0.mark == mark && !$0.body.isEmpty } }
        let after = try XCTUnwrap(read("kernel.sqlite"))
        XCTAssertEqual(after.coordinatorEpoch, 2)
        XCTAssertEqual(after.holds(now: ClusterSettings.now()).map(\.reason), ["before the split"])
        XCTAssertTrue(after.knowsSession(secret.id.uuidString), "pinned tab remains recorded in kernel across failover")
        XCTAssertEqual(after.session(secret.id.uuidString).deviceId, me, "pinned tab stays placed on its pinned host")
        XCTAssertFalse(after.knowsSession(priv.id.uuidString), "truly private tab stays out of kernel")

        // Healed. It stops, keeps what it did alone, and is the other one's standby.
        let healed = Date()
        device.server.start(port: device.port, token: device.token, servesLAN: false)
        try await wait("desk-a to step down", seconds: 20) { !self.host.hasCluster && ClusterSettings.membership?.coordinatorId == self.other }
        print("STANDBY: fenced \(Int(Date().timeIntervalSince(healed) * 1000)) ms after the split healed")
        try await wait("its old copy of the tab to go", seconds: 30) { !self.device.manager.sessions.contains { $0.id == tab.id } }
        XCTAssertTrue(device.manager.sessions.contains { $0.id == secret.id }, "a pinned tab stays on its own device")
        XCTAssertTrue(device.manager.sessions.contains { $0.id == priv.id }, "a private tab stays on its own device")
        let saved = SplitSnapshot.all(host, now: ClusterSettings.now())
        XCTAssertEqual(saved.count, 1)
        XCTAssertFalse(try String(contentsOf: SplitSnapshot.folder(host).appendingPathComponent("\(saved[0].id).json"), encoding: .utf8).contains("after the split"), "sealed")
        let items = SplitSnapshot.items(try SplitSnapshot.open(saved[0], host))
        XCTAssertTrue(items.contains { $0.what.contains("after the split") }, "\(items)")
        XCTAssertFalse(items.contains { $0.what.contains("before the split") }, "\(items)")
        XCTAssertEqual(read("kernel.sqlite")?.holds(now: ClusterSettings.now()).map(\.reason), ["before the split"], "nothing was applied by itself")
        try await wait("the copy here", seconds: 30) { ClusterSettings.member.copy.position != nil && ClusterSettings.member.online }

        // Now the other way round, and for real: desk-b loses power.
        try await wait("the tab's copy here", seconds: 60) { FileManager.default.fileExists(atPath: self.host.folder.appendingPathComponent("standby/\(tab.id.uuidString)/ship.json").path) }
        // A turn that runs here meanwhile isn't touched by the loss or the promotion (item 4).
        let mine = try device.tab(in: try repository("runs-here")), file6 = (mine.workdir ?? "") + "/steps.txt"
        func steps() -> [String] { ((try? String(contentsOfFile: file6, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        Self.shared!.limit(2, on: "a")
        defer { Self.shared!.limit(nil, on: "a") }
        mine.submit("Do the six steps inside for runs-here")
        try await wait("two steps here") { steps().count == 2 }
        Self.shared!.kill()
        Self.shared!.limit(4, on: "a")
        let copy = ClusterSettings.member.copy
        var p = try copy.promotion(signerId: me, now: ClusterSettings.now())
        p.signature = try host.sign(ClusterText.promotion(p))
        try copy.promote(p, now: ClusterSettings.now())
        ClusterSettings.member.reload()
        ClusterSettings.refresh()
        XCTAssertEqual(host.withKernel { $0.coordinatorEpoch }, 3)
        try await wait("two more steps, across the promotion") { steps().count == 4 }
        XCTAssertTrue(mine.isStreaming, "still the same turn")
        Self.shared!.limit(nil, on: "a")
        try await wait("the end of that turn") { !mine.isStreaming }
        XCTAssertEqual(steps(), (1...6).map { "step \($0)" }, "each step once")
        XCTAssertEqual(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).filter { "\($0["prompt"] ?? "")\($0["user"] ?? "")".contains("runs-here") }.count, 1, "not started again")
        try await wait("the tab back here", seconds: 60) { self.device.manager.sessions.contains { $0.id == tab.id } }
        XCTAssertTrue(device.manager.sessions.first { $0.id == tab.id }!.messages.contains { $0.text.contains("remember standby") }, "with its conversation")
        let sent = alerts("a").count
        device.manager.sessions.first { $0.id == tab.id }!.submit("Still here?")
        try await wait("an alert from desk-a, with the cluster's key", seconds: 30) { self.alerts("a").dropFirst(sent).contains { $0.to == phone && $0.mark == mark } }
        // Started again it asks first, and is a member before anything runs there.
        try Self.shared!.start()
        try await wait("desk-b to join again", seconds: 60) { ClusterRelay.shared.isOnline(self.other) && self.read("kernel.sqlite") == nil }
        XCTAssertEqual(host.withKernel { $0.session(tab.id.uuidString).deviceId }, me)
        try await wait("desk-b's standby copy", seconds: 30) { try self.read("standby.sqlite")?.contentDigest() == self.host.withKernel { try $0.contentDigest() } }
        // A pair needs no store (item 6): nobody was asked for one, so no folder for one and no program.
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.folder.appendingPathComponent("voter").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: theirs.appendingPathComponent("voter").path))
        XCTAssertFalse(host.voting.votes)

        // Handed over while this device runs. The new main device hung up its long wait, so this one asks at once.
        // A last change begins a new wait, longer than the limit below: without the hang-up it would not end in time.
        StandbyFeed.shared.waitSeconds = 40
        defer { StandbyFeed.shared.waitSeconds = 20 }
        _ = try host.withKernel { try $0.setHold(scope: "cluster", source: "person", reason: "a last change", until: nil) }
        try await wait("the last change there", seconds: 5) { try self.read("standby.sqlite")?.contentDigest() == self.host.withKernel { try $0.contentDigest() } }
        try JSONSerialization.data(withJSONObject: ["promote": true]).write(to: there.appendingPathComponent("change"), options: .atomic)
        try await wait("the live hand-over") { self.read("kernel.sqlite")?.coordinatorId == self.other }
        let handed = Date()
        try await wait("desk-a to step down for it", seconds: 15) { !self.host.hasCluster && ClusterSettings.membership?.coordinatorId == self.other }
        print("STANDBY: stepped down \(Int(Date().timeIntervalSince(handed) * 1000)) ms after a live hand-over")
    }
}
