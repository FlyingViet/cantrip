import SwiftUI

/// Settings › Voice & Alerts › Voice engine, with Phonon chosen: its download, its voices, delete.
struct PhononVoiceSections: View {
    @ObservedObject var engine: PhononVoiceEngine = .shared
    @AppStorage("hermes.phononVoice") private var voiceID = PhononVoiceEngine.voices[0].id
    @State private var confirmingDelete = false

    static let downloadSize = ByteCountFormatter.string(fromByteCount: PhononModelFiles.totalBytes, countStyle: .file)

    var body: some View {
        Section("Model") {
            state
            if engine.failure != nil {
                Label("Phonon stopped working, so replies use the system voice. Tap a voice to try it again.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.footnote)
            }
        }
        Section {
            ForEach(PhononVoiceEngine.voices) { voice in
                Button { choose(voice) } label: { row(voice) }
                    .tint(.primary)
                    .accessibilityIdentifier("voice.phonon.\(voice.name.lowercased())")
                    .accessibilityAddTraits(voiceID == voice.id ? .isSelected : [])
                    .accessibilityValue(isPlaying(voice) ? "Playing" : "")
            }
        } header: {
            Text("Voices")
        } footer: {
            Text(engine.model == .ready ? "Tap a voice to select it and hear a sample. Made by Gradium, Apache 2.0."
                                        : "Download the model to hear a sample. Made by Gradium, Apache 2.0.")
        }
        if engine.model == .ready {
            Section {
                Button("Delete model…", role: .destructive) { confirmingDelete = true }
                    .accessibilityIdentifier("voice.phonon.delete")
                    .confirmationDialog("Delete the Phonon voice model?", isPresented: $confirmingDelete,
                                        titleVisibility: .visible) {
                        Button("Delete model", role: .destructive) { engine.deleteModel() }
                        Button("Cancel", role: .cancel) {}
                    }
            } footer: {
                Text("Frees \(Self.downloadSize). Replies use the system voice until you download it again.")
            }
        }
    }

    @ViewBuilder private var state: some View {
        switch engine.model {
        case .idle:
            Button("Download model (\(Self.downloadSize))", systemImage: "arrow.down.circle") { engine.downloadModel() }
                .accessibilityIdentifier("voice.phonon.download")
        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Downloading…") { Text("\(Int(fraction * 100))%").monospacedDigit() }
                ProgressView(value: fraction)
            }
            Button("Cancel", role: .destructive) { engine.cancelDownload() }
        case .preparing:
            HStack(spacing: 10) {
                ProgressView()
                Text("Preparing it for this device…")
            }
        case .ready:
            Label("Model ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            Button("Retry download") { engine.downloadModel() }
        }
    }

    private func isPlaying(_ voice: PhononVoiceEngine.Voice) -> Bool { engine.speaking && voiceID == voice.id }

    private func choose(_ voice: PhononVoiceEngine.Voice) {
        voiceID = voice.id
        if engine.model == .ready { engine.preview() }
    }

    private func row(_ voice: PhononVoiceEngine.Voice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: voiceID == voice.id ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(voiceID == voice.id ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(voice.name)
                Text(voice.blurb).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: isPlaying(voice) ? "waveform" : "play.circle").foregroundStyle(.secondary)
        }
    }
}
