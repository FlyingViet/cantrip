import SwiftUI

/// Voice mode, in the app's own shell under the shared header: the live duplex call (hardware echo
/// cancellation and the Studio's speech) with what it shows, or the on-device fallback.
struct FamiliarVoiceView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isTwoPane: Bool
    let onClose: () -> Void

    @StateObject private var duplex = DuplexVoiceController()
    @StateObject private var displays = FamiliarVoiceDisplays(timers: .shared)
    @StateObject private var fallbackVoice = VoiceController()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.familiarMascotName) private var mascotName
    @State private var lastSpokenMessageID: String?

    private var latestAssistantMessage: CantripRemoteMessage? {
        remote.selectedSession?.messages?.last(where: \.isAssistantReply)
    }

    private var latestUserText: String {
        if fallbackVoice.isListening { return fallbackVoice.partial }
        return remote.selectedSession?.messages?.last(where: { $0.role == "user" })?.text ?? ""
    }

    var body: some View {
        Group {
            if duplex.mode.isLiveDuplex {
                FamiliarLiveVoice(duplex: duplex, displays: displays, timers: displays.timers, remote: remote, isTwoPane: isTwoPane,
                                  onEnd: cleanupAndClose)
            } else {
                fallbackSurface.padding(16)
            }
        }
        .background(FamiliarDaylightSky())
        .task { await begin() }
        .onChange(of: remote.selectedSession?.isStreaming) { wasStreaming, isStreaming in
            guard duplex.mode.isFallback || store.activeAgentID != nil, wasStreaming == true, isStreaming == false else { return }
            speakLatestReplyIfNew()
        }
        // Hands are busy while a recipe or a timer is up: the screen stays on for the call.
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            FamiliarAppServices.shared.onYieldPhoneVoice = { cleanupAndClose() }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            FamiliarAppServices.shared.onYieldPhoneVoice = nil
            FamiliarAppServices.shared.releaseVoice(for: .phone)
            FamiliarTimers.shared.onChange = {}
            FamiliarTimers.shared.onFinish = { _ in }
            duplex.stop()
            fallbackVoice.handsFree = false
            fallbackVoice.stopListening(finalize: false)
            fallbackVoice.stopSpeaking()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.voice.screen")
    }

    private func begin() async {
        FamiliarAppServices.shared.claimVoice(for: .phone)
        configureFallbackCallbacks()
        if store.activeAgentID != nil {
            activateOnDeviceFallback()
            return
        }
        connectDisplays()
        #if DEBUG
        let script = FamiliarVoiceUITestScript.current
        if script != nil { duplex.skipAudioEngineForTests = true }
        #endif
        await duplex.start(remote: remote, systemHint: "Familiar personal voice assistant") {
            activateOnDeviceFallback()
        }
        #if DEBUG
        await script?.run(on: duplex)
        #endif
    }

    /// The call draws what the Mac shows, and keeps the Mac told about this device's timers.
    private func connectDisplays() {
        let (duplex, displays) = (duplex, displays)
        duplex.onScreenEvent = { [weak displays] in displays?.handle($0) }
        displays.send = { [weak duplex] in duplex?.sendScreenMessage($0) }
        let timers = displays.timers
        timers.onChange = { [weak duplex, weak timers] in
            if let timers { duplex?.sendScreenMessage(timers.snapshot) }
        }
        timers.onFinish = { [weak duplex] timer in
            var message: [String: Any] = ["type": "timer.finished", "id": timer.id, "duration": timer.duration]
            message["name"] = timer.name
            duplex?.sendScreenMessage(message)
        }
    }

    private var fallbackSurface: some View {
        let p = FamiliarPalette.of(colorScheme)
        return VStack(spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: duplex.mode == .checking ? "waveform" : "iphone").foregroundStyle(p.accent).accessibilityHidden(true)
                Text(fallbackNote).familiarFont(14).foregroundStyle(p.secondary)
                Spacer(minLength: 0)
            }
            if !latestUserText.isEmpty {
                Text(latestUserText).familiarFont(17).foregroundStyle(p.secondary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                } else {
                    VStack(spacing: 18) {
                        CantripMascotView(mood: fallbackMood, size: 132, showsBackground: false)
                        Text(fallbackStatusText).familiarFont(18, .medium).foregroundStyle(p.ink).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } controls: {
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
                        .foregroundStyle(fallbackVoice.isListening ? p.onAccent : p.ink)
                        .frame(width: 76, height: 76)
                        .background(fallbackVoice.isListening ? p.accent : p.rule, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!fallbackVoice.canAttemptListening || fallbackVoice.isPreparingRecognition)
                .accessibilityLabel(fallbackVoice.isListening ? "Stop listening" : "Talk to \(mascotName)")
                .accessibilityIdentifier("familiar.voice.mic")
            }
        }
    }

    private var fallbackNote: String {
        if let id = store.activeAgentID, let agent = remote.agents.first(where: { $0.id == id }) { return agent.name }
        if case .fallbackOnDevice(let reason) = duplex.mode, !reason.isEmpty { return reason }
        return duplex.mode == .checking ? "Connecting…" : "On-device voice"
    }

    private var fallbackMood: CantripMascotMood {
        if duplex.mode == .checking { return .idle }
        if fallbackVoice.isSpeaking { return .speaking }
        if remote.selectedSession?.isStreaming == true { return .thinking }
        return fallbackVoice.isListening ? .listening : .idle
    }

    private var fallbackStatusText: String {
        if duplex.mode == .checking { return "Connecting…" }
        if fallbackVoice.isSpeaking { return "Speaking — tap mic to interrupt" }
        if fallbackVoice.isPreparingRecognition { return fallbackVoice.recognitionStatusText ?? "Preparing speech…" }
        if remote.selectedSession?.isStreaming == true { return "\(mascotName) is thinking…" }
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
