import Foundation
import XCTest
@testable import Cantrip

/// `cantrip tab model` reads and sets a tab's model over the local CLI socket, with no pairing
/// token, through the same revision-checked `updateModelSettings` the Remote API uses.
@MainActor
final class TabModelCLIXCTests: XCTestCase {
    private var saved: (BackendKind, Bool, ModelTierMap, [CopilotModelInfo], String, String)!

    override func setUp() async throws {
        let settings = AppSettings.shared
        saved = (settings.backend, settings.smartTierRoutingEnabled, settings.modelTiers,
                 settings.claudeModelCatalog, settings.claudeModel, settings.claudeEffort)
        settings.backend = .claudeCode
        settings.smartTierRoutingEnabled = true
        settings.claudeModel = "opus"
        settings.claudeEffort = ""
        settings.modelTiers = ModelTierMap()
        settings.claudeModelCatalog = ["default", "opus", "sonnet", "haiku", "claude-fable-5-2"].map {
            CopilotModelInfo(id: $0, reasoningEfforts: ["low", "medium", "high", "xhigh", "max"])
        }
    }

    override func tearDown() async throws {
        let settings = AppSettings.shared
        settings.backend = saved.0
        settings.smartTierRoutingEnabled = saved.1
        settings.modelTiers = saved.2
        settings.claudeModelCatalog = saved.3
        settings.claudeModel = saved.4
        settings.claudeEffort = saved.5
    }

    func testTabModelParsesItsArguments() throws {
        XCTAssertEqual(try CantripCLI.TabCommand.parse(["model", "tab-1"]),
                       .model(id: "tab-1", model: nil, effort: nil, backend: nil, json: false))
        XCTAssertEqual(try CantripCLI.TabCommand.parse(["model", "tab-1", "deep", "--effort", "high", "--backend", "claude", "--json"]),
                       .model(id: "tab-1", model: "deep", effort: "high", backend: "claude", json: true))
        XCTAssertThrowsError(try CantripCLI.TabCommand.parse(["model"]))
        XCTAssertThrowsError(try CantripCLI.TabCommand.parse(["model", "tab-1", "--effort"]))
        XCTAssertTrue(CantripCLI.usage.contains("cantrip tab model ID [MODEL|TIER|default]"))
        XCTAssertTrue(CantripHomeTabControlBlocks.protocolGuidance.contains("cantrip tab model TAB_ID"))
    }

    func testTabModelSetAndGetThroughCLIServer() async throws {
        // The test process's own scratch socket, never the running host's.
        XCTAssertTrue(CantripPaths.isXCTestHost)
        let liveSocket = String(cString: getpwuid(getuid())!.pointee.pw_dir) + "/.cache/Cantrip/cantrip.sock"
        XCTAssertNotEqual(CLIServer.socketPath, liveSocket)

        let manager = SessionManager()
        let tab = ChatSession(id: UUID())
        defer { tab.cancel() }
        manager.sessions.append(tab)
        let control = HostControl(manager: manager)
        CLIServer.shared.controlHandler = { control.handle($0) }
        CLIServer.shared.start()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: CLIServer.socketPath) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        func ask(_ extra: [String: Any]) async throws -> [String: Any] {
            var object: [String: Any] = ["command": "tab", "action": "model", "id": tab.id.uuidString]
            object.merge(extra) { $1 }
            let request = object
            return try await Task.detached { try CantripCLI.request(request) }.value
        }
        func refused(_ extra: [String: Any]) async -> String? {
            do { _ = try await ask(extra); return nil } catch let failure as CantripCLI.Failure { return failure.message }
            catch { return error.localizedDescription }
        }

        // Get: the Mac's default, chosen by routing.
        let initial = try await ask([:])
        XCTAssertEqual(initial["backend"] as? String, BackendKind.claudeCode.rawValue)
        XCTAssertEqual(initial["model"] as? String, "opus")
        XCTAssertEqual(initial["routing"] as? String, "default")
        XCTAssertEqual(initial["routed"] as? Bool, true)
        XCTAssertTrue((initial["text"] as? String)?.contains("Routed · Mac default") == true, "\(initial)")

        // Set a concrete model: the owner's pin.
        let pinned = try await ask(["model": "claude-fable-5-2", "effort": "xhigh"])
        XCTAssertEqual(pinned["routing"] as? String, "pinned")
        XCTAssertEqual(pinned["routed"] as? Bool, false)
        XCTAssertEqual(tab.tabMetadata.claudeModelSettings,
                       SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: ""))
        let read = try await ask([:])
        XCTAssertEqual(read["model"] as? String, "claude-fable-5-2")
        XCTAssertEqual(read["effort"] as? String, "xhigh")
        XCTAssertEqual(read["routingLabel"] as? String, "Pinned by you")

        // A tier hands the choice back to routing; `default` clears the tab's own model.
        let tier = try await ask(["model": "Deep"])
        XCTAssertEqual(tier["routing"] as? String, "tier")
        XCTAssertEqual(tab.tabMetadata.claudeModelSettings?.model, "deep")
        let cleared = try await ask(["model": "default"])
        XCTAssertEqual(cleared["routing"] as? String, "default")
        XCTAssertNil(tab.tabMetadata.claudeModelSettings)

        // Revision-checked like the Remote API; bad input changes nothing.
        let stale = await refused(["model": "sonnet", "revision": "stale"])
        XCTAssertTrue(stale?.contains("changed on another device") == true, stale ?? "accepted")
        let badBackend = await refused(["backend": "gpt"])
        XCTAssertTrue(badBackend?.contains("--backend takes") == true, badBackend ?? "accepted")
        let unknownModel = await refused(["model": "no-such-model"])
        XCTAssertTrue(unknownModel?.contains("catalog") == true, unknownModel ?? "accepted")
        XCTAssertNil(tab.tabMetadata.claudeModelSettings)
        let missing = await refused(["id": UUID().uuidString])
        XCTAssertTrue(missing?.contains("No open tab") == true, missing ?? "accepted")
        // A host-spawned process with no tab of its own is refused, not treated as the terminal.
        let unverified = TabInsight.handle(["command": "tab", "action": "model", "id": tab.id.uuidString,
                                            "model": "sonnet", "_verifiedCaller": "unverified", "from": "unverified"],
                                           manager: manager)
        XCTAssertTrue((unverified["error"] as? String)?.contains("Only Cantrip Home") == true, "\(unverified)")
        XCTAssertNil(tab.tabMetadata.claudeModelSettings)
        // Another tab that isn't its parent (or Home) can't change it.
        XCTAssertThrowsError(try TabControlService.model(tabReference: tab.id.uuidString, model: "sonnet", effort: nil,
                                                         backend: nil, from: UUID(), manager: manager)) { error in
            XCTAssertEqual((error as? TabControlError)?.status, 403)
        }
        XCTAssertNil(tab.tabMetadata.claudeModelSettings)
    }

    func testResavingAnInheritedModelKeepsItInheritedAndAChangePinsIt() throws {
        let tab = ChatSession(id: UUID())
        defer { tab.cancel() }
        let inherited = SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: "", inherited: true)
        try tab.saveModelSelection(inherited, for: .claudeCode)
        // A client re-posting the same selection (no inherited flag on the wire) keeps it inherited.
        try tab.updateModelSettings(SessionModelSelection(model: "claude-fable-5-2", effort: "xhigh", contextTier: ""),
                                    revision: tab.modelSettingsRevision)
        XCTAssertEqual(tab.tabMetadata.claudeModelSettings?.inherited, true)
        XCTAssertEqual(tab.modelSettingsSnapshot.routing, "inherited")
        XCTAssertTrue(tab.modelSettingsSnapshot.routed)
        // The wire selection stays model, effort and contextTier, so clients echoing it back still
        // pass the Remote API's strict field check.
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tab.modelSettingsSnapshot)) as? [String: Any]
        XCTAssertEqual(Set((wire?["selection"] as? [String: Any])?.keys ?? [:].keys), ["model", "effort", "contextTier"])
        XCTAssertEqual(wire?["routingLabel"] as? String, "Routed · inherited from its parent tab")
        // Choosing another effort is the owner's own pin, even from a picker that held the flag.
        try tab.updateModelSettings(SessionModelSelection(model: "claude-fable-5-2", effort: "high", contextTier: "", inherited: true),
                                    revision: tab.modelSettingsRevision)
        XCTAssertNil(tab.tabMetadata.claudeModelSettings?.inherited)
        XCTAssertEqual(tab.modelSettingsSnapshot.routing, "pinned")
        XCTAssertFalse(tab.modelSettingsSnapshot.routed)
    }
}
