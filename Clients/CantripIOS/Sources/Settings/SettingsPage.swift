import SwiftUI

/// The 7 user-facing Settings destinations shared across Cantrip Agent (iPhone, iPhone Duo),
/// the Mac's Home window, Web, and Windows. Strictly decoupled from the 8 immutable wire page IDs in
/// `SettingsManifest.swift` (`macs`, `models`, `tools`, `home`, `memory`, `location`,
/// `appearance`, `about`) so older/newer hosts and clients stay wire-compatible.
enum SettingsDestination: String, CaseIterable, Identifiable, Hashable {
    case devices, general, models, workspace, tools, voice, privacy

    // Semantic aliases retaining source compatibility with older deep-link references.
    static let macs: Self = .devices
    static let home: Self = .workspace
    static let memory: Self = .workspace
    static let location: Self = .privacy
    static let notifications: Self = .voice
    static let appearance: Self = .general
    static let about: Self = .general

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .models: return "Models"
        case .workspace: return "Workspace & Memory"
        case .tools: return "Tools & Integrations"
        case .voice: return "Voice & Alerts"
        case .devices: return "Devices"
        case .privacy: return "Privacy & Safety"
        }
    }

    var systemImage: String {
        switch self {
        case .general: return "gearshape"
        case .models: return "cpu"
        case .workspace: return "folder.badge.gearshape"
        case .tools: return "wrench.and.screwdriver"
        case .voice: return "waveform"
        case .devices: return "laptopcomputer.and.iphone"
        case .privacy: return "hand.raised.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .models: return .purple
        case .workspace: return .cyan
        case .tools: return .orange
        case .voice: return .indigo
        case .devices: return .blue
        case .privacy: return .green
        }
    }

    /// One line under the destination's row.
    var summary: String {
        switch self {
        case .general: return "Interface, mascot, startup, CLI and updates"
        case .models: return "Backend, adaptive prompts, tiers, quotas and backups"
        case .workspace: return "Cantrip Home, tabs, memory vault, Muse and build resources"
        case .tools: return "Connectors, MCP servers, Skills, Hooks, GitHub and OpenAI API"
        case .voice: return "Full-Duplex Voice, speech, dictation, replies and alerts"
        case .devices: return "Paired Macs, Remote Control, QR pairing, Watch and View Mac"
        case .privacy: return "Location, personal context, Privacy Gate, Policy, Sandbox and Secrets"
        }
    }

    /// All 7 projected destinations are shown on iPhone, iPhone Duo, and the Mac's Home window
    /// (platform-specific sub-sections such as Push Notifications/Live Activities resolve cleanly per platform).
    static var available: [SettingsDestination] { allCases }

    /// Versioned storage key for the 7-page destination map.
    static let lastPageV2Key = "cantrip.settings.lastPage.v2"
    /// Legacy 10-page storage key (read on upgrade, dual-written for downgrade safety).
    static let lastPageKey = "cantrip.settings.lastPage"

    /// Representative legacy 10-page raw value dual-written to `cantrip.settings.lastPage` so
    /// downgrading to an older client never restores an unrecognized blank page.
    var legacyCompatibilityRawValue: String {
        switch self {
        case .general: return "appearance"
        case .models: return "models"
        case .workspace: return "home"
        case .tools: return "tools"
        case .voice: return "voice"
        case .devices: return "macs"
        case .privacy: return "location"
        }
    }

    /// Migrates any of the 7 new semantic IDs OR any of the 10 legacy `SettingsPage` raw values
    /// (`macs`, `models`, `tools`, `home`, `memory`, `voice`, `location`, `notifications`,
    /// `appearance`, `about`) to its canonical 7-page destination.
    static func migrate(_ rawValue: String) -> SettingsDestination? {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let current = SettingsDestination(rawValue: normalized) {
            return current
        }
        switch normalized {
        case "macs", "connection": return .devices
        case "home", "memory", "home-tabs", "workspace-memory": return .workspace
        case "notifications", "alerts", "voice-alerts": return .voice
        case "location", "safety", "privacy-safety": return .privacy
        case "appearance", "about", "updates": return .general
        case "tools-integrations": return .tools
        default: return nil
        }
    }
}

typealias SettingsPage = SettingsDestination

/// Versioned destination persistence with 10-to-7 migration and downgrade-safe dual-write.
enum SettingsDestinationStore {
    static func restore(defaults: UserDefaults = .standard) -> SettingsDestination {
        if let v2 = defaults.string(forKey: SettingsDestination.lastPageV2Key),
           let destination = SettingsDestination.migrate(v2),
           SettingsDestination.available.contains(destination) {
            return destination
        }
        if let legacy = defaults.string(forKey: SettingsDestination.lastPageKey),
           let migrated = SettingsDestination.migrate(legacy),
           SettingsDestination.available.contains(migrated) {
            return migrated
        }
        return .devices
    }

    static func save(_ destination: SettingsDestination, defaults: UserDefaults = .standard) {
        defaults.set(destination.rawValue, forKey: SettingsDestination.lastPageV2Key)
        defaults.set(destination.legacyCompatibilityRawValue, forKey: SettingsDestination.lastPageKey)
    }
}

/// Scope categories shown per section so mixed-scope pages stay unambiguous.
enum SettingsScopeKind: String, Equatable, Hashable {
    case thisDevice
    case thisMac
    case allTabs
    case allPairedDevices
    case thisTab

    func label(macName: String) -> String {
        switch self {
        case .thisDevice:
            #if os(macOS)
            return "This Mac"
            #else
            return "This device"
            #endif
        case .thisMac:
            return "This Mac"
        case .allTabs:
            return "All tabs on \(macName)"
        case .allPairedDevices:
            return "Affects all paired devices"
        case .thisTab:
            return "This tab"
        }
    }

    var systemImage: String {
        switch self {
        case .thisDevice:
            #if os(macOS)
            return "laptopcomputer"
            #else
            return "iphone"
            #endif
        case .thisMac: return "laptopcomputer"
        case .allTabs: return "rectangle.stack"
        case .allPairedDevices: return "exclamationmark.triangle"
        case .thisTab: return "rectangle"
        }
    }
}

/// Who a setting changes, shown on pages and mixed-scope section headers.
struct SettingsScopeLabel: View {
    let text: String
    let systemImage: String
    var warning: Bool = false

    static func thisDevice() -> SettingsScopeLabel {
        #if os(macOS)
        SettingsScopeLabel(text: "This Mac", systemImage: "laptopcomputer")
        #else
        SettingsScopeLabel(text: "This device", systemImage: "iphone")
        #endif
    }

    static func thisMac() -> SettingsScopeLabel {
        SettingsScopeLabel(text: "This Mac", systemImage: "laptopcomputer")
    }

    static func allTabs(on mac: String) -> SettingsScopeLabel {
        SettingsScopeLabel(text: "All tabs on \(mac)", systemImage: "rectangle.stack")
    }

    static func allPairedDevices() -> SettingsScopeLabel {
        SettingsScopeLabel(text: "Affects all paired devices", systemImage: "exclamationmark.triangle", warning: true)
    }

    static func thisTab() -> SettingsScopeLabel {
        SettingsScopeLabel(text: "This tab", systemImage: "rectangle")
    }

    static func forKind(_ kind: SettingsScopeKind, macName: String) -> SettingsScopeLabel {
        SettingsScopeLabel(text: kind.label(macName: macName), systemImage: kind.systemImage, warning: kind == .allPairedDevices)
    }

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(warning ? Color.orange : Color.secondary)
            .accessibilityLabel("Applies to: \(text)")
            .accessibilityIdentifier("settings.scope")
    }
}

/// Compact header combining a section title with its explicit scope badge on mixed-scope pages.
struct SettingsScopedSectionHeader: View {
    let title: String
    let scope: SettingsScopeKind
    let macName: String
    /// The cluster's own label for the section, in place of the scope's.
    var label: String? = nil

    var body: some View {
        let label = label ?? scope.label(macName: macName)
        HStack(spacing: 6) {
            Text(title)
            Spacer(minLength: 4)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(self.label == nil && scope == .allPairedDevices ? Color.orange : Color.secondary)
                .textCase(nil)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), applies to \(label)")
    }
}

extension CantripRemoteModel {
    /// The paired Mac's name for scope labels and the status card.
    var macName: String { servers.selected?.name ?? "your Mac" }
}

/// The top of Settings: which Mac this device uses and how it reaches it, what new tabs run on,
/// and the usage-limit backups.
struct SettingsStatusCard: View {
    @ObservedObject var remote: CantripRemoteModel
    let fallback: CantripUsageFallback?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .frame(width: 34)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(remote.servers.selected?.name ?? "No Mac paired")
                        .font(.headline)
                    HStack(spacing: 6) {
                        Circle()
                            .fill(remote.isConnected ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(remote.servers.selected == nil ? "Pair a Mac to start" : remote.routeLabel)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let fallback {
                SettingsStatusLine(title: "Runs on", value: Self.model(fallback))
                SettingsStatusLine(title: "Backups", value: Self.backups(fallback))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.status")
    }

    /// "Copilot · claude-opus-5.5", or just the backend when it has no model picker.
    static func model(_ fallback: CantripUsageFallback) -> String {
        let model = fallback.primaryChoice?.defaultModel
        return [fallback.primary, model].compactMap { $0 }.joined(separator: " · ")
    }

    /// "Claude Code, then Antigravity · Deep", "Off", and how many are at their limit.
    static func backups(_ fallback: CantripUsageFallback) -> String {
        guard !fallback.chain.isEmpty else { return "Off" }
        let names = fallback.rows.map { entry -> String in
            // The Mac's label names what runs now and why; the card keeps the backend and its pick.
            let model = ["fast", "standard", "deep"].contains(entry.model) ? CantripModelTiers.label(entry.model) : entry.model
            let name = model.isEmpty ? entry.backend : "\(entry.backend) · \(model)"
            return entry.limitedUntilLabel == nil ? name : "\(name) (at its limit)"
        }
        return names.joined(separator: ", then ")
    }
}

/// Pause Agent, under the status card: app-wide, so it lives in Settings rather than a tab's menu.
/// While it's on, chat shows "Agent paused" with Resume in place of the composer.
struct SettingsPauseRow: View {
    @AppStorage("hermes.paused") private var paused = false

    var body: some View {
        // The caption sits under the switch's row so it wraps in the Mac Home window's narrow sidebar too.
        VStack(alignment: .leading, spacing: 2) {
            Toggle("Pause Agent", isOn: $paused)
                .toggleStyle(.switch)
                .tint(.orange)
                .accessibilityHint(Self.caption(paused))
                .accessibilityIdentifier("settings.pause")
            Text(Self.caption(paused))
                .font(.caption)
                .foregroundStyle(paused ? Color.orange : Color.secondary)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
    }

    static func caption(_ paused: Bool) -> String {
        paused ? "Paused. This device sends nothing until you turn this off or tap Resume in chat."
            : "Stops every request from this device, on every tab, until you turn it off."
    }
}

private struct SettingsStatusLine: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}

/// One page's row in Settings' list: a tinted icon, its name and a line on what it holds.
struct SettingsPageRow: View {
    let page: SettingsPage

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: page.systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(page.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(page.title)
                Text(page.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.page.\(page.rawValue)")
    }
}
