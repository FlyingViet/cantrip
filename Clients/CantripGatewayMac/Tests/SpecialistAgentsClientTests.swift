import Foundation
import SwiftUI
import XCTest
@testable import Hermes

@MainActor
final class SpecialistAgentsClientTests: XCTestCase {
    func testAgentsSectionFilteringCappingAndActiveCount() {
        let agents = CantripAgentsDemoFixtures.sampleAgents()
        XCTAssertEqual(agents.count, 6)
        XCTAssertTrue(CantripAgentsSectionLogic.showsFilterBar(totalCount: agents.count))
        XCTAssertFalse(CantripAgentsSectionLogic.showsFilterBar(totalCount: 5))

        let capped = CantripAgentsSectionLogic.visibleAgents(agents, query: "", showingAll: false)
        XCTAssertEqual(capped.shown.count, 4)
        XCTAssertEqual(capped.hiddenCount, 2)

        let expanded = CantripAgentsSectionLogic.visibleAgents(agents, query: "", showingAll: true)
        XCTAssertEqual(expanded.shown.count, 6)
        XCTAssertEqual(expanded.hiddenCount, 0)

        let filtered = CantripAgentsSectionLogic.visibleAgents(agents, query: "budget", showingAll: false)
        XCTAssertEqual(filtered.shown.map(\.name), ["Finance Coach"])
        XCTAssertEqual(filtered.hiddenCount, 0)

        let active = CantripAgentsSectionLogic.activeAgents(in: agents, sessions: [:])
        XCTAssertEqual(active.count, 3) // Travel (streaming), Finance (pending input), Apartment (streaming)
    }

    func testWireDecodingForAgentsRulesAndDrafts() throws {
        let agentsJSON = """
        {
          "revision": "rev-1",
          "rulesRevision": "rrev-1",
          "availableMCPServers": ["personal", "homelab"],
          "agents": [
            {
              "id": "20000000-0000-0000-0000-000000000001",
              "name": "Travel Planner",
              "subtitle": "Flights & itineraries",
              "icon": "airplane",
              "accent": "#4C9DFF",
              "expertise": "Trips",
              "sharedRuleLinks": [{"ruleID": "10000000-0000-0000-0000-000000000001", "paused": false}],
              "customRules": [{"id": "30000000-0000-0000-0000-000000000001", "instruction": "Prefer nonstop flights", "kind": "guidance", "category": "travel", "enabled": true}],
              "allowedMCPServers": ["personal", "seats_aero"],
              "ownedSpaceIDs": [],
              "ownedTaskIDs": [],
              "collaborateWithAgents": true,
              "allowedCollaborators": [],
              "showInCantrip": true,
              "canAccessCodingProjects": false,
              "modelTier": "standard",
              "privacyMode": "cloudAllowed",
              "notificationTarget": "familiar",
              "activeRuleCount": 2,
              "totalRuleCount": 2,
              "isStreaming": false,
              "pendingInputCount": 0
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(CantripAgentsListResponse.self, from: Data(agentsJSON.utf8))
        XCTAssertEqual(decoded.revision, "rev-1")
        XCTAssertEqual(decoded.agents.count, 1)
        XCTAssertEqual(decoded.agents[0].name, "Travel Planner")
        XCTAssertEqual(decoded.agents[0].notificationTarget, .familiar)
        XCTAssertFalse(decoded.agents[0].canAccessCodingProjects)

        let rulesJSON = """
        {
          "revision": "rrev-1",
          "totalAgents": 6,
          "rules": [
            {
              "id": "10000000-0000-0000-0000-000000000001",
              "title": "Ask before spending",
              "instruction": "Ask approval before spending or booking",
              "kind": "guardrail",
              "category": "safety",
              "enabled": true,
              "autoAttachToNewAgents": true,
              "guardrailSpec": {"preset": "approvalBeforeSpending"},
              "linkedAgentIDs": ["20000000-0000-0000-0000-000000000001"],
              "activeAgentCount": 1
            }
          ]
        }
        """
        let rules = try JSONDecoder().decode(CantripRulesListResponse.self, from: Data(rulesJSON.utf8))
        XCTAssertEqual(rules.rules.count, 1)
        XCTAssertEqual(rules.rules[0].kind, .guardrail)
        XCTAssertEqual(rules.rules[0].guardrailSpec?.preset, .approvalBeforeSpending)
        XCTAssertTrue(rules.rules[0].autoAttachToNewAgents)
    }

    func testSharedAgentViewsInstantiateCleanlyOnMacOS() {
        let remote = CantripRemoteModel()
        remote.supportsSpecialistAgents = true
        remote.sharedRules = CantripAgentsDemoFixtures.sampleRules()
        remote.agents = CantripAgentsDemoFixtures.sampleAgents()

        let section = CantripAgentsSectionView(
            agents: remote.agents,
            agentSessions: [:],
            selectedAgentID: remote.agents.first?.id,
            defaultExpanded: false,
            storageKey: "test.mac.agents.expanded.\(UUID().uuidString)",
            onSelectAgent: { _ in },
            onOpenRuleLibrary: {},
            onNewAgent: {}
        )
        _ = section.body

        let creator = CantripAgentCreatorView(remote: remote, onDismiss: {})
        _ = creator.body

        let library = CantripSharedRuleLibraryView(remote: remote, onDismiss: {})
        _ = library.body

        let inspector = CantripAgentInspectorView(
            remote: remote,
            agent: remote.agents[0],
            segment: .constant(.profile),
            onEditProfile: {},
            onOpenRuleLibrary: {},
            onOpenSpace: { _ in },
            onSelectAgent: { _ in },
            onClose: {}
        )
        _ = inspector.body
    }
}
