import Foundation
import XCTest
@testable import Cantrip

/// One alert for each change of a tool server's sign-in, and none while nothing changes. The rounds
/// are the host's own ten-minute refresh (`MCPHost.refreshSignIns`), run directly.
@MainActor
final class MCPSignInAlertXCTests: XCTestCase {
    /// The provider's token endpoint and the clock.
    private final class Provider: @unchecked Sendable {
        enum Answer { case tokens, invalidGrant, down, busy, offline }
        private let lock = NSLock()
        private var state = (answer: Answer.tokens, calls: 0, now: Date(timeIntervalSince1970: 1_000_000))
        var answer: Answer {
            get { lock.withLock { state.answer } }
            set { lock.withLock { state.answer = newValue } }
        }
        var calls: Int { lock.withLock { state.calls } }
        var now: Date { lock.withLock { state.now } }
        func pass(_ seconds: TimeInterval) { lock.withLock { state.now += seconds } }

        func reply(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let call = lock.withLock { state.calls += 1; return state.calls }
            func answer(_ status: Int, _ object: [String: Any]) throws -> (Data, HTTPURLResponse) {
                (try JSONSerialization.data(withJSONObject: object),
                 HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            switch self.answer {
            case .tokens: return try answer(200, ["access_token": "a\(call)", "refresh_token": "r\(call)", "expires_in": 3600])
            case .invalidGrant: return try answer(400, ["error": "invalid_grant"])
            case .down: return try answer(503, [:])
            case .busy: return try answer(429, ["error": "invalid_grant"])
            case .offline: throw URLError(.notConnectedToInternet)
            }
        }
    }

    private let provider = Provider()
    private var secrets = MCPSecrets.Store.memory()
    private var file: URL!
    private var alerts: [String] = []
    private var hub: MCPServerHub!
    private let endpoints = MCPOAuth.Endpoints(resource: "https://tools.example.com/mcp", issuer: "https://auth.example.com",
                                               authorizationEndpoint: "https://auth.example.com/authorize",
                                               tokenEndpoint: "https://auth.example.com/token", registrationEndpoint: nil, scopes: [])

    override func setUp() async throws {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-alerts-\(UUID().uuidString)/alerts.json")
        startHost()
        try await signIn()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    /// A host start: only what is on disk and in the keychain is left of the one before.
    private func startHost() {
        let provider = provider
        let signIns = MCPSignIns(secrets: secrets, transport: { try provider.reply($0) }, now: { provider.now },
                                 alerts: MCPSignInAlerts(file: file))
        hub = MCPServerHub(signIns: signIns, snapshot: .init(servers: [
            MCPServer(name: "fake", url: "https://tools.example.com/mcp", oauth: true),
            MCPServer(name: "keyed", url: "https://keyed.example.com/mcp", secretHeaders: ["X-Api-Key"]),
        ], importedAt: Date()))
        hub.registrySave = { _ in }
        hub.backendSync = { _ in }
        hub.onNeedsAttention = { [weak self] name, phase in self?.alerts.append("\(name) \(phase.rawValue)") }
    }

    private func signIn() async throws {
        provider.answer = .tokens
        _ = try await hub.signIns.complete(server: "fake", endpoints: endpoints, clientID: "client", clientSecret: nil,
                                           redirectURI: "http://127.0.0.1:1/oauth/callback", code: "c", verifier: "v")
    }

    private func rounds(_ count: Int) async {
        for _ in 0..<count {
            await MCPHost.shared.refreshSignIns(hub)
            provider.pass(600)
        }
    }

    private func expire() {
        provider.answer = .invalidGrant
        provider.pass(3600)
    }

    /// What a tool call in a tab does: asks for a token and reports why there is none.
    private func toolCall() async {
        do { _ = try await hub.signIns.accessToken(for: "fake") } catch { hub.reportProblem("fake", error.localizedDescription) }
    }

    func testAnExpiredSignInAlertsOnceAndStaysShown() async {
        expire()
        let before = provider.calls
        for _ in 0..<5 {
            await rounds(1)
            await toolCall()
            XCTAssertEqual(hub.states["fake"]?.phase, .needsSignIn)
        }
        XCTAssertEqual(alerts, ["fake needsSignIn"])
        XCTAssertEqual(provider.calls - before, 1, "a dead sign-in isn't sent again")
        XCTAssertEqual(hub.states["fake"]?.message, "The sign-in expired (invalid_grant). Connect again in Cantrip.")
    }

    func testARestartDoesNotRepeatTheAlert() async {
        expire()
        await rounds(2)
        startHost()
        await hub.refreshStates()
        await rounds(2)
        XCTAssertEqual(alerts, ["fake needsSignIn"])
        XCTAssertEqual(hub.states["fake"]?.phase, .needsSignIn)
    }

    func testANewSignInThatExpiresAlertsAgain() async throws {
        expire()
        await rounds(2)
        try await signIn()
        await rounds(1)
        XCTAssertEqual(hub.states["fake"]?.phase, .ready)
        expire()
        startHost()
        await rounds(3)
        XCTAssertEqual(alerts, ["fake needsSignIn", "fake needsSignIn"])
    }

    func testMoreAccessAlertsOncePerDemandAndARefreshDoesNotRepeatIt() async {
        let first = "fake needs more access (a:read). Connect it again in Cantrip to allow it."
        for _ in 0..<3 {
            hub.reportProblem("fake", first)
            provider.pass(3600)
            await rounds(1)
        }
        XCTAssertEqual(alerts.count, 1)
        hub.reportProblem("fake", "fake needs more access (b:write). Connect it again in Cantrip to allow it.")
        XCTAssertEqual(alerts.count, 2, "another demand is news")
    }

    func testAServerThatRefusesACurrentSignInAlertsOnce() async {
        for _ in 0..<3 {
            hub.reportProblem("fake", "fake refused the sign-in. Connect it again in Cantrip.")
            provider.pass(3600)
            await rounds(1)
        }
        XCTAssertEqual(alerts.count, 1)
    }

    func testANetworkOrServerFailureIsNoAlert() async {
        provider.pass(3600)
        for answer in [Provider.Answer.offline, .down, .busy] {
            provider.answer = answer
            await rounds(2)
        }
        XCTAssertEqual(alerts, [])
        provider.answer = .tokens
        await rounds(1)
        XCTAssertEqual(hub.states["fake"]?.phase, .ready)
    }

    func testALockedKeychainAlertsOnceEachTimeItLocks() async {
        let open = secrets.read
        for expected in 1...2 {
            secrets.read = { _ in throw MCPSecrets.Failure.locked }
            startHost()
            await rounds(3)
            XCTAssertEqual(alerts, Array(repeating: "fake locked", count: expected))
            secrets.read = open
            startHost()
            await rounds(1)
            XCTAssertEqual(hub.states["fake"]?.phase, .ready)
        }
    }

    func testAnUnreadableCredentialAlertsOnceUntilItCanBeRead() async throws {
        let text = MCPSecrets.Failure.unreadable(account: "keyed/header/x-api-key", status: errSecAuthFailed).localizedDescription
        for _ in 0..<3 {
            hub.reportProblem("keyed", text)
            await hub.refreshStates()
            XCTAssertEqual(hub.states["keyed"]?.phase, .failed)
        }
        XCTAssertEqual(alerts, ["keyed failed"])
        try secrets.set("new", for: MCPSecrets.headerAccount("keyed", "X-Api-Key"))
        await hub.refreshStates()
        XCTAssertEqual(hub.states["keyed"]?.phase, .ready)
        hub.reportProblem("keyed", text)
        XCTAssertEqual(alerts.count, 2)
    }

    func testAnotherAddressStartsOver() async throws {
        expire()
        await rounds(1)
        try hub.update { $0.servers[0].url = "https://moved.example.com/mcp" }
        await rounds(2)
        XCTAssertEqual(alerts.count, 2)
    }

    func testThePhonesAlertSaysWhatToDoAndNamesNoServer() throws {
        let registration = RemotePushRegistration(installationID: UUID(), serverID: UUID(),
                                                  deviceToken: String(repeating: "a", count: 64), environment: "development", inputNeeded: true)
        func shown(_ title: String, _ body: String) throws -> String? {
            let event = RemoteCompletion(id: UUID(), sessionID: UUID(), title: title, summary: body, completedAt: Date(), kind: "mcpSignIn")
            let request = try RemoteNotifications.request(deliveryID: UUID(), completion: event, registration: registration,
                                                          fingerprint: "paired", authorization: "fixture")
            let object = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            XCTAssertEqual((object?["cantrip"] as? [String: String])?["kind"], "mcpSignIn", "clients open MCP Servers for it")
            return ((object?["aps"] as? [String: Any])?["alert"] as? [String: String])?["title"]
        }
        let expired = MCPHost.pushText(.needsSignIn), approve = MCPHost.pushText(.awaitingApproval)
        XCTAssertEqual(try shown(expired.title, expired.body), "A tool server needs connecting again")
        XCTAssertEqual(try shown(approve.title, approve.body), "An MCP sign-in needs your OK")
        XCTAssertEqual(try shown("", ""), "An MCP sign-in needs your OK")
    }
}
