import SwiftUI

struct WatchRootView: View {
    @ObservedObject var model: WatchVoiceModel

    var body: some View {
        if !model.isSetUp {
            NavigationStack {
                WatchSetupView(model: model)
            }
        } else if model.faceModeEnabled {
            WatchFaceModeContainerView(model: model, allowAlwaysOn: true)
        } else {
            WatchTalkView(model: model)
        }
    }
}

/// Full-screen Pip companion when Watch Face Mode (Always-On clock face) is toggled off.
struct WatchTalkView: View {
    @ObservedObject var model: WatchVoiceModel

    var body: some View {
        WatchFaceModeContainerView(model: model, allowAlwaysOn: false)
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
    @ObservedObject private var locationSharing = WatchLocationSharing.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WatchLocationSharing.enabledKey) private var shareLocation = false
    @AppStorage(WatchLocationSharing.preciseKey) private var preciseLocation = false

    var body: some View {
        List {
            Section {
                Toggle("Watch Face Mode", isOn: $model.faceModeEnabled)
                    .tint(.cantripAccent)
                Toggle("Pendant Always-On", isOn: $model.pendantAlwaysOnEnabled)
                    .tint(.cantripAccent)
                    .disabled(!model.faceModeEnabled)
                    .accessibilityIdentifier("watch.settings.pendantAlwaysOn")
                Toggle("Speak fallback replies", isOn: $model.speakReplies)
                    .tint(.cantripAccent)
            } footer: {
                Text("Pendant Always-On keeps \(model.mascotName) full-screen on pure black OLED with live voice status when dimmed. For pendant wear: Wrist Detection off, Wake Duration 70s, Always On › Show Apps, and Return to Clock › Cantrip › After 1 hour.")
            }
            Section {
                Toggle("Share location", isOn: $shareLocation)
                    .tint(.cantripAccent)
                    .accessibilityIdentifier("watch.settings.location.share")
                Toggle("Precise location", isOn: $preciseLocation)
                    .tint(.cantripAccent)
                    .disabled(!shareLocation)
                    .accessibilityIdentifier("watch.settings.location.precise")
                if shareLocation {
                    Text(WatchLocationSharing.statusText(locationSharing.state))
                        .font(.footnote)
                        .foregroundStyle(locationSharing.state == .denied ? Color.orange : Color.secondary)
                        .accessibilityIdentifier("watch.settings.location.status")
                }
            } header: {
                Text("Location")
            } footer: {
                Text("Off by default. Sends your watch's location (rounded to about 1 km unless Precise is on) only to your paired Mac with voice requests.")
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
                HStack {
                    Text("Name")
                    Spacer()
                    Text(model.mascotName)
                        .foregroundStyle(.secondary)
                }
                Picker(
                    "Look",
                    selection: Binding(
                        get: { model.mascotProfile.activeMascotID },
                        set: { model.selectMascot($0) }
                    )
                ) {
                    ForEach(model.mascotCatalog) { pack in
                        Text(pack.title).tag(pack.id)
                    }
                }
                Button("Sync Mascots from Mac") {
                    Task { await model.syncMascotsNow(force: true) }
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
        .onAppear { if shareLocation { locationSharing.settingsChanged() } }
        .onChange(of: shareLocation) { _, _ in locationSharing.settingsChanged() }
        .onChange(of: preciseLocation) { _, _ in locationSharing.settingsChanged() }
    }
}
