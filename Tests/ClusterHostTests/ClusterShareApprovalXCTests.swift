@testable import CantripCluster
import XCTest
@testable import Cantrip

@MainActor
final class ClusterShareApprovalXCTests: XCTestCase {
    private var c: TestCluster!
    private var manager: SessionManager!
    private var broker: ActionBroker { .shared }
    private var savedBrokerStorageURL: URL!
    private var savedBrokerAuditURL: URL!
    private var savedBrokerExecutor: (any ActionBrokerExecutor)!

    override func setUp() async throws {
        c = TestCluster()
        try c.configure()
        // Keep the local-model mcp.json empty so member warnings reflect only our shared registry servers.
        try Data(#"{"mcpServers":{}}"#.utf8).write(to: ClusterSettings.bundles.mcpFile)
        c.servers = [
            MCPServer(name: "alpha", url: "https://alpha.example/mcp", oauth: true, tools: ["search"]),
            MCPServer(name: "beta", url: "https://beta.example/mcp", secretHeaders: ["Authorization"], tools: ["query"]),
        ]
        manager = SessionManager()
        savedBrokerStorageURL = broker.storageURL
        savedBrokerAuditURL = broker.auditLogURL
        savedBrokerExecutor = broker.executor
        broker.resetForTesting(
            storageDir: c.dir.appendingPathComponent("broker"),
            config: ActionBrokerConfig(),
            executor: DefaultActionBrokerExecutor()
        )
        broker.attach(manager: manager)
        ClusterShareApprovalCards.shared.resetForTesting()
        ClusterShareApprovalCards.shared.attach(home: { [weak self] in self?.manager.homeSession })
    }

    override func tearDown() async throws {
        ClusterShareApprovalCards.shared.resetForTesting()
        ClusterShareApprovalCards.shared.attach(home: { nil })
        broker.resetForTesting(
            storageDir: savedBrokerStorageURL.deletingLastPathComponent(),
            config: ActionBrokerConfig(),
            executor: savedBrokerExecutor
        )
        c.tearDown()
    }

    /// Writes a pre-head `mcp.servers` bundle into the coordinator kernel (mirroring a host upgraded
    /// from an older build where `oauth: true` / `secretHeaders` entries predated `head: true`).
    private func seedPreHeadMCPBundle(in host: ClusterHost) throws {
        let legacy: [String: Any] = [
            "alpha": ["url": "https://alpha.example/mcp", "oauth": true, "tools": ["search"]],
            "beta": ["url": "https://beta.example/mcp", "secretHeaders": ["Authorization": "mcp.beta.Authorization"], "tools": ["query"]],
        ]
        let body = ClusterBundles.text(legacy)
        try host.withKernel { k in
            guard let me = k.coordinatorId else { return }
            let hash = try k.putBlob(body)
            let rev = k.settingsRevision + 1
            let text = try ClusterText.setting(key: ClusterBundles.mcpKey, value: hash, revision: rev, signerId: me)
            let sig = try host.sign(text)
            _ = try k.setClusterSetting(ClusterBundles.mcpKey, value: hash, baseRevision: k.settingsRevision, signerId: me, signature: sig)
        }
        ClusterSettings.forgetBundles()
    }

    private func openShareCards() -> [ActionBrokerCard] {
        broker.openCards().filter { $0.kind == .clusterShare }
    }

    func testPendingMCPUpgradeToHeadSurfacesOneHomeCardWithDiffAndDeduplicates() async throws {
        // Single Mac (no joined member): nothing should be surfaced.
        ClusterShareApprovalCards.shared.sync(broker: broker)
        XCTAssertTrue(openShareCards().isEmpty)

        let member = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)

        // Member receives legacy pre-head mcp.servers and reports missing per-device sign-in warnings.
        await member.agent.beat()
        let beforeSteps = member.agent.membership?.steps[ClusterBundles.mcpKey] ?? []
        XCTAssertFalse(beforeSteps.isEmpty, "Legacy non-head bundle should warn the member to sign in")

        // Coordinator detects pending head:true upgrade and surfaces ONE Home card.
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let cards = openShareCards()
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(card.kind, .clusterShare)
        XCTAssertEqual(card.originSessionID, manager.homeSession.id)
        XCTAssertTrue(manager.homeSession.messages.contains { $0.actionCard?.id == card.id })
        let snapshot = card.snapshot(includeApprovalNonce: true)
        XCTAssertEqual(snapshot["actions"] as? [String], ["approve", "cancel"], "cluster_share cards must not offer Edit")

        let preview = card.payload.previewLines(kind: .clusterShare).joined(separator: "\n")
        XCTAssertTrue(preview.contains("alpha"), preview)
        XCTAssertTrue(preview.contains("beta"), preview)
        XCTAssertTrue(preview.contains("now hosted on this Mac"), preview)
        let bound = try XCTUnwrap(ClusterShareApproval.BoundShare(card.payload))
        let mcpHash = try XCTUnwrap(bound.items.first { $0.key == ClusterBundles.mcpKey }?.value)
        XCTAssertTrue(preview.contains(String(mcpHash.prefix(12))), preview)

        // Repeated syncs must deduplicate to the same card.
        ClusterShareApprovalCards.shared.sync(broker: broker)
        XCTAssertEqual(openShareCards().map(\.id), [card.id])
    }

    func testUnauthorizedProposeEditCancelAndWatchApprovalAreRefused() async throws {
        _ = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let card = try XCTUnwrap(openShareCards().first)

        // Non-host / agent cannot propose a cluster_share card.
        do {
            _ = try broker.propose(
                ActionBrokerProposal(kind: .clusterShare, title: "Spoof", payload: card.payload, expiresInMinutes: nil),
                fromHost: false
            )
            XCTFail("Expected 403 for non-host cluster_share proposal")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 403)
        }

        // Edit is refused (422).
        do {
            _ = try broker.edit(id: card.id, newPayload: card.payload)
            XCTFail("Expected 422 for editing cluster_share card")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 422)
        }

        // CLI cancel is refused (403) and card stays open.
        let cliCancel = broker.handleCLI(["action": "cancel", "id": card.id.uuidString])
        XCTAssertNotNil(cliCancel["error"] as? String)
        XCTAssertEqual(broker.card(id: card.id)?.isOpen, true)

        // Watch cannot approve cluster_share and WatchSurfaceStore never publishes it.
        XCTAssertNil(WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.actionBrokerSurfaceID(for: card.id)))
        let revBefore = c.host.withKernel { $0.settingsRevision } ?? 0
        do {
            _ = try await broker.approve(
                id: card.id,
                revision: card.revision,
                payloadDigest: card.payloadDigest,
                approvalNonce: card.approvalNonce,
                gesture: "watch",
                executorLabel: "Apple Watch"
            )
            XCTFail("Expected 403 for Watch approval of cluster_share")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 403)
        }
        XCTAssertEqual(broker.card(id: card.id)?.state, .pending)
        XCTAssertEqual(c.host.withKernel { $0.settingsRevision }, revBefore)
    }

    func testMacApprovalRequiresTouchIDAndClearsStaleMemberWarnings() async throws {
        let member = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)
        await member.agent.beat()
        XCTAssertFalse((member.agent.membership?.steps[ClusterBundles.mcpKey] ?? []).isEmpty)

        ClusterShareApprovalCards.shared.sync(broker: broker)
        let card = try XCTUnwrap(openShareCards().first)
        let revBefore = c.host.withKernel { $0.settingsRevision } ?? 0

        // Declining Touch ID / Mac password refuses signing and leaves the card open & nonce intact.
        c.asked.removeAll()
        c.confirms = false
        do {
            _ = try await broker.approve(
                id: card.id,
                revision: card.revision,
                payloadDigest: card.payloadDigest,
                approvalNonce: card.approvalNonce,
                gesture: "mac_panel",
                executorLabel: "Cantrip Home Window"
            )
            XCTFail("Expected 403 when owner declines biometric prompt")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 403)
        }
        XCTAssertEqual(c.asked.count, 1)
        XCTAssertEqual(c.host.withKernel { $0.settingsRevision }, revBefore, "Never auto-sign when Touch ID is declined")
        let stillOpen = try XCTUnwrap(broker.card(id: card.id))
        XCTAssertEqual(stillOpen.state, .pending)
        XCTAssertEqual(stillOpen.approvalNonce, card.approvalNonce, "Nonce stays intact so the owner can retry")

        // Confirming Touch ID signs and pushes the head:true bundle; member warnings clear on next beat.
        c.confirms = true
        let done = try await broker.approve(
            id: card.id,
            revision: card.revision,
            payloadDigest: card.payloadDigest,
            approvalNonce: card.approvalNonce,
            gesture: "mac_panel",
            executorLabel: "Cantrip Home Window"
        )
        XCTAssertEqual(done.state, .succeeded)
        XCTAssertEqual(c.asked.count, 2)
        XCTAssertGreaterThan(c.host.withKernel { $0.settingsRevision } ?? 0, revBefore)
        XCTAssertTrue(ClusterSettings.share().isEmpty)

        await member.agent.beat()
        let afterSteps = member.agent.membership?.steps[ClusterBundles.mcpKey] ?? []
        XCTAssertTrue(afterSteps.isEmpty, "Upgrading mcp.servers to head:true must clear member sign-in warnings: \(afterSteps)")
    }

    func testPhoneApprovalRequiresVerifiedProofAndWorksEndToEndOverHTTP() async throws {
        let member = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let card = try XCTUnwrap(openShareCards().first)
        let revBefore = c.host.withKernel { $0.settingsRevision } ?? 0

        // Unverified phone gesture must be rejected directly by ActionBroker.
        do {
            _ = try await broker.approve(
                id: card.id,
                revision: card.revision,
                payloadDigest: card.payloadDigest,
                approvalNonce: card.approvalNonce,
                gesture: "phone",
                executorLabel: "Spoofed Phone",
                phoneProofVerified: false
            )
            XCTFail("Expected 403 for unverified phone proof")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 403)
        }
        XCTAssertEqual(c.host.withKernel { $0.settingsRevision }, revBefore)

        // End-to-end HTTP approval from an enrolled attested phone (Face ID + App Attest).
        let apple = TestAttestation()
        let adoption = ClusterAdoptionHost.shared
        let savedAdoption = (adoption.attest, adoption.notify)
        adoption.reset()
        adoption.attest.root = apple.root
        adoption.notify = { _, _ in }

        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let token = UUID().uuidString
        let port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        defer {
            server.stop()
            (adoption.attest, adoption.notify) = savedAdoption
            adoption.reset()
        }

        let deadline = Date().addingTimeInterval(10)
        while !server.isHTTPListenerReady {
            guard Date() < deadline else { return XCTFail("HTTP listener timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }

        func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
        }

        func attestJSON(_ a: PhoneAttestation) -> [String: Any] { ["nonce": a.nonce, "keyId": a.keyId, "object": a.object] }

        // Bare remote POST without proof is refused (403 needs-proof).
        let bare = try await call("POST", "actions/\(card.id.uuidString)/approve", [
            "revision": card.revision,
            "payloadDigest": card.payloadDigest,
        ])
        XCTAssertEqual(bare.status, 403)
        XCTAssertEqual(bare.json["code"] as? String, "needs-proof")

        // Enroll an attested phone (trusted by owner on the Mac) and approve with Face ID + App Attest proof.
        let phone = try await c.enroll()

        c.asked.removeAll()
        let cardChallenge = try await call("POST", "actions/\(card.id.uuidString)/challenge", ["signerId": phone.id])
        XCTAssertEqual(cardChallenge.status, 200)
        let cardNonce = try XCTUnwrap(cardChallenge.json["nonce"] as? String)
        let cardHost = try XCTUnwrap(cardChallenge.json["host"] as? String)
        let proofText = try ClusterText.phoneCard(
            host: cardHost, nonce: cardNonce, card: card.id.uuidString,
            revision: card.revision, digest: card.payloadDigest, shown: card.shown, signerId: phone.id
        )
        let approved = try await call("POST", "actions/\(card.id.uuidString)/approve", [
            "revision": card.revision,
            "payloadDigest": card.payloadDigest,
            "proof": [
                "signerId": phone.id,
                "signature": phone.sign(proofText),
                "attestation": attestJSON(apple.make(proofText, nonce: cardNonce)),
            ],
        ])
        XCTAssertEqual(approved.status, 200, "\(approved.json)")
        XCTAssertEqual(broker.card(id: card.id)?.state, .succeeded)
        XCTAssertTrue(c.asked.isEmpty, "Phone proof proved the owner remotely; Mac dialog not needed")
        XCTAssertGreaterThan(c.host.withKernel { $0.settingsRevision } ?? 0, revBefore)

        await member.agent.beat()
        XCTAssertTrue((member.agent.membership?.steps[ClusterBundles.mcpKey] ?? []).isEmpty)
    }

    func testDriftRefusesSigningUnreviewedBundleAndRaisesFreshCard() async throws {
        _ = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let staleCard = try XCTUnwrap(openShareCards().first)
        let revBefore = c.host.withKernel { $0.settingsRevision } ?? 0

        // Change servers AFTER the card was shown.
        c.servers.append(MCPServer(name: "gamma", url: "https://gamma.example/mcp", oauth: true, tools: ["list"]))
        ClusterSettings.forgetBundles()

        c.confirms = true
        do {
            _ = try await broker.approve(
                id: staleCard.id,
                revision: staleCard.revision,
                payloadDigest: staleCard.payloadDigest,
                approvalNonce: staleCard.approvalNonce,
                gesture: "mac_panel",
                executorLabel: "Cantrip Home Window"
            )
            XCTFail("Expected 409 drift refusal")
        } catch let error as ActionBrokerError {
            XCTAssertEqual(error.status, 409)
        }
        XCTAssertEqual(c.host.withKernel { $0.settingsRevision }, revBefore, "Drifted unreviewed bundle must never be signed")
        XCTAssertEqual(broker.card(id: staleCard.id)?.state, .cancelled)
        XCTAssertEqual(broker.card(id: staleCard.id)?.detail, ClusterShareApprovalCards.replaced)

        let fresh = try XCTUnwrap(openShareCards().first)
        XCTAssertNotEqual(fresh.id, staleCard.id)
        let freshPreview = fresh.payload.previewLines(kind: .clusterShare).joined(separator: "\n")
        XCTAssertTrue(freshPreview.contains("gamma"), freshPreview)
    }

    func testOwnerCancelSuppressesSameFingerprintUntilDiffChangesAndDevicesShareCancelsCard() async throws {
        _ = try await c.join()
        try seedPreHeadMCPBundle(in: c.host)
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let first = try XCTUnwrap(openShareCards().first)

        // Owner cancels: same fingerprint must not re-nag.
        _ = try broker.cancel(id: first.id, actor: "human_ui")
        XCTAssertTrue(openShareCards().isEmpty)
        ClusterShareApprovalCards.shared.sync(broker: broker)
        XCTAssertTrue(openShareCards().isEmpty, "Declined fingerprint must stay suppressed")

        // When settings change further (new fingerprint), a fresh card surfaces.
        c.servers.append(MCPServer(name: "delta", url: "https://delta.example/mcp", oauth: true, tools: ["run"]))
        ClusterSettings.forgetBundles()
        ClusterShareApprovalCards.shared.sync(broker: broker)
        let second = try XCTUnwrap(openShareCards().first)
        XCTAssertNotEqual(second.id, first.id)

        // Approving via Settings › Devices (`cluster.share`) automatically cancels the open Home card.
        c.confirms = true
        _ = try await c.post(["action": "cluster.share"], local: true)
        XCTAssertTrue(openShareCards().isEmpty)
        let cancelled = try XCTUnwrap(broker.card(id: second.id))
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertEqual(cancelled.detail, ClusterShareApprovalCards.alreadyShared)
    }
}
