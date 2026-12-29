import SwiftUI
import AVFoundation

/// Settings › Voice & Alerts: Full-Duplex Voice (combining native Studio worker status with
/// projected `models/duplexVoice` brain picker — deduplicated so it never appears twice),
/// speech recognition, dictation vocabulary, reply voice, and (on iOS) push notifications and Live Activities.
struct SettingsVoiceAlertsPage: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    let voice: VoiceController
    var focus: SettingsNavigationFocus? = nil
    @Environment(\.cantripSettings) private var macSettings
    @ObservedObject private var parakeet = ParakeetSpeechEngine.shared
    @AppStorage("hermes.sttEngine") private var sttEngine = SpeechInputEngine.parakeet.rawValue
    @AppStorage("hermes.voicePause") private var voicePause = 2.5
    @AppStorage("hermes.voiceEngine") private var voiceEngine = "system"

    private var projectedVoiceSections: [SettingsProjection.ProjectedSection] {
        // Deduplicate against native DuplexVoiceSettingsSection (which already renders enabled/workerURL/brainModel);
        // project only non-duplicated extra wire fields (e.g. `duplexVoiceEffort`) when present.
        let raw = SettingsProjection.project(macSettings?.manifest)[.voice]?.primary ?? []
        let nativeHandledKeys: Set<String> = ["duplexVoiceEnabled", "duplexVoiceWorkerURL", "duplexVoiceModel"]
        return raw.compactMap { item in
            let extraFields = item.section.fields.filter { !nativeHandledKeys.contains($0.key) }
            guard !extraFields.isEmpty else { return nil }
            let filteredSection = CantripSettingsManifest.Section(
                id: item.section.id,
                title: "Voice brain tuning",
                footer: item.section.footer,
                link: item.section.link,
                summary: item.section.summary,
                scopeLabel: item.section.scopeLabel,
                fields: extraFields
            )
            return SettingsProjection.ProjectedSection(
                id: item.id,
                wirePageID: item.wirePageID,
                wireSectionID: item.wireSectionID,
                destination: item.destination,
                isAdvanced: item.isAdvanced,
                scope: item.scope,
                section: filteredSection
            )
        }
    }

    var body: some View {
        Form {
            // 1. Unified Full-Duplex Voice (This Mac)
            DuplexVoiceSettingsSection(remote: remote)
            SettingsProjectedManifestSections(
                destination: .voice,
                sections: projectedVoiceSections,
                macName: remote.macName,
                showScopeBadges: true,
                highlightedFieldKey: focus?.fieldKey,
                focus: focus
            )

            // 2. On-device Speech Recognition, Dictation, and Reply Voice (This device)
            speechRecognition
            DictationSettingsSection(remote: remote)
            replyVoice

            // 3. Notifications & Live Activities (This device — iOS only; CantripNotificationSettingsSection
            // already includes CantripLiveStatusSettingsSection so it is not duplicated here).
            #if os(iOS)
            CantripNotificationSettingsSection(remote: remote)
            #endif
        }
        .formStyle(.grouped)
        .settingsProjectedNavigation(
            destination: .voice,
            sections: projectedVoiceSections,
            macName: remote.macName,
            showScopeBadges: true,
            focus: focus
        )
        .navigationTitle(SettingsDestination.voice.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var speechRecognition: some View {
        Section {
            Picker("Engine", selection: $sttEngine) {
                ForEach(SpeechInputEngine.allCases) { engine in
                    Text(engine.title).tag(engine.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: sttEngine) { _, _ in voice.refreshAuthorizationStatusIfChecked() }
            if sttEngine == SpeechInputEngine.parakeet.rawValue {
                ParakeetStateRow(state: parakeet.state)
                switch parakeet.state {
                case .idle, .cached, .failed:
                    Button(parakeet.isPrepared ? "Load Parakeet" : "Download Parakeet",
                           systemImage: "waveform.badge.magnifyingglass", action: prepareParakeet)
                case .preparing, .ready:
                    EmptyView()
                }
            }
        } header: {
            SettingsScopedSectionHeader(title: "Speech recognition", scope: .thisDevice, macName: remote.macName)
        } footer: {
            Text("Parakeet runs entirely on this device and answers fastest; it needs a one-time download. Apple Speech needs no download.")
        }
    }

    private var replyVoice: some View {
        Section {
            NavigationLink {
                QwenVoiceSettingsView()
                    .settingsBack(to: SettingsDestination.voice.title)
            } label: {
                LabeledContent {
                    Text(voiceEngineName)
                } label: {
                    Label("Voice engine", systemImage: "waveform")
                }
            }
            NavigationLink {
                VoiceListView(env: env, voice: voice)
                    .settingsBack(to: SettingsDestination.voice.title)
            } label: {
                LabeledContent {
                    Text(currentVoiceName)
                } label: {
                    Label("Reply voice", systemImage: "speaker.wave.2")
                }
            }
            .disabled(voiceEngineName != "System")
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent {
                    Text(String(format: "%.1fs", voicePause)).monospacedDigit()
                } label: {
                    Label("Pause before sending", systemImage: "timer")
                }
                Slider(value: $voicePause, in: 1.5...5.0, step: 0.5)
                    .accessibilityLabel("Pause before sending")
                    .accessibilityValue(String(format: "%.1f seconds", voicePause))
            }
        } header: {
            SettingsScopedSectionHeader(title: "Replies", scope: .thisDevice, macName: remote.macName)
        } footer: {
            Text("How long to wait after you stop talking before sending. Raise it if a thinking or breathing pause sends your message too early.")
        }
    }

    private var voiceEngineName: String {
        switch voiceEngine {
        case PhononVoiceEngine.engineID where PhononVoiceEngine.isOffered: "Phonon (Neural)"
        case "qwen": "Qwen3 (Neural)"
        default: "System"
        }
    }

    private var currentVoiceName: String {
        guard !env.voiceId.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: env.voiceId) else { return "Default" }
        return voice.name
    }

    private func prepareParakeet() {
        Task {
            do {
                await QwenVoiceEngine.shared.releaseMemory()
                try await ParakeetSpeechEngine.shared.prepareIfNeeded()
            } catch {
                // The engine publishes the actionable error in its state row.
            }
        }
    }
}

typealias SettingsVoicePage = SettingsVoiceAlertsPage

/// Parakeet's download and load state.
struct ParakeetStateRow: View {
    let state: ParakeetSpeechEngine.ModelState

    var body: some View {
        switch state {
        case .idle:
            Label("Model not downloaded", systemImage: "arrow.down.circle").foregroundStyle(.secondary)
        case .cached:
            Label("Model downloaded", systemImage: "checkmark.circle").foregroundStyle(.green)
        case .ready:
            Label("Parakeet ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .preparing(let progress, let phase):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(phase)
                    Spacer()
                    Text("\(Int(progress * 100))%").foregroundStyle(.secondary).monospacedDigit()
                }
                ProgressView(value: progress)
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.red)
        }
    }
}

/// Settings › General: Mascot & reply steps (`This device`), separate App Version and Mac Host
/// Version rows, Update Cantrip on `<Mac>`, plus projected Mac app interface, startup/background
/// engine, and CLI installation (`This Mac`).
struct SettingsGeneralPage: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    var focus: SettingsNavigationFocus? = nil
    @Environment(\.cantripSettings) private var macSettings
    @AppStorage("hermes.showSteps") private var showSteps = false
    @AppStorage(CantripMascotName.storageKey) private var mascotName = ""
    @State private var hostBuild: String?

    private var projected: SettingsProjection.ProjectedDestination {
        SettingsProjection.project(macSettings?.manifest)[.general]
            ?? SettingsProjection.ProjectedDestination(destination: .general, primary: [], advanced: [])
    }

    var body: some View {
        Form {
            // 1. This device — Mascot & reasoning display
            Section {
                NavigationLink {
                    CantripMascotCustomizationView(embedded: true)
                        .settingsBack(to: SettingsDestination.general.title)
                } label: {
                    LabeledContent {
                        Text(CantripMascotName.display(mascotName))
                    } label: {
                        Label("Mascot", systemImage: "tshirt")
                    }
                }
                .accessibilityIdentifier("settings.mascot")
                Toggle(isOn: $showSteps) {
                    Label("Show reasoning steps", systemImage: "list.bullet.indent")
                }
            } header: {
                SettingsScopedSectionHeader(title: "Appearance", scope: .thisDevice, macName: remote.macName)
            } footer: {
                Text("Customize Cantrip Home's mascot and whether working notes appear alongside final answers.")
            }

            // 2. Projected Mac app interface, startup/background engine, and CLI install
            SettingsProjectedManifestSections(
                destination: .general,
                sections: projected.primary,
                macName: remote.macName,
                showScopeBadges: true,
                highlightedFieldKey: focus?.fieldKey,
                focus: focus
            )

            // 3. Separate App Version (This device) vs Mac Host Version & Updates (This Mac)
            Section {
                LabeledContent("App version", value: SettingsAboutPage.version)
            } header: {
                SettingsScopedSectionHeader(title: "This App", scope: .thisDevice, macName: remote.macName)
            }

            Section {
                if remote.isConfigured {
                    LabeledContent("Mac host version", value: hostBuild ?? "Checking…")
                }
                NavigationLink {
                    CantripMaintenanceView(remote: remote)
                        .navigationTitle("Update Cantrip on \(remote.macName)")
                        .settingsBack(to: SettingsDestination.general.title)
                } label: {
                    Label("Update & rebuild Cantrip on \(remote.macName)", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.maintenance")
            } header: {
                SettingsScopedSectionHeader(title: "Cantrip on \(remote.macName)", scope: .thisMac, macName: remote.macName)
            } footer: {
                Text("Update pulls and rebuilds the Cantrip host on \(remote.macName) when no tab is working.")
            }

            if env.hermesLanesShown {
                SettingsHermesConnectionSection(env: env)
            }
        }
        .formStyle(.grouped)
        .settingsProjectedNavigation(
            destination: .general,
            sections: projected.primary,
            macName: remote.macName,
            showScopeBadges: true,
            focus: focus
        )
        .navigationTitle(SettingsDestination.general.title)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard remote.isConfigured else { return }
            if let snap = try? await remote.maintenanceStatus() {
                hostBuild = snap.runningBuild
            }
        }
    }
}

/// Settings › Workspace & Memory: Cantrip Home, tab defaults, memory vault & notes, Muse, plus
/// nested Advanced (child-tab limits, build queue, simulator pool, storage upkeep).
struct SettingsWorkspaceMemoryPage: View {
    @ObservedObject var remote: CantripRemoteModel
    var focus: SettingsNavigationFocus? = nil
    var onNavigate: (SettingsNavigationFocus) -> Void = { _ in }
    @Environment(\.cantripSettings) private var macSettings
    @State private var pushAdvanced = false

    private var projected: SettingsProjection.ProjectedDestination {
        SettingsProjection.project(macSettings?.manifest)[.workspace]
            ?? SettingsProjection.ProjectedDestination(destination: .workspace, primary: [], advanced: [])
    }

    var body: some View {
        Form {
            Section { SettingsScopeLabel.allTabs(on: remote.macName) }

            SettingsProjectedManifestSections(
                destination: .workspace,
                sections: projected.primary,
                macName: remote.macName,
                highlightedFieldKey: focus?.fieldKey,
                focus: focus
            ) {
                Section {
                    Text(remote.isConfigured ? CantripRemoteError.settingsUnsupported.localizedDescription
                                             : "Pair a Mac to change workspace and memory settings.")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                NavigationLink {
                    CantripMemoryView(remote: remote, embedded: true)
                        .settingsBack(to: SettingsDestination.workspace.title)
                } label: {
                    Label("Browse Memory Vault Notes", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.workspace.memoryNotes")

                Button {
                    onNavigate(SettingsNavigationFocus(destination: .privacy, fieldKey: "fileRAGEnabled"))
                } label: {
                    Label("Document RAG & Calendar Permissions", systemImage: "hand.raised")
                }
                .accessibilityIdentifier("settings.workspace.contextPermissions")
            } header: {
                Text("Vault & Personal Context")
            } footer: {
                Text("Spotlight document search and Calendar context toggles live in Privacy & Safety so every personal-data permission stays in one place.")
            }

            SettingsAdvancedGroup(
                destination: .workspace,
                title: "Advanced",
                subtitle: "Build Resources, child-tab limits, simulator pool, and storage upkeep",
                sections: projected.advanced,
                macName: remote.macName,
                focus: focus,
                pushAdvanced: $pushAdvanced
            )
        }
        .formStyle(.grouped)
        .settingsProjectedNavigation(
            destination: .workspace,
            sections: projected.primary,
            advancedSections: projected.advanced,
            advancedTitle: "Advanced workspace & storage",
            macName: remote.macName,
            focus: focus,
            pushAdvanced: $pushAdvanced
        )
        .navigationTitle(SettingsDestination.workspace.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › Tools & Integrations: shared MCP servers, the Mac Home window's local model tools, Skills,
/// Cantrip Hooks, GitHub sign-in, OpenAI-compatible API, plus nested Advanced (Code Mode internals
/// and custom CLI paths).
struct SettingsToolsPage: View {
    @ObservedObject var remote: CantripRemoteModel
    var macTools: AnyView? = nil
    var focus: SettingsNavigationFocus? = nil
    /// Opens Cantrip Home's chat, where GitHub's sign-in code shows.
    var onOpenHome: () -> Void = {}
    @Environment(\.cantripSettings) private var macSettings
    @State private var pushAdvanced = false
    /// The Mac's GitHub sign-in status, from GET /api/v1/backends.
    @StateObject private var backends: CantripBackendsStore

    init(
        remote: CantripRemoteModel,
        macTools: AnyView? = nil,
        focus: SettingsNavigationFocus? = nil,
        onOpenHome: @escaping () -> Void = {}
    ) {
        self.remote = remote
        self.macTools = macTools
        self.focus = focus
        self.onOpenHome = onOpenHome
        _backends = StateObject(wrappedValue: CantripBackendsStore(remote: remote))
    }

    private var projected: SettingsProjection.ProjectedDestination {
        SettingsProjection.project(macSettings?.manifest)[.tools]
            ?? SettingsProjection.ProjectedDestination(destination: .tools, primary: [], advanced: [])
    }

    var body: some View {
        CantripMCPServersContainerView(
            remote: remote,
            tabID: nil,
            embedded: true,
            leading: {
                Section { SettingsScopeLabel.allTabs(on: remote.macName) }
                Section { ConnectorsLink(remote: remote, tabID: nil) }
                SettingsGitHubSection(remote: remote, backends: backends, onOpenHome: onOpenHome)
                Section {
                    NavigationLink {
                        CantripSkillsView(remote: remote, embedded: true)
                            .settingsBack(to: SettingsDestination.tools.title)
                    } label: {
                        Label(CantripSkills.title, systemImage: "books.vertical")
                    }
                    .disabled(!remote.isConfigured)
                    .accessibilityIdentifier("settings.skills")
                } header: {
                    Text("Extensions")
                }
                SettingsProjectedManifestSections(
                    destination: .tools,
                    sections: projected.primary,
                    macName: remote.macName,
                    highlightedFieldKey: focus?.fieldKey,
                    focus: focus
                )
            },
            extra: {
                if let macTools { macTools }
                SettingsAdvancedGroup(
                    destination: .tools,
                    title: "Advanced",
                    subtitle: "Cantrip Hooks, Code Mode sandboxed chaining, and custom CLI executable paths",
                    sections: projected.advanced,
                    macName: remote.macName,
                    focus: focus,
                    pushAdvanced: $pushAdvanced,
                    hasExtraContent: true
                ) {
                    NavigationLink {
                        SettingsHooksPage(remote: remote)
                            .settingsBack(to: SettingsDestination.tools.title)
                    } label: {
                        Label("Cantrip Hooks", systemImage: "bolt.shield")
                    }
                    .disabled(!remote.isConfigured)
                    .accessibilityIdentifier("settings.hooks")
                }
            }
        )
        .settingsProjectedNavigation(
            destination: .tools,
            sections: projected.primary,
            advancedSections: projected.advanced,
            advancedTitle: "Advanced tool settings",
            macName: remote.macName,
            focus: focus,
            pushAdvanced: $pushAdvanced
        )
        .navigationTitle(SettingsDestination.tools.title)
        .task { await backends.poll() }
    }
}

/// Settings › Devices: Paired Macs (`This device`), Remote Control listener/pairing/revocation
/// (`Affects all paired devices`), Apple Watch, View Mac & Mac Permissions (linked to Privacy & Safety),
/// plus nested Advanced (HTTP & Direct ports). Familiar keeps using standalone `SettingsMacsPage`.
struct SettingsDevicesPage: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    var canChangeGateway = true
    var focus: SettingsNavigationFocus? = nil
    var onNavigate: (SettingsNavigationFocus) -> Void = { _ in }
    @Environment(\.cantripSettings) private var macSettings
    @State private var pushAdvanced = false

    private var projected: SettingsProjection.ProjectedDestination {
        SettingsProjection.project(macSettings?.manifest)[.devices]
            ?? SettingsProjection.ProjectedDestination(destination: .devices, primary: [], advanced: [])
    }

    /// Join requests and found devices expire in minutes, so they're the first thing on the page.
    private var joinRequests: [SettingsProjection.ProjectedSection] {
        projected.primary.filter(ClusterRequestSections.isRequest)
    }

    private var leading: AnyView? {
        // The device that has the settings is gone: this comes before anything it said.
        if let takeover = remote.takeoverShown { return AnyView(Section { ClusterTakeoverNotice(remote: remote, takeover: takeover) }) }
        guard let store = macSettings, store.manifest?.cluster != nil || !joinRequests.isEmpty else { return nil }
        return AnyView(ClusterRequestSections(store: store, sections: joinRequests))
    }

    var body: some View {
        SettingsMacsPage(
            env: env,
            remote: remote,
            canChangeGateway: canChangeGateway,
            navigationTitleText: SettingsDestination.devices.title,
            leading: leading
        ) {
            SettingsProjectedManifestSections(
                destination: .devices,
                sections: projected.primary.filter { !ClusterRequestSections.isRequest($0) },
                macName: remote.macName,
                showScopeBadges: true,
                highlightedFieldKey: focus?.fieldKey,
                focus: focus
            )
            Section {
                NavigationLink {
                    CantripMacAccessView(remote: remote)
                        .settingsBack(to: SettingsDestination.devices.title)
                } label: {
                    Label(SettingsAboutPage.macAccessTitle, systemImage: "display")
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.macAccess")
                NavigationLink {
                    CantripAgentWindowsView(remote: remote, embedded: true) { id in Task { await remote.openAgentWindowTab(id) } }
                        .settingsBack(to: SettingsDestination.devices.title)
                } label: {
                    Label(CantripAgentWindowsView.title, systemImage: "macwindow.on.rectangle")
                }
                .disabled(!remote.isConfigured)
                .accessibilityIdentifier("settings.agentWindows")
                Button {
                    onNavigate(SettingsNavigationFocus(destination: .privacy))
                } label: {
                    Label("How Cantrip Protects Mac Access & Pairing", systemImage: "hand.raised")
                }
                .accessibilityIdentifier("settings.devices.privacyLink")
            } header: {
                SettingsScopedSectionHeader(title: "Mac Screen & Permissions", scope: .thisMac, macName: remote.macName)
            } footer: {
                Text(SettingsAboutPage.macAccessFooter)
            }
            SettingsAdvancedGroup(
                destination: .devices,
                title: "Advanced network ports",
                subtitle: "Loopback HTTP port for Tailscale Serve and optional pinned LAN direct port",
                sections: projected.advanced,
                macName: remote.macName,
                showScopeBadges: true,
                focus: focus,
                pushAdvanced: $pushAdvanced
            )
        }
        .settingsProjectedNavigation(
            destination: .devices,
            sections: projected.primary,
            advancedSections: projected.advanced,
            advancedTitle: "Advanced network ports",
            macName: remote.macName,
            showScopeBadges: true,
            focus: focus,
            pushAdvanced: $pushAdvanced
        )
        // Looks only while this page is open; a found device stays listed for a minute.
        .task(id: macSettings?.manifest?.field(CantripSettingsStore.findKey) != nil) {
            guard let store = macSettings, store.manifest?.field(CantripSettingsStore.findKey) != nil else { return }
            while !Task.isCancelled, await store.look() {
                try? await Task.sleep(for: .seconds(20)) // check:allow-timer: repeats only while the Devices page is open
            }
        }
    }
}

/// GitHub on the Mac (the `gh` CLI every backend uses for pushes, pull requests and GitHub Builds):
/// who's signed in there (`CantripGitHubAuth`, from the backends poll), and Sign In, which runs
/// GitHub's device sign-in in Cantrip Home, whose chat shows the code to enter at github.com. It's
/// the Mac's sign-in, so it's here rather than in a tab's menu.
struct SettingsGitHubSection: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var backends: CantripBackendsStore
    let onOpenHome: () -> Void
    @State private var working = false
    /// When Sign In started here; its chat shows the code until the Mac reports the result.
    @State private var startedAt: Date?
    @State private var error: String?

    /// Why Sign In can't run now; nil when it can.
    static func unavailableReason(isConfigured: Bool, home: CantripRemoteSession?) -> String? {
        guard isConfigured, let home else { return "Connect to your Mac to sign in." }
        guard home.supportsInputRequests == true else { return "Update and reopen Cantrip on your Mac to sign in from here." }
        return nil
    }

    /// A sign-in started here is still going: the Mac hasn't checked gh since it began.
    static func isWaiting(startedAt: Date?, checkedAt: String?) -> Bool {
        guard let startedAt else { return false }
        guard let checkedAt, let checked = ISO8601DateFormatter().date(from: checkedAt) else { return true }
        return checked < startedAt
    }

    var body: some View {
        let unavailable = Self.unavailableReason(isConfigured: remote.isConfigured, home: remote.homeSummary)
        let github = backends.snapshot?.github
        let shown = CantripGitHubPresentation.make(github, loaded: backends.snapshot != nil)
        let waiting = Self.isWaiting(startedAt: startedAt, checkedAt: github?.checkedAt)
        // The Mac's answer comes first; why Sign In can't run from here only matters when it's needed.
        let known = backends.snapshot != nil && remote.isConfigured
        let detail = waiting ? "Started in Cantrip Home: its chat shows GitHub's code." : known ? shown.detail : (unavailable ?? shown.detail)
        let blocked = known && !waiting && github?.state != "signedIn" ? unavailable : nil
        Section {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub on your Mac")
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle((!known && unavailable != nil) || (!waiting && shown.warning) ? Color.orange : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let blocked {
                        Text(blocked).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.github.status")
                Spacer(minLength: 8)
                signInButton(title: waiting ? "Open Home" : shown.button, prominent: waiting || shown.prominent)
                    .disabled(unavailable != nil || working || remote.isMutating || (!waiting && !shown.buttonEnabled))
                    .fixedSize()
                    .accessibilityIdentifier("settings.github.signIn")
            }
            #if os(macOS)
            // macOS draws a section footer on one line; in the section it wraps.
            Text(Self.explanation).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        } header: {
            Text("Sign-ins")
        } footer: {
            #if os(iOS)
            Text(Self.explanation)
            #endif
        }
    }

    static let explanation = "Signs the Mac's GitHub CLI in to github.com with GitHub's device sign-in, for pushes, pull requests and GitHub Builds in every backend. It runs in Cantrip Home, whose chat shows a code to enter at github.com/login/device; no password goes through Cantrip."

    @ViewBuilder private func signInButton(title: String, prominent: Bool) -> some View {
        let waiting = Self.isWaiting(startedAt: startedAt, checkedAt: backends.snapshot?.github?.checkedAt)
        let button = Button(title) { waiting ? onOpenHome() : signIn() }
        // Signed in, signing in again is the quieter choice.
        if prominent { button } else { button.buttonStyle(.borderless).font(.footnote) }
    }

    private func signIn() {
        guard let home = remote.homeSummary else { return }
        working = true
        Task {
            defer { working = false }
            if await remote.send("/login github", mode: .queue, sessionID: home.id) {
                startedAt = Date()
                error = nil
                onOpenHome()
            } else {
                error = remote.errorMessage ?? "The sign-in didn't start."
            }
        }
    }
}

/// This app's version, Cantrip's update on the Mac, and the Mac's permissions.
struct SettingsAboutPage: View {
    #if os(iOS)
    // View Mac opens full screen from the header; this page is the Mac's permissions.
    static let macAccessTitle = "Mac permissions"
    static let macAccessFooter = "Permissions shows what the Mac lets Cantrip do; View Mac is the display icon at the top of the chat."
    #else
    static let macAccessTitle = "Mac permissions & View Mac"
    static let macAccessFooter = "Permissions shows what the Mac lets Cantrip do, and lets you view its screen."
    #endif
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: Self.version)
            } header: {
                Text("This app")
            }
            Section {
                NavigationLink {
                    CantripMaintenanceView(remote: remote)
                        .navigationTitle("Update Cantrip")
                        .settingsBack(to: SettingsPage.about.title)
                } label: {
                    Label("Update & rebuild Cantrip", systemImage: "arrow.triangle.2.circlepath")
                }
                .accessibilityIdentifier("settings.maintenance")
                NavigationLink {
                    CantripMacAccessView(remote: remote)
                        .settingsBack(to: SettingsPage.about.title)
                } label: {
                    Label(Self.macAccessTitle, systemImage: "display")
                }
                .accessibilityIdentifier("settings.macAccess")
                NavigationLink {
                    CantripAgentWindowsView(remote: remote, embedded: true) { id in Task { await remote.openAgentWindowTab(id) } }
                        .settingsBack(to: SettingsPage.about.title)
                } label: {
                    Label(CantripAgentWindowsView.title, systemImage: "macwindow.on.rectangle")
                }
                .accessibilityIdentifier("settings.agentWindows")
                NavigationLink {
                    CantripSkillsView(remote: remote, embedded: true)
                        .settingsBack(to: SettingsPage.about.title)
                } label: {
                    Label(CantripSkills.title, systemImage: "books.vertical")
                }
                .accessibilityIdentifier("settings.skills")
            } header: {
                Text("Cantrip on \(remote.macName)")
            } footer: {
                Text("Update pulls Cantrip's latest version on the Mac and reopens it when no tab is working. \(Self.macAccessFooter) Skills & Rules turns the Mac's shared skills on or off for every backend.")
            }
            .disabled(!remote.isConfigured)
            SettingsManifestSections(page: "about")
            if env.hermesLanesShown {
                SettingsHermesConnectionSection(env: env)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("About & Updates")
        .navigationBarTitleDisplayMode(.inline)
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }
}

/// Checks the selected Hermes gateway, shown only while a Hermes backend is in the picker.
struct SettingsHermesConnectionSection: View {
    @ObservedObject var env: HermesEnv
    @State private var testing = false

    var body: some View {
        Section {
            Button {
                Task {
                    testing = true
                    _ = await env.refreshGateway()
                    testing = false
                }
            } label: {
                HStack {
                    Text("Test Hermes gateway")
                    Spacer()
                    indicator
                }
            }
            .disabled(env.client(for: .copilot) == nil || testing)
            if case .failed(let message) = env.connectionState {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        } header: {
            Text("Hermes")
        } footer: {
            Text("Checks that the selected Hermes gateway answers with its API key.")
        }
    }

    @ViewBuilder private var indicator: some View {
        if testing || env.connectionState == .checking {
            ProgressView()
        } else if env.connectionState == .connected {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Connected")
        } else if case .failed = env.connectionState {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Failed")
        }
    }
}

extension HermesEnv {
    /// Whether Hermes' settings show: only with a Hermes gateway saved on this device and a Hermes
    /// backend in the picker. Everyone else sees Cantrip's settings alone.
    var hermesLanesShown: Bool {
        !servers.servers.isEmpty && selectableLanes.contains { !$0.usesCantripRemote }
    }
}
