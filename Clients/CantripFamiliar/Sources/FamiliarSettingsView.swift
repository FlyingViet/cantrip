import SwiftUI

/// Settings sheet for Familiar: Mac pairing/switching (reusing Cantrip's SettingsMacsPage),
/// Proactive Scout controls (enable, cadence, quiet hours, daily push cap, Focus Goals, Muted Topics).
struct FamiliarSettingsView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @Environment(\.dismiss) private var dismiss
    @State private var draftConfig: CantripSuggestionConfig = .init()
    @State private var newGoalText = ""
    @State private var loadedConfig = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Connected Mac") {
                    NavigationLink {
                        SettingsMacsPage(env: env, remote: remote)
                    } label: {
                        HStack {
                            Label(remote.servers.selected?.name ?? "Pair a Mac", systemImage: "desktopcomputer")
                            Spacer()
                            Text(remote.isConnected ? "Connected" : (remote.isConfigured ? "Offline" : "Not paired"))
                                .font(.caption)
                                .foregroundStyle(remote.isConnected ? .green : .secondary)
                        }
                    }
                }

                DuplexVoiceSettingsSection(remote: remote)

                Section {
                    Toggle("Enable Proactive Scout", isOn: $draftConfig.enabled)

                    Picker("Check every", selection: $draftConfig.intervalMinutes) {
                        Text("15 minutes").tag(15)
                        Text("30 minutes").tag(30)
                        Text("1 hour").tag(60)
                        Text("2 hours").tag(120)
                        Text("4 hours").tag(240)
                    }
                    .disabled(!draftConfig.enabled)

                    Stepper("Daily push limit: \(draftConfig.dailyPushLimit)", value: $draftConfig.dailyPushLimit, in: 0...10)

                    HStack {
                        Text("Quiet hours")
                        Spacer()
                        Picker("From", selection: $draftConfig.quietHoursStart) {
                            ForEach(0..<24, id: \.self) { h in Text(hourLabel(h)).tag(h) }
                        }
                        .labelsHidden()
                        Text("to").foregroundStyle(.secondary)
                        Picker("Until", selection: $draftConfig.quietHoursEnd) {
                            ForEach(0..<24, id: \.self) { h in Text(hourLabel(h)).tag(h) }
                        }
                        .labelsHidden()
                    }

                    Button {
                        Task { await store.runScoutNow() }
                    } label: {
                        HStack {
                            Label(store.scoutRunning ? "Scanning now…" : "Run Scout Now", systemImage: "sparkle.magnifyingglass")
                            Spacer()
                            if store.scoutRunning { ProgressView().controlSize(.small) }
                        }
                    }
                    .disabled(store.scoutRunning || !remote.isConnected)
                } header: {
                    Text("Proactive Scout")
                } footer: {
                    Text("Scout follows Cantrip's Privacy Gate and Agent Policy on your Mac. High-urgency private suggestions send a redacted alert with no private details.")
                }

                Section {
                    ForEach(draftConfig.focusGoals, id: \.self) { goal in
                        HStack {
                            Text(goal)
                            Spacer()
                            Button(role: .destructive) {
                                draftConfig.focusGoals.removeAll { $0 == goal }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    HStack {
                        TextField("Add a goal (e.g. upcoming trips, bills)", text: $newGoalText)
                        Button("Add") {
                            let trimmed = newGoalText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty, !draftConfig.focusGoals.contains(trimmed) else { return }
                            draftConfig.focusGoals.append(trimmed)
                            newGoalText = ""
                        }
                        .disabled(newGoalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .familiarKeepKeyboardOnTap()
                } header: {
                    Text("Focus Goals")
                } footer: {
                    Text("Tell Familiar what to keep an eye on so proactive suggestions stay relevant.")
                }

                if !store.suppressedTopics.isEmpty {
                    Section("Muted & Cooldown Topics") {
                        ForEach(store.suppressedTopics) { topic in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(topic.topicKey)
                                        .font(.subheadline)
                                    Text(topic.permanent ? "Muted permanently" : "Cooling down")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Unmute") {
                                    Task { await store.unmuteTopic(topic.topicKey) }
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Familiar Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            await store.saveSuggestionConfig(draftConfig)
                            dismiss()
                        }
                    }
                    .disabled(draftConfig == store.suggestionConfig)
                }
            }
            .onAppear {
                if !loadedConfig {
                    draftConfig = store.suggestionConfig
                    loadedConfig = true
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationSizing(.page)
        .familiarDismissKeyboardOnTap()
    }

    private func hourLabel(_ hour: Int) -> String {
        let normalized = ((hour % 24) + 24) % 24
        if normalized == 0 { return "12 AM" }
        if normalized < 12 { return "\(normalized) AM" }
        if normalized == 12 { return "12 PM" }
        return "\(normalized - 12) PM"
    }
}
