import MarkdownUI
import SwiftUI

// Shared full-duplex voice UI components used by BOTH CantripIOS (VoiceModeView) and
// CantripFamiliar (FamiliarVoiceView / FamiliarSettingsView) for consistent controls,
// mode badges, live delegation status, and iPhone / iPhone Duo layout parity.

/// Compact status pill distinguishing Live Local Duplex (Studio MLX) vs. On-Device Fallback.
struct DuplexVoiceModeBadge: View {
    let mode: DuplexVoiceController.Mode
    let aecActive: Bool

    private var label: String {
        switch mode {
        case .idle: return "Voice"
        case .checking: return "Checking Studio…"
        case .liveDuplex(let model):
            let short = model.isEmpty ? "Local Duplex" : model
            return aecActive ? "Live Duplex · \(short) · AEC" : "Live Duplex · \(short)"
        case .fallbackOnDevice:
            return "On-Device Fallback"
        }
    }

    private var tint: Color {
        switch mode {
        case .liveDuplex: return .green
        case .checking: return .orange
        case .fallbackOnDevice: return Color(red: 0.96, green: 0.76, blue: 0.42)
        case .idle: return .secondary
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(0.35), lineWidth: 1))
        .accessibilityIdentifier("duplex.mode.badge")
    }
}

/// Live progress pill shown while Cantrip Home executes a delegated tool/task in the background.
struct DuplexVoiceDelegationBanner: View {
    let delegation: DuplexVoiceController.ActiveDelegation

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .tint(Color(red: 0.96, green: 0.76, blue: 0.42))
            VStack(alignment: .leading, spacing: 2) {
                Text("Cantrip Home · \(delegation.status.capitalized)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                Text(delegation.detail)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color(red: 0.96, green: 0.76, blue: 0.42).opacity(0.35), lineWidth: 1)
        )
        .accessibilityIdentifier("duplex.delegation.banner")
    }
}

/// Shared live duplex conversation surface (used by both CantripIOS and Familiar when duplex is live).
struct DuplexVoiceLiveSurface: View {
    @ObservedObject var duplex: DuplexVoiceController
    let onClose: () -> Void
    @Environment(\.scenePhase) private var scenePhase

    private var statusText: String {
        if duplex.isAudioInterrupted { return "Audio interrupted — tap mic to resume" }
        if duplex.isMuted { return "Muted — tap mic to resume" }
        switch duplex.assistantState {
        case .speaking: return "Speaking — talk anytime to interrupt"
        case .thinking: return "Thinking…"
        case .listening:
            if duplex.capturedFrameCount == 0 {
                return "Starting microphone…"
            }
            return duplex.micLevel >= 0.008
                ? "Hearing you…"
                : "Listening (full duplex)"
        }
    }

    private var levelColor: Color {
        if duplex.isAudioInterrupted { return .orange }
        if duplex.isMuted { return .gray }
        switch duplex.assistantState {
        case .speaking: return .green
        case .thinking: return .orange
        case .listening: return Color(red: 0.42, green: 0.72, blue: 1.0)
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                DuplexVoiceModeBadge(mode: duplex.mode, aecActive: duplex.hardwareAECActive)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close voice mode")
                .accessibilityIdentifier("duplex.close")
            }

            if let delegation = duplex.activeDelegation {
                DuplexVoiceDelegationBanner(delegation: delegation)
            }

            if !duplex.userTranscript.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "quote.opening")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.top, 3)
                    Text(duplex.userTranscript)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VoiceConversationLayout {
                replyPanel
            } controls: {
                liveControls
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, duplex.mode.isLiveDuplex, duplex.isAudioInterrupted {
                duplex.resumeFromInterruption()
            }
        }
    }

    @ViewBuilder
    private var replyPanel: some View {
        let content = duplex.assistantTranscript.isEmpty
            ? (duplex.lastDelegationSummary ?? "")
            : duplex.assistantTranscript
        if !content.isEmpty {
            VStack(spacing: 10) {
                DuplexCompactActivityBar(
                    micLevel: duplex.micLevel,
                    playbackLevel: duplex.playbackLevel,
                    tint: levelColor,
                    isMuted: duplex.isMuted,
                    statusText: statusText
                )
                ScrollView {
                    Markdown(content)
                        .markdownTextStyle { ForegroundColor(.white.opacity(0.93)) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(18)
                }
                .defaultScrollAnchor(.bottom)
                .environment(\.colorScheme, .dark)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        } else {
            VStack(spacing: 14) {
                DuplexAudioLevelOrb(
                    micLevel: duplex.micLevel,
                    playbackLevel: duplex.playbackLevel,
                    tint: levelColor,
                    isMuted: duplex.isMuted
                )
                Text(statusText)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white.opacity(0.84))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var liveControls: some View {
        HStack(spacing: 18) {
            Button {
                duplex.toggleMute()
            } label: {
                Image(systemName: duplex.isMuted && !duplex.isAudioInterrupted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle((duplex.isMuted || duplex.isAudioInterrupted) ? .white : .black)
                    .frame(width: 60, height: 60)
                    .background(
                        duplex.isAudioInterrupted
                            ? Color.orange
                            : (duplex.isMuted ? Color.red.opacity(0.85) : Color.white),
                        in: Circle()
                    )
            }
            .accessibilityLabel(
                duplex.isAudioInterrupted
                    ? "Resume listening"
                    : (duplex.isMuted ? "Unmute microphone" : "Mute microphone")
            )
            .accessibilityIdentifier("duplex.mute")

            Button {
                duplex.triggerBargeIn()
            } label: {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 60)
                    .background(
                        duplex.assistantState == .speaking ? Color.orange : Color.white.opacity(0.14),
                        in: Circle()
                    )
            }
            .disabled(duplex.assistantState != .speaking)
            .accessibilityLabel("Interrupt speaker")
            .accessibilityIdentifier("duplex.bargeIn")

            Button(action: onClose) {
                Image(systemName: "phone.down.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 60, height: 60)
                    .background(Color.red, in: Circle())
            }
            .accessibilityLabel("End voice session")
            .accessibilityIdentifier("duplex.end")
        }
        .padding(.vertical, 6)
    }
}

private struct DuplexCompactActivityBar: View {
    let micLevel: Float
    let playbackLevel: Float
    let tint: Color
    let isMuted: Bool
    let statusText: String

    private var energy: CGFloat {
        isMuted ? 0 : CGFloat(min(1, max(micLevel, playbackLevel) * 6.0))
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.22))
                    .frame(width: 24 + energy * 10, height: 24 + energy * 10)
                Circle()
                    .fill(tint)
                    .frame(width: 10, height: 10)
            }
            .frame(width: 34, height: 34)
            Text(statusText)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.08), in: Capsule())
        .animation(.easeOut(duration: 0.08), value: energy)
    }
}

private struct DuplexAudioLevelOrb: View {
    let micLevel: Float
    let playbackLevel: Float
    let tint: Color
    let isMuted: Bool

    private var energy: CGFloat {
        isMuted ? 0 : CGFloat(min(1, max(micLevel, playbackLevel) * 6.0))
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.16))
                .frame(width: 112 + energy * 38, height: 112 + energy * 38)
            Circle()
                .fill(tint.opacity(0.32))
                .frame(width: 82 + energy * 20, height: 82 + energy * 20)
            Image(systemName: isMuted ? "mic.slash.fill" : "waveform")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white)
        }
        .animation(.easeOut(duration: 0.08), value: energy)
    }
}

/// Shared Settings section for configuring the Mac host's local Studio duplex worker URL,
/// Cantrip model option for the Full-Duplex Voice brain, and health check.
struct DuplexVoiceSettingsSection: View {
    @ObservedObject var remote: CantripRemoteModel

    @State private var enabled = false
    @State private var workerURL = ""
    @State private var brainModel = ""
    @State private var status: CantripDuplexVoiceStatus?
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var availableBrainChoices: [CantripDuplexBrainChoice] {
        let choices = status?.brainChoices ?? []
        if choices.isEmpty {
            return [CantripDuplexBrainChoice(id: "", label: "Fast tier (Cantrip default)", detail: status?.resolvedBrain)]
        }
        if !choices.contains(where: { $0.id == brainModel }) {
            return choices + [CantripDuplexBrainChoice(id: brainModel, label: brainModel)]
        }
        return choices
    }

    var body: some View {
        Section {
            Toggle("Local Full-Duplex Voice (Studio)", isOn: $enabled)
                .disabled(!remote.isConfigured || isSaving)

            TextField("https://your-studio.ts.net:8766", text: $workerURL)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .disabled(!remote.isConfigured || isSaving)

            if status?.brainChoices?.isEmpty == false || status?.resolvedBrain != nil {
                Picker("Voice Brain Model", selection: $brainModel) {
                    ForEach(availableBrainChoices) { choice in
                        Text(choice.detail.map { "\(choice.label) (\($0))" } ?? choice.label)
                            .tag(choice.id)
                    }
                }
                .disabled(!remote.isConfigured || isSaving)
                .accessibilityIdentifier("duplex.brainModel.picker")

                if let resolved = status?.resolvedBrain, !resolved.isEmpty {
                    LabeledContent("Active Brain", value: resolved)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button {
                    Task { await saveAndCheck() }
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Save & Check Worker")
                    }
                }
                .disabled(!remote.isConfigured || isSaving)

                Spacer()

                if let status {
                    Label(
                        status.reachable ? (status.model ?? "Reachable") : "Offline (fallback)",
                        systemImage: status.reachable ? "checkmark.circle.fill" : "waveform.path.ecg"
                    )
                    .font(.caption)
                    .foregroundStyle(status.reachable ? .green : .secondary)
                } else if isLoading {
                    ProgressView().controlSize(.small)
                }
            }

            if let note = errorMessage ?? status?.reason, !note.isEmpty {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(errorMessage != nil ? .orange : .secondary)
            }
        } header: {
            Text("Local Full-Duplex Voice")
        } footer: {
            Text("Streams audio only over your local network or Tailscale to your Studio worker, runs the voice brain on Cantrip's configured model options, and hands off tasks to Cantrip Home. Automatically falls back to on-device voice whenever the Studio worker is offline.")
        }
        .task {
            await loadStatus()
        }
    }

    private func loadStatus() async {
        guard remote.isConfigured else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let fetched = try await remote.fetchDuplexVoiceStatus(refresh: false)
            status = fetched
            enabled = fetched.enabled
            workerURL = fetched.workerURL ?? ""
            brainModel = fetched.brainModel ?? ""
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveAndCheck() async {
        guard remote.isConfigured else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            let updated = try await remote.updateDuplexVoiceConfig(
                enabled: enabled,
                workerURL: workerURL,
                brainModel: brainModel
            )
            status = updated
            workerURL = updated.workerURL ?? workerURL
            brainModel = updated.brainModel ?? brainModel
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
