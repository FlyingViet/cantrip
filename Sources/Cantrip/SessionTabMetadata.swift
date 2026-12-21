import Foundation

enum SessionTabError: LocalizedError {
    case nameTooLong
    case locked
    case unavailable

    var errorDescription: String? {
        switch self {
        case .nameTooLong: return "Tab names must be 80 characters or fewer."
        case .locked: return "Unlock this tab before closing it or clearing its conversation."
        case .unavailable: return "A tab is no longer open. Refresh the tabs and try again."
        }
    }
}

struct SessionTabMetadata: Equatable {
    private(set) var customTitle: String?
    var isLocked = false
    /// Copilot's per-tab model settings.
    var modelSettings: SessionModelSelection?
    /// Claude Code's, kept apart: the two backends' model IDs differ.
    var claudeModelSettings: SessionModelSelection?
    /// Antigravity's (`agy models` slugs such as `claude-opus-5-5-medium`), kept apart likewise.
    var antigravityModelSettings: SessionModelSelection?
    /// Codex's (`model/list` IDs such as `gpt-6-luna`), kept apart likewise.
    var codexModelSettings: SessionModelSelection?
    /// Generic ACP agent profile selection (`model` holds the chosen `ACPAgentProfile.id`).
    var acpModelSettings: SessionModelSelection?
    /// The sidebar section this tab is filed under; nil (or a deleted section) shows it under Tabs.
    var sectionID: UUID?
    /// The backend this tab runs on; nil follows the Mac's (Settings › Backend).
    var backend: BackendKind?
    /// Its finished child tabs merge into its checkout only while it's idle (the behavior before
    /// 2026-11-30), for projects whose merges must wait for a safe point. Off: a clean merge that
    /// touches none of its uncommitted files lands right away, even mid-turn.
    var mergeChildTabsWhenIdle = false
    /// Per-tab OS-level Seatbelt sandbox override; nil inherits the matching project default (or off).
    var sandboxMode: WorkspaceSandboxMode?
    /// Per-tab opt-in override for running `.cantrip/gate.json` post-turn verification on main coding tabs.
    /// `nil` inherits `.cantrip/gate.json` `runOnMainTab` (default false).
    var postTurnGateEnabled: Bool?
    /// Per-tab opt-in override for bounded auto-fix (clamped `<= 2`) when the main-tab post-turn gate fails.
    /// `nil` inherits `.cantrip/gate.json` `autoFixOnFailure`.
    var postTurnGateAutoFix: Bool?

    mutating func rename(_ name: String) throws {
        let normalized = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard normalized.count <= 80 else { throw SessionTabError.nameTooLong }
        customTitle = normalized.isEmpty ? nil : normalized
    }

    func requireUnlocked() throws {
        guard !isLocked else { throw SessionTabError.locked }
    }

    static func load(id: UUID, defaults: UserDefaults = .standard) -> Self {
        let value = defaults.dictionary(forKey: key(id)) ?? [:]
        var result = Self(customTitle: value["customTitle"] as? String,
                          isLocked: value["isLocked"] as? Bool ?? false,
                          sectionID: (value["sectionID"] as? String).flatMap(UUID.init(uuidString:)))
        func selection(_ key: String) -> SessionModelSelection? {
            guard let selection = value[key] as? [String: String],
                  let model = selection["model"], let effort = selection["effort"],
                  let contextTier = selection["contextTier"] else { return nil }
            return SessionModelSelection(model: model, effort: effort, contextTier: contextTier,
                                         inherited: selection["inherited"] == "1" ? true : nil)
        }
        result.modelSettings = selection("modelSettings")
        result.claudeModelSettings = selection("claudeModelSettings")
        result.antigravityModelSettings = selection("antigravityModelSettings")
        result.codexModelSettings = selection("codexModelSettings")
        result.acpModelSettings = selection("acpModelSettings")
        result.backend = (value["backend"] as? String).flatMap(BackendKind.init(rawValue:))
            .flatMap { AppSettings.tabBackends.contains($0) ? $0 : nil }
        result.mergeChildTabsWhenIdle = value["mergeChildTabsWhenIdle"] as? Bool ?? false
        result.sandboxMode = (value["sandboxMode"] as? String).flatMap(WorkspaceSandboxMode.init(rawValue:))
        result.postTurnGateEnabled = value["postTurnGateEnabled"] as? Bool
        result.postTurnGateAutoFix = value["postTurnGateAutoFix"] as? Bool
        return result
    }

    func modelSettings(for backend: BackendKind) -> SessionModelSelection? {
        switch backend {
        case .claudeCode: return claudeModelSettings
        case .antigravity: return antigravityModelSettings
        case .codex: return codexModelSettings
        case .acp: return acpModelSettings
        default: return modelSettings
        }
    }

    mutating func setModelSettings(_ selection: SessionModelSelection?, for backend: BackendKind) {
        switch backend {
        case .claudeCode: claudeModelSettings = selection
        case .antigravity: antigravityModelSettings = selection
        case .codex: codexModelSettings = selection
        case .acp: acpModelSettings = selection
        default: modelSettings = selection
        }
    }

    func save(id: UUID, defaults: UserDefaults = .standard) {
        var value: [String: Any] = ["isLocked": isLocked]
        if let customTitle { value["customTitle"] = customTitle }
        if let sectionID { value["sectionID"] = sectionID.uuidString }
        if let backend { value["backend"] = backend.rawValue }
        if mergeChildTabsWhenIdle { value["mergeChildTabsWhenIdle"] = true }
        if let sandboxMode { value["sandboxMode"] = sandboxMode.rawValue }
        if let postTurnGateEnabled { value["postTurnGateEnabled"] = postTurnGateEnabled }
        if let postTurnGateAutoFix { value["postTurnGateAutoFix"] = postTurnGateAutoFix }
        for (key, selection) in [("modelSettings", modelSettings), ("claudeModelSettings", claudeModelSettings),
                                 ("antigravityModelSettings", antigravityModelSettings),
                                 ("codexModelSettings", codexModelSettings),
                                 ("acpModelSettings", acpModelSettings)] {
            guard let selection else { continue }
            var stored = ["model": selection.model, "effort": selection.effort, "contextTier": selection.contextTier]
            if selection.inherited == true { stored["inherited"] = "1" }
            value[key] = stored
        }
        defaults.set(value, forKey: Self.key(id))
    }

    static func remove(id: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(id))
    }

    private static func key(_ id: UUID) -> String { "sessionTab-\(id.uuidString)" }
}
