import Foundation
import SwiftUI

struct CantripSandboxViolation: Decodable, Equatable, Identifiable {
    let id: String
    let timestamp: String
    let mode: String
    let operation: String
    let pathSummary: String
    let detail: String
    let blockedByAgentPolicy: Bool
}

struct CantripSandboxProfilePreview: Decodable, Equatable {
    let mode: String
    let workspace: String
    let writableRoots: [String]
    let gitWorktreeGrants: [String]
    let sha256: String
    let sbpl: String
}

struct CantripTabSandboxSnapshot: Decodable, Equatable {
    let available: Bool
    let effectiveMode: String
    let tabOverride: String?
    let projectDefault: String?
    let projectPath: String?
    let inheritedFromProject: Bool
    let verified: Bool
    let failClosedReason: String?
    let cloudBackendIncompatibleWithOffline: Bool?
    let backend: String?
    let violations: [CantripSandboxViolation]
    let profile: CantripSandboxProfilePreview?
}

struct CantripHostSandboxStatus: Decodable, Equatable {
    struct ProjectDefault: Decodable, Equatable, Identifiable {
        let path: String
        let mode: String
        var id: String { path }
    }
    struct TabRow: Decodable, Equatable, Identifiable {
        let id: String
        let title: String
        let effectiveMode: String
        let inheritedFromProject: Bool?
        let verified: Bool
        let violationCount: Int
    }
    let available: Bool
    let sandboxExecPath: String?
    let projectDefaults: [ProjectDefault]
    let tabs: [TabRow]

    var activeTabs: [TabRow] { tabs.filter { $0.effectiveMode != "off" } }
    var verifiedTabsCount: Int { activeTabs.filter(\.verified).count }
}

struct CantripSandboxSelfTestCheck: Decodable, Equatable, Identifiable {
    let id: String
    let label: String
    let passed: Bool
    let expectedOutcome: String
    let actualOutcome: String
    let exitCode: Int
}

struct CantripSandboxSelfTestReport: Decodable, Equatable {
    let timestamp: String
    let mode: String
    let sandboxExecPath: String
    let passed: Bool
    let durationMS: Int
    let checks: [CantripSandboxSelfTestCheck]
}

enum CantripSandboxDisplay {
    static func fullLabel(for mode: String?) -> String {
        switch mode {
        case "workspace-write": return "Workspace Write"
        case "workspace-write-offline": return "Workspace Offline"
        default: return "Off"
        }
    }

    static func shortLabel(for mode: String?) -> String {
        switch mode {
        case "workspace-write": return "Write"
        case "workspace-write-offline": return "Offline"
        default: return "Off"
        }
    }

    static func icon(for mode: String?) -> String {
        switch mode {
        case "workspace-write", "workspace-write-offline": return "checkmark.shield.fill"
        default: return "shield.slash"
        }
    }

    static func accentColor(for mode: String?, colorScheme: ColorScheme) -> Color {
        switch mode {
        case "workspace-write-offline":
            return colorScheme == .light
                ? Color(red: 0.26, green: 0.22, blue: 0.78)
                : Color(red: 0.56, green: 0.62, blue: 1.0)
        case "workspace-write":
            return colorScheme == .light
                ? Color(red: 0.08, green: 0.36, blue: 0.78)
                : Color(red: 0.45, green: 0.70, blue: 1.0)
        default:
            return colorScheme == .light
                ? Color(red: 0.68, green: 0.36, blue: 0.02)
                : Color(red: 0.96, green: 0.69, blue: 0.25)
        }
    }
}

/// Subtle, WCAG-compliant Seatbelt Sandbox status chip beside the composer model chip.
/// Folded/compact: `shield + Write/Offline/Off`; wide/unfolded/macOS: `Sandbox · Workspace Write`.
struct CantripComposerSandboxChip: View {
    let mode: String
    let isCompact: Bool
    let isDisabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color { CantripSandboxDisplay.accentColor(for: mode, colorScheme: colorScheme) }
    private var isActive: Bool { mode == "workspace-write" || mode == "workspace-write-offline" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: CantripSandboxDisplay.icon(for: mode))
                    .font(.system(size: 11, weight: .semibold))
                Text(isCompact
                     ? CantripSandboxDisplay.shortLabel(for: mode)
                     : "Sandbox · \(CantripSandboxDisplay.fullLabel(for: mode))")
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Capsule().fill(tint.opacity(isActive ? 0.14 : 0.08)))
            .overlay(Capsule().strokeBorder(tint.opacity(isActive ? 0.38 : 0.60), lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel("Seatbelt sandbox \(CantripSandboxDisplay.fullLabel(for: mode))")
        .accessibilityHint("Opens Tab Settings to change sandbox confinement mode")
        .accessibilityIdentifier("composer.sandboxChip")
    }
}

/// Embedded inside `CantripModelSettingsView` (Tab Settings) so users can configure per-tab Seatbelt
/// confinement, view the active SBPL profile, inspect EPERM blocks, and run live kernel self-tests.
struct CantripTabSandboxSection: View {
    @ObservedObject var model: CantripRemoteModel
    let session: CantripRemoteSession

    @State private var snapshot: CantripTabSandboxSnapshot?
    @State private var loading = false
    @State private var saving = false
    @State private var error: String?
    @State private var showProfile = false
    @State private var runningTest = false
    @State private var testReport: CantripSandboxSelfTestReport?

    @Environment(\.colorScheme) private var colorScheme

    private var selectedTag: String {
        snapshot?.tabOverride ?? "inherit"
    }

    var body: some View {
        if session.supportsSandbox == true {
            Section {
                if loading && snapshot == nil {
                    ProgressView("Loading sandbox settings…")
                } else if let snapshot {
                    let tint = CantripSandboxDisplay.accentColor(for: snapshot.effectiveMode, colorScheme: colorScheme)
                    HStack(spacing: 8) {
                        Image(systemName: CantripSandboxDisplay.icon(for: snapshot.effectiveMode))
                            .foregroundStyle(tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(CantripSandboxDisplay.fullLabel(for: snapshot.effectiveMode))
                                .font(.subheadline.weight(.semibold))
                            Text(snapshot.inheritedFromProject
                                 ? "Inherited from project (\(snapshot.projectPath ?? "default"))"
                                 : (snapshot.verified ? "Verified active via Seatbelt canary" : "Per-tab setting"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    Picker("Sandbox mode", selection: Binding(
                        get: { selectedTag },
                        set: { value in Task { await updateMode(value) } }
                    )) {
                        Text("Use project default — \(CantripSandboxDisplay.fullLabel(for: snapshot.projectDefault))")
                            .tag("inherit")
                        Text("Off").tag("off")
                        Text("Workspace Write").tag("workspace-write")
                        Text("Workspace Offline").tag("workspace-write-offline")
                    }
                    .pickerStyle(.menu)
                    .disabled(saving || model.isMutating)
                    .accessibilityIdentifier("tabSettings.sandboxMode")

                    if let failClosed = snapshot.failClosedReason {
                        Label(failClosed, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                    } else if snapshot.effectiveMode == "workspace-write-offline",
                              snapshot.cloudBackendIncompatibleWithOffline == true {
                        Label("Workspace Offline blocks all outbound network; switch Backend to Local Model or use Workspace Write.",
                              systemImage: "wifi.slash")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if !snapshot.violations.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Sandbox blocked this action (\(snapshot.violations.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.orange)
                            ForEach(snapshot.violations.suffix(3)) { v in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(v.operation) · \(v.pathSummary)")
                                        .font(.caption.weight(.medium))
                                    Text(v.detail)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }

                    if let profile = snapshot.profile {
                        DisclosureGroup("View Seatbelt Profile", isExpanded: $showProfile) {
                            ScrollView(.horizontal, showsIndicators: true) {
                                Text(profile.sbpl)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .frame(maxHeight: 160)
                        }
                        .accessibilityIdentifier("tabSettings.sandboxProfile")
                    }

                    Button {
                        Task { await runTest() }
                    } label: {
                        HStack {
                            Label(runningTest ? "Running Sandbox Test…" : "Run Sandbox Test",
                                  systemImage: "checkmark.shield")
                            Spacer()
                            if let report = testReport {
                                Text("\(report.passed ? "PASS" : "FAIL") · \(report.checks.filter(\.passed).count)/\(report.checks.count)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(report.passed ? .green : .orange)
                            }
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(runningTest)
                    .accessibilityIdentifier("tabSettings.sandboxTest")

                    if let report = testReport {
                        ForEach(report.checks) { check in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(check.passed ? .green : .orange)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(check.label).font(.caption.weight(.medium))
                                    Text(check.actualOutcome).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            } header: {
                Text("Seatbelt Sandbox")
            } footer: {
                Text("Default-deny macOS Seatbelt confines writes to this tab's workspace and blocks sensitive credential directories.")
            }
            .task { await load() }
        }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            snapshot = try await model.tabSandbox(id: session.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func updateMode(_ value: String) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            snapshot = try await model.updateTabSandbox(id: session.id, mode: value == "inherit" ? nil : value)
            error = nil
            await model.refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func runTest() async {
        guard !runningTest else { return }
        runningTest = true
        defer { runningTest = false }
        do {
            let mode = (snapshot?.effectiveMode == "workspace-write") ? "workspace-write" : "workspace-write-offline"
            testReport = try await model.runSandboxSelfTest(mode: mode)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
