import CantripCluster
import Foundation
import XCTest
@testable import Cantrip

/// The macOS host's member routes, driven the way `cantrip-member` drives them (signed requests),
/// and the single-device side: no kernel file, the same health body, no extra listener.
final class ClusterHostXCTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-host-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    func makeHost() -> ClusterHost {
        ClusterHost(kernelPath: dir.appendingPathComponent("cluster/kernel.sqlite").path,
                    keyStore: .file(dir.appendingPathComponent("cluster/device-key.json")), deviceName: { "desk-a" })
    }

    func json(_ r: ClusterHost.Reply) -> [String: Any] { r.body }

    func signed(_ host: ClusterHost, _ id: String, _ key: DeviceKeyPair, _ method: String, _ path: String, _ body: String, now: Int64) -> ClusterHost.Reply {
        let nonce = ClusterCrypto.randomNonceText()
        let text = try! ClusterText.requestAuth(deviceId: id, method: method, path: path, timestamp: now, nonce: nonce, bodyHash: ClusterCrypto.hashHex(body))
        return host.handle(method: method, path: path, headers: ["x-cantrip-device": id, "x-cantrip-ts": String(now), "x-cantrip-nonce": nonce,
                                                                 "x-cantrip-signature": ClusterCrypto.sign(text, secretKey: key.secretKey)],
                           body: Data(body.utf8), now: now)
    }

    /// A write that says it was made is in the kernel this device retires when it steps down: none
    /// slips in after the last look at it, on a kernel whose files are gone.
    func testNoWriteIsAcknowledgedOnceTheKernelIsRetired() throws {
        for round in 0..<60 {
            let host = ClusterHost(kernelPath: dir.appendingPathComponent("\(round)/kernel.sqlite").path,
                                   keyStore: .file(dir.appendingPathComponent("\(round)/device-key.json")), deviceName: { "desk-a" })
            let member = ClusterCrypto.generateDeviceKey()
            let join = #"{"deviceId":"nas","name":"nas","publicKey":"\#(member.publicKey)","tier":"linux-member","roles":["executor","storage"],"nonce":"n1","protocol":1}"#
            XCTAssertEqual(host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: Data(join.utf8), now: 1).status, 202)
            final class Written: @unchecked Sendable { let lock = NSLock(); var reasons: Set<String> = [] }
            let written = Written(), started = DispatchSemaphore(value: 0), writers = DispatchGroup()
            for writer in 0..<6 {
                DispatchQueue.global().async(group: writers) {
                    for n in 0... {
                        let reason = "\(writer)-\(n)"
                        guard (try? host.withKernel({ try $0.setHold(scope: "cluster", source: "person", reason: reason, until: nil) })) != nil else { break }
                        written.lock.withLock { _ = written.reasons.insert(reason) }
                        if n == 0 { started.signal() }
                    }
                }
            }
            started.wait()
            let kept = try host.retireKernel { Set($0.holds(now: 2).map(\.reason)) }
            writers.wait()
            XCTAssertEqual(written.reasons.subtracting(kept), [], "round \(round): acknowledged, and in no kernel")
        }
    }

    /// The same for what comes in over the network: a device told that its join request waits finds it in what this device
    /// kept, and this device, a member by then, founds no second cluster for it.
    func testNoJoinIsAcknowledgedOnceTheKernelIsRetired() throws {
        final class Told: @unchecked Sendable { let lock = NSLock(); var ids: Set<String> = [], clock: Int64 = 0 }
        for round in 0..<60 {
            let host = ClusterHost(kernelPath: dir.appendingPathComponent("\(round)/kernel.sqlite").path,
                                   keyStore: .file(dir.appendingPathComponent("\(round)/device-key.json")), deviceName: { "desk-a" })
            _ = try host.foundIfNeeded(now: 1)
            let key = ClusterCrypto.generateDeviceKey().publicKey
            let told = Told(), started = DispatchSemaphore(value: 0), askers = DispatchGroup()
            for asker in 0..<6 {
                DispatchQueue.global().async(group: askers) {
                    for n in 0... {
                        // Far enough apart that there are never too many at once.
                        let now = told.lock.withLock { () -> Int64 in told.clock += 10 * ClusterKernel.joinRequestTTL; return told.clock }
                        let join = #"{"deviceId":"d-\#(asker)-\#(n)","name":"d","publicKey":"\#(key)","tier":"linux-member","roles":["storage"],"nonce":"n","protocol":1}"#
                        let reply = host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: Data(join.utf8), now: now)
                        guard reply.status == 202, let id = reply.body["requestId"] as? String else { break }
                        told.lock.withLock { _ = told.ids.insert(id) }
                        if n == 0 { started.signal() }
                    }
                }
            }
            started.wait()
            let kept = try host.retireKernel { k in
                try PrivateFile.write(ClusterMember.Membership(address: "http://127.0.0.1:1", clusterId: "cluster-1", clusterName: "f", deviceId: "desk-a", coordinatorId: "desk-b",
                                                               coordinatorName: "Desk B", coordinatorKey: "k", roles: ["runner"]), to: host.folder.appendingPathComponent("membership.json"))
                return Set(k.pendingRequests(now: 0).map(\.id))
            }
            askers.wait()
            XCTAssertEqual(told.ids.subtracting(kept), [], "round \(round): acknowledged, and in no kernel")
            XCTAssertFalse(host.hasCluster, "round \(round): a second cluster")
        }
    }

    /// A request that found the kernel just before this device stepped down is refused, not checked against the ended one.
    func testAKernelFoundBeforeTheStepDownIsRefusedAfterIt() throws {
        let host = makeHost(), member = ClusterCrypto.generateDeviceKey(), now: Int64 = 1_000
        let k = try host.foundIfNeeded(now: now), owner = try XCTUnwrap(k.coordinatorId)
        let request = try k.requestJoin(deviceId: "nas", name: "nas", publicKey: member.publicKey, tier: .linuxMember, requestedRoles: [.storage], nonce: "n1", tailnetNode: nil,
                                        proto: ClusterProtocol.version, now: now)
        var approval = k.approvalFor(request, signerId: owner, roles: [.storage], now: now, code: request.code)
        approval.signature = try host.sign(try ClusterText.approval(approval))
        try k.admit(approval, now: now)
        func ask() throws -> DeviceRecord {
            let nonce = ClusterCrypto.randomNonceText(), path = "/cluster/v1/standby"
            let text = try ClusterText.requestAuth(deviceId: "nas", method: "POST", path: path, timestamp: now, nonce: nonce, bodyHash: ClusterCrypto.hashHex(""))
            return try host.authenticate(k, method: "POST", path: path, headers: ["x-cantrip-device": "nas", "x-cantrip-ts": String(now), "x-cantrip-nonce": nonce,
                                                                                  "x-cantrip-signature": ClusterCrypto.sign(text, secretKey: member.secretKey)], body: Data(), now: now)
        }
        XCTAssertEqual(try ask().id, "nas")
        try host.retireKernel { _ in }
        XCTAssertThrowsError(try ask()) { XCTAssertEqual(($0 as? ClusterError)?.code, "no-cluster") }
        XCTAssertThrowsError(try host.retireKernel { _ in }, "it ends once") { XCTAssertEqual(($0 as? ClusterError)?.code, "no-cluster") }
    }

    func testSingleDeviceHasNoKernelAndTheSameHealthBody() throws {
        let host = makeHost()
        XCTAssertEqual(String(decoding: host.healthBody(), as: UTF8.self), #"{"protocol":1,"status":"ok"}"#)
        XCTAssertEqual(host.healthBody(), RemoteControlServer.healthBody)
        XCTAssertEqual(host.handle(method: "GET", path: "/cluster/v1/discovery", headers: [:], body: Data()).body["cluster"] as? Bool, false)
        XCTAssertEqual(host.handle(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data("{}".utf8)).status, 404)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "a single device must not create cluster files")
        XCTAssertNil(host.openKernel())
    }

    func testLinuxMemberJoinsHeartbeatsGetsOnlyItsSecretAndIsRemoved() throws {
        let host = makeHost()
        let now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
        let member = ClusterCrypto.generateDeviceKey()
        let join = #"{"deviceId":"nas","name":"nas","publicKey":"\#(member.publicKey)","tier":"linux-member","roles":["executor","storage"],"nonce":"n1","protocol":1}"#
        let joined = host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: Data(join.utf8), now: now)
        XCTAssertEqual(joined.status, 202)
        let requestId = try XCTUnwrap(joined.body["requestId"] as? String)
        let code = try XCTUnwrap(joined.body["code"] as? String)

        // The one tap: the owner (this Mac's key) signs.
        let k = try XCTUnwrap(host.openKernel())
        let ownerKey = try host.deviceKey()
        let owner = try XCTUnwrap(k.devices().first { $0.owner })
        var approval = k.approvalFor(try XCTUnwrap(k.joinRequest(requestId)), signerId: owner.id, roles: [.executor, .storage], now: now, code: code)
        approval.signature = ClusterCrypto.sign(try ClusterText.approval(approval), secretKey: ownerKey.secretKey)
        try k.admit(approval, now: now)
        XCTAssertEqual(host.handle(method: "GET", path: "/cluster/v1/join/\(requestId)", headers: [:], body: Data(), now: now).body["state"] as? String, "admitted")

        let probe = #"{"probe":{"protocol":1,"capabilities":["linux","arch:amd64","signing","backend:claude"],"signins":{"claude":"verified"},"details":{"arch":"amd64","totalRamGB":32}}}"#
        let beat = signed(host, "nas", member, "POST", "/cluster/v1/heartbeat", probe, now: now)
        XCTAssertEqual(beat.status, 200)
        XCTAssertEqual(k.device("nas")?.capabilities, ["arch:amd64", "linux"])
        XCTAssertEqual(k.device("nas")?.signins, [:])
        let health = try JSONSerialization.jsonObject(with: host.healthBody()) as! [String: Any]
        XCTAssertEqual(health["clusterId"] as? String, k.clusterId)
        XCTAssertEqual(health["memberRevision"] as? Int, k.epoch)

        try k.putSecret("nas-only", value: Array("v".utf8), scope: SecretScope(devices: ["nas"]), writer: (owner.id, ownerKey))
        try k.putSecret("everyone", value: Array("x".utf8), scope: SecretScope(allMembers: true), writer: (owner.id, ownerKey))
        let got = signed(host, "nas", member, "GET", "/cluster/v1/secret/nas-only", "", now: now)
        XCTAssertEqual(got.status, 200)
        let env = try JSONDecoder().decode(SecretEnvelope.self, from: JSONSerialization.data(withJSONObject: got.body["envelope"]!))
        XCTAssertEqual(String(decoding: try ClusterSecrets.open(env, reader: ("nas", member), signerKey: ownerKey.publicKey, seenVersion: 0), as: UTF8.self), "v")
        XCTAssertEqual(signed(host, "nas", member, "GET", "/cluster/v1/secret/everyone", "", now: now).status, 404)

        // Replay and forgery are refused.
        let forged = host.handle(method: "POST", path: "/cluster/v1/heartbeat", headers: ["x-cantrip-device": "nas", "x-cantrip-ts": String(now), "x-cantrip-nonce": "z",
                                                                                         "x-cantrip-signature": ClusterCrypto.sign("x", secretKey: member.secretKey)], body: Data("{}".utf8), now: now)
        XCTAssertEqual(forged.status, 401)

        let text = try ClusterText.removal(deviceId: "nas", publicKey: member.publicKey, epoch: k.epoch, signerId: owner.id, lost: false)
        try k.remove("nas", signerId: owner.id, signature: ClusterCrypto.sign(text, secretKey: ownerKey.secretKey), lost: false, now: now)
        let after = signed(host, "nas", member, "POST", "/cluster/v1/heartbeat", "{}", now: now + 1)
        XCTAssertEqual(after.status, 401)
        XCTAssertEqual(after.body["code"] as? String, "revoked")
    }

    /// A device joined to `host` by its owner's approval, with the key it signs with.
    func admit(_ host: ClusterHost, _ id: String, now: Int64) throws -> DeviceKeyPair {
        let key = ClusterCrypto.generateDeviceKey()
        let join = #"{"deviceId":"\#(id)","name":"\#(id)","publicKey":"\#(key.publicKey)","tier":"member","roles":["executor"],"nonce":"\#(id)","protocol":1}"#
        let asked = host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: Data(join.utf8), now: now)
        let k = try XCTUnwrap(host.openKernel()), ownerKey = try host.deviceKey()
        let request = try XCTUnwrap(k.joinRequest(try XCTUnwrap(asked.body["requestId"] as? String)))
        var approval = k.approvalFor(request, signerId: try XCTUnwrap(k.devices().first { $0.owner }).id, roles: [.executor], now: now, code: try XCTUnwrap(asked.body["code"] as? String))
        approval.signature = ClusterCrypto.sign(try ClusterText.approval(approval), secretKey: ownerKey.secretKey)
        try k.admit(approval, now: now)
        return key
    }

    /// Two real devices: one stops reporting, and comes back.
    func testStatusShowsASilentDeviceWithItsLastReportUntilItReportsAgain() throws {
        let host = makeHost(), t0: Int64 = 1_767_323_045_000 // 2026-01-02 03:04:05 UTC
        let key = try admit(host, "desk-b", now: t0), k = try XCTUnwrap(host.openKernel()), utc = TimeZone(identifier: "UTC")!
        func beat(_ at: Int64) { XCTAssertEqual(signed(host, "desk-b", key, "POST", "/cluster/v1/heartbeat", "{}", now: at).status, 200) }
        func row(_ at: Int64) throws -> [String: Any] {
            try XCTUnwrap((ClusterCLI.statusJSON(k, now: at)["devices"] as? [[String: Any]])?.first { $0["id"] as? String == "desk-b" })
        }
        func line(_ at: Int64) throws -> String { try XCTUnwrap(ClusterCLI.renderStatus(k, now: at, zone: utc).split(separator: "\n").first { $0.hasPrefix("desk-b ") }).description }

        beat(t0)
        XCTAssertEqual(try row(t0 + 2_000)["state"] as? String, "ready")
        let later = t0 + 5 * 60_000, silent = try row(later), text = try line(later)
        XCTAssertEqual(silent["state"] as? String, "not-reporting")
        XCTAssertEqual(silent["reporting"] as? Bool, false)
        XCTAssertEqual(silent["lastReportAt"] as? Int64, t0)
        XCTAssertEqual(silent["lastReport"] as? String, "2026-01-02T03:04:05.000Z")
        XCTAssertTrue(text.contains("not reporting") && text.contains("2026-01-02 03:04 (5 min ago)"), text)
        print("CLUSTER-STATUS silent: \(text) · json state=\(silent["state"]!) lastReport=\(silent["lastReport"]!)")

        beat(later + 1_000)
        let back = try row(later + 2_000), again = try line(later + 2_000)
        XCTAssertEqual(back["state"] as? String, "ready")
        XCTAssertEqual(back["reporting"] as? Bool, true)
        XCTAssertTrue(again.contains("ready") && !again.contains("not reporting"), again)
        print("CLUSTER-STATUS resumed: \(again) · json state=\(back["state"]!)")
    }

    /// The coordinator's own watch over real routes and a real kernel file.
    func testOneAlertPerOutageAndNoneForAnAnnouncedRestart() throws {
        final class Told: @unchecked Sendable { var titles: [String] = [] }
        let host = makeHost(), t0: Int64 = 1_767_323_045_000, told = Told()
        let key = try admit(host, "desk-b", now: t0)
        func watch() -> OutageWatch { let w = OutageWatch(); w.tell = { title, _ in told.titles.append(title) }; return w }
        var w = watch(), now = t0
        func beat() { XCTAssertEqual(signed(host, "desk-b", key, "POST", "/cluster/v1/heartbeat", "{}", now: now).status, 200) }
        func pass(minutes: Double, reporting: Bool) {
            for _ in 0..<Int(minutes * 2) { now += 30_000; if reporting { beat() }; w.tick(host, now: now) }
        }
        pass(minutes: 10, reporting: true)
        XCTAssertEqual(told.titles, [])
        pass(minutes: 60, reporting: false)
        XCTAssertEqual(told.titles, ["desk-b stopped reporting"], "an hour of silence is one alert")
        w = watch() // The coordinator restarts in the middle of the outage.
        pass(minutes: 60, reporting: false)
        XCTAssertEqual(told.titles.count, 1, "its own restart tells nothing again")
        pass(minutes: 10, reporting: true)
        pass(minutes: 10, reporting: false)
        XCTAssertEqual(told.titles.count, 2, "control: the next outage is told")
        print("CLUSTER-ALERT outages: \(told.titles)")

        // A restart Cantrip announces.
        pass(minutes: 10, reporting: true)
        XCTAssertEqual(signed(host, "desk-b", key, "POST", "/cluster/v1/away", #"{"kind":"restart"}"#, now: now).status, 200)
        pass(minutes: 12, reporting: false)
        pass(minutes: 10, reporting: true)
        XCTAssertEqual(told.titles.count, 2, "a planned restart is no outage")
        print("CLUSTER-ALERT after a planned restart of 12 minutes: \(told.titles.count - 2) new")

        // Nobody else can say it, and only the two reasons are known.
        XCTAssertEqual(signed(host, "desk-b", ClusterCrypto.generateDeviceKey(), "POST", "/cluster/v1/away", #"{"kind":"sleep"}"#, now: now).status, 401)
        XCTAssertEqual(signed(host, "desk-b", key, "POST", "/cluster/v1/away", #"{"kind":"holiday"}"#, now: now).status, 400)
        pass(minutes: 10, reporting: false)
        XCTAssertEqual(told.titles.count, 3, "neither refused request silenced the alert")
    }

    /// Anyone who reaches a device can ask it to let them join. A member must not found a second cluster for that: its
    /// kernel would be in the way when this device is to coordinate the first one.
    func testAMemberSendsAJoinToItsCoordinatorAndFoundsNothing() throws {
        let host = makeHost(), file = host.folder.appendingPathComponent("membership.json"), key = ClusterCrypto.generateDeviceKey()
        let join = Data(#"{"deviceId":"desk-c","name":"desk-c","publicKey":"\#(key.publicKey)","tier":"member","roles":["runner"],"nonce":"n","protocol":1}"#.utf8)
        try PrivateFile.write(ClusterMember.Membership(address: "http://127.0.0.1:1", clusterId: "cluster-1", clusterName: "f", deviceId: "desk-a", coordinatorId: "desk-b", coordinatorName: "Desk B",
                                                       coordinatorKey: "k", roles: ["runner"]), to: file)
        let refused = host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: join)
        XCTAssertEqual(refused.status, 409)
        XCTAssertEqual(refused.body["error"] as? String, "This device is in a cluster coordinated by Desk B. Join there.")
        XCTAssertFalse(host.hasCluster)
        // Control: the same request founds one on a device that is in none.
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: join).status, 202)
        XCTAssertTrue(host.hasCluster)
    }

    /// Every standing a device can have when a join arrives, for the gate's differential check
    /// (`Verification/reference/cluster_join.py`).
    func testRecordedJoinAnswers() throws {
        var rows: [[String: Any]] = []
        for standing in ["single", "member", "coordinator"] {
            for tier in ["member", "linux-member"] {
                try? FileManager.default.removeItem(at: dir)
                let host = makeHost()
                func ask(_ id: String) -> ClusterHost.Reply {
                    let key = ClusterCrypto.generateDeviceKey().publicKey
                    let body = #"{"deviceId":"\#(id)","name":"\#(id)","publicKey":"\#(key)","tier":"\#(tier)","roles":["executor"],"nonce":"\#(id)","protocol":1}"#
                    return host.handle(method: "POST", path: "/cluster/v1/join", headers: [:], body: Data(body.utf8))
                }
                if standing == "coordinator" { XCTAssertEqual(ask("desk-c").status, 202) }
                if standing == "member" {
                    try PrivateFile.write(ClusterMember.Membership(address: "http://127.0.0.1:1", clusterId: "cluster-1", clusterName: "f", deviceId: "desk-a", coordinatorId: "desk-b",
                                                                   coordinatorName: "Desk B", coordinatorKey: "k", roles: ["runner"]), to: host.folder.appendingPathComponent("membership.json"))
                }
                let before = host.openKernel()?.clusterId
                let reply = ask("desk-d"), after = host.openKernel()?.clusterId
                rows.append(["event": ["standing": standing, "tier": tier],
                             "result": ["status": reply.status, "namesCoordinator": (reply.body["error"] as? String ?? "").contains("Desk B"),
                                        "founded": after != nil && after != before, "hasCluster": host.hasCluster]])
            }
        }
        XCTAssertEqual(rows.count, 6)
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] else { return }
        let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("cluster_join.json"), options: .atomic)
    }

    func testProtocolTwoBehindIsRefusedWithTheFix() {
        let host = makeHost()
        let key = ClusterCrypto.generateDeviceKey()
        let r = host.handle(method: "POST", path: "/cluster/v1/join", headers: [:],
                            body: Data(#"{"deviceId":"old","name":"old","publicKey":"\#(key.publicKey)","tier":"member","roles":["executor"],"nonce":"n","protocol":3}"#.utf8))
        XCTAssertEqual(r.status, 426)
        XCTAssertTrue((r.body["error"] as? String ?? "").contains("Update Cantrip on the coordinator"))
    }

    func testConsoleApprovalIsRefusedForAgentsAndWithoutATerminal() {
        XCTAssertNil(ClusterCLI.ownerConsoleRefusal(environment: [:], stdinIsTTY: true, stdoutIsTTY: true))
        for marker in ClusterCLI.agentMarkers {
            XCTAssertNotNil(ClusterCLI.ownerConsoleRefusal(environment: [marker: "1"], stdinIsTTY: true, stdoutIsTTY: true), marker)
        }
        XCTAssertNotNil(ClusterCLI.ownerConsoleRefusal(environment: [:], stdinIsTTY: false, stdoutIsTTY: true))
    }

    func testMigrationKeepsGateOffloadExactlyIncludingOff() throws {
        let workers = #"{"version":1,"workers":[{"id":"studio","label":"Studio","transport":"ssh","sshTarget":"studio","os":"macos","arch":"arm64","maxSlots":4,"capabilities":["xcode"],"gateOffload":{"enabled":false,"protectedProcesses":["bench"]}},{"id":"macbook","transport":"ssh","sshTarget":"macbook","os":"macos","arch":"arm64","maxSlots":2,"capabilities":[]},{"id":"winpc","transport":"ssh","sshTarget":"winpc","os":"windows","arch":"x86_64","maxSlots":2,"capabilities":[],"enabled":false,"gateOffload":{"enabled":true,"exclusiveLeases":["x"],"maxProbeSeconds":2}}]}"#
        let plan = ClusterCLI.migrationPlan(Data(workers.utf8))
        let offload = plan.map { ($0["id"] as! String, NSDictionary(dictionary: $0["gateOffload"] as! [String: Any])) }
        XCTAssertEqual(offload.map(\.0), ["studio", "macbook", "winpc"])
        XCTAssertEqual(offload[0].1, ["enabled": false, "protectedProcesses": ["bench"]])
        XCTAssertEqual(offload[1].1, ["enabled": false])
        XCTAssertEqual(offload[2].1, ["enabled": true, "exclusiveLeases": ["x"], "maxProbeSeconds": 2])
        XCTAssertEqual(plan[2]["state"] as? String, "cordoned")
        XCTAssertFalse(String(describing: plan).contains("sshTarget"))
    }
}
