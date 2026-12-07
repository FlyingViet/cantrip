import Foundation
import XCTest
@testable import Hermes

/// Unit tests for the Cantrip Home UI revamp: friendly server naming, concise session metadata,
/// and real-data Live Inspector state derivation.
final class CantripHomeRevampTests: XCTestCase {
    func testFriendlyServerNameCleansTailscaleHostnamesAndPreservesCustomNames() {
        let tailscaleHost = ["work-mac-mini", "tailnet", "ts", "net"].joined(separator: ".")
        let tailscaleServer = SavedServer(
            id: UUID(),
            name: tailscaleHost,
            url: "https://\(tailscaleHost)",
            tailscaleOnly: true,
            usesLegacyHistory: false
        )
        XCTAssertEqual(CantripServerDisplay.friendlyName(for: tailscaleServer), "Work Mac mini")

        let customNamed = SavedServer(
            id: UUID(),
            name: "Studio Desk",
            url: "https://studio-m5.cantrip.example",
            tailscaleOnly: true,
            usesLegacyHistory: false
        )
        XCTAssertEqual(CantripServerDisplay.friendlyName(for: customNamed), "Studio Desk")

        let thisMac = SavedServer(
            id: UUID(),
            name: "This Mac",
            url: "http://localhost:8765",
            tailscaleOnly: true,
            usesLegacyHistory: false
        )
        XCTAssertEqual(CantripServerDisplay.friendlyName(for: thisMac, isLocal: true), "This Mac")
        XCTAssertEqual(
            CantripServerDisplay.endpointDetail(
                for: tailscaleServer,
                isLocal: false,
                activeEndpoint: tailscaleHost,
                routeLabel: "Tailscale",
                isSelected: true
            ),
            "\(tailscaleHost) · Tailscale"
        )
    }

    func testConciseHeaderMetadataCombinesRealBackendAndLatestContextUsage() throws {
        let json = """
        {
          "id": "home-1",
          "title": "Cantrip Home",
          "workdir": "/tmp",
          "isStreaming": false,
          "canResume": false,
          "councilMode": false,
          "queuedCount": 0,
          "backend": "Copilot",
          "messages": [
            {
              "id": "m1",
              "role": "user",
              "text": "hello",
              "thinking": "",
              "activities": [],
              "promptUsage": {
                "contextTokens": 321000,
                "contextLimit": 983000
              }
            }
          ]
        }
        """
        let session = try JSONDecoder().decode(CantripRemoteSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.effectiveBackendLabel, "Copilot")
        XCTAssertEqual(session.conciseContextSummary, "321k / 983k (33%)")
        XCTAssertEqual(session.conciseHeaderMetadata, "Copilot · 321k / 983k (33%)")
        XCTAssertEqual(session.compactContextMetadata, "Copilot · 33% ctx")

        var privateLocal = session
        privateLocal.isLocalPrivate = true
        XCTAssertEqual(privateLocal.effectiveBackendLabel, "Private Local")
    }

    func testInspectorStateDerivesRealRunningAttentionSpacesAndUpcomingWithoutPlaceholders() throws {
        let working = try JSONDecoder().decode(CantripRemoteSession.self, from: Data("""
        {
          "id": "tab-1",
          "title": "Cantrip",
          "workdir": "/tmp/cantrip",
          "isStreaming": true,
          "canResume": false,
          "councilMode": false,
          "queuedCount": 1,
          "status": "Running simulator checks"
        }
        """.utf8))
        let waiting = try JSONDecoder().decode(CantripRemoteSession.self, from: Data("""
        {
          "id": "tab-2",
          "title": "Deploy",
          "workdir": "/tmp/deploy",
          "isStreaming": false,
          "canResume": false,
          "councilMode": false,
          "queuedCount": 0,
          "pendingInputCount": 1
        }
        """.utf8))

        let running = CantripInspectorState.runningItems(
            sessions: [working, waiting],
            homeSummary: nil,
            background: nil
        )
        XCTAssertEqual(running.count, 1)
        XCTAssertEqual(running.first?.title, "Cantrip")
        XCTAssertEqual(running.first?.subtitle, "Running simulator checks")
        XCTAssertEqual(running.first?.badge, "1 queued")

        let attention = CantripInspectorState.attentionItems(
            sessions: [working, waiting],
            homeSummary: nil,
            background: nil,
            errorMessage: nil
        )
        XCTAssertEqual(attention.count, 1)
        XCTAssertEqual(attention.first?.title, "Deploy needs your input")
        XCTAssertEqual(attention.first?.action, .openTab("tab-2"))

        XCTAssertEqual(
            CantripInspectorState.attentionCount(sessions: [working, waiting], homeSummary: nil, background: nil),
            1
        )

        let pinnedSpace = try JSONDecoder().decode(CantripSpaceSummary.self, from: Data("""
        {
          "id": "trip",
          "name": "Trip Planner",
          "subtitle": "Packing list",
          "icon": "airplane",
          "accent": "#4C9DFF",
          "pinned": true
        }
        """.utf8))
        let unpinnedSpace = try JSONDecoder().decode(CantripSpaceSummary.self, from: Data("""
        {
          "id": "notes",
          "name": "Scratchpad",
          "icon": "note.text",
          "accent": "#34C759",
          "pinned": false
        }
        """.utf8))
        let highlighted = CantripInspectorState.highlightedSpaces(from: [pinnedSpace, unpinnedSpace])
        XCTAssertEqual(highlighted.title, "PINNED SPACES")
        XCTAssertEqual(highlighted.items.map(\.id), ["trip"])

        let fallback = CantripInspectorState.highlightedSpaces(from: [unpinnedSpace])
        XCTAssertEqual(fallback.title, "SPACES")
        XCTAssertEqual(fallback.items.map(\.id), ["notes"])

        let upcoming = [
            CantripHomeUpcomingItem(
                id: "u1", kind: "scheduled", title: "Nightly check",
                nextRunAt: Date().addingTimeInterval(3600), schedule: "Daily", owner: "Cantrip Home"
            ),
            CantripHomeUpcomingItem(
                id: "u2", kind: "scheduled", title: "Paused job",
                schedule: "Weekly", owner: "Cantrip Home", state: "paused"
            ),
        ]
        let preview = CantripInspectorState.upcomingPreview(from: upcoming)
        XCTAssertEqual(preview.map(\.id), ["u1"])
    }
}
