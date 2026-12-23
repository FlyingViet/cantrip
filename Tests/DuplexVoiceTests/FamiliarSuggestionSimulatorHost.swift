import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Opt-in loopback host for FamiliarSectionsUITests/testApproveSuggestion: a card with a long
/// request, approved in the real app. Only the model is simulated; it checks the request arrived whole.
@MainActor
final class FamiliarSuggestionSimulatorHost: XCTestCase {
    static let topic = "compare-moving-quotes"
    static let ending = "Book nothing and send nothing. Done when: there is one table with a recommended pick."
    static let request = "Compare the moving quotes for the new flat. "
        + (1...28).map { "Check company \($0): price, insurance, date and reviews. " }.joined() + ending
    static let result = "I compared all 28 companies on price, insurance, date and reviews.\n\n"
        + (1...14).map { "**Company \($0)**: free on the date you want, insured, with a total of $\(900 + $0 * 35) and good reviews." }
            .joined(separator: "\n\n")
        + "\n\n**My pick:** Company 1. I booked nothing and sent nothing."

    private final class Reply: Backend {
        let kind: BackendKind = .copilot
        var requests: [String] = []
        func isAvailable() -> Bool { true }
        func cancel() {}
        func reset() {}
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            DispatchQueue.main.async {
                self.requests.append(request.prompt)
                onEvent(.textDelta(FamiliarSuggestionSimulatorHost.result))
                onEvent(.done)
            }
        }
    }

    func testPairedSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["FAMILIAR_SUGGESTION_FIXTURE_PORT"].flatMap(Int.init),
              let key = env["FAMILIAR_SUGGESTION_FIXTURE_TOKEN"], UUID(uuidString: key) != nil,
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
            HomeSuggestions.shared.reset()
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
        HomeSuggestions.shared.reset(loading: true)
        _ = try HomeSuggestions.shared.apply(HomeSuggestionProposal(
            topicKey: Self.topic, category: "idea", title: "Compare the moving quotes",
            summary: "The quotes are in. I can put them side by side.", whyNow: nil, urgency: "normal",
            expiresInHours: 48, private: false, action: .init(kind: "ask", label: "Compare them", prompt: Self.request)))
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        server.start(port: port, token: key, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(600)
        let stop = URL(fileURLWithPath: home).appendingPathComponent("finish-suggestion-qa")
        while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertGreaterThan(Self.request.count, 1_200)
        XCTAssertTrue(reply.requests.contains { $0.contains(Self.request) }, "The approved request reached the model cut")
    }
}
