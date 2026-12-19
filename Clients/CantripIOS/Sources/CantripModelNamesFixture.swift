#if DEBUG && os(iOS)
import SwiftUI

/// Debug-only screens for checking Claude Code's model names on a leased simulator through
/// `Scripts/cantrip-verify` (`ios-claude-model-names`, `ios-claude-tab-model-names`). They draw the
/// app's own views from what a Mac sends for Claude Code 2.1.353's catalog; nothing is paired or saved.
/// `-CantripUITestModelNames settings` lays out the Settings model picker's choices (in the app it
/// is a menu); `-CantripUITestModelNames tab` is a tab's model list.
struct CantripModelNamesFixtureScreen: View {
    let screen: String
    @StateObject private var store = CantripSettingsStore()

    var body: some View {
        NavigationStack {
            if screen == "tab" {
                CantripModelPickerList(settings: Self.tabSettings, tiers: nil, current: Self.tabSettings?.selection.model) { _ in }
            } else if let field = Self.settingsField {
                Form {
                    Section("Claude Code") { SettingsManifestFieldRow(store: store, field: field) }
                }
                .pickerStyle(.inline)
                .navigationTitle("Models")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .allowsHitTesting(false)
    }

    static let settingsField = try? JSONDecoder().decode(CantripSettingsManifest.Field.self, from: Data(settingsFieldJSON.utf8))
    static let tabSettings = try? JSONDecoder().decode(CantripModelSettings.self, from: Data(tabSettingsJSON.utf8))

    /// The `claudeModel` field of the Mac's settings manifest.
    static let settingsFieldJSON = #"""
    {"choices":[
     {"label":"Default (account setting)","value":""},
     {"label":"sonnet — Sonnet 5.5","value":"sonnet"},
     {"label":"opus — Opus 5.5","value":"opus"},
     {"label":"haiku — Haiku 5.5","value":"haiku"},
     {"label":"fable — Fable 5.2","value":"fable"},
     {"label":"opusplan — Opus 5.5 plans, Sonnet 5.5 edits","value":"opusplan"},
     {"label":"sonnet[1m] — Sonnet 5.5 · 1M context","value":"sonnet[1m]"},
     {"label":"claude-fable-5-2 — Fable 5.2","value":"claude-fable-5-2"},
     {"label":"claude-fable-5-1 — Fable 5.1","value":"claude-fable-5-1"},
     {"label":"claude-haiku-4-5-20251001 — Haiku 4.5","value":"claude-haiku-4-5-20251001"},
     {"label":"claude-sonnet-5 — Sonnet 5","value":"claude-sonnet-5"},
     {"label":"claude-opus-5 — Opus 5","value":"claude-opus-5"},
     {"label":"claude-fable-5 — Fable 5","value":"claude-fable-5"},
     {"label":"claude-opus-4-8 — Opus 4.8","value":"claude-opus-4-8"},
     {"label":"claude-opus-4-7 — Opus 4.7","value":"claude-opus-4-7"},
     {"label":"claude-opus-4-6 — Opus 4.6","value":"claude-opus-4-6"}],
     "key":"claudeModel",
     "label":"Model",
     "type":"choice",
     "value":"opus"}
    """#

    /// `GET .../model-settings?backend=Claude%20Code` for a tab that follows the Mac's model.
    static let tabSettingsJSON = #"""
    {"backend":"Claude Code",
     "defaults":{"contextTier":"","effort":"","model":"opus"},
     "fileDefaultModel":"default",
     "isRefreshing":false,
     "models":[
     {"contextTiers":[],"id":"fast","reasoningEfforts":["low","medium","high","xhigh","max"]},
     {"contextTiers":[],"id":"standard","reasoningEfforts":["low","medium","high","xhigh","max"]},
     {"contextTiers":[],"id":"deep","reasoningEfforts":["low","medium","high","xhigh","max"]},
     {"contextTiers":[],"displayName":"default — Opus 5.5","id":"default","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-opus-5-5"},
     {"contextTiers":[],"displayName":"opus — Opus 5.5","id":"opus","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-opus-5-5"},
     {"contextTiers":[],"displayName":"claude-fable-5-2 — Fable 5.2","id":"claude-fable-5-2","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-fable-5-2"},
     {"contextTiers":[],"displayName":"sonnet — Sonnet 5.5","id":"sonnet","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-sonnet-5-5"},
     {"contextTiers":[],"displayName":"haiku — Haiku 5.5","id":"haiku","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-haiku-5-5"},
     {"contextTiers":[],"displayName":"claude-fable-5-1 — Fable 5.1","id":"claude-fable-5-1","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-fable-5-1"},
     {"contextTiers":[],"displayName":"claude-haiku-4-5-20251001 — Haiku 4.5","id":"claude-haiku-4-5-20251001","reasoningEfforts":[],"resolvedModel":"claude-haiku-4-5-20251001"},
     {"contextTiers":[],"displayName":"claude-sonnet-5 — Sonnet 5","id":"claude-sonnet-5","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-sonnet-5"},
     {"contextTiers":[],"displayName":"claude-opus-5 — Opus 5","id":"claude-opus-5","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-opus-5"},
     {"contextTiers":[],"displayName":"claude-fable-5 — Fable 5","id":"claude-fable-5","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-fable-5"},
     {"contextTiers":[],"displayName":"claude-opus-4-8 — Opus 4.8","id":"claude-opus-4-8","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-opus-4-8"},
     {"contextTiers":[],"displayName":"claude-opus-4-7 — Opus 4.7","id":"claude-opus-4-7","reasoningEfforts":["low","medium","high","xhigh","max"],"resolvedModel":"claude-opus-4-7"},
     {"contextTiers":[],"displayName":"claude-opus-4-6 — Opus 4.6","id":"claude-opus-4-6","reasoningEfforts":["low","medium","high","max"],"resolvedModel":"claude-opus-4-6"}],
     "revision":"fixture",
     "selection":{"contextTier":"","effort":"","model":"opus"},
     "tiers":[
     {"effort":"low","id":"fast","label":"Fast","model":"haiku","modelLabel":"haiku — Haiku 5.5"},
     {"effort":"high","id":"standard","label":"Standard","model":"sonnet","modelLabel":"sonnet — Sonnet 5.5"},
     {"effort":"xhigh","id":"deep","label":"Deep","model":"opus","modelLabel":"opus — Opus 5.5"}],
     "usesDefaults":true}
    """#
}
#endif
