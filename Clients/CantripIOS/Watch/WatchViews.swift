import SwiftUI

struct WatchRootView: View {
    @ObservedObject var model: WatchVoiceModel

    var body: some View {
        if !model.isSetUp {
            NavigationStack {
                WatchSetupView(model: model)
            }
        } else if model.faceModeEnabled {
            WatchFaceModeContainerView(model: model)
        } else {
            NavigationStack {
                WatchTalkView(model: model)
            }
        }
    }
}

struct WatchTalkView: View {
    @ObservedObject var model: WatchVoiceModel

    private var hasSurfaces: Bool { !model.surfaces.isEmpty }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 9) {
                    if hasSurfaces {
                        compactMascotHeader
                    } else {
                        heroMascotStage
                    }

                    if let fallback = model.duplexFallbackReason, !fallback.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text("Fallback: \(fallback)")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 2)
                            Button {
                                model.dismissFallbackBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if let feedback = model.surfaceFeedback, !feedback.isEmpty {
                        Text(feedback)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.cantripAccent.opacity(0.35), in: Capsule())
                            .transition(.opacity)
                    }

                    if let delegation = model.duplexDelegation, !delegation.isEmpty {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(delegation)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if model.needsSetupAgain {
                        Button("Set Up Again") { model.setUp() }
                            .disabled(model.isSettingUp)
                    }

                    if hasSurfaces {
                        VStack(spacing: 10) {
                            ForEach(model.surfaces) { surface in
                                WatchSurfaceCardView(
                                    surface: surface,
                                    isBusy: model.busySurfaceIDs.contains(surface.id),
                                    onApprove: { model.approveInput(requestID: $0) },
                                    onDeny: { model.denyInput(requestID: $0) },
                                    onSelectChoice: { sID, optID, reqID in
                                        model.selectChoice(surfaceID: sID, optionID: optID, requestID: reqID)
                                    },
                                    onToggle: { sID, actID, key, isOn in
                                        model.toggleControl(surfaceID: sID, actionID: actID, stateKey: key, isOn: isOn)
                                    },
                                    onStep: { sID, actID, key, value in
                                        model.stepControl(surfaceID: sID, actionID: actID, stateKey: key, value: value)
                                    },
                                    onInvokeAction: { sID, actID in
                                        model.invokeAction(surfaceID: sID, actionID: actID)
                                    },
                                    onDismiss: { model.dismissSurface(surfaceID: $0) },
                                    onVoiceReply: { model.micTapped() }
                                )
                                .id("surface-\(surface.id)")
                            }
                        }
                        .id("surfaces-top")
                    }

                    WatchConversation(transcript: model.transcript, reply: model.reply)
                        .id(WatchConversation.scrollID)
                }
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity)
                // Keep bottom bar clear of the last card/reply only when floating bar is active.
                .padding(.bottom, (!hasSurfaces && (model.phase == .speaking || model.isDuplexLive)) ? 44 : 8)
            }
            .onChange(of: model.surfaces.first?.id) { _, topID in
                guard let topID else { return }
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("surface-\(topID)", anchor: .top)
                }
            }
            .onChange(of: model.reply != nil) { _, hasReply in
                guard hasReply, !hasSurfaces else { return }
                withAnimation { proxy.scrollTo(WatchConversation.scrollID, anchor: .top) }
            }
        }
        .navigationTitle("Cantrip")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    WatchSettingsView(model: model)
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Settings")
            }
        }
    }

    /// Full Muse-style hero mascot when idle or conversing without active cards.
    private var heroMascotStage: some View {
        VStack(spacing: 6) {
            if model.isDuplexLive {
                duplexPill
            }
            Button(action: model.micTapped) {
                ZStack {
                    WatchMascotView(mood: model.mascotMood, level: model.level, size: 90)
                    if model.phase == .sending {
                        Circle()
                            .fill(Color.black.opacity(0.45))
                            .frame(width: 90, height: 90)
                        ProgressView()
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.phase == .sending)
            .accessibilityLabel(model.phase == .listening ? "Stop and send" : "Talk to Pip")
            .accessibilityHint("Starts or interrupts a voice conversation with Cantrip Home.")

            WatchStatusText(phase: model.phase, mood: model.mascotMood)

            if model.isDuplexLive {
                HStack(spacing: 10) {
                    Button(action: model.toggleDuplexMute) {
                        Image(systemName: model.duplexMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 32)
                            .background(
                                model.duplexMuted ? Color.orange : Color.white.opacity(0.16),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.duplexMuted ? "Unmute" : "Mute")

                    Button(role: .destructive, action: model.stopDuplex) {
                        Image(systemName: "phone.down.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 32)
                            .background(Color.red.opacity(0.88), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("End live duplex")
                }
                .padding(.top, 2)
            } else if model.phase == .speaking {
                Button(action: model.stopSpeaking) {
                    Label("Stop Speaking", systemImage: "speaker.slash.fill")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
        .padding(.top, 2)
    }

    /// Compact tappable Pip companion header whenever interactive cards are on screen so
    /// approvals, weather, and interactive micro-spaces get full unobscured screen real estate.
    private var compactMascotHeader: some View {
        HStack(spacing: 6) {
            Button(action: model.micTapped) {
                WatchMascotView(mood: model.mascotMood, level: model.level, size: 38)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.plain)
            .disabled(model.phase == .sending)
            .accessibilityLabel(model.phase == .listening ? "Stop and send" : "Talk to Pip")

            VStack(alignment: .leading, spacing: 1) {
                if model.isDuplexLive {
                    duplexPill
                }
                Text(compactStatusTitle)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(
                        model.hasPendingApproval ? Color.orange :
                            (model.phase.isFailure ? Color.orange : Color.primary)
                    )
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            Spacer(minLength: 2)
            if model.isDuplexLive {
                HStack(spacing: 5) {
                    Button(action: model.toggleDuplexMute) {
                        Image(systemName: model.duplexMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(
                                model.duplexMuted ? Color.orange : Color.white.opacity(0.16),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(model.duplexMuted ? "Unmute" : "Mute")

                    Button(role: .destructive, action: model.stopDuplex) {
                        Image(systemName: "phone.down.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.red.opacity(0.85), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("End live duplex")
                }
            } else {
                Button(action: model.micTapped) {
                    Image(systemName: model.phase == .listening ? "stop.fill" : "mic.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(
                            model.phase == .listening ? Color.red : Color.cantripAccent,
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(model.phase == .sending)
                .accessibilityLabel(model.phase == .listening ? "Stop listening" : "Talk")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var compactStatusTitle: String {
        if model.hasPendingApproval { return "Needs OK" }
        return model.phase == .ready ? "Pip Ready" : model.phase.title
    }

    private var duplexPill: some View {
        HStack(spacing: 4) {
            Circle().fill(Color.green).frame(width: 5, height: 5)
            Text(model.duplexAECActive ? "Live · AEC" : "Live")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.green)
                .lineLimit(1)
        }
    }
}

struct WatchConversation: View {
    static let scrollID = "conversation"
    let transcript: String?
    let reply: String?

    var body: some View {
        VStack(spacing: 8) {
            if let transcript {
                WatchMessageBlock(title: "You", text: transcript)
            }
            if let reply {
                WatchMessageBlock(title: "Pip", text: reply)
            }
        }
    }
}

struct WatchStatusText: View {
    let phase: WatchVoiceModel.Phase
    var mood: WatchMascotMood = .idle

    var body: some View {
        VStack(spacing: 2) {
            Text(phase == .ready ? mood.badgeText : phase.title)
                .font(phase.isFailure ? .footnote : .headline)
                .foregroundStyle(phase.isFailure ? Color.orange : Color.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(phase.isFailure ? "Error: \(phase.title)" : phase.title)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

struct WatchMessageBlock: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

struct WatchSetupView: View {
    @ObservedObject var model: WatchVoiceModel

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.title2)
                    .foregroundStyle(Color.cantripAccent)
                    .accessibilityHidden(true)
                Text("Talk to Cantrip Home")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("Your iPhone links this watch to the Mac it's paired with. Keep it nearby, with Cantrip paired to your Mac over Tailscale.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    model.setUp()
                } label: {
                    if model.isSettingUp {
                        ProgressView()
                            .accessibilityLabel("Setting up")
                    } else {
                        Text("Set up with your iPhone")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(.cantripAccent)
                .disabled(model.isSettingUp)
                if let error = model.setupError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle("Cantrip")
    }
}

struct WatchSettingsView: View {
    @ObservedObject var model: WatchVoiceModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WatchMascotOutfit.storageKey) private var outfitRaw = WatchMascotOutfit.starryPlush.rawValue

    var body: some View {
        List {
            Section {
                Toggle("Watch Face Mode", isOn: $model.faceModeEnabled)
                    .tint(.cantripAccent)
                Toggle("Speak fallback replies", isOn: $model.speakReplies)
                    .tint(.cantripAccent)
            } footer: {
                Text("To keep Pip frontmost up to 1 hr: Settings › General › Return to Clock › Cantrip › Custom › After 1 hour.")
            }
            Section("Familiar Full-Duplex") {
                HStack {
                    Text("Status")
                    Spacer()
                    Text(model.duplexReady ? "Ready" : "Offline")
                        .foregroundStyle(model.duplexReady ? .green : .secondary)
                }
                if let modelName = model.duplexModelName, !modelName.isEmpty {
                    Text(modelName)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let route = model.duplex.lastConnectedRoute {
                    Text("Last route: \(route == .tailnet ? "Tailscale" : "Internet (:10000)")")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let fallback = model.duplexFallbackReason, !fallback.isEmpty {
                    Text("Last fallback: \(fallback)")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let checkText = model.duplexCheckStatusText, !checkText.isEmpty {
                    Text(checkText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("Check Familiar Duplex") {
                    Task { await model.checkDuplexStatusNow() }
                }
            }
            Section("Mascot") {
                Picker("Outfit", selection: $outfitRaw) {
                    ForEach(WatchMascotOutfit.allCases) { outfit in
                        Text(outfit.title).tag(outfit.rawValue)
                    }
                }
            }
            if let configuration = model.configuration {
                Section("Mac") {
                    Text(configuration.serverName ?? configuration.tailnet.host ?? "Your Mac")
                    Text(configuration.internet == nil ? "Internet route off" : "Internet route on")
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Button {
                    model.setUp()
                } label: {
                    if model.isSettingUp {
                        ProgressView().accessibilityLabel("Setting up")
                    } else {
                        Text("Set Up Again")
                    }
                }
                .disabled(model.isSettingUp)
                if let error = model.setupError {
                    Text(error).font(.footnote).foregroundStyle(.orange)
                }
                Button("Forget This Mac", role: .destructive) {
                    model.forget()
                    dismiss()
                }
            } footer: {
                Text("To remove this watch from your Mac, use Cantrip on the Mac.")
            }
        }
        .navigationTitle("Settings")
    }
}
