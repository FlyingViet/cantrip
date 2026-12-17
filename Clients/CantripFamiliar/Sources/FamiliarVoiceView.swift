import SwiftUI

/// Full-screen voice mode for Familiar using the shared DuplexVoiceController (.voiceChat hardware
/// AEC + Studio MLX duplex worker) with automatic fallback to on-device VoiceController.
struct FamiliarVoiceView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let onClose: () -> Void

    @StateObject private var duplex = DuplexVoiceController()
    @StateObject private var fallbackVoice = VoiceController()
    @State private var lastSpokenMessageID: String?

    private var latestAssistantMessage: CantripRemoteMessage? {
        remote.selectedSession?.messages?.last(where: \.isAssistantReply)
    }

    private var latestUserText: String {
        if fallbackVoice.isListening { return fallbackVoice.partial }
        return remote.selectedSession?.messages?.last(where: { $0.role == "user" })?.text ?? ""
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.055, blue: 0.09), Color(red: 0.14, green: 0.10, blue: 0.22)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            if duplex.mode.isLiveDuplex {
                DuplexVoiceLiveSurface(duplex: duplex) {
                    cleanupAndClose()
                }
                .padding()
            } else {
                fallbackSurface
                    .padding()
            }
        }
        .preferredColorScheme(.dark)
        .task {
            configureFallbackCallbacks()
            if store.activeAgentID != nil {
                activateOnDeviceFallback()
                return
            }
            await duplex.start(remote: remote, systemHint: "Familiar personal voice assistant") {
                activateOnDeviceFallback()
            }
        }
        .onChange(of: remote.selectedSession?.isStreaming) { wasStreaming, isStreaming in
            guard duplex.mode.isFallback || store.activeAgentID != nil, wasStreaming == true, isStreaming == false else { return }
            speakLatestReplyIfNew()
        }
        .onDisappear {
            duplex.stop()
            fallbackVoice.handsFree = false
            fallbackVoice.stopListening(finalize: false)
            fallbackVoice.stopSpeaking()
        }
    }

    private var fallbackSurface: some View {
        VStack(spacing: 16) {
            HStack(spacing: 10) {
                if let id = store.activeAgentID, let agent = remote.agents.first(where: { $0.id == id }) {
                    Label(agent.name, systemImage: "mic").font(.headline)
                } else {
                    DuplexVoiceModeBadge(mode: duplex.mode, aecActive: duplex.hardwareAECActive)
                }
                Spacer()
                Button(action: cleanupAndClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Close voice mode")
                .accessibilityIdentifier("familiar.voice.close")
            }

            if case .fallbackOnDevice(let reason) = duplex.mode, !reason.isEmpty {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !latestUserText.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "quote.opening")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.top, 3)
                    Text(latestUserText)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(fallbackVoice.isListening ? 0.92 : 0.65))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            VoiceConversationLayout {
                if let reply = latestAssistantMessage?.presentedText, !reply.isEmpty {
                    let images = (latestAssistantMessage?.images ?? []).map {
                        remote.selectedSessionID.map($0.inSession) ?? $0
                    }
                    ScrollView {
                        ChatAssistantText(text: reply, images: images, remote: remote)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                    }
                    .defaultScrollAnchor(.bottom)
                    .environment(\.colorScheme, .dark)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 36))
                            .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                        Text(fallbackStatusText)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white.opacity(0.84))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } controls: {
                HStack(spacing: 18) {
                    Button {
                        if fallbackVoice.isSpeaking {
                            fallbackVoice.stopSpeaking()
                            fallbackVoice.startListening()
                        } else {
                            fallbackVoice.toggleListening()
                        }
                    } label: {
                        Image(systemName: fallbackVoice.isListening ? "mic.fill" : "mic")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 76, height: 76)
                            .background(fallbackVoice.isListening ? Color.red : Color.white.opacity(0.16), in: Circle())
                    }
                    .disabled(!fallbackVoice.canAttemptListening || fallbackVoice.isPreparingRecognition)
                    .accessibilityLabel(fallbackVoice.isListening ? "Stop listening" : "Talk to Familiar")
                    .accessibilityIdentifier("familiar.voice.mic")
                }
            }
        }
    }

    private var fallbackStatusText: String {
        if duplex.mode == .checking { return "Checking Studio duplex worker…" }
        if fallbackVoice.isSpeaking { return "Speaking — tap mic to interrupt" }
        if fallbackVoice.isPreparingRecognition { return fallbackVoice.recognitionStatusText ?? "Preparing speech…" }
        if remote.selectedSession?.isStreaming == true { return "Familiar is thinking…" }
        if fallbackVoice.isListening { return "Listening" }
        if let error = fallbackVoice.recognitionError, !error.isEmpty { return error }
        return "Tap the mic to talk"
    }

    private func configureFallbackCallbacks() {
        lastSpokenMessageID = latestAssistantMessage?.id
        let target = store.activeAgentID
        let server = remote.selectedServerID
        fallbackVoice.onFinalTranscript = { [weak remote] text in
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, let remote else { return }
            Task {
                guard remote.selectedServerID == server else { return }
                if let target {
                    guard remote.selectedSessionID == target else { return }
                    _ = await remote.send(cleaned, mode: .auto, sessionID: target)
                } else {
                    if !remote.isFamiliarSelected && !remote.isHomeSelected { await remote.selectFamiliar() }
                    _ = await remote.send(cleaned, mode: .auto, sessionID: remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID)
                }
            }
        }
    }

    private func activateOnDeviceFallback() {
        fallbackVoice.handsFree = true
        fallbackVoice.startListening()
    }

    private func speakLatestReplyIfNew() {
        guard let msg = latestAssistantMessage,
              msg.id != lastSpokenMessageID,
              !msg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lastSpokenMessageID = msg.id
        fallbackVoice.speak(msg.text)
    }

    private func cleanupAndClose() {
        duplex.stop()
        fallbackVoice.handsFree = false
        fallbackVoice.stopListening(finalize: false)
        fallbackVoice.stopSpeaking()
        onClose()
    }
}
