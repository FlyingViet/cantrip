import Foundation
import XCTest
@testable import Hermes

final class ConnectorTests: XCTestCase {
    private let linear = ConnectorListing(
        id: "app.linear/linear", provider: "registry", title: "Issue Tracker", summary: "Find issues.",
        category: "Projects", symbol: "circle.lefthalf.filled", endpoint: "https://mcp.linear.app/mcp",
        readOnlyEndpoint: "https://mcp.linear.app/mcp/readonly", recommended: true
    )

    private func snapshot(agent: UUID) -> CantripMCPSnapshot {
        let grant = ConnectorGrant(listing: linear, account: "Work", readOnly: true, agentIDs: [agent])
        let server = CantripMCPServer(name: "account-1", remote: true, oauth: true, relayed: true, enabled: true,
                                     disabledBackends: [], state: .init(phase: "ready"), connector: grant)
        return CantripMCPSnapshot(servers: [server], supportsConnectors: true, directory: [linear],
                                  connectorAgents: [.init(id: agent, name: "A")], sharingEnabled: true)
    }

    func testDirectoryAndOlderHosts() throws {
        let data = Data(#"{"servers":[],"supportsConnectors":true,"directory":[{"id":"org.example/wiki","title":"Wiki","provider":"registry","category":"Knowledge","summary":"Find pages","symbol":"doc.text.fill","endpoint":"https://example.org/mcp","recommended":true}]}"#.utf8)
        let snapshot = try JSONDecoder().decode(CantripMCPSnapshot.self, from: data)
        let listing = try XCTUnwrap(snapshot.directory?.first)
        XCTAssertTrue(listing.matches("wiki PAGES", category: "Knowledge"))
        XCTAssertFalse(listing.matches("wiki", category: "Design"))
        XCTAssertFalse(listing.supportsReadOnly)
        XCTAssertFalse(snapshot.canConnect)
        let legacy = try JSONDecoder().decode(CantripMCPSnapshot.self, from: Data(#"{"servers":[]}"#.utf8))
        XCTAssertFalse(legacy.canConnect)
    }

    func testApprovalScopeAndHostCapabilities() throws {
        let a = UUID(), b = UUID()
        var snapshot = snapshot(agent: a)
        var permissions = ConnectorPermissions(account: " Personal ", readOnly: true)
        func request(_ approved: Bool = true) -> [String: Any]? {
            permissions.request(listing: linear, editing: nil, snapshot: snapshot, approved: approved)
        }
        XCTAssertNil(request(), "No default agent or role")
        permissions.agentIDs = [a]
        XCTAssertNil(request(false))
        permissions.account = "  "
        XCTAssertNil(request())
        permissions.account = "fixture@example.com"
        XCTAssertNil(request())
        permissions.account = " Personal "
        let body = try XCTUnwrap(request())
        XCTAssertEqual(body["account"] as? String, "Personal")
        XCTAssertEqual(body["agentIDs"] as? [String], [a.uuidString])
        XCTAssertEqual(body["roles"] as? [String], [])
        XCTAssertNil(body["endpoint"])
        permissions.agentIDs.insert(b)
        XCTAssertNil(request(), "An unknown or removed agent must not receive access")
        permissions.agentIDs = []
        permissions.tabs = true
        XCTAssertEqual(request()?["roles"] as? [String], ["tabs"])
        snapshot.sharingEnabled = false
        XCTAssertNil(request())
        let edit = permissions.request(listing: linear, editing: snapshot.servers.first, snapshot: snapshot, approved: true)
        XCTAssertEqual(edit?["agentIDs"] as? [String], [])
        XCTAssertNil(edit?["roles"], "Editing agents must not implicitly grant roles")
    }

    func testCustomCannotClaimReadOnlyOrSupplyCredentials() {
        let snapshot = snapshot(agent: UUID())
        var p = ConnectorPermissions(account: "Work", title: "Custom", endpoint: "https://example.org/mcp", readOnly: true, home: true)
        func request() -> [String: Any]? { p.request(listing: nil, editing: nil, snapshot: snapshot, approved: true) }
        XCTAssertNil(request())
        p.readOnly = false
        XCTAssertEqual(request()?["endpoint"] as? String, p.endpoint)
        for invalid in ["http://example.org", "https://user@example.com", "https://example.org/?key=value", "https://example.org:555/mcp"] {
            p.endpoint = invalid
            XCTAssertNil(request())
        }

    }

    func testComposioRequiresMacSetupButNotAnAlternateReadOnlyURL() {
        let listed = ConnectorListing(id: "composio:wiki", provider: "composio", title: "Wiki",
                                      summary: "Find pages", category: "Knowledge", symbol: "doc",
                                      endpoint: "https://example.org/mcp")
        var snapshot = snapshot(agent: UUID())
        snapshot.directory = [listed]
        let p = ConnectorPermissions(account: "Work", readOnly: true, home: true)
        XCTAssertNil(p.request(listing: listed, editing: nil, snapshot: snapshot, approved: true))
        snapshot.composioConfigured = true
        let body = p.request(listing: listed, editing: nil, snapshot: snapshot, approved: true)
        XCTAssertEqual(body?["readOnly"] as? Bool, true)
        XCTAssertEqual(body?["name"] as? String, listed.id)
        XCTAssertNil(body?["endpoint"])
        snapshot.directory = []
        XCTAssertNil(p.request(listing: listed, editing: nil, snapshot: snapshot, approved: true))
    }

    func testLinearReadinessAccountsForActualConversation() throws {
        let a = UUID()
        var snapshot = snapshot(agent: a)
        let service = try XCTUnwrap(linear.id.split(separator: "/").last).capitalized
        var draft = ConnectorDraft(identity: UUID(), key: "mac/home", sessionID: "home", text: "Find my \(service) issues",
                                   role: "agents", agentID: UUID().uuidString, backend: "Codex")
        XCTAssertTrue(ConnectorDraft.suggestsLinear(draft.text))
        XCTAssertFalse(ConnectorDraft.suggestsLinear("Explain linear algebra"))
        XCTAssertNil(draft.ready(in: snapshot))
        draft.agentID = a.uuidString
        XCTAssertNotNil(draft.ready(in: snapshot))
        draft.text = "Create an issue in \(service)"
        XCTAssertNil(draft.ready(in: snapshot))
        snapshot.servers[0].connector?.readOnly = false
        XCTAssertNotNil(draft.ready(in: snapshot))
        snapshot.servers[0].disabledBackends = ["Codex"]
        XCTAssertNil(draft.ready(in: snapshot))
        snapshot.servers[0].disabledBackends = []
        snapshot.tabDisabled = ["account-1"]
        XCTAssertNil(draft.ready(in: snapshot))
        snapshot.tabDisabled = []
        snapshot.servers[0].state?.phase = "needsLogin"
        XCTAssertNil(draft.ready(in: snapshot))
        snapshot.servers[0].state?.phase = "ready"
        snapshot.servers[0].disabledRoles = ["agents"]
        XCTAssertNil(draft.ready(in: snapshot))
        snapshot.servers[0].disabledRoles = []
        snapshot.servers[0].state?.expiresAt = "2001-01-01T00:00:00Z"
        XCTAssertNil(draft.ready(in: snapshot))
    }

    func testDraftConsumedOnceOnlyForUnchangedTextHostAndAttachments() {
        let original = ConnectorDraft(identity: UUID(), key: "mac/home", sessionID: "home", text: "File an issue",
                                      role: "home", images: [UUID()], video: UUID(), files: [UUID()], browser: UUID())
        let prompt = ConnectorPrompt(draft: original)
        var pending: ConnectorPrompt? = prompt
        XCTAssertTrue(ConnectorPrompt.consume(prompt.id, pending: &pending, current: original))
        XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: original))
        for change in [\ConnectorDraft.images, \.files] {
            pending = prompt
            var altered = original
            altered[keyPath: change] = []
            XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: altered))
        }
        pending = ConnectorPrompt(draft: original)
        XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: original), "Late completion after cancel")
        XCTAssertNotNil(pending)
        pending = prompt
        var edited = original
        edited.text += " now"
        XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: edited))
        pending = prompt
        XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: nil))
        pending = prompt
        var changedSelection = original
        changedSelection.macContext = CantripMacContext(selection: .init(text: "new", appName: "Test"))
        XCTAssertFalse(ConnectorPrompt.consume(prompt.id, pending: &pending, current: changedSelection))
    }
}
