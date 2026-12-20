import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Opt-in loopback host for Familiar island QA (FamiliarIslandUITests). Seeds synthetic test bots
/// in a scratch HOME; only the model is simulated. Never point this at a paired Mac.
@MainActor
final class FamiliarIslandSimulatorHost: XCTestCase {
    private final class Reply: Backend {
        let kind: BackendKind = .copilot
        func isAvailable() -> Bool { true }
        func cancel() {}
        func reset() {}
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            DispatchQueue.main.async {
                onEvent(.textDelta("Hi from the island!"))
                onEvent(.done)
            }
        }
    }

    /// Synthetic residents covering mapped roles and one generated look.
    static let fixtureBots: [(String, String)] = [
        ("Ledger", "Bills, budget and weekly spend"),
        ("Wayfarer", "Trips, flights and hotels"),
        ("Tinker", "Smart home, NAS and Docker"),
        ("Scribe", "Mail, letters and job search"),
        ("Sprout", "Ideas, notes and journaling"),
    ]

    func testPairedIslandSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["FAMILIAR_ISLAND_FIXTURE_PORT"].flatMap(Int.init),
              let key = env["FAMILIAR_ISLAND_FIXTURE_TOKEN"], UUID(uuidString: key) != nil,
              let home = env["CFFIXED_USER_HOME"], env["HOME"] == home, !home.isEmpty,
              CantripPaths.xctestHomeDirectory != nil else {
            throw XCTSkip("Use a scratch HOME, a dedicated port and a random test key for island simulator QA.")
        }
        let settings = AppSettings.shared
        let previous = settings.cantripHomeEnabled, backend = settings.backend
        let policy = PrivacyGate.shared.policy
        defer {
            settings.backend = backend
            settings.cantripHomeEnabled = previous
            PrivacyGate.shared.policy = policy
        }
        settings.cantripHomeEnabled = true
        settings.backend = .copilot
        PrivacyGate.shared.policy = {
            var policy = AgentPolicyDocument()
            policy.privacyGate.enabled = false
            return policy
        }
        let reply = Reply()
        let overrides: [BackendKind: Backend] = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, reply as Backend) })
        let manager = SessionManager(familiarSession: ChatSession(id: ChatSession.familiarID, copilotBackend: reply,
                                                                  backendOverrides: overrides))
        let agents = SpecialistAgentStore.shared
        XCTAssertTrue(agents.agents.isEmpty, "Scratch HOME must start without bots")
        agents.onAgentsChanged = { [weak manager] agents in
            manager?.syncAgentSessions(with: agents) {
                ChatSession(id: $0, copilotBackend: reply, specialistAgentID: $0, backendOverrides: overrides)
            }
        }
        for (name, subtitle) in Self.fixtureBots {
            _ = try agents.create(SpecialistAgentCreateInput(name: name, subtitle: subtitle, isFamiliarBot: true))
        }
        try await seedGroupChats(bots: agents.agents)
        let server = RemoteControlServer(manager: manager)
        server.start(port: port, token: key, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(Double(env["FAMILIAR_ISLAND_FIXTURE_SECONDS"] ?? "") ?? 900)
        let stop = URL(fileURLWithPath: home).appendingPathComponent("finish-island-qa")
        while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: fixture lifetime poll for a stop file
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path), "Fixture lifetime expired.")
        // UI tests may add bots of their own while the fixture runs.
        XCTAssertGreaterThanOrEqual(agents.agents.count, Self.fixtureBots.count)
    }

    /// Two group chats through the real team store: one busy enough to be built, one still a
    /// construction site. Replies come from the stub responder, so every message is a real post.
    private func seedGroupChats(bots: [SpecialistAgent]) async throws {
        let team = FamiliarTeamStore.shared
        team.agentResponder = { agent, _, _ in "\(agent.name) is on it." }
        let byName = Dictionary(bots.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let planning = try team.createRoom(name: "Weekend planning",
                                           memberAgentIDs: ["Ledger", "Wayfarer", "Sprout"].compactMap { byName[$0]?.id })
        for text in ["Can we fit a beach day into the budget?", "Which Saturday works best?",
                     "Pack list ideas?", "Let's lock it in."] {
            _ = try await team.postUserMessage(roomID: planning.id, text: text, agents: bots)
        }
        let house = try team.createRoom(name: "House projects",
                                        memberAgentIDs: ["Tinker", "Scribe"].compactMap { byName[$0]?.id })
        _ = try await team.postUserMessage(roomID: house.id, text: "The porch light keeps flickering.", agents: [])
    }
}
