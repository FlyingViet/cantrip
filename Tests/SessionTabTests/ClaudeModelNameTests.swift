import AppKit
import Foundation
import SwiftUI

extension SessionTabTests {
    /// The `models` of an `initialize` reply from Claude Code 2.1.353 (2026-12-19), cut to the
    /// keys the catalog reads plus `description`, which it leaves out.
    static let recordedClaudeInitializeModels = #"""
    [{"value":"default","resolvedModel":"claude-opus-5-5","displayName":"Default (recommended)","description":"Opus 5.5 · For complex work and everyday tasks","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"opus","resolvedModel":"claude-opus-5-5","displayName":"Opus 5.5","description":"For complex work and everyday tasks","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-fable-5-2","resolvedModel":"claude-fable-5-2","displayName":"Fable 5.2","description":"For your toughest challenges","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"sonnet","resolvedModel":"claude-sonnet-5-5","displayName":"Sonnet 5.5","description":"Most efficient for simpler tasks","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"haiku","resolvedModel":"claude-haiku-5-5","displayName":"Haiku 5.5","description":"Fastest for quick answers","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-fable-5-1","resolvedModel":"claude-fable-5-1","displayName":"Fable 5.1","description":"For your toughest challenges","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-haiku-4-5-20251001","resolvedModel":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5","description":"Fastest for quick answers","overflow":true},
     {"value":"claude-sonnet-5","resolvedModel":"claude-sonnet-5","displayName":"Sonnet 5","description":"Most efficient for simpler tasks","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-opus-5","resolvedModel":"claude-opus-5","displayName":"Opus 5","description":"For complex work and everyday tasks","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-fable-5","resolvedModel":"claude-fable-5","displayName":"Fable 5","description":"For your toughest challenges","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-opus-4-8","resolvedModel":"claude-opus-4-8","displayName":"Opus 4.8","description":"For complex work and everyday tasks","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-opus-4-7","resolvedModel":"claude-opus-4-7","displayName":"Opus 4.7","description":"For complex work and everyday tasks","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"]},
     {"value":"claude-opus-4-6","resolvedModel":"claude-opus-4-6","displayName":"Opus 4.6","description":"For complex work and everyday tasks","overflow":true,"supportsEffort":true,"supportedEffortLevels":["low","medium","high","max"]}]
    """#

    /// Claude Code's pickers name each model from the CLI's catalog ("opus — Opus 5.5"), on the Mac
    /// and in what clients are sent, while the IDs that are saved and sent stay as they were.
    @MainActor
    static func testClaudeModelNames() async throws {
        let recorded = try JSONSerialization.jsonObject(with: Data(recordedClaudeInitializeModels.utf8)) as! [[String: Any]]
        let catalog = ClaudeModelFetcher.catalog(recorded)

        // 1. The catalog keeps the CLI's names; IDs, order and efforts are what they were.
        let ids = ["default", "opus", "claude-fable-5-2", "sonnet", "haiku", "claude-fable-5-1", "claude-haiku-4-5-20251001",
                   "claude-sonnet-5", "claude-opus-5", "claude-fable-5", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6"]
        precondition(catalog.map(\.id) == ids, "\(catalog.map(\.id))")
        let names = catalog.map { $0.displayName ?? "-" }
        precondition(names == ["Default (recommended)", "Opus 5.5", "Fable 5.2", "Sonnet 5.5", "Haiku 5.5", "Fable 5.1", "Haiku 4.5",
                               "Sonnet 5", "Opus 5", "Fable 5", "Opus 4.8", "Opus 4.7", "Opus 4.6"], "\(names)")
        precondition(catalog[0].resolvedModel == "claude-opus-5-5" && catalog[1].reasoningEfforts == ["low", "medium", "high", "xhigh", "max"]
                     && catalog[6].reasoningEfforts == [] && catalog[12].reasoningEfforts == ["low", "medium", "high", "max"])
        print("catalog keeps displayName: " + catalog.map { "\($0.id)=\($0.displayName ?? "-")" }.joined(separator: ", "))
        // The cached catalog keeps them across launches, and one saved before names still loads.
        let cached = try JSONDecoder().decode([CopilotModelInfo].self, from: JSONEncoder().encode(catalog))
        let legacy = try JSONDecoder().decode([CopilotModelInfo].self, from: Data(#"[{"id":"opus","reasoningEfforts":["low"],"contextTiers":[]}]"#.utf8))
        precondition(cached == catalog && legacy[0].displayName == nil && ClaudeModelNames.label("opus", in: legacy) == "opus")
        // Such a catalog counts as stale at launch, so its names arrive with the next use rather than hours later.
        precondition(ClaudeModelNames.lacksNames(legacy) && !ClaudeModelNames.lacksNames(catalog) && !ClaudeModelNames.lacksNames([]))

        // 2. Aliases the CLI doesn't list are named from the catalog, not from a table of versions.
        func name(_ id: String) -> String? { ClaudeModelNames.name(id, in: catalog) }
        func label(_ id: String) -> String { ClaudeModelNames.label(id, in: catalog) }
        precondition(name("fable") == "Fable 5.2", "the newest Fable listed: \(String(describing: name("fable")))")
        precondition(name("sonnet[1m]") == "Sonnet 5.5 · 1M context", "\(String(describing: name("sonnet[1m]")))")
        precondition(name("opusplan") == "Opus 5.5 plans, Sonnet 5.5 edits", "\(String(describing: name("opusplan")))")
        precondition(name("default") == "Opus 5.5", "the model the default runs now: \(String(describing: name("default")))")
        let expected = ["opus": "opus — Opus 5.5", "claude-fable-5-2": "claude-fable-5-2 — Fable 5.2", "fable": "fable — Fable 5.2",
                        "sonnet[1m]": "sonnet[1m] — Sonnet 5.5 · 1M context", "opusplan": "opusplan — Opus 5.5 plans, Sonnet 5.5 edits",
                        "default": "default — Opus 5.5", "claude-haiku-4-5-20251001": "claude-haiku-4-5-20251001 — Haiku 4.5",
                        "claude-example-9": "claude-example-9"]
        for (id, text) in expected { precondition(label(id) == text, "\(id): \(label(id))") }
        for id in AppSettings.claudeModelAliases { print("alias \(id) -> \(label(id))") }
        // A later catalog labels itself: the newest is by version number (5.10 after 5.9), and
        // aliases follow whatever `opus` and `sonnet` are named then.
        let later = ClaudeModelFetcher.catalog([
            ["value": "opus", "displayName": "Opus 7"], ["value": "sonnet", "displayName": "Sonnet 6.1"],
            ["value": "claude-fable-5-9", "displayName": "Fable 5.9"], ["value": "claude-fable-5-10", "displayName": "Fable 5.10"],
            ["value": "claude-fable-4", "displayName": "Fable 4"], ["value": "unnamed-model"],
        ])
        precondition(ClaudeModelNames.label("fable", in: later) == "fable — Fable 5.10"
                     && ClaudeModelNames.label("opusplan", in: later) == "opusplan — Opus 7 plans, Sonnet 6.1 edits"
                     && ClaudeModelNames.label("sonnet[1m]", in: later) == "sonnet[1m] — Sonnet 6.1 · 1M context"
                     && ClaudeModelNames.label("unnamed-model", in: later) == "unnamed-model")
        // Without a name to go on, the raw ID is all a picker shows, as before.
        precondition(ClaudeModelNames.label("opus", in: []) == "opus" && ClaudeModelNames.label("fable", in: []) == "fable"
                     && ClaudeModelNames.label("opusplan", in: []) == "opusplan"
                     && ClaudeModelNames.label("sonnet[1m]", in: []) == "sonnet[1m] · 1M context"
                     && ClaudeModelNames.label("haiku", in: later) == "haiku")
        print("later catalog: \(ClaudeModelNames.label("fable", in: later)); no catalog: \(ClaudeModelNames.label("fable", in: [])), \(ClaudeModelNames.label("sonnet[1m]", in: []))")

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.claudeModelCatalog, settings.claudeCatalogUpdatedAt, settings.claudeModel,
                     settings.claudeEffort, settings.limitFallbackBackends)
        defer {
            (settings.backend, settings.claudeModelCatalog, settings.claudeCatalogUpdatedAt, settings.claudeModel,
             settings.claudeEffort, settings.limitFallbackBackends) = saved
        }
        settings.backend = .claudeCode
        settings.limitFallbackBackends = []
        settings.claudeModelCatalog = catalog
        settings.claudeCatalogUpdatedAt = Date()   // fresh, so nothing starts the real CLI
        (settings.claudeModel, settings.claudeEffort) = ("opus", "")

        // 3. The Mac's Settings picker (and the same field every client's Settings shows): the
        // values are the IDs, "opus" is still the one picked, and only the labels changed.
        precondition(settings.claudeModelOptions == AppSettings.claudeModelAliases + ids.filter { !["default", "opus", "sonnet", "haiku"].contains($0) },
                     "\(settings.claudeModelOptions)")
        var field: [String: Any] = [:]
        for page in SettingsManifest.manifest(local: false)["pages"] as? [[String: Any]] ?? [] {
            for section in page["sections"] as? [[String: Any]] ?? [] {
                for item in section["fields"] as? [[String: Any]] ?? [] where item["key"] as? String == "claudeModel" { field = item }
            }
        }
        let choices = (field["choices"] as? [[String: Any]] ?? []).map { ($0["value"] as? String ?? "?", $0["label"] as? String ?? "?") }
        precondition(field["value"] as? String == "opus", "the saved pick is untouched: \(String(describing: field["value"]))")
        precondition(choices.map(\.0) == [""] + settings.claudeModelOptions, "\(choices.map(\.0))")
        precondition(choices.first { $0.0 == "opus" }?.1 == "opus — Opus 5.5" && choices.first { $0.0 == "claude-fable-5-2" }?.1 == "claude-fable-5-2 — Fable 5.2"
                     && choices.first { $0.0 == "fable" }?.1 == "fable — Fable 5.2" && choices[0].1 == "Default (account setting)", "\(choices)")
        print("settings picker (selected value \"\(field["value"] as? String ?? "")\"): " + choices.map { "[\($0.0)] \($0.1)" }.joined(separator: " | "))

        try await snapshotClaudeModelPicker()
        let snapshotDirectory = ProcessInfo.processInfo.environment["CANTRIP_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0) }
        // What clients are sent, for their own fixtures: the Settings field and (below) a tab's model settings.
        if let snapshotDirectory {
            try JSONSerialization.data(withJSONObject: field, options: [.sortedKeys])
                .write(to: snapshotDirectory.appendingPathComponent("claude-model-settings-field.json"))
        }

        // 4. The per-tab catalog clients get: every ID as it was, each with its name to show.
        let chat = ChatSession(copilotBackend: TabBackendFixture(), backendOverrides: [.claudeCode: TabBackendFixture()])
        defer { chat.cancel() }
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chat.modelSettingsSnapshot(on: .claudeCode))) as! [String: Any]
        if let snapshotDirectory {
            try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys])
                .write(to: snapshotDirectory.appendingPathComponent("claude-tab-model-settings.json"))
        }
        let models = wire["models"] as! [[String: Any]]
        let tierIDs = ModelTier.allCases.map(\.rawValue)
        precondition(models.map { $0["id"] as! String } == tierIDs + ids, "wire IDs: \(models.map { $0["id"] as! String })")
        let shown = Dictionary(uniqueKeysWithValues: models.map { ($0["id"] as! String, $0["displayName"] as? String) })
        precondition(shown["opus"] == "opus — Opus 5.5" && shown["claude-fable-5-2"] == "claude-fable-5-2 — Fable 5.2"
                     && shown["default"] == "default — Opus 5.5" && shown["deep"] == .some(nil), "\(shown)")
        precondition((wire["defaults"] as? [String: Any])?["model"] as? String == "opus"
                     && (wire["selection"] as? [String: Any])?["model"] as? String == "opus"
                     && wire["fileDefaultModel"] as? String == "default", "the selection is the ID")
        let tiers = wire["tiers"] as? [[String: Any]] ?? []
        precondition(tiers.count == 3 && tiers.allSatisfy { ($0["modelLabel"] as? String)?.contains(" — ") == true
                         && ids.contains($0["model"] as? String ?? "") }, "tiers name their model too: \(tiers)")
        // The catalog itself (what a pick is checked against and `--model` gets) has the plain names.
        precondition(settings.tabModelCatalog(for: .claudeCode).models == catalog)
        try chat.updateModelSettings(SessionModelSelection(model: "claude-fable-5-2", effort: "max", contextTier: ""),
                                     revision: chat.modelSettingsRevision, backend: .backend(.claudeCode))
        precondition(SessionTabMetadata.load(id: chat.id).claudeModelSettings?.model == "claude-fable-5-2", "a pick saves the ID")
        print("wire models: " + String(data: try JSONSerialization.data(
            withJSONObject: models.map { ["id": $0["id"], "displayName": $0["displayName"] ?? NSNull()] }, options: [.sortedKeys]), encoding: .utf8)!)
        print("wire tiers: " + tiers.map { "\($0["id"] as! String) -> \($0["model"] as! String) / \($0["modelLabel"] as! String)" }.joined(separator: "; "))

        // 5. The other pickers clients draw from the Mac's lists: tier map and usage-limit backups.
        let tierModels = ModelTierRemote.snapshot(settings: settings).backends.first { $0.id == BackendKind.claudeCode.rawValue }?.models ?? []
        precondition(tierModels.first { $0.id == "opus" }?.label == "opus — Opus 5.5", "\(tierModels.map(\.label))")
        // Run notes and records keep the bare ID.
        precondition(settings.fallbackModelLabel(.claudeCode, "opus") == "opus"
                     && settings.fallbackRun(for: FallbackEntry(backend: BackendKind.claudeCode.rawValue, model: "sonnet", effort: "high")).label
                         == "Claude Code · sonnet · high")

        // 6. Home's task protocol lists each ID with its name, and still takes the ID.
        let protocolModels = CantripHomeTaskModels.protocolModels(settings)
        precondition(protocolModels.hasPrefix("tiers fast, standard, deep; models default (Opus 5.5), opus (Opus 5.5), claude-fable-5-2 (Fable 5.2), ")
                     && CantripHomeTaskModels.offered(settings) == ids, protocolModels)
        let task = try CantripHomeTaskModels.validated(model: "claude-fable-5-2", effort: nil, saved: (nil, nil), settings: settings)
        precondition(task.model == "claude-fable-5-2")
        do {
            _ = try CantripHomeTaskModels.validated(model: "Fable 5.2", effort: nil, saved: (nil, nil), settings: settings)
            preconditionFailure("a name is not a model ID")
        } catch is CantripHomeError {}
        print("home protocol: \(protocolModels)")
        print("claude model names: ok")
    }

    /// With `CANTRIP_SNAPSHOT_DIR`, PNGs of the Mac's Settings model picker as it is (closed, on the
    /// current pick) and with every choice laid out (the same picker as a radio group).
    @MainActor
    private static func snapshotClaudeModelPicker() async throws {
        guard let directory = ProcessInfo.processInfo.environment["CANTRIP_SNAPSHOT_DIR"] else { return }
        _ = NSApplication.shared
        for (name, open) in [("closed", false), ("choices", true)] {
            let picker = SettingsView().claudeModelPicker
            let content = Group { if open { picker.pickerStyle(.radioGroup) } else { picker } }
                .frame(width: 460, alignment: .leading).padding(16)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: content)
            let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 492, height: 480),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            window.orderFrontRegardless()
            for _ in 0..<20 { try await Task.sleep(for: .milliseconds(50)) }
            host.layoutSubtreeIfNeeded()
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(200))
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            let file = URL(fileURLWithPath: directory).appendingPathComponent("claude-model-picker-mac-\(name).png")
            try rep.representation(using: .png, properties: [:])?.write(to: file)
            print("snapshot: \(file.path)")
            window.close()
        }
    }
}
