import CryptoKit
import Foundation
import os
import XCTest
@preconcurrency @testable import Cantrip

@MainActor
final class SpecialistAgentsXCTests: XCTestCase {
    private final class MockOneShotRunner: OneShotRunning, @unchecked Sendable {
        var handler: @Sendable (OneShotPrompt, OneShotTarget) throws -> OneShotResult
        init(handler: @escaping @Sendable (OneShotPrompt, OneShotTarget) throws -> OneShotResult) {
            self.handler = handler
        }
        func run(_ prompt: OneShotPrompt, on target: OneShotTarget, timeout: TimeInterval) async throws -> OneShotResult {
            try handler(prompt, target)
        }
    }

    private final class StubBackend: Backend {
        let kind: BackendKind = .copilot
        var lastRequest: BackendRequest?
        var eventsToEmit: [BackendEvent] = [.textDelta("Completed."), .done]
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            lastRequest = request
            let events = eventsToEmit
            DispatchQueue.main.async {
                for event in events { onEvent(event) }
            }
        }
        func cancel() {}
        func reset() {}
    }

    override func tearDown() async throws {
        AgentDraftEngine.runnerOverride = nil
        TabAskChild.makeBackend = nil
        SpecialistAgentRuntimeRegistry.resetForTests()
        try await super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-specialist-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - 1. Stores, Persistence, Sync-on-Edit, Unlink-on-Delete, Promote

    func testRuleLibraryAndAgentsCRUDPersistenceSyncUnlinkPromote() throws {
        let dir = try makeTempDir()
        let rulesURL = dir.appendingPathComponent("rules.json")
        let agentsURL = dir.appendingPathComponent("agents.json")

        let library = SharedRuleLibrary(fileURL: rulesURL)
        let store = SpecialistAgentStore(fileURL: agentsURL, ruleLibrary: library)

        let safetyRule = try library.create(
            instruction: "Ask approval before spending, booking, or messaging anyone",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: true,
            guardrailSpec: AgentGuardrailSpec(preset: .approvalBeforeSpending)
        )
        let styleRule = try library.create(
            instruction: "Lead with one concise recommendation and short bullet tradeoffs",
            kind: .guidance,
            category: "style",
            enabled: true,
            autoAttachToNewAgents: false
        )

        // Creating an agent without explicit sharedRuleLinks auto-attaches autoAttachToNewAgents rules.
        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel Planner",
            subtitle: "Flights, points, packing & itineraries",
            icon: "airplane",
            accent: "#4C9DFF",
            expertise: "Handles trips, flights, and packing checklists.",
            customRules: [
                AgentCustomRule(instruction: "Prefer nonstop flights first", kind: .guidance, category: "travel", enabled: true),
            ],
            allowedMCPServers: ["personal", "seats_aero", "kiwi"]
        ))
        XCTAssertEqual(travel.sharedRuleLinks.map(\.ruleID), [safetyRule.id])
        XCTAssertEqual(travel.notificationTarget, .familiar)
        XCTAssertFalse(travel.canAccessCodingProjects)

        // Attach styleRule to Travel Planner with local pause override, and sync-on-edit.
        let updatedTravel = try store.update(id: travel.id, patch: SpecialistAgentPatch(
            sharedRuleLinks: [
                AgentRuleLink(ruleID: safetyRule.id, paused: false),
                AgentRuleLink(ruleID: styleRule.id, paused: true),
            ]
        ))
        let resolvedBefore = store.resolvedRules(for: updatedTravel)
        XCTAssertEqual(resolvedBefore.count, 3)
        XCTAssertEqual(resolvedBefore.first(where: { $0.sharedRuleID == styleRule.id })?.effectivelyActive, false)
        XCTAssertEqual(resolvedBefore.first(where: { $0.sharedRuleID == styleRule.id })?.locallyPaused, true)

        // Sync-on-edit: editing shared rule updates resolved rules for all linked agents immediately.
        _ = try library.update(id: safetyRule.id, instruction: "Always confirm before any payment or booking")
        let resolvedAfterEdit = store.resolvedRules(for: store.agent(id: travel.id)!)
        XCTAssertEqual(
            resolvedAfterEdit.first(where: { $0.sharedRuleID == safetyRule.id })?.instruction,
            "Always confirm before any payment or booking"
        )

        // Promote custom rule to Shared Rule Library.
        let customID = travel.customRules[0].id
        let promoted = try store.promoteCustomRule(agentID: travel.id, customRuleID: customID, autoAttachToNewAgents: true)
        XCTAssertEqual(promoted.agent.customRules.count, 0)
        XCTAssertTrue(promoted.agent.sharedRuleLinks.contains(where: { $0.ruleID == promoted.rule.id }))
        XCTAssertTrue(library.rules.contains(where: { $0.id == promoted.rule.id }))

        // Reload from disk verifies durable persistence.
        let reloadedLibrary = SharedRuleLibrary(fileURL: rulesURL)
        let reloadedStore = SpecialistAgentStore(fileURL: agentsURL, ruleLibrary: reloadedLibrary)
        XCTAssertEqual(reloadedLibrary.rules.count, 3)
        XCTAssertEqual(reloadedStore.agents.count, 1)
        XCTAssertEqual(reloadedStore.agents[0].name, "Travel Planner")

        // Unlink-on-delete removes the deleted shared rule from all agents.
        let unlinked = try reloadedLibrary.delete(id: safetyRule.id, agentStore: reloadedStore)
        XCTAssertEqual(unlinked, 1)
        XCTAssertFalse(reloadedStore.agents[0].sharedRuleLinks.contains(where: { $0.ruleID == safetyRule.id }))
    }

    // MARK: - 2. SessionManager.agentSessions Isolation

    func testAgentSessionsIsolationFromProjectSessions() throws {
        let dir = try makeTempDir()
        let library = SharedRuleLibrary(fileURL: dir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: dir.appendingPathComponent("agents.json"), ruleLibrary: library)
        let agent = try store.create(SpecialistAgentCreateInput(
            name: "Finance Coach",
            subtitle: "Budgets & recurring bills",
            icon: "creditcard",
            accent: "#26C281"
        ))

        let manager = SessionManager()
        let agentSession = manager.ensureAgentSession(for: agent)

        // Isolated in agentSessions, strictly excluded from SessionManager.sessions.
        XCTAssertEqual(manager.agentSessions[agent.id]?.id, agent.id)
        XCTAssertFalse(manager.sessions.contains(where: { $0.id == agent.id }))
        XCTAssertNotNil(manager.managedSession(id: agent.id))
        XCTAssertTrue(SessionManager.isCantripHomeReserved(agent.id))
        XCTAssertTrue(SessionManager.isCantripHomeReserved(agentSession))
        XCTAssertFalse(agentSession.supportsChildTabs)
        XCTAssertTrue(agentSession.isSpecialistAgent)
        XCTAssertNil(agentSession.onQueuePlansChanged)

        // CopilotBackend skips FolderInstructions for specialist agent sessions.
        let copilot = CopilotBackend()
        copilot.tabID = agent.id
        let cfg = copilot.configuration(workdir: "/tmp")
        XCTAssertNil(cfg.folderRules)

        manager.removeAgentSession(id: agent.id)
        XCTAssertNil(manager.agentSessions[agent.id])
    }

    // MARK: - 3. Soft Guidance + Hard Guardrail Compilation & AgentPolicyGate Enforcement

    func testSoftGuidanceAndHardGuardrailEnforcementAndFirewall() throws {
        let dir = try makeTempDir()
        let library = SharedRuleLibrary(fileURL: dir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: dir.appendingPathComponent("agents.json"), ruleLibrary: library)

        let spendRule = try library.create(
            instruction: "Ask approval before any purchase or order",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: true,
            guardrailSpec: AgentGuardrailSpec(preset: .approvalBeforeSpending)
        )
        let readOnlyMCPRule = try library.create(
            instruction: "Keep homelab MCP read-only",
            kind: .guardrail,
            category: "finance",
            enabled: true,
            autoAttachToNewAgents: false,
            guardrailSpec: AgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: ["homelab"])
        )
        let noShellRule = try library.create(
            instruction: "Never execute shell commands",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: false,
            guardrailSpec: AgentGuardrailSpec(preset: .noShell)
        )
        let styleRule = try library.create(
            instruction: "Always summarize totals in a short markdown table",
            kind: .guidance,
            category: "style",
            enabled: true,
            autoAttachToNewAgents: false
        )

        let agent = try store.create(SpecialistAgentCreateInput(
            name: "Finance Coach",
            subtitle: "Budgets & bills",
            sharedRuleLinks: [
                AgentRuleLink(ruleID: spendRule.id, paused: false),
                AgentRuleLink(ruleID: readOnlyMCPRule.id, paused: false),
                AgentRuleLink(ruleID: noShellRule.id, paused: false),
                AgentRuleLink(ruleID: styleRule.id, paused: false),
            ],
            allowedMCPServers: ["homelab", "personal"],
            canAccessCodingProjects: false
        ))

        let projectRoot = "/tmp/example-coding-repo"
        let compiled = try XCTUnwrap(store.compiledPolicy(for: agent.id, blockedProjectPaths: [projectRoot]))
        XCTAssertTrue(compiled.promptGuidance.contains("Always summarize totals in a short markdown table"))
        XCTAssertTrue(compiled.promptGuidance.contains("Ask approval before any purchase or order"))
        XCTAssertTrue(compiled.noShell)

        let emptyDoc = AgentPolicyDocument(rules: [])

        // Hard noShell blocks shell tool calls.
        let shellReq = CantripHomeActionRequest(kind: .shell, command: "ls -la")
        let shellOutcome = AgentPolicyGate.decide(
            shellReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .deny(let reason, _) = shellOutcome {
            XCTAssertTrue(reason.contains("no-shell"))
        } else {
            XCTFail("Expected no-shell guardrail to deny shell request, got \(shellOutcome)")
        }

        // Personal Agents firewall blocks reading coding project files when canAccessCodingProjects == false.
        let repoReadReq = CantripHomeActionRequest(kind: .read, paths: ["\(projectRoot)/Sources/App.swift"])
        let firewallOutcome = AgentPolicyGate.decide(
            repoReadReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .deny(let reason, _) = firewallOutcome {
            XCTAssertTrue(reason.lowercased().contains("firewall"))
        } else {
            XCTFail("Expected firewall to deny coding repo read, got \(firewallOutcome)")
        }

        // Tool scope blocks out-of-scope MCP servers.
        let xcodeReq = CantripHomeActionRequest(kind: .mcp, server: "xcode", tool: "BuildProject")
        let scopeOutcome = AgentPolicyGate.decide(
            xcodeReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .deny(let reason, _) = scopeOutcome {
            XCTAssertTrue(reason.contains("not enabled"))
        } else {
            XCTFail("Expected MCP scope denial, got \(scopeOutcome)")
        }

        // Read-only MCP guardrail allows read-only homelab tool and blocks mutating homelab tool.
        let roReq = CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "firefly_spending")
        let roOutcome = AgentPolicyGate.decide(
            roReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .allow = roOutcome { } else {
            XCTFail("Expected read-only homelab MCP tool to be allowed, got \(roOutcome)")
        }

        let mutatingReq = CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "firefly_create_transaction")
        let mutatingOutcome = AgentPolicyGate.decide(
            mutatingReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .deny(let reason, _) = mutatingOutcome {
            XCTAssertTrue(reason.contains("read-only MCP"))
        } else {
            XCTFail("Expected mutating homelab MCP tool to be denied, got \(mutatingOutcome)")
        }

        // Approval-before-spending asks interactively on a spending tool within allowed scope.
        let spendReq = CantripHomeActionRequest(kind: .mcp, server: "personal", tool: "place_order")
        let spendOutcome = AgentPolicyGate.decide(
            spendReq, guardrail: .attended, approval: .automatic,
            label: "Finance Coach", workdir: "/tmp", policy: emptyDoc, agentPolicy: compiled
        )
        if case .ask(_, _, _, let source, _) = spendOutcome {
            XCTAssertTrue(source.contains("Finance Coach"))
        } else {
            XCTFail("Expected spending approval ask, got \(spendOutcome)")
        }

        // Disabling noShell globally lifts the denial immediately (sync-on-edit).
        _ = try library.update(id: noShellRule.id, enabled: false)
        let recompiled = try XCTUnwrap(store.compiledPolicy(for: agent.id, blockedProjectPaths: [projectRoot]))
        XCTAssertFalse(recompiled.noShell)
    }

    // MARK: - 4. Delegation Firewall (Familiar vs Cantrip Home)

    func testFamiliarAndHomeDelegationFirewallAndLiveCards() throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let agent = try store.create(SpecialistAgentCreateInput(
            name: "Travel Planner",
            subtitle: "Trips & itineraries",
            icon: "airplane",
            accent: "#4C9DFF"
        ))

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        try projectTab.updateTab(name: "Sample Coding Project")
        try manager.addTab(projectTab, inSection: nil)
        let agentSession = manager.ensureAgentSession(for: agent) { id in
            ChatSession(id: id, copilotBackend: StubBackend(), specialistAgentID: id)
        }
        CantripHomeDelegations.shared.attach(manager: manager)

        // Familiar delegating to a coding project tab is blocked (403).
        XCTAssertThrowsError(try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: projectTab.id, summary: "Fix bug", prompt: "Inspect code"),
            fromFamiliar: true
        )) { error in
            let homeError = error as? CantripHomeError
            XCTAssertEqual(homeError?.status, 403)
        }

        // Familiar delegating to a Specialist Agent succeeds, sets isAgent=true, and never triggers child-tab merges.
        let delegation = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: agentSession.id, summary: "Estimate trip budget", prompt: "Estimate transit and dining budget"),
            fromFamiliar: true
        )
        XCTAssertEqual(delegation.isAgent, true)
        XCTAssertEqual(delegation.agentIcon, "airplane")
        XCTAssertEqual(delegation.tabID, agentSession.id)
        XCTAssertFalse(delegation.followsChild)

        // Cantrip Home can delegate to BOTH coding project tabs and Specialist Agents.
        let projectDelegation = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: projectTab.id, summary: "Run checks", prompt: "Run unit tests"),
            fromFamiliar: false
        )
        XCTAssertNil(projectDelegation.isAgent)
        XCTAssertEqual(projectDelegation.tabID, projectTab.id)
    }

    // MARK: - 5. Mentions (@Agent) & Hop-Depth-1 Read-Only MCP Consults

    func testAgentMentionsAndHopDepth1ReadOnlyMCPConsults() throws {
        let store = SpecialistAgentStore.shared
        let prevAgents = store.agents
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
        }

        let finance = try store.create(SpecialistAgentCreateInput(
            name: "Finance Coach",
            subtitle: "Budgets & bills",
            icon: "creditcard",
            accent: "#26C281",
            allowedMCPServers: ["homelab", "personal"],
            collaborateWithAgents: true
        ))
        let career = try store.create(SpecialistAgentCreateInput(
            name: "Career Coach",
            subtitle: "Interview prep",
            icon: "target",
            accent: "#8B7CFF",
            collaborateWithAgents: true
        ))
        let travel = try store.create(SpecialistAgentCreateInput(
            name: "Travel Planner",
            subtitle: "Flights & trips",
            icon: "airplane",
            accent: "#4C9DFF",
            allowedMCPServers: ["personal", "seats_aero"],
            collaborateWithAgents: true,
            allowedCollaborators: [finance.id],
            canAccessCodingProjects: false
        ))

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        try projectTab.updateTab(name: "Repo Tab")
        try manager.addTab(projectTab, inSection: nil)
        let financeSession = manager.ensureAgentSession(for: finance)
        let careerSession = manager.ensureAgentSession(for: career)
        let travelSession = manager.ensureAgentSession(for: travel)

        // Mentions candidates:
        // - Familiar sees agents only (never coding project tabs).
        let familiarCandidates = TabMentions.candidates(for: manager.familiarSession, in: manager)
        XCTAssertTrue(familiarCandidates.contains(where: { $0.id == finance.id && $0.isAgent }))
        XCTAssertFalse(familiarCandidates.contains(where: { $0.id == projectTab.id }))

        // - Travel Planner sees ONLY allowedCollaborators (Finance Coach), NOT Career Coach or coding tabs.
        let travelCandidates = TabMentions.candidates(for: travelSession, in: manager)
        XCTAssertEqual(travelCandidates.map(\.id), [finance.id])

        // - Cantrip Home sees both Specialist Agents and coding project tabs.
        let homeCandidates = TabMentions.candidates(for: manager.homeSession, in: manager)
        XCTAssertTrue(homeCandidates.contains(where: { $0.id == finance.id }))
        XCTAssertTrue(homeCandidates.contains(where: { $0.id == projectTab.id }))

        // Consults via TabAskCoordinator:
        let askURL = try makeTempDir().appendingPathComponent("asks.json")
        let coordinator = TabAskCoordinator(manager: manager, url: askURL)
        var capturedSpec: TabAskChild.Spec?
        TabAskChild.makeBackend = { spec in
            capturedSpec = spec
            let stub = StubBackend()
            stub.eventsToEmit = [.textDelta("Remaining travel cap is $1,200."), .done]
            return stub
        }

        // Allowed collaborator succeeds at hop depth 1 with .agentConsult guardrail.
        let ask = try coordinator.ask(
            financeSession.id.uuidString,
            question: "What is the remaining December travel budget?",
            from: travelSession.id,
            steer: false
        )
        XCTAssertEqual(ask.hopDepth, 1)
        let childSpec = capturedSpec ?? coordinator.children[ask.id]?.spec
        XCTAssertEqual(childSpec?.guardrail, .agentConsult)
        XCTAssertEqual(childSpec?.allowedMCPServers, Set(["homelab", "personal"]))

        // Non-collaborator agent is rejected.
        XCTAssertThrowsError(try coordinator.ask(
            careerSession.id.uuidString,
            question: "Any conflicts?",
            from: travelSession.id,
            steer: false
        ))

        // Coding project tab is rejected from personal agent (firewall).
        XCTAssertThrowsError(try coordinator.ask(
            projectTab.id.uuidString,
            question: "Read build status?",
            from: travelSession.id,
            steer: false
        ))

        // Hop depth >= 1 (chained consult) is rejected.
        XCTAssertThrowsError(try coordinator.ask(
            financeSession.id.uuidString,
            question: "Chained hop?",
            from: travelSession.id,
            steer: false,
            hopDepth: 1
        ))

        // AgentConsultPolicy enforces read-only MCP in target scope only.
        let compiledFinance = try XCTUnwrap(store.compiledPolicy(for: finance.id))
        let scope = AgentConsultScope(
            targetAgentID: finance.id,
            targetAgentName: finance.name,
            allowedMCPServers: compiledFinance.allowedMCPServers,
            compiledPolicy: compiledFinance
        )
        let emptyDoc = AgentPolicyDocument(rules: [])
        let allowedMCP = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "firefly_spending"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: "/tmp", policy: emptyDoc, consultScope: scope
        )
        if case .allow = allowedMCP { } else {
            XCTFail("Expected read-only MCP in target scope to be allowed, got \(allowedMCP)")
        }

        let deniedMutatingMCP = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "firefly_delete_transaction"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: "/tmp", policy: emptyDoc, consultScope: scope
        )
        if case .deny = deniedMutatingMCP { } else {
            XCTFail("Expected mutating MCP in consult to be denied, got \(deniedMutatingMCP)")
        }

        let deniedOutOfScopeMCP = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "seats_aero", tool: "find_deals"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: "/tmp", policy: emptyDoc, consultScope: scope
        )
        if case .deny = deniedOutOfScopeMCP { } else {
            XCTFail("Expected out-of-scope MCP in consult to be denied, got \(deniedOutOfScopeMCP)")
        }

        let deniedShell = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "ls"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: "/tmp", policy: emptyDoc, consultScope: scope
        )
        if case .deny = deniedShell { } else {
            XCTFail("Expected shell in consult to be denied, got \(deniedShell)")
        }
    }

    // MARK: - 6. Owned Task & Space Rule Inheritance + Per-Agent APNs Routing

    func testOwnedTaskRuleInheritanceAndPerAgentAPNsRouting() async throws {
        let store = SpecialistAgentStore.shared
        let library = SharedRuleLibrary.shared
        let prevAgents = store.agents
        let prevRules = library.rules
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
            for r in library.rules where !prevRules.contains(where: { $0.id == r.id }) {
                _ = try? library.delete(id: r.id, agentStore: store)
            }
        }

        let noShell = try library.create(
            instruction: "No shell in budget runs",
            kind: .guardrail,
            category: "safety",
            guardrailSpec: AgentGuardrailSpec(preset: .noShell)
        )
        let familiarAgent = try store.create(SpecialistAgentCreateInput(
            name: "Bills Monitor",
            subtitle: "Recurring renewals",
            sharedRuleLinks: [AgentRuleLink(ruleID: noShell.id, paused: false)],
            notificationTarget: .familiar
        ))
        let cantripAgent = try store.create(SpecialistAgentCreateInput(
            name: "Ops Digest",
            subtitle: "Status summaries",
            notificationTarget: .cantrip
        ))
        let bothAgent = try store.create(SpecialistAgentCreateInput(
            name: "Urgent Alerts",
            subtitle: "Critical alerts",
            notificationTarget: .both
        ))

        // Task run inherits owning agent's compiled policy and push topics.
        let runSession = ChatSession(id: UUID(), cantripHomeRun: true)
        runSession.ownerAgentID = familiarAgent.id
        let compiled = runSession.prepareSpecialistAgentTurn()
        XCTAssertEqual(compiled?.noShell, true)
        XCTAssertEqual(SpecialistAgentRuntimeRegistry.policy(forSessionID: runSession.id)?.noShell, true)
        XCTAssertEqual(runSession.pushTopics, [RemotePushTopic.familiar])

        let cantripSession = ChatSession(id: cantripAgent.id, specialistAgentID: cantripAgent.id)
        XCTAssertEqual(cantripSession.pushTopics, [RemotePushTopic.cantripAgent])

        let bothSession = ChatSession(id: bothAgent.id, specialistAgentID: bothAgent.id)
        XCTAssertEqual(bothSession.pushTopics, [RemotePushTopic.familiar, RemotePushTopic.cantripAgent])

        // Verify RemoteNotifications delivers strictly to configured topics without double push.
        let dir = try makeTempDir()
        let key = P256.Signing.PrivateKey()
        let config = RemotePushConfiguration(keyID: "ABCDE12345", teamID: "FGHIJ67890", key: key)
        let deliveredTopics = OSAllocatedUnfairLock(initialState: [String]())
        let notifications = RemoteNotifications(
            file: dir.appendingPathComponent("notifications.json"),
            configuration: { config },
            send: { req in
                let topic = req.value(forHTTPHeaderField: "apns-topic") ?? ""
                deliveredTopics.withLock { $0.append(topic) }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(), resp)
            }
        )
        let fp = RemoteLANProtocol.tokenFingerprint("test-token")
        await notifications.activate(fingerprint: fp)
        let serverID = UUID()
        try await notifications.register(
            RemotePushRegistration(
                installationID: UUID(), serverID: serverID,
                deviceToken: String(repeating: "a", count: 64),
                environment: "development", inputNeeded: true, topic: RemotePushTopic.familiar
            ),
            fingerprint: fp
        )
        try await notifications.register(
            RemotePushRegistration(
                installationID: UUID(), serverID: serverID,
                deviceToken: String(repeating: "b", count: 64),
                environment: "development", inputNeeded: true, topic: RemotePushTopic.cantripAgent
            ),
            fingerprint: fp
        )

        // 1. Familiar-only agent pushes ONLY to Familiar (no double push to Cantrip).
        let famCompletion = RemoteCompletion(
            id: UUID(), sessionID: familiarAgent.id, title: "Bills Monitor",
            summary: "Done", completedAt: Date(), topic: RemotePushTopic.familiar
        )
        await notifications.enqueue(famCompletion, topics: runSession.pushTopics, seen: false)
        try await Task.sleep(nanoseconds: 250_000_000)
        let afterFam = deliveredTopics.withLock { topics -> [String] in
            defer { topics.removeAll() }
            return topics
        }
        XCTAssertEqual(afterFam, [RemotePushTopic.familiar])

        // 2. Cantrip-only agent pushes ONLY to Cantrip.
        let cantripCompletion = RemoteCompletion(
            id: UUID(), sessionID: cantripAgent.id, title: "Ops Digest",
            summary: "Done", completedAt: Date(), topic: RemotePushTopic.cantripAgent
        )
        await notifications.enqueue(cantripCompletion, topics: cantripSession.pushTopics, seen: false)
        try await Task.sleep(nanoseconds: 250_000_000)
        let afterCantrip = deliveredTopics.withLock { topics -> [String] in
            defer { topics.removeAll() }
            return topics
        }
        XCTAssertEqual(afterCantrip, [RemotePushTopic.cantripAgent])

        // 3. Both-target agent pushes once to BOTH topics (not deduplicated away).
        let bothCompletion = RemoteCompletion(
            id: UUID(), sessionID: bothAgent.id, title: "Urgent Alerts",
            summary: "Done", completedAt: Date(), topic: RemotePushTopic.familiar
        )
        await notifications.enqueue(bothCompletion, topics: bothSession.pushTopics, seen: false)
        try await Task.sleep(nanoseconds: 250_000_000)
        let afterBoth = Set(deliveredTopics.withLock { $0 })
        XCTAssertEqual(afterBoth, Set([RemotePushTopic.familiar, RemotePushTopic.cantripAgent]))
        await notifications.activate(fingerprint: nil)
    }

    // MARK: - 7. REST Endpoints & AI Draft / Polish

    func testRestEndpointsAndAIDraftPolish() async throws {
        let store = SpecialistAgentStore.shared
        let library = SharedRuleLibrary.shared
        let prevAgents = store.agents
        let prevRules = library.rules
        defer {
            for a in store.agents where !prevAgents.contains(where: { $0.id == a.id }) {
                try? store.delete(id: a.id)
            }
            for r in library.rules where !prevRules.contains(where: { $0.id == r.id }) {
                _ = try? library.delete(id: r.id, agentStore: store)
            }
        }

        AgentDraftEngine.runnerOverride = MockOneShotRunner { prompt, _ in
            if prompt.system.contains("Tighten and clarify one agent rule") {
                return OneShotResult(
                    text: """
                    {"instruction":"Always require explicit confirmation before purchasing, booking, or sending outbound messages.","title":"Require confirmation before spend, booking, or messaging","kind":"guardrail","category":"safety","preset":"approvalBeforeSpending","summary":"Clarified trigger scope and mapped to a hard spending guardrail."}
                    """,
                    model: "mock-model"
                )
            }
            return OneShotResult(
                text: """
                {"name":"Apartment Scout","subtitle":"Listings, rent cap filtering & tour scheduling","icon":"house","accent":"#5B7CFA","expertise":"Tracks apartment listings, compares leases, and schedules tours.","sharedRuleIDs":[],"customRules":[{"instruction":"Prioritize in-unit laundry and skip broker-fee listings over $4,200/mo","kind":"guidance","category":"general","preset":null},{"instruction":"Ask approval before messaging brokers or paying deposits","kind":"guardrail","category":"safety","preset":"approvalBeforeMessaging"}],"allowedMCPServers":["personal"],"ownedSpaceIDs":[],"allowedCollaborators":[],"modelTier":"standard","privacyMode":"cloudAllowed","assistantMessage":"Drafted Apartment Scout with custom screening and safety rules."}
                """,
                model: "mock-model"
            )
        }

        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        let port = Int.random(in: 24_000...39_000)
        let token = "test-agents-token-\(UUID().uuidString)"
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 200_000_000)

        func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (status, json)
        }

        // 1. Sessions listing advertises supportsSpecialistAgents.
        let (sessStatus, sessJSON) = try await request("GET", "/api/v1/sessions")
        XCTAssertEqual(sessStatus, 200)
        XCTAssertEqual(sessJSON["supportsSpecialistAgents"] as? Bool, true)

        // 2. POST /api/v1/rules/polish uses host OneShot runner.
        let (polishStatus, polishJSON) = try await request("POST", "/api/v1/rules/polish", body: [
            "instruction": "ask before buying stuff or emailing anyone",
            "kind": "guardrail",
            "category": "safety",
        ])
        XCTAssertEqual(polishStatus, 200)
        XCTAssertEqual(polishJSON["kind"] as? String, "guardrail")
        XCTAssertTrue((polishJSON["instruction"] as? String ?? "").contains("confirmation"))

        // 3. POST /api/v1/rules + PATCH /api/v1/rules/<id>.
        let (createRuleStatus, createRuleJSON) = try await request("POST", "/api/v1/rules", body: [
            "instruction": "Ask approval before spending or booking",
            "kind": "guardrail",
            "category": "safety",
            "autoAttachToNewAgents": true,
        ])
        XCTAssertEqual(createRuleStatus, 201)
        let ruleObj = try XCTUnwrap(createRuleJSON["rule"] as? [String: Any])
        let ruleID = try XCTUnwrap(ruleObj["id"] as? String)

        // 4. POST /api/v1/agents/draft returns AI draft with auto-attached library rule + custom rules.
        let (draftStatus, draftJSON) = try await request("POST", "/api/v1/agents/draft", body: [
            "prompt": "Make an agent for my apartment search",
        ])
        XCTAssertEqual(draftStatus, 200)
        let draftObj = try XCTUnwrap(draftJSON["draft"] as? [String: Any])
        XCTAssertEqual(draftObj["name"] as? String, "Apartment Scout")
        let draftLinks = draftObj["sharedRuleLinks"] as? [[String: Any]] ?? []
        XCTAssertTrue(draftLinks.contains(where: { ($0["ruleID"] as? String) == ruleID }))

        // 5. POST /api/v1/agents creates agent & isolated session.
        let (createAgentStatus, createAgentJSON) = try await request("POST", "/api/v1/agents", body: [
            "name": "Apartment Scout",
            "subtitle": "Listings & tour scheduling",
            "icon": "house",
            "accent": "#5B7CFA",
            "customRules": [
                ["id": UUID().uuidString, "instruction": "Skip broker-fee listings", "kind": "guidance", "category": "general", "enabled": true, "createdAt": "2026-12-07T12:00:00Z", "updatedAt": "2026-12-07T12:00:00Z"],
            ],
        ])
        XCTAssertEqual(createAgentStatus, 201)
        let agentObj = try XCTUnwrap(createAgentJSON["agent"] as? [String: Any])
        let agentID = try XCTUnwrap(agentObj["id"] as? String)
        let customRules = agentObj["customRules"] as? [[String: Any]] ?? []
        let customRuleID = try XCTUnwrap(customRules.first?["id"] as? String)

        // 6. GET /api/v1/agents/<id> returns detail + resolved rules.
        let (getAgentStatus, getAgentJSON) = try await request("GET", "/api/v1/agents/\(agentID)")
        XCTAssertEqual(getAgentStatus, 200)
        XCTAssertNotNil(getAgentJSON["resolvedRules"])

        // 7. Promote custom rule to library via REST.
        let (promoteStatus, promoteJSON) = try await request("POST", "/api/v1/agents/\(agentID)/rules/\(customRuleID)/promote", body: [
            "autoAttachToNewAgents": false,
        ])
        XCTAssertEqual(promoteStatus, 201)
        let promotedRuleID = try XCTUnwrap((promoteJSON["rule"] as? [String: Any])?["id"] as? String)

        // 8. DELETE /api/v1/rules/<id> unlinks agent cleanly.
        let (delRuleStatus, delRuleJSON) = try await request("DELETE", "/api/v1/rules/\(promotedRuleID)")
        XCTAssertEqual(delRuleStatus, 200)
        XCTAssertEqual(delRuleJSON["unlinkedAgentCount"] as? Int, 1)

        // 9. DELETE /api/v1/agents/<id> removes agent and session.
        let (delAgentStatus, _) = try await request("DELETE", "/api/v1/agents/\(agentID)")
        XCTAssertEqual(delAgentStatus, 200)
        XCTAssertNil(manager.agentSessions[UUID(uuidString: agentID)!])
    }
}
