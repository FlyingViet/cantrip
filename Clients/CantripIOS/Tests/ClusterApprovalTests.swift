import CryptoKit
import Foundation
import SwiftUI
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

    /// Each service is a page of its own under Services, saying where it can run, with its buttons live.
    func testServicesAreListedUnderTheirOwnHeadingWithTheirPages() throws {
        let cases = try XCTUnwrap(try fixture("devices-page.json")["cases"] as? [[String: Any]])
        let sections = try XCTUnwrap(cases.compactMap { $0["sections"] as? [[String: Any]] }.first { $0.contains { ($0["id"] as? String)?.hasPrefix("service.") == true } })
        let json: [String: Any] = ["version": 1, "revision": "r", "mac": "Desk", "pages": [["id": "macs", "title": "Devices", "sections": sections]]]
        let manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: JSONSerialization.data(withJSONObject: json)).forApprover(nil, available: true)
        let drawn = try XCTUnwrap(SettingsProjection.project(manifest)[.devices]).primary
        let lists = SettingsProjectedManifestBody<EmptyView>.groups(drawn).filter(\.links)
        XCTAssertEqual(lists.map { $0.sections.first?.linkGroupTitle }, ["Members", "Services", nil])
        XCTAssertEqual(lists[1].sections.map(\.section.title), ["Builds", "Board", "Media", "Private", "Signs", "New"])
        let builds = try XCTUnwrap(drawn.first { $0.wireSectionID == "service.builds" }).section
        XCTAssertEqual(manifest.field("cluster.service.builds.runsOn")?.value, .string("Any device"))
        XCTAssertEqual(manifest.field("cluster.service.signs.status")?.value, .string("No eligible host: Desk B has no signing"))
        let buttons = builds.fields.filter { $0.type == .action }
        XCTAssertEqual(buttons.map(\.label), ["Move to Desk A", "Restart", "Stop"])
        XCTAssertFalse(buttons.contains(where: \.isReadOnly))
    }

    /// An upgrade says where each device is, with Pause, Resume and Stop live; only an owner's device may start one.
    func testAnUpgradeHasLiveControlsAndAStartForOwnersOnly() throws {
        let cases = try XCTUnwrap(try fixture("devices-page.json")["cases"] as? [[String: Any]])
        var live: Set<String> = [], said: Set<String> = [], locked = 0
        for sections in cases.compactMap({ $0["sections"] as? [[String: Any]] }) where sections.contains(where: { $0["id"] as? String == "upgrade" }) {
            let json: [String: Any] = ["version": 1, "revision": "r", "mac": "Desk", "pages": [["id": "macs", "title": "Devices", "sections": sections]]]
            let manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: JSONSerialization.data(withJSONObject: json)).forApprover(nil, available: true)
            let drawn = try XCTUnwrap(SettingsProjection.project(manifest)[.devices]).primary
            for field in try XCTUnwrap(drawn.first { $0.wireSectionID == "upgrade" }).section.fields {
                if field.type == .action, field.signed == nil, !field.isReadOnly { live.insert(field.label) }
                if field.type == .action, field.signed != nil, field.isReadOnly { locked += 1 }
                if case .string(let text)? = field.value { said.insert(text) }
            }
        }
        XCTAssertEqual(live, ["Pause Upgrade", "Resume Upgrade", "Stop Upgrade"])
        XCTAssertGreaterThan(locked, 0)
        XCTAssertTrue(said.contains("Skipped while it is held · measuring"), "\(said)")
    }

    /// The standby is chosen in the main device's own window: no phone may think that it can sign that.
    func testTheStandbyIsChosenOnTheMainDeviceOnly() throws {
        let cases = try XCTUnwrap(try fixture("devices-page.json")["cases"] as? [[String: Any]])
        var local = 0, remote = 0
        for sections in cases.compactMap({ $0["sections"] as? [[String: Any]] }) {
            let json: [String: Any] = ["version": 1, "revision": "r", "mac": "Desk", "cluster": ["name": "Home", "device": "desk-a", "coordinator": "desk-a", "coordinatorName": "Desk A"],
                                       "pages": [["id": "macs", "title": "Devices", "sections": sections]]]
            var manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: JSONSerialization.data(withJSONObject: json))
            manifest.pages[0].sections[0].fields.append(try JSONDecoder().decode(CantripSettingsManifest.Field.self, from: Data(#"{"key": "cluster.approver.me", "type": "info", "label": "Phone"}"#.utf8)))
            for field in manifest.forApprover("me", available: true).fields where field.key.hasPrefix("cluster.standby") {
                if field.signed?.byHost == true { local += 1; XCTAssertFalse(field.isReadOnly) } else { remote += 1; XCTAssertTrue(field.isReadOnly, "\(field)") }
            }
        }
        XCTAssertGreaterThan(local, 0)
        XCTAssertGreaterThan(remote, 0)
        let words = ClusterApprovalCopy(ClusterSigned(kind: "takeOver", name: "Desk A", host: "Desk B"), label: "", value: nil)
        XCTAssertEqual([words.title, words.action], ["Let Desk B take over from Desk A?", "Take Over"])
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

    /// A phone's proof and the code sealed for it, byte for byte as both hosts make them.
    func testTheProofAndTheSealedCodeMatchTheHosts() throws {
        let f = try fixture("app-attest.json"), i = try XCTUnwrap(f["input"] as? [String: String]), s = try XCTUnwrap(f["sealed"] as? [String: Any])
        let challenge = ClusterPhoneProof.Challenge(nonce: i["nonce"]!, host: i["host"]!), codeText = try XCTUnwrap(f["codeText"] as? String)
        XCTAssertEqual(try ClusterPhoneProof.enrollText(challenge, ClusterApprover(id: i["id"]!, name: i["name"]!, publicKey: i["key"]!)), f["enrollText"] as? String)
        XCTAssertEqual(try ClusterPhoneProof.codeText(challenge, name: i["name"]!, key: i["key"]!), codeText)
        XCTAssertEqual(try ClusterPhoneProof.cardText(challenge, card(), signerId: i["id"]!), f["cardText"] as? String)
        let host = Curve25519.Signing.PrivateKey(), hostKey = host.publicKey.rawRepresentation.base64EncodedString()
        let key = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: s["phonePrivate"] as! String)!)
        let signature = try host.signature(for: Data((f["answerText"] as! String).utf8)).base64EncodedString()
        func sealed(_ expires: Int64 = 1_800_000_000_000) -> ClusterSealedCode { ClusterSealedCode(key: s["key"] as! String, box: s["box"] as! String, signature: signature, expiresAt: expires) }
        let code = try sealed().open(text: codeText, with: key, host: hostKey)
        XCTAssertEqual(code.code, s["code"] as? String)
        XCTAssertThrowsError(try sealed(1_800_000_000_001).open(text: codeText, with: key, host: hostKey), "a changed expiry")
        XCTAssertThrowsError(try sealed().open(text: codeText + " ", with: key, host: hostKey), "another request")
        XCTAssertThrowsError(try sealed().open(text: codeText, with: key, host: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()), "another device")
        XCTAssertThrowsError(try sealed().open(text: codeText, with: P256.KeyAgreement.PrivateKey(), host: hostKey), "another phone")

        // Filled in only for that device, only while it counts, and never printed.
        defer { ClusterAdoptionCode.keep(nil) }
        ClusterAdoptionCode.keep(code)
        XCTAssertEqual(ClusterAdoptionCode.current(for: hostKey, now: .distantPast), code.code)
        XCTAssertNil(ClusterAdoptionCode.current(for: "another", now: .distantPast))
        var dumped = ""
        dump(code, to: &dumped)
        XCTAssertFalse("\(code) \(String(reflecting: code)) \(dumped)".contains(code.code))
        XCTAssertNil(ClusterAdoptionCode.current(for: hostKey, now: code.expires))
        XCTAssertNil(ClusterAdoptionCode.current(for: hostKey, now: .distantPast), "gone once it ran out")
    }

    #if os(iOS)
    /// The Adopt sheet uses a code this phone was given without showing it: the screen may be recorded or mirrored.
    func testAFilledInCodeIsNotShownOnTheAdoptSheet() throws {
        var json = Self.join
        json["adopt"] = true
        let field = try JSONDecoder().decode(CantripSettingsManifest.Field.self, from: Data(#"{"key": "cluster.adopt.r1", "type": "action", "label": "Adopt nas…"}"#.utf8))
        let pending = CantripSettingsStore.PendingApproval(field: field, signed: try signed(json))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func fields() -> [String] {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: ClusterApprovalSheet(store: CantripSettingsStore(), pending: pending))
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            for _ in 0..<10 {
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            func inside(_ view: UIView) -> [String] { ((view as? UITextField).map { [$0.text ?? ""] } ?? []) + view.subviews.flatMap(inside) }
            return inside(window)
        }
        defer { ClusterAdoptionCode.keep(nil) }
        XCTAssertEqual(fields(), [""], "control: without one there's a field to type it in")
        ClusterAdoptionCode.keep(ClusterAdoptionCode(code: "135790", expires: .distantFuture, device: "KEY"))
        XCTAssertEqual(fields(), [])
    }
    #endif

    func testTheCodeIsAskedForOnlyWhereThePhoneCanProveItself() throws {
        let json = #"{"version": 1, "revision": "r", "mac": "Desk", "pages": [{"id": "macs", "title": "Macs", "sections": [{"id": "adoption", "title": "Add a device", "fields": [{"key": "cluster.adoptable.code", "type": "action", "label": "Get This Device Adopted…", "readOnly": true, "readOnlyReason": "x", "signed": {"kind": "code", "host": "Desk"}}, {"key": "other", "type": "action", "label": "y", "readOnly": true}]}]}]}"#
        let manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.forPhone(proves: false), manifest)
        let phone = manifest.forPhone(proves: true).forApprover(nil, available: true)
        XCTAssertEqual(phone.field("cluster.adoptable.code")?.isReadOnly, false)
        XCTAssertEqual(phone.field("other")?.isReadOnly, true, "control: nothing else opens")
        XCTAssertFalse(ClusterPhoneProof().isAvailable(), "a simulator or a Mac can't")
    }

    private func card(state: String = "pending") throws -> CantripRemoteActionCard {
        try JSONDecoder().decode(CantripRemoteActionCard.self, from: JSONSerialization.data(withJSONObject: [
            "id": "00000000-0000-4000-8000-0000000000C1", "kind": "gates_trust", "symbol": "s", "verbTitle": "v", "title": "t", "headline": "h", "targetSummary": "x",
            "previewLines": ["Line é"], "revision": 2, "payloadDigest": "abab", "state": state, "isHighRisk": true, "riskLabel": "r", "requiresConfirm": true,
            "statusLine": "s", "expiresAt": 1, "updatedAt": 1, "actions": ["approve"], "confirmation": "Waiting", "confirming": true] as [String: Any]))
    }

    #if targetEnvironment(simulator)
    /// An action card is signed for one revision, after Face ID and never without it.
    func testACardIsSignedOnlyAfterFaceID() async throws {
        let challenge = ClusterPhoneProof.Challenge(nonce: "n", host: "h"), box = Box(), card = try card()
        XCTAssertEqual(card.confirmation, "Waiting")
        let me = try key(box).create(name: "Phone")
        var asked: [String] = []
        let signed = try await key(box) { asked.append($0) }.sign(reason: "Approve: h") { try ClusterPhoneProof.cardText(challenge, card, signerId: $0) }
        XCTAssertEqual(asked, ["Approve: h"])
        XCTAssertEqual(signed.id, me.id)
        XCTAssertTrue(signed.text.contains("revision=2\ndigest=abab\nshown="))
        let publicKey = try P256.Signing.PublicKey(x963Representation: XCTUnwrap(Data(base64Encoded: me.publicKey)))
        XCTAssertTrue(publicKey.isValidSignature(try .init(rawRepresentation: XCTUnwrap(Data(base64Encoded: signed.signature))), for: Data(signed.text.utf8)))
        do {
            _ = try await key(box) { _ in throw CancellationError() }.sign(reason: "x") { $0 }
            XCTFail("signed without Face ID")
        } catch is CancellationError {}
    }

    func testAnotherMacsChallengeIsNotSigned() throws {
        let suite = "pin-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pin = ClusterHostPin(defaults: defaults)
        try pin.check("key-b", for: "b")
        try pin.check("key-b", for: "b")
        XCTAssertThrowsError(try pin.check("key-a", for: "b")) { XCTAssertTrue($0.localizedDescription.contains("nothing was signed")) }
        try pin.check("key-a", for: "a")
        pin.forget("b")
        try pin.check("key-c", for: "b")
    }

    /// Face ID comes before Apple is asked, and without it nothing is.
    func testSettingUpSignsWhatItAttests() async throws {
        let challenge = ClusterPhoneProof.Challenge(nonce: "n", host: "h")
        var steps: [String] = []
        let key = key { _ in steps.append("Face ID") }
        var proof = ClusterPhoneProof()
        proof.certify = { hash in steps.append("Apple"); return ("id", hash) }
        let (me, text) = try await key.enroll(name: "Phone", reason: "x") { try ClusterPhoneProof.enrollText(challenge, $0) }
        let attested = try await proof.attest(text, challenge)
        XCTAssertEqual(steps, ["Face ID", "Apple"])
        XCTAssertEqual(attested, .init(nonce: "n", keyId: "id", object: Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()))
        let publicKey = try P256.Signing.PublicKey(x963Representation: XCTUnwrap(Data(base64Encoded: me.publicKey)))
        XCTAssertTrue(publicKey.isValidSignature(try .init(rawRepresentation: XCTUnwrap(Data(base64Encoded: me.signature ?? ""))), for: Data(text.utf8)))
        XCTAssertTrue(text.contains(me.publicKey))
        do {
            _ = try await self.key { _ in throw CancellationError() }.enroll(name: "Phone", reason: "x") { try ClusterPhoneProof.enrollText(challenge, $0) }
            XCTFail("signed without Face ID")
        } catch is CancellationError {}
    }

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
        XCTAssertTrue(adopt.codeHelp.contains("or in Cantrip on your iPhone"))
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
        XCTAssertEqual(try object(.code(name: "Phone", key: "k", proof: .init(nonce: "n", keyId: "i", object: "o"))),
                       ["action": "cluster.adoptable.code", "name": "Phone", "key": "k", "attestation": ["nonce": "n", "keyId": "i", "object": "o"]])
        XCTAssertEqual(try CantripRemoteAPI.settingsPath(nil), "/api/v1/settings")
        XCTAssertEqual(try CantripRemoteAPI.settingsPath("desk b"), "/api/v1/settings?device=desk%20b")
    }
}
