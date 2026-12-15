import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Hermes

private final class SettingsMapRequestProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest) async throws -> (Int, Data))?
    private var responseTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { responseTask?.cancel() }
    override func startLoading() {
        responseTask = Task { @MainActor in
            do {
                let handler = try XCTUnwrap(Self.handler)
                let (status, data) = try await handler(request)
                let response = try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(request.url),
                    statusCode: status, httpVersion: nil, headerFields: nil))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
}

/// The shared settings map: its pages, the status card, Macs with last seen, model tiers from the
/// Mac, the per-tab picker's tiers, and settings saved by the previous version.
@MainActor
final class SettingsMapTests: XCTestCase {
    private static let tiersJSON: [String: Any] = [
        "tiers": ["fast", "standard", "deep"], "revision": "tiers-1",
        "backends": [[
            "id": "Copilot", "label": "Copilot",
            "models": [
                ["id": "claude-haiku-5.5", "label": "claude-haiku-5.5", "efforts": ["low", "high"],
                 "price": "10 in · 50 out credits per 1M tokens"],
                ["id": "claude-opus-5.5", "label": "claude-opus-5.5", "efforts": ["high", "xhigh"]],
                ["id": "gpt-5.6-sol", "label": "gpt-5.6-sol", "efforts": ["high"]],
            ],
            "cells": [
                ["tier": "fast", "label": "Fast", "choices": [["model": "claude-haiku-5.5", "effort": "low", "label": "claude-haiku-5.5", "offered": true]],
                 "isDefault": true, "model": "claude-haiku-5.5", "effort": "low"],
                ["tier": "standard", "label": "Standard", "choices": [["model": "gpt-5.6-sol", "effort": "high"]],
                 "isDefault": true, "model": "gpt-5.6-sol", "effort": "high"],
                ["tier": "deep", "label": "Deep", "choices": [["model": "gone-1", "effort": "", "offered": false],
                                                             ["model": "claude-opus-5.5", "effort": "xhigh"]],
                 "isDefault": false, "model": "claude-opus-5.5", "effort": "xhigh", "note": "gone-1 isn't offered, so claude-opus-5.5"],
            ],
        ]],
    ]

    private func client() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsMapRequestProtocol.self]
        let client = URLSession(configuration: configuration)
        addTeardownBlock { @MainActor in
            client.invalidateAndCancel()
            SettingsMapRequestProtocol.handler = nil
        }
        return client
    }

    private func model() async throws -> CantripRemoteModel {
        let model = CantripRemoteModel(urlSession: client())
        let configured = await model.configure(url: "https://cantrip.example",
                                              pairingToken: "settings-map-test", tailscaleOnly: true)
        XCTAssertTrue(configured)
        addTeardownBlock { @MainActor in model.setAppActive(false); model.clearConfiguration() }
        return model
    }

    func testPagesFollowTheSharedMapAndReopenTheLastOne() {
        XCTAssertEqual(SettingsDestination.allCases.map(\.title), [
            "Devices", "General", "Models", "Workspace & Memory", "Tools & Integrations", "Voice & Alerts", "Privacy & Safety",
        ])
        XCTAssertEqual(SettingsDestination.allCases.first, .devices, "Devices (Paired Macs) is first at the top")
        XCTAssertEqual(SettingsDestination.available, SettingsDestination.allCases, "all 7 semantic destinations are shown")
        XCTAssertTrue(SettingsDestination.allCases.allSatisfy { !$0.summary.isEmpty && !$0.systemImage.isEmpty })
        XCTAssertEqual(SettingsView.restoredPage("models"), .models)
        XCTAssertEqual(SettingsView.restoredPage("gone"), .devices, "an unknown page opens Devices")
        XCTAssertEqual(SettingsView.restoredPage(""), .devices)
        XCTAssertEqual(SettingsDestination.lastPageKey, "cantrip.settings.lastPage")
        XCTAssertEqual(SettingsDestination.lastPageV2Key, "cantrip.settings.lastPage.v2")

        // Top-level destination filtering matches titles and summaries.
        XCTAssertEqual(SettingsSearchIndex.matchingDestinations(query: "paired macs"), [.devices])
        XCTAssertEqual(SettingsSearchIndex.matchingDestinations(query: "privacy"), [.privacy])
        XCTAssertEqual(SettingsSearchIndex.matchingDestinations(query: ""), SettingsDestination.available)

        // All 10 legacy 10-page lastPage keys migrate deterministically to the 7 destinations.
        let legacyExpectations: [(String, SettingsDestination)] = [
            ("macs", .devices), ("models", .models), ("tools", .tools), ("home", .workspace),
            ("memory", .workspace), ("voice", .voice), ("location", .privacy),
            ("notifications", .voice), ("appearance", .general), ("about", .general),
        ]
        for (legacy, expected) in legacyExpectations {
            XCTAssertEqual(SettingsDestination.migrate(legacy), expected, "legacy \(legacy) -> \(expected)")
        }

        // Dual-write downgrade safety & v2 precedence.
        let suiteName = "com.cantrip.test.settings-dest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("memory", forKey: SettingsDestination.lastPageKey)
        XCTAssertEqual(SettingsDestinationStore.restore(defaults: defaults), .workspace)
        SettingsDestinationStore.save(.privacy, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: SettingsDestination.lastPageV2Key), "privacy")
        XCTAssertEqual(defaults.string(forKey: SettingsDestination.lastPageKey), "location", "dual-writes legacy downgrade-safe key")
        XCTAssertEqual(SettingsDestinationStore.restore(defaults: defaults), .privacy)
    }

    func testSevenPageProjectionSingleFieldInvariantMixedVersionSearchAndDuoHinge() throws {
        // Synthetic full 8-wire-page manifest exercising every canonical wire page ID.
        let wireJSON: [String: Any] = [
            "version": 1, "revision": "rev-proj-1", "mac": "Test Mac", "local": true,
            "pages": [
                ["id": "macs", "title": "Macs", "sections": [
                    ["id": "remote", "title": "Remote control", "fields": [
                        ["key": "remoteControlEnabled", "type": "toggle", "label": "Remote control", "value": false],
                        ["key": "remoteControlPort", "type": "port", "label": "HTTP port", "value": 8765,
                         "visibleWhen": ["key": "remoteControlEnabled", "values": [true]]],
                        ["key": "remoteLANPort", "type": "port", "label": "Direct port", "value": 0,
                         "visibleWhen": ["key": "remoteControlEnabled", "values": [true]]],
                        ["key": "remoteLANStatus", "type": "info", "label": "Local network", "value": "Listening on 8766"],
                        ["key": "revokePairingTickets", "type": "action", "label": "Revoke Pending Pairing Codes"],
                        ["key": "rotatePairingToken", "type": "action", "label": "Replace Pairing Token"],
                    ]],
                    ["id": "pairing", "title": "Pair a device", "fields": [
                        ["key": "showPairingCode", "type": "action", "label": "Show Pairing Code"],
                    ]],
                    ["id": "watch", "title": "Apple Watch", "fields": [
                        ["key": "watchInternetRouteEnabled", "type": "toggle", "label": "Watch internet route", "value": false],
                    ]],
                ]],
                ["id": "models", "title": "Models", "sections": [
                    ["id": "defaults", "title": "New tabs", "fields": [
                        ["key": "backend", "type": "choice", "label": "Backend", "value": "Copilot"],
                        ["key": "allowActions", "type": "toggle", "label": "Act on my behalf", "value": false],
                    ]],
                    ["id": "claude", "title": "Claude Code", "link": true, "fields": [
                        ["key": "claudeModel", "type": "choice", "label": "Model", "value": ""],
                    ]],
                    ["id": "acp", "title": "ACP Agents", "link": true, "fields": [
                        ["key": "acpDefaultProfileID", "type": "choice", "label": "Default ACP agent", "value": ""],
                    ]],
                    ["id": "duplexVoice", "title": "Full-Duplex Voice brain", "fields": [
                        ["key": "duplexVoiceEnabled", "type": "toggle", "label": "Full-Duplex Voice", "value": false],
                        ["key": "duplexVoiceEffort", "type": "choice", "label": "Voice Effort", "value": "low"],
                    ]],
                ]],
                ["id": "tools", "title": "Tools & sign-ins", "sections": [
                    ["id": "endpoint", "title": "OpenAI-compatible API", "fields": [
                        ["key": "openAIEndpointEnabled", "type": "toggle", "label": "OpenAI API", "value": false],
                    ]],
                    ["id": "cli", "title": "Command-line tools", "link": true, "fields": [
                        ["key": "claudePath", "type": "path", "label": "claude", "value": "/opt/homebrew/bin/claude"],
                    ]],
                    ["id": "skills", "title": "Skills", "fields": [
                        ["key": "skillsAutoLink", "type": "toggle", "label": "Link new skills automatically", "value": true],
                    ]],
                    ["id": "codeMode", "title": "Code mode", "fields": [
                        ["key": "codeModeEnabled", "type": "toggle", "label": "Code mode", "value": false],
                    ]],
                    ["id": "muse", "title": "Muse", "fields": [
                        ["key": "museEnabled", "type": "toggle", "label": "Muse", "value": false],
                    ]],
                ]],
                ["id": "home", "title": "Home & tabs", "sections": [
                    ["id": "home", "title": "Cantrip Home", "fields": [
                        ["key": "cantripHomeEnabled", "type": "toggle", "label": "Cantrip Home", "value": true],
                    ]],
                    ["id": "childTabs", "title": "Child tabs", "fields": [
                        ["key": "childTabsAutoFork", "type": "toggle", "label": "Auto-fork", "value": true],
                    ]],
                    ["id": "tabs", "title": "Tabs", "fields": [
                        ["key": "claudeWorkdir", "type": "path", "label": "Default folder", "value": "/tmp/demo"],
                    ]],
                    ["id": "builds", "title": "Builds", "fields": [
                        ["key": "buildQueueEnabled", "type": "toggle", "label": "Build queue", "value": false],
                    ]],
                ]],
                ["id": "memory", "title": "Memory", "sections": [
                    ["id": "memory", "title": "Memory", "fields": [
                        ["key": "memoryEnabled", "type": "toggle", "label": "Memory vault", "value": false],
                    ]],
                    ["id": "context", "title": "Context", "fields": [
                        ["key": "fileRAGEnabled", "type": "toggle", "label": "Document RAG", "value": false],
                        ["key": "shareCalendar", "type": "toggle", "label": "Calendar context", "value": false],
                    ]],
                ]],
                ["id": "location", "title": "Location", "sections": [
                    ["id": "mac", "title": "This Mac", "fields": [
                        ["key": "shareLocation", "type": "toggle", "label": "Share Mac location", "value": false],
                    ]],
                ]],
                ["id": "appearance", "title": "Appearance", "sections": [
                    ["id": "panel", "title": "Cantrip on this Mac", "fields": [
                        ["key": "interfaceMode", "type": "choice", "label": "Interface", "value": "window"],
                    ]],
                ]],
                ["id": "about", "title": "About & Updates", "sections": [
                    ["id": "startup", "title": "Startup", "fields": [
                        ["key": "launchAtLogin", "type": "toggle", "label": "Launch at login", "value": true],
                    ]],
                    ["id": "cli", "title": "Command-line tool", "fields": [
                        ["key": "installCommandLineTool", "type": "action", "label": "Install cantrip CLI"],
                    ]],
                    ["id": "access", "title": "View Mac", "fields": [
                        ["key": "remoteDesktopEnabled", "type": "toggle", "label": "Allow View Mac", "value": false],
                    ]],
                    ["id": "storage", "title": "Storage upkeep", "fields": [
                        ["key": "storageUpkeepEnabled", "type": "toggle", "label": "Storage upkeep", "value": true],
                    ]],
                    ["id": "simulators", "title": "Simulator pool", "link": true, "fields": [
                        ["key": "simulatorPoolPhone", "type": "text", "label": "iPhone model", "value": "iPhone 17 Pro"],
                    ]],
                ]],
                // Mixed-version compatibility: unknown future wire page must not crash or vanish!
                ["id": "futureExperimental", "title": "Future", "sections": [
                    ["id": "beta", "title": "Beta", "fields": [
                        ["key": "futureToggle", "type": "toggle", "label": "Future feature", "value": true],
                    ]],
                ]],
            ],
        ]
        let manifest = try JSONDecoder().decode(CantripSettingsManifest.self, from: JSONSerialization.data(withJSONObject: wireJSON))

        // Unfiltered projection: EVERY wire field must appear EXACTLY ONCE (0 duplicates, 0 drops).
        let unfiltered = SettingsProjection.project(manifest, filterVisible: false)
        let wireKeys = manifest.pages.flatMap { $0.sections.flatMap(\.fields) }.map(\.key)
        let projectedKeys = SettingsDestination.allCases.flatMap { unfiltered[$0]!.allSections.flatMap { $0.section.fields.map(\.key) } }
        XCTAssertEqual(projectedKeys.count, wireKeys.count, "Every wire field must appear once with zero drops")
        XCTAssertEqual(Set(projectedKeys), Set(wireKeys), "Zero duplicate or missing wire fields")
        XCTAssertEqual(projectedKeys.count, Set(projectedKeys).count, "No duplicate editable field occurrences")

        // Verify canonical projections.
        XCTAssertTrue(unfiltered[.voice]!.primary.contains { $0.wireSectionID == "duplexVoice" })
        XCTAssertFalse(unfiltered[.models]!.allSections.contains { $0.wireSectionID == "duplexVoice" })
        XCTAssertTrue(unfiltered[.privacy]!.primary.flatMap(\.section.fields).contains { $0.key == "allowActions" })
        XCTAssertFalse(unfiltered[.models]!.allSections.flatMap(\.section.fields).contains { $0.key == "allowActions" })
        XCTAssertTrue(unfiltered[.workspace]!.advanced.map(\.wireSectionID).contains("childTabs"))
        XCTAssertTrue(unfiltered[.workspace]!.advanced.map(\.wireSectionID).contains("builds"))
        XCTAssertTrue(unfiltered[.models]!.advanced.map(\.wireSectionID).contains("acp"))
        XCTAssertTrue(unfiltered[.tools]!.advanced.map(\.wireSectionID).contains("codeMode"))
        XCTAssertTrue(unfiltered[.devices]!.advanced.flatMap(\.section.fields).contains { $0.key == "remoteControlPort" })
        XCTAssertTrue(unfiltered[.general]!.primary.flatMap(\.section.fields).contains { $0.key == "futureToggle" })

        // Filtered projection prunes hidden `visibleWhen` sections cleanly (no empty Devices › Advanced group when remoteControlEnabled == false).
        let filtered = SettingsProjection.project(manifest, filterVisible: true)
        XCTAssertTrue(filtered[.devices]!.advanced.isEmpty, "Empty Advanced groups must be pruned before rendering")

        // Unified Search: finds hidden prerequisite fields with explanation, finds native items (with power knobs flagged Advanced), NEVER indexes private values/paths.
        let portHits = SettingsSearchIndex.search(query: "HTTP port", manifest: manifest, macName: "Test Mac", isMacOS: false)
        let portHit = try XCTUnwrap(portHits.first { $0.id == "field.remoteControlPort" })
        XCTAssertEqual(portHit.destination, .devices)
        XCTAssertTrue(portHit.isAdvanced)
        XCTAssertEqual(portHit.prerequisiteFieldKey, "remoteControlEnabled")
        XCTAssertTrue(portHit.prerequisiteHint?.contains("Remote control") == true)

        let sandboxHits = SettingsSearchIndex.search(query: "seatbelt", manifest: manifest, macName: "Test Mac", isMacOS: false)
        let sandboxHit = try XCTUnwrap(sandboxHits.first { $0.id == "native.sandbox" })
        XCTAssertEqual(sandboxHit.destination, .privacy)
        XCTAssertTrue(sandboxHit.isAdvanced)

        let hooksHit = try XCTUnwrap(SettingsSearchIndex.search(query: "hooks", manifest: manifest, macName: "Test Mac", isMacOS: false).first { $0.id == "native.hooks" })
        XCTAssertEqual(hooksHit.destination, .tools)
        XCTAssertTrue(hooksHit.isAdvanced)

        let acpHit = try XCTUnwrap(SettingsSearchIndex.search(query: "ACP Profiles", manifest: manifest, macName: "Test Mac", isMacOS: false).first { $0.id == "native.acpProfiles" })
        XCTAssertEqual(acpHit.destination, .models)
        XCTAssertTrue(acpHit.isAdvanced)

        let buildResHit = try XCTUnwrap(SettingsSearchIndex.search(query: "Build Resources", manifest: manifest, macName: "Test Mac", isMacOS: false).first { $0.id == "native.buildResources" })
        XCTAssertEqual(buildResHit.destination, .workspace)
        XCTAssertTrue(buildResHit.isAdvanced)

        let privatePathLeakHits = SettingsSearchIndex.search(query: "/tmp/demo", manifest: manifest, macName: "Test Mac", isMacOS: false)
        XCTAssertTrue(privatePathLeakHits.isEmpty, "Search must NEVER index field values or paths")

        // Duplicate-free Duplex Voice search: returns ONE canonical hit on Voice & Alerts (no manifest duplicate).
        let duplexHits = SettingsSearchIndex.search(query: "Full-Duplex Voice", manifest: manifest, macName: "Test Mac", isMacOS: false)
        XCTAssertEqual(duplexHits.count, 1, "Duplex Voice search must deduplicate wire fields against native section")
        XCTAssertEqual(duplexHits.first?.id, "native.duplexVoice")
        XCTAssertEqual(duplexHits.first?.destination, .voice)

        // Linked section inside Advanced: search resolves destination, isAdvanced=true, and sectionID="cli".
        let cliHits = SettingsSearchIndex.search(query: "claude", manifest: manifest, macName: "Test Mac", isMacOS: false)
        let cliPathHit = try XCTUnwrap(cliHits.first { $0.id == "field.claudePath" })
        XCTAssertEqual(cliPathHit.destination, .tools)
        XCTAssertTrue(cliPathHit.isAdvanced)
        XCTAssertEqual(cliPathHit.sectionID, "cli")

        // Unavailable backend search routing sets openUnavailableBackends=true + sectionID so the subpage pushes automatically.
        let unavailHits = SettingsSearchIndex.search(
            query: "Claude Code",
            manifest: manifest,
            macName: "Test Mac",
            isMacOS: false,
            unavailableBackendSectionIDs: ["claude"]
        )
        let claudeModelHit = try XCTUnwrap(unavailHits.first { $0.id == "field.claudeModel" })
        XCTAssertEqual(claudeModelHit.destination, .models)
        XCTAssertTrue(claudeModelHit.openUnavailableBackends)
        XCTAssertEqual(claudeModelHit.sectionID, "claude")

        // Shared SettingsFocusRouter survives subpage destruction/recreation:
        // search unavailable Claude -> Back twice (destroying subpage) -> manual reopen MUST NOT re-push Claude detail!
        let router = SettingsFocusRouter()
        let focus = SettingsNavigationFocus(destination: .models, sectionID: "claude", fieldKey: "claudeModel", openUnavailableBackends: true)
        router.set(focus)
        XCTAssertEqual(router.consumeContainerPush(matching: .models)?.nonce, focus.nonce)
        XCTAssertEqual(router.consumeLinkPush(matching: .models)?.nonce, focus.nonce)
        // Simulate Back twice + recreated subpage reading the same shared router:
        XCTAssertNil(router.consumeContainerPush(matching: .models), "Recreated page must not re-push container")
        XCTAssertNil(router.consumeLinkPush(matching: .models), "Recreated subpage must not re-push link detail")
        // Manual tap clears focus cleanly; a fresh search selection with a new nonce pushes once again.
        router.clear()
        XCTAssertNil(router.focus(for: .models))
        let nextFocus = SettingsNavigationFocus(destination: .models, sectionID: "claude", fieldKey: "claudeModel", openUnavailableBackends: true)
        router.set(nextFocus)
        XCTAssertEqual(router.consumeContainerPush(matching: .models)?.nonce, nextFocus.nonce)
        XCTAssertEqual(router.consumeLinkPush(matching: .models)?.nonce, nextFocus.nonce)

        // Duo hinge-safe split metrics:
        // - Upright unfolded Duo: hinge centered at exact screen midpoint, sidebar inside leading segment.
        let duoPortrait = SettingsDuoSplitLayout.metrics(totalWidth: 800, isLandscape: false, hingeWidth: 16)
        XCTAssertEqual(duoPortrait.hingeOriginX, 392, "Hinge gap must sit at exact center of upright unfolded Duo")
        XCTAssertEqual(duoPortrait.leadingWidth, 392)
        XCTAssertEqual(duoPortrait.hingeGap, 16)
        XCTAssertEqual(duoPortrait.trailingWidth, 392)
        XCTAssertEqual(duoPortrait.leadingWidth + duoPortrait.hingeGap + duoPortrait.trailingWidth, 800)

        // - Landscape unfolded Duo: physical hinge is horizontal, so no vertical hinge gap splits panes off-center.
        let duoLandscape = SettingsDuoSplitLayout.metrics(totalWidth: 960, isLandscape: true, hingeWidth: 16)
        XCTAssertNil(duoLandscape.hingeOriginX)
        XCTAssertEqual(duoLandscape.hingeGap, 0)
        XCTAssertEqual(duoLandscape.leadingWidth + duoLandscape.trailingWidth, 960)
    }

    func testModelTiersLoadAndSaveOneCellOnTheMac() async throws {
        let model = try await model()
        var posted: [String: Any]?
        SettingsMapRequestProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/model-tiers")
            if request.httpMethod == "POST" {
                let body = try XCTUnwrap(request.httpBody ?? request.httpBodyStream.map { stream in
                    stream.open(); defer { stream.close() }
                    var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
                    return data
                })
                posted = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            }
            return (200, try JSONSerialization.data(withJSONObject: Self.tiersJSON))
        }
        let tiers = try await model.modelTiers()
        let copilot = try XCTUnwrap(tiers.backend("Copilot"))
        XCTAssertEqual(copilot.cells.map(\.tier), ["fast", "standard", "deep"])
        let deep = try XCTUnwrap(copilot.cells.last)
        XCTAssertEqual(copilot.runs(deep), "claude-opus-5.5 · xhigh")
        XCTAssertEqual(deep.note, "gone-1 isn't offered, so claude-opus-5.5")
        XCTAssertEqual(deep.choices.first?.offered, false)
        XCTAssertEqual(copilot.tier(of: "claude-opus-5.5")?.tier, "deep")
        XCTAssertEqual(copilot.model("claude-haiku-5.5")?.price, "10 in · 50 out credits per 1M tokens")
        XCTAssertFalse(CantripModelTiers.summary("deep").isEmpty)

        let change = CantripModelTiersChange.set(deep, on: "Copilot", to: [.init(model: "claude-opus-5.5", effort: "high", label: "x", offered: true)],
                                                 revision: tiers.revision)
        let saved = await model.updateModelTiers(change)
        XCTAssertNotNil(saved)
        XCTAssertEqual(posted?["revision"] as? String, "tiers-1")
        XCTAssertEqual(posted?["backend"] as? String, "Copilot")
        XCTAssertEqual(posted?["tier"] as? String, "deep")
        XCTAssertEqual(posted?["choices"] as? [[String: String]], [["model": "claude-opus-5.5", "effort": "high"]],
                       "only a choice's model and effort go back to the Mac")
        let reset = await model.updateModelTiers(.resetting(deep, on: "Copilot", revision: "tiers-1"))
        XCTAssertNotNil(reset)
        XCTAssertEqual(posted?["reset"] as? Bool, true)

        SettingsMapRequestProtocol.handler = { _ in (404, Data("{\"error\":\"not found\"}".utf8)) }
        do {
            _ = try await model.modelTiers()
            XCTFail("an older Mac has no tiers")
        } catch CantripRemoteError.modelTiersUnsupported {}
    }

    func testTabPickerShowsTiersFirstAndAutoNamesTheMacDefault() throws {
        let json: [String: Any] = [
            "selection": ["model": "deep", "effort": "", "contextTier": ""],
            "defaults": ["model": "claude-opus-5.5", "effort": "xhigh", "contextTier": ""],
            "usesDefaults": false, "revision": "r1", "isRefreshing": false,
            "models": [
                ["id": "fast", "reasoningEfforts": ["low", "high"], "contextTiers": []],
                ["id": "standard", "reasoningEfforts": ["high"], "contextTiers": []],
                ["id": "deep", "reasoningEfforts": ["high", "xhigh"], "contextTiers": []],
                ["id": "claude-opus-5.5", "reasoningEfforts": ["high", "xhigh"], "contextTiers": ["default"], "contextWindow": 200_000,
                 "price": ["input": 400, "output": 2000, "cachedInput": 20, "batchSize": 1_000_000]],
                ["id": "mai-code-2-flash", "price": ["input": 0, "output": 0]],
            ],
            "tiers": [
                ["id": "fast", "label": "Fast", "model": "claude-haiku-5.5", "modelLabel": "claude-haiku-5.5", "effort": "low"],
                ["id": "standard", "label": "Standard", "model": "gpt-5.6-sol", "modelLabel": "gpt-5.6-sol", "effort": "high"],
                ["id": "deep", "label": "Deep", "model": "claude-opus-5.5", "modelLabel": "claude-opus-5.5", "effort": "xhigh"],
            ],
        ]
        let settings = try JSONDecoder().decode(CantripModelSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(settings.catalogModels.map(\.id), ["claude-opus-5.5", "mai-code-2-flash"], "tiers aren't listed as models")
        XCTAssertEqual(settings.label("deep"), "Deep · claude-opus-5.5")
        XCTAssertEqual(settings.label("claude-opus-5.5"), "claude-opus-5.5")
        XCTAssertEqual(settings.autoLabel, "Auto (Mac default: claude-opus-5.5)")
        XCTAssertNil(settings.validationError(settings.selection), "a tier is a valid pick")
        XCTAssertNotNil(settings.validationError(.init(model: "deep", effort: "max", contextTier: "")))
        XCTAssertEqual(settings.catalogModels.first?.summary, "200k context · 400 in · 2000 out credits per 1M tokens")
        XCTAssertEqual(settings.catalogModels.last?.summary, "No AI credits")

        // A Mac from before tiers sends no `tiers`.
        var older = json
        older["tiers"] = nil
        older["models"] = Array((json["models"] as! [[String: Any]]).dropFirst(3))
        let old = try JSONDecoder().decode(CantripModelSettings.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(old.tiers)
        XCTAssertEqual(old.catalogModels.count, 2)
    }

    /// Settings › Tools & sign-ins reads the Mac's shared MCP list: the same status words as
    /// Cantrip's own Settings, which backends use each server, and Macs from before `credentials`.
    func testToolsPageShowsEachServersStatusAndBackends() throws {
        let json: [String: Any] = ["revision": "r", "supportsApproval": true, "servers": [
            ["name": "notes", "remote": false, "oauth": false, "relayed": false, "enabled": true,
             "disabledBackends": [String](), "credentials": false],
            ["name": "flows", "remote": true, "oauth": false, "relayed": true, "enabled": true,
             "disabledBackends": ["Codex"], "credentials": true],
            ["name": "design", "remote": true, "oauth": true, "relayed": true, "enabled": true,
             "disabledBackends": ["Codex", "Antigravity"], "state": ["phase": "failed", "message": "Sign-in failed."]],
            ["name": "errors", "remote": true, "oauth": true, "relayed": true, "enabled": true,
             "disabledBackends": [String](), "state": ["phase": "ready", "expiresAt": "2026-11-01T18:30:00Z"]],
            ["name": "old", "remote": false, "oauth": false, "relayed": false, "enabled": false, "disabledBackends": [String]()],
        ]]
        let snapshot = try JSONDecoder().decode(CantripMCPSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        let byName = Dictionary(uniqueKeysWithValues: snapshot.servers.map { ($0.name, $0) })
        let status = { (name: String) in CantripMCPServersView.status(try XCTUnwrap(byName[name])) }
        XCTAssertEqual(try status("notes"), "Ready")
        XCTAssertEqual(try status("flows"), "Credentials in Mac keychain")
        XCTAssertEqual(try status("design"), "Sign-in failed")
        XCTAssertEqual(CantripMCPServersView.connectLabel(try XCTUnwrap(byName["design"])), "Retry")
        XCTAssertEqual(CantripMCPServersView.connectLabel(try XCTUnwrap(byName["errors"])), "Connect")
        XCTAssertTrue(try status("errors").hasPrefix("Signed in · token until "))
        XCTAssertEqual(try status("old"), "Off")
        XCTAssertNil(byName["old"]?.credentials, "a Mac from before 1.1.13 sends no credentials flag")

        let backends = { (name: String) in CantripMCPServersView.kindAndBackends(try XCTUnwrap(byName[name])) }
        XCTAssertEqual(try backends("notes"), "Local · All backends")
        XCTAssertEqual(try backends("flows"), "Remote · via Cantrip · Copilot, Claude Code, Antigravity")
        XCTAssertEqual(try backends("design"), "Remote · via Cantrip · Copilot, Claude Code")
        XCTAssertEqual(try backends("old"), "Local")
    }

    /// Settings › Tools & sign-ins signs the Mac's GitHub CLI in through Cantrip Home, which shows
    /// GitHub's code as a question; it needs a connected Mac whose Home can ask one.
    func testGitHubSignInNeedsAHomeThatCanAskQuestions() throws {
        func home(_ supportsInputRequests: Bool?) throws -> CantripRemoteSession {
            var json: [String: Any] = [
                "id": "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D", "title": "Cantrip Home", "workdir": "/tmp",
                "isStreaming": false, "canResume": false, "councilMode": false, "queuedCount": 0,
                "queued": [Any](), "isCantripHome": true, "messages": [Any](),
            ]
            if let supportsInputRequests { json["supportsInputRequests"] = supportsInputRequests }
            return try JSONDecoder().decode(CantripRemoteSession.self, from: JSONSerialization.data(withJSONObject: json))
        }
        XCTAssertEqual(SettingsGitHubSection.unavailableReason(isConfigured: false, home: nil), "Connect to your Mac to sign in.")
        XCTAssertEqual(SettingsGitHubSection.unavailableReason(isConfigured: true, home: nil), "Connect to your Mac to sign in.")
        XCTAssertEqual(SettingsGitHubSection.unavailableReason(isConfigured: true, home: try home(nil)),
                       "Update and reopen Cantrip on your Mac to sign in from here.")
        XCTAssertNil(SettingsGitHubSection.unavailableReason(isConfigured: true, home: try home(true)))
    }

    func testStatusCardNamesTheModelAndBackups() throws {
        let fallback = try JSONDecoder().decode(CantripUsageFallback.self, from: JSONSerialization.data(withJSONObject: [
            "backend": "Claude Code", "backends": ["Claude Code", "Codex"], "primary": "Copilot", "revision": "f1",
            "entries": [["backend": "Claude Code", "model": "deep", "effort": "", "label": "Claude Code · Deep · opus · xhigh"],
                        ["backend": "Codex", "model": "", "effort": "", "label": "Codex"]],
            "choices": [["id": "Claude Code", "label": "Claude Code"], ["id": "Codex", "label": "Codex"]],
            "primaryChoice": ["id": "Copilot", "label": "Copilot", "defaultModel": "claude-opus-5.5", "defaultModelID": "claude-opus-5.5"],
            "limited": [], "limitedModels": [],
        ] as [String: Any]))
        XCTAssertEqual(SettingsStatusCard.model(fallback), "Copilot · claude-opus-5.5")
        XCTAssertEqual(SettingsStatusCard.backups(fallback), "Claude Code · Deep, then Codex")
        let off = try JSONDecoder().decode(CantripUsageFallback.self, from: JSONSerialization.data(withJSONObject: [
            "backend": "", "backends": [], "primary": "Codex", "revision": "f2", "choices": [], "limited": [],
        ] as [String: Any]))
        XCTAssertEqual(SettingsStatusCard.model(off), "Codex")
        XCTAssertEqual(SettingsStatusCard.backups(off), "Off")
    }

    func testMacsRememberWhenTheyWereLastSeenWithoutANewKey() throws {
        let suite = "settings-map-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var tokens: [String: String] = [:]
        let store = ServerCredentialStore(read: { tokens[$0] }, write: { tokens[$0] = $1 }, remove: { tokens[$0] = nil })
        // A profile list saved by the previous version: no lastConnectedAt.
        let id = UUID()
        let saved = #"{"servers":[{"id":"\#(id.uuidString)","name":"Studio","url":"https://studio.example.ts.net","tailscaleOnly":false,"usesLegacyHistory":false}],"selectedID":"\#(id.uuidString)"}"#
        defaults.set(Data(saved.utf8), forKey: "cantrip.saved-servers.v1")
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: store)
        XCTAssertNil(profiles.loadIssue)
        XCTAssertEqual(profiles.servers.map(\.name), ["Studio"])
        XCTAssertNil(profiles.servers.first?.lastConnectedAt)
        let keys = Set(defaults.dictionaryRepresentation().keys)

        let seen = Date(timeIntervalSince1970: 1_800_000_000)
        profiles.markConnected(id, at: seen)
        XCTAssertEqual(profiles.servers.first?.lastConnectedAt, seen)
        profiles.markConnected(id, at: seen.addingTimeInterval(20))
        XCTAssertEqual(profiles.servers.first?.lastConnectedAt, seen, "saved at most once a minute")
        XCTAssertEqual(Set(defaults.dictionaryRepresentation().keys), keys, "last seen lives in the saved profile")
        let reloaded = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: store)
        XCTAssertEqual(reloaded.servers.first?.lastConnectedAt, seen)
        XCTAssertEqual(reloaded.selectedID, id)

        XCTAssertEqual(SettingsMacRow.Status.connected("Tailscale").text, "Connected · Tailscale")
        XCTAssertEqual(SettingsMacRow.Status.missingToken.text, "Pairing token missing on this device")
        XCTAssertTrue(SettingsMacRow.Status.lastSeen(seen).text.hasPrefix("Last seen "))
        XCTAssertEqual(SettingsMacRow.Status.neverConnected.text, "Not connected yet")
    }

    /// Settings saved by the previous version keep their values: every page reads the same keys.
    func testSettingsSavedByThePreviousVersionShowTheSameValues() throws {
        let defaults = UserDefaults.standard
        let previous: [String: Any] = [
            "hermes.voiceEngine": "qwen", "hermes.voicePause": 3.5, "hermes.sttEngine": "apple",
            "hermes.showSteps": true, "hermes.qwenPreset": "vivian-plain", "hermes.qwenRate": 1.3,
            "hermes.qwenModelQuality": "high", "cantrip.mascot.name": "Mochi", "hermes.paused": true,
        ]
        let before = previous.keys.map { ($0, defaults.object(forKey: $0)) }
        addTeardownBlock {
            for (key, value) in before {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
        for (key, value) in previous { defaults.set(value, forKey: key) }

        func stored<T>(_ view: Any, _ name: String, as _: T.Type) -> T? {
            Mirror(reflecting: view).children.first { $0.label == name }
                .flatMap { $0.value as? AppStorage<T> }?.wrappedValue
        }
        let env = HermesEnv()
        let remote = CantripRemoteModel(urlSession: client())
        let voicePage = SettingsVoicePage(env: env, remote: remote, voice: VoiceController())
        XCTAssertEqual(stored(voicePage, "_voiceEngine", as: String.self), "qwen")
        XCTAssertEqual(stored(voicePage, "_voicePause", as: Double.self), 3.5)
        XCTAssertEqual(stored(voicePage, "_sttEngine", as: String.self), "apple")
        let general = SettingsGeneralPage(env: env, remote: remote)
        XCTAssertEqual(stored(general, "_showSteps", as: Bool.self), true)
        XCTAssertEqual(stored(general, "_mascotName", as: String.self), "Mochi")
        let qwen = QwenVoiceSettingsView()
        XCTAssertEqual(stored(qwen, "_presetId", as: String.self), "vivian-plain")
        XCTAssertEqual(stored(qwen, "_rate", as: Double.self), 1.3)
        XCTAssertEqual(stored(qwen, "_modelQuality", as: String.self), "high")
        XCTAssertEqual(stored(SettingsPauseRow(), "_paused", as: Bool.self), true,
                       "Pause Agent in Settings reads the same key the chat's paused bar does")

        // Every one of the 7 projected pages draws at both 320pt and 382pt (folded Duo) and up to
        // Accessibility 3 Dynamic Type without scrolling sideways.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var fallback: CantripUsageFallback? = nil
        let pages: [(String, AnyView)] = [
            ("General", AnyView(general)),
            ("Models", AnyView(SettingsModelsPage(env: env, remote: remote, macSettings: CantripSettingsStore(),
                                                 fallback: Binding(get: { fallback }, set: { fallback = $0 })))),
            ("Workspace & Memory", AnyView(SettingsWorkspaceMemoryPage(remote: remote))),
            ("Tools & Integrations", AnyView(SettingsToolsPage(remote: remote))),
            ("Voice & Alerts", AnyView(voicePage)),
            ("Devices", AnyView(SettingsDevicesPage(env: env, remote: remote))),
            ("Privacy & Safety", AnyView(SettingsPrivacySafetyPage(remote: remote))),
        ]
        for (name, page) in pages {
            for width: CGFloat in [320, 382] {
                for size: DynamicTypeSize in [.large, .accessibility3] {
                    let controller = UIHostingController(rootView: NavigationStack { page }.environment(\.dynamicTypeSize, size))
                    let window = UIWindow(windowScene: scene)
                    window.frame = CGRect(x: 0, y: 0, width: width, height: 700)
                    window.rootViewController = controller
                    window.makeKeyAndVisible()
                    defer { window.isHidden = true }
                    controller.view.layoutIfNeeded()
                    func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
                    for scroll in descendants(controller.view).compactMap({ $0 as? UIScrollView }) where scroll.bounds.width > 0 {
                        XCTAssertLessThanOrEqual(scroll.contentSize.width, scroll.bounds.width + 1, "\(name) scrolls sideways at \(width)pt / \(size)")
                    }
                }
            }
        }
    }
}

@MainActor
final class CantripDuoBottomFillTests: XCTestCase {
    func testUnfoldedDuoShellFillsBottomEdgeAndPropagatesHomeIndicatorInset() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suite = "duo-bottom-fill-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        )
        let remote = CantripRemoteModel(servers: profiles)

        struct FooterAndComposerProbe: View {
            @ObservedObject var remote: CantripRemoteModel
            @Environment(\.cantripDuoBottomSafeInset) private var inset
            let onReport: (CGFloat, CGFloat) -> Void
            var body: some View {
                VStack(spacing: 0) {
                    Spacer()
                    HStack(spacing: 8) {
                        Text("Message Pip…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
                    .padding(.horizontal, 20)
                    .padding(.top, 6)
                    .padding(.bottom, max(10, inset))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(CantripHomeTheme.canvasBackground)
                .toolbar(.hidden, for: .navigationBar)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onChange(of: proxy.frame(in: .global).maxY, initial: true) { _, y in
                                onReport(inset, y)
                            }
                            .onChange(of: inset, initial: true) { _, v in
                                onReport(v, proxy.frame(in: .global).maxY)
                            }
                    }
                )
            }
        }

        func measurePose(height: CGFloat, bottomInset: CGFloat, keyboardRaised: Bool, saveShotPath: String?) -> (inset: CGFloat, sidebarMaxY: CGFloat, chatMaxY: CGFloat) {
            var observedInset: CGFloat = -1
            var sidebarMaxY: CGFloat = 0
            var chatMaxY: CGFloat = 0

            let nav = ChatNavigationView(
                isTabListPresented: .constant(false),
                hasTabs: true,
                canSelectTabs: true,
                allowsSidebar: false,
                showsPersistentSidebar: true,
                usesDuoTopBar: true,
                showsDuoTopBar: true,
                sidebar: { _, _ in EmptyView() },
                content: {
                    FooterAndComposerProbe(remote: remote) { inset, maxY in
                        observedInset = inset
                        chatMaxY = maxY
                    }
                },
                persistentSidebar: {
                    VStack(spacing: 0) {
                        Spacer()
                        CantripServerSelectorFooter(
                            remote: remote,
                            isLocalActive: false,
                            onSelectLocal: {},
                            onManageHosts: {}
                        )
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(CantripHomeTheme.sidebarBackground, ignoresSafeAreaEdges: .all)
                    .background(
                        GeometryReader { proxy in
                            Color.clear
                                .onAppear { sidebarMaxY = proxy.frame(in: .global).maxY }
                                .onChange(of: proxy.frame(in: .global).maxY, initial: true) { _, y in sidebarMaxY = y }
                        }
                    )
                },
                persistentRail: { EmptyView() },
                duoTopBar: { _ in
                    HStack {
                        Text(keyboardRaised ? "Cantrip · Unfolded Duo (Keyboard Raised)" : "Cantrip · Unfolded Duo (Keyboard Hidden)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                },
                inspector: { EmptyView() },
                duoSpaceOverlay: { _ in EmptyView() }
            )
            .preferredColorScheme(.dark)

            let controller = UIHostingController(rootView: nav)
            if keyboardRaised {
                // Simulate software keyboard cropping the viewport above the home indicator (`safe.bottom == 0`).
                controller.safeAreaRegions = []
            } else {
                // Preserve real hardware container safe-area insets (home indicator clearance > 0).
                controller.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: bottomInset, right: 0)
            }
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = .dark
            window.frame = CGRect(x: 0, y: 0, width: 951, height: height)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))

            if let saveShotPath {
                let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
                let image = renderer.image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                    if !keyboardRaised {
                        let pillW: CGFloat = 134, pillH: CGFloat = 5
                        let pill = CGRect(x: (window.bounds.width - pillW) / 2, y: window.bounds.height - 8 - pillH, width: pillW, height: pillH)
                        UIColor.white.withAlphaComponent(0.55).setFill()
                        UIBezierPath(roundedRect: pill, cornerRadius: 2.5).fill()
                    }
                }
                try? image.pngData()?.write(to: URL(fileURLWithPath: saveShotPath))
            }
            return (observedInset, sidebarMaxY, chatMaxY)
        }

        let shotDir = ProcessInfo.processInfo.environment["CANTRIP_UI_QA_SHOT_DIR"]
        // 1. Keyboard hidden (unfolded Duo landscape 951x669, hardware home indicator inset active)
        let hidden = measurePose(height: 669, bottomInset: 0, keyboardRaised: false, saveShotPath: shotDir.map { "\($0)/duo-unfolded-kb-hidden.png" })
        XCTAssertEqual(hidden.sidebarMaxY, 669, accuracy: 2, "Sidebar must extend cleanly to the bottom edge (zero dead strip)")
        XCTAssertEqual(hidden.chatMaxY, 669, accuracy: 2, "Chat canvas must extend cleanly to the bottom edge (zero dead strip)")
        XCTAssertEqual(hidden.inset, 14, accuracy: 1, "Home indicator clearance must be clamped tightly to 14pt so footer & composer sit near the bottom without a huge gap")

        // 2. Keyboard raised (viewport shrinks above keyboard, bottomInset drops to 0)
        let raised = measurePose(height: 390, bottomInset: 0, keyboardRaised: true, saveShotPath: shotDir.map { "\($0)/duo-unfolded-kb-raised.png" })
        XCTAssertEqual(raised.sidebarMaxY, 390, accuracy: 2, "Sidebar must fill cleanly without extra dead padding")
        XCTAssertEqual(raised.chatMaxY, 390, accuracy: 2, "Chat composer container must sit flush above software keyboard")
        XCTAssertEqual(raised.inset, 0, accuracy: 1, "Bottom hardware inset must drop to 0 when keyboard is shown")
    }

    func testDuoCompactBottomInsetClampsOversizedHardwareInsetsAndDropsWhenKeyboardShown() {
        typealias Nav = ChatNavigationView<EmptyView, EmptyView, EmptyView, EmptyView, EmptyView, EmptyView, EmptyView>
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 34, keyboardInset: 0), 14)
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 82, keyboardInset: 0), 14)
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 10, keyboardInset: 0), 10)
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 0, keyboardInset: 0), 0)
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 34, keyboardInset: 265), 0)
        XCTAssertEqual(Nav.duoCompactBottomInset(hardwareBottomSafeInset: 82, keyboardInset: 280), 0)
    }
}
