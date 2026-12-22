import CryptoKit
import Foundation
import XCTest
@testable import Hermes

/// The owner's approvals as this device signs them, against the hosts' own fixtures.
@MainActor
final class ClusterApprovalTests: XCTestCase {
    private func fixture(_ name: String) throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/\(name)"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func signed(_ json: [String: Any]) throws -> ClusterSigned {
        try JSONDecoder().decode(ClusterSigned.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func key(_ box: Box = Box(), authorize: @escaping (String) async throws -> Void = { _ in }) -> ClusterApprovalKey {
        ClusterApprovalKey(read: { box.text }, write: { box.text = $0 }, authorize: authorize)
    }

    final class Box { var text: String? }

    private static let join: [String: Any] = [
        "kind": "join", "requestId": "req-1", "name": "nas", "publicKey": "KEY", "tailnetNode": "", "tier": "linux-member",
        "roles": ["storage", "executor"], "nonce": "n1", "expiresAt": 1_766_300_300_000, "needsCode": true,
        "also": [["key": "bundle:skills", "label": "Skills", "value": "j:{}", "revision": 4]],
    ]

    /// Byte for byte what both hosts sign, so a phone's approval is accepted by either.
    func testTextsMatchTheHosts() throws {
        let parity = try fixture("parity.json")
        let texts = try XCTUnwrap(parity["texts"] as? [String: String])
        var approval = try XCTUnwrap(parity["approval"] as? [String: Any])
        approval["kind"] = "join"
        let signer = try XCTUnwrap(approval["signerId"] as? String), code = try XCTUnwrap(approval["code"] as? String)
        XCTAssertEqual(try signed(approval).text(signerId: signer, code: code), texts["approval"])
        let removal = Dictionary(uniqueKeysWithValues: try XCTUnwrap(texts["removal"]).split(separator: "\n").dropFirst().map {
            let parts = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })
        let remove = try signed(["kind": "remove", "deviceId": removal["device"]!, "publicKey": removal["key"]!, "epoch": Int(removal["epoch"]!)!, "lost": removal["lost"] == "1"])
        XCTAssertEqual(try remove.text(signerId: removal["signer"]!), texts["removal"])
        let page = try fixture("devices-page.json")
        let revoke = try XCTUnwrap(page["revoke"] as? String)
        let id = try XCTUnwrap(revoke.split(separator: "\n").first { $0.hasPrefix("id=") }).dropFirst(3)
        XCTAssertEqual(try signed(["kind": "revoke", "id": String(id), "publicKey": "k", "epoch": 3]).text(signerId: "desk-a"), revoke)
        XCTAssertEqual(try signed(["kind": "setting", "key": "allowActions", "revision": 7]).text(signerId: "p", value: .bool(true)),
                       "cantrip-cluster/setting/v1\nkey=allowActions\nvalue=b:true\nrevision=7\nsigner=p")
    }

    func testValuesThatCouldForgeALineAreNeverSigned() throws {
        for bad in ["a\nroles=coordinator", "a\r\nroles=coordinator", "a\rb"] {
            var join = Self.join
            join["nonce"] = bad
            XCTAssertThrowsError(try signed(join).text(signerId: "p"))
        }
        XCTAssertThrowsError(try signed(["kind": "future"]).text(signerId: "p"), "an unknown kind is never signed")
        XCTAssertThrowsError(try signed(["kind": "join", "requestId": "r"]).text(signerId: "p"), "nor an incomplete one")
    }

    #if targetEnvironment(simulator)
    func testOneCheckSignsTheApprovalAndWhatItCarries() async throws {
        var asked: [String] = []
        let key = key { asked.append($0) }
        let me = try key.create(name: "Phone")
        XCTAssertEqual(key.approver(name: "Phone"), me, "the saved key is used again")
        let join = try signed(Self.join)
        let approval = try await key.approve(join, code: "123456", reason: "Approve nas")
        XCTAssertEqual(asked, ["Approve nas"])
        XCTAssertEqual(approval.signerId, me.id)
        XCTAssertEqual(approval.code, "123456")
        let publicKey = try P256.Signing.PublicKey(x963Representation: XCTUnwrap(Data(base64Encoded: me.publicKey)))
        func valid(_ signature: String?, _ text: String) throws -> Bool {
            publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: XCTUnwrap(Data(base64Encoded: signature ?? ""))), for: Data(text.utf8))
        }
        XCTAssertTrue(try valid(approval.signature, join.text(signerId: me.id, code: "123456")))
        XCTAssertFalse(try valid(approval.signature, join.text(signerId: me.id, code: "123457")), "another code")
        var wider = join
        wider.roles = ["storage", "executor", "coordinator"]
        XCTAssertFalse(try valid(approval.signature, wider.text(signerId: me.id, code: "123456")), "more roles")
        XCTAssertTrue(try valid(approval.also?["bundle:skills"], ClusterSigned.setting(key: "bundle:skills", value: "j:{}", revision: 4, signerId: me.id)))
    }

    func testNothingIsSignedWithoutTheCheckOrAKey() async throws {
        let box = Box()
        _ = try key(box).create(name: "Phone")
        let refusing = key(box) { _ in throw CancellationError() }
        do {
            _ = try await refusing.approve(try signed(Self.join), code: "123456", reason: "x")
            XCTFail("signed without Face ID")
        } catch is CancellationError {}
        do {
            _ = try await key().approve(try signed(Self.join), code: "123456", reason: "x")
            XCTFail("signed without a key")
        } catch let error as ServerConfigurationError { XCTAssertTrue(error.message.contains("Set up this device")) }
    }
    #endif

    // MARK: What the manifest lets this device do

    private func manifest(cluster: Bool = true, extra: String = "", adoption: Bool = false) throws -> CantripSettingsManifest {
        let info = #""cluster": {"name": "Home", "device": "desk-a", "coordinator": "desk-a", "coordinatorName": "Desk"},"#
        let found = #"""
            {"id": "adoption", "title": "Add a device", "fields": [
              {"key": "cluster.adopt.r2", "type": "action", "label": "Adopt nas-2…", "readOnly": true, "readOnlyReason": "Approve on a paired device.",
               "signed": {"kind": "join", "adopt": true, "name": "nas-2", "needsCode": true}},
              {"key": "cluster.enroll", "type": "action", "label": "Use This Device to Approve…", "readOnly": true, "signed": {"kind": "enroll", "host": "Desk"}}]},
            """#
        return try JSONDecoder().decode(CantripSettingsManifest.self, from: Data("""
        {"version": 1, "revision": "r", "mac": "Desk", \(cluster ? info : "") "pages": [
          {"id": "macs", "title": "Devices", "sections": [
            {"id": "joinRequests", "title": "Join requests", "scopeLabel": "All devices", "fields": [
              {"key": "cluster.approve.r1", "type": "action", "label": "Approve nas…", "readOnly": true, "readOnlyReason": "Approve on a paired device.",
               "signed": {"kind": "join", "name": "nas", "needsCode": true}}]},
            \(adoption ? found : "")
            {"id": "member.nas", "title": "nas", "link": true, "summary": "Ready", "scopeLabel": "nas", "fields": [
              {"key": "cluster.settings.nas", "type": "action", "label": "Settings on nas", "device": "nas"}]},
            {"id": "approvers", "title": "Who can approve", "scopeLabel": "All devices", "fields": [
              \(extra)
              {"key": "cluster.enroll", "type": "action", "label": "Use This Device to Approve…", "readOnly": true, "signed": {"kind": "enroll", "host": "Desk"}}]}]},
          {"id": "models", "title": "Models", "sections": [
            {"id": "defaults", "title": "Defaults", "scopeLabel": "All devices", "fields": [
              {"key": "backend", "type": "text", "label": "Backend", "value": "x"},
              {"key": "allowActions", "type": "toggle", "label": "Act without asking", "value": false, "readOnly": true, "signed": {"kind": "setting", "key": "allowActions", "revision": 3}}]}]}]}
        """.utf8))
    }

    func testOnlyAnApprovedDeviceGetsLiveControls() throws {
        let stranger = try manifest().forApprover(nil, available: true)
        XCTAssertEqual(stranger.field("cluster.approve.r1")?.isReadOnly, true)
        let found = try manifest(adoption: true).forApprover(nil, available: true)
        XCTAssertTrue(found.field("cluster.adopt.r2")?.readOnlyReason?.contains("below") == true, "what unlocks it is right there")
        XCTAssertTrue(found.field("cluster.approve.r1")?.readOnlyReason?.contains("Who can approve") == true, "control: it's in another section")
        let hosts = try JSONSerialization.data(withJSONObject: try fixture("devices-page.json"))
        XCTAssertTrue(String(decoding: hosts, as: UTF8.self).contains(#""cluster.enroll""#))
        XCTAssertEqual(try manifest().field("cluster.enroll")?.isReadOnly, true, "the hosts send it locked, for clients without a key")
        XCTAssertEqual(stranger.field("cluster.enroll")?.isReadOnly, false, "setting this device up is live")
        XCTAssertNil(try manifest().forApprover(nil, available: false).field("cluster.enroll"), "no secure key, no offer")
        let waiting = try manifest(extra: #"{"key": "cluster.waiting.me", "type": "info", "label": "Phone"},"#).forApprover("me", available: true)
        XCTAssertEqual(waiting.field("cluster.approve.r1")?.isReadOnly, true)
        XCTAssertNil(waiting.field("cluster.enroll"))
        let approver = #"{"key": "cluster.approver.me", "type": "info", "label": "Phone"},"#
        let mine = try manifest(extra: approver).forApprover("me", available: true)
        XCTAssertEqual(mine.field("cluster.approve.r1")?.isReadOnly, false)
        XCTAssertEqual(mine.field("allowActions")?.isReadOnly, false)
        XCTAssertNil(mine.field("cluster.enroll"))
        XCTAssertEqual(try manifest(extra: approver).forApprover("other", available: true).field("cluster.approve.r1")?.isReadOnly, true, "another phone's approval isn't this one's")
        let single = try manifest(cluster: false)
        XCTAssertEqual(single.forApprover("me", available: true), single, "unchanged without a cluster")
    }

    func testClusterSectionsLandOnDevicesWithTheirOwnLabels() throws {
        let projected = SettingsProjection.project(try manifest())
        let devices = try XCTUnwrap(projected[.devices]).primary
        XCTAssertEqual(devices.map(\.wireSectionID), ["joinRequests", "member.nas", "approvers"])
        XCTAssertEqual(devices.map(\.section.scopeLabel), ["All devices", "nas", "All devices"])
        XCTAssertEqual(devices[1].section.fields.first?.device, "nas")
        XCTAssertEqual(projected[.models]?.primary.first?.section.scopeLabel, "All devices")
        XCTAssertEqual(projected[.privacy]?.primary.first?.section.scopeLabel, "All devices")
    }

    func testAFoundDeviceIsAtTheTopOfThePage() throws {
        func requests(_ key: String) throws -> [String] {
            let json = """
            {"version": 1, "revision": "r", "mac": "desk-a", "pages": [{"id": "macs", "title": "Macs", "sections": [
              {"id": "adoption", "title": "Add a device", "fields": [{"key": "\(key)", "type": "action", "label": "x"}]}]}]}
            """
            let manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: Data(json.utf8))
            return try XCTUnwrap(SettingsProjection.project(manifest)[.devices]).primary.filter(ClusterRequestSections.isRequest).map(\.wireSectionID)
        }
        XCTAssertEqual(try requests("cluster.adopt.r1"), ["adoption"])
        XCTAssertEqual(try requests("cluster.find"), [], "control: nothing found, so it stays further down")
    }

    func testAdoptingSaysWhereTheCodeIs() throws {
        var json = Self.join
        let join = ClusterApprovalCopy(try signed(json), label: "", value: nil)
        json["adopt"] = true
        let adopt = ClusterApprovalCopy(try signed(json), label: "", value: nil)
        XCTAssertEqual([adopt.title, adopt.action, adopt.rows.last?.1], ["Adopt nas?", "Adopt", "Checked by the code"])
        XCTAssertTrue(adopt.codeHelp.contains("Ready to adopt"))
        XCTAssertEqual([join.title, join.action, join.rows.last?.1], ["Let nas join?", "Approve", "Not verified"], "control")
        XCTAssertTrue(join.codeHelp.contains("didn't come over Tailscale"))
        XCTAssertEqual(try signed(json).text(signerId: "p", code: "123456"), try signed(Self.join).text(signerId: "p", code: "123456"), "signed exactly like a join")
    }

    func testRequestsCarryTheApprovalAndStayTheSameWithoutOne() throws {
        func object(_ change: CantripSettingsChange) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: change.body) as? NSDictionary) }
        XCTAssertEqual(try object(.action("restart")), ["action": "restart"])
        XCTAssertEqual(try object(.set(["a": .bool(true)], revision: "r")), ["revision": "r", "changes": ["a": true]])
        XCTAssertEqual(try object(.action("cluster.approve.r1", approval: ClusterApproval(code: "123456"))), ["action": "cluster.approve.r1", "approval": ["code": "123456"]])
        XCTAssertEqual(try object(.enroll(ClusterApprover(id: "client:1", name: "Phone", publicKey: "k"))),
                       ["action": "cluster.enroll", "approver": ["id": "client:1", "name": "Phone", "publicKey": "k"]])
        XCTAssertEqual(try CantripRemoteAPI.settingsPath(nil), "/api/v1/settings")
        XCTAssertEqual(try CantripRemoteAPI.settingsPath("desk b"), "/api/v1/settings?device=desk%20b")
    }
}
