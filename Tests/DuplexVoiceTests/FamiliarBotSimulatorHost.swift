import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Opt-in loopback companion to FamiliarBotUITests. Only the model is simulated.
@MainActor
final class FamiliarBotSimulatorHost: XCTestCase {
    private final class Reply: Backend {
        let kind: BackendKind = .copilot
        func isAvailable() -> Bool { true }
        func cancel() {}
        func reset() {}
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            let remembered = request.prompt.contains("Keep outlines to three points.")
            DispatchQueue.main.async {
                onEvent(.textDelta(remembered
                    ? "Field notes\n\n1. What to look for\n2. Where to find it\n3. How to record a sighting"
                    : "Which section should we start with?"))
                onEvent(.done)
            }
        }
    }

    func testPairedSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["FAMILIAR_BOT_FIXTURE_PORT"].flatMap(Int.init),
              let key = env["FAMILIAR_BOT_FIXTURE_TOKEN"], UUID(uuidString: key) != nil,
              let home = env["CFFIXED_USER_HOME"], env["HOME"] == home, !home.isEmpty,
              CantripPaths.xctestHomeDirectory != nil else {
            throw XCTSkip("Use a scratch HOME, a dedicated port and a random test key for paired simulator QA.")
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
        XCTAssertTrue(agents.agents.isEmpty)
        agents.onAgentsChanged = { [weak manager] agents in
            manager?.syncAgentSessions(with: agents) {
                ChatSession(id: $0, copilotBackend: reply, specialistAgentID: $0, backendOverrides: overrides)
            }
        }
        let server = RemoteControlServer(manager: manager)
        server.start(port: port, token: key, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(360)
        let stop = URL(fileURLWithPath: home).appendingPathComponent("finish-bot-qa")
        while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path), "Fixture lifetime expired.")
        XCTAssertEqual(agents.agents.filter { $0.isFamiliarBot == true }.count, 2)
    }
}
