import Foundation
import SwiftUI

/// Shared one-shot focus router owned by `SettingsView` so view destruction/recreation across
/// nested Back navigation and manual re-entry never re-triggers a previously consumed search push.
@MainActor
final class SettingsFocusRouter: ObservableObject {
    @Published private(set) var activeFocus: SettingsNavigationFocus?
    private var consumedContainerNonces: Set<UUID> = []
    private var consumedLinkNonces: Set<UUID> = []

    func focus(for destination: SettingsDestination) -> SettingsNavigationFocus? {
        activeFocus?.destination == destination ? activeFocus : nil
    }

    func set(_ focus: SettingsNavigationFocus) {
        activeFocus = focus
    }

    func clear() {
        activeFocus = nil
    }

    /// Consumes a container-level push (`openAdvanced` or `openUnavailableBackends`) at most once
    /// across the lifetime of `SettingsView`, even if child subviews are destroyed and recreated.
    func consumeContainerPush(matching destination: SettingsDestination) -> SettingsNavigationFocus? {
        guard let focus = activeFocus, focus.destination == destination,
              !consumedContainerNonces.contains(focus.nonce) else { return nil }
        consumedContainerNonces.insert(focus.nonce)
        return focus
    }

    /// Consumes a linked-section push (`sectionID`) at most once across view recreations.
    func consumeLinkPush(matching destination: SettingsDestination) -> SettingsNavigationFocus? {
        guard let focus = activeFocus, focus.destination == destination,
              focus.sectionID != nil,
              !consumedLinkNonces.contains(focus.nonce) else { return nil }
        consumedLinkNonces.insert(focus.nonce)
        return focus
    }
}

private struct SettingsFocusRouterKey: EnvironmentKey {
    @MainActor static var defaultValue: SettingsFocusRouter? { nil }
}

extension EnvironmentValues {
    @MainActor
    var settingsFocusRouter: SettingsFocusRouter? {
        get { self[SettingsFocusRouterKey.self] }
        set { self[SettingsFocusRouterKey.self] = newValue }
    }
}

/// One-shot focus consumption helper (retained for standalone/value-level checks).
struct SettingsFocusGuard: Equatable {
    private(set) var lastConsumedNonce: UUID?

    mutating func consumeIfNew(_ focus: SettingsNavigationFocus?, matching destination: SettingsDestination) -> SettingsNavigationFocus? {
        guard let focus, focus.destination == destination, focus.nonce != lastConsumedNonce else { return nil }
        lastConsumedNonce = focus.nonce
        return focus
    }
}

/// Navigation focus requested by Settings Search or cross-page links (e.g., Privacy & Safety ->
/// Devices › Remote Control, or Devices › View Mac -> Privacy & Safety).
struct SettingsNavigationFocus: Equatable {
    let destination: SettingsDestination
    var sectionID: String? = nil
    var fieldKey: String? = nil
    var openAdvanced: Bool = false
    var openUnavailableBackends: Bool = false
    let nonce: UUID = UUID()
}

/// Client-side projection from the 8 immutable `SettingsManifest` wire page IDs
/// (`macs`, `models`, `tools`, `home`, `memory`, `location`, `appearance`, `about`)
/// onto the 7 user-facing `SettingsDestination` pages.
///
/// Guarantees:
/// - Every editable wire field appears **exactly once** across the 7 destinations (zero duplicates, zero drops).
/// - `models/duplexVoice` stays physically under `models` on the wire but projects cleanly onto `.voice`
///   and deduplicates against native `DuplexVoiceSettingsSection`.
/// - Empty sections and empty Advanced groups are pruned BEFORE views build groups.
/// - Unknown future wire pages/sections fall back cleanly to `.general` rather than disappearing.
enum SettingsProjection {
    /// All 8 immutable wire page IDs expected from `SettingsManifest.swift`.
    static let wirePageIDs = ["macs", "models", "tools", "home", "memory", "location", "appearance", "about"]

    /// Wire section IDs on `models` that represent individual backends (for Ready vs Unavailable grouping).
    static let backendSectionIDs: Set<String> = ["claude", "copilot", "codex", "antigravity", "local", "copilotRemote"]

    /// Maps a backend's status ID (from `/api/v1/backends`) to its manifest section ID under `models`.
    static func backendSectionID(forBackendID id: String) -> String {
        switch id.lowercased() {
        case "claude", "claudecode", "claude code": return "claude"
        case "copilot": return "copilot"
        case "codex": return "codex"
        case "antigravity", "agy": return "antigravity"
        case "local", "localmodel", "local model": return "local"
        case "copilotremote", "copilot remote": return "copilotRemote"
        default: return id
        }
    }

    struct ProjectedSection: Identifiable, Equatable, Hashable {
        let id: String
        let wirePageID: String
        let wireSectionID: String
        let destination: SettingsDestination
        let isAdvanced: Bool
        let scope: SettingsScopeKind
        let section: CantripSettingsManifest.Section

        /// What a cluster's pages are listed under on Devices; nil for every other page.
        var linkGroupTitle: String? {
            if wireSectionID.hasPrefix("member.") { return "Members" }
            return wireSectionID.hasPrefix("service.") ? "Services" : nil
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }
    }

    struct ProjectedDestination: Equatable {
        let destination: SettingsDestination
        let primary: [ProjectedSection]
        let advanced: [ProjectedSection]

        var allSections: [ProjectedSection] { primary + advanced }
        var isEmpty: Bool { primary.isEmpty && advanced.isEmpty }
    }

    /// Projects `manifest` onto all 7 `SettingsDestination` buckets.
    /// When `filterVisible` is true (default for UI rendering), hides fields whose `visibleWhen`
    /// predicate currently evaluates false and drops any resulting empty sections.
    static func project(
        _ manifest: CantripSettingsManifest?,
        filterVisible: Bool = true
    ) -> [SettingsDestination: ProjectedDestination] {
        var primaryMap: [SettingsDestination: [ProjectedSection]] = [:]
        var advancedMap: [SettingsDestination: [ProjectedSection]] = [:]
        for dest in SettingsDestination.allCases {
            primaryMap[dest] = []
            advancedMap[dest] = []
        }
        guard let manifest else {
            return Dictionary(uniqueKeysWithValues: SettingsDestination.allCases.map {
                ($0, ProjectedDestination(destination: $0, primary: [], advanced: []))
            })
        }

        // A cluster's own label ("All devices", or a device's name) for the section being projected.
        var scopeLabel: String?

        func appendSection(
            id: String,
            wirePageID: String,
            wireSectionID: String,
            destination: SettingsDestination,
            isAdvanced: Bool,
            scope: SettingsScopeKind,
            title: String,
            footer: String?,
            link: Bool?,
            summary: String?,
            fields: [CantripSettingsManifest.Field]
        ) {
            let effectiveFields = filterVisible
                ? fields.filter { manifest.isVisible($0) }
                : fields
            guard !effectiveFields.isEmpty else { return }
            let section = CantripSettingsManifest.Section(
                id: wireSectionID,
                title: title,
                footer: footer,
                link: link,
                summary: summary,
                scopeLabel: scopeLabel,
                fields: effectiveFields
            )
            let projected = ProjectedSection(
                id: id,
                wirePageID: wirePageID,
                wireSectionID: wireSectionID,
                destination: destination,
                isAdvanced: isAdvanced,
                scope: scope,
                section: section
            )
            if isAdvanced {
                advancedMap[destination, default: []].append(projected)
            } else {
                primaryMap[destination, default: []].append(projected)
            }
        }

        for page in manifest.pages {
            for section in page.sections {
                scopeLabel = section.scopeLabel
                switch (page.id, section.id) {
                // 1. General
                case ("appearance", "panel"):
                    appendSection(id: "appearance/panel", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .general, isAdvanced: false, scope: .thisMac,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("about", "startup"):
                    appendSection(id: "about/startup", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .general, isAdvanced: false, scope: .thisMac,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("about", "cli"):
                    appendSection(id: "about/cli", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .general, isAdvanced: false, scope: .thisMac,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // 2. Models (split `allowActions` cleanly to Privacy & Safety so each editable field appears once)
                case ("models", "defaults"):
                    let modelFields = section.fields.filter { $0.key != "allowActions" }
                    let autonomyFields = section.fields.filter { $0.key == "allowActions" }
                    appendSection(id: "models/defaults", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .models, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: modelFields)
                    appendSection(id: "models/defaults/autonomy", wirePageID: page.id, wireSectionID: "autonomy",
                                  destination: .privacy, isAdvanced: false, scope: .allTabs,
                                  title: "Autonomy & action consent",
                                  footer: "Every tool call is still checked against Agent Policy and Privacy Gate.",
                                  link: nil, summary: nil, fields: autonomyFields)
                case ("models", "duplexVoice"):
                    // Physically stays under `models` on the wire; projects canonically to Voice & Alerts.
                    appendSection(id: "models/duplexVoice", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .voice, isAdvanced: false, scope: .thisMac,
                                  title: "Voice brain tuning", footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("models", "acp"):
                    appendSection(id: "models/acp", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .models, isAdvanced: true, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("models", _):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .models, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // 3. Workspace & Memory
                case ("home", "home"), ("home", "tabs"), ("memory", "memory"), ("tools", "muse"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .workspace, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("home", "childTabs"), ("home", "builds"), ("about", "simulators"), ("about", "storage"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .workspace, isAdvanced: true, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // 4. Tools & Integrations
                case ("tools", "endpoint"), ("tools", "skills"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .tools, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                case ("tools", "codeMode"), ("tools", "cli"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .tools, isAdvanced: true, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // 6. Devices (keep Remote Control listener, pairing, & revocation together; nest ports under Advanced)
                case ("macs", "remote"):
                    let portKeys: Set<String> = ["remoteControlPort", "remoteLANPort"]
                    let primaryRemote = section.fields.filter { !portKeys.contains($0.key) }
                    let portFields = section.fields.filter { portKeys.contains($0.key) }
                    appendSection(id: "macs/remote", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .devices, isAdvanced: false, scope: .allPairedDevices,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: primaryRemote)
                    appendSection(id: "macs/remote/ports", wirePageID: page.id, wireSectionID: "remotePorts",
                                  destination: .devices, isAdvanced: true, scope: .thisMac,
                                  title: "Network ports",
                                  footer: "Loopback HTTP port for Tailscale Serve and optional fixed LAN direct port.",
                                  link: nil, summary: nil, fields: portFields)
                case ("macs", "pairing"), ("macs", "watch"), ("about", "access"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .devices, isAdvanced: false, scope: .thisMac,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // The cluster's sections (Devices), only there with more than one device.
                case ("macs", _):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .devices, isAdvanced: false, scope: .thisMac,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // 7. Privacy & Safety
                case ("location", "mac"), ("memory", "context"):
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: .privacy, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)

                // Unknown future sections fall back cleanly without dropping fields.
                default:
                    let fallbackDest = SettingsDestination.migrate(page.id) ?? .general
                    appendSection(id: "\(page.id)/\(section.id)", wirePageID: page.id, wireSectionID: section.id,
                                  destination: fallbackDest, isAdvanced: false, scope: .allTabs,
                                  title: section.title, footer: section.footer, link: section.link,
                                  summary: section.summary, fields: section.fields)
                }
            }
        }

        return Dictionary(uniqueKeysWithValues: SettingsDestination.allCases.map { dest in
            (dest, ProjectedDestination(
                destination: dest,
                primary: primaryMap[dest] ?? [],
                advanced: advancedMap[dest] ?? []
            ))
        })
    }

    /// True if a `pending` guarded connection change belongs to `destination`.
    static func ownsPending(_ destination: SettingsDestination, pending: CantripSettingsManifest.Pending, manifest: CantripSettingsManifest) -> Bool {
        if destination == .devices, pending.keys.contains("pairingToken") { return true }
        let projected = project(manifest, filterVisible: false)[destination]
        return projected?.allSections.contains { sec in
            sec.section.fields.contains { pending.keys.contains($0.key) }
        } ?? false
    }

    /// Partitions backend statuses into Ready / Installed-needs-sign-in (primary) vs Not Installed /
    /// Unavailable ("Add another backend…") so users see active choices first while retaining every backend.
    static func partitionBackends(_ backends: [CantripBackendStatus]) -> (readyOrNeedsSignIn: [CantripBackendStatus], unavailable: [CantripBackendStatus]) {
        var primary: [CantripBackendStatus] = []
        var secondary: [CantripBackendStatus] = []
        for item in backends {
            let state = item.state.lowercased()
            if state == "notinstalled" || state == "unavailable" || state == "missing" {
                secondary.append(item)
            } else {
                primary.append(item)
            }
        }
        return (primary, secondary)
    }

    /// Partitions projected backend link sections (`models/{claude,copilot,...}`) alongside live
    /// backend statuses. When statuses haven't loaded yet, every backend stays visible in primary.
    static func partitionBackendSections(
        _ sections: [ProjectedSection],
        statuses: [CantripBackendStatus]?
    ) -> (primary: [ProjectedSection], unavailable: [ProjectedSection]) {
        guard let statuses, !statuses.isEmpty else { return (sections, []) }
        let unavailableIDs = Set(partitionBackends(statuses).unavailable.map { backendSectionID(forBackendID: $0.id) })
        var primary: [ProjectedSection] = []
        var secondary: [ProjectedSection] = []
        for sec in sections {
            if backendSectionIDs.contains(sec.wireSectionID), unavailableIDs.contains(sec.wireSectionID) {
                secondary.append(sec)
            } else {
                primary.append(sec)
            }
        }
        return (primary, secondary)
    }
}

/// Prerequisite-aware unified Settings Search indexing BOTH manifest fields/sections (labels & help
/// only — never live values, account names, tokens, or private paths) AND client-native settings.
struct SettingsSearchHit: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let destination: SettingsDestination
    let sectionID: String?
    let fieldKey: String?
    let isAdvanced: Bool
    let openUnavailableBackends: Bool
    let scopeLabel: String
    let prerequisiteHint: String?
    let prerequisiteFieldKey: String?
    let requiresNewerMac: Bool
}

enum SettingsSearchIndex {
    private struct NativeEntry {
        let id: String
        let title: String
        let subtitle: String
        let keywords: [String]
        let destination: SettingsDestination
        let scope: SettingsScopeKind
        let isAdvanced: Bool
        let iOSOnly: Bool
        let macOnly: Bool
        let requiresManifestPage: String?
    }

    private static let nativeEntries: [NativeEntry] = [
        // General
        NativeEntry(id: "native.mascot", title: "Mascot & Name", subtitle: "Customize Cantrip Home's mascot look and name",
                    keywords: ["appearance", "avatar", "outfit", "pip", "companion", "name"],
                    destination: .general, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.reasoningSteps", title: "Show reasoning steps", subtitle: "Show agent notes while working in replies",
                    keywords: ["appearance", "thinking", "steps", "notes", "work"],
                    destination: .general, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.appVersion", title: "App & Mac versions", subtitle: "Current app version and Mac host build",
                    keywords: ["about", "version", "build"],
                    destination: .general, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.updates", title: "Update & rebuild Cantrip", subtitle: "Pull and rebuild the latest Cantrip host on your Mac",
                    keywords: ["about", "update", "rebuild", "maintenance", "upgrade"],
                    destination: .general, scope: .thisMac, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),

        // Models
        NativeEntry(id: "native.modelTiers", title: "Model tiers (Fast, Standard, Deep)", subtitle: "Map Fast, Standard, and Deep tiers per backend",
                    keywords: ["fast", "standard", "deep", "tier", "model", "effort"],
                    destination: .models, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.backups", title: "Usage-limit backups", subtitle: "Automatic fallback chain when a backend hits its limit",
                    keywords: ["fallback", "backup", "quota", "limit", "chain"],
                    destination: .models, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.usageLimits", title: "Usage Limits", subtitle: "Quota usage and reset times per backend",
                    keywords: ["quota", "usage", "credits", "limits", "reset"],
                    destination: .models, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.backends", title: "Agent backends & sign-ins", subtitle: "Installed CLIs, sign-in status, and adding another backend",
                    keywords: ["claude", "copilot", "codex", "antigravity", "local", "backend", "sign in"],
                    destination: .models, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.acpProfiles", title: "ACP Profiles", subtitle: "Agent Client Protocol stdio CLI profiles (OpenCode, Gemini, Cursor, Kiro)",
                    keywords: ["acp", "profiles", "agents", "opencode", "gemini", "cursor", "kiro", "stdio", "advanced"],
                    destination: .models, scope: .allTabs, isAdvanced: true, iOSOnly: false, macOnly: false, requiresManifestPage: nil),

        // Workspace & Memory
        NativeEntry(id: "native.memoryNotes", title: "Memory vault & notes", subtitle: "Browse what Cantrip remembers on your Mac",
                    keywords: ["memory", "vault", "notes", "remember", "markdown"],
                    destination: .workspace, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.buildResources", title: "Build Resources", subtitle: "Heavy build queue, build root, and resource limits",
                    keywords: ["build", "builds", "resources", "queue", "slots", "advanced"],
                    destination: .workspace, scope: .allTabs, isAdvanced: true, iOSOnly: false, macOnly: false, requiresManifestPage: nil),

        // Tools & Integrations
        NativeEntry(id: "native.connectors", title: "Connectors", subtitle: "Discover apps, connect accounts and review agent access",
                    keywords: ["connectors", "directory", "custom", "linear", "composio", "registry", "integrations", "permissions"],
                    destination: .tools, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.mcp", title: "MCP Servers", subtitle: "Shared Model Context Protocol servers and credentials",
                    keywords: ["mcp", "servers", "integrations", "tools", "oauth", "bitwarden", "homelab"],
                    destination: .tools, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.skills", title: "Skills", subtitle: "Shared skills synced across backends",
                    keywords: ["skills", "library", "rules", "sync"],
                    destination: .tools, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.hooks", title: "Cantrip Hooks", subtitle: "Deterministic lifecycle hooks and repo trust",
                    keywords: ["hooks", "pretooluse", "posttooluse", "trust", "automation", "advanced"],
                    destination: .tools, scope: .allTabs, isAdvanced: true, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.github", title: "GitHub sign-in", subtitle: "Sign the Mac's gh CLI into GitHub",
                    keywords: ["github", "gh", "git", "login", "sign in", "builds"],
                    destination: .tools, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.localTools", title: "Local model MCP tools", subtitle: "MCP tools available to this Mac's direct local model",
                    keywords: ["local", "direct", "mcp", "tools"],
                    destination: .tools, scope: .thisMac, isAdvanced: false, iOSOnly: false, macOnly: true, requiresManifestPage: nil),

        // Voice & Alerts
        NativeEntry(id: "native.duplexVoice", title: "Full-Duplex Voice", subtitle: "Live spoken turns, Studio worker URL, and voice brain model",
                    keywords: ["duplex", "voice", "brain", "studio", "worker", "live", "spoken"],
                    destination: .voice, scope: .thisMac, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.speech", title: "Speech recognition", subtitle: "Parakeet on-device STT or Apple Speech",
                    keywords: ["speech", "stt", "parakeet", "apple speech", "microphone", "transcribe"],
                    destination: .voice, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.dictation", title: "Dictation vocabulary", subtitle: "Custom words and names for accurate speech recognition",
                    keywords: ["dictation", "vocabulary", "words", "pronunciation"],
                    destination: .voice, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.replyVoice", title: "Reply voice & pause", subtitle: "Qwen3 neural voice, system voice, and send pause delay",
                    keywords: ["reply", "tts", "qwen", "voice", "speaker", "pause"],
                    destination: .voice, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.notifications", title: "Notifications & Live Activities", subtitle: "Push alerts when tabs finish, widget, and Live Activity",
                    keywords: ["notifications", "alerts", "push", "badge", "widget", "live activity"],
                    destination: .voice, scope: .thisDevice, isAdvanced: false, iOSOnly: true, macOnly: false, requiresManifestPage: nil),

        // Devices
        NativeEntry(id: "native.pairedMacs", title: "Paired Macs", subtitle: "Switch, pair, re-authenticate, or remove Macs",
                    keywords: ["macs", "pair", "qr", "server", "connection", "tailscale", "lan", "direct"],
                    destination: .devices, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.viewMac", title: "View Mac & Mac permissions", subtitle: "Screen Recording, Accessibility, and remote desktop",
                    keywords: ["view mac", "screen", "accessibility", "permissions", "desktop", "vnc"],
                    destination: .devices, scope: .thisMac, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),

        // Privacy & Safety
        NativeEntry(id: "native.deviceLocation", title: "Share device location", subtitle: "Send approximate or precise location for local answers",
                    keywords: ["location", "gps", "weather", "near me", "precise"],
                    destination: .privacy, scope: .thisDevice, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.privacyGate", title: "Privacy Gate", subtitle: "Effective route and enforce/observe mode for private data",
                    keywords: ["privacy", "gate", "enforce", "observe", "local", "cloud", "redact", "classifier"],
                    destination: .privacy, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.agentPolicy", title: "Agent Policy", subtitle: "Allow, ask, and deny rules checked before every tool call",
                    keywords: ["policy", "rules", "guardrails", "allow", "deny", "ask", "safety"],
                    destination: .privacy, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.sandbox", title: "Seatbelt Sandbox status", subtitle: "Verified OS-level workspace-write and offline confinement",
                    keywords: ["sandbox", "seatbelt", "workspace-write", "offline", "isolation", "security", "advanced"],
                    destination: .privacy, scope: .allTabs, isAdvanced: true, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.secrets", title: "Secrets Broker", subtitle: "Zero-exposure credential names and Bitwarden sync status",
                    keywords: ["secrets", "broker", "bitwarden", "keychain", "credentials", "passwords"],
                    destination: .privacy, scope: .allTabs, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
        NativeEntry(id: "native.lanRevocation", title: "Active LAN listener & pairing revocation", subtitle: "Check encrypted LAN listener status and revoke pairing codes",
                    keywords: ["lan", "listener", "revoke", "rotate", "token", "pairing", "qr", "ticket"],
                    destination: .privacy, scope: .allPairedDevices, isAdvanced: false, iOSOnly: false, macOnly: false, requiresManifestPage: nil),
    ]

    /// Filters top-level Settings destinations whose title or summary matches every search term.
    static func matchingDestinations(query rawQuery: String) -> [SettingsDestination] {
        let terms = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !terms.isEmpty else { return SettingsDestination.available }
        return SettingsDestination.available.filter { dest in
            let haystack = "\(dest.title) \(dest.summary)".lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }
    }

    static func search(
        query rawQuery: String,
        manifest: CantripSettingsManifest?,
        macName: String,
        isMacOS: Bool,
        unavailableBackendSectionIDs: Set<String> = []
    ) -> [SettingsSearchHit] {
        let terms = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !terms.isEmpty else { return [] }

        var hits: [SettingsSearchHit] = []
        var seenIDs: Set<String> = []

        func matches(_ haystackParts: [String]) -> Bool {
            let haystack = haystackParts.joined(separator: " ").lowercased()
            return terms.allSatisfy { haystack.contains($0) }
        }

        // 1. Index manifest fields across all 7 projected destinations (labels, help, section & page titles ONLY).
        if let manifest {
            let allFieldsByKey: [String: CantripSettingsManifest.Field] = Dictionary(
                manifest.pages.flatMap { $0.sections.flatMap(\.fields) }.map { ($0.key, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let projected = SettingsProjection.project(manifest, filterVisible: false)
            for dest in SettingsDestination.allCases {
                guard let bucket = projected[dest] else { continue }
                for sec in bucket.allSections {
                    for field in sec.section.fields {
                        // Deduplicate wire fields already rendered natively by DuplexVoiceSettingsSection
                        // (native.duplexVoice is the single canonical search result on Voice & Alerts).
                        if sec.wirePageID == "models", sec.wireSectionID == "duplexVoice",
                           ["duplexVoiceEnabled", "duplexVoiceWorkerURL", "duplexVoiceModel"].contains(field.key) {
                            continue
                        }
                        // Never index field values, account names, tokens, or private paths.
                        let searchable = [
                            field.label,
                            field.help ?? "",
                            sec.section.title,
                            dest.title,
                            sec.isAdvanced ? "advanced" : "",
                            sec.scope.label(macName: macName),
                        ]
                        guard matches(searchable) else { continue }
                        let visible = manifest.isVisible(field)
                        var prereqHint: String?
                        var prereqKey: String?
                        if !visible, let cond = field.visibleWhen {
                            prereqKey = cond.key
                            let controllerLabel = allFieldsByKey[cond.key]?.label ?? cond.key
                            prereqHint = "Requires \(controllerLabel) to be turned on"
                        }
                        let hitID = "field.\(field.key)"
                        guard seenIDs.insert(hitID).inserted else { continue }
                        let isUnavailableBackend = dest == .models
                            && SettingsProjection.backendSectionIDs.contains(sec.wireSectionID)
                            && unavailableBackendSectionIDs.contains(sec.wireSectionID)
                        let pathLabel = isUnavailableBackend
                            ? "\(dest.title) › Add another backend › \(sec.section.title)"
                            : (sec.isAdvanced ? "\(dest.title) › Advanced › \(sec.section.title)" : "\(dest.title) › \(sec.section.title)")
                        hits.append(SettingsSearchHit(
                            id: hitID,
                            title: field.label,
                            subtitle: prereqHint ?? pathLabel,
                            destination: dest,
                            sectionID: sec.section.link == true ? sec.wireSectionID : nil,
                            fieldKey: visible ? field.key : prereqKey,
                            isAdvanced: sec.isAdvanced,
                            openUnavailableBackends: isUnavailableBackend,
                            scopeLabel: sec.scope.label(macName: macName),
                            prerequisiteHint: prereqHint,
                            prerequisiteFieldKey: prereqKey,
                            requiresNewerMac: false
                        ))
                    }
                }
            }
        }

        // 2. Index curated native items.
        for entry in nativeEntries {
            if entry.iOSOnly && isMacOS { continue }
            if entry.macOnly && !isMacOS { continue }
            let searchable = [entry.title, entry.subtitle, entry.destination.title, entry.scope.label(macName: macName)] + entry.keywords
            guard matches(searchable), seenIDs.insert(entry.id).inserted else { continue }
            let needsNewer = entry.requiresManifestPage.map { req in manifest?.page(req) == nil } ?? false
            hits.append(SettingsSearchHit(
                id: entry.id,
                title: entry.title,
                subtitle: needsNewer ? "Requires a newer Mac" : entry.subtitle,
                destination: entry.destination,
                sectionID: nil,
                fieldKey: nil,
                isAdvanced: entry.isAdvanced,
                openUnavailableBackends: false,
                scopeLabel: entry.scope.label(macName: macName),
                prerequisiteHint: nil,
                prerequisiteFieldKey: nil,
                requiresNewerMac: needsNewer
            ))
        }

        return hits
    }
}

/// Geometry helper for iPhone Duo unfolded split-view placement:
/// - Upright unfolded Duo (`!isLandscape`): vertical physical hinge splits the screen into two
///   equal segments at `hingeOriginX = floor((totalWidth - hingeWidth) / 2)`. The sidebar occupies
///   the leading segment, the clear `hingeGap` sits strictly on the physical hinge, and the detail
///   pane occupies the trailing segment so no text, row, or divider ever crosses the seam.
/// - Landscape unfolded Duo (`isLandscape`): the physical hinge runs horizontally across the height
///   rather than vertically between panes, so the split uses a clean divider (`hingeGap = 0`) with
///   a bounded sidebar width (`260–340pt`) instead of placing a fake vertical gap off-center.
enum SettingsDuoSplitLayout {
    static let defaultHingeWidth: CGFloat = 12

    struct Metrics: Equatable {
        let leadingWidth: CGFloat
        let hingeGap: CGFloat
        let trailingWidth: CGFloat
        /// Exact X origin of the vertical hinge gap in upright unfolded Duo; nil when no vertical hinge separates panes.
        let hingeOriginX: CGFloat?
    }

    static func metrics(totalWidth: CGFloat, isLandscape: Bool, hingeWidth: CGFloat = defaultHingeWidth) -> Metrics {
        if isLandscape {
            let leading = min(340, max(260, floor(totalWidth * 0.36)))
            let trailing = max(0, totalWidth - leading)
            return Metrics(leadingWidth: leading, hingeGap: 0, trailingWidth: trailing, hingeOriginX: nil)
        }
        let safeGap = max(0, hingeWidth)
        let usable = max(0, totalWidth - safeGap)
        let leadingSegment = floor(usable / 2)
        let trailingSegment = max(0, usable - leadingSegment)
        return Metrics(
            leadingWidth: leadingSegment,
            hingeGap: safeGap,
            trailingWidth: trailingSegment,
            hingeOriginX: leadingSegment
        )
    }
}
