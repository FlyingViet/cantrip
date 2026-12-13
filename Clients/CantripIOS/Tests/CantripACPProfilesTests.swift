import Foundation
import XCTest
@testable import Hermes

final class CantripACPProfilesTests: XCTestCase {

    func testSnapshotDecodesHostRemoteACPRoutesContractWithoutExposingSecrets() throws {
        // Verbatim wire shape emitted by `Sources/Cantrip/RemoteControl/RemoteACPRoutes.swift`.
        let json = """
        {
          "defaultProfileID": "opencode",
          "profiles": [
            {
              "id": "opencode",
              "name": "OpenCode",
              "executable": "/opt/homebrew/bin/opencode",
              "arguments": ["acp"],
              "workingDirectory": null,
              "envKeys": ["OPENAI_API_KEY"],
              "presetID": "opencode",
              "enabled": true,
              "available": true,
              "resolvedExecutable": "/opt/homebrew/bin/opencode",
              "commandSummary": "opencode acp"
            }
          ],
          "presets": [
            {
              "id": "gemini",
              "name": "Gemini CLI",
              "executable": "gemini",
              "arguments": ["--experimental-acp"],
              "installHint": "npm i -g @google/gemini-cli",
              "installed": false
            }
          ],
          "message": "Added 1 detected ACP agent profile(s)."
        }
        """
        let snap = try JSONDecoder().decode(CantripACPProfilesSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snap.defaultProfileID, "opencode")
        XCTAssertEqual(snap.profiles.count, 1)
        XCTAssertEqual(snap.profiles[0].name, "OpenCode")
        XCTAssertEqual(snap.profiles[0].arguments, ["acp"])
        XCTAssertEqual(snap.profiles[0].resolvedExecutable, "/opt/homebrew/bin/opencode")
        XCTAssertEqual(snap.profiles[0].commandPreview, "opencode acp")
        XCTAssertEqual(snap.profiles[0].envKeys, ["OPENAI_API_KEY"])
        XCTAssertTrue(snap.profiles[0].available)
        XCTAssertEqual(snap.presets.first?.id, "gemini")
        XCTAssertEqual(snap.presets.first?.commandPreview, "gemini --experimental-acp")
        XCTAssertEqual(snap.presets.first?.installed, false)
        XCTAssertEqual(snap.message, "Added 1 detected ACP agent profile(s).")
    }

    func testEditorDraftValidationAndNestedHostMutationContract() throws {
        let existing = CantripACPProfile(
            id: "custom-acp",
            name: "Custom ACP",
            executable: "/usr/local/bin/my-agent",
            arguments: ["--acp", "--stdio"],
            workingDirectory: "/tmp/repo",
            envKeys: ["KEEP_KEY", "DROP_KEY"],
            presetID: nil,
            enabled: true,
            available: true,
            resolvedExecutable: "/usr/local/bin/my-agent",
            commandSummary: "my-agent --acp --stdio"
        )
        var draft = ACPProfileEditorDraft(profile: existing)
        XCTAssertTrue(draft.isValid)
        draft.removedEnvKeys.insert("DROP_KEY")
        draft.newEnvLines = "MALFORMED_LINE_WITHOUT_EQUALS"
        XCTAssertNotNil(draft.envParseError)
        XCTAssertFalse(draft.isValid)

        draft.newEnvLines = """
        # Comment line
        ADDED_KEY=value=with=equals
        SECOND_KEY=hello
        """
        XCTAssertNil(draft.envParseError)
        XCTAssertTrue(draft.isValid)
        draft.setAsDefault = true

        let mutation = draft.buildMutation()
        XCTAssertEqual(mutation.action, "upsert")
        XCTAssertEqual(mutation.setDefault, true)
        XCTAssertEqual(mutation.profile?.id, "custom-acp")
        XCTAssertEqual(mutation.profile?.arguments, ["--acp", "--stdio"])
        XCTAssertEqual(mutation.profile?.workingDirectory, "/tmp/repo")
        XCTAssertEqual(mutation.profile?.environment?["ADDED_KEY"], "value=with=equals")
        XCTAssertEqual(mutation.profile?.environment?["SECOND_KEY"], "hello")
        XCTAssertEqual(mutation.profile?.removeEnvKeys, ["DROP_KEY"])

        // Verify exact wire JSON expected by `RemoteACPRoutes.swift`: nested `profile` object + `setDefault`.
        let encoded = try JSONEncoder().encode(mutation)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["action"] as? String, "upsert")
        XCTAssertEqual(obj["setDefault"] as? Bool, true)
        let nested = try XCTUnwrap(obj["profile"] as? [String: Any])
        XCTAssertEqual(nested["id"] as? String, "custom-acp")
        XCTAssertEqual(nested["name"] as? String, "Custom ACP")
        XCTAssertEqual(nested["executable"] as? String, "/usr/local/bin/my-agent")
        XCTAssertEqual(nested["arguments"] as? [String], ["--acp", "--stdio"])
        XCTAssertEqual(nested["workingDirectory"] as? String, "/tmp/repo")
        XCTAssertEqual(nested["removeEnvKeys"] as? [String], ["DROP_KEY"])
        let envObj = try XCTUnwrap(nested["environment"] as? [String: String])
        XCTAssertEqual(envObj["ADDED_KEY"], "value=with=equals")
    }

    func testModelOptionDisplayNameUsedInPickerLabel() throws {
        let json = """
        {
          "selection": { "model": "opencode", "effort": "", "contextTier": "" },
          "defaults": { "model": "opencode", "effort": "", "contextTier": "" },
          "usesDefaults": true,
          "revision": "rev-1",
          "models": [
            { "id": "opencode", "displayName": "OpenCode", "reasoningEfforts": [], "contextTiers": [] },
            { "id": "gemini", "displayName": "Gemini CLI", "reasoningEfforts": [], "contextTiers": [] }
          ],
          "tiers": [],
          "fileDefaultModel": "opencode",
          "fileDefaultContextTier": null,
          "unavailableReason": null,
          "catalogError": null,
          "isRefreshing": false,
          "backend": "ACP",
          "ownBackend": "ACP",
          "macBackend": "Copilot",
          "backends": [
            { "id": "Copilot", "label": "Copilot", "available": true },
            { "id": "ACP", "label": "ACP", "available": true }
          ]
        }
        """
        let settings = try JSONDecoder().decode(CantripModelSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.label("opencode"), "OpenCode")
        XCTAssertEqual(settings.label("gemini"), "Gemini CLI")
        XCTAssertEqual(settings.autoLabel, "Auto (Mac default: OpenCode)")
        XCTAssertEqual(settings.catalogModels.map(\.title), ["OpenCode", "Gemini CLI"])
    }
}
