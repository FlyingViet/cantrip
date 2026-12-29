import Foundation

/// Where each setting's value belongs once there is more than one device (design section 19.3).
/// Every manifest key has exactly one scope; `ClusterSettingScopeXCTests` fails for a new key
/// without one. Nothing here changes a single device: scopes are added to the manifest only
/// when the Mac is in a cluster.
enum ClusterSettingScope: String, CaseIterable {
    /// One value for every member.
    case cluster
    /// Cluster, and it can make code run or widen what agents do: an owner device signs each change.
    case clusterSigned
    /// Each member has its own.
    case device
    /// Device, but a joining member starts from the founding device's value.
    case deviceSeeded
    /// Tied to private data or an OS grant. Never copied; other devices see only on or off.
    case pinned
    /// A credential. Only whether it's set is shown.
    case secret

    var isCluster: Bool { self == .cluster || self == .clusterSigned }

    static let table: [ClusterSettingScope: [String]] = [
        .cluster: [
            "adaptivePromptConstruction", "backend", "smartTierRoutingEnabled", "claudeModel", "claudeEffort", "copilotModel", "copilotEffort",
            "copilotContextTier", "copilotAllowSubagents", "copilotMCPApps", "codexModel", "codexEffort", "agyModel", "agyEffort",
            "agyAuxiliaryRouting", "localSystemPrompt", "backendAutoUpdate", "skillsAutoLink", "codeModeEnabled", "cantripHomeEnabled",
            "cantripHomeParallelRuns", "cantripHomeBackgroundNotifications", "childTabsAutoFork", "childTabsPerParentLimit",
            "openAIEndpointEnabled", "openAIEndpointPort", "openAIEndpointModel", "openAIEndpointEffort", "openAIEndpointContextTier",
            "watchInternetRouteEnabled", "childTabsOverallLimit", "contextCheckpointsEnabled", "contextCheckpointTokens", "linkPreviewsEnabled", "memoryEnabled",
        ],
        .clusterSigned: ["allowActions", "claudePermissionMode", "copilotAllowTools", "codexPermissionMode", "agyPermissionMode"],
        .device: [
            "remoteControlEnabled", "remoteControlPort", "remoteLANPort", "remoteLANStatus", "remoteControlError", "rotatePairingToken",
            "revokePairingTickets", "showPairingCode", "refreshClaudeModels", "refreshCopilotModels",
            "refreshCodexModels", "refreshAntigravityModels", "localBaseURL", "localModel", "acpAddress", "acpDefaultProfileID",
            "detectACPProfiles", "duplexVoiceModel", "duplexVoiceEffort", "duplexVoiceResolvedBrain", "openAIEndpointNote",
            "openAIEndpointStatus", "claudePath", "copilotPath", "codexPath", "agyPath", "buildQueueEnabled", "buildQueueSlots",
            "claudeWorkdir", "interfaceMode", "panelOpacity", "attachScreen", "voiceMode", "launchAtLogin", "launchAtLoginError",
            "backgroundEngine", "backgroundEngineStatus", "commandLineToolStatus", "installCommandLineTool", "openOnboardingWizard",
            "openScreenRecordingSettings", "openAccessibilitySettings", "storageStatus", "cleanUpStorageNow", "buildRoot",
            "stateBackupDirectory", "stateBackupIntervalHours", "stateBackupStatus", "runStateBackupNow",
            "museEnabled", "museDemo", "museStatus", "museSetup", "museCheckNow", "museFeeds",
        ],
        .deviceSeeded: [
            "copilotIdleReleaseMinutes", "storageUpkeepEnabled", "storageSessionRetentionDays", "storageSimulatorCleanup",
            "simulatorPoolPhone", "simulatorPoolPhoneOS", "simulatorPoolDuoOS", "simulatorPoolMaxBooted",
            "simulatorPoolMinFreeMemoryGB", "simulatorPoolWaitMinutes", "simulatorPoolIdleMinutes",
        ],
        .pinned: ["memoryPath", "memorySearchIndex", "agyMemoryConsolidation", "fileRAGEnabled", "shareCalendar", "shareLocation", "remoteDesktopEnabled", "agentWindowsEnabled"],
        .secret: ["localAPIKey", "makeOpenAIEndpointKey", "removeOpenAIEndpointKey"],
    ]

    private static let byKey: [String: ClusterSettingScope] = {
        var out: [String: ClusterSettingScope] = [:]
        for (scope, keys) in table { for key in keys { out[key] = scope } }
        return out
    }()

    static func of(_ key: String) -> ClusterSettingScope? {
        if let scope = byKey[key] { return scope }
        // Muse is signed in per device; its feed rows carry the feed's ID.
        return key.hasPrefix("museFeed") ? .device : nil
    }

    static func keys(_ scopes: ClusterSettingScope...) -> [String] { scopes.flatMap { table[$0] ?? [] }.sorted() }
}
