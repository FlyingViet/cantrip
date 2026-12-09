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
            maxListHeight: 200,
            onSelectAgent: { _ in },
            onEditAgent: { _ in },
            onOpenRuleLibrary: {},
            onNewAgent: {}
        )
        _ = section.body

        let editor = CantripAgentProfileEditorView(
            remote: remote,
            agent: remote.agents[0],
            onOpenRuleLibrary: {},
            onDeleted: {},
            onDismiss: {}
        )
        _ = editor.body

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
            onClose: {},
            showsCloseButton: true
        )
        _ = inspector.body

        let agentResult = CantripRemoteHandoffResult(
            delegationID: UUID().uuidString,
            tabID: remote.agents[0].id,
            tabTitle: remote.agents[0].name,
            summary: "Flight & hotel comparison",
            state: .completed,
            detail: "Summary text",
            fullOutput: "### Full Recommendation\n\n- **Pick 1:** Southwest `$218` + Aria `$867` = **$1,085**"
        )
        XCTAssertEqual(CantripAgentResultCard.badgeTitle(for: .working), "Working")
        XCTAssertEqual(CantripAgentResultCard.badgeTitle(for: .completed), "Complete")
        XCTAssertEqual(CantripAgentResultCard.badgeTitle(for: .failed), "Failed")
        XCTAssertTrue(agentResult.formattedOutput.contains("### Full Recommendation"))
        let card = CantripAgentResultCard(result: agentResult, onOpenAgent: { _ in })
        _ = card.body
        let sheet = CantripAgentOutputSheet(result: agentResult, onOpenAgent: { _ in })
        _ = sheet.body
    }

    func testRemoteHandoffResultDecodesFullOutputAndFallsBackToDetail() throws {
        let withFull = """
        {"delegationID":"1","tabID":"2","tabTitle":"Security Auditor","summary":"Audit diff","state":"completed","detail":"Short","fullOutput":"## Audit\\n- **Pass**","isAgent":true}
        """
        let decoded = try JSONDecoder().decode(CantripRemoteHandoffResult.self, from: Data(withFull.utf8))
        XCTAssertEqual(decoded.fullOutput, "## Audit\n- **Pass**")
        XCTAssertEqual(decoded.formattedOutput, "## Audit\n- **Pass**")

        let legacy = """
        {"delegationID":"1","tabID":"2","tabTitle":"Security Auditor","summary":"Audit diff","state":"completed","detail":"Legacy plain summary","isAgent":true}
        """
        let legacyDecoded = try JSONDecoder().decode(CantripRemoteHandoffResult.self, from: Data(legacy.utf8))
        XCTAssertNil(legacyDecoded.fullOutput)
        XCTAssertEqual(legacyDecoded.formattedOutput, "Legacy plain summary")
    }

    func testShowAgentSelectsUnlistedAgentSessionAndResolvesSelectedAgent() {
        let remote = CantripRemoteModel()
        let agents = CantripAgentsDemoFixtures.sampleAgents()
        remote.agents = agents
        let target = agents[1]

        let load = remote.showAgent(target.id)
        XCTAssertNotNil(load)
        XCTAssertEqual(remote.selectedAgentID, target.id)
        XCTAssertEqual(remote.selectedSessionID, target.id)
        XCTAssertEqual(remote.selectedAgent?.id, target.id)
        XCTAssertFalse(remote.isHomeSelected)
        XCTAssertFalse(remote.isFamiliarSelected)
        XCTAssertTrue(remote.isSpecialistAgentSelected)
    }

    func testExpandedAgentsSectionRespectsMaxListHeightConstraintOnMacOS() {
        let remote = CantripRemoteModel()
        remote.supportsSpecialistAgents = true
        remote.sharedRules = CantripAgentsDemoFixtures.sampleRules()
        remote.agents = CantripAgentsDemoFixtures.sampleAgents()

        let key = "test.mac.agents.height.\(UUID().uuidString)"
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        let view = CantripAgentsSectionView(
            agents: remote.agents,
            agentSessions: [:],
            selectedAgentID: nil,
            defaultExpanded: true,
            storageKey: key,
            maxListHeight: 200,
            onSelectAgent: { _ in },
            onEditAgent: { _ in },
            onOpenRuleLibrary: {},
            onNewAgent: {}
        )
        .frame(width: 244)

        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        XCTAssertLessThanOrEqual(host.fittingSize.width, 254, "Expanded Agents section must not widen the macOS sidebar")
        XCTAssertLessThanOrEqual(host.fittingSize.height, 310, "Expanded Agents section must stay bounded vertically")
    }

    func testAgentsSectionToggleExpandsAndEditButtonOpensEditorWithoutResizingWindow() async throws {
        let remote = CantripRemoteModel()
        remote.supportsSpecialistAgents = true
        remote.sharedRules = CantripAgentsDemoFixtures.sampleRules()
        remote.agents = CantripAgentsDemoFixtures.sampleAgents()

        let key = "test.mac.agents.click.\(UUID().uuidString)"
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        var editedAgentID: String?
        let root = VStack(spacing: 0) {
            CantripAgentsSectionView(
                agents: remote.agents,
                agentSessions: [:],
                selectedAgentID: nil,
                defaultExpanded: false,
                storageKey: key,
                maxListHeight: 200,
                onSelectAgent: { _ in },
                onEditAgent: { editedAgentID = $0.id },
                onOpenRuleLibrary: {},
                onNewAgent: {}
            )
            .padding(12)
            Spacer(minLength: 0)
        }
        .frame(width: 268, height: 540)
        .preferredColorScheme(.dark)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 268, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = NSHostingController(rootView: root)
        window.setContentSize(NSSize(width: 268, height: 540))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(30)) // check:allow-timer: pump SwiftUI display cycle
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }
        let initialSize = window.frame.size
        let contentHeight = window.contentView?.bounds.height ?? 540

        func click(_ pt: NSPoint, eventNumber: inout Int) throws {
            let down = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: pt, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1.0
            ))
            let up = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseUp, location: pt, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
                context: nil, eventNumber: eventNumber + 1, clickCount: 1, pressure: 0.0
            ))
            eventNumber += 2
            window.sendEvent(down)
            window.sendEvent(up)
        }

        var ev = 100
        // Click 6pt inside the top edge of the 40pt-tall collapsed Agents bar (formerly a 12pt dead zone).
        try click(NSPoint(x: 70, y: contentHeight - 12 - 6), eventNumber: &ev)
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(35)) // check:allow-timer: settle SwiftUI expand animation
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }

        XCTAssertTrue(UserDefaults.standard.bool(forKey: key), "Clicking near the top edge of the Agents bar must expand the section")
        XCTAssertEqual(window.frame.size.height, initialSize.height, accuracy: 1.0, "Expanding Agents must not grow window height")
        XCTAssertEqual(window.frame.size.width, initialSize.width, accuracy: 1.0, "Expanding Agents must not widen window")

        // Click the trailing edit button on the first agent row inside the expanded card.
        let firstID = try XCTUnwrap(remote.agents.first?.id)
        for dy in stride(from: 95.0, through: 135.0, by: 10.0) {
            if editedAgentID != nil { break }
            try click(NSPoint(x: 268 - 12 - 8 - 16, y: contentHeight - dy), eventNumber: &ev)
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(20)) // check:allow-timer: settle action dispatch
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
        }
        XCTAssertEqual(editedAgentID, firstID, "Clicking the per-row edit button must open that agent's profile editor")

        // Collapse again by clicking the expanded header bar.
        try click(NSPoint(x: 70, y: contentHeight - 12 - 8 - 14), eventNumber: &ev)
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(30)) // check:allow-timer: settle collapse animation
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key), "Clicking expanded Agents header must collapse it")
    }
}
