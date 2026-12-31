import CantripCluster
import XCTest
@testable import Cantrip

/// Settings in a cluster on the macOS host (design sections 10.2-10.5 and 19): scopes, the
/// one-tap approval from this Mac and from a paired phone with every refusal, signed settings,
/// the migration, `?device=`, and what a member applies and refuses.
@MainActor
final class ClusterSettingsXCTests: XCTestCase {
    var c: TestCluster!

    override func setUp() async throws { c = TestCluster(); try c.configure() }
    override func tearDown() async throws { c.tearDown() }

    func refused(_ status: Int, _ message: String = "", file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("not refused", file: file, line: line)
        } catch let e as SettingsManifestError {
            XCTAssertEqual(e.status, status, e.message, file: file, line: line)
            if !message.isEmpty { XCTAssertTrue(e.message.contains(message), e.message, file: file, line: line) }
        } catch { XCTFail("\(error)", file: file, line: line) }
    }

    // MARK: Scopes

    func testEveryManifestKeyHasExactlyOneScope() throws {
        var seen: [String: ClusterSettingScope] = [:]
        for (scope, keys) in ClusterSettingScope.table {
            for key in keys { XCTAssertNil(seen.updateValue(scope, forKey: key), "\(key) has two scopes") }
        }
        for local in [true, false] {
            for page in SettingsManifest.pages(.shared, local: local) {
                for field in page.sections.flatMap(\.fields) { XCTAssertNotNil(ClusterSettingScope.of(field.key), "\(field.key) has no scope") }
            }
        }
        for key in SettingsManifest.values(.shared).keys { XCTAssertNotNil(ClusterSettingScope.of(key), key) }
        // Both lists of settings that can make code run agree.
        for key in ClusterSettingScope.keys(.clusterSigned) { XCTAssertTrue(ClusterKernel.isSignedSetting(key), key) }
        for key in ClusterSettingScope.keys(.cluster, .device, .deviceSeeded) { XCTAssertFalse(ClusterKernel.isSignedSetting(key), key) }
        XCTAssertNil(ClusterSettingScope.of("clusterName"), "control: a key nobody scoped is noticed")
    }

    func testAClusterTurnsMacsIntoDevicesWithScopes() async throws {
        let member = try await c.join()
        _ = member
        let manifest = SettingsManifest.manifest(local: false)
        let pages = manifest["pages"] as! [[String: Any]]
        XCTAssertEqual(pages[0]["id"] as? String, "macs")
        XCTAssertEqual(pages[0]["title"] as? String, "Devices")
        let ids = (pages[0]["sections"] as! [[String: Any]]).map { $0["id"] as! String }
        XCTAssertEqual(Array(ids.prefix(4)), ["cluster", "adoption", "member.desk-a", "member.desk-b"])
        XCTAssertEqual((pages[0]["sections"] as! [[String: Any]])[1]["scopeLabel"] as? String, "All devices", "adding a device isn't this Mac's own setting")
        let fields = c.fields()
        XCTAssertEqual(fields["backend"]?["scope"] as? String, "cluster")
        XCTAssertEqual(fields["buildQueueEnabled"]?["scope"] as? String, "device")
        XCTAssertEqual(fields["shareCalendar"]?["scope"] as? String, "pinned")
        XCTAssertEqual(fields["allowActions"]?["readOnlyReason"] as? String, "Approve on a paired device.")
        XCTAssertEqual((c.fields(local: true)["allowActions"]?["signed"] as? [String: Any])?["byHost"] as? Bool, true)
        for (key, field) in fields where !key.hasPrefix("cluster.") { XCTAssertNotNil(field["scope"], key) }
        XCTAssertEqual(fields["cluster.desk-b.signin.claude"]?["value"] as? String, "Signed in · takes sessions")
        XCTAssertNotNil(fields["cluster.settings.desk-b"], "the member's own settings open from its page")
    }

    /// Design 19.7: in a cluster what belongs to a service is on its page, once, for every client and on every device.
    func testServiceSettingsAreOnTheirServicesPage() async throws {
        let keys = ["openAIEndpointEnabled": "service.model-api", "openAIEndpointPort": "service.model-api", "openAIEndpointModel": "service.model-api", "watchInternetRouteEnabled": "service.watch-route"]
        func places(_ key: String) -> [String] {
            (SettingsManifest.manifest(local: false)["pages"] as! [[String: Any]]).flatMap { page in
                (page["sections"] as! [[String: Any]]).filter { ($0["fields"] as! [[String: Any]]).contains { $0["key"] as? String == key } }.map { "\(page["id"]!)/\($0["id"]!)" }
            }
        }
        for key in keys.keys { XCTAssertEqual(places(key).filter { $0.contains("service.") }, [], "control: one device has no service page") }
        _ = try await c.join()
        for (key, page) in keys {
            XCTAssertEqual(places(key), ["macs/\(page)"])
            XCTAssertEqual(c.fields()[key]?["scope"] as? String, "cluster")
        }
        let section = try XCTUnwrap((SettingsManifest.manifest(local: false)["pages"] as! [[String: Any]])[0]["sections"] as? [[String: Any]]).first { $0["id"] as? String == "service.model-api" }
        XCTAssertEqual(section?["link"] as? Bool, true, "it opens as a page of its own, as a device does")
        XCTAssertEqual(section?["summary"] as? String, "Off")
        // Changed from a client, it changes for the cluster.
        _ = try await c.post(["revision": SettingsManifest.revision(), "changes": ["watchInternetRouteEnabled": false]])
        XCTAssertEqual(places("watchInternetRouteEnabled"), ["macs/service.watch-route"])
    }

    // MARK: Phone approval and its refusals

    func testPhoneApprovesAJoinWithOneSignature() async throws {
        let first = try await c.request("desk-b")
        let phone = try await c.enroll()
        XCTAssertEqual(c.asked.count, 1, "trusting the phone asked for Touch ID once")
        let field = try XCTUnwrap(c.fields()[first.action])
        XCTAssertEqual(field["readOnly"] as? Bool, true, "a client that can't sign sees why")
        let signed = field["signed"] as! [String: Any]
        XCTAssertEqual(signed["needsCode"] as? Bool, true)
        let reply = try await c.post(["action": first.action, "approval": try TestCluster.approval(signed, by: phone, code: first.code)])
        XCTAssertEqual((reply["result"] as? [String: Any])?["message"] as? String, "desk-b joined.")
        XCTAssertEqual(c.asked.count, 1, "the Mac asked nothing more")
        let state = try await first.member.agent.pollJoin()
        XCTAssertEqual(state, "admitted")
        await first.member.agent.beat()
        // The same tap signed the configuration.
        XCTAssertEqual(first.member.values["allowActions"], ClusterSettings.current("allowActions", .shared))
        XCTAssertFalse(first.member.bundles.policy.current().rules.isEmpty)
        XCTAssertTrue(first.member.agent.membership!.steps.values.flatMap { $0 }.allSatisfy { !$0.contains("refused") })
    }

    func testPhoneApprovalRefusals() async throws {
        let r = try await c.request("desk-b")
        let phone = try await c.enroll(), stranger = TestCluster.Phone()
        let signed = c.fields()[r.action]!["signed"] as! [String: Any]
        func post(_ approval: [String: Any]?) async throws {
            var body: [String: Any] = ["action": r.action]
            body["approval"] = approval
            _ = try await c.post(body)
        }
        await refused(403, "Approve on a paired device") { try await post(nil) }
        await refused(403, "Wrong code") { try await post(try TestCluster.approval(signed, by: phone, code: r.code == "000000" ? "111111" : "000000")) }
        await refused(403, "not from a current owner") { try await post(try TestCluster.approval(signed, by: stranger, code: r.code)) }
        var forged = try TestCluster.approval(signed, by: stranger, code: r.code)
        forged["signerId"] = phone.id
        await refused(403, "does not verify") { try await post(forged) }
        // Signed for more than the device asked for.
        await refused(403) { try await post(try TestCluster.approval(signed, by: phone, code: r.code, roles: ["coordinator", "runner"])) }
        var other = signed
        other["publicKey"] = ClusterCrypto.generateDeviceKey().publicKey
        await refused(403) { try await post(try TestCluster.approval(other, by: phone, code: r.code)) }
        XCTAssertEqual(c.host.withKernel { $0.devices().count }, 1, "nothing joined")
        // The accepted twin, then its replay.
        let good = try TestCluster.approval(signed, by: phone, code: r.code)
        try await post(good)
        XCTAssertEqual(c.host.withKernel { $0.devices().count }, 2)
        await refused(410) { try await post(good) }
        // A revoked phone can approve nothing.
        let second = try await c.request("desk-c")
        let next = c.fields()[second.action]!["signed"] as! [String: Any]
        _ = try await c.post(["action": "cluster.revoke.\(phone.id)"], local: true)
        await refused(403, "not from a current owner") {
            _ = try await c.post(["action": second.action, "approval": try TestCluster.approval(next, by: phone, code: second.code)])
        }
    }

    func testOnlyThisMacTrustsAPhoneAndOnlyAfterConfirming() async throws {
        _ = try await c.request()
        let phone = TestCluster.Phone()
        _ = try await c.post(["action": "cluster.enroll", "approver": ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey]])
        await refused(403) { _ = try await c.post(["action": "cluster.trust.\(phone.id)"]) }
        c.confirms = false
        await refused(403, "Not confirmed") { _ = try await c.post(["action": "cluster.trust.\(phone.id)"], local: true) }
        XCTAssertEqual(c.host.withKernel { $0.approvers().count }, 0)
        c.confirms = true
        _ = try await c.post(["action": "cluster.trust.\(phone.id)"], local: true)
        XCTAssertEqual(c.host.withKernel { $0.approvers().count }, 1)
    }

    func testPhoneRemovesADeviceAndItsKeyStopsWorking() async throws {
        let member = try await c.join()
        // Approvers can be added while the cluster runs.
        let phone = try await c.enroll()
        let signed = c.fields()["cluster.remove.desk-b"]!["signed"] as! [String: Any]
        await refused(403) { _ = try await c.post(["action": "cluster.remove.desk-b"]) }
        _ = try await c.post(["action": "cluster.remove.desk-b", "approval": try TestCluster.approval(signed, by: phone)])
        let outcome = await member.agent.beat()
        XCTAssertEqual(outcome, .removed)
        XCTAssertNil(member.agent.membership)
        XCTAssertFalse(FileManager.default.fileExists(atPath: member.folder.appendingPathComponent("cluster/device-key.json").path), "its key is erased")
    }

    /// A heartbeat's reply that was on its way as the device left used to save the membership again.
    func testADeviceThatLeftStaysOutWhenALateReplyArrives() async throws {
        let ways: [(name: String, leave: ((TestCluster.Member) -> Void)?)] = [
            ("desk-b", { $0.agent.erase() }), // `leave` in the app, or a removal
            ("desk-c", { try? FileManager.default.removeItem(at: $0.agent.membershipFile) }), // `cantrip cluster leave`: another process
            ("desk-d", nil), // The accepted twin.
        ]
        for (name, leave) in ways {
            let member = try await c.join(name)
            let flipped = !AppSettings.shared.smartTierRoutingEnabled
            _ = try await c.post(["revision": SettingsManifest.revision(), "changes": ["smartTierRoutingEnabled": flipped]])
            ClusterSettings.settle()
            _ = try c.host.withKernel { try $0.queueCommand(name, body: #"{"changes":{"buildQueueSlots":3}}"#, now: Int64(Date().timeIntervalSince1970 * 1000)) }
            member.tamper = { _ in member.tamper = nil; leave?(member) }
            let outcome = await member.agent.beat()
            let stayed = leave == nil
            XCTAssertEqual(outcome, stayed ? .ok : .notMember, name)
            XCTAssertEqual(member.agent.membership != nil, stayed, name)
            XCTAssertEqual(FileManager.default.fileExists(atPath: member.agent.membershipFile.path), stayed, "\(name): the file")
            XCTAssertEqual(member.agent.online, stayed, name)
            XCTAssertEqual(member.values["smartTierRoutingEnabled"], "b:\(stayed ? flipped : !flipped)", "\(name): the setting that came with it")
            XCTAssertEqual(member.commands.count, stayed ? 1 : 0, "\(name): the command that came with it")
        }
    }

    /// The old cluster's "you were removed" says nothing about the one joined since.
    func testALateRemovalDoesntEraseTheNextMembership() async throws {
        let member = try await c.join()
        _ = try await c.post(["action": "cluster.remove.desk-b"], local: true)
        var next = try XCTUnwrap(member.agent.membership)
        next.clusterId = "another-cluster"
        member.tamper = { _ in
            member.agent.erase()
            try? PrivateFile.write(next, to: member.agent.membershipFile)
            member.agent.reload()
        }
        let late = await member.agent.beat()
        XCTAssertEqual(late, .notMember)
        XCTAssertEqual(member.agent.membership?.clusterId, "another-cluster")
        member.tamper = nil
        let current = await member.agent.beat()
        XCTAssertEqual(current, .removed, "the accepted twin: a removal from the cluster it is in")
        XCTAssertNil(member.agent.membership)
    }

    /// Signing after the key was erased would make a new one.
    func testADeviceThatLeavesBeforeItsHeartbeatIsSentSendsNothing() async throws {
        let member = try await c.join(), probe = member.agent.local!.probe
        var sent = 0
        member.tamper = { _ in sent += 1 }
        member.agent.probeSoon()
        member.agent.local?.probe = { member.agent.erase(); return await probe() }
        let outcome = await member.agent.beat()
        XCTAssertEqual(outcome, .notMember)
        XCTAssertEqual(sent, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: member.folder.appendingPathComponent("cluster/device-key.json").path), "no new key")
    }

    // MARK: Signed settings

    func testAPermissionChangeNeedsAnApprovalForExactlyThatValue() async throws {
        AppSettings.shared.allowActions = false
        let member = try await c.join()
        let phone = try await c.enroll()
        let signed = c.fields()["allowActions"]!["signed"] as! [String: Any]
        func change(_ approval: [String: Any]?, revision: String? = nil) async throws {
            var body: [String: Any] = ["revision": revision ?? SettingsManifest.revision(), "changes": ["allowActions": true]]
            if let approval { body["approvals"] = ["allowActions": approval] }
            _ = try await c.post(body)
        }
        await refused(403) { try await change(nil) }
        await refused(403) { try await change(try TestCluster.approval(signed, by: phone, value: "b:false")) }
        await refused(403) { try await change(try TestCluster.approval(signed, by: TestCluster.Phone(), value: "b:true")) }
        await refused(409) { try await change(try TestCluster.approval(signed, by: phone, value: "b:true"), revision: "old") }
        XCTAssertFalse(AppSettings.shared.allowActions, "nothing was saved")
        try await change(try TestCluster.approval(signed, by: phone, value: "b:true"))
        XCTAssertTrue(AppSettings.shared.allowActions)
        await member.agent.beat()
        XCTAssertEqual(member.values["allowActions"], "b:true")
        // Around Settings: refused in the CLI, put back anywhere else.
        XCTAssertNotNil(ClusterSettings.configRefusal(["allowActions"]))
        XCTAssertNil(ClusterSettings.configRefusal(["buildQueueSlots"]))
        AppSettings.shared.allowActions = false
        ClusterSettings.settle()
        XCTAssertTrue(AppSettings.shared.allowActions)
    }

    func testAnOrdinaryClusterSettingReachesMembersAndAStaleRevisionGets409() async throws {
        let member = try await c.join()
        let before = SettingsManifest.revision()
        let flipped = !AppSettings.shared.smartTierRoutingEnabled
        _ = try await c.post(["revision": before, "changes": ["smartTierRoutingEnabled": flipped]])
        ClusterSettings.settle()
        await member.agent.beat()
        XCTAssertEqual(member.values["smartTierRoutingEnabled"], "b:\(flipped)")
        await refused(409) { _ = try await c.post(["revision": before, "changes": ["smartTierRoutingEnabled": !flipped]]) }
        XCTAssertNotNil(member.values["copilotIdleReleaseMinutes"], "device settings start from the first device's")
        XCTAssertNotNil(member.values["modelTiers"])
        XCTAssertNotNil(member.values["limitFallbackEntries"])
        XCTAssertNil(member.values["memoryPath"], "pinned settings never leave")
        XCTAssertNil(member.values["claudePath"], "device settings never leave")
        XCTAssertNil(member.values["localAPIKey"])
    }

    /// Every member checks signatures itself: a coordinator that lies changes nothing.
    func testMembersRefuseUnsignedForgedAndReplayedSettings() async throws {
        AppSettings.shared.allowActions = false
        let member = try await c.join()
        XCTAssertEqual(member.values["allowActions"], "b:false")
        let revision = member.agent.membership!.settingsRevision
        func deliver(_ row: [String: Any], approvers: [[String: Any]]? = nil) async {
            member.tamper = { body in
                body["settings"] = [row]
                body["settingsRevision"] = revision
                if let approvers { body["approvers"] = approvers }
            }
            await member.agent.beat()
            member.tamper = nil
        }
        let phone = TestCluster.Phone()
        func row(_ revision: Int, signer: String?, _ sign: ((String) -> String)?) -> [String: Any] {
            let text = try! ClusterText.setting(key: "allowActions", value: "b:true", revision: revision, signerId: signer ?? "")
            return ["key": "allowActions", "value": "b:true", "revision": revision, "signerId": signer ?? NSNull(), "signature": sign?(text) ?? NSNull()]
        }
        let own = try c.host.deviceKey()
        await deliver(row(revision + 5, signer: nil, nil))
        XCTAssertEqual(member.values["allowActions"], "b:false", "unsigned")
        await deliver(row(revision + 5, signer: "desk-a") { ClusterCrypto.sign($0, secretKey: ClusterCrypto.generateDeviceKey().secretKey) })
        XCTAssertEqual(member.values["allowActions"], "b:false", "forged")
        let selfMade: [String: Any] = ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey, "nonce": "n", "signerId": "desk-a", "signature": phone.sign("x")]
        await deliver(row(revision + 5, signer: phone.id, phone.sign), approvers: [selfMade])
        XCTAssertEqual(member.values["allowActions"], "b:false", "a phone nobody enrolled")
        await deliver(row(0, signer: "desk-a") { ClusterCrypto.sign($0, secretKey: own.secretKey) })
        XCTAssertEqual(member.values["allowActions"], "b:false", "an old signed value")
        XCTAssertTrue(member.agent.membership!.steps["allowActions"]!.first!.contains("refused"))
        await deliver(row(revision + 5, signer: "desk-a") { ClusterCrypto.sign($0, secretKey: own.secretKey) })
        XCTAssertEqual(member.values["allowActions"], "b:true", "the accepted twin")
    }

    // MARK: Measured runs

    /// What a benchmark's script asks on its own device, before and after a run.
    func testAMeasuredRunIsRepeatedAfterATakeoverAndNoneStartsOnTheMainDevice() async throws {
        let alone = ClusterHost(kernelPath: c.dir.appendingPathComponent("alone/kernel.sqlite").path, keyStore: .file(c.dir.appendingPathComponent("alone/device-key.json")), deviceName: { "alone" })
        XCTAssertEqual(ClusterCLI.measure(alone, nil, since: nil).1, 0, "one device by itself measures as always")
        XCTAssertEqual(ClusterCLI.measure(alone, nil, since: "none").1, 0)
        let member = try await c.join(), before = try XCTUnwrap(member.agent.membership)
        let (token, code) = ClusterCLI.measure(member.host, before, since: nil)
        XCTAssertEqual(code, 0, "a member measures")
        XCTAssertEqual(ClusterCLI.measure(member.host, before, since: token).1, 0, "nothing happened meanwhile")
        XCTAssertEqual(ClusterCLI.measure(c.host, nil, since: nil).1, 3, "none starts on the main device")
        XCTAssertEqual(ClusterCLI.measure(c.host, nil, since: token).1, 0, "the same main device all along, whoever asks")
        var after = before
        after.coordinatorEpoch = (before.coordinatorEpoch ?? 1) + 2 // It was the main device for a while, and is a member again.
        XCTAssertEqual(ClusterCLI.measure(member.host, after, since: token).1, 4, "back to the same one is still a change")
        XCTAssertEqual(ClusterCLI.measure(c.host, nil, since: "none").1, 4)
    }

    // MARK: Migration

    func testMigrationKeepsOffloadOffAndCredentialsHome() async throws {
        let original = try Data(contentsOf: ClusterSettings.bundles.mcpFile)
        let member = try await c.join()
        XCTAssertEqual(c.asked.count, 1, "one tap")
        let workers = c.host.withKernel { $0.attachedWorkers() }!
        XCTAssertEqual(workers.map { ($0["gateOffload"] as! [String: Any])["enabled"] as? Bool }, [false, false], "off stays off")
        XCTAssertEqual((workers[0]["gateOffload"] as! [String: Any])["protectedProcesses"] as? [String], ["bench"])
        XCTAssertEqual(try Data(contentsOf: ClusterSettings.bundles.mcpFile), original, "the original file is untouched")

        XCTAssertEqual(member.servers.map(\.name), ["keyed", "notes", "remote", "script"], "called through this device; private ones and those with a credential in their line stay out")
        for server in member.servers {
            var name = MCPServer(name: server.name, source: "cluster")
            name.servedByHead = true
            name.tools = server.name == "remote" ? ["search"] : nil
            XCTAssertEqual(server, name, "no command, address, variable or credential of it is there")
        }
        XCTAssertEqual(Set(ClusterSettings.bundles.servers().withheld.keys), ["homelab", "personal", "leaky", "inline"])
        XCTAssertFalse(ClusterSettings.bundles.bodies().values.contains { $0.contains("canary") })
        let needed = member.agent.membership!.steps[ClusterBundles.mcpKey]!
        for name in ["keyed", "remote", "script"] { XCTAssertFalse(needed.contains { $0.contains(name) }, "\(name) needs no sign-in or file there") }
        let secret = c.host.withKernel { $0.secretList() }!.first!
        XCTAssertEqual(secret.name, "mcp.tickets.TICKETS_API_KEY")
        XCTAssertEqual(secret.recipients, ["desk-a"], "scoped to the first device only")
        XCTAssertTrue(member.agent.membership!.steps[ClusterBundles.mcpKey]!.contains { $0.contains("tickets needs its credential") })

        let policy = member.bundles.policy.current()
        XCTAssertEqual(policy.rules, AgentPolicyRule.starter)
        XCTAssertTrue(policy.privateTerms.isEmpty && policy.privacyGate.ownerNames.isEmpty)
        XCTAssertEqual(try String(contentsOf: member.bundles.skills.skillFolder("greeting").appendingPathComponent("scripts/hi.sh"), encoding: .utf8), "#!/bin/sh\necho hello\n")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: member.bundles.skills.skillFolder("greeting").appendingPathComponent("scripts/hi.sh").path))

        // No credential or private name in any cluster file, on either device.
        for root in [c.host.folder, member.host.folder] {
            for name in try FileManager.default.contentsOfDirectory(atPath: root.path) {
                let data = try Data(contentsOf: root.appendingPathComponent(name))
                for canary in ["canary-4f1d9c2b7a", "canary-inline-88", "private-term", "Pat Example"] {
                    XCTAssertNil(data.range(of: Data(canary.utf8)), "\(canary) in \(name)")
                }
            }
        }
        XCTAssertNotNil(original.range(of: Data("canary-4f1d9c2b7a".utf8)), "control: the scan finds it where it is")
    }

    func testAChangedPolicyWaitsForAnApproval() async throws {
        let member = try await c.join()
        XCTAssertNil(c.fields()["cluster.share"])
        let store = ClusterSettings.bundles.policy
        try store.update { $0.rules[0].reason = "Changed" }
        ClusterSettings.forgetBundles()
        let field = try XCTUnwrap(c.fields(local: true)["cluster.share"])
        XCTAssertTrue((field["help"] as! String).contains("Agent policy"))
        await member.agent.beat()
        XCTAssertNotEqual(member.bundles.policy.current().rules[0].reason, "Changed", "not without an approval")
        await refused(403) { _ = try await c.post(["action": "cluster.share"]) }
        _ = try await c.post(["action": "cluster.share"], local: true)
        await member.agent.beat()
        XCTAssertEqual(member.bundles.policy.current().rules[0].reason, "Changed")
        XCTAssertNil(c.fields()["cluster.share"])
    }

    func testAMemberNeverReplacesItsOwnServersOrWritesOutsideASkill() throws {
        let member = TestCluster.Member("desk-z", in: c.dir, coordinator: c.host)
        try FileManager.default.createDirectory(at: member.folder, withIntermediateDirectories: true)
        member.servers = [MCPServer(name: "notes", command: "mine")]
        var managed = ClusterBundles.Managed()
        _ = try member.bundles.apply(ClusterBundles.mcpKey, body: #"{"notes":{"command":"example-notes","args":[]}}"#, managed: &managed)
        XCTAssertEqual(member.servers, [MCPServer(name: "notes", command: "mine")])
        XCTAssertTrue(managed.servers.isEmpty)
        // A Windows PC's policy uses another rule format: this Mac keeps its own and says so.
        let own = member.bundles.policy.current()
        XCTAssertThrowsError(try member.bundles.apply(ClusterBundles.policyKey, body: #"{"enabled":true,"platform":"windows","rules":[]}"#, managed: &managed))
        XCTAssertEqual(member.bundles.policy.current(), own)
        for path in ["../evil", "/etc/evil", "a/../../evil", ".git/hooks/x", "a//b"] {
            let body = ClusterBundles.text(["bad": ["SKILL.md": ["text": "x"], path: ["text": "x"]]])
            XCTAssertThrowsError(try member.bundles.apply(ClusterBundles.skillsKey, body: body, managed: &managed), path)
        }
        XCTAssertTrue(managed.skills.isEmpty)
    }

    // MARK: ?device=

    func testAnotherDevicesSettingsAreReadAndChangedThroughItsHeartbeat() async throws {
        let member = try await c.join()
        let manifest = try ClusterSettings.manifest(device: "desk-b")
        XCTAssertEqual(manifest["mac"] as? String, "desk-b")
        XCTAssertNotNil(TestCluster.fields(manifest)["buildQueueSlots"])
        XCTAssertTrue(ClusterSettings.isThisDevice("desk-a"))
        await refused(404) { _ = try ClusterSettings.manifest(device: "nobody") }
        await refused(409) { _ = try await ClusterSettings.handle(device: "desk-b", ["revision": "old", "changes": ["buildQueueSlots": 3]]) }
        async let reply = ClusterSettings.handle(device: "desk-b", ["revision": "r1", "changes": ["buildQueueSlots": 3]])
        for _ in 0..<50 where member.commands.isEmpty {
            await member.agent.beat()
            await Task.yield()
        }
        _ = try await reply
        XCTAssertEqual((member.commands.first?["changes"] as? [String: Any])?["buildQueueSlots"] as? Int, 3)
        // It never answers: nothing is kept for later.
        ClusterSettings.commandSeconds = 0.05
        await refused(504, "nothing changed") { _ = try await ClusterSettings.handle(device: "desk-b", ["revision": "r1", "changes": ["buildQueueSlots": 4]]) }
        await member.agent.beat()
        XCTAssertEqual(member.commands.count, 1)
    }

    func testWhatAMemberLetsAnotherDeviceChange() async throws {
        let s = AppSettings.shared
        let own = ClusterSettings.ownSettings(s)
        let fields = TestCluster.fields(own.manifest)
        XCTAssertNil(fields["backend"], "cluster settings aren't a device's own")
        XCTAssertNil(fields["showPairingCode"])
        XCTAssertEqual(fields["memoryPath"]?["type"] as? String, "info")
        XCTAssertTrue(["On", "Off"].contains(fields["memoryPath"]?["value"] as? String ?? ""), "pinned: on or off only")
        for key in ["remoteControlEnabled", "claudePath", "makeOpenAIEndpointKey", "localAPIKey"] where fields[key] != nil {
            XCTAssertEqual(fields[key]?["readOnly"] as? Bool, true, key)
            let reply = await ClusterSettings.runCommand(["changes": [key: "x"], "revision": own.revision], s)
            XCTAssertNotNil(reply["error"], key)
        }
        for key in ["allowActions", "shareCalendar", "memoryPath", "rotatePairingToken"] {
            let reply = await ClusterSettings.runCommand(["changes": [key: true], "revision": own.revision], s)
            XCTAssertNotNil(reply["error"], key)
        }
        let before = s.buildQueueSlots
        defer { s.buildQueueSlots = before }
        let stale = await ClusterSettings.runCommand(["changes": ["buildQueueSlots": 1], "revision": "old"], s)
        XCTAssertEqual(stale["status"] as? Int, 409)
        let wanted = before == 1 ? 2 : 1
        // The same values under another status line are accepted; other values aren't.
        let values = own.revision.split(separator: "-")[0]
        let ok = await ClusterSettings.runCommand(["changes": ["buildQueueSlots": wanted], "revision": "\(values)-moved"], s)
        XCTAssertNil(ok["error"])
        XCTAssertEqual(s.buildQueueSlots, wanted)
        let old = await ClusterSettings.runCommand(["changes": ["buildQueueSlots": before], "revision": own.revision], s)
        XCTAssertEqual(old["status"] as? Int, 409, "the values changed")
    }

    func testChecksASignInOnEitherDevice() async throws {
        let member = try await c.join()
        _ = try await c.post(["action": "cluster.verify.desk-a.claude"])
        XCTAssertEqual(c.verified, ["claude"])
        async let reply = c.post(["action": "cluster.verify.desk-b.copilot"])
        for _ in 0..<50 where member.commands.isEmpty {
            await member.agent.beat()
            await Task.yield()
        }
        _ = try await reply
        XCTAssertEqual(member.commands.first?["verify"] as? String, "copilot")
    }

    func testOnlyEncryptedOrLocalAddresses() {
        XCTAssertEqual(try ClusterMember.address("desk-a.example.ts.net/"), "https://desk-a.example.ts.net")
        XCTAssertNoThrow(try ClusterMember.address("http://127.0.0.1:8765"))
        for bad in ["http://desk-a.example", "http://192.0.2.2:8765", "ftp://x", "https://user:pass@x", ""] { XCTAssertThrowsError(try ClusterMember.address(bad), bad) }
    }
}
