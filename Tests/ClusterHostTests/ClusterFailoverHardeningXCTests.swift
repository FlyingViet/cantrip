@testable import CantripCluster
import Foundation
import os
import XCTest
@testable import Cantrip

/// In-memory StoreDatabase for deterministic 3-voter handover, failback, and halt tests.
private final class InMemoryVoterDB: StoreDatabase, @unchecked Sendable {
    private let db = try! ClusterSQLite(path: ":memory:")
    private let lock = NSLock()

    private func value(_ v: StoreValue) -> ClusterSQLite.Value {
        switch v {
        case .text(let s): return .text(s)
        case .int(let n): return .int(n)
        case .null: return .null
        }
    }

    func execute(_ statements: [StoreStatement]) throws -> [Int] {
        try lock.withLock {
            try db.transaction { try statements.map { try db.run($0.sql, $0.args.map(value)) } }
        }
    }

    func query(_ s: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
        try lock.withLock {
            let names = s.sql.hasPrefix("SELECT MAX") ? nil : s.sql.dropFirst("SELECT ".count).components(separatedBy: " FROM ")[0].components(separatedBy: ", ")
            return try db.rows(s.sql, s.args.map(value)).map { r in
                (names?.map { r[$0]! } ?? Array(r.values)).map { v in
                    switch v {
                    case .text(let t): return .text(t)
                    case .int(let n): return .int(n)
                    case .null: return .null
                    }
                }
            }
        }
    }
}

/// Covers the three deliverables from the Jan 1, 2027 3-voter failover incident:
/// 1. 3-voter graceful handover (`POST /cluster/v1/handover`), debounced preferred-primary failback, and graceful halt.
/// 2. `tabSections` folder replication and takeover hydration without clobbering.
/// 3. Pinned tabs recorded in `kernel.sqlite` without shipping copies, and failover handoff cancellation guard.
@MainActor
final class ClusterFailoverHardeningXCTests: XCTestCase {
    private var c: TestCluster!
    private var savedSections: [TabSection] = []

    override func setUp() async throws {
        savedSections = TabSectionStore.load()
        c = TestCluster()
        try c.configure()
    }

    override func tearDown() async throws {
        TabSectionStore.save(savedSections)
        CantripHomeDelegations.shared.clearFailoverGraceForTests()
        c.tearDown()
    }

    /// Sets up a 3-voter replicated cluster (`desk-a`, `desk-b`, `witness`) backed by `InMemoryVoterDB`.
    private func setupThreeVoters(preferred: String? = "desk-b") async throws -> (b: TestCluster.Member, db: InMemoryVoterDB, plan: VoterPlan) {
        let b = try await c.join("desk-b")
        b.capabilities.append("voter")
        b.agent.probeSoon()
        await b.agent.beat()
        let keyA = try c.host.deviceKey()
        let db = InMemoryVoterDB()
        c.host.voting.store.overrideDatabase = db
        let nodes = [
            VoterNode(id: "desk-a", address: "desk-a.example.test:7788", cert: VoterCertificate.make().cert),
            VoterNode(id: "desk-b", address: "desk-b.example.test:7788", cert: VoterCertificate.make().cert),
            VoterNode(id: "witness", address: "witness.example.test:7788", cert: VoterCertificate.make().cert),
        ]
        var plan: VoterPlan!
        try c.host.withKernel { k in
            try k.recordProbe("desk-a", capabilities: ["macos", "xcode", "voter"], signins: [:], detailsJSON: "{}", proto: ClusterProtocol.version, now: ClusterSettings.now())
            try k.insert(DeviceRecord(id: "witness", name: "Witness", publicKey: ClusterCrypto.generateDeviceKey().publicKey,
                                      tier: .witness, roles: [], state: .ready, owner: false, capabilities: ["voter"],
                                      probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: ClusterSettings.now()))
            var grant = try k.grantFor("desk-b", roles: [.coordinator, .runner], signerId: "desk-a")
            grant.signature = ClusterCrypto.sign(try ClusterText.roleGrant(grant, clusterId: k.clusterId!), secretKey: keyA.secretKey)
            try k.grantRoles(grant)
            try k.wantVoters(["desk-a", "desk-b", "witness"])
            if let preferred { try k.setPreferredCoordinator(preferred) }
            try k.planVoters(nodes, signerId: "desk-a", sign: c.host.sign)
            plan = try XCTUnwrap(k.voterPlan)
            try k.replicate(c.host.voting.store.store, me: "desk-a", sign: c.host.sign)
            c.host.voting.attach(k, sign: c.host.sign)
        }
        try FileManager.default.createDirectory(at: c.host.voting.store.folder, withIntermediateDirectories: true)
        try c.host.voting.store.keep(plan)
        // Mark desk-b's voter store as ready in reports.
        _ = c.host.withKernel { k in
            c.host.voting.heard("desk-b", ["generation": plan.generation, "ready": true], k)
        }
        return (b, db, plan)
    }

    private func signedRequest(from host: ClusterHost, deviceId: String, method: String, path: String, body: Data, now: Int64) throws -> [String: String] {
        let nonce = UUID().uuidString.lowercased()
        let text = try ClusterText.requestAuth(deviceId: deviceId, method: method, path: path, timestamp: now, nonce: nonce,
                                               bodyHash: ClusterCrypto.hashHex(String(decoding: body, as: UTF8.self)))
        return [
            "x-cantrip-device": deviceId,
            "x-cantrip-ts": String(now),
            "x-cantrip-nonce": nonce,
            "x-cantrip-signature": try host.sign(text),
        ]
    }

    // MARK: Deliverable 1b: Failback hysteresis, POST /cluster/v1/handover, graceful halt

    func testFailbackTrackerEnforcesDebounceHysteresisResetAndCooldown() {
        var tracker = FailbackTracker(debounceMs: 60_000, cooldownMs: 120_000)

        // Continuously healthy below 60s never triggers failback.
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 1_000))
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 30_000))
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 59_999))

        // One unhealthy blip at 60s resets the entire hysteresis streak.
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: false, now: 60_000))
        XCTAssertNil(tracker.healthySince)

        // Must stay healthy for a full fresh 60s window after recovering.
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 65_000))
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 124_999))
        XCTAssertTrue(tracker.step(candidate: "desk-a", ready: true, now: 125_000), "triggers at 60s continuous health")

        // Cooldown prevents re-triggering for 120s even if healthy again for 60s+.
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 126_000))
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 200_000))
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 244_999))
        XCTAssertTrue(tracker.step(candidate: "desk-a", ready: true, now: 245_000), "triggers after 120s cooldown")

        // Switching preferred target resets the streak.
        XCTAssertFalse(tracker.step(candidate: "desk-a", ready: true, now: 400_000))
        XCTAssertFalse(tracker.step(candidate: "desk-b", ready: true, now: 459_000))
        XCTAssertFalse(tracker.step(candidate: "desk-b", ready: true, now: 518_999))
        XCTAssertTrue(tracker.step(candidate: "desk-b", ready: true, now: 519_000))
    }

    func testHandoverEndpointAuthenticatesAuthorizesAndTransfersLease() async throws {
        let (b, _, plan) = try await setupThreeVoters()
        let cMember = try await c.join("desk-c")
        let now = ClusterSettings.now()

        // Unsigned request rejected with 401.
        let unsigned = c.host.handle(method: "POST", path: "/cluster/v1/handover", headers: [:], body: Data(#"{"target":"desk-b"}"#.utf8), now: now)
        XCTAssertEqual(unsigned.status, 401)

        // Non-owner member requesting handover to a different third device is rejected with 403.
        let bodyForB = Data(#"{"target":"desk-b"}"#.utf8)
        let headersC = try signedRequest(from: cMember.host, deviceId: "desk-c", method: "POST", path: "/cluster/v1/handover", body: bodyForB, now: now)
        let forbidden = c.host.handle(method: "POST", path: "/cluster/v1/handover", headers: headersC, body: bodyForB, now: now)
        XCTAssertEqual(forbidden.status, 403)

        // Home copy behind refuses handover with 409.
        c.host.voting.syncHomeCopyForHandover = { _ in false }
        let headersB1 = try signedRequest(from: b.host, deviceId: "desk-b", method: "POST", path: "/cluster/v1/handover", body: bodyForB, now: now)
        let behind = c.host.handle(method: "POST", path: "/cluster/v1/handover", headers: headersB1, body: bodyForB, now: now)
        XCTAssertEqual(behind.status, 409)
        XCTAssertEqual(behind.body["code"] as? String, "home-copy-behind")

        // Once home-copy is caught up, target successor's signed request hands lease + Raft over cleanly.
        var raftHandedTo: [String] = []
        c.host.voting.syncHomeCopyForHandover = { _ in true }
        c.host.voting.store.onHandOverForTests = { target in raftHandedTo.append(target); return true }
        let headersB2 = try signedRequest(from: b.host, deviceId: "desk-b", method: "POST", path: "/cluster/v1/handover", body: bodyForB, now: now)
        let moved = c.host.handle(method: "POST", path: "/cluster/v1/handover", headers: headersB2, body: bodyForB, now: now)
        XCTAssertEqual(moved.status, 200, "\(moved.body)")
        XCTAssertEqual(moved.body["from"] as? String, "desk-a")
        XCTAssertEqual(moved.body["to"] as? String, "desk-b")
        XCTAssertEqual(moved.body["epoch"] as? Int, 2)
        XCTAssertEqual(raftHandedTo, ["desk-b"])
        let row = try XCTUnwrap(try c.host.voting.store.store.row(agreed: true))
        XCTAssertEqual(row.epoch, 2)
        XCTAssertEqual(row.holder, "desk-b")
        XCTAssertEqual(plan.nodes.count, 3)

        // Second handover from the old coordinator is refused (fenced at epoch 1).
        let headersB3 = try signedRequest(from: b.host, deviceId: "desk-b", method: "POST", path: "/cluster/v1/handover", body: bodyForB, now: now)
        let second = c.host.handle(method: "POST", path: "/cluster/v1/handover", headers: headersB3, body: bodyForB, now: now)
        XCTAssertNotEqual(second.status, 200, "double handover must be fenced")
    }

    func testMaybeFailbackRespectsHoldsHomeCopyAndDebounceBeforeHandingOver() async throws {
        let (b, _, plan) = try await setupThreeVoters(preferred: "desk-b")
        await b.agent.beat()
        let homeCaughtUp = OSAllocatedUnfairLock(initialState: false)
        c.host.voting.homeCopyCaughtUp = { _ in homeCaughtUp.withLock { $0 } }
        c.host.voting.syncHomeCopyForHandover = { _ in homeCaughtUp.withLock { $0 } }
        let nowWall = ClusterSettings.now()

        // Home copy behind -> never fails back even past 60s.
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 1_000, nowWall: nowWall)
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 90_000, nowWall: nowWall)
        XCTAssertEqual(try c.host.voting.store.store.row(agreed: true)?.holder, "desk-a")

        // Caught up, but coordinator hold active -> stays on desk-a.
        homeCaughtUp.withLock { $0 = true }
        let hold = try XCTUnwrap(try c.host.withKernel { try $0.setHold(scope: "role:coordinator", source: "test", reason: "maintenance", until: nil) })
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 100_000, nowWall: nowWall)
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 200_000, nowWall: nowWall)
        XCTAssertEqual(try c.host.voting.store.store.row(agreed: true)?.holder, "desk-a")

        // Lift hold -> waits full 60s continuous debounce, then transfers cleanly to preferred primary.
        try c.host.withKernel { try $0.liftHold(hold.id) }
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 210_000, nowWall: nowWall)
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 269_000, nowWall: nowWall)
        XCTAssertEqual(try c.host.voting.store.store.row(agreed: true)?.holder, "desk-a")
        c.host.voting.maybeFailback(me: "desk-a", plan: plan, now: 270_000, nowWall: nowWall)
        let row = try XCTUnwrap(try c.host.voting.store.store.row(agreed: true))
        XCTAssertEqual(row.holder, "desk-b")
        XCTAssertEqual(row.epoch, 2)
    }

    func testVotingHaltWithHandOverTransfersLeaseBeforeStopping() async throws {
        _ = try await setupThreeVoters(preferred: "desk-b")
        var raftHandedTo: [String] = []
        c.host.voting.store.onHandOverForTests = { target in raftHandedTo.append(target); return true }

        c.host.voting.halt(handOver: true)

        let row = try XCTUnwrap(try c.host.voting.store.store.row(agreed: true))
        XCTAssertEqual(row.holder, "desk-b", "graceful halt transfers coordinator lease to ready preferred successor")
        XCTAssertEqual(row.epoch, 2)
        XCTAssertEqual(raftHandedTo, ["desk-b"])
    }

    // MARK: Deliverable 2: tabSections folder replication & takeover hydration

    func testTabSectionsReplicateAndHydrateOnTakeoverWithoutClobbering() async throws {
        let b = try await c.join("desk-b")
        let work = TabSection(id: UUID(), name: "Work")
        let homelab = TabSection(id: UUID(), name: "Homelab")
        TabSectionStore.save([work, homelab])

        // Coordinator pushes tabSections into kernel.sqlite, and member receives them via heartbeat.
        ClusterSettings.settle()
        let storedText = try XCTUnwrap(c.host.withKernel { $0.clusterSettings()["tabSections"] } ?? nil)
        XCTAssertTrue(storedText.contains("Work") && storedText.contains("Homelab"), storedText)

        await b.agent.beat()
        XCTAssertEqual(b.values["tabSections"], storedText, "member receives replicated tabSections on heartbeat")

        // Simulate failover onto a newly promoted coordinator whose local defaults are empty:
        // ClusterSettings.settle() must hydrate from kernel instead of clobbering kernel with `j:[]`.
        let keyA = try c.host.deviceKey()
        try c.host.withKernel { k in
            var grant = try k.grantFor("desk-b", roles: [.coordinator, .runner], signerId: "desk-a")
            grant.signature = ClusterCrypto.sign(try ClusterText.roleGrant(grant, clusterId: k.clusterId!), secretKey: keyA.secretKey)
            try k.grantRoles(grant)
            try k.setStandby("desk-b")
            try k.setLogging(true)
        }
        let body = try XCTUnwrap(c.host.withKernel { try $0.copy(after: nil) } ?? nil)
        let copyKernel = try ClusterKernel(path: b.host.folder.appendingPathComponent("standby.sqlite").path)
        try copyKernel.apply(body)
        try copyKernel.close()
        try b.agent.copy.finish(b.host.folder.appendingPathComponent("standby.sqlite"), me: "desk-b")

        // Promote b to coordinator (epoch 2), drop member.json so b is no longer a member, and clear local TabSectionStore.
        try b.host.withKernel { k in
            try k.setMeta("coordinator", "desk-b")
            try k.setMeta("coordinator_epoch", "2")
        }
        try? FileManager.default.removeItem(at: b.agent.membershipFile)
        b.agent.reload()
        TabSectionStore.save([])
        XCTAssertEqual(TabSectionStore.load(), [], "control: local defaults are empty before takeover hydration")

        ClusterSettings.host = b.host
        ClusterSettings.member = b.agent
        XCTAssertNil(ClusterSettings.membership, "control: b must run the coordinator branch of settle(), not member")
        ClusterSettings.settle()

        XCTAssertEqual(TabSectionStore.load(), [work, homelab], "takeover hydrates folders from kernel instead of wiping them")
        XCTAssertEqual(b.host.withKernel { $0.clusterSettings()["tabSections"] }, storedText, "kernel folders remain intact after takeover settle")

        // Failback: a folder added on b (epoch 2) replicates back to a on epoch 3 without clobbering.
        let travel = TabSection(id: UUID(), name: "Travel")
        TabSectionStore.save([work, homelab, travel])
        ClusterSettings.settle()
        let updatedText = try XCTUnwrap(b.host.withKernel { $0.clusterSettings()["tabSections"] } ?? nil)
        XCTAssertTrue(updatedText.contains("Travel"), updatedText)
        try c.host.withKernel { k in
            _ = try k.setClusterSetting("tabSections", value: updatedText, baseRevision: k.settingsRevision)
            try k.setMeta("coordinator_epoch", "3")
        }
        TabSectionStore.save([work]) // Stale local defaults on returning primary
        ClusterSettings.host = c.host
        ClusterSettings.member = ClusterMember(host: c.host)
        XCTAssertNil(ClusterSettings.membership)
        ClusterSettings.settle()
        XCTAssertEqual(TabSectionStore.load(), [work, homelab, travel], "failback hydrates folders added while backup coordinated")
        XCTAssertEqual(c.host.withKernel { $0.clusterSettings()["tabSections"] }, updatedText)
    }

    // MARK: Deliverable 3: Pinned tabs without shipping + handoff cancellation guard

    func testPinnedTabsRecordPlacementWithoutShippingAndRefuseRecovery() async throws {
        let b = try await c.join("desk-b")
        let tabID = UUID()
        let reason = "It used Mail, which stays on this device."
        let place: [String: Any] = [
            "index": 2,
            "sectionID": UUID().uuidString,
            "row": ["title": "Home Network", "customTitle": "Home Network", "isStreaming": false, "devicePin": reason],
        ]

        // Record pin on coordinator A: no ship.json/tab/work created, only pin.json + place.json.
        try c.host.withKernel { try $0.claimOwn(tabID.uuidString) }
        try TabShips.keepPin(.init(epoch: 1, device: "desk-a", reason: reason), tabID, place: place, host: c.host)

        XCTAssertNil(TabShips.load(tabID, host: c.host), "pinned tab must never have a ship.json copy")
        XCTAssertEqual(TabShips.loadPin(tabID, host: c.host), TabShips.Pin(epoch: 1, device: "desk-a", reason: reason))
        let manifest = TabShips.manifest(c.host)
        XCTAssertNotNil((manifest[tabID.uuidString] as? [String: Any])?["pin"])
        XCTAssertNil((manifest[tabID.uuidString] as? [String: Any])?["ship"])
        let digest1 = TabShips.digest(manifest)
        try TabShips.keepPin(.init(epoch: 1, device: "desk-a", reason: "Watch Voice stays here."), tabID, place: place, host: c.host)
        let digest2 = TabShips.digest(TabShips.manifest(c.host))
        XCTAssertNotEqual(digest1, digest2, "digest must reflect pin metadata updates")

        // Adopting manifest on desk-b preserves pin.json + placed.json without shipping any transcript files.
        let standbyDir = b.host.folder.appendingPathComponent("standby")
        try FileManager.default.createDirectory(at: standbyDir, withIntermediateDirectories: true)
        try TabShips.adopt(from: standbyDir, TabShips.manifest(c.host), me: "desk-b", host: b.host)

        XCTAssertNil(TabShips.load(tabID, host: b.host))
        XCTAssertEqual(TabShips.loadPin(tabID, host: b.host)?.device, "desk-a")
        let placedData = try Data(contentsOf: b.host.folder.appendingPathComponent("placed.json"))
        let placed = try XCTUnwrap(try JSONSerialization.jsonObject(with: placedData) as? [String: [String: Any]])
        XCTAssertNotNil(placed[tabID.uuidString], "pinned tab stays listed in placed.json after takeover")

        // TabRecovery must refuse taking over a pinned tab when desk-a is offline.
        ClusterSettings.host = b.host
        let moves = TabMoves()
        TabPlacements.setAway([
            tabID: TabPlacements.Away(deviceID: "desk-a", deviceName: "Desk A", index: 2, sectionID: nil, online: false,
                                      row: ["title": "Home Network", "devicePin": reason]),
        ])
        defer { TabPlacements.setAway([:]) }
        let at = SessionPlacement(id: tabID.uuidString, deviceId: "desk-a", epoch: 1, closed: false)
        do {
            try await moves.takeOver(tabID, at, me: "desk-b", from: "Desk A", name: "Desk B", move: UUID().uuidString)
            XCTFail("TabRecovery must refuse migrating a pinned tab off its pinned host")
        } catch let error as ClusterError {
            XCTAssertEqual(error.code, "pinned")
        }
    }

    func testRemoteSnapshotExposesDevicePinFromQuickPin() {
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        let session = ChatSession(id: ChatSession.watchVoiceID)
        TabPlacements.setGuests([session.id: "Desk A"])
        defer { TabPlacements.setGuests([:]) }

        let fields = server.snapshotFields(session, includeMessages: false, stepSummaries: false, reasoningSummaries: false)
        XCTAssertEqual(fields["devicePin"] as? String, TabPin.quick(session), "guest snapshot must advertise TabPin.quick (e.g. Watch Voice), not only TabPin.reason")
        XCTAssertNotNil(fields["devicePin"])
    }

    func testActiveHandoffsSurviveFailoverGraceAndAwayPlacementWhileTrulyClosedTabsCancel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // Pure predicate checks for every preservation condition and expiry boundary.
        XCTAssertFalse(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: false, isPlacedInKernel: false, homeIsElsewhereOrOpening: false, failoverGraceUntil: nil, now: now))
        XCTAssertTrue(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: true, isMoving: false, isPlacedInKernel: false, homeIsElsewhereOrOpening: false, failoverGraceUntil: nil, now: now))
        XCTAssertTrue(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: true, isPlacedInKernel: false, homeIsElsewhereOrOpening: false, failoverGraceUntil: nil, now: now))
        XCTAssertTrue(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: false, isPlacedInKernel: true, homeIsElsewhereOrOpening: false, failoverGraceUntil: nil, now: now))
        XCTAssertTrue(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: false, isPlacedInKernel: false, homeIsElsewhereOrOpening: true, failoverGraceUntil: nil, now: now))
        XCTAssertTrue(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: false, isPlacedInKernel: false, homeIsElsewhereOrOpening: false,
            failoverGraceUntil: now.addingTimeInterval(30), now: now))
        XCTAssertFalse(CantripHomeDelegations.shouldPreserveMissingTarget(
            isAway: false, isMoving: false, isPlacedInKernel: false, homeIsElsewhereOrOpening: false,
            failoverGraceUntil: now, now: now), "expired grace window allows genuine cancellation")

        // End-to-end CantripHomeDelegations.refresh() check:
        let delegations = CantripHomeDelegations()
        let manager = SessionManager()
        delegations.attach(manager: manager)
        let missingTabID = UUID()
        let handoff = CantripHomeDelegation(
            tabID: missingTabID,
            tabTitle: "CrazyGame",
            summary: "Run shader pass",
            prompt: "Run shader pass",
            createdAt: now,
            status: .running
        )
        var homeMsg = ChatMessage(role: .assistant, text: "Handed off")
        homeMsg.delegations = [handoff]
        manager.homeSession.messages = [homeMsg]

        // Inside post-takeover grace window, missing local target must NOT cancel the active handoff.
        delegations.noteCoordinatorTakeover(now: Date())
        delegations.refresh()
        XCTAssertEqual(manager.homeSession.messages[0].delegations[0].status, .running,
                       "active handoff must survive post-takeover re-discovery grace window")

        // Placed away on another device (even after grace expires) must also NOT cancel the active handoff.
        delegations.clearFailoverGraceForTests()
        TabPlacements.setAway([
            missingTabID: TabPlacements.Away(deviceID: "desk-a", deviceName: "Desk A", index: 0, sectionID: nil, online: true, row: ["title": "CrazyGame"]),
        ])
        delegations.refresh()
        XCTAssertEqual(manager.homeSession.messages[0].delegations[0].status, .running,
                       "active handoff targeting an away tab must not be falsely cancelled")

        // Once grace is cleared AND tab is neither away, moving, nor in kernel, genuine closure cancels it.
        TabPlacements.setAway([:])
        delegations.refresh()
        XCTAssertEqual(manager.homeSession.messages[0].delegations[0].status, .cancelled,
                       "genuinely closed tab still cancels its active handoff")
    }
}
