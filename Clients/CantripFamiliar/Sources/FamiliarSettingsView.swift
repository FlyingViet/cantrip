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
                            Text(remote.isConnected ? remote.routeLabel : (remote.isConfigured ? "Offline" : "Not paired"))
                                .font(.caption)
                                .foregroundStyle(remote.isConnected ? .green : .secondary)
                        }
                    }
                }

                Section("Atmosphere Appearance") {
                    Picker("Theme", selection: Binding(
                        get: { UserDefaults.standard.string(forKey: "familiar.appearance") ?? "dark" },
                        set: { UserDefaults.standard.set($0, forKey: "familiar.appearance") }
                    )) {
                        Text("Atmosphere Dark").tag("dark")
                        Text("Atmosphere Light").tag("light")
                        Text("Match System").tag("system")
                    }
                    .pickerStyle(.segmented)
                }

                Section("Companion") {
                    NavigationLink {
                        CantripMascotCustomizationView(embedded: true)
                    } label: {
                        HStack(spacing: 12) {
                            CantripMascotView(mood: .idle, size: 36, frameTime: 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Mascot & Name")
                                Text(remote.hostMascot.profile.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("familiar.settings.mascot")
                }

                FamiliarNotificationSettingsSection(remote: remote)

                Section("Automation & Safety") {
                    NavigationLink {
                        SettingsHooksPage(remote: remote)
                    } label: {
                        Label("Cantrip Hooks", systemImage: "bolt.shield")
                    }
                    .accessibilityIdentifier("familiar.settings.hooks")
                    NavigationLink {
                        SettingsAgentPolicyPage(remote: remote)
                    } label: {
                        Label("Agent Policy", systemImage: "checkmark.shield")
                    }
                    .accessibilityIdentifier("familiar.settings.policy")
                }

                CantripLocationSettingsSection(
                    remote: remote,
                    appName: "Familiar",
                    showHeader: true,
                    splitStatusSection: false
                )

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

/// Opt-in APNs push controls for Familiar (`com.itzhoang.cantrip.familiar`), kept strictly
/// separate from Cantrip Agent notifications and badges.
struct FamiliarNotificationSettingsSection: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject private var notifications = CantripNotifications.shared
    @State private var busy = false
    @State private var status: String?

    private var visibleStatus: String? {
        status ?? remote.notificationStatus ?? notifications.registrationError
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { notifications.isEnabled(serverID: remote.selectedServerID) },
                set: update
            )) {
                Label("Push notifications", systemImage: "bell.badge")
            }
            .disabled(busy || remote.isUpdatingNotifications || remote.selectedServerID == nil)
            .accessibilityIdentifier("familiar.settings.notifications.toggle")

            if busy {
                ProgressView("Updating notifications…")
            }

            if notifications.isPending(serverID: remote.selectedServerID), !busy {
                Text("Registration is not confirmed on the Mac yet. Retry enabling, or cancel the pending registration.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Cancel pending registration") { update(false) }
                    .disabled(remote.isUpdatingNotifications)
            }

            if let message = visibleStatus {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("familiar.settings.notifications.status")
            }

            Button("Check notification setup") {
                busy = true
                Task {
                    do {
                        let result = try await remote.completionNotificationStatus()
                        if result.configured && result.supportsTopics != true {
                            status = "Update and reopen Cantrip on the Mac to enable Familiar notifications."
                        } else {
                            status = result.lastDeliveryError ?? result.message
                        }
                    } catch {
                        status = error.localizedDescription
                    }
                    busy = false
                }
            }
            .disabled(busy || remote.isUpdatingNotifications || remote.selectedServerID == nil)
            .accessibilityIdentifier("familiar.settings.notifications.check")

            Button("iOS notification settings") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Alerts for finished Familiar replies, Bitwarden/policy approvals, and urgent Scout suggestions. Approvals and private replies use generic wording so secrets, prompts, mail, and finances never go through Apple push. Separate from Cantrip Agent alerts and badges.")
        }
        .onChange(of: remote.selectedServerID) { _, _ in status = nil }
        .onChange(of: visibleStatus) { _, value in
            if let value { UIAccessibility.post(notification: .announcement, argument: value) }
        }
    }

    private func update(_ enable: Bool) {
        busy = true
        Task {
            do {
                try await remote.setCompletionNotifications(enabled: enable)
                status = enable ? "Familiar alerts are enabled for this Mac." : "Familiar alerts are off."
            } catch {
                status = error.localizedDescription
            }
            busy = false
        }
    }
}
