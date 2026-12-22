import CantripCluster
import Network
import XCTest
@testable import Cantrip

/// Local adoption on the macOS host over real sockets on this Mac's own network address (design section
/// 10.2): a fixture device shows its code, the coordinator finds it, and every refusal has a control.
@MainActor
final class ClusterAdoptionHostXCTests: XCTestCase {
    var c: TestCluster!
    var adoption: ClusterAdoptionHost { .shared }
    private var before: (() async -> String?, (Double) async -> [NWEndpoint], () -> [ClusterAdoption.Interface])!

    override func setUp() async throws {
        c = TestCluster()
        try c.configure()
        before = (adoption.address, AdoptionFinder.browse, LocalNetwork.interfaces)
        adoption.reset()
        LocalNetwork.prohibited = [.cellular]
        adoption.address = { "https://desk-a.example.ts.net" }
        try XCTSkipIf(LocalNetwork.system().isEmpty, "this Mac has no Wi-Fi or Ethernet address")
    }

    override func tearDown() async throws {
        (adoption.address, AdoptionFinder.browse, LocalNetwork.interfaces) = before
        LocalNetwork.prohibited = [.loopback, .cellular, .other]
        adoption.reset()
        c.tearDown()
    }

    /// A Mac nobody set up, showing its code.
    struct NewDevice {
        let member: TestCluster.Member
        let screen: AdoptionScreen
        @MainActor var wrongCode: String { screen.code == "000000" ? "111111" : "000000" }
    }

    func newDevice(_ name: String = "desk-b", listening: Bool = true) async throws -> NewDevice {
        let m = TestCluster.Member(name, in: c.dir, coordinator: c.host)
        let screen = AdoptionScreen(host: { m.host }, member: { m.agent })
        if listening {
            try await screen.open()
            c.asked = [] // The owner of the new Mac, not of the main one.
            try await wait { screen.port != nil }
            // Bonjour is one way to an endpoint; the connection itself is what the rules are about.
            let own = try XCTUnwrap(LocalNetwork.system().first { $0.address.count == 4 }?.address.map(String.init).joined(separator: "."))
            let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(own), port: try XCTUnwrap(screen.port))
            AdoptionFinder.browse = { _ in [endpoint] }
        }
        addTeardownBlock { @MainActor in screen.close() }
        return NewDevice(member: m, screen: screen)
    }

    func wait(_ seconds: Double = 15, _ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The field that adopts the device found last.
    func found(local: Bool) async throws -> [String: Any] {
        _ = try await perform("cluster.find", local: local, direct: true)
        return try XCTUnwrap(c.fields(local: local).first { $0.key.hasPrefix("cluster.adopt.") }?.value)
    }

    @discardableResult
    func perform(_ action: String, _ approval: [String: Any]? = nil, local: Bool, direct: Bool = false) async throws -> [String: Any]? {
        try await ClusterSettings.perform(["action": action, "approval": approval ?? [:]], .shared, local: local, direct: direct)
    }

    func refused(_ status: Int, _ words: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("not refused", file: file, line: line)
        } catch let e as SettingsManifestError {
            XCTAssertEqual(e.status, status, e.message, file: file, line: line)
            XCTAssertTrue(e.message.contains(words), e.message, file: file, line: line)
        } catch { XCTFail("\(error)", file: file, line: line) }
    }

    var members: [String] { c.host.withKernel { $0.devices().map(\.id) } ?? [] }

    // MARK: The flow

    /// End to end: found on the local network, adopted with the right code, and a member that beats.
    func testADeviceIsFoundLocallyAdoptedWithTheRightCodeAndListed() async throws {
        let new = try await newDevice()
        XCTAssertFalse(c.host.hasCluster)
        let field = try await found(local: true), signed = field["signed"] as! [String: Any]
        XCTAssertEqual(field["label"] as? String, "Adopt desk-b…")
        XCTAssertEqual(signed["roles"] as? [String], ["executor", "runner", "service", "storage"], "the roles of today's join")
        XCTAssertFalse(c.host.hasCluster, "looking founds nothing")
        let result = try await perform(field["key"] as! String, ["code": new.screen.code], local: true)
        XCTAssertTrue((result?["message"] as? String ?? "").hasSuffix("joined."))
        XCTAssertEqual(c.asked.count, 1, "one Touch ID")
        try await wait { if case .joined = new.screen.state { return true }; return false }
        let m = try XCTUnwrap(new.member.agent.membership)
        XCTAssertEqual(Set(members), ["desk-a", "desk-b"])
        XCTAssertEqual(m.coordinatorKey, try c.host.deviceKey().publicKey)
        let beat = await new.member.agent.beat()
        XCTAssertEqual(beat, .ok)
        XCTAssertNotNil(c.fields()["cluster.\(m.deviceId).state"], "listed on the Devices page")
        XCTAssertEqual(new.screen.code, "")
    }

    /// The Mac's own Bonjour, announced and browsed for real; nothing once the screen is closed.
    func testBonjourFindsTheScreenOnlyWhileItIsOpen() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "no multicast on hosted runners")
        let new = try await newDevice()
        AdoptionFinder.browse = AdoptionFinder.bonjour
        // Other devices on this network may show their code too, so only this one counts.
        let key = try XCTUnwrap(new.screen.publicKey)
        func listed() -> Bool {
            c.fields(local: true).contains { $0.key.hasPrefix("cluster.adopt.") && ($0.value["signed"] as? [String: Any])?["publicKey"] as? String == key }
        }
        XCTAssertFalse(listed())
        _ = try await perform("cluster.look", local: true)
        try await wait { listed() }
        new.screen.close()
        adoption.reset()
        _ = try await perform("cluster.find", local: true)
        XCTAssertFalse(listed())
    }

    func testAPairedPhoneAdoptsWithItsOwnSignature() async throws {
        _ = try await c.join("desk-c")
        let phone = try await c.enroll(), new = try await newDevice()
        let field = try await found(local: false)
        XCTAssertEqual(field["readOnlyReason"] as? String, ClusterDevicesPage.signedReason, "live only on a device that may sign")
        let approval = try TestCluster.approval(field["signed"] as! [String: Any], by: phone, code: new.screen.code)
        let asked = c.asked.count
        _ = try await perform(field["key"] as! String, approval, local: false, direct: true)
        try await wait { new.member.agent.membership != nil }
        XCTAssertEqual(c.asked.count, asked, "the phone's Face ID was the approval")
        XCTAssertEqual(members.count, 3)
    }

    /// Before there's a cluster, a phone can be set up from the same page; the Mac still confirms it.
    func testAPhoneCanBeSetUpForTheFirstAdoption() async throws {
        _ = try await newDevice()
        _ = try await found(local: false)
        XCTAssertNotNil(c.fields()["cluster.enroll"])
        await refused(403, "same network") { try await perform("cluster.enroll", local: false) }
        XCTAssertFalse(c.host.hasCluster)
        let phone = TestCluster.Phone()
        _ = try await ClusterSettings.perform(["action": "cluster.enroll", "approver": ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey]], .shared, local: false, direct: true)
        XCTAssertNotNil(c.fields()["cluster.waiting.\(phone.id)"])
        XCTAssertEqual(c.host.withKernel { $0.approvers().count }, 0, "nothing until the owner confirms on the Mac")
        _ = try await c.post(["action": "cluster.trust.\(phone.id)"], local: true)
        XCTAssertNotNil(c.fields()["cluster.approver.\(phone.id)"])
    }

    // MARK: Refusals

    func testAWrongCodeIsRefused() async throws {
        let new = try await newDevice()
        let key = try await found(local: true)["key"] as! String
        await refused(403, "Wrong code") { try await perform(key, ["code": new.wrongCode], local: true) }
        XCTAssertFalse(c.host.hasCluster, "nothing was founded")
        XCTAssertNil(new.member.agent.membership)
        XCTAssertFalse(new.member.agent.hasPendingJoin)
        await refused(422, "6-digit") { try await perform(key, ["code": "12"], local: true) }
        _ = try await perform(key, ["code": new.screen.code], local: true)
        try await wait { new.member.agent.membership != nil }
    }

    func testARequestFromOutsideTheLocalNetworkIsRefused() async throws {
        let new = try await newDevice()
        // The phone over Tailscale, a relay or the browser: find and adopt are both refused.
        for action in ["cluster.find", "cluster.look"] { await refused(403, "same network") { try await perform(action, local: false) } }
        let key = try await found(local: true)["key"] as! String
        await refused(403, "same network") { try await perform(key, ["code": new.screen.code], local: false) }
        // Both ends of the adoption itself: neither talks when the other isn't in its subnet.
        let real = LocalNetwork.interfaces
        LocalNetwork.interfaces = { [.init(address: [192, 0, 2, 10], prefix: 24)] }
        await refused(403, "same network") { try await perform(key, ["code": new.screen.code], local: true) }
        adoption.reset()
        _ = try await perform("cluster.find", local: true)
        XCTAssertNil(c.fields(local: true).keys.first { $0.hasPrefix("cluster.adopt.") }, "not even listed")
        LocalNetwork.interfaces = real
        // Control: the same request from this network goes through.
        let again = try await found(local: true)["key"] as! String
        _ = try await perform(again, ["code": new.screen.code], local: true)
        try await wait { new.member.agent.membership != nil }
    }

    /// The new device refuses by itself, whatever the other side claims.
    func testTheNewDeviceHangsUpOnAnotherNetwork() async throws {
        let new = try await newDevice()
        let endpoint = await AdoptionFinder.browse(0)[0]
        func hello() async -> String? {
            let connection = NWConnection(to: endpoint, using: .tcp)
            defer { connection.cancel() }
            connection.start(queue: .global())
            connection.send(content: try! ClusterAdoption.frame(AdoptionMessage("hello")), completion: .idempotent)
            return await withCheckedContinuation { c in
                connection.receive(minimumIncompleteLength: 4, maximumLength: 4096) { data, _, _, _ in c.resume(returning: data.map { String(decoding: $0, as: UTF8.self) }) }
            }
        }
        let real = LocalNetwork.interfaces
        LocalNetwork.interfaces = { [] }
        let far = await hello()
        XCTAssertNil(far, "closed without a word")
        LocalNetwork.interfaces = real
        let near = await hello()
        XCTAssertTrue(near?.contains("offer") == true, "control")
        XCTAssertFalse(near?.contains("\"\(new.screen.code)\"") == true)
    }

    func testADeviceInAClusterIsNotAdoptable() async throws {
        let joined = try await c.join("desk-b")
        let member = AdoptionScreen(host: { joined.host }, member: { joined.agent })
        await refused(409, "already in") { try await member.open() }
        XCTAssertNil(member.publicKey)
        let coordinator = AdoptionScreen(host: { self.c.host }, member: { ClusterSettings.member })
        await refused(409, "already coordinates") { try await coordinator.open() }
        // Joined some other way while the screen was open: it stops answering.
        let new = try await newDevice("desk-d")
        let key = try await found(local: true)["key"] as! String
        try Data("{}".utf8).write(to: new.member.folder.appendingPathComponent("cluster/pending-join.json"))
        await refused(410, "no longer") { try await perform(key, ["code": new.screen.code], local: true) }
        new.member.agent.forgetPendingJoin()
        _ = try await perform(key, ["code": new.screen.code], local: true)
        try await wait { new.member.agent.membership != nil }
    }

    func testADeviceThatLeftIsAdoptableOnlyAfterItsOwnerAllowsIt() async throws {
        let left = try await c.join("desk-b")
        left.agent.erase()
        let screen = AdoptionScreen(host: { left.host }, member: { left.agent })
        await refused(409, "turned off") { try await screen.open() }
        try ClusterAdoptable(folder: left.host.folder).set(true)
        try await screen.open() // Control: its owner allowed it.
        XCTAssertNotNil(screen.publicKey)
        screen.close()
        // The same switch turns it off on a device that was never in a cluster.
        let fresh = try await newDevice("desk-e", listening: false)
        try ClusterAdoptable(folder: fresh.member.host.folder).set(false)
        await refused(409, "turned off") { try await fresh.screen.open() }
        try Data("broken".utf8).write(to: fresh.member.host.folder.appendingPathComponent("adoption.json"))
        // A file that can't be read allows nothing.
        await refused(409, "turned off") { try await fresh.screen.open() }
    }

    /// Whoever reads the code can take the Mac, so a program running as its owner can't bring it up alone.
    func testTheOwnerConfirmsBeforeTheCodeIsShown() async throws {
        let new = try await newDevice(listening: false)
        c.confirms = false
        await refused(403, "Not confirmed") { try await new.screen.open() }
        XCTAssertEqual([new.screen.code, "\(new.screen.state)"], ["", "off"])
        try ClusterAdoptable(folder: c.host.folder).set(false)
        await refused(403, "Not confirmed") { try await perform("cluster.adoptable.on", local: true) }
        XCTAssertFalse(ClusterAdoptable(folder: c.host.folder).allowed)
        XCTAssertEqual(c.asked.count, 2)
        // Control: the owner says yes.
        c.confirms = true
        try await new.screen.open()
        XCTAssertEqual(new.screen.code.count, 6)
        _ = try await perform("cluster.adoptable.on", local: true)
        XCTAssertTrue(ClusterAdoptable(folder: c.host.folder).allowed)
    }

    /// View Mac and the attached screen both leave the window with the code out.
    func testNoCaptureShowsTheWindowWithTheCode() throws {
        let own = Bundle.main.bundleIdentifier
        XCTAssertTrue(ScreenCapture.isNeverCaptured(title: AdoptionWindow.title, bundleID: own))
        XCTAssertFalse(ScreenCapture.isNeverCaptured(title: "Cantrip", bundleID: own), "control: our other windows")
        XCTAssertFalse(ScreenCapture.isNeverCaptured(title: AdoptionWindow.title, bundleID: "com.example.other"), "control: someone else's window")
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Cantrip")
        let filters = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .flatMap { try String(contentsOf: $0, encoding: .utf8).components(separatedBy: "\n").filter { $0.contains("SCContentFilter(") } }
        XCTAssertFalse(filters.isEmpty)
        for line in filters { XCTAssertTrue(line.contains("neverCaptured(content.windows)"), line) }
    }

    /// A peer that connects and says nothing is let go; so is the file of a join Cantrip quit in the middle of.
    func testNothingThatWentQuietHoldsAdoptionUp() async throws {
        let new = try await newDevice()
        let endpoint = await AdoptionFinder.browse(0)[0]
        let silent = AdoptionLink(NWConnection(to: endpoint, using: LocalNetwork.parameters()))
        try await silent.open()
        let start = Date()
        do { _ = try await silent.receive(within: 0.2); XCTFail("nobody spoke") } catch { XCTAssertLessThan(Date().timeIntervalSince(start), 5) }
        let talking = AdoptionLink(NWConnection(to: endpoint, using: LocalNetwork.parameters()))
        try await talking.open()
        try await talking.send(AdoptionMessage("hello"))
        let answer = try await talking.receive(within: 5)
        XCTAssertNotNil(answer.offer, "control")
        talking.close()

        let pending = new.member.folder.appendingPathComponent("cluster/pending-join.json")
        try Data("{}".utf8).write(to: pending)
        XCTAssertTrue(new.member.agent.hasPendingJoin, "control: a fresh request counts")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-601)], ofItemAtPath: pending.path)
        XCTAssertFalse(new.member.agent.hasPendingJoin)
    }

    /// An agent has the remote API and this Mac's network, but no owner's signature, fingerprint or window.
    func testAnAgentCannotAdoptOrOpenTheScreen() async throws {
        _ = try await c.join("desk-c")
        let phone = try await c.enroll(), new = try await newDevice()
        let field = try await found(local: false), key = field["key"] as! String, code = new.screen.code
        let nonce = (field["signed"] as! [String: Any])["nonce"] as! String
        // Four tries: one more than a code survives, so a spent guess would show as a new code.
        for _ in 0..<2 {
            await refused(403, "Approve on") { try await perform(key, ["code": code], local: false, direct: true) }
            let stranger = try TestCluster.approval(field["signed"] as! [String: Any], by: TestCluster.Phone(), code: code)
            await refused(403, "not from a current owner") { try await perform(key, stranger, local: false, direct: true) }
        }
        var forged = try TestCluster.approval(field["signed"] as! [String: Any], by: phone, code: code)
        forged["code"] = new.wrongCode
        await refused(403, "does not verify") { try await perform(key, forged, local: false, direct: true) }
        // In this Mac's own window it still takes the owner's Touch ID.
        c.confirms = false
        await refused(403, "Not confirmed") { try await perform(key, ["code": code], local: true) }
        for action in ["show", "on", "off"] { await refused(403, "Do this on") { try await perform("cluster.adoptable.\(action)", local: false, direct: true) } }
        XCTAssertEqual(new.screen.code, code, "the new device heard nothing")
        XCTAssertEqual((c.fields()[key]?["signed"] as? [String: Any])?["nonce"] as? String, nonce)
        XCTAssertEqual(members.count, 2)
        // `cantrip cluster` has no way in either, and refuses its own approvals for the same reason.
        XCTAssertNotNil(ClusterCLI.ownerConsoleRefusal(environment: ["CLAUDECODE": "1"], stdinIsTTY: true, stdoutIsTTY: true))
        // Control: the owner's phone.
        _ = try await perform(key, try TestCluster.approval(field["signed"] as! [String: Any], by: phone, code: code), local: false, direct: true)
        try await wait { new.member.agent.membership != nil }
    }

    func testAnUnreachableMainDeviceIsRefusedBeforeJoining() async throws {
        let new = try await newDevice()
        let key = try await found(local: true)["key"] as! String
        new.member.tamper = { $0 = [:] }
        await refused(502, "Tailscale") { try await perform(key, ["code": new.screen.code], local: true) }
        XCTAssertFalse(c.host.hasCluster)
        XCTAssertFalse(new.member.agent.hasPendingJoin)
        adoption.address = { nil }
        await refused(409, "Tailscale Serve") { try await perform("cluster.find", local: true) }
    }

    /// Another main device's key can't finish what this one started.
    func testOnlyTheDeviceThatProvedTheCodeCanAdmit() async throws {
        let new = try await newDevice()
        new.member.tamper = { if $0["coordinatorKey"] != nil { $0["coordinatorKey"] = ClusterCrypto.generateDeviceKey().publicKey } }
        let key = try await found(local: true)["key"] as! String
        _ = try await perform(key, ["code": new.screen.code], local: true)
        try await wait { if case .failed = new.screen.state { return true }; return false }
        XCTAssertNil(new.member.agent.membership)
    }

    /// The code is only on the screen.
    func testTheCodeStaysOutOfSettings() async throws {
        let new = try await newDevice()
        _ = try await found(local: true)
        for local in [true, false] {
            var text = String(decoding: try JSONSerialization.data(withJSONObject: SettingsManifest.manifest(local: local), options: [.sortedKeys]), as: UTF8.self)
            let signed = c.fields(local: local).first { $0.key.hasPrefix("cluster.adopt.") }!.value["signed"] as! [String: Any]
            for part in [signed["publicKey"] as! String, signed["nonce"] as! String, "\(signed["expiresAt"]!)", signed["requestId"] as! String] { text = text.replacingOccurrences(of: part, with: "") }
            XCTAssertNil(text.range(of: "(?<![0-9])\(new.screen.code)(?![0-9])", options: .regularExpression))
        }
    }
}
