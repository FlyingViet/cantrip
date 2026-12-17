import Foundation
import XCTest
@preconcurrency @testable import Cantrip

@MainActor
final class FamiliarBotsXCTests: XCTestCase {
    private final class FixtureBackend: Backend {
        let kind: BackendKind = .copilot
        var requests: [BackendRequest] = []
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            requests.append(request)
            DispatchQueue.main.async {
                onEvent(.textDelta("Fixture report ready."))
                onEvent(.done)
            }
        }
        func cancel() {}
        func reset() {}
    }

    private var ids: [UUID] = []
    private var bots: SpecialistAgentStore { .shared }

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
    }

    override func tearDown() async throws {
        for id in ids {
            for task in CantripHomeStore.shared.tasks where task.ownerAgentID == id {
                try CantripHomeStore.shared.delete(id: task.id)
            }
            for event in EventTriggerEngine.shared.list() where event.targetAgentID == id {
                try EventTriggerEngine.shared.remove(id: event.id)
            }
            for page in HomeSpaces.shared.all where page.ownerAgentID == id {
                try HomeSpaces.shared.delete(page.id)
            }
            try bots.delete(id: id)
        }
        ids = []
        try await super.tearDown()
    }

    private func bot(_ name: String) throws -> SpecialistAgent {
        let agent = try bots.create(.init(name: name, subtitle: "Test focus", expertise: "Use short answers.",
                                          sharedRuleLinks: [], showInCantrip: false, isFamiliarBot: true))
        ids.append(agent.id)
        return agent
    }

    func testOwnerRoutesRejectUnpairedRequestsAndSeparateNotebookFromProfile() async throws {
        let previous = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = previous }
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        let port = Int.random(in: 24_000...39_000)
        let pairing = UUID().uuidString
        server.start(port: port, token: pairing, servesLAN: false)
        defer { server.stop() }
        func call(_ path: String, body: [String: Any]? = nil, paired: Bool = true) async throws -> (Int, Data) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")))
            if paired { request.setValue("Bearer \(pairing)", forHTTPHeaderField: "Authorization") }
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse).statusCode, data)
        }
        let create = try await call("agents/bots", body: ["name": "Notebook", "subtitle": "Research",
            "canAccessCodingProjects": true, "allowedMCPServers": ["ungranted"]])
        XCTAssertEqual(create.0, 201)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: create.1) as? [String: Any])
        let profile = try XCTUnwrap(response["agent"] as? [String: Any])
        let id = try XCTUnwrap((profile["id"] as? String).flatMap(UUID.init(uuidString:)))
        ids.append(id)
        XCTAssertEqual(profile["canAccessCodingProjects"] as? Bool, false)
        XCTAssertEqual(profile["allowedMCPServers"] as? [String], [])
        let path = "agents/\(id)/bot"
        let denied = try await call(path, paired: false)
        XCTAssertEqual(denied.0, 401)
        let loaded = try await call(path)
        let panel = try JSONDecoder().decode(FamiliarBotPanel.self, from: loaded.1)
        let update = try await call(path, body: ["action": "memory", "revision": panel.revision.uuidString, "text": "Prefer amethyst headings"])
        XCTAssertEqual(try JSONDecoder().decode(FamiliarBotPanel.self, from: update.1).memory, "Prefer amethyst headings")
        let listing = try await call("agents")
        XCTAssertFalse(String(decoding: listing.1, as: UTF8.self).contains("amethyst"))
        let refused = try await call("sessions/\(id)/messages", body: ["text": "password: fictional-value"])
        XCTAssertEqual(refused.0, 422)
        XCTAssertTrue(try XCTUnwrap(manager.agentSessions[id]).messages.isEmpty)
    }

    func testHandoffAndSkillsOnlyDeliverExplicitContentAndRecheckGrants() async throws {
        let first = try bot("Organizer"), second = try bot("Reviewer")
        let manager = SessionManager()
        let fixture = FixtureBackend()
        manager.removeAgentSession(id: second.id)
        let overrides: [BackendKind: Backend] = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, fixture as Backend) })
        let target = manager.ensureAgentSession(for: second) {
            ChatSession(id: $0, copilotBackend: fixture, specialistAgentID: $0, backendOverrides: overrides)
        }
        let previous = PrivacyGate.shared.policy
        defer { PrivacyGate.shared.policy = previous }
        PrivacyGate.shared.policy = {
            var policy = AgentPolicyDocument()
            policy.privacyGate.enabled = false
            return policy
        }
        try bots.applyBotChange(.init(action: .memory, revision: try bots.botPanel(first.id).revision, text: "Private cactus notes"),
                                to: first.id, manager: manager)
        let handoff = FamiliarBotChange(action: .handoff, id: second.id, text: "Review the lavender brief.")
        XCTAssertThrowsError(try bots.applyBotChange(handoff, to: first.id, manager: manager))
        try bots.applyBotChange(.init(action: .link, id: second.id, enabled: true), to: first.id, manager: manager)
        bots.load()
        XCTAssertEqual(try bots.botPanel(first.id).memory, "Private cactus notes")
        XCTAssertEqual(try bots.botPanel(second.id).collaborators, [first.id])
        try bots.applyBotChange(handoff, to: first.id, manager: manager)
        for _ in 0..<100 where target.isStreaming { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(try XCTUnwrap(fixture.requests.last).prompt.contains("lavender brief"))
        XCTAssertFalse(try XCTUnwrap(fixture.requests.last).prompt.contains("cactus"))
        try bots.applyBotChange(.init(action: .link, id: first.id, enabled: false), to: second.id, manager: manager)
        XCTAssertThrowsError(try bots.applyBotChange(handoff, to: first.id, manager: manager))
        try bots.applyBotChange(.init(action: .skill, revision: try bots.botPanel(first.id).revision,
                                       name: "Sort", text: "Sort using the sample rubric.", readers: [second.id]), to: first.id, manager: manager)
        let shared = try XCTUnwrap(bots.botPanel(second.id).skills.first)
        try bots.applyBotChange(.init(action: .runSkill, id: shared.id), to: second.id, manager: manager)
        for _ in 0..<100 where target.isStreaming { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(try XCTUnwrap(fixture.requests.last).prompt.contains("sample rubric"))
        XCTAssertEqual(fixture.requests.count, 2)
        XCTAssertTrue(try XCTUnwrap(manager.agentSessions[first.id]).messages.isEmpty)
    }

    func testEventWatchAndRoomMembership() async throws {
        let a = try bot("Monitor"), b = try bot("Writer")
        let engine = EventTriggerEngine.shared
        let freeDisk = engine.freeDiskGBProvider, deliver = engine.onDeliverWake
        defer { engine.freeDiskGBProvider = freeDisk; engine.onDeliverWake = deliver }
        var targets: [UUID] = []
        engine.onDeliverWake = { spec, _ in if let id = spec.targetAgentID { targets.append(id) } }
        engine.freeDiskGBProvider = { 12 }
        try bots.applyBotChange(.init(action: .watch, name: "Storage warning", diskThresholdGB: 20), to: a.id, manager: nil)
        let watch = try XCTUnwrap(bots.botPanel(a.id).routines.first)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .toggleWatch, id: watch.id, enabled: false), to: b.id, manager: nil))
        _ = engine.evaluateWatchers()
        _ = engine.evaluateWatchers()
        XCTAssertEqual(targets, [a.id])
        let rooms = FamiliarTeamStore(fileURL: bots.fileURL.deletingLastPathComponent().appendingPathComponent("bot-rooms.json"))
        let room = try rooms.createRoom(name: "Notes", memberAgentIDs: [a.id])
        var speakers: [UUID] = []
        rooms.agentResponder = { agent, _, _ in speakers.append(agent.id); return "Noted." }
        _ = try await rooms.postUserMessage(roomID: room.id, text: "@Writer review", agents: [a, b])
        XCTAssertEqual(speakers, [a.id])
        _ = try rooms.setMascotPresence(roomID: room.id, agentID: b.id, speaking: true)
        _ = try await rooms.postUserMessage(roomID: room.id, text: "Continue", agents: [a, b])
        XCTAssertEqual(speakers, [a.id, a.id, b.id])
    }

    func testPrivateNotesTranscriptsAndWorkspaceSurviveReopen() throws {
        let first = try bot("Editor"), second = try bot("Planner")
        let manager = SessionManager()
        let a = manager.ensureAgentSession(for: first), b = manager.ensureAgentSession(for: second)
        let initial = try bots.botPanel(first.id)
        try bots.applyBotChange(.init(action: .memory, revision: initial.revision, text: "Prefer the willow outline."),
                                to: first.id, manager: manager)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .memory, revision: initial.revision, text: "Stale edit"),
                                                     to: first.id, manager: manager))
        a.appendLocalExchange(prompt: "First question", reply: "First answer")
        b.appendLocalExchange(prompt: "Another question", reply: "Different answer")
        bots.load()
        let relaunched = SessionManager()
        let restored = try XCTUnwrap(relaunched.agentSessions[first.id])
        XCTAssertEqual(restored.messages.map(\.text), ["First question", "First answer"])
        XCTAssertEqual(relaunched.agentSessions[second.id]?.messages.last?.text, "Different answer")
        XCTAssertNotEqual(a.workdir, b.workdir)
        XCTAssertEqual(restored.workdir, try FamiliarBotNotebook.prepareWorkspace(first.id).path)
        XCTAssertTrue(restored.specialistAgentTurnContext(query: "outline").contains("willow"))
        XCTAssertFalse(b.specialistAgentTurnContext(query: "outline").contains("willow"))
        let consult = TabAskChild.agentConsultPrompt(question: "Critique this title", askerTitle: "Planner",
            agent: first, session: restored, context: restored.questionContext(), memory: "another private vault")
        XCTAssertFalse(consult.contains("willow"))
        XCTAssertFalse(consult.contains("another private vault"))
        let panel = try bots.botPanel(first.id)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .memory, revision: panel.revision,
                                                           text: "password: fictional-value"), to: first.id, manager: nil))
        XCTAssertEqual(try bots.botPanel(first.id).memory, "Prefer the willow outline.")
        try bots.applyBotChange(.init(action: .memory, revision: panel.revision, text: ""), to: first.id, manager: nil)
        XCTAssertFalse(restored.specialistAgentTurnContext(query: "outline").contains("willow"))
    }

    func testGeneratedFilesAreInertAndScopedToTheOwner() throws {
        let a = try bot("Studio"), b = try bot("Copy desk")
        let manager = SessionManager()
        let session = manager.ensureAgentSession(for: a)
        let payload = #"{"title":"Field notes","text":"Inspect the sample draft."}"#
        session.messages = [ChatMessage(role: .assistant, text: "```cantrip-artifact\n\(payload)\n```")]
        session.processCantripHomeBlocks()
        XCTAssertTrue(session.messages.last?.text.contains("Saved") == true)
        let output = try XCTUnwrap(bots.botPanel(a.id).files.first)
        XCTAssertEqual(output.text, "Inspect the sample draft.")
        XCTAssertTrue(try bots.botPanel(b.id).files.isEmpty)
        XCTAssertThrowsError(try FamiliarBotNotebook.saveOutput(#"{"title":"No file","path":"other"}"#, owner: a.id))
        XCTAssertThrowsError(try FamiliarBotNotebook.saveOutput(#"{"title":"No secret","text":"password: fictional-value"}"#, owner: a.id))
        XCTAssertEqual(try bots.botPanel(a.id).files.count, 1)
    }

    func testPageAndSkillGrantsAreExplicitAndRevocable() throws {
        let a = try bot("Writer"), b = try bot("Reader")
        let manager = SessionManager()
        let session = manager.ensureAgentSession(for: a)
        let page = try JSONDecoder().decode(HomeSpaceProposal.self, from: Data(
            #"{"name":"Checklist","html":"<button>Check</button>","initialState":{"note":"orchid"}}"#.utf8
        ))
        _ = try session.saveBotPage(page, in: HomeSpaces.shared)
        let panel = try bots.botPanel(a.id)
        let pageID = try XCTUnwrap(panel.pages.first?.id)
        XCTAssertTrue(try bots.botPanel(b.id).pages.isEmpty)
        try bots.applyBotChange(.init(action: .sharePage, revision: panel.revision, id: pageID, readers: [b.id]),
                                to: a.id, manager: manager)
        XCTAssertTrue(bots.botContext(for: b.id, pages: HomeSpaces.shared.all).contains("orchid"))
        let other = manager.ensureAgentSession(for: b)
        var patch = HomeSpaceProposal()
        patch.id = pageID.uuidString
        patch.statePatch = ["note": .string("changed")]
        XCTAssertThrowsError(try other.saveBotPage(patch, in: HomeSpaces.shared))
        try bots.applyBotChange(.init(action: .sharePage, revision: try bots.botPanel(a.id).revision, id: pageID, readers: []),
                                to: a.id, manager: manager)
        XCTAssertFalse(bots.botContext(for: b.id, pages: HomeSpaces.shared.all).contains("orchid"))
        try bots.applyBotChange(.init(action: .skill, revision: try bots.botPanel(a.id).revision, name: "Outline",
                                       text: "Make three headings.", readers: [b.id]), to: a.id, manager: nil)
        bots.load()
        let shared = try XCTUnwrap(bots.botPanel(b.id).skills.first)
        XCTAssertFalse(shared.owned)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .removeSkill, revision: try bots.botPanel(b.id).revision,
                                                           id: shared.id), to: b.id, manager: nil))
        try bots.applyBotChange(.init(action: .skill, revision: try bots.botPanel(a.id).revision, id: shared.id,
                                       name: "Outline", text: "Make three headings.", readers: []), to: a.id, manager: nil)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .runSkill, id: shared.id), to: b.id, manager: manager))
    }

    func testDefaultDenyReadOnlyApprovalAndLiveRevocation() throws {
        let a = try bot("Inbox")
        let runID = UUID()
        defer { SpecialistAgentRuntimeRegistry.unregisterTaskRunSession(runID) }
        SpecialistAgentRuntimeRegistry.registerTaskRunSession(runID, policy: try XCTUnwrap(bots.compiledPolicy(for: a.id)))
        var account = MCPServer(name: "inbox")
        XCTAssertThrowsError(try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "inbox", mode: .readOnly, account: account)) {
            XCTAssertEqual(($0 as? CantripHomeError)?.status, 403)
        }
        account.connector = ConnectorGrant(listing: ConnectorDirectory.recommendations[0], account: "Test", readOnly: false, agentIDs: [])
        XCTAssertThrowsError(try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "inbox", mode: .readOnly, account: account))
        account.connector?.agentIDs = [a.id]
        func decision(_ tool: String) -> AgentPolicyOutcome {
            var policy = SpecialistAgentRuntimeRegistry.policy(forSessionID: runID)
            policy?.brokerVerifiedRead = tool == "search_messages"
            return AgentPolicyGate.decide(.init(kind: .mcp, server: "inbox", tool: tool), guardrail: .attended,
                                          approval: .automatic, label: a.name, workdir: FamiliarBotNotebook.workspace(a.id).path,
                                          policy: AgentPolicyDocument(), agentPolicy: policy)
        }
        guard case .deny = decision("search_messages") else { return XCTFail("Unlinked app was allowed") }
        _ = try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "inbox", mode: .readOnly, account: account)
        guard case .allow = decision("search_messages"), case .deny = decision("send_message") else {
            return XCTFail("Read-only permission did not constrain this run")
        }
        _ = try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "inbox", mode: .askBeforeActing, account: account)
        guard case .ask(_, _, let first, _, _) = decision("send_message"),
              case .ask(_, _, let second, _, _) = decision("send_message"),
              case .ask = decision("purchase"), case .ask = decision("delete_message") else {
            return XCTFail("A consequential action did not require approval")
        }
        XCTAssertNotEqual(first, second)
        _ = try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "inbox", mode: .off)
        guard case .deny = decision("search_messages") else { return XCTFail("Revoked access remained available") }
        XCTAssertThrowsError(try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "bitwarden", mode: .readOnly))
        XCTAssertThrowsError(try FamiliarConnectService.setAgentPermission(agentID: a.id, serverName: "agent_chrome", mode: .readOnly))
    }

    func testOwnedScheduleRunsInHiddenSessionWithoutClientAndReturnsOnce() async throws {
        let owner = try bot("Briefing"), peer = try bot("Review")
        let manager = SessionManager()
        let home = CantripHomeStore.shared
        let runner = home.runner
        let previous = runner.makeSession, enabled = AppSettings.shared.cantripHomeEnabled
        let backend = AppSettings.shared.backend
        let previousPolicy = PrivacyGate.shared.policy
        defer {
            runner.makeSession = previous
            AppSettings.shared.cantripHomeEnabled = enabled
            AppSettings.shared.backend = backend
            PrivacyGate.shared.policy = previousPolicy
        }
        PrivacyGate.shared.policy = {
            var document = AgentPolicyDocument()
            document.privacyGate.enabled = false
            return document
        }
        AppSettings.shared.cantripHomeEnabled = false
        AppSettings.shared.backend = .copilot
        let fixture = FixtureBackend()
        let overrides: [BackendKind: Backend] = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, fixture as Backend) })
        runner.makeSession = { ChatSession(id: $0, copilotBackend: fixture, cantripHomeRun: true, backendOverrides: overrides) }
        runner.attach(manager: manager)
        try bots.applyBotChange(.init(action: .memory, revision: try bots.botPanel(owner.id).revision,
                                       text: "Use a slate heading."), to: owner.id, manager: nil)
        try bots.applyBotChange(.init(action: .schedule, name: "Daily note", text: "Summarize the sample list",
                                       hour: 9, minute: 15, timeZone: "UTC", weekdaysOnly: true), to: owner.id, manager: nil)
        let task = try XCTUnwrap(home.tasks.first { $0.ownerAgentID == owner.id })
        XCTAssertTrue(try bots.botPanel(peer.id).routines.isEmpty)
        XCTAssertThrowsError(try bots.applyBotChange(.init(action: .removeSchedule, id: task.id), to: peer.id, manager: nil))
        AppSettings.shared.cantripHomeEnabled = true
        runner.tick(now: try XCTUnwrap(task.nextRunAt))
        let jobID = try XCTUnwrap(runner.jobs.first(where: { $0.taskID == task.id })?.id)
        let run = try XCTUnwrap(runner.session(forRun: jobID))
        XCTAssertEqual(run.workdir, FamiliarBotNotebook.workspace(owner.id).path)
        for _ in 0..<100 where runner.session(forRun: jobID) != nil {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(try XCTUnwrap(fixture.requests.first).prompt.contains("slate heading"))
        XCTAssertEqual(run.remoteCompletion?.sessionID, owner.id)
        runner.finish(jobID: jobID, status: "succeeded", summary: "Duplicate")
        let results = try XCTUnwrap(manager.agentSessions[owner.id]).messages.filter { $0.id == jobID }
        XCTAssertEqual(results.map(\.text), ["Fixture report ready."])
        XCTAssertFalse(manager.agentSessions[peer.id]?.messages.contains { $0.id == jobID } ?? true)
        XCTAssertEqual(try StateStore.shared.loadMessages(sessionID: owner.id, limit: 10).last?.id, jobID)
    }
}
