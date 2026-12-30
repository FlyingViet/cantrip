import XCTest
@testable import Cantrip

final class FamiliarAtmosphereXCTests: XCTestCase {
    // MARK: - Tier 2 Live Inline Widgets

    func testLiveDeliveryFlightAndSmartHomeWidgetsBuildVerifiedCards() {
        let deliveryJSON = """
        {"restaurant":"Corner Ramen","status":"Driver on the way","eta":"12 min","driver":"Alex M.","orderId":"ORD-4821"}
        """
        let delivery = LiveDeliveryCards.card(from: deliveryJSON, toolName: "mcp__delivery__uber_eats_track_order")
        XCTAssertNotNil(delivery)
        XCTAssertEqual(delivery?.type, "delivery")
        XCTAssertTrue(delivery?.blocks.contains(where: { $0.type == "strip" }) == true)
        XCTAssertTrue(delivery?.blocks.contains(where: { $0.type == "stat" && $0.stat?.value == "12 min" }) == true)

        let flightJSON = """
        {"flight":"AC754","origin":"SFO","destination":"YYZ","status":"On Time","terminal":"2","gate":"D14","countdown":"1h 45m"}
        """
        let flight = LiveFlightStatusCards.card(from: flightJSON)
        XCTAssertNotNil(flight)
        XCTAssertEqual(flight?.type, "flight")
        XCTAssertTrue(flight?.blocks.contains(where: { $0.type == "badges" && ($0.badges ?? []).contains(where: { $0.text == "Gate D14" }) }) == true)

        let haJSON = """
        {"entities":[{"entity_id":"light.living_room","state":"on","attributes":{"friendly_name":"Living Room Lights"}},{"entity_id":"climate.main","state":"70","attributes":{"friendly_name":"Thermostat","unit_of_measurement":"°F"}}]}
        """
        let smartHome = SmartHomeCards.card(from: haJSON)
        XCTAssertNotNil(smartHome)
        XCTAssertEqual(smartHome?.type, "smart_home")
        XCTAssertEqual(smartHome?.blocks.last?.items?.count, 2)
    }

    func testFamiliarWidgetBlockVerifiesNumbersAgainstCitedToolOutput() {
        var activity = ToolActivity(id: "act-1", title: "Track package", toolName: "mcp__delivery__track_package", state: .succeeded, fileChanges: [])
        activity.output = #"{"carrier":"UPS","eta":"Tomorrow 2 PM","stops":3}"#

        var validReply = """
        Your package is moving smoothly.
        ```cantrip-widget
        {"title":"Package Tracker","widgetKind":"delivery","cite":{"tool":"mcp__delivery__track_package"},"blocks":[{"type":"stat","stat":{"value":"Tomorrow 2 PM","label":"ETA"}}]}
        ```
        """
        let checked = FamiliarWidgetBlock.extractAndVerify(from: &validReply, activities: [activity])
        XCTAssertNotNil(checked.card)
        XCTAssertEqual(checked.card?.type, "delivery")
        XCTAssertEqual(validReply, "Your package is moving smoothly.")

        var hallucinatedReply = """
        Check this out.
        ```cantrip-widget
        {"title":"Package Tracker","widgetKind":"delivery","cite":{"tool":"mcp__delivery__track_package"},"blocks":[{"type":"stat","stat":{"value":"99999 min","label":"ETA"}}]}
        ```
        """
        let rejected = FamiliarWidgetBlock.extractAndVerify(from: &hallucinatedReply, activities: [activity])
        XCTAssertNil(rejected.card)
        XCTAssertFalse(rejected.unshown.isEmpty)
    }

    // MARK: - Tier 3 Inline Live Canvases & Strict Offline CSP Validation

    func testInlineCanvasExtractionSecurityAndStreamingHide() {
        var reply = """
        Here is an interactive trip budget mixer:
        ```cantrip-canvas
        {"title":"Trip Budget Mixer","subtitle":"Adjust daily targets","kind":"calculator","icon":"slider.horizontal.3","accent":"#A855F7","heightHint":300,"html":"<div class='atm-card'><h3>Budget</h3><input type='range' min='50' max='500'></div>","css":".atm-card{padding:12px}","js":"console.log('ready');","initialState":{"daily":180}}
        ```
        """
        let visibleStreaming = CantripHomeProtocol.visibleText(reply, streaming: true)
        XCTAssertEqual(visibleStreaming, "Here is an interactive trip budget mixer:")

        let partialStreaming = "Here is a mixer:\n```cantrip-canvas\n{\"title\":\"Trip"
        XCTAssertEqual(CantripHomeProtocol.visibleText(partialStreaming, streaming: true), "Here is a mixer:")

        let canvases = InlineCanvasBlock.extract(from: &reply)
        XCTAssertEqual(canvases.count, 1)
        XCTAssertEqual(canvases[0].title, "Trip Budget Mixer")
        XCTAssertEqual(canvases[0].heightHint, 300)
        XCTAssertEqual(reply, "Here is an interactive trip budget mixer:")

        // Reject external network / script src / iframe / javascript: URLs.
        let dangerousPayloads: [String] = [
            "<script src='https://evil.example/a.js'></script>",
            "<iframe src='https://evil.example'></iframe>",
            "<div onclick='fetch(\"https://evil.example\")'>tap</div>",
            "<a href='javascript:alert(1)'>click</a>",
            "<link rel='stylesheet' href='https://evil.example/x.css'>",
        ]
        for html in dangerousPayloads {
            let proposal = InlineCanvasProposal(title: "Unsafe", html: html)
            XCTAssertNil(InlineCanvasValidation.validate(proposal), "Must reject dangerous canvas HTML: \(html)")
        }

        // Defensively neutralize closing script tags inside JS.
        let scriptClose = InlineCanvasProposal(
            title: "Safe JS",
            html: "<div>ok</div>",
            js: "const s = '</script><script>alert(1)';"
        )
        let validated = InlineCanvasValidation.validate(scriptClose)
        XCTAssertNotNil(validated)
        XCTAssertFalse(validated!.js.lowercased().contains("</script"))
    }

    // MARK: - Live Space Metrics (Zero Fake Data)

    func testSpaceLiveMetricsExtractsRealStateAndNeverFabricates() {
        let emptySpace = HomeSpace(
            id: UUID(),
            name: "Blank",
            pinned: true,
            bundle: HomeSpaceBundle(html: "<div>hi</div>", css: "", js: "", revision: UUID()),
            state: [:],
            stateRevision: UUID(),
            data: [:],
            actions: [],
            refresh: nil,
            fetched: [:],
            createdAt: Date(),
            updatedAt: Date()
        )
        let emptyHeadline = SpaceLiveMetrics.extract(from: emptySpace)
        XCTAssertNil(emptyHeadline.value)
        XCTAssertNil(emptyHeadline.badge)

        var checklistSpace = emptySpace
        checklistSpace.state = [
            "items": .array([
                .object(["title": .string("Passport"), "packed": .bool(true)]),
                .object(["title": .string("Charger"), "packed": .bool(true)]),
                .object(["title": .string("Jacket"), "packed": .bool(false)]),
            ]),
        ]
        let checklistHeadline = SpaceLiveMetrics.extract(from: checklistSpace)
        XCTAssertEqual(checklistHeadline.value, "2/3")
        XCTAssertEqual(checklistHeadline.label, "completed")
    }

    // MARK: - Mascot Team Group Chat (Zero-Token Quiet Agents + Bounded 2 Hops)

    @MainActor
    func testTeamRoomZeroTokenQuietAgentsBoundedHopsAndSharedContext() async throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("team-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tmp = tmpDir.appendingPathComponent("familiar-team.json")

        let ops = SpecialistAgent(name: "Ops Lead", subtitle: "Metrics", icon: "waveform", accent: "#8B5CF6", mascotID: "bear")
        let growth = SpecialistAgent(name: "Growth", subtitle: "Campaigns", icon: "sparkles", accent: "#FB923C", mascotID: "shiba")
        let finance = SpecialistAgent(name: "Finance Coach", subtitle: "Budget", icon: "creditcard", accent: "#34D399", mascotID: "owl")
        let travel = SpecialistAgent(name: "Travel", subtitle: "Trips", icon: "airplane", accent: "#38BDF8", mascotID: "otter")
        let allAgents = [ops, growth, finance, travel]

        let store = FamiliarTeamStore(fileURL: tmp)
        // Only ops, growth, finance are speaking; travel is quiet (must consume 0 tokens!).
        let room = try store.createRoom(
            name: "Launch Room",
            subtitle: "Campaign planning",
            memberAgentIDs: allAgents.map(\.id),
            speakingAgentIDs: [ops.id, growth.id, finance.id]
        )

        var invokedIDs: [UUID] = []
        store.agentResponder = { agent, _, _ in
            invokedIDs.append(agent.id)
            if agent.id == ops.id {
                return """
                Saves are up 2.1x and crash rate is 0% — clean window to promote.
                ```shared-context
                {"chipLabel":"Shared analytics · 2 metrics","title":"Launch Metrics","sources":["analytics"],"metrics":[{"key":"Saves velocity","value":"2.1x","tone":"positive"},{"key":"Crash rate","value":"0%","tone":"positive"}]}
                ```
                """
            }
            if agent.id == growth.id {
                return "Let's put $250 behind the weekend reel for 48h. @Finance, budget clear?"
            }
            return "Clear — $380 left in promo budget, leaving $130 buffer."
        }

        let updated = try await store.postUserMessage(
            roomID: room.id,
            text: "Should we boost the weekend reel today?",
            agents: allAgents
        )

        // Travel was quiet so it must never have been invoked (zero tokens).
        XCTAssertFalse(invokedIDs.contains(travel.id))
        XCTAssertEqual(invokedIDs, [ops.id, growth.id, finance.id])

        // Check shared context chip extraction, reply quotes, and Familiar consensus bubble.
        let opsBubble = updated.messages.first(where: { $0.senderAgentID == ops.id })
        XCTAssertEqual(opsBubble?.sharedContext?.metrics.count, 2)
        XCTAssertEqual(opsBubble?.sharedContext?.chipLabel, "Shared analytics · 2 metrics")

        let growthBubble = updated.messages.first(where: { $0.senderAgentID == growth.id })
        XCTAssertEqual(growthBubble?.replyToAuthor, "Ops Lead")

        let consensus = updated.messages.last
        XCTAssertEqual(consensus?.senderKind, .familiarConsensus)
        XCTAssertTrue(consensus?.actions.contains(where: { $0.kind == "approve" }) == true)
        XCTAssertTrue(consensus?.actions.contains(where: { $0.kind == "keep_discussing" }) == true)

        // Verify quiet/muted agent toggling works cleanly.
        let afterMute = try store.setMascotPresence(roomID: room.id, agentID: finance.id, speaking: false, muted: true)
        XCTAssertTrue(afterMute.mutedAgentIDs.contains(finance.id))
        XCTAssertFalse(afterMute.speakingAgentIDs.contains(finance.id))
    }

    // MARK: - Plug-and-Play Connect (Zero-Exposure Secrets & Per-Mascot Enforcement)

    @MainActor
    func testConnectValidationZeroExposureSecretsAndPerMascotPermissions() throws {
        // SSRF / non-HTTPS / RFC1918 / CGNAT / embedded-credentials checks
        func ipURL(_ octets: [Int]) -> String { "https://\(octets.map(String.init).joined(separator: "."))/mcp" }
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("http://api.example.com/mcp", resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("https://169.254.169.254/latest/meta-data", resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("https://localhost:8080/mcp", resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(ipURL([10, 0, 0, 1]), resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(ipURL([172, 16, 0, 1]), resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(ipURL([192, 168, 1, 1]), resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(ipURL([100, 64, 0, 1]), resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(ipURL([203, 0, 113, 10]), resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("https://[2001:db8::1]/mcp", resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("https://[::ffff:127.0.0.1]/mcp", resolveDNS: false))
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL("https://nonexistent.invalid/mcp", resolveDNS: true))
        var embeddedCreds = URLComponents(string: "https://api.example.com/mcp")!
        embeddedCreds.user = "demo"
        embeddedCreds.password = "secret"
        XCTAssertThrowsError(try FamiliarConnectValidation.validateEndpointURL(embeddedCreds.string!, resolveDNS: false))
        XCTAssertNoThrow(try FamiliarConnectValidation.validateEndpointURL("https://api.example.com/v1/mcp", resolveDNS: false))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("connect-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ruleLib = SharedRuleLibrary(fileURL: tmpDir.appendingPathComponent("rules.json"))
        let agentStore = SpecialistAgentStore(fileURL: tmpDir.appendingPathComponent("agents.json"), ruleLibrary: ruleLib)
        let agent = try agentStore.create(SpecialistAgentCreateInput(name: "Finance Coach", subtitle: "Ledger"))
        let untouchedAgent = try agentStore.create(SpecialistAgentCreateInput(name: "Travel Planner", subtitle: "Trips"))

        let memSecrets = MCPSecrets.Store.memory()
        let hub = MCPServerHub(snapshot: MCPRegistry.Snapshot())
        // Lists of this test's own: the default is the one in the home that every test shares.
        let saveList: (MCPRegistry.Snapshot) throws -> Void = { try MCPRegistry.save($0, to: tmpDir.appendingPathComponent("servers.json")) }
        hub.registrySave = saveList

        let secretToken = "sk-test-never-expose-987654"
        let req = FamiliarConnectAddRequest(
            name: "finance-ledger",
            kind: "api_key",
            url: "https://ledger.example.com/api",
            authMode: "bearer",
            headerName: "Authorization",
            secretValue: secretToken,
            envKey: nil,
            defaultAgentIDs: [agent.id],
            permissionMode: .readOnly
        )

        let added = try FamiliarConnectService.addConnection(req, hub: hub, secrets: memSecrets, agentStore: agentStore, resolveDNS: false)
        XCTAssertEqual(added.name, "finance-ledger")
        XCTAssertEqual(added.secretHeaders, ["Authorization"])
        XCTAssertEqual(try memSecrets.string(MCPSecrets.headerAccount("finance-ledger", "Authorization")), "Bearer \(secretToken)")

        // Untouched personal agents must receive an explicit deny guardrail so they cannot inherit the new server.
        let untouchedUpdated = try XCTUnwrap(agentStore.agent(id: untouchedAgent.id))
        XCTAssertEqual(untouchedUpdated.connectPermissions?["finance-ledger"], "off")
        XCTAssertTrue(untouchedUpdated.customRules.contains(where: { $0.origin == "connect:finance-ledger" && $0.guardrailSpec?.effect == .deny }))

        // Post-registry fault-injection rollback test (with importedAt != nil so backend sync runs):
        // block agentStore persistence AFTER Keychain, registry, and backend sync succeed, proving
        // secrets, registry, backend sync, and agents all roll back cleanly.
        var seededSnap = MCPRegistry.Snapshot()
        seededSnap.importedAt = Date()
        let rollbackHub = MCPServerHub(snapshot: seededSnap)
        rollbackHub.registrySave = saveList
        var syncedServerSnapshots: [[String]] = []
        rollbackHub.backendSync = { snap in
            syncedServerSnapshots.append(snap.servers.map(\.name))
        }
        let rollbackSecrets = MCPSecrets.Store.memory()
        let failingAgentStore = SpecialistAgentStore(fileURL: tmpDir.appendingPathComponent("agents-rb.json"), ruleLibrary: ruleLib)
        let rbAgent = try failingAgentStore.create(SpecialistAgentCreateInput(name: "Ops Lead", subtitle: "Ops"))
        try FileManager.default.removeItem(at: failingAgentStore.fileURL)
        try FileManager.default.createDirectory(at: failingAgentStore.fileURL, withIntermediateDirectories: true)

        let rbReq = FamiliarConnectAddRequest(
            name: "rollback-svc",
            kind: "api_key",
            url: "https://svc.example.com/api",
            authMode: "bearer",
            headerName: "Authorization",
            secretValue: "tok-must-rollback",
            envKey: nil,
            defaultAgentIDs: [rbAgent.id],
            permissionMode: .readOnly
        )
        XCTAssertThrowsError(try FamiliarConnectService.addConnection(rbReq, hub: rollbackHub, secrets: rollbackSecrets, agentStore: failingAgentStore, resolveDNS: false))
        XCTAssertNil(rollbackHub.server("rollback-svc"), "MCP registry must roll back on agent permission persistence failure")
        XCTAssertEqual(syncedServerSnapshots, [["rollback-svc"], []], "Backend sync must be rolled back to prior empty server list")
        XCTAssertNil(try rollbackSecrets.string(MCPSecrets.headerAccount("rollback-svc", "Authorization")), "Keychain secret must roll back on agent permission persistence failure")
        XCTAssertNil(failingAgentStore.agent(id: rbAgent.id)?.connectPermissions?["rollback-svc"], "In-memory agent permissions must remain unchanged on persistence failure")

        // Also verify forward-sync failure + failed restoration surfaces restoration errors AND rolls back Keychain secrets.
        let forwardFailHub = MCPServerHub(snapshot: seededSnap)
        forwardFailHub.registrySave = saveList
        forwardFailHub.backendSync = { _ in throw URLError(.cannotWriteToFile) }
        XCTAssertThrowsError(try FamiliarConnectService.addConnection(rbReq, hub: forwardFailHub, secrets: rollbackSecrets, agentStore: failingAgentStore, resolveDNS: false)) { err in
            XCTAssertTrue(String(describing: err).contains("restoration encountered errors"))
        }
        XCTAssertNil(forwardFailHub.server("rollback-svc"))
        XCTAssertNil(try rollbackSecrets.string(MCPSecrets.headerAccount("rollback-svc", "Authorization")))

        // Reject inline secret when authMode is none or oauth.
        let badNone = FamiliarConnectAddRequest(
            name: "no-auth", kind: "mcp_remote", url: "https://api.example.com/mcp",
            authMode: "none", headerName: nil, secretValue: "should-reject", envKey: nil, defaultAgentIDs: nil, permissionMode: nil
        )
        XCTAssertThrowsError(try FamiliarConnectService.addConnection(badNone, hub: hub, secrets: memSecrets, agentStore: agentStore, resolveDNS: false))

        // Payload must NEVER leak the secret token or raw header value.
        let payload = FamiliarConnectService.payload(hub: hub, agentStore: agentStore, manager: nil)
        let data = try JSONSerialization.data(withJSONObject: payload)
        let jsonString = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(jsonString.contains(secretToken))
        XCTAssertTrue(jsonString.contains("credentialsConfigured"))

        // Verify per-mascot permission wrote a real enforced guardrail rule on the agent.
        let updatedAgent = try XCTUnwrap(agentStore.agent(id: agent.id))
        XCTAssertEqual(updatedAgent.connectPermissions?["finance-ledger"], "readOnly")
        XCTAssertTrue(updatedAgent.customRules.contains(where: { $0.origin == "connect:finance-ledger" && $0.guardrailSpec?.preset == .readOnlyMCP }))

        // Switching to askBeforeActing replaces the readOnly guardrail with an ask guardrail.
        let askAgent = try FamiliarConnectService.setAgentPermission(
            agentID: agent.id,
            serverName: "finance-ledger",
            mode: .askBeforeActing,
            agentStore: agentStore
        )
        XCTAssertEqual(askAgent.connectPermissions?["finance-ledger"], "askBeforeActing")
        XCTAssertTrue(askAgent.customRules.contains(where: { $0.origin == "connect:finance-ledger" && $0.guardrailSpec?.effect == .ask }))

        // Turning a connection Off installs an explicit deny guardrail so emptying allowedMCPServers never becomes unrestricted.
        let offAgent = try FamiliarConnectService.setAgentPermission(
            agentID: agent.id,
            serverName: "finance-ledger",
            mode: .off,
            agentStore: agentStore
        )
        XCTAssertEqual(offAgent.connectPermissions?["finance-ledger"], "off")
        XCTAssertTrue(offAgent.customRules.contains(where: { $0.origin == "connect:finance-ledger" && $0.guardrailSpec?.effect == .deny }))
    }
}
