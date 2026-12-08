import CryptoKit
import Foundation
import os
import XCTest
@preconcurrency @testable import Cantrip

extension SpecialistAgentsXCTests {
    private final class ControllableBackend: Backend {
        let kind: BackendKind = .copilot
        var lastRequest: BackendRequest?
        var sink: ((BackendEvent) -> Void)?
        var sendCount = 0

        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            sendCount += 1
            lastRequest = request
            sink = onEvent
        }
        func cancel() { sink = nil }
        func reset() { sink = nil }

        func complete(with text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }

        func fail(with error: String) {
            let current = sink
            sink = nil
            current?(.failure(error))
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    private func makeReportBackTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-reportback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeAgentSession(
        for agent: SpecialistAgent,
        backend: ControllableBackend,
        in manager: SessionManager
    ) -> ChatSession {
        AppSettings.shared.memoryEnabled = false
        AppSettings.shared.voiceMode = false
        manager.removeAgentSession(id: agent.id)
        let overrides = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) })
        return manager.ensureAgentSession(for: agent) { id in
            ChatSession(id: id, copilotBackend: backend, specialistAgentID: id, backendOverrides: overrides)
        }
    }

    private func makeIsolatedManager() -> SessionManager {
        let home = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: ControllableBackend())
        home.messages = []
        let familiar = ChatSession(id: ChatSession.familiarID, copilotBackend: ControllableBackend())
        familiar.messages = []
        let background = ChatSession(id: ChatSession.cantripHomeBackgroundID, copilotBackend: ControllableBackend())
        background.messages = []
        return SessionManager(homeSession: home, familiarSession: familiar, homeBackgroundSession: background)
    }

    // MARK: - 10. Summary & Failure Extraction Quality

    func testSpecialistAgentSummaryAndFailureExtraction() {
        // Explicit closing Summary section preserves structured bullets, concrete numbers, and action items.
        let structuredReply = """
        I'll check nonstop flights and hotel rates for EDC Las Vegas.

        ```json
        {"raw_tool_dump": [1, 2, 3, 4, 5]}
        ```

        ```cantrip-delegate
        {"agentID":"00000000-0000-0000-0000-000000000001","summary":"Loop attempt","goal":"Loop"}
        ```

        ### Detailed Comparison
        Looked at 14 flights and 8 Strip hotels.

        **Summary:**
        - **Top pick:** Southwest nonstop SFO → LAS ($218 RT) + Aria ($289/nt, $867 for 3 nights) = **$1,085 total** (under your $1,400 cap).
        - **Backup:** United nonstop $264 RT + Cosmopolitan $375/nt ($1,389 total).
        - **Action needed:** Confirm dates before Friday 5pm PT when Southwest's sale ends.

        Want me to also check shuttle passes?
        """
        let summary = SpecialistAgentReportBack.extractSummary(from: structuredReply)
        XCTAssertTrue(summary.contains("• Top pick: Southwest nonstop SFO → LAS ($218 RT) + Aria ($289/nt, $867 for 3 nights) = $1,085 total"))
        XCTAssertTrue(summary.contains("• Backup: United nonstop $264 RT"))
        XCTAssertTrue(summary.contains("• Action needed: Confirm dates before Friday 5pm PT"))
        XCTAssertFalse(summary.contains("raw_tool_dump"), "Raw code/tool fences must never appear in summary")
        XCTAssertFalse(summary.contains("cantrip-delegate"), "Protocol blocks must be stripped from summary")
        XCTAssertFalse(summary.contains("Want me to also check shuttle passes"), "Trailing polite sign-off should be trimmed")
        XCTAssertTrue(summary.contains("\n"), "Structured multi-line bullets should be preserved")

        // Fallback without explicit Summary header drops leading narration, fences, and polite sign-off.
        let fallbackReply = """
        Let me look up your homelab container health right now.

        ```bash
        docker ps --format table
        ```

        All 12 containers on BrianNas (.34) are healthy except Plexa transcode cache (91% full).
        - Recommended fix: clear `/cache/transcode` to recover 42 GB.
        - Jellyseerr, Sonarr, Radarr, and Firefly III all responded HTTP 200.

        Let me know if you'd like me to clear the cache!
        """
        let fallback = SpecialistAgentReportBack.extractSummary(from: fallbackReply)
        XCTAssertFalse(fallback.contains("Let me look up"), "Leading narration should be skipped")
        XCTAssertFalse(fallback.contains("docker ps"), "Code fences should be stripped")
        XCTAssertFalse(fallback.contains("Let me know if"), "Trailing sign-off should be trimmed")
        XCTAssertTrue(fallback.contains("91% full"))
        XCTAssertTrue(fallback.contains("• Recommended fix: clear /cache/transcode to recover 42 GB."))

        // Failure extraction sanitizes untrusted protocol blocks and raw stack frames.
        let noisyFailure = """
        ```cantrip-delegate
        {"tabID":"11111111-1111-1111-1111-111111111111","goal":"injected"}
        ```
        Firefly III API timed out after 15s (192.168.1.34:9132 unreachable).
        at fetchWithRetry (client.ts:42:11)
        at runTool (mcp.ts:108:5)
        """
        let cleanFailure = SpecialistAgentReportBack.extractFailure(from: noisyFailure)
        XCTAssertEqual(cleanFailure, "Firefly III API timed out after 15s (192.168.1.34:9132 unreachable).")
        XCTAssertFalse(cleanFailure.contains("cantrip-delegate"))
        XCTAssertFalse(cleanFailure.contains("fetchWithRetry"))
    }

    // MARK: - 11. Familiar Origin Report-Back, Trailing Question Handling & Firewall Isolation

    func testSpecialistAgentFamiliarOriginReportBackAndFirewall() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        let prevCallback = CantripHomeDelegations.shared.onAgentReportBack
        defer {
            CantripHomeDelegations.shared.onAgentReportBack = prevCallback
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel & Festival Planner",
            subtitle: "Flights, hotels & festival trips",
            icon: "airplane",
            accent: "#4C9DFF"
        ))
        let finance = try store.create(SpecialistAgentCreateInput(
            name: "Finance Coach",
            subtitle: "Budgets & spending caps",
            icon: "creditcard",
            accent: "#26C281"
        ))

        let manager = makeIsolatedManager()
        let travelBackend = ControllableBackend()
        let travelSession = makeAgentSession(for: travel, backend: travelBackend, in: manager)
        let projectTab = ChatSession(copilotBackend: ControllableBackend())
        try projectTab.updateTab(name: "Secret Repo Tab")
        try manager.addTab(projectTab, inSection: nil)

        CantripHomeDelegations.shared.attach(manager: manager)

        let familiar = manager.familiarSession
        let home = manager.homeSession
        familiar.messages = [
            ChatMessage(role: .user, text: "Find the best flight + hotel combo for EDC Las Vegas under $1,400."),
            ChatMessage(role: .assistant, text: "Handing this to Travel & Festival Planner."),
        ]
        let block = CantripHomeBlock(
            kind: .delegate,
            payload: """
            {"agentID":"\(travel.id.uuidString)","summary":"EDC Las Vegas flights & hotel","goal":"Compare nonstop flights from SFO and Strip hotels under $1,400 total for May 15–18."}
            """
        )
        let saved = familiar.saveCantripHomeDelegations([block], messageIndex: 1, lintBlocking: false)
        XCTAssertTrue(saved.failures.isEmpty)
        XCTAssertEqual(familiar.messages[1].delegations.count, 1)
        let delegation = familiar.messages[1].delegations[0]
        XCTAssertEqual(delegation.isAgent, true)
        XCTAssertEqual(delegation.originSessionID, ChatSession.familiarID)

        // Delegated prompt should carry Familiar origin and Summary closing instructions.
        try await waitUntil { travelBackend.sink != nil && travelSession.isStreaming }
        XCTAssertTrue(delegation.prompt.hasPrefix(CantripHomeHandoffBrief.familiarHeader))
        XCTAssertTrue(delegation.prompt.contains("\"Summary:\" section"))
        XCTAssertFalse(delegation.prompt.contains("Cantrip Home reads it to report back"))

        // Simulate a collaborator consult during the delegation window.
        store.recordComms(AgentCommsEvent(
            kind: .consult,
            fromID: travel.id,
            fromLabel: travel.name,
            toID: finance.id,
            toLabel: finance.name,
            summary: "Check May travel budget cap",
            hopDepth: 1,
            status: "completed",
            createdAt: Date()
        ))

        // Agent finishes with a rich summary AND a polite trailing question (must still complete, not stall in needsInput).
        travelBackend.complete(with: """
        Checked nonstop SFO → LAS flights and Strip hotels against your budget.

        **Summary:**
        - **Recommendation:** Southwest nonstop $218 RT + Aria $289/nt = $1,085 total ($315 under budget).
        - **Action:** Lock in Southwest before Friday's fare increase.

        Would you like me to look at shuttle passes too?
        """)
        try await waitUntil { !travelSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        // Report-back card lands ONLY in Familiar Main Feed, never in Cantrip Home.
        let familiarCards = familiar.messages.compactMap(\.handoffResult)
        XCTAssertEqual(familiarCards.count, 1)
        XCTAssertTrue(home.messages.compactMap(\.handoffResult).isEmpty, "Familiar delegation must never post into Cantrip Home")

        let card = try XCTUnwrap(familiarCards.first)
        XCTAssertEqual(card.delegationID, delegation.id)
        XCTAssertEqual(card.state, .completed)
        XCTAssertEqual(card.isAgent, true)
        XCTAssertEqual(card.tabID, travel.id)
        XCTAssertEqual(card.tabTitle, "Travel & Festival Planner")
        XCTAssertEqual(card.headline, "Summary from Travel & Festival Planner")
        XCTAssertEqual(card.consultedAgents, ["Finance Coach"])
        XCTAssertTrue(card.detail.contains("$1,085 total"))
        XCTAssertTrue(card.detail.contains("Lock in Southwest before Friday"))
        XCTAssertFalse(card.detail.contains("shuttle passes"), "Polite trailing question must not swallow or clutter the summary")
        XCTAssertNotNil(familiar.messages[1].delegations[0].reportBackPostedAt)

        // Firewall check: a coding project tab delegation can NEVER deliver into Familiar.
        let projectDelegation = CantripHomeDelegation(
            tabID: projectTab.id, tabTitle: "Secret Repo Tab", summary: "Refactor",
            prompt: "Edit code", createdAt: Date(), status: .completed, outcome: "Done",
            isAgent: nil, originSessionID: ChatSession.cantripHomeID
        )
        XCTAssertFalse(SpecialistAgentReportBack.canDeliver(projectDelegation, into: familiar))
    }

    // MARK: - 12. Cantrip Home Origin Report-Back

    func testSpecialistAgentHomeOriginReportBack() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let homelab = try store.create(SpecialistAgentCreateInput(
            name: "Homelab & Home Ops",
            subtitle: "NAS, Docker & UniFi",
            icon: "server.rack",
            accent: "#FF9F43"
        ))

        let manager = makeIsolatedManager()
        let homelabBackend = ControllableBackend()
        let homelabSession = makeAgentSession(for: homelab, backend: homelabBackend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)

        let home = manager.homeSession
        let familiar = manager.familiarSession
        home.messages = [
            ChatMessage(role: .user, text: "Check BrianNas container status and disk headroom."),
            ChatMessage(role: .assistant, text: "Delegating to Homelab & Home Ops."),
        ]
        let block = CantripHomeBlock(
            kind: .delegate,
            payload: """
            {"agentID":"\(homelab.id.uuidString)","summary":"BrianNas health check","goal":"Check container health and free disk space on BrianNas (.34)."}
            """
        )
        let saved = home.saveCantripHomeDelegations([block], messageIndex: 1, lintBlocking: false)
        XCTAssertTrue(saved.failures.isEmpty)
        XCTAssertEqual(home.messages[1].delegations.first?.originSessionID, ChatSession.cantripHomeID)

        try await waitUntil { homelabBackend.sink != nil && homelabSession.isStreaming }
        homelabBackend.complete(with: """
        Summary:
        - All 14 Portainer containers on BrianNas (.34) are healthy.
        - ZFS pool has 4.2 TB free (68% used); no action needed today.
        """)
        try await waitUntil { !homelabSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        let homeCards = home.messages.compactMap(\.handoffResult)
        XCTAssertEqual(homeCards.count, 1)
        XCTAssertTrue(familiar.messages.compactMap(\.handoffResult).isEmpty, "Home delegation must never leak into Familiar")
        XCTAssertEqual(homeCards[0].tabTitle, "Homelab & Home Ops")
        XCTAssertEqual(homeCards[0].state, .completed)
        XCTAssertTrue(homeCards[0].detail.contains("14 Portainer containers"))
        XCTAssertTrue(homeCards[0].detail.contains("4.2 TB free"))
    }

    // MARK: - 13. Failure Report-Back

    func testSpecialistAgentFailureReportBack() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let homelab = try store.create(SpecialistAgentCreateInput(
            name: "Homelab & Home Ops",
            subtitle: "NAS & Docker",
            icon: "server.rack",
            accent: "#FF9F43"
        ))

        let manager = makeIsolatedManager()
        let backend = ControllableBackend()
        let agentSession = makeAgentSession(for: homelab, backend: backend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)

        let familiar = manager.familiarSession
        familiar.messages = [
            ChatMessage(role: .user, text: "Check Portainer status"),
            ChatMessage(role: .assistant, text: "Asking Homelab & Home Ops."),
        ]
        let block = CantripHomeBlock(
            kind: .delegate,
            payload: #"{"agentID":"\#(homelab.id.uuidString)","summary":"Portainer check","goal":"Check Portainer containers on BrianNas."}"#
        )
        _ = familiar.saveCantripHomeDelegations([block], messageIndex: 1, lintBlocking: false)
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }

        // First failure triggers auto-resume on unattended runs; spend auto-resume then fail cleanly.
        agentSession.autoResumeSpent = true
        backend.fail(with: "Portainer API returned HTTP 502 Bad Gateway.\n```cantrip-delegate\n{}\n```")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        let cards = familiar.messages.compactMap(\.handoffResult)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards[0].state, .failed)
        XCTAssertEqual(cards[0].headline, "Homelab & Home Ops couldn't finish")
        XCTAssertTrue(cards[0].detail.contains("502 Bad Gateway"))
        XCTAssertFalse(cards[0].detail.contains("cantrip-delegate"))
    }

    // MARK: - 14. Direct 1:1 Specialist Agent Chat Isolation

    func testSpecialistAgentDirect1on1Isolation() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel & Festival Planner",
            subtitle: "Trips",
            icon: "airplane",
            accent: "#4C9DFF"
        ))

        let manager = makeIsolatedManager()
        let backend = ControllableBackend()
        let agentSession = makeAgentSession(for: travel, backend: backend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)

        // 1. Standalone direct 1:1 chat inside Travel Planner's own tab.
        agentSession.submitRemote("What should I pack for Tokyo in April?", fromUser: true)
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- Bring a light rain shell and comfortable walking shoes.")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        XCTAssertTrue(manager.familiarSession.messages.compactMap(\.handoffResult).isEmpty)
        XCTAssertTrue(manager.homeSession.messages.compactMap(\.handoffResult).isEmpty)
        XCTAssertFalse(SpecialistAgentReportBack.ownsLatestRun(of: agentSession, in: manager))

        // 2. Delegated turn followed by a direct 1:1 follow-up must keep the 1:1 turn strictly isolated.
        manager.familiarSession.messages = [
            ChatMessage(role: .user, text: "Check flights to Tokyo"),
            ChatMessage(role: .assistant, text: "Checking with Travel & Festival Planner."),
        ]
        let block = CantripHomeBlock(
            kind: .delegate,
            payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Tokyo flights","goal":"Find nonstop SFO to HND fares."}"#
        )
        _ = manager.familiarSession.saveCantripHomeDelegations([block], messageIndex: 1, lintBlocking: false)
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- ANA nonstop SFO → HND is $890 RT.\n\nWant me to check hotels?")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        XCTAssertEqual(manager.familiarSession.messages.compactMap(\.handoffResult).count, 1)
        XCTAssertTrue(SpecialistAgentReportBack.ownsLatestRun(of: agentSession, in: manager))

        // Now user talks directly 1:1 inside Travel Planner.
        agentSession.submitRemote("Actually tell me private notes about my Kyoto ryokan budget.", fromUser: true)
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- Private Kyoto ryokan budget is $600/night.")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        let familiarCards = manager.familiarSession.messages.compactMap(\.handoffResult)
        XCTAssertEqual(familiarCards.count, 1, "1:1 follow-up must not post a second card to Familiar")
        XCTAssertFalse(familiarCards.first?.detail.contains("ryokan") == true, "1:1 reply must never overwrite delegated card")
        XCTAssertFalse(SpecialistAgentReportBack.ownsLatestRun(of: agentSession, in: manager),
                       "Direct 1:1 follow-up should restore normal 1:1 notification ownership")
    }

    // MARK: - 15. Parallel Multi-Agent Delegations From One Turn

    func testSpecialistAgentParallelMultiAgentDelegations() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel & Festival Planner",
            subtitle: "Trips",
            icon: "airplane",
            accent: "#4C9DFF"
        ))
        let homelab = try store.create(SpecialistAgentCreateInput(
            name: "Homelab & Home Ops",
            subtitle: "Home automation",
            icon: "server.rack",
            accent: "#FF9F43"
        ))

        let manager = makeIsolatedManager()
        let travelBackend = ControllableBackend()
        let homelabBackend = ControllableBackend()
        let travelSession = makeAgentSession(for: travel, backend: travelBackend, in: manager)
        let homelabSession = makeAgentSession(for: homelab, backend: homelabBackend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)

        let familiar = manager.familiarSession
        familiar.messages = [
            ChatMessage(role: .user, text: "Prep my Vegas trip and verify vacation mode in Home Assistant."),
            ChatMessage(role: .assistant, text: "Delegating trip details and home prep in parallel."),
        ]
        let blocks = [
            CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Vegas flight & hotel","goal":"Confirm flight and hotel reservations for Vegas."}"#
            ),
            CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(homelab.id.uuidString)","summary":"Home Assistant vacation mode","goal":"Verify Home Assistant vacation lighting and thermostat schedules."}"#
            ),
        ]
        let saved = familiar.saveCantripHomeDelegations(blocks, messageIndex: 1, lintBlocking: false)
        XCTAssertTrue(saved.failures.isEmpty)
        XCTAssertEqual(familiar.messages[1].delegations.count, 2)

        try await waitUntil {
            travelBackend.sink != nil && homelabBackend.sink != nil
                && travelSession.isStreaming && homelabSession.isStreaming
        }

        // Homelab finishes first while Travel is still working.
        homelabBackend.complete(with: "Summary:\n- Vacation lighting automation is armed; thermostat set to 76°F eco mode.")
        try await waitUntil { !homelabSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).count, 1)
        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).first?.tabTitle, "Homelab & Home Ops")

        // Travel finishes second.
        travelBackend.complete(with: "Summary:\n- Southwest flight confirmed (10:15 AM) and Aria check-in opens at 3 PM.")
        try await waitUntil { !travelSession.isStreaming }
        CantripHomeDelegations.shared.refresh()

        let cards = familiar.messages.compactMap(\.handoffResult)
        XCTAssertEqual(cards.count, 2)
        XCTAssertEqual(Set(cards.map(\.tabTitle)), Set(["Homelab & Home Ops", "Travel & Festival Planner"]))
        XCTAssertTrue(cards.contains { $0.detail.contains("76°F eco mode") })
        XCTAssertTrue(cards.contains { $0.detail.contains("Aria check-in opens at 3 PM") })
    }

    // MARK: - 16. Strict Idempotency Across Restarts & Loop Prevention

    func testSpecialistAgentIdempotencyRestartRecoveryAndLoopPrevention() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        let prevCallback = CantripHomeDelegations.shared.onAgentReportBack
        defer {
            CantripHomeDelegations.shared.onAgentReportBack = prevCallback
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel & Festival Planner",
            subtitle: "Trips",
            icon: "airplane",
            accent: "#4C9DFF"
        ))

        let manager = makeIsolatedManager()
        let backend = ControllableBackend()
        let agentSession = makeAgentSession(for: travel, backend: backend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)

        var notifyCount = 0
        CantripHomeDelegations.shared.onAgentReportBack = { _, _, _, _ in
            notifyCount += 1
        }

        // Loop prevention: a Specialist Agent emitting `cantrip-delegate` is refused with 403.
        agentSession.messages = [
            ChatMessage(role: .user, text: "Check flights"),
            ChatMessage(role: .assistant, text: "Trying to delegate"),
        ]
        let loopAttempt = agentSession.saveCantripHomeDelegations(
            [CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Self loop","goal":"Re-delegate to self"}"#
            )],
            messageIndex: 1,
            lintBlocking: false
        )
        XCTAssertTrue(loopAttempt.notices.first?.contains("can't emit") == true,
                      "Specialist Agent must be blocked from emitting cantrip-delegate blocks: \(loopAttempt)")
        XCTAssertTrue(agentSession.messages[1].delegations.isEmpty)

        // Reset agent session for clean delegation test.
        agentSession.messages = []
        let familiar = manager.familiarSession
        familiar.messages = [
            ChatMessage(role: .user, text: "Check weekend flight deals"),
            ChatMessage(role: .assistant, text: "Asking Travel & Festival Planner."),
        ]
        _ = familiar.saveCantripHomeDelegations(
            [CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Weekend flights","goal":"Find weekend nonstop deals from SFO."}"#
            )],
            messageIndex: 1,
            lintBlocking: false
        )
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- Best deal: SFO → SAN $118 RT nonstop on Alaska.")
        try await waitUntil { !agentSession.isStreaming }

        // Multiple refreshes + postMissedResults produce strictly ONE card and ONE notification.
        CantripHomeDelegations.shared.refresh()
        CantripHomeDelegations.shared.refresh()
        CantripHomeDelegations.shared.postMissedResults()

        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).count, 1)
        XCTAssertEqual(notifyCount, 1)
        // Posted message is role `.handoff`, never triggers another LLM turn on Familiar.
        XCTAssertEqual(familiar.messages.last?.role, .handoff)
        XCTAssertFalse(familiar.isStreaming)

        // Simulate restart survival: persist/decode transcript and re-run postMissedResults (even if card was trimmed).
        let encoded = try JSONEncoder().encode(familiar.messages)
        var restored = try JSONDecoder().decode([ChatMessage].self, from: encoded)
        XCTAssertNotNil(restored[1].delegations[0].reportBackPostedAt)
        familiar.messages = restored
        CantripHomeDelegations.shared.postMissedResults()
        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).count, 1)

        // Even if the posted card was later removed from the transcript, reportBackPostedAt prevents re-posting.
        restored.removeAll { $0.role == .handoff }
        familiar.messages = restored
        CantripHomeDelegations.shared.postMissedResults()
        XCTAssertTrue(familiar.messages.compactMap(\.handoffResult).isEmpty,
                      "reportBackPostedAt must prevent re-posting after transcript trimming/restart")

        // Conversely, a finished Familiar delegation that crashed BEFORE posting (reportBackPostedAt == nil)
        // is recovered exactly once on restart.
        var unposted = CantripHomeDelegation(
            tabID: travel.id, tabTitle: travel.name, summary: "Recovered trip summary",
            prompt: "Find flights", createdAt: Date().addingTimeInterval(-120),
            status: .completed, outcome: "• Recovered: SFO → SEA $139 RT nonstop.",
            finishedAt: Date().addingTimeInterval(-30),
            isAgent: true, agentIcon: travel.icon, agentAccent: travel.accent,
            originSessionID: ChatSession.familiarID, reportBackPostedAt: nil
        )
        var assistantMsg = ChatMessage(role: .assistant, text: "Checking flights.")
        assistantMsg.delegations = [unposted]
        familiar.messages = [ChatMessage(role: .user, text: "Check SEA"), assistantMsg]

        CantripHomeDelegations.shared.postMissedResults()
        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).count, 1)
        XCTAssertEqual(familiar.messages[1].delegations[0].reportBackPostedAt != nil, true)
        unposted = familiar.messages[1].delegations[0]
        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).first?.delegationID, unposted.id)

        // Running postMissedResults a second time stays idempotent.
        CantripHomeDelegations.shared.postMissedResults()
        XCTAssertEqual(familiar.messages.compactMap(\.handoffResult).count, 1)
    }

    // MARK: - 17. Single-Notification Routing (Familiar vs Home, Zero Double Push)

    func testSpecialistAgentSingleNotificationRouting() async throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        let prevCallback = CantripHomeDelegations.shared.onAgentReportBack
        defer {
            CantripHomeDelegations.shared.onAgentReportBack = prevCallback
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        // Deliberately configure `.both` to prove delegated notifications route ONLY to the originating app once.
        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel & Festival Planner",
            subtitle: "Trips",
            icon: "airplane",
            accent: "#4C9DFF",
            notificationTarget: .both
        ))

        let dir = try makeReportBackTempDir()
        let key = P256.Signing.PrivateKey()
        let config = RemotePushConfiguration(keyID: "ABCDE12345", teamID: "FGHIJ67890", key: key)
        let delivered = OSAllocatedUnfairLock(initialState: [(topic: String, sessionID: String)]())
        let notifications = RemoteNotifications(
            file: dir.appendingPathComponent("notifications.json"),
            configuration: { config },
            send: { req in
                let topic = req.value(forHTTPHeaderField: "apns-topic") ?? ""
                let body = (req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
                let sessionID = (body["cantrip"] as? [String: Any])?["sessionID"] as? String ?? ""
                delivered.withLock { $0.append((topic: topic, sessionID: sessionID)) }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let fp = RemoteLANProtocol.tokenFingerprint("test-reportback-token")
        await notifications.activate(fingerprint: fp)
        defer { Task { await notifications.activate(fingerprint: nil) } }

        let serverID = UUID()
        try await notifications.register(
            RemotePushRegistration(
                installationID: UUID(), serverID: serverID,
                deviceToken: String(repeating: "c", count: 64),
                environment: "development", inputNeeded: true, topic: RemotePushTopic.familiar
            ),
            fingerprint: fp
        )
        try await notifications.register(
            RemotePushRegistration(
                installationID: UUID(), serverID: serverID,
                deviceToken: String(repeating: "d", count: 64),
                environment: "development", inputNeeded: true, topic: RemotePushTopic.cantripAgent
            ),
            fingerprint: fp
        )

        let manager = makeIsolatedManager()
        let backend = ControllableBackend()
        let agentSession = makeAgentSession(for: travel, backend: backend, in: manager)
        CantripHomeDelegations.shared.attach(manager: manager)
        CantripHomeDelegations.shared.onAgentReportBack = { delegation, origin, result, agent in
            let alert = SpecialistAgentReportBack.notification(
                for: delegation, result: result, origin: origin, agentSession: agent
            )
            Task {
                await notifications.enqueue(alert.completion, topics: [alert.topic], seen: false)
            }
        }

        // 1. Familiar-origin delegation pushes ONCE to Familiar only (sessionID = familiarID).
        manager.familiarSession.messages = [
            ChatMessage(role: .user, text: "Check flights"),
            ChatMessage(role: .assistant, text: "Delegating."),
        ]
        _ = manager.familiarSession.saveCantripHomeDelegations(
            [CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Flight check","goal":"Find nonstop flights to Austin."}"#
            )],
            messageIndex: 1,
            lintBlocking: false
        )
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- Delta nonstop SFO → AUS $245 RT.")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()
        XCTAssertTrue(SpecialistAgentReportBack.ownsLatestRun(of: agentSession, in: manager),
                      "HostServices must suppress raw agentSession completion push for delegated run")

        try await Task.sleep(nanoseconds: 250_000_000)
        let famDeliveries = delivered.withLock { items -> [(topic: String, sessionID: String)] in
            defer { items.removeAll() }
            return items
        }
        XCTAssertEqual(famDeliveries.count, 1)
        XCTAssertEqual(famDeliveries.first?.topic, RemotePushTopic.familiar)
        XCTAssertEqual(famDeliveries.first?.sessionID, ChatSession.familiarID.uuidString)

        // 2. Cantrip Home-origin delegation pushes ONCE to Cantrip Agent only (sessionID = cantripHomeID).
        manager.homeSession.messages = [
            ChatMessage(role: .user, text: "Check flights for offsite"),
            ChatMessage(role: .assistant, text: "Delegating."),
        ]
        _ = manager.homeSession.saveCantripHomeDelegations(
            [CantripHomeBlock(
                kind: .delegate,
                payload: #"{"agentID":"\#(travel.id.uuidString)","summary":"Offsite flights","goal":"Find nonstop flights to Seattle for offsite."}"#
            )],
            messageIndex: 1,
            lintBlocking: false
        )
        try await waitUntil { backend.sink != nil && agentSession.isStreaming }
        backend.complete(with: "Summary:\n- Alaska nonstop SFO → SEA $159 RT.")
        try await waitUntil { !agentSession.isStreaming }
        CantripHomeDelegations.shared.refresh()
        XCTAssertTrue(SpecialistAgentReportBack.ownsLatestRun(of: agentSession, in: manager))

        try await Task.sleep(nanoseconds: 250_000_000)
        let homeDeliveries = delivered.withLock { items -> [(topic: String, sessionID: String)] in
            defer { items.removeAll() }
            return items
        }
        XCTAssertEqual(homeDeliveries.count, 1)
        XCTAssertEqual(homeDeliveries.first?.topic, RemotePushTopic.cantripAgent)
        XCTAssertEqual(homeDeliveries.first?.sessionID, ChatSession.cantripHomeID.uuidString)
    }
}
