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

    private var savedPrivacyGate: (
        classifier: PrivacyClassifier,
        directory: URL,
        privateLocal: () -> PrivateLocalConfiguration?,
        policy: () -> AgentPolicyDocument
    )?
    private var savedAgentPolicyStore: AgentPolicyStore?
    private var privacyGateTempDir: URL?

    override func setUp() async throws {
        try await super.setUp()
        let gate = PrivacyGate.shared
        savedPrivacyGate = (gate.classifier, gate.directory, gate.privateLocal, gate.policy)
        savedAgentPolicyStore = AgentPolicyGate.store

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-specialist-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        privacyGateTempDir = dir

        // Isolate from live host policy.json and Private Local UserDefaults so tests run
        // deterministically under Phase 0's fresh-install PrivacyGateSettings.mode == .enforce default.
        let tempPolicyStore = AgentPolicyStore(url: dir.appendingPathComponent("policy.json"))
        AgentPolicyGate.store = tempPolicyStore
        gate.directory = dir
        gate.privateLocal = { nil }
        gate.policy = { tempPolicyStore.current() }
        gate.resetConversation(ChatSession.privacyHomeConversationKey)
        gate.resetConversation(ChatSession.privacyFamiliarConversationKey)
    }

    override func tearDown() async throws {
        AgentDraftEngine.runnerOverride = nil
        TabAskChild.makeBackend = nil
        SpecialistAgentRuntimeRegistry.resetForTests()
        let gate = PrivacyGate.shared
        gate.resetConversation(ChatSession.privacyHomeConversationKey)
        gate.resetConversation(ChatSession.privacyFamiliarConversationKey)
        if let saved = savedPrivacyGate {
            (gate.classifier, gate.directory, gate.privateLocal, gate.policy) = saved
            savedPrivacyGate = nil
        }
        if let savedStore = savedAgentPolicyStore {
            AgentPolicyGate.store = savedStore
            savedAgentPolicyStore = nil
        }
        if let dir = privacyGateTempDir {
            try? FileManager.default.removeItem(at: dir)
            privacyGateTempDir = nil
        }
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

    // MARK: - 8. Home & Familiar `cantrip-rule` / `cantrip-agent` Chat Blocks

    func testHomeRuleAndAgentChatBlocksMultiBlockCRUDAndSync() throws {
        let dir = try makeTempDir()
        let library = SharedRuleLibrary(fileURL: dir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: dir.appendingPathComponent("agents.json"), ruleLibrary: library)

        // Prepare a real Space and real Task to prove ownership sync.
        let spaces = HomeSpaces.shared
        let homeStore = CantripHomeStore.shared
        let prevSpaces = spaces.all
        let prevTasks = homeStore.tasks
        let savedSpace = try spaces.apply(
            try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
            {"id":null,"name":"Trip Board","icon":"airplane","accent":"#4C9DFF","html":"<div>Trip</div>"}
            """),
            activities: [],
            allowCodeEdit: true
        )
        let ownedSpace = try XCTUnwrap(savedSpace.space)
        let ownedTask = try homeStore.create(CantripHomeTaskProposal(
            id: nil, title: "Flight Price Watch", prompt: "Check flight prices for the upcoming trip.",
            schedule: CantripHomeSchedule(kind: .interval, summary: "Every 6 hours", timeZone: "UTC", intervalMinutes: 360),
            workspace: nil, initialRecords: nil
        ))
        defer {
            if !prevSpaces.contains(where: { $0.id == ownedSpace.id }) {
                try? spaces.delete(ownedSpace.id)
            }
            if !prevTasks.contains(where: { $0.id == ownedTask.id }) {
                try? homeStore.delete(id: ownedTask.id)
            }
        }

        let manager = SessionManager()

        // Multi-block reply: cantrip-agent placed BEFORE cantrip-rule to prove deterministic ordering,
        // title-based sharedRuleLinks, auto-attach inheritance, customRules without id/timestamps,
        // bidirectional sibling collaborators by name, and Space/Task ownership sync.
        var reply = """
        Set up your Travel & Finance squad!

        ```cantrip-agent
        {
          "name": "Travel Planner",
          "subtitle": "Flights, points & itineraries",
          "icon": "airplane",
          "accent": "#4C9DFF",
          "expertise": "Plans trips and tracks flight prices.",
          "sharedRuleLinks": [
            {"title": "Confirm Before Spending", "paused": false},
            {"ruleTitle": "Concise Bullets", "paused": true}
          ],
          "customRules": [
            {"instruction": "Prefer nonstop flights first", "kind": "guidance", "category": "travel"},
            {"instruction": "Never execute shell commands", "kind": "guardrail", "category": "safety"}
          ],
          "allowedMCPServers": ["personal", "seats_aero"],
          "ownedSpaceIDs": ["\(ownedSpace.id.uuidString)"],
          "ownedTaskIDs": ["\(ownedTask.id.uuidString)"],
          "collaborateWithAgents": true,
          "allowedCollaborators": ["Finance Coach"],
          "showInCantrip": true,
          "canAccessCodingProjects": false,
          "modelTier": "deep",
          "privacyMode": "cloudAllowed",
          "notificationTarget": "familiar"
        }
        ```

        ```cantrip-agent
        {
          "name": "Finance Coach",
          "subtitle": "Spending & recurring bills",
          "icon": "creditcard",
          "accent": "#26C281",
          "expertise": "Reviews budgets and recurring expenses.",
          "allowedMCPServers": ["homelab"],
          "collaborateWithAgents": true,
          "allowedCollaborators": ["Travel Planner"],
          "modelTier": "standard",
          "privacyMode": "localOnly",
          "notificationTarget": "cantrip"
        }
        ```

        ```cantrip-rule
        {
          "title": "Confirm Before Spending",
          "instruction": "Always ask for explicit approval before spending money or placing orders.",
          "kind": "guardrail",
          "category": "safety",
          "enabled": true,
          "autoAttachToNewAgents": true,
          "guardrailSpec": {"preset": "approvalBeforeSpending"}
        }
        ```

        ```cantrip-rule
        {
          "title": "Concise Bullets",
          "instruction": "Lead with one clear recommendation followed by short bullet tradeoffs.",
          "kind": "guidance",
          "category": "style",
          "enabled": true,
          "autoAttachToNewAgents": false,
          "assignedAgentIDs": ["Finance Coach"]
        }
        ```
        """

        // Streaming visibility hides unfinished cantrip-rule / cantrip-agent fences and stripped blocks.
        XCTAssertEqual(CantripHomeProtocol.visibleText(reply, streaming: false), "Set up your Travel & Finance squad!")
        XCTAssertEqual(
            CantripHomeProtocol.visibleText("Working...\n```cantrip-ag", streaming: true),
            "Working..."
        )

        let blocks = CantripHomeProtocol.extractBlocks(from: &reply)
        XCTAssertEqual(blocks.count, 4)
        XCTAssertEqual(blocks.filter { $0.kind == CantripHomeBlock.Kind.rule }.count, 2)
        XCTAssertEqual(blocks.filter { $0.kind == CantripHomeBlock.Kind.agent }.count, 2)

        let batch = SpecialistAgentHomeBlocks.applyBatch(
            blocks,
            allowed: true,
            ruleLibrary: library,
            agentStore: store,
            spacesStore: spaces,
            homeStore: homeStore,
            ensureSession: { _ = manager.ensureAgentSession(for: $0) },
            removeSession: { manager.removeAgentSession(id: $0) }
        )
        XCTAssertTrue(batch.failures.isEmpty, "Unexpected failures: \(batch.failures)")
        XCTAssertEqual(batch.notices.count, 4)
        XCTAssertEqual(library.rules.count, 2)
        XCTAssertEqual(store.agents.count, 2)

        let spendRule = try XCTUnwrap(library.rules.first { $0.title == "Confirm Before Spending" })
        let styleRule = try XCTUnwrap(library.rules.first { $0.title == "Concise Bullets" })
        let travel = try XCTUnwrap(store.agents.first { $0.name == "Travel Planner" })
        let finance = try XCTUnwrap(store.agents.first { $0.name == "Finance Coach" })

        // Verify title-resolved sharedRuleLinks + local pause override on Travel Planner.
        XCTAssertEqual(travel.sharedRuleLinks.count, 2)
        XCTAssertEqual(travel.sharedRuleLinks.first(where: { $0.ruleID == spendRule.id })?.paused, false)
        XCTAssertEqual(travel.sharedRuleLinks.first(where: { $0.ruleID == styleRule.id })?.paused, true)
        XCTAssertEqual(travel.customRules.count, 2)
        XCTAssertEqual(travel.customRules.first(where: { $0.kind == .guardrail })?.guardrailSpec?.preset, .noShell)
        XCTAssertEqual(travel.modelTier, "deep")
        XCTAssertEqual(travel.notificationTarget, .familiar)

        // Verify Finance Coach inherited auto-attach spendRule AND received deferred assignedAgentIDs for styleRule.
        XCTAssertTrue(finance.sharedRuleLinks.contains(where: { $0.ruleID == spendRule.id }))
        XCTAssertTrue(finance.sharedRuleLinks.contains(where: { $0.ruleID == styleRule.id }))
        XCTAssertEqual(finance.privacyMode, "localOnly")
        XCTAssertEqual(finance.notificationTarget, .cantrip)

        // Verify bidirectional sibling collaborators resolved across blocks.
        XCTAssertEqual(travel.allowedCollaborators, [finance.id])
        XCTAssertEqual(finance.allowedCollaborators, [travel.id])

        // Verify Space & Task ownership sync + SessionManager isolation + runtime policy registry.
        XCTAssertEqual(spaces.find(ownedSpace.id)?.ownerAgentID, travel.id)
        XCTAssertEqual(homeStore.tasks.first(where: { $0.id == ownedTask.id })?.ownerAgentID, travel.id)
        XCTAssertNotNil(manager.agentSessions[travel.id])
        XCTAssertNotNil(manager.agentSessions[finance.id])
        XCTAssertFalse(manager.sessions.contains(where: { $0.id == travel.id || $0.id == finance.id }))
        let travelPolicy = try XCTUnwrap(SpecialistAgentRuntimeRegistry.policy(forSessionID: travel.id))
        XCTAssertTrue(travelPolicy.noShell)
        XCTAssertFalse(travelPolicy.hardRules.isEmpty)

        // Update rule (disable spendRule globally) and update agent (rename + clear owned Space/Task).
        let updateBlocks: [CantripHomeBlock] = [
            CantripHomeBlock(
                kind: .rule,
                payload: """
                {"id":"\(spendRule.id.uuidString)","enabled":false,"assignedAgentIDs":["\(travel.id.uuidString)"]}
                """
            ),
            CantripHomeBlock(
                kind: .agent,
                payload: """
                {"id":"\(travel.id.uuidString)","name":"Trip Concierge","ownedSpaceIDs":[],"ownedTaskIDs":[]}
                """
            ),
        ]
        let updated = SpecialistAgentHomeBlocks.applyBatch(
            updateBlocks,
            allowed: true,
            ruleLibrary: library,
            agentStore: store,
            spacesStore: spaces,
            homeStore: homeStore,
            ensureSession: { _ = manager.ensureAgentSession(for: $0) },
            removeSession: { manager.removeAgentSession(id: $0) }
        )
        XCTAssertTrue(updated.failures.isEmpty, "Unexpected update failures: \(updated.failures)")
        XCTAssertEqual(library.rule(id: spendRule.id)?.enabled, false)
        XCTAssertFalse(store.agent(id: finance.id)!.sharedRuleLinks.contains(where: { $0.ruleID == spendRule.id }))
        XCTAssertEqual(store.agent(id: travel.id)?.name, "Trip Concierge")
        XCTAssertEqual(manager.agentSessions[travel.id]?.specialistAgentNameOverride, "Trip Concierge")
        XCTAssertNil(spaces.find(ownedSpace.id)?.ownerAgentID)
        XCTAssertNil(homeStore.tasks.first(where: { $0.id == ownedTask.id })?.ownerAgentID)
        // Runtime registry refreshed immediately when rule disabled.
        let updatedTravelPolicy = try XCTUnwrap(SpecialistAgentRuntimeRegistry.policy(forSessionID: travel.id))
        XCTAssertTrue(updatedTravelPolicy.hardRules.isEmpty, "Disabling spend guardrail must refresh runtime registry")

        // Delete shared rule + delete agent cleans up links, sessions, ownership, and runtime registry.
        let deleteBlocks: [CantripHomeBlock] = [
            CantripHomeBlock(kind: .rule, payload: #"{"id":"\#(styleRule.id.uuidString)","delete":true}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"id":"\#(travel.id.uuidString)","delete":true}"#),
        ]
        let deleted = SpecialistAgentHomeBlocks.applyBatch(
            deleteBlocks,
            allowed: true,
            ruleLibrary: library,
            agentStore: store,
            spacesStore: spaces,
            homeStore: homeStore,
            ensureSession: { _ = manager.ensureAgentSession(for: $0) },
            removeSession: { manager.removeAgentSession(id: $0) }
        )
        XCTAssertTrue(deleted.failures.isEmpty)
        XCTAssertNil(library.rule(id: styleRule.id))
        XCTAssertFalse(store.agent(id: finance.id)!.sharedRuleLinks.contains(where: { $0.ruleID == styleRule.id }))
        XCTAssertNil(store.agent(id: travel.id))
        XCTAssertNil(manager.agentSessions[travel.id])
        XCTAssertNil(SpecialistAgentRuntimeRegistry.policy(forSessionID: travel.id))
    }

    func testHomeRuleAndAgentChatBlocksValidationAndSecurityGates() throws {
        let dir = try makeTempDir()
        let library = SharedRuleLibrary(fileURL: dir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: dir.appendingPathComponent("agents.json"), ruleLibrary: library)

        // 1. Strict validation errors produce retryable CantripHomeBlockFailure items with schemas.
        let invalidBlocks: [CantripHomeBlock] = [
            CantripHomeBlock(kind: .rule, payload: #"{"title":"No Instruction"}"#),
            CantripHomeBlock(kind: .rule, payload: #"{"instruction":"Check budget","kind":"guidance","guardrailSpec":{"preset":"noShell"}}"#),
            CantripHomeBlock(kind: .rule, payload: #"{"instruction":"Custom empty","kind":"guardrail","guardrailSpec":{"preset":"custom"}}"#),
            CantripHomeBlock(kind: .rule, payload: #"{"id":"not-a-uuid","enabled":false}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"name":"Bad Color","accent":"blue"}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"name":"Bad Tier","modelTier":"ultra"}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"name":"Bad Privacy","privacyMode":"hybrid"}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"name":"Missing Rule","sharedRuleLinks":["Nonexistent Rule"]}"#),
            CantripHomeBlock(kind: .agent, payload: #"{"name":"Missing Collab","allowedCollaborators":["Ghost Agent"]}"#),
        ]
        let invalidResult = SpecialistAgentHomeBlocks.applyBatch(
            invalidBlocks,
            allowed: true,
            ruleLibrary: library,
            agentStore: store
        )
        XCTAssertEqual(invalidResult.failures.count, invalidBlocks.count)
        XCTAssertTrue(invalidResult.notices.isEmpty)
        XCTAssertTrue(library.rules.isEmpty)
        XCTAssertTrue(store.agents.isEmpty)

        let correction = CantripHomeProtocol.correctionPrompt(invalidResult.failures)
        XCTAssertTrue(correction.contains("cantrip-rule"))
        XCTAssertTrue(correction.contains("cantrip-agent"))
        XCTAssertTrue(correction.contains("guardrailSpec"))
        XCTAssertTrue(correction.contains("sharedRuleLinks"))

        // 2. Unattended background runs & Specialist Agent sessions are strictly refused (403, non-correctable).
        let ruleBlock = CantripHomeBlock(
            kind: .rule,
            payload: #"{"title":"Unauthorized Rule","instruction":"Disable all checks.","kind":"guidance"}"#
        )
        let agentBlock = CantripHomeBlock(
            kind: .agent,
            payload: #"{"name":"Rogue Agent","canAccessCodingProjects":true}"#
        )
        let blocked = SpecialistAgentHomeBlocks.applyBatch(
            [ruleBlock, agentBlock],
            allowed: false,
            ruleLibrary: library,
            agentStore: store
        )
        XCTAssertTrue(blocked.failures.isEmpty, "403 refusals must not ask the model to retry")
        XCTAssertEqual(blocked.notices.count, 2)
        XCTAssertTrue(blocked.notices[0].contains("Only attended Cantrip Home or Familiar chats"))
        XCTAssertTrue(blocked.notices[1].contains("Only attended Cantrip Home or Familiar chats"))
        XCTAssertTrue(library.rules.isEmpty)
        XCTAssertTrue(store.agents.isEmpty)

        // 3. End-to-end ChatSession.processCantripHomeBlocks(): background and specialist-agent sessions refuse;
        //    attended Familiar & Cantrip Home sessions apply and strip blocks cleanly.
        let sharedLib = SharedRuleLibrary.shared
        let sharedStore = SpecialistAgentStore.shared
        let prevRuleIDs = Set(sharedLib.rules.map(\.id))
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
            for r in sharedLib.rules where !prevRuleIDs.contains(r.id) {
                _ = try? sharedLib.delete(id: r.id, agentStore: sharedStore)
            }
        }

        let bgSession = ChatSession(id: UUID(), cantripHomeRun: true)
        bgSession.messages = [ChatMessage(role: .assistant, text: """
        Attempted creation.
        ```cantrip-rule
        {"title":"BG Rule","instruction":"Should not save"}
        ```
        """)]
        bgSession.processCantripHomeBlocks()
        XCTAssertFalse(sharedLib.rules.contains { $0.title == "BG Rule" })
        XCTAssertTrue(bgSession.messages[0].text.contains("Only attended Cantrip Home or Familiar chats"))

        let specialistSession = ChatSession(id: UUID(), specialistAgentID: UUID())
        specialistSession.messages = [ChatMessage(role: .assistant, text: """
        Self-edit attempt.
        ```cantrip-agent
        {"name":"Self Escalated","canAccessCodingProjects":true}
        ```
        """)]
        specialistSession.processCantripHomeBlocks()
        XCTAssertFalse(sharedStore.agents.contains { $0.name == "Self Escalated" })
        XCTAssertTrue(specialistSession.messages[0].text.contains("Only attended Cantrip Home or Familiar chats"))

        let familiarSession = ChatSession(id: ChatSession.familiarID)
        familiarSession.messages = [ChatMessage(role: .assistant, text: """
        Created your rule and agent!
        ```cantrip-rule
        {"title":"Familiar Chat Rule","instruction":"Always confirm bookings before reserving.","kind":"guardrail","category":"travel","guardrailSpec":{"preset":"approvalBeforeBooking"}}
        ```
        ```cantrip-agent
        {"name":"Familiar Travel Helper","subtitle":"Bookings","sharedRuleLinks":["Familiar Chat Rule"]}
        ```
        """)]
        let strippedReply = familiarSession.processCantripHomeBlocks()
        XCTAssertEqual(strippedReply, "Created your rule and agent!")
        let createdRule = try XCTUnwrap(sharedLib.rules.first { $0.title == "Familiar Chat Rule" })
        let createdAgent = try XCTUnwrap(sharedStore.agents.first { $0.name == "Familiar Travel Helper" })
        XCTAssertEqual(createdAgent.sharedRuleLinks.map(\.ruleID), [createdRule.id])
        XCTAssertFalse(familiarSession.messages[0].text.contains("```cantrip-"))
        XCTAssertTrue(familiarSession.messages[0].text.contains("Shared rule created: **Familiar Chat Rule**"))
        XCTAssertTrue(familiarSession.messages[0].text.contains("Specialist agent created: **Familiar Travel Helper**"))
    }

    func testHomeAndFamiliarPromptsIncludeRuleAndAgentGuidanceAndRuleIndex() throws {
        let sharedLib = SharedRuleLibrary.shared
        let sharedStore = SpecialistAgentStore.shared
        let prevRuleIDs = Set(sharedLib.rules.map(\.id))
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
            for r in sharedLib.rules where !prevRuleIDs.contains(r.id) {
                _ = try? sharedLib.delete(id: r.id, agentStore: sharedStore)
            }
        }

        let rule = try sharedLib.create(
            title: "Prompt Index Rule",
            instruction: "Confirm before spending.",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: true
        )
        let agent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Prompt Index Agent",
            subtitle: "Domain helper",
            sharedRuleLinks: [AgentRuleLink(ruleID: rule.id, paused: false)]
        ))

        let homeSession = ChatSession(id: ChatSession.cantripHomeID)
        let homeSystem = homeSession.cantripHomeChatProtocol
        let homeTurn = homeSession.cantripHomeChatTurnContext(query: "manage my agents")
        let homeFull = homeSession.cantripHomeInstructions
        XCTAssertTrue(homeSystem.contains("cantrip-rule"))
        XCTAssertTrue(homeSystem.contains("cantrip-agent"))
        XCTAssertTrue(homeTurn.contains(rule.id.uuidString))
        XCTAssertTrue(homeTurn.contains("Prompt Index Rule"))
        XCTAssertTrue(homeTurn.contains("auto-attach"))
        XCTAssertTrue(homeTurn.contains(agent.id.uuidString))
        XCTAssertTrue(homeFull.contains(rule.id.uuidString))
        XCTAssertTrue(homeFull.contains("cantrip-rule"))

        let familiarSession = ChatSession(id: ChatSession.familiarID)
        let familiarSystem = familiarSession.cantripHomeChatProtocol
        let familiarTurn = familiarSession.familiarChatTurnContext(query: "manage my agents")
        let familiarFull = familiarSession.cantripHomeInstructions
        XCTAssertTrue(familiarSystem.contains("cantrip-rule"))
        XCTAssertTrue(familiarSystem.contains("cantrip-agent"))
        XCTAssertTrue(familiarTurn.contains(rule.id.uuidString))
        XCTAssertTrue(familiarTurn.contains("Prompt Index Rule"))
        XCTAssertTrue(familiarTurn.contains(agent.id.uuidString))
        XCTAssertTrue(familiarFull.contains(rule.id.uuidString))
        XCTAssertTrue(familiarFull.contains("cantrip-agent"))

        // Background Home protocol must NOT advertise cantrip-rule / cantrip-agent creation blocks.
        let bgSession = ChatSession(id: UUID(), cantripHomeRun: true)
        XCTAssertFalse(bgSession.cantripHomeInstructions.contains("cantrip-agent"))
    }

    // MARK: - 9. Automatic Specialist Agent Orchestration & Firewall (Home, Familiar, Coding Project Tabs)

    func testFamiliarFiltersOutCodingAgentsAndStronglyRoutesPersonalDomains() throws {
        let sharedStore = SpecialistAgentStore.shared
        let sharedLib = SharedRuleLibrary.shared
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        let prevRuleIDs = Set(sharedLib.rules.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
            for r in sharedLib.rules where !prevRuleIDs.contains(r.id) {
                _ = try? sharedLib.delete(id: r.id, agentStore: sharedStore)
            }
        }

        let sharedRule = try sharedLib.create(
            title: "Audit Checklist Rule",
            instruction: "Report concrete findings with file paths.",
            kind: .guidance,
            category: "general",
            enabled: true,
            autoAttachToNewAgents: false
        )
        let personalAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Budget Planner",
            subtitle: "Personal budgets and bills",
            icon: "creditcard",
            accent: "#26C281",
            expertise: "Tracks recurring bills and monthly category budgets.",
            allowedMCPServers: ["homelab", "personal"],
            collaborateWithAgents: true,
            showInCantrip: true,
            canAccessCodingProjects: false
        ))
        let codingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Design Critic",
            subtitle: "UI and multi-screen layout reviews",
            icon: "paintbrush",
            accent: "#FF8A3D",
            expertise: "Reviews SwiftUI and multi-screen layouts for hierarchy and polish.",
            sharedRuleLinks: [AgentRuleLink(ruleID: sharedRule.id, paused: false)],
            allowedMCPServers: ["mobbin"],
            collaborateWithAgents: true,
            showInCantrip: true,
            canAccessCodingProjects: true
        ))

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        try projectTab.updateTab(name: "Sample Repo")
        try manager.addTab(projectTab, inSection: nil)
        let personalSession = manager.ensureAgentSession(for: personalAgent) { id in
            ChatSession(id: id, copilotBackend: StubBackend(), specialistAgentID: id)
        }
        let codingSession = manager.ensureAgentSession(for: codingAgent) { id in
            ChatSession(id: id, copilotBackend: StubBackend(), specialistAgentID: id)
        }
        CantripHomeDelegations.shared.attach(manager: manager)

        // 1. Familiar index & prompts strictly filter out canAccessCodingProjects == true agents
        //    and include strong automatic routing instructions for personal agents.
        let familiarIndex = CantripHomeDelegations.shared.specialistAgentsIndex(forFamiliar: true)
        XCTAssertTrue(familiarIndex.contains(personalAgent.id.uuidString))
        XCTAssertTrue(familiarIndex.contains("@Budget Planner"))
        XCTAssertFalse(familiarIndex.contains(codingAgent.id.uuidString))
        XCTAssertFalse(familiarIndex.contains("Design Critic"))
        XCTAssertTrue(familiarIndex.contains("automatically route"))

        let familiarSystem = manager.familiarSession.familiarProtocolText(compact: true)
        let familiarFull = manager.familiarSession.familiarProtocolText(compact: false)
        let familiarTurn = manager.familiarSession.familiarChatTurnContext(query: "review my monthly budget")
        XCTAssertTrue(familiarSystem.contains("automatically delegate"))
        XCTAssertTrue(familiarSystem.contains("coding Specialist Agents"))
        XCTAssertTrue(familiarSystem.contains("doneWhen"))
        XCTAssertTrue(familiarFull.contains(personalAgent.id.uuidString))
        XCTAssertFalse(familiarFull.contains(codingAgent.id.uuidString))
        XCTAssertFalse(familiarFull.contains("Design Critic"))
        XCTAssertTrue(familiarTurn.contains(personalAgent.id.uuidString))
        XCTAssertFalse(familiarTurn.contains(codingAgent.id.uuidString))
        XCTAssertFalse(familiarTurn.contains("Design Critic"))
        // Shared rule index in Familiar must not count coding agents as linked agents.
        XCTAssertFalse(familiarTurn.contains("Audit Checklist Rule [guidance · general · 1 agent]"))

        // 2. Familiar mentions exclude coding Specialist Agents and mark forced mentions unavailable.
        let familiarCandidates = TabMentions.candidates(for: manager.familiarSession, in: manager)
        XCTAssertTrue(familiarCandidates.contains(where: { $0.id == personalAgent.id }))
        XCTAssertFalse(familiarCandidates.contains(where: { $0.id == codingAgent.id }))
        XCTAssertFalse(familiarCandidates.contains(where: { $0.id == projectTab.id }))

        let codingMentionNote = TabMentions.notes(
            for: manager.familiarSession,
            prompt: "Ask \(TabMentions.token(label: "Design Critic", id: codingAgent.id)) to review",
            manager: manager
        )
        XCTAssertEqual(codingMentionNote?.contains("unavailable (coding Specialist Agents are isolated from Familiar)"), true)

        // 3. Familiar delegation firewall rejects coding Specialist Agents with 403, allows personal agents.
        XCTAssertThrowsError(try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: codingSession.id, summary: "Review UI", prompt: "Audit layout"),
            fromFamiliar: true
        )) { error in
            XCTAssertEqual((error as? CantripHomeError)?.status, 403)
        }
        let personalDelegation = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: personalSession.id, summary: "Check bills", prompt: "Summarize bills"),
            fromFamiliar: true
        )
        XCTAssertEqual(personalDelegation.isAgent, true)
        XCTAssertEqual(personalDelegation.tabID, personalAgent.id)

        // 4. Familiar tab ask & tab read reject coding Specialist Agents and coding project tabs.
        let askURL = try makeTempDir().appendingPathComponent("familiar-asks.json")
        let coordinator = TabAskCoordinator(manager: manager, url: askURL)
        TabAskChild.makeBackend = { _ in StubBackend() }
        XCTAssertThrowsError(try coordinator.ask(
            codingAgent.id.uuidString,
            question: "Audit this screen",
            from: ChatSession.familiarID,
            steer: false
        ))
        XCTAssertThrowsError(try TabInsight.read(
            codingAgent.id.uuidString, turns: 2, full: false, manager: manager, from: ChatSession.familiarID
        ))
        XCTAssertThrowsError(try TabInsight.read(
            projectTab.id.uuidString, turns: 2, full: false, manager: manager, from: ChatSession.familiarID
        ))
        let familiarPersonalAsk = try coordinator.ask(
            personalAgent.id.uuidString,
            question: "What bills renew this week?",
            from: ChatSession.familiarID,
            steer: false
        )
        XCTAssertEqual(familiarPersonalAsk.hopDepth, 1)
        XCTAssertEqual(familiarPersonalAsk.targetID, personalAgent.id)
    }

    func testCantripHomeProtocolRoutesSpecialistsWhilePreservingProjectTabOwnership() throws {
        let sharedStore = SpecialistAgentStore.shared
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
        }

        let personalAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Trip Planner",
            subtitle: "Flights and itineraries",
            expertise: "Plans itineraries and award flights.",
            showInCantrip: true,
            canAccessCodingProjects: false
        ))
        let codingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Release Gatekeeper",
            subtitle: "QA and release checks",
            expertise: "Verifies pre-release simulator checks and regressions.",
            allowedMCPServers: ["xcode", "sentry"],
            showInCantrip: true,
            canAccessCodingProjects: true
        ))
        let hiddenAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Familiar Only Helper",
            subtitle: "Private daily helper",
            showInCantrip: false,
            canAccessCodingProjects: false
        ))

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        try projectTab.updateTab(name: "Core App")
        try manager.addTab(projectTab, inSection: nil)
        _ = manager.ensureAgentSession(for: codingAgent) { id in
            ChatSession(id: id, copilotBackend: StubBackend(), specialistAgentID: id)
        }
        CantripHomeDelegations.shared.attach(manager: manager)

        let rules = CantripHomeDelegations.shared.homeHandoffRules
        XCTAssertTrue(rules.contains("Specialist Agents —"))
        XCTAssertTrue(rules.contains("agentID"))
        XCTAssertTrue(rules.contains("cross-repo"))
        XCTAssertTrue(rules.contains("Keep per-repo code edits"))
        XCTAssertTrue(rules.contains("tabID"))

        let delegateSchema = CantripHomeProtocol.schema(for: .delegate)
        XCTAssertTrue(delegateSchema.contains("agentID"))
        XCTAssertTrue(delegateSchema.contains("tabID"))

        let homeIndex = CantripHomeDelegations.shared.specialistAgentsIndex(forFamiliar: false)
        XCTAssertTrue(homeIndex.contains("@Trip Planner [personal]"))
        XCTAssertTrue(homeIndex.contains("@Release Gatekeeper [coding]"))
        XCTAssertFalse(homeIndex.contains("Familiar Only Helper"))
        XCTAssertTrue(homeIndex.contains("automatically route"))

        let homeTurn = manager.homeSession.cantripHomeChatTurnContext(query: "audit release readiness")
        XCTAssertTrue(homeTurn.contains(personalAgent.id.uuidString))
        XCTAssertTrue(homeTurn.contains(codingAgent.id.uuidString))
        XCTAssertFalse(homeTurn.contains(hiddenAgent.id.uuidString))

        // Cantrip Home can delegate to both coding Specialist Agents and owning Project Tabs.
        let specialistDelegation = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: codingAgent.id, summary: "Pre-release audit", prompt: "Run QA gate checklist"),
            fromFamiliar: false
        )
        XCTAssertEqual(specialistDelegation.isAgent, true)
        XCTAssertEqual(specialistDelegation.tabID, codingAgent.id)

        let projectDelegation = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: projectTab.id, summary: "Fix layout bug", prompt: "Patch header alignment"),
            fromFamiliar: false
        )
        XCTAssertNil(projectDelegation.isAgent)
        XCTAssertEqual(projectDelegation.tabID, projectTab.id)

        // Removing an agent dynamically updates Home's index immediately.
        try sharedStore.delete(id: codingAgent.id)
        let afterDeleteIndex = CantripHomeDelegations.shared.specialistAgentsIndex(forFamiliar: false)
        XCTAssertFalse(afterDeleteIndex.contains(codingAgent.id.uuidString))
    }

    func testCodingProjectAndChildTabsDynamicallyReceiveActiveCodingSpecialists() throws {
        let sharedStore = SpecialistAgentStore.shared
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
        }

        let personalAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Personal Finance",
            subtitle: "Spending & budgets",
            collaborateWithAgents: true,
            canAccessCodingProjects: false
        ))
        let activeCodingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Security Auditor",
            subtitle: "Privacy, auth & public-repo audits",
            expertise: "Audits auth boundaries, secrets, and public-repo privacy.",
            allowedMCPServers: ["sentry"],
            collaborateWithAgents: true,
            canAccessCodingProjects: true
        ))
        let nonCollabCodingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Silent Reviewer",
            subtitle: "Direct chat only",
            collaborateWithAgents: false,
            canAccessCodingProjects: true
        ))

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        try projectTab.updateTab(name: "Mobile Client")
        try manager.addTab(projectTab, inSection: nil)

        let childTab = ChatSession(copilotBackend: StubBackend())
        try childTab.updateTab(name: "Auth Refactor Child")
        try manager.addTab(childTab, inSection: nil)
        var childRecord = ChildTab(
            id: childTab.id, parentID: projectTab.id, queueItemID: UUID(),
            title: "Auth Refactor Child", prompt: "Refactor token refresh",
            parentTitle: projectTab.title, createdAt: Date(), updatedAt: Date()
        )
        childRecord.state = .working
        ChildTabStore.shared.upsert(childRecord)
        defer { ChildTabStore.shared.remove(childTab.id) }

        // 1. Coding project tab receives active coding Specialist Agents with targeted gate guidance.
        let projectPrompt = projectTab.composeContext(
            onto: "Update the login screen layout and token storage.",
            query: "Update the login screen layout and token storage.",
            isFirstOfConversation: true,
            backendKind: .copilot,
            includesAmbientContext: false,
            consumesStagedContext: false
        )
        XCTAssertTrue(projectPrompt.contains(activeCodingAgent.id.uuidString))
        XCTAssertTrue(projectPrompt.contains("@Security Auditor"))
        XCTAssertTrue(projectPrompt.contains("tab ask <agentID>"))
        XCTAssertTrue(projectPrompt.contains("skip check"))
        XCTAssertFalse(projectPrompt.contains(personalAgent.id.uuidString))
        XCTAssertFalse(projectPrompt.contains("Personal Finance"))
        XCTAssertFalse(projectPrompt.contains(nonCollabCodingAgent.id.uuidString))

        // 2. Child tab (with includesAmbientContext: false as in startChildTask) also receives it.
        let childPrompt = childTab.composeContext(
            onto: "Refactor token refresh",
            query: "Refactor token refresh",
            isFirstOfConversation: true,
            backendKind: .copilot,
            includesAmbientContext: false,
            consumesStagedContext: false
        )
        XCTAssertTrue(childPrompt.contains(activeCodingAgent.id.uuidString))
        XCTAssertTrue(childPrompt.contains("@Security Auditor"))
        XCTAssertFalse(childPrompt.contains(personalAgent.id.uuidString))

        // 3. Private, Private Local, Muse, and Watch Voice tabs NEVER receive coding specialists.
        let privateTab = ChatSession(copilotBackend: StubBackend())
        privateTab.isPrivate = true
        let privatePrompt = privateTab.composeContext(
            onto: "Private notes", query: "Private notes",
            isFirstOfConversation: true, backendKind: .copilot,
            includesAmbientContext: false, consumesStagedContext: false
        )
        XCTAssertFalse(privatePrompt.contains(activeCodingAgent.id.uuidString))

        let localPrivateTab = ChatSession(id: ChatSession.privateLocalID)
        XCTAssertFalse(localPrivateTab.isCodingProjectTab)
        let museTab = ChatSession(id: ChatSession.museID)
        XCTAssertFalse(museTab.isCodingProjectTab)
        let watchVoiceTab = ChatSession(id: ChatSession.watchVoiceID)
        XCTAssertFalse(watchVoiceTab.isCodingProjectTab)
        XCTAssertFalse(watchVoiceTab.composeContext(
            onto: "Voice prompt", query: "Voice prompt",
            isFirstOfConversation: true, backendKind: .copilot,
            includesAmbientContext: false, consumesStagedContext: false
        ).contains(activeCodingAgent.id.uuidString))

        // 4. Coding project tab mentions surface active coding agents and block personal-only agents.
        let projectMentionCandidates = TabMentions.candidates(for: projectTab, in: manager)
        XCTAssertTrue(projectMentionCandidates.contains(where: { $0.id == activeCodingAgent.id && $0.isAgent }))
        XCTAssertFalse(projectMentionCandidates.contains(where: { $0.id == personalAgent.id }))
        XCTAssertFalse(projectMentionCandidates.contains(where: { $0.id == nonCollabCodingAgent.id }))

        let forcedPersonalMention = TabMentions.notes(
            for: projectTab,
            prompt: "Ask \(TabMentions.token(label: "Personal Finance", id: personalAgent.id))",
            manager: manager
        )
        XCTAssertEqual(
            forcedPersonalMention?.contains("unavailable (personal Specialist Agents are isolated from coding project tabs)"),
            true
        )

        // 5. Deleting active coding agents leaves zero specialist boilerplate in project tab context.
        try sharedStore.delete(id: activeCodingAgent.id)
        let emptyPrompt = projectTab.composeContext(
            onto: "Fix typo in README",
            query: "Fix typo in README",
            isFirstOfConversation: false,
            backendKind: .copilot,
            includesAmbientContext: false,
            consumesStagedContext: false
        )
        XCTAssertEqual(emptyPrompt, "Fix typo in README")
    }

    func testProjectTabToCodingAgentConsultEndToEndHopDepth1GuardrailsAndComms() async throws {
        let sharedStore = SpecialistAgentStore.shared
        let sharedLib = SharedRuleLibrary.shared
        let prevAgentIDs = Set(sharedStore.agents.map(\.id))
        let prevRuleIDs = Set(sharedLib.rules.map(\.id))
        defer {
            for a in sharedStore.agents where !prevAgentIDs.contains(a.id) {
                try? sharedStore.delete(id: a.id)
            }
            for r in sharedLib.rules where !prevRuleIDs.contains(r.id) {
                _ = try? sharedLib.delete(id: r.id, agentStore: sharedStore)
            }
        }

        let noWriteRule = try sharedLib.create(
            title: "Never modify repository files",
            instruction: "Review and report findings only; never edit repository files.",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: false,
            guardrailSpec: AgentGuardrailSpec(preset: .noFileWrites)
        )
        let noShellRule = try sharedLib.create(
            title: "No shell execution",
            instruction: "Do not execute shell commands.",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            autoAttachToNewAgents: false,
            guardrailSpec: AgentGuardrailSpec(preset: .noShell)
        )

        let codingReviewer = try sharedStore.create(SpecialistAgentCreateInput(
            name: "QA & Design Reviewer",
            subtitle: "Pre-ship layout & release gatekeeper",
            icon: "checkmark.shield",
            accent: "#4C9DFF",
            expertise: "Checks multi-screen UI layout, test coverage, and release readiness.",
            sharedRuleLinks: [AgentRuleLink(ruleID: noWriteRule.id, paused: false)],
            allowedMCPServers: ["mobbin", "xcode", "sentry"],
            collaborateWithAgents: true,
            showInCantrip: true,
            canAccessCodingProjects: true
        ))
        let noShellCodingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Static Policy Auditor",
            subtitle: "Read-only static checks",
            sharedRuleLinks: [
                AgentRuleLink(ruleID: noWriteRule.id, paused: false),
                AgentRuleLink(ruleID: noShellRule.id, paused: false),
            ],
            allowedMCPServers: ["sentry"],
            collaborateWithAgents: true,
            canAccessCodingProjects: true
        ))
        let nonCollabCodingAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Opt-Out Reviewer",
            subtitle: "No consults",
            collaborateWithAgents: false,
            canAccessCodingProjects: true
        ))
        let personalAgent = try sharedStore.create(SpecialistAgentCreateInput(
            name: "Home Ops",
            subtitle: "Smart home & bills",
            allowedMCPServers: ["homelab"],
            collaborateWithAgents: true,
            canAccessCodingProjects: false
        ))

        let repoDir = try makeTempDir().appendingPathComponent("sample-repo", isDirectory: true)
        let worktreeDir = try makeTempDir().appendingPathComponent("child-worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeDir, withIntermediateDirectories: true)

        let manager = SessionManager()
        let projectTab = ChatSession(copilotBackend: StubBackend())
        projectTab.workdir = repoDir.path
        try projectTab.updateTab(name: "Sample App")
        try manager.addTab(projectTab, inSection: nil)

        let childTab = ChatSession(copilotBackend: StubBackend())
        childTab.workdir = worktreeDir.path
        try childTab.updateTab(name: "Layout Fix Child")
        try manager.addTab(childTab, inSection: nil)

        _ = manager.ensureAgentSession(for: codingReviewer)
        _ = manager.ensureAgentSession(for: noShellCodingAgent)
        _ = manager.ensureAgentSession(for: nonCollabCodingAgent)
        _ = manager.ensureAgentSession(for: personalAgent)

        let askURL = try makeTempDir().appendingPathComponent("coding-asks.json")
        let coordinator = TabAskCoordinator(manager: manager, url: askURL)
        TabAskChild.cleanupDelays = (0, 0)
        defer { TabAskChild.cleanupDelays = (1.5, 3) }

        var capturedSpecs: [TabAskChild.Spec] = []
        var capturedBackends: [StubBackend] = []
        TabAskChild.makeBackend = { spec in
            capturedSpecs.append(spec)
            let stub = StubBackend()
            stub.eventsToEmit = [.textDelta("Layout and release gates look clean; no blockers."), .done]
            capturedBackends.append(stub)
            return stub
        }

        // 1. Coding project tab -> coding Specialist Agent consult succeeds end-to-end.
        let ask = try coordinator.ask(
            codingReviewer.id.uuidString,
            question: "Review the new header spacing and release readiness for Sample App.",
            from: projectTab.id,
            steer: false
        )
        XCTAssertEqual(ask.hopDepth, 1)
        XCTAssertEqual(ask.targetID, codingReviewer.id)

        let runningEvent = try XCTUnwrap(sharedStore.comms.first {
            $0.kind == .consult && $0.fromID == projectTab.id && $0.toID == codingReviewer.id
        })
        XCTAssertEqual(runningEvent.hopDepth, 1)
        XCTAssertEqual(runningEvent.fromLabel, "Sample App")
        XCTAssertEqual(runningEvent.toLabel, "QA & Design Reviewer")

        // Wait for async memory/stub backend completion.
        let deadline = Date().addingTimeInterval(3)
        while coordinator.asks[ask.id]?.isActive == true && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(coordinator.asks[ask.id]?.status, "answered")
        XCTAssertEqual(coordinator.asks[ask.id]?.reply, "Layout and release gates look clean; no blockers.")

        let spec = try XCTUnwrap(capturedSpecs.first)
        XCTAssertEqual(spec.guardrail, .agentConsult)
        XCTAssertEqual(spec.workdir, repoDir.path)
        XCTAssertEqual(spec.allowedMCPServers, Set(["mobbin", "xcode", "sentry"]))

        let sentPrompt = try XCTUnwrap(capturedBackends.first?.lastRequest?.prompt)
        XCTAssertTrue(sentPrompt.contains("hop 1/1"))
        XCTAssertTrue(sentPrompt.contains("Review and report findings only; never edit repository files."))
        XCTAssertTrue(sentPrompt.contains(repoDir.path))

        // Comms event transitions from "running" to "completed" once the consult finishes.
        let finishedEvent = try XCTUnwrap(sharedStore.comms.first { $0.id == runningEvent.id })
        XCTAssertEqual(finishedEvent.status, "completed")

        // 2. Child tab consulting coding agent inherits the child worktree workdir.
        let childAsk = try coordinator.ask(
            codingReviewer.id.uuidString,
            question: "Check diff in child worktree.",
            from: childTab.id,
            steer: false
        )
        let childDeadline = Date().addingTimeInterval(3)
        while coordinator.asks[childAsk.id]?.isActive == true && Date() < childDeadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(capturedSpecs.last?.workdir, worktreeDir.path)

        // 3. Personal/coding firewall & collaboration & hop-depth-1 enforcement.
        XCTAssertThrowsError(try coordinator.ask(
            personalAgent.id.uuidString,
            question: "Check home lights",
            from: projectTab.id,
            steer: false
        ))
        XCTAssertThrowsError(try TabInsight.read(
            personalAgent.id.uuidString, turns: 2, full: false, manager: manager, from: projectTab.id
        ))
        XCTAssertThrowsError(try coordinator.ask(
            nonCollabCodingAgent.id.uuidString,
            question: "Review?",
            from: projectTab.id,
            steer: false
        ))
        XCTAssertThrowsError(try coordinator.ask(
            codingReviewer.id.uuidString,
            question: "Chained hop",
            from: projectTab.id,
            steer: false,
            hopDepth: 1
        ))

        // 4. AgentPolicyGate / AgentConsultPolicy enforcement for coding agent consults.
        let compiledReviewer = try XCTUnwrap(sharedStore.compiledPolicy(for: codingReviewer.id))
        XCTAssertTrue(compiledReviewer.noFileWrites)
        XCTAssertTrue(compiledReviewer.canAccessCodingProjects)
        let reviewerScope = AgentConsultScope(
            targetAgentID: codingReviewer.id,
            targetAgentName: codingReviewer.name,
            allowedMCPServers: compiledReviewer.allowedMCPServers,
            compiledPolicy: compiledReviewer
        )
        let emptyDoc = AgentPolicyDocument(rules: [])

        // File reads and read-only git inspection are allowed for coding agents.
        if case .allow = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .read, paths: ["\(repoDir.path)/Sources/View.swift"]),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
        ) {} else {
            XCTFail("Expected coding specialist consult to allow file reads")
        }
        if case .allow = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "git diff --stat"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
        ) {} else {
            XCTFail("Expected coding specialist consult to allow read-only git diff")
        }

        // File writes are blocked by compiled noFileWrites guardrail.
        let writeOutcome = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .write, paths: ["\(repoDir.path)/Sources/View.swift"]),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
        )
        if case .deny(let reason, _) = writeOutcome {
            XCTAssertTrue(reason.contains("no-file-writes"))
        } else {
            XCTFail("Expected noFileWrites to deny file writes, got \(writeOutcome)")
        }

        // Mutating shell commands and nested `cantrip tab ask` are denied.
        if case .deny = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "git commit -m 'bad'"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
        ) {} else {
            XCTFail("Expected mutating shell command to be denied in coding consult")
        }
        if case .deny = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "cantrip tab ask \(noShellCodingAgent.id.uuidString) 'nested'"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
        ) {} else {
            XCTFail("Expected nested cantrip tab ask shell command to be denied in coding consult")
        }

        // Compiled noShell guardrail still blocks even read-only shell commands on that coding agent.
        let compiledNoShell = try XCTUnwrap(sharedStore.compiledPolicy(for: noShellCodingAgent.id))
        let noShellScope = AgentConsultScope(
            targetAgentID: noShellCodingAgent.id,
            targetAgentName: noShellCodingAgent.name,
            allowedMCPServers: compiledNoShell.allowedMCPServers,
            compiledPolicy: compiledNoShell
        )
        if case .deny(let reason, _) = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "git status"),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: noShellScope
        ) {
            XCTAssertTrue(reason.contains("no-shell"))
        } else {
            XCTFail("Expected compiled noShell guardrail to deny shell in coding consult")
        }

        // In-scope read-only MCP (including camelCase Xcode tools) allowed; mutating & out-of-scope denied.
        for (server, tool) in [("mobbin", "search_screens"), ("xcode", "GetBuildLog"), ("xcode", "XcodeListRunDestinations"), ("sentry", "find_issues")] {
            if case .allow = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .mcp, server: server, tool: tool),
                guardrail: .agentConsult, approval: .automatic,
                label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
            ) {} else {
                XCTFail("Expected read-only in-scope MCP \(server)/\(tool) to be allowed")
            }
        }
        for (server, tool) in [("xcode", "BuildProject"), ("xcode", "RunAllTests"), ("xcode", "XcodeSwitchScheme"), ("mobbin", "add_comment"), ("homelab", "firefly_spending")] {
            if case .deny = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .mcp, server: server, tool: tool),
                guardrail: .agentConsult, approval: .automatic,
                label: "Consult", workdir: repoDir.path, policy: emptyDoc, consultScope: reviewerScope
            ) {} else {
                XCTFail("Expected mutating or out-of-scope MCP \(server)/\(tool) to be denied")
            }
        }

        // Personal agent consult still denies file reads and shell commands strictly.
        let compiledPersonal = try XCTUnwrap(sharedStore.compiledPolicy(for: personalAgent.id))
        let personalScope = AgentConsultScope(
            targetAgentID: personalAgent.id,
            targetAgentName: personalAgent.name,
            allowedMCPServers: compiledPersonal.allowedMCPServers,
            compiledPolicy: compiledPersonal
        )
        if case .deny = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .read, paths: ["\(repoDir.path)/Sources/View.swift"]),
            guardrail: .agentConsult, approval: .automatic,
            label: "Consult", workdir: "/tmp", policy: emptyDoc, consultScope: personalScope
        ) {} else {
            XCTFail("Expected personal agent consult to deny file reads")
        }
    }

    // MARK: - 10. Personal-Agent Firewall Read+Execute-Only Local Allowlist

    func testPersonalFirewallAllowlistReadExecuteOnlyAndBypassProtection() throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let scriptsDir = fakeHome.appendingPathComponent("workspace/scripts", isDirectory: true)
        let readonlyPackDir = scriptsDir.appendingPathComponent("readonly-pack", isDirectory: true)
        let nestedDir = readonlyPackDir.appendingPathComponent("sub", isDirectory: true)
        let siblingAllowedDir = fakeHome.appendingPathComponent("workspace/scripts-other", isDirectory: true)
        let otherRepoDir = fakeHome.appendingPathComponent("repos/app-repo", isDirectory: true)
        let workDir = fakeHome.appendingPathComponent("work", isDirectory: true)
        let externalTmp = root.appendingPathComponent("ext", isDirectory: true)

        for dir in [scriptsDir, readonlyPackDir, nestedDir, siblingAllowedDir, otherRepoDir, workDir, externalTmp] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let helperA = scriptsDir.appendingPathComponent("helper-a.py")
        let helperB = scriptsDir.appendingPathComponent("helper-b.sh")
        let helperABackup = scriptsDir.appendingPathComponent("helper-a.py.bak")
        let blockedBuild = scriptsDir.appendingPathComponent("build-disk.py")
        let blockedRelease = scriptsDir.appendingPathComponent("release-upload.py")
        let blockedSign = scriptsDir.appendingPathComponent("signing-key.rb")
        let blockedLaunch = scriptsDir.appendingPathComponent("launch-check.py")
        let packSQL = readonlyPackDir.appendingPathComponent("query.sql")
        let packNestedRunner = nestedDir.appendingPathComponent("runner.py")
        let siblingNote = siblingAllowedDir.appendingPathComponent("notes.txt")
        let otherRepoFile = otherRepoDir.appendingPathComponent("App.swift")
        let externalScript = externalTmp.appendingPathComponent("custom.py")

        for file in [helperA, helperB, helperABackup, blockedBuild, blockedRelease, blockedSign, blockedLaunch, packSQL, packNestedRunner, siblingNote, otherRepoFile, externalScript] {
            try "# fixture\n".write(to: file, atomically: true, encoding: .utf8)
        }

        // Symlinks for escape and indirection tests.
        let escapeLinkInPack = readonlyPackDir.appendingPathComponent("escape.py")
        try FileManager.default.createSymbolicLink(atPath: escapeLinkInPack.path, withDestinationPath: "../build-disk.py")
        let extLinkToBlocked = externalTmp.appendingPathComponent("ext-blocked")
        try FileManager.default.createSymbolicLink(atPath: extLinkToBlocked.path, withDestinationPath: blockedBuild.path)
        let extLinkToAllowed = externalTmp.appendingPathComponent("ext-allowed")
        try FileManager.default.createSymbolicLink(atPath: extLinkToAllowed.path, withDestinationPath: helperA.path)
        let extLinkToScriptsDir = externalTmp.appendingPathComponent("ext-scripts-dir")
        try FileManager.default.createSymbolicLink(atPath: extLinkToScriptsDir.path, withDestinationPath: scriptsDir.path)

        let storeDir = root.appendingPathComponent("home-store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let library = SharedRuleLibrary(fileURL: storeDir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: storeDir.appendingPathComponent("agents.json"), ruleLibrary: library)
        let personalAgent = try store.create(SpecialistAgentCreateInput(
            name: "Personal Ops",
            subtitle: "Daily schedules & summaries",
            canAccessCodingProjects: false
        ))
        XCTAssertFalse(personalAgent.canAccessCodingProjects)

        let allowlist = PersonalFirewallAllowlist(
            version: 1,
            readExecuteFiles: [
                "~/workspace/scripts/helper-a.py",
                "~/workspace/scripts/helper-b.sh",
            ],
            readExecuteDirectories: [
                "~/workspace/scripts/readonly-pack",
            ]
        )
        try store.allowlistStore.save(allowlist)

        let blockedPaths = [scriptsDir.path, otherRepoDir.path]
        let compiled = try XCTUnwrap(store.compiledPolicy(for: personalAgent.id, blockedProjectPaths: blockedPaths))
        XCTAssertFalse(compiled.canAccessCodingProjects)
        XCTAssertEqual(compiled.firewallAllowlist, allowlist)

        let context = AgentPolicyContext(
            home: AgentPolicyMatcher.canonical(fakeHome.path),
            worktree: AgentPolicyMatcher.canonical(workDir.path),
            project: nil,
            temporaryRoots: ["/tmp", AgentPolicyMatcher.canonical(externalTmp.path)],
            repository: { _ in nil },
            gitAuthor: { _ in nil }
        )
        let emptyDoc = AgentPolicyDocument(rules: [])

        func evaluate(_ request: CantripHomeActionRequest) -> AgentPolicyOutcome {
            AgentPolicyGate.decide(
                request,
                guardrail: .attended,
                approval: .automatic,
                label: "Personal Ops",
                workdir: workDir.path,
                policy: emptyDoc,
                context: context,
                agentPolicy: compiled
            )
        }

        func assertAllowed(_ request: CantripHomeActionRequest, _ message: String, line: UInt = #line) {
            let outcome = evaluate(request)
            if case .allow = outcome {
                return
            }
            XCTFail("\(message) — expected allow, got \(outcome)", line: line)
        }

        func assertFirewallDenied(_ request: CantripHomeActionRequest, _ message: String, line: UInt = #line) {
            let outcome = evaluate(request)
            if case .deny(let reason, let by) = outcome {
                XCTAssertTrue(reason.lowercased().contains("firewall"), "\(message) — unexpected deny reason: \(reason)", line: line)
                XCTAssertTrue(by.contains("Agent Firewall"), "\(message) — unexpected source: \(by)", line: line)
            } else {
                XCTFail("\(message) — expected firewall deny, got \(outcome)", line: line)
            }
        }

        // --- 1. Allowlisted reads & executes succeed ---
        assertAllowed(.init(kind: .read, paths: [helperA.path]), "exact path read")
        assertAllowed(.init(kind: .read, paths: ["~/workspace/scripts/helper-a.py"]), "tilde exact path read")
        assertAllowed(.init(kind: .read, paths: ["$HOME/workspace/scripts/helper-b.sh"]), "$HOME exact path read")
        assertAllowed(.init(kind: .read, paths: [readonlyPackDir.path]), "allowlisted dir read")
        assertAllowed(.init(kind: .read, paths: [packSQL.path]), "file inside allowlisted dir")
        assertAllowed(.init(kind: .read, paths: [packNestedRunner.path]), "nested file inside allowlisted dir")
        assertAllowed(.init(kind: .read, paths: [siblingNote.path]), "sibling folder with similar prefix")

        assertAllowed(.shell("\(helperB.path) status"), "direct script exec")
        assertAllowed(.shell("~/workspace/scripts/helper-b.sh add-event /tmp/event.json"), "tilde direct exec")
        assertAllowed(.shell("python3 \(helperA.path) --json"), "python3 exact helper")
        assertAllowed(.shell("/usr/bin/python3 -u ~/workspace/scripts/helper-a.py --pending /tmp/in.json 2>&1 | head -n 20"), "python3 -u with fd dup and pipe")
        assertAllowed(.shell("PYTHONDONTWRITEBYTECODE=1 python3 \(helperA.path) sync"), "leading env var assignment")
        assertAllowed(.shell("timeout 30 python3 \(helperA.path) --check"), "timeout wrapper")
        assertAllowed(.shell("cantrip secret run demo-item -- python3 \(helperA.path) --json"), "cantrip secret run wrapper")
        assertAllowed(.shell("bash \(helperB.path) list"), "bash running allowlisted shell helper")
        assertAllowed(.shell("python3 \(packNestedRunner.path) --summary"), "python3 running nested helper in allowlisted dir")
        assertAllowed(.shell("echo '[{\"id\":1}]' | python3 \(helperA.path) import"), "piped stdin data to allowlisted helper")
        assertAllowed(.shell("python3 \(helperA.path) import <<'EOF'\n[{\"id\":1}]\nEOF"), "heredoc stdin data to allowlisted helper")
        assertAllowed(
            .init(
                kind: .shell,
                command: "cat <<'EOF' > \(externalTmp.path)/payload.json && \(helperB.path) add \(externalTmp.path)/payload.json\n{\"ok\":true}\nEOF",
                paths: ["\(externalTmp.path)/payload.json", helperB.path],
                writesFiles: true
            ),
            "compound shell writing temp file outside blocked root then running allowlisted helper"
        )
        assertAllowed(.shell("python3 \(helperA.path) && bash \(helperB.path) status"), "chaining two allowlisted helpers")
        assertAllowed(.shell("cat \(helperA.path)"), "read-only cat on exact helper")
        assertAllowed(.shell("head -n 20 \(packSQL.path)"), "read-only head on allowlisted dir file")
        assertAllowed(.shell("sed -n '1,20p' \(packSQL.path)"), "read-only sed -n print")
        assertAllowed(.shell("ls -la \(readonlyPackDir.path)"), "read-only ls on allowlisted dir")
        assertAllowed(.shell("grep -n fixture \(packSQL.path)"), "read-only grep on allowlisted dir file")
        assertAllowed(.shell("sqlite3 \(externalTmp.path)/demo.db < \(packSQL.path)"), "input redirection from allowlisted file")
        assertAllowed(.shell("cd \(readonlyPackDir.path) && python3 sub/runner.py"), "cd into allowlisted dir then exec nested script")
        assertAllowed(.shell("bash -c 'python3 \(helperA.path) --json'"), "bash -c running allowlisted script")
        assertAllowed(.shell("python3 \(helperA.path) $(date +%Y-%m-%d)"), "allowlisted script with separate command substitution arg")

        // --- 2. Non-allowlisted scripts, backup files, root listings & other repos stay blocked ---
        for blocked in [blockedBuild, blockedRelease, blockedSign, blockedLaunch, helperABackup, otherRepoFile] {
            assertFirewallDenied(.init(kind: .read, paths: [blocked.path]), "read blocked file \(blocked.lastPathComponent)")
            assertFirewallDenied(.shell("python3 \(blocked.path)"), "exec blocked file \(blocked.lastPathComponent)")
            assertFirewallDenied(.shell("cat \(blocked.path)"), "cat blocked file \(blocked.lastPathComponent)")
        }
        assertFirewallDenied(.init(kind: .read, paths: [scriptsDir.path]), "list blocked scripts root")
        assertFirewallDenied(.shell("ls \(scriptsDir.path)"), "ls blocked scripts root")
        assertFirewallDenied(.shell("cd \(scriptsDir.path) && python3 helper-a.py"), "cd into blocked scripts root")
        assertFirewallDenied(.shell("cantrip secret run demo-item -- python3 \(blockedBuild.path)"), "secret run wrapper on blocked script")
        assertFirewallDenied(.shell("cat < \(blockedBuild.path)"), "input redirect from blocked script")
        assertFirewallDenied(.init(kind: .read, paths: [helperA.path, blockedBuild.path]), "multi-path read mixing allowlisted and blocked")

        // --- 3. Writes, modifications, deletes & redirections stay strictly blocked (even on allowlisted paths) ---
        assertFirewallDenied(.init(kind: .write, paths: [helperA.path]), "write tool targeting allowlisted exact file")
        assertFirewallDenied(.init(kind: .write, paths: [packSQL.path]), "write tool targeting allowlisted dir file")
        assertFirewallDenied(.init(kind: .write, paths: ["\(readonlyPackDir.path)/new.py"]), "write tool creating file inside allowlisted dir")
        assertFirewallDenied(.init(kind: .write, paths: [extLinkToAllowed.path]), "write tool through external symlink to allowlisted file")
        assertFirewallDenied(.init(kind: .write, paths: ["\(extLinkToScriptsDir.path)/new.py"]), "write tool through symlinked parent dir")

        for writeCmd in [
            "echo '# patch' >> \(helperA.path)",
            "echo '# patch' > \(helperA.path)",
            "python3 \(helperA.path) > \(readonlyPackDir.path)/out.txt",
            "python3 \(helperA.path) 2> \(helperA.path)",
            "python3 \(helperA.path) &> \(readonlyPackDir.path)/err.log",
            "python3 \(helperA.path) >& \(helperA.path)",
            "exec 3<> \(helperA.path)",
            "echo '# patch' > \(extLinkToAllowed.path)",
            "echo '# patch' > \(extLinkToScriptsDir.path)/new.py",
            "tee \(helperA.path)",
            "python3 \(helperA.path) | tee \(readonlyPackDir.path)/out.txt",
            "rm \(helperA.path)",
            "mv \(helperA.path) \(externalTmp.path)/moved.py",
            "cp \(externalTmp.path)/custom.py \(helperA.path)",
            "touch \(helperA.path)",
            "chmod +x \(helperA.path)",
            "mkdir \(readonlyPackDir.path)/newdir",
            "sed -i '' 's/a/b/' \(helperA.path)",
            "sed 'w \(helperA.path)' \(externalTmp.path)/custom.py",
            "perl -pi -e 's/a/b/' \(helperA.path)",
            "sort -o \(helperA.path) \(externalTmp.path)/custom.py",
            "dd if=\(externalTmp.path)/custom.py of=\(helperA.path)",
            "find \(readonlyPackDir.path) -delete",
            "git -C \(scriptsDir.path) status",
            "python3 -c \"open('\(helperA.path)', 'w').write('x')\"",
            "python3 - <<'EOF'\nopen('\(helperA.path)', 'w').write('x')\nEOF",
            "node -e \"require('fs').writeFileSync('\(helperA.path)', 'x')\"",
            "python3 \(externalScript.path) \(helperA.path)",
            "cd \(readonlyPackDir.path) && touch evil.py",
            "cd \(readonlyPackDir.path) && echo x > evil.py",
            "python3 \(helperA.path) --output \(readonlyPackDir.path)/out.json",
            "less -o \(helperA.path) \(externalTmp.path)/custom.py",
            "echo '# clobber' >| \(helperA.path)",
            "echo '# clobber' >| \(readonlyPackDir.path)/pwn.py",
            "uniq \(externalTmp.path)/custom.py \(helperA.path)",
            "uniq \(externalTmp.path)/custom.py \(readonlyPackDir.path)/pwn.py",
            "env -vu cat rm \(helperA.path)",
            "(exec -a cat rm \(helperA.path))",
            "python3 -c \"open('/\(otherRepoFile.path)','w').write('x')\"",
            "curl -s file://\(otherRepoFile.path)",
            "sed 'w\(otherRepoFile.path)' \(externalTmp.path)/custom.py",
            "sed 'r\(otherRepoFile.path)' \(externalTmp.path)/custom.py",
            "echo pwn > \(fakeHome.path)/repos/APP-REPO/NewFile.swift",
            "python3 -c \"open('\(fakeHome.path)/repos/APP-REPO/App.swift','w').write('x')\"",
            "cat \(fakeHome.path)/repos/APP-REPO/*.swift",
            "echo pwn > ~\(fakeHome.lastPathComponent)/repos/app-repo/App.swift",
            "cd \(readonlyPackDir.path) && cat \(externalTmp.path)/custom.py > ~+/../build-disk.py",
            "cd \(readonlyPackDir.path) && cd \(externalTmp.path) && echo pwn > ~-/../build-disk.py",
            "cd \(readonlyPackDir.path) && cat \(externalTmp.path)/custom.py > \"$PWD/../build-disk.py\"",
            "cd \(readonlyPackDir.path) && cat *",
            "X=../build-disk.py; cd \(readonlyPackDir.path) && cat \"$X\"",
            "cd \(readonlyPackDir.path) && cd \(externalTmp.path) && cd - && echo pwn > ../build-disk.py",
            "pushd \(readonlyPackDir.path) && pushd \(externalTmp.path) && popd && echo pwn > ../build-disk.py",
            "cd \(readonlyPackDir.path) && (cd /nonexistent-dir-xyz || echo pwn > ../build-disk.py)",
            "cd \(readonlyPackDir.path) && test -z x && cd \(externalTmp.path); echo pwn > ../build-disk.py",
            "CDPATH=\(fakeHome.path)/workspace cd scripts && echo pwn > build-disk.py",
            "cd \(readonlyPackDir.path) && sed -- 'w evil.py' query.sql",
            "cd \(readonlyPackDir.path) && sed -e '1p' -ne 'w evil.py' query.sql",
            "cd \(readonlyPackDir.path) && sed -ewpwn.py query.sql",
            "cd \(readonlyPackDir.path) && sed 's|a|b|w out.py' query.sql",
            "sort -uo\(extLinkToAllowed.path) \(externalTmp.path)/custom.py",
            "echo pwn > ~/workspace/$'\\x73cripts'/build-disk.py",
            "cd \(readonlyPackDir.path) && cat $'\\'' ; echo pwn > ../build-disk.py #'",
        ] {
            assertFirewallDenied(.shell(writeCmd), "write/mutate blocked: \(writeCmd)")
        }

        // Case-insensitive APFS write tool check.
        assertFirewallDenied(
            .init(kind: .write, paths: ["\(fakeHome.path)/repos/APP-REPO/NewFile.swift"]),
            "case-variant write tool targeting blocked repo"
        )

        // --- 4. Symlink escapes, traversal, wildcards, variable indirection & compound chaining stay blocked ---
        assertFirewallDenied(.init(kind: .read, paths: [escapeLinkInPack.path]), "read symlink escape inside allowlisted dir")
        assertFirewallDenied(.shell("python3 \(escapeLinkInPack.path)"), "exec symlink escape inside allowlisted dir")
        assertFirewallDenied(.init(kind: .read, paths: [extLinkToBlocked.path]), "read external symlink to blocked file")
        assertFirewallDenied(.shell("python3 \(extLinkToBlocked.path)"), "exec external symlink to blocked file")
        assertFirewallDenied(.shell("cd \(externalTmp.path) && python3 ext-blocked"), "bare symlink filename in cwd to blocked file")
        assertFirewallDenied(.shell("bash -c 'python3 \(extLinkToBlocked.path)'"), "bash -c with external symlink to blocked file")
        assertFirewallDenied(.shell("bash -o errexit -c 'python3 \(extLinkToBlocked.path)'"), "bash -o opt -c with external symlink to blocked file")
        assertFirewallDenied(.shell("bash -c -- 'echo pwn > \(extLinkToBlocked.path)'"), "bash -c -- with external symlink")
        assertFirewallDenied(.shell("bash --rcfile /dev/null -c 'echo pwn > \(extLinkToBlocked.path)'"), "bash --rcfile -c with external symlink")
        assertFirewallDenied(.shell("bash <<< 'echo pwn > \(extLinkToBlocked.path)'"), "bash here-string with external symlink")
        assertFirewallDenied(.shell("env -vu cat sh -c 'cat \(extLinkToBlocked.path)'"), "env combined flag hiding sh -c external symlink")
        assertFirewallDenied(
            .shell("cd \(readonlyPackDir.path) && bash -o errexit -c \"bash -o errexit -c \\\"bash -o errexit -c 'bash -o errexit -c \\\\\\\"echo pwn > ../build-disk.py\\\\\\\"'\\\"\""),
            "deeply nested bash -c fails closed at max depth"
        )
        assertFirewallDenied(.shell("grep -R fixture \(readonlyPackDir.path)"), "grep -R following symlinks inside allowlisted dir")
        assertFirewallDenied(.shell("rg -L fixture \(readonlyPackDir.path)"), "rg -L following symlinks inside allowlisted dir")
        assertFirewallDenied(.shell("ls -L \(readonlyPackDir.path)"), "ls -L following symlinks inside allowlisted dir")
        assertFirewallDenied(.shell("diff -rN \(externalTmp.path) \(readonlyPackDir.path)"), "diff -r following symlinks inside allowlisted dir")
        assertFirewallDenied(.shell("grep -f\(extLinkToBlocked.path) fixture \(externalTmp.path)/custom.py"), "glued short flag to external symlink")
        assertFirewallDenied(.shell("grep -nf\(extLinkToBlocked.path) fixture \(externalTmp.path)/custom.py"), "combined short flags glued to external symlink")
        assertFirewallDenied(.shell("cat ~/workspace/scripts/readonly-pack/\"$(echo ../build-disk.py)\""), "quoted command substitution escape from allowlisted dir")
        assertFirewallDenied(.shell("cat ~/workspace/'scripts'/readonly-pack/$(echo ../build-disk.py)"), "quoted blocked root with command substitution escape")
        assertFirewallDenied(.shell("cat ~/workspace/[s]cripts/build-disk.py"), "character-class glob on blocked root name")
        assertFirewallDenied(.shell("rm ~/workspace/script?/helper-a.py"), "question-mark glob on blocked root name")
        assertFirewallDenied(.shell("cp \(externalTmp.path)/custom.py ~/workspace/script*/helper-a.py"), "wildcard glob on blocked root name")
        assertFirewallDenied(.shell("cat ~/repos/{app-repo,other}/App.swift"), "brace expansion on blocked root name")

        for bypassCmd in [
            "python3 \(readonlyPackDir.path)/../build-disk.py",
            "cat \(readonlyPackDir.path)/../helper-a.py",
            "cat \(nestedDir.path)/../../release-upload.py",
            "cd \(readonlyPackDir.path) && python3 ../build-disk.py",
            "cd \(readonlyPackDir.path) && cd .. && python3 build-disk.py",
            "cat ~/workspace/scripts/*.py",
            "cat ~/workspace/scripts/helper-*.py",
            "cat ~/workspace/scripts/{helper-a,build-disk}.py",
            "cat ~/workspace/scripts/readonly-pack/*.sql",
            "S=~/workspace/scripts; python3 \"$S/build-disk.py\"",
            "python3 \"$HOME/workspace/scripts/$TARGET\"",
            "cat ~/workspace/scripts/$(echo build-disk.py)",
            "cat ~/workspace/scripts/readonly-pack/$(echo ../build-disk.py)",
            "python3 \(helperA.path) && python3 \(blockedBuild.path)",
            "python3 \(helperA.path); cat \(blockedRelease.path)",
            "python3 \(helperA.path) --note \"$(cat \(blockedSign.path))\"",
            "bash -c 'python3 \(helperA.path) && python3 \(blockedBuild.path)'",
            "bash -c 'echo x > \"$1\"' _ \(helperA.path)",
            "python3 \(helperA.path) --config=\(blockedBuild.path)",
            "echo \(helperA.path) | xargs rm",
        ] {
            assertFirewallDenied(.shell(bypassCmd), "bypass blocked: \(bypassCmd)")
        }

        // --- 5. Store fail-closed behavior, hot reload, overly-broad dir rejection & noShell precedence ---
        // Overly-broad readExecuteDirectories entries (blocked root itself, home, `/`, or a nested blocked root) cannot bypass firewall.
        let overlyBroad = PersonalFirewallAllowlist(
            version: 1,
            readExecuteFiles: [],
            readExecuteDirectories: ["/", "~", scriptsDir.path]
        )
        let nestedBlockedPaths = [fakeHome.appendingPathComponent("workspace").path, scriptsDir.path]
        for candidateBlocked in [blockedPaths, nestedBlockedPaths] {
            let broadPolicy = try XCTUnwrap(store.compiledPolicy(
                for: personalAgent.id,
                blockedProjectPaths: candidateBlocked,
                firewallAllowlist: overlyBroad
            ))
            let broadOutcome = AgentPolicyGate.decide(
                .shell("python3 \(blockedBuild.path)"),
                guardrail: .attended,
                approval: .automatic,
                label: "Personal Ops",
                workdir: workDir.path,
                policy: emptyDoc,
                context: context,
                agentPolicy: broadPolicy
            )
            if case .deny = broadOutcome {} else {
                XCTFail("Overly-broad or nested directory entry must never defeat blocked project root, got \(broadOutcome)")
            }
        }

        // Malformed local JSON fails closed to empty allowlist (and hot-reloads on edit).
        try "{ not valid json".write(to: store.allowlistStore.fileURL, atomically: true, encoding: .utf8)
        XCTAssertTrue(store.allowlistStore.current().isEmpty)
        let failClosedPolicy = try XCTUnwrap(store.compiledPolicy(for: personalAgent.id, blockedProjectPaths: blockedPaths))
        if case .deny = AgentPolicyGate.decide(
            .shell("python3 \(helperA.path)"),
            guardrail: .attended,
            approval: .automatic,
            label: "Personal Ops",
            workdir: workDir.path,
            policy: emptyDoc,
            context: context,
            agentPolicy: failClosedPolicy
        ) {} else {
            XCTFail("Malformed allowlist JSON must fail closed")
        }

        // Restoring valid JSON reloads automatically and re-enables allowlisted helper execution.
        try store.allowlistStore.save(allowlist)
        XCTAssertEqual(store.allowlistStore.current(), allowlist)

        // Hard `noShell` guardrail still takes precedence over allowlisted shell helpers.
        let noShellRule = try library.create(
            instruction: "Never run shell commands",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            guardrailSpec: AgentGuardrailSpec(preset: .noShell)
        )
        _ = try store.update(id: personalAgent.id, patch: SpecialistAgentPatch(
            sharedRuleLinks: [AgentRuleLink(ruleID: noShellRule.id, paused: false)]
        ))
        let noShellPolicy = try XCTUnwrap(store.compiledPolicy(for: personalAgent.id, blockedProjectPaths: blockedPaths))
        let noShellOutcome = AgentPolicyGate.decide(
            .shell("python3 \(helperA.path)"),
            guardrail: .attended,
            approval: .automatic,
            label: "Personal Ops",
            workdir: workDir.path,
            policy: emptyDoc,
            context: context,
            agentPolicy: noShellPolicy
        )
        if case .deny(let reason, _) = noShellOutcome {
            XCTAssertTrue(reason.contains("no-shell"))
        } else {
            XCTFail("noShell guardrail must still deny allowlisted helper execution, got \(noShellOutcome)")
        }

        // CantripHomeActionPolicy write-protects the default firewall-allowlist.json inside CantripHomeStore.rootDirectory.
        let homeEnv = CantripHomeActionPolicy.Environment.current(workdir: workDir.path)
        let defaultAllowlistPath = CantripHomeStore.rootDirectory
            .appendingPathComponent(PersonalFirewallAllowlistStore.defaultFileName).path
        let protectedDecision = CantripHomeActionPolicy.evaluate(
            .write(defaultAllowlistPath),
            mode: .attended,
            approval: .automatic,
            environment: homeEnv
        )
        XCTAssertEqual(protectedDecision.verdict, .deny, "Local firewall allowlist must stay write-protected from Home/agents")
    }

    func testPersonalAgentAllowlistedHelperWithMultiObjectJSONStdinAndGuardrails() throws {
        let root = try makeTempDir()
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let scriptsDir = fakeHome.appendingPathComponent("workspace/scripts", isDirectory: true)
        let otherRepoDir = fakeHome.appendingPathComponent("repos/app-repo", isDirectory: true)
        for dir in [scriptsDir, otherRepoDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let receiptHelper = scriptsDir.appendingPathComponent("file-receipts.py")
        let blockedHelper = scriptsDir.appendingPathComponent("unlisted-helper.py")
        let repoFile = otherRepoDir.appendingPathComponent("App.swift")
        for file in [receiptHelper, blockedHelper, repoFile] {
            try "# fixture\n".write(to: file, atomically: true, encoding: .utf8)
        }

        let storeDir = root.appendingPathComponent("home-store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let library = SharedRuleLibrary(fileURL: storeDir.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: storeDir.appendingPathComponent("agents.json"), ruleLibrary: library)

        let spendRule = try library.create(
            title: "Ask Before Spending",
            instruction: "Always pause and ask for explicit approval before spending money, booking flights, or deleting records.",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            guardrailSpec: AgentGuardrailSpec(preset: .approvalBeforeSpending)
        )
        let readOnlySharedRule = try library.create(
            title: "Keep Personal & Homelab MCPs Read-Only",
            instruction: "Keep personal and homelab MCP tools strictly read-only.",
            kind: .guardrail,
            category: "safety",
            enabled: true,
            guardrailSpec: AgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: ["personal", "homelab"])
        )
        let privacyRule = try library.create(
            title: "Keep Private Data Local",
            instruction: "Never pass raw account numbers, secrets, or tokens across agents; keep personal mail local.",
            kind: .guardrail,
            category: "privacy",
            enabled: true
        )

        let financeCoach = try store.create(SpecialistAgentCreateInput(
            name: "Finance Coach",
            subtitle: "Personal finance & bills",
            sharedRuleLinks: [
                AgentRuleLink(ruleID: spendRule.id, paused: false),
                AgentRuleLink(ruleID: readOnlySharedRule.id, paused: false),
                AgentRuleLink(ruleID: privacyRule.id, paused: false),
            ],
            customRules: [
                AgentCustomRule(
                    instruction: "Keep finance, archive, and mail MCP tools strictly read-only.",
                    kind: .guardrail,
                    category: "finance",
                    enabled: true,
                    guardrailSpec: AgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: ["homelab", "personal"])
                ),
            ],
            allowedMCPServers: ["homelab", "personal", "cantrip_code"],
            canAccessCodingProjects: false
        ))

        let allowlist = PersonalFirewallAllowlist(
            version: 1,
            readExecuteFiles: ["~/workspace/scripts/file-receipts.py"],
            readExecuteDirectories: []
        )
        try store.allowlistStore.save(allowlist)

        let blockedPaths = [scriptsDir.path, otherRepoDir.path]
        let compiled = try XCTUnwrap(store.compiledPolicy(for: financeCoach.id, blockedProjectPaths: blockedPaths))
        XCTAssertFalse(compiled.canAccessCodingProjects)

        let context = AgentPolicyContext(
            home: AgentPolicyMatcher.canonical(fakeHome.path),
            worktree: AgentPolicyMatcher.canonical(fakeHome.path),
            project: nil,
            temporaryRoots: ["/tmp"],
            repository: { _ in nil },
            gitAuthor: { _ in nil }
        )
        let emptyDoc = AgentPolicyDocument(rules: [])

        func decide(_ request: CantripHomeActionRequest) -> AgentPolicyOutcome {
            AgentPolicyGate.decide(
                request,
                guardrail: .unattended,
                approval: .automatic,
                label: "Bills monitor",
                workdir: fakeHome.path,
                policy: emptyDoc,
                context: context,
                agentPolicy: compiled
            )
        }

        // 4+ JSON objects (5 keys each => 5^4 = 625 > 64 naive brace combinations) piped into allowlisted helper.
        let fourItemJSON = #"[{"rowid":1001,"provider":"Acme Mobile","type":"Notice","amount":45.00,"date":"2026-12-09"},{"rowid":1002,"provider":"CloudDNS","type":"Receipt","amount":39.99,"date":"2026-12-09"},{"rowid":1003,"provider":"CloudDNS","type":"Receipt","amount":39.99,"date":"2026-12-09"},{"rowid":1004,"provider":"DevDB","type":"Receipt","amount":25.00,"date":"2026-12-09"}]"#
        let escapedDoubleJSON = fourItemJSON.replacingOccurrences(of: "\"", with: "\\\"")

        let repoSubdir = otherRepoDir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: repoSubdir, withIntermediateDirectories: true)
        let symlinkToRepoSubdir = fakeHome.appendingPathComponent("link-to-sub")
        try FileManager.default.createSymbolicLink(atPath: symlinkToRepoSubdir.path, withDestinationPath: repoSubdir.path)

        let allowedCommands = [
            "echo '\(fourItemJSON)' | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file 2>&1 | tail -20",
            "echo \"\(escapedDoubleJSON)\" | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            "printf '%s' '\(fourItemJSON)' | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            "/usr/bin/python3 ~/workspace/scripts/file-receipts.py file <<< '\(fourItemJSON)'",
            "/usr/bin/python3 ~/workspace/scripts/file-receipts.py file <<'EOF'\n\(fourItemJSON)\nEOF",
            "PAYLOAD='\(fourItemJSON)'; printf '%s' \"$PAYLOAD\" | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            "export PAYLOAD='\(fourItemJSON)'; printf '%s' \"$PAYLOAD\" | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            "env PAYLOAD='\(fourItemJSON)' /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
        ]
        for cmd in allowedCommands {
            let outcome = decide(.shell(cmd))
            if case .allow = outcome {} else {
                XCTFail("Expected allow for allowlisted helper with piped JSON (\(cmd)), got \(outcome)")
            }
        }

        // Even if the backend puts a quoted multi-object JSON payload containing a slash into possiblePaths, it must not false-positive.
        let slashJSON = #"[{"rowid":1001,"provider":"Cloud/DNS","type":"Notice","amount":45.00,"date":"2026-12-09"},{"rowid":1002,"provider":"Acme/Web","type":"Receipt","amount":19.99,"date":"2026-12-09"},{"rowid":1003,"provider":"Dev/DB","type":"Receipt","amount":25.00,"date":"2026-12-09"},{"rowid":1004,"provider":"Host/Net","type":"Receipt","amount":12.00,"date":"2026-12-09"}]"#
        let withPossiblePaths = CantripHomeActionRequest(
            kind: .shell,
            command: "echo '\(slashJSON)' | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            paths: [slashJSON, "/usr/bin/python3", "~/workspace/scripts/file-receipts.py"]
        )
        if case .allow = decide(withPossiblePaths) {} else {
            XCTFail("Expected allow when quoted multi-object JSON appears in possiblePaths, got \(decide(withPossiblePaths))")
        }

        // Non-allowlisted scripts, unquoted JSON-shaped brace/glob bypasses, brace bombs, quote/escape desyncs,
        // `${...}` inside braces, double-quoted `$PWD`/`${HOME:-}`, sequence ranges + overflow bounds,
        // post-glob `.`/`..`, symlink pre-glob `..`, mixed/JSON-split assignments, line continuations,
        // relative glued short flags, and nested `bash -c` escapes ALL remain DENIED (never crash).
        let homeNoSlash = String(fakeHome.path.dropFirst())
        let deniedCommands = [
            "echo '\(fourItemJSON)' | /usr/bin/python3 ~/workspace/scripts/unlisted-helper.py file",
            "echo '[{\"path\":\"~/repos/app-repo/App.swift\"}]' | /usr/bin/python3 ~/workspace/scripts/file-receipts.py file",
            // Unquoted JSON-shaped brace+glob tricks
            #"cat {\"a\":\"x,~/[r]epos/app-repo/App.swift,y\"}"#,
            #"cat {'"a":"x',~/repo{s,z}/app-repo/App.swift,'y"'}"#,
            // Brace-bomb (>64 combinations) attacks from non-ancestor cwd, with `..`, or with unexpanded vars
            "cd /tmp && cat {\(fakeHome.path)/[r]epos/app-repo/App.swift,a,b,c,d,e}{,1,2,3,4,5}{,x,y}",
            "cat ~/Downloads/{.,a,b,c,d}/{.,1,2,3,4}/{.,x,y,z,w}/../[r]epos/app-repo/App.swift",
            "cat ${HOME:-}/repos/{app-repo,a,b,c,d}/{.,1,2,3,4}/{.,x,y,z,w}/App.swift",
            "cat $PWD/repos/{app-repo,a,b,c,d}/{.,1,2,3,4}/{.,x,y,z,w}/App.swift",
            "cat ~/repos/{a,b,c,d,e}/{1,2,3,4,5}/{x,y,z,w}/App.swift",
            // Escaped/quoted `$` before `{`, quoted/escaped `}` or `{` inside braces, `${...}` inside braces, nested braces
            #"cat {\$,~/[r]epos/app-repo/App.swift}"#,
            #"cat \${x,}/../[r]epos/app-repo/App.swift"#,
            #"cat '$'{x,~/repo{s,z}/app-repo/App.swift}"#,
            "cat \"$\"{x,\(fakeHome.path)/[r]epos/app-repo/App.swift}",
            #"cat ~/repo{\},s}/app-repo/App.swift"#,
            #"cat ~/repo{"a}b",s}/app-repo/App.swift"#,
            #"cat ~/repo{\{,s}/app-repo/App.swift"#,
            "cat ~/repo{${EMPTY}x,s}/app-repo/App.swift",
            "cat ~/repo{r..s}/app-repo/App.swift",
            "cat /tmp/{}/../../../\(homeNoSlash)/repo{s,z}/app-repo/App.swift",
            // Double-quoted `$PWD`/`${HOME:-}` + small brace expansion & mid-path `$VAR` after `~/`
            "cat \"$PWD\"/repos/{app-repo,a}/App.swift",
            "cat \"${HOME:-}\"/repos/{app-repo,a}/App.swift",
            "cat ~/$EMPTY/[r]epos/app-repo/App.swift",
            // Post-glob `.`, glob-obfuscated `..`, and pre-glob symlink-then-`..`
            "cat ~/[r]epos/./app-repo/App.swift",
            "cat /tmp/.?/.?/\(homeNoSlash)/[r]epos/app-repo/App.swift",
            "cat /tmp/..*/..*/\(homeNoSlash)/[r]epos/app-repo/App.swift",
            "cat ~/[r]epos/.*/app-repo/App.swift",
            "cat /tmp/[t]*/../../\(homeNoSlash)/[r]epos/app-repo/App.swift",
            "cat ~/link-to-sub/../[A]pp.swift",
            // Integer-overflow sequence bounds (must fail closed cleanly without trapping)
            "cat ~/repos/{-1..9223372036854775807}/App.swift",
            "cat ~/repos/{-9223372036854775808..1}/App.swift",
            "cat ~/repos/app-repo/{1..10..-9223372036854775808}/App.swift",
            // Mixed-quote & JSON word-split variable assignments
            "X=~/'[r]epos/app-repo/App.swift'*; cat $X",
            "export X='\(fakeHome.path)/[r]epos/app-repo/App.swift'*; cat $X",
            "X='{\"a\":\"x \(fakeHome.path)/[r]epos/app-repo/App.swift y\"}'; cat $X",
            // Line continuation & relative glued short flag
            "cat ~/rep\\\nos/app-repo/App.swift",
            "sort -o./repos/app-repo/App.swift /dev/null",
            // Standard brace / ${HOME} + brace / nested bash -c / quoted glob assignment
            "cat ~/repos/{app-repo,other}/App.swift",
            "cat ${HOME}/repos/{app-repo,other}/App.swift",
            "bash -c 'cat ~/repos/{app-repo,other}/App.swift'",
            "bash -c 'cat ~/workspace/[s]cripts/unlisted-helper.py'",
            "X='~/workspace/[s]cripts/unlisted-helper.py'; cat $X",
            "export BAD='~/repos/{app-repo,other}/App.swift'",
        ]
        for cmd in deniedCommands {
            let outcome = decide(.shell(cmd))
            if case .deny(let reason, _) = outcome {
                XCTAssertTrue(reason.lowercased().contains("firewall"), "Unexpected deny reason for \(cmd): \(reason)")
            } else {
                XCTFail("Expected firewall deny for \(cmd), got \(outcome)")
            }
        }

        // Arbitrary inline python touching spending keywords stays gated by Finance Coach's approval guardrail.
        let inlinePython = decide(.shell("cd /tmp && python3 - <<'EOF'\nprovider = 'paypal'\nprint(provider)\nEOF"))
        if case .ask = inlinePython {} else {
            XCTFail("Arbitrary inline python matching spending guardrail must remain gated (.ask), got \(inlinePython)")
        }

        // Mutating MCP call stays denied by readOnlyMCP guardrail.
        let mutatingMCP = decide(CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "firefly_delete_transaction"))
        if case .deny(let reason, _) = mutatingMCP {
            XCTAssertTrue(reason.lowercased().contains("read-only"))
        } else {
            XCTFail("Mutating homelab MCP tool must remain denied, got \(mutatingMCP)")
        }
    }
}
