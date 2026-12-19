import Foundation

/// Commits and pull requests made by a backend Cantrip runs carry no attribution with an email
/// address: Cantrip's public-repo privacy scan rejects any address but `*noreply.github.com` and
/// `@example.com`, so a `Co-Authored-By: Claude … <noreply address>` trailer blocked child-tab merges.
/// Each backend turns its own attribution off where it can; `Scripts/git-hooks/commit-msg` (installed
/// by `GitCommitHooks`) rejects what's left when the commit is made.
enum CommitAttribution {
    /// Claude Code settings that hide its commit and PR attribution: `attribution.commit`/`.pr`
    /// ("Empty string hides attribution", CLI 2.1.x) and the older `includeCoAuthoredBy`.
    static let claudeSettings: [String: Any] = [
        "attribution": ["commit": "", "pr": ""],
        "includeCoAuthoredBy": false,
    ]

    /// One `--settings` JSON for a Claude Code launch: the attribution settings plus `extra`
    /// (a folder's `claudeMdExcludes`), so nothing depends on how repeated `--settings` merge.
    static func claudeSettingsJSON(adding extra: [String: Any] = [:]) -> String {
        let merged = claudeSettings.merging(extra) { _, added in added }
        let data = (try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
