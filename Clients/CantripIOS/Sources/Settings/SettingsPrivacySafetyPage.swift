import SwiftUI

/// Settings › Privacy & Safety: consolidates device location, Mac personal-context switches
/// (Mac location, Spotlight document RAG, Calendar), Autonomy & action consent (`allowActions`),
/// effective Privacy Gate mode/route, Agent Policy health, verified Seatbelt Sandbox status,
/// Secrets Broker status, and a read-only LAN listener & pairing revocation summary linked to
/// Devices › Remote Control (keeping every editable control strictly canonical and single-occurrence).
struct SettingsPrivacySafetyPage: View {
    @ObservedObject var remote: CantripRemoteModel
    var focus: SettingsNavigationFocus? = nil
    var onNavigate: (SettingsNavigationFocus) -> Void = { _ in }
    @Environment(\.cantripSettings) private var macSettings

    @State private var policy: CantripPolicySnapshot?
    @State private var secrets: CantripSecretsSnapshot?
    @State private var sandboxStatus: CantripHostSandboxStatus?
    @State private var policyError: String?
    @State private var secretsError: String?
    @State private var sandboxError: String?
    @State private var isLoadingFeeds = false
    @State private var sandboxTestReport: CantripSandboxSelfTestReport?
    @State private var testingSandbox = false
    @State private var pushAdvanced = false
    @State private var loadError: String?

    private var projected: SettingsProjection.ProjectedDestination {
        SettingsProjection.project(macSettings?.manifest)[.privacy]
            ?? SettingsProjection.ProjectedDestination(destination: .privacy, primary: [], advanced: [])
    }

    private var lanStatusSummary: String? {
        macSettings?.manifest?.page("macs")?.sections
            .first { $0.id == "remote" }?.fields
            .first { $0.key == "remoteLANStatus" }?.value?.string
    }

    private var remoteControlEnabled: Bool {
        macSettings?.manifest?.page("macs")?.sections
            .first { $0.id == "remote" }?.fields
            .first { $0.key == "remoteControlEnabled" }?.value?.bool == true
    }

    var body: some View {
        Form {
            // 1. This device — location sharing
            CantripLocationSettingsSection(
                remote: remote,
                appName: "Cantrip",
                showHeader: true,
                splitStatusSection: false
            )

            // 2. Mac personal context + Autonomy & action consent (from wire `location/mac`, `memory/context`, `models/defaults:allowActions`)
            SettingsProjectedManifestSections(
                destination: .privacy,
                sections: projected.primary,
                macName: remote.macName,
                showScopeBadges: true,
                highlightedFieldKey: focus?.fieldKey,
                focus: focus
            )

            // 3. Privacy Gate & Agent Policy health
            Section {
                NavigationLink {
                    SettingsAgentPolicyPage(remote: remote)
                        .settingsBack(to: SettingsDestination.privacy.title)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Label("Privacy Gate", systemImage: "lock.shield")
                            Spacer()
                            Text(privacyGateBadge)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(privacyGateEnforcing ? Color.green : Color.orange)
                        }
                        Text(privacyGateDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.privacy.privacyGate")

                NavigationLink {
                    SettingsAgentPolicyPage(remote: remote)
                        .settingsBack(to: SettingsDestination.privacy.title)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Label("Agent Policy", systemImage: "checkmark.shield")
                            Spacer()
                            Text(policyHealthBadge)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(policyHealthColor)
                        }
                        Text(policyHealthDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.privacy.agentPolicy")
            } header: {
                SettingsScopedSectionHeader(title: "Privacy Gate & Policy", scope: .allTabs, macName: remote.macName)
            } footer: {
                Text("Privacy Gate routes private data away from cloud models. Agent Policy checks every tool call before execution.")
            }

            // 4. Secrets Broker
            Section {
                NavigationLink {
                    SettingsSecretsPage(remote: remote)
                        .settingsBack(to: SettingsDestination.privacy.title)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Label("Secrets Broker", systemImage: "key.fill")
                            Spacer()
                            if secretsError != nil {
                                Text("Unavailable")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.orange)
                            } else if let secrets {
                                Text("\(secrets.items.count) synced")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(secretsError ?? secrets?.status() ?? (remote.isConfigured ? (isLoadingFeeds ? "Checking…" : "Zero-exposure credentials injected only into approved processes.") : "Pair a Mac to view synced secret names."))
                            .font(.caption)
                            .foregroundStyle(secretsError != nil ? Color.orange : Color.secondary)
                    }
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.privacy.secretsBroker")
            } header: {
                SettingsScopedSectionHeader(title: "Secrets Broker", scope: .allTabs, macName: remote.macName)
            }

            // 5. Active LAN listener & pairing revocation summary (read-only link to Devices › Remote Control)
            if remote.isConfigured {
                Section {
                    LabeledContent("Remote control", value: remoteControlEnabled ? "Listening" : "Off")
                    if let lanStatusSummary, !lanStatusSummary.isEmpty {
                        LabeledContent("LAN listener", value: lanStatusSummary)
                            .font(.caption)
                    }
                    Button {
                        onNavigate(SettingsNavigationFocus(destination: .devices, fieldKey: "revokePairingTickets"))
                    } label: {
                        Label("Manage LAN Listener & Revoke Pairing Codes", systemImage: "arrow.right.circle")
                    }
                    .accessibilityIdentifier("settings.privacy.managePairing")
                } header: {
                    SettingsScopedSectionHeader(title: "Network & Pairing Security", scope: .allPairedDevices, macName: remote.macName)
                } footer: {
                    Text("QR pairing codes use 5-minute single-use tickets. Manage Remote Control, LAN ports, ticket revocation, and token rotation in Devices.")
                }
            }

            // 6. Advanced: Verified Seatbelt Sandbox status & kernel self-test (collapsed by default)
            SettingsAdvancedGroup(
                destination: .privacy,
                title: "Advanced",
                subtitle: "Verified macOS Seatbelt Sandbox status and kernel confinement self-test",
                sections: projected.advanced,
                macName: remote.macName,
                showScopeBadges: true,
                focus: focus,
                pushAdvanced: $pushAdvanced,
                hasExtraContent: true
            ) {
                HStack {
                    Label("macOS Seatbelt Sandbox", systemImage: "shield.lefthalf.filled")
                    Spacer()
                    Text(sandboxBadge)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(sandboxError != nil ? Color.orange : (sandboxStatus?.available == true ? Color.green : Color.secondary))
                }
                .accessibilityIdentifier("settings.privacy.sandboxStatus")

                if let sandboxStatus {
                    LabeledContent("Global fallback", value: "Off (opt-in per tab or project)")
                        .font(.caption)
                    LabeledContent("Active sandboxed tabs", value: "\(sandboxStatus.activeTabs.count) (\(sandboxStatus.verifiedTabsCount) verified)")
                        .font(.caption)
                    if !sandboxStatus.projectDefaults.isEmpty {
                        LabeledContent("Project folder defaults", value: "\(sandboxStatus.projectDefaults.count)")
                            .font(.caption)
                    }
                } else if !remote.isConfigured {
                    Text("Pair a Mac to inspect Seatbelt sandbox status.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if remote.isConfigured {
                    Button {
                        Task { await runSandboxSelfTest() }
                    } label: {
                        HStack {
                            Label(testingSandbox ? "Running Kernel Self-Test…" : "Verify Seatbelt Enforcement", systemImage: "checkmark.seal")
                            if testingSandbox {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(testingSandbox)
                    .accessibilityIdentifier("settings.privacy.sandboxSelfTest")
                }

                if let report = sandboxTestReport {
                    Label(
                        report.passed ? "Kernel Seatbelt enforcement verified (\(report.checks.count) checks passed)."
                                      : "Seatbelt self-test reported failures.",
                        systemImage: report.passed ? "checkmark.circle.fill" : "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(report.passed ? Color.green : Color.orange)
                }

                Text("Per-tab Seatbelt profiles enforce default-deny filesystem and network isolation at the macOS kernel boundary.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let loadError {
                Section {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            if policyError != nil || secretsError != nil || sandboxError != nil {
                Section {
                    if let policyError {
                        Label("Policy & Privacy Gate: \(policyError)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let sandboxError {
                        Label("Seatbelt Sandbox: \(sandboxError)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let secretsError {
                        Label("Secrets Broker: \(secretsError)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Button("Retry Status Checks") {
                        Task { await load() }
                    }
                    .disabled(isLoadingFeeds)
                    .accessibilityIdentifier("settings.privacy.retryFeeds")
                } header: {
                    Text("Status check issues")
                }
            }
        }
        .formStyle(.grouped)
        .settingsProjectedNavigation(
            destination: .privacy,
            sections: projected.primary,
            advancedSections: projected.advanced,
            advancedTitle: "Advanced",
            macName: remote.macName,
            showScopeBadges: true,
            focus: focus,
            pushAdvanced: $pushAdvanced
        )
        .navigationTitle(SettingsDestination.privacy.title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onChange(of: remote.settingsRevision) { _, _ in
            Task { await load() }
        }
    }

    private var privacyGateEnforcing: Bool {
        policy?.policy.privacyGate?.enabled == true && policy?.policy.privacyGate?.mode == .enforce
    }

    private var privacyGateBadge: String {
        guard let gate = policy?.policy.privacyGate else { return remote.isConfigured ? "Unavailable" : "Not paired" }
        if !gate.enabled { return "Off" }
        return gate.mode == .enforce ? "Enforce" : "Observe"
    }

    private var privacyGateDetail: String {
        guard let gate = policy?.policy.privacyGate else {
            return "Configure local vs. cloud routing for personal data."
        }
        return gate.enabled
            ? "Mode: \(gate.mode.rawValue.capitalized) · Home chat route: \(gate.chat.rawValue)"
            : "Privacy Gate is turned off for Cantrip Home."
    }

    private var policyHealthBadge: String {
        if policyError != nil { return "Unavailable" }
        guard let policy else { return remote.isConfigured ? (isLoadingFeeds ? "Checking…" : "Unavailable") : "Not paired" }
        if let err = policy.loadError, !err.isEmpty { return "Error" }
        if !policy.policy.enabled { return "Off" }
        let conflicts = policy.policy.conflicts?.count ?? 0
        return conflicts > 0 ? "\(conflicts) conflict\(conflicts == 1 ? "" : "s")" : "Active"
    }

    private var policyHealthColor: Color {
        if policyError != nil { return .orange }
        guard let policy else { return .secondary }
        if policy.loadError != nil || (policy.policy.conflicts?.isEmpty == false) { return .orange }
        return policy.policy.enabled ? .green : .secondary
    }

    private var policyHealthDetail: String {
        if let policyError { return policyError }
        guard let policy else { return "Allow, ask, and deny rules enforced across all backends." }
        if let err = policy.loadError, !err.isEmpty { return err }
        return "\(policy.policy.rules.count) rules loaded on \(remote.macName)."
    }

    private var sandboxBadge: String {
        if sandboxError != nil { return "Error" }
        guard let sandboxStatus else { return remote.isConfigured ? (isLoadingFeeds ? "Checking…" : "Unavailable") : "Not paired" }
        return sandboxStatus.available ? "Available" : "Unavailable"
    }

    @MainActor
    private func load() async {
        guard remote.isConfigured else { return }
        isLoadingFeeds = true
        defer { isLoadingFeeds = false }
        loadError = nil

        do {
            policy = try await remote.agentPolicy()
            policyError = nil
        } catch {
            policy = nil
            policyError = error.localizedDescription
        }
        do {
            secrets = try await remote.secrets()
            secretsError = nil
        } catch {
            secrets = nil
            secretsError = error.localizedDescription
        }
        do {
            sandboxStatus = try await remote.sandboxHostStatus()
            sandboxError = nil
        } catch {
            sandboxStatus = nil
            sandboxError = error.localizedDescription
        }
    }

    @MainActor
    private func runSandboxSelfTest() async {
        testingSandbox = true
        defer { testingSandbox = false }
        do {
            sandboxTestReport = try await remote.runSandboxSelfTest()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }
}
