import SwiftUI

enum CantripMainTabGateDisplay {
    static func icon(for gate: CantripMainTabGateSnapshot) -> String {
        switch gate.status {
        case "passed": return "checkmark.seal.fill"
        case "failed": return "xmark.seal.fill"
        case "blocked": return "exclamationmark.shield.fill"
        case "running", "fixing": return "arrow.triangle.2.circlepath"
        default: return gate.enabled ? "checkmark.seal" : "seal"
        }
    }

    static func shortLabel(for gate: CantripMainTabGateSnapshot) -> String {
        switch gate.status {
        case "passed": return "Gate"
        case "failed": return "Fail"
        case "blocked": return "Held"
        case "running": return "Gate…"
        case "fixing": return "Fix \(max(1, gate.autoFixAttempt))/\(max(1, gate.maxAutoFixTurns))"
        default: return gate.enabled ? "Gate" : "Gate"
        }
    }

    static func fullLabel(for gate: CantripMainTabGateSnapshot) -> String {
        switch gate.status {
        case "passed": return "Gate · Passed"
        case "failed": return "Gate · Failed"
        case "blocked": return "Gate · Blocked"
        case "running": return "Gate · Checking…"
        case "fixing": return "Gate · Auto-fix \(max(1, gate.autoFixAttempt))/\(max(1, gate.maxAutoFixTurns))"
        default: return gate.enabled ? "Gate · On" : "Gate · Off"
        }
    }

    /// High-contrast tints calibrated specifically for the permanently dark `#23252A` composer bar
    /// (`CantripHomeTheme.composerSurface`), achieving >= 5.5:1 WCAG AA contrast in both system modes.
    static func composerAccentColor(for gate: CantripMainTabGateSnapshot) -> Color {
        switch gate.status {
        case "passed":
            return Color(red: 0.44, green: 0.90, blue: 0.58)
        case "failed":
            return Color(red: 1.0, green: 0.52, blue: 0.52)
        case "blocked", "fixing", "running":
            return Color(red: 1.0, green: 0.80, blue: 0.38)
        default:
            return gate.enabled
                ? Color(red: 0.52, green: 0.78, blue: 1.0)
                : Color(red: 0.78, green: 0.81, blue: 0.86)
        }
    }

    static func accentColor(for gate: CantripMainTabGateSnapshot, colorScheme: ColorScheme) -> Color {
        switch gate.status {
        case "passed":
            return colorScheme == .light
                ? Color(red: 0.08, green: 0.45, blue: 0.22)
                : Color(red: 0.40, green: 0.85, blue: 0.55)
        case "failed":
            return colorScheme == .light
                ? Color(red: 0.72, green: 0.14, blue: 0.14)
                : Color(red: 0.98, green: 0.46, blue: 0.46)
        case "blocked", "fixing", "running":
            return colorScheme == .light
                ? Color(red: 0.66, green: 0.36, blue: 0.02)
                : Color(red: 0.96, green: 0.72, blue: 0.30)
        default:
            if gate.enabled {
                return colorScheme == .light
                    ? Color(red: 0.08, green: 0.36, blue: 0.78)
                    : Color(red: 0.48, green: 0.72, blue: 1.0)
            }
            return .secondary
        }
    }
}

/// Compact WCAG-compliant main-tab post-turn gate status chip beside the composer Sandbox chip.
/// Uses dark-surface calibrated tints over `#23252A` and 44 pt hit target on iOS (28 pt on macOS).
struct CantripComposerGateChip: View {
    let gate: CantripMainTabGateSnapshot
    let isCompact: Bool
    let isDisabled: Bool
    let action: () -> Void

    private var touchMinHeight: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 28
        #endif
    }

    var body: some View {
        let tint = CantripMainTabGateDisplay.composerAccentColor(for: gate)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: CantripMainTabGateDisplay.icon(for: gate))
                    .font(.caption.weight(.semibold))
                Text(isCompact
                     ? CantripMainTabGateDisplay.shortLabel(for: gate)
                     : CantripMainTabGateDisplay.fullLabel(for: gate))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .padding(.horizontal, isCompact ? 8 : 10)
            .padding(.vertical, 5)
            .background(tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.36), lineWidth: 1))
            .frame(minHeight: touchMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(CantripMainTabGateDisplay.fullLabel(for: gate))
        .accessibilityHint("Configure or run this tab's post-turn verification gate")
        .accessibilityIdentifier("composer.mainTabGateChip")
    }
}

/// Unified compact Safety chip (Sandbox + Post-Turn Gate) used on narrow / folded iPhone Duo
/// composers so controls stay uncluttered while preserving full 44 pt iOS touch targets.
struct CantripComposerSafetyChip: View {
    let sandboxMode: String
    let gate: CantripMainTabGateSnapshot
    let isDisabled: Bool
    let action: () -> Void

    private var touchMinHeight: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 28
        #endif
    }

    private var tint: Color {
        if gate.status == "failed" || gate.status == "blocked" || gate.status == "fixing" || gate.status == "running" {
            return CantripMainTabGateDisplay.composerAccentColor(for: gate)
        }
        switch sandboxMode {
        case "workspace-write-offline": return Color(red: 0.64, green: 0.70, blue: 1.0)
        case "workspace-write": return Color(red: 0.52, green: 0.78, blue: 1.0)
        default: return CantripMainTabGateDisplay.composerAccentColor(for: gate)
        }
    }

    private var labelText: String {
        if gate.status == "failed" || gate.status == "blocked" || gate.status == "fixing" || gate.status == "running" {
            return CantripMainTabGateDisplay.shortLabel(for: gate)
        }
        if sandboxMode == "off" {
            return CantripMainTabGateDisplay.shortLabel(for: gate)
        }
        return CantripSandboxDisplay.shortLabel(for: sandboxMode)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: CantripSandboxDisplay.icon(for: sandboxMode))
                    .font(.caption.weight(.semibold))
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: CantripMainTabGateDisplay.icon(for: gate))
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(tint.opacity(0.18), in: Capsule())
            .overlay(Capsule().strokeBorder(tint.opacity(0.36), lineWidth: 1))
            .frame(minHeight: touchMinHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel("Safety: \(CantripSandboxDisplay.fullLabel(for: sandboxMode)), \(CantripMainTabGateDisplay.fullLabel(for: gate))")
        .accessibilityHint("Configure workspace sandbox and post-turn verification gate")
        .accessibilityIdentifier("composer.safetyChip")
    }
}

/// Form section embedded inside Tab Settings (`CantripModelSettingsView`) for configuring and
/// running `.cantrip/gate.json` post-turn verification on main coding Project Tabs.
struct CantripTabMainGateSection: View {
    @ObservedObject var model: CantripRemoteModel
    let session: CantripRemoteSession

    @State private var liveGate: CantripMainTabGateSnapshot?
    @State private var saving = false
    @State private var running = false
    @State private var errorMessage: String?
    @Environment(\.colorScheme) private var colorScheme

    private enum OverrideChoice: String, CaseIterable, Identifiable {
        case inherit
        case on
        case off
        var id: String { rawValue }
        var label: String {
            switch self {
            case .inherit: return "Repo default"
            case .on: return "On"
            case .off: return "Off"
            }
        }
    }

    private var gate: CantripMainTabGateSnapshot? {
        liveGate
            ?? model.sessions.first(where: { $0.id == session.id })?.mainTabGate
            ?? session.mainTabGate
    }

    var body: some View {
        if session.supportsMainTabGate == true, let gate {
            Section {
                Picker("Post-turn verification", selection: overrideBinding(for: gate)) {
                    ForEach(OverrideChoice.allCases) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .disabled(saving || running)
                .accessibilityIdentifier("tabSettings.mainTabGateMode")

                if gate.enabled {
                    Toggle("Bounded auto-fix (max \(max(1, gate.maxAutoFixTurns)))", isOn: autoFixBinding(for: gate))
                        .disabled(saving || running)
                        .accessibilityIdentifier("tabSettings.mainTabGateAutoFix")
                }

                statusRow(gate)

                if let summary = gate.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let output = gate.compactedOutput, !output.isEmpty,
                   gate.status == "failed" || gate.status == "blocked" || gate.status == "fixing" {
                    ScrollView(.vertical) {
                        Text(output)
                            .font(.caption2.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 140)
                    .padding(8)
                    .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }

                if gate.hasRepoConfig {
                    Button {
                        Task { await triggerManualRun() }
                    } label: {
                        HStack(spacing: 8) {
                            if running || gate.status == "running" {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "play.fill")
                            }
                            Text(running ? "Running Gate…" : "Run Gate Now")
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .disabled(saving || running || session.isStreaming)
                    .accessibilityIdentifier("tabSettings.mainTabGateRunNow")
                }

                if let errorMessage {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMessage)
                            .foregroundStyle(.primary)
                    }
                    .font(.caption)
                }
            } header: {
                Text("Post-Turn Verification Gate")
            } footer: {
                Text(footerText(for: gate))
            }
        }
    }

    private func statusRow(_ gate: CantripMainTabGateSnapshot) -> some View {
        let tint = CantripMainTabGateDisplay.accentColor(for: gate, colorScheme: colorScheme)
        return HStack(spacing: 8) {
            Label(CantripMainTabGateDisplay.fullLabel(for: gate), systemImage: CantripMainTabGateDisplay.icon(for: gate))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(tint)
            Spacer()
            if let label = gate.gateLabel, !label.isEmpty {
                Text(label)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func footerText(for gate: CantripMainTabGateSnapshot) -> String {
        if !gate.hasRepoConfig {
            return "Add .cantrip/gate.json (or a Makefile check target) in this repository to enable automatic post-turn verification."
        }
        return "Runs .cantrip/gate.json inside Seatbelt after file-mutating turns with compacted failure summaries, anti-tamper checks, and Agent Policy verification."
    }

    private func overrideBinding(for gate: CantripMainTabGateSnapshot) -> Binding<OverrideChoice> {
        Binding(
            get: {
                switch gate.tabOverride {
                case .some(true): return .on
                case .some(false): return .off
                case .none: return .inherit
                }
            },
            set: { next in
                let val: Bool? = next == .inherit ? nil : (next == .on)
                Task { await saveOverride(hasEnabledKey: true, enabled: val, hasAutoFixKey: false, autoFix: nil) }
            }
        )
    }

    private func autoFixBinding(for gate: CantripMainTabGateSnapshot) -> Binding<Bool> {
        Binding(
            get: { gate.autoFixEnabled },
            set: { next in
                Task { await saveOverride(hasEnabledKey: false, enabled: nil, hasAutoFixKey: true, autoFix: next) }
            }
        )
    }

    private func saveOverride(
        hasEnabledKey: Bool,
        enabled: Bool?,
        hasAutoFixKey: Bool,
        autoFix: Bool?
    ) async {
        saving = true
        errorMessage = nil
        defer { saving = false }
        do {
            let updated = try await model.updateMainTabGate(
                sessionID: session.id,
                hasEnabledKey: hasEnabledKey,
                enabled: enabled,
                hasAutoFixKey: hasAutoFixKey,
                autoFix: autoFix
            )
            liveGate = updated.mainTabGate
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func triggerManualRun() async {
        running = true
        errorMessage = nil
        defer { running = false }
        do {
            liveGate = try await model.runMainTabGate(sessionID: session.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
