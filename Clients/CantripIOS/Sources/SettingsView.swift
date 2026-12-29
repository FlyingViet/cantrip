import SwiftUI
import AVFoundation

/// Settings: a status card, unified prerequisite-aware Search, and 7 semantic destinations
/// (`SettingsDestination`) projected client-side from the 8 immutable `SettingsManifest` wire pages.
/// iPhone shows the list and pushes pages with a top-left Back button; an unfolded iPhone Duo uses
/// hinge-safe split geometry; the Mac's Home window uses a balanced sidebar split. Folding preserves the open
/// destination, search query, and disclosure focus.
struct SettingsView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    let voice: VoiceController
    var canChangeGateway = true
    /// The Mac Home window's own sections for Tools & Integrations (the local model's MCP tools).
    var macTools: AnyView? = nil
    /// The presenting chat's traits: a sheet's own window never hears the Duo's hinge.
    var displayTraits = ChatDisplayTraits()
    /// Optional destination to open immediately (e.g. `.devices` from the server selector footer).
    var initialPage: SettingsDestination? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var page: SettingsDestination?
    @State private var showingUsageLimits = false
    @State private var fallback: CantripUsageFallback?
    @State private var searchText = ""
    @StateObject private var focusRouter = SettingsFocusRouter()
    @StateObject private var macSettings = CantripSettingsStore()
    @StateObject private var searchBackends: CantripBackendsStore
    @StateObject private var rootUsage = CopilotUsageModel()

    init(
        env: HermesEnv,
        remote: CantripRemoteModel,
        voice: VoiceController,
        canChangeGateway: Bool = true,
        macTools: AnyView? = nil,
        displayTraits: ChatDisplayTraits = ChatDisplayTraits(),
        initialPage: SettingsDestination? = nil
    ) {
        self.env = env
        self.remote = remote
        self.voice = voice
        self.canChangeGateway = canChangeGateway
        self.macTools = macTools
        self.displayTraits = displayTraits
        self.initialPage = initialPage
        _searchBackends = StateObject(wrappedValue: CantripBackendsStore(remote: remote))
    }

    private var showsSideBySide: Bool {
        #if os(macOS)
        true
        #else
        displayTraits.isUnfoldedDuo
        #endif
    }

    private var unavailableBackendSectionIDs: Set<String> {
        let unavailable = SettingsProjection.partitionBackends(searchBackends.snapshot?.backends ?? []).unavailable
        return Set(unavailable.map { SettingsProjection.backendSectionID(forBackendID: $0.id) })
    }

    private var matchingDestinations: [SettingsDestination] {
        SettingsSearchIndex.matchingDestinations(query: searchText)
    }

    private var searchHits: [SettingsSearchHit] {
        #if os(macOS)
        let isMacOS = true
        #else
        let isMacOS = false
        #endif
        return SettingsSearchIndex.search(
            query: searchText,
            manifest: macSettings.manifest,
            macName: remote.macName,
            isMacOS: isMacOS,
            unavailableBackendSectionIDs: unavailableBackendSectionIDs
        )
    }

    var body: some View {
        Group {
            if showsSideBySide { split } else { stack }
        }
        .environment(\.cantripSettings, macSettings)
        .environment(\.settingsFocusRouter, focusRouter)
        .cantripPersonalMascot(remote.privateMascot)
        .cantripHostMascot(remote.hostMascot)
        .task {
            macSettings.attach(remote)
            await macSettings.load(force: true)
        }
        .task {
            fallback = await CantripUsageFallbackSection.load(remote)
            _ = await env.refreshGateway()
        }
        .task {
            await searchBackends.poll()
        }
        // Another device (or the Mac) changed a setting, or this device switched Macs.
        .onChange(of: remote.settingsRevision) { _, revision in
            Task { await macSettings.refresh(revision: revision) }
        }
        .onChange(of: remote.usageIdentity) { _, _ in
            Task { await macSettings.refresh(revision: nil) }
        }
        .onChange(of: remote.isConnected) { _, connected in
            if connected { Task { await macSettings.refresh(revision: remote.settingsRevision, reconnected: true) } }
        }
        .sheet(item: $macSettings.shownResult) { SettingsActionResultSheet(shown: $0) }
        .sheet(item: $macSettings.approving) { ClusterApprovalSheet(store: macSettings, pending: $0) }
        .sheet(item: $macSettings.showingCode) { ClusterCodeSheet(store: macSettings, host: $0.signed.host ?? "this device") }
        // Clear any pending search focus when the user backs out to the root list or switches destinations manually.
        .onChange(of: page) { _, selected in
            if let selected {
                showingUsageLimits = false
                SettingsDestinationStore.save(selected)
                if focusRouter.activeFocus?.destination != selected { focusRouter.clear() }
            } else {
                focusRouter.clear()
            }
        }
        .onChange(of: showsSideBySide, initial: true) { _, sideBySide in
            if let initialPage, page == nil {
                page = initialPage
            } else if sideBySide, page == nil {
                // Beside the list a page is always open: restored from v2 (or migrated legacy key), else Devices.
                page = SettingsDestinationStore.restore()
            }
        }
        .onAppear {
            if let initialPage, page == nil { page = initialPage }
        }
        #if DEBUG
        .onAppear { if let target = CantripUITestFixtures.settingsPage { page = target } }
        #endif
    }

    /// Cantrip Home's chat (where GitHub's sign-in code shows); Settings closes on iPhone, and on
    /// the Mac the Home window switches to it.
    private func openHome() {
        env.select(.home)
        #if os(iOS)
        dismiss()
        #endif
    }

    /// Restores a saved destination from either a 7-page v2 ID or any of the 10 legacy raw values.
    static func restoredPage(_ saved: String) -> SettingsDestination {
        SettingsDestination.migrate(saved).flatMap { SettingsDestination.available.contains($0) ? $0 : nil } ?? .devices
    }

    private func navigate(to focus: SettingsNavigationFocus) {
        showingUsageLimits = false
        focusRouter.set(focus)
        page = focus.destination
    }

    private func selectSearchHit(_ hit: SettingsSearchHit) {
        let focus = SettingsNavigationFocus(
            destination: hit.destination,
            sectionID: hit.sectionID,
            fieldKey: hit.fieldKey,
            openAdvanced: hit.isAdvanced,
            openUnavailableBackends: hit.openUnavailableBackends
        )
        searchText = ""
        navigate(to: focus)
    }

    private var stack: some View {
        NavigationStack(path: Binding(
            get: { page.map { [$0] } ?? [] },
            set: { page = $0.last }
        )) {
            home
                .navigationDestination(for: SettingsDestination.self) { pageView($0) }
        }
    }

    #if os(macOS)
    private var split: some View {
        NavigationSplitView {
            home
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 320)
        } detail: {
            NavigationStack {
                if showingUsageLimits {
                    usageLimitsDetail
                } else {
                    pageView(page ?? .devices)
                }
            }
            .id(showingUsageLimits ? "usageLimits" : (page?.rawValue ?? "devices"))
        }
        .navigationSplitViewStyle(.balanced)
    }
    #else
    /// Hinge-aware two-column split for unfolded iPhone Duo: keeps the sidebar strictly inside the
    /// leading display segment and detail strictly after the hinge gap so no text, row, or divider
    /// ever renders beneath the center seam.
    private var split: some View {
        GeometryReader { proxy in
            let layout = SettingsDuoSplitLayout.metrics(
                totalWidth: proxy.size.width,
                isLandscape: displayTraits.isLandscape
            )
            HStack(spacing: 0) {
                NavigationStack { home }
                    .frame(width: layout.leadingWidth)
                if layout.hingeGap > 0 {
                    Color.clear
                        .frame(width: layout.hingeGap)
                        .accessibilityHidden(true)
                } else {
                    Divider()
                        .ignoresSafeArea()
                }
                NavigationStack {
                    if showingUsageLimits {
                        usageLimitsDetail
                    } else {
                        pageView(page ?? .devices)
                    }
                }
                .id(showingUsageLimits ? "usageLimits" : (page?.rawValue ?? "devices"))
                .frame(width: layout.trailingWidth)
            }
        }
    }
    #endif

    private var usageLimitsDetail: some View {
        CopilotUsageView(model: rootUsage, remote: remote, embedded: true)
            .task {
                rootUsage.useSource(remote.usageIdentity)
                await rootUsage.refresh { try await remote.copilotUsage() }
            }
    }

    private var home: some View {
        homeList
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            #if os(iOS)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search settings")
            #else
            .searchable(text: $searchText, prompt: "Search settings")
            #endif
            .toolbar {
                #if os(iOS)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.done")
                }
                #endif
            }
            .refreshable {
                fallback = await CantripUsageFallbackSection.load(remote)
                await macSettings.load(force: true)
            }
    }

    /// The Mac's sidebar selects through the list; on iOS any selection binding, even a constant
    /// one, keeps a row's NavigationLink from pushing its page.
    @ViewBuilder
    private var homeList: some View {
        #if os(macOS)
        List(selection: $page) { homeRows }
        #else
        List { homeRows }
        #endif
    }

    @ViewBuilder
    private var homeRows: some View {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if matchingDestinations.isEmpty && searchHits.isEmpty {
                Section {
                    Label("No settings match \"\(searchText)\"", systemImage: "magnifyingglass")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                if !matchingDestinations.isEmpty {
                    Section("Categories (\(matchingDestinations.count))") {
                        ForEach(matchingDestinations) { item in
                            Button {
                                searchText = ""
                                showingUsageLimits = false
                                focusRouter.clear()
                                page = item
                            } label: {
                                SettingsPageRow(page: item)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("settings.search.dest.\(item.rawValue)")
                        }
                    }
                }
                if !searchHits.isEmpty {
                    Section("Settings (\(searchHits.count))") {
                        ForEach(searchHits) { hit in
                            Button {
                                selectSearchHit(hit)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(hit.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: 4)
                                        Text(hit.destination.title)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(hit.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(hit.prerequisiteHint != nil || hit.requiresNewerMac ? Color.orange : Color.secondary)
                                        .lineLimit(2)
                                    Text(hit.scopeLabel)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("settings.search.\(hit.id)")
                        }
                    }
                }
            }
        } else {
            Section {
                SettingsStatusCard(remote: remote, fallback: fallback)
                if showsSideBySide {
                    Button {
                        page = nil
                        showingUsageLimits = true
                    } label: {
                        usageLimitsRowLabel
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!remote.isConfigured)
                    .listRowBackground(showingUsageLimits ? Color.accentColor.opacity(0.22) : nil)
                    .accessibilityAddTraits(showingUsageLimits ? .isSelected : [])
                    .accessibilityIdentifier("settings.root.usageLimits")
                } else {
                    NavigationLink {
                        usageLimitsDetail
                            .settingsBack(to: "Settings")
                    } label: {
                        usageLimitsRowLabel
                    }
                    .disabled(!remote.isConfigured)
                    .accessibilityIdentifier("settings.root.usageLimits")
                }
                SettingsPauseRow()
            }
            if let pending = macSettings.manifest?.pending {
                SettingsPendingSection(store: macSettings, pending: pending)
            }
            Section {
                ForEach(SettingsDestination.available) { item in
                    #if os(iOS)
                    if showsSideBySide {
                        Button {
                            showingUsageLimits = false
                            page = item
                        } label: {
                            SettingsPageRow(page: item)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                        .listRowBackground(!showingUsageLimits && page == item ? Color.accentColor.opacity(0.22) : nil)
                        .accessibilityAddTraits(!showingUsageLimits && page == item ? .isSelected : [])
                    } else {
                        NavigationLink(value: item) { SettingsPageRow(page: item) }
                    }
                    #else
                    NavigationLink(value: item) { SettingsPageRow(page: item) }
                        .tag(item)
                    #endif
                }
            }
        }
    }

    private var usageLimitsRowLabel: some View {
        HStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Color.teal.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Usage Limits")
                    .foregroundStyle(.primary)
                Text("Plan quotas, usage bars, and reset times")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func pageView(_ page: SettingsDestination) -> some View {
        let activeFocus = focusRouter.focus(for: page)
        switch page {
        case .general:
            SettingsGeneralPage(env: env, remote: remote, focus: activeFocus)
        case .models:
            SettingsModelsPage(
                env: env,
                remote: remote,
                macSettings: macSettings,
                canChangeGateway: canChangeGateway,
                fallback: $fallback,
                focus: activeFocus
            )
        case .workspace:
            SettingsWorkspaceMemoryPage(
                remote: remote,
                focus: activeFocus,
                onNavigate: navigate
            )
        case .tools:
            SettingsToolsPage(
                remote: remote,
                macTools: macTools,
                focus: activeFocus,
                onOpenHome: openHome
            )
        case .voice:
            SettingsVoiceAlertsPage(
                env: env,
                remote: remote,
                voice: voice,
                focus: activeFocus
            )
        case .devices:
            SettingsDevicesPage(
                env: env,
                remote: remote,
                canChangeGateway: canChangeGateway,
                focus: activeFocus,
                onNavigate: navigate
            )
        case .privacy:
            SettingsPrivacySafetyPage(
                remote: remote,
                focus: activeFocus,
                onNavigate: navigate
            )
        }
    }
}

struct BackendSettingsView: View {
    @ObservedObject var env: HermesEnv

    var body: some View {
        List {
            Section {
                ForEach(env.backendOrder) { lane in
                    Toggle(isOn: Binding(
                        get: { env.isLaneVisible(lane) },
                        set: { env.setLaneVisible(lane, isVisible: $0) }
                    )) {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(lane.title)
                                Text(lane.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: lane.systemImage)
                                .foregroundStyle(laneTint(lane))
                        }
                    }
                    .disabled(!env.canHide(lane))
                    .accessibilityHint(
                        env.canHide(lane)
                            ? "Controls whether this backend appears in the picker."
                            : lane == .home
                                ? "Cantrip Home holds your project tabs, so it always stays visible."
                                : "At least one backend must remain visible."
                    )
                }
                .onMove(perform: env.moveBackends)
            } header: {
                Text("Shown in picker")
            } footer: {
                Text("Tap Edit, then drag backends into the order you want. Cantrip Home always stays visible: your project tabs live in its drawer.")
            }
        }
        .navigationTitle("Backends")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                EditButton()
            }
        }
    }

    private func laneTint(_ lane: ExecutionLane) -> Color {
        switch lane {
        case .copilot: .orange
        case .local: .green
        case .cantrip: .cyan
        case .home: .purple
        }
    }
}

struct VoiceListView: View {
    @ObservedObject var env: HermesEnv
    let voice: VoiceController

    var body: some View {
        List {
            Section {
                ForEach(VoiceController.voices(), id: \.identifier) { v in
                    Button {
                        env.voiceId = v.identifier
                        voice.preview(voiceId: v.identifier)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: env.voiceId == v.identifier ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(env.voiceId == v.identifier ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.name)
                                Text("\(v.language) · \(qualityLabel(v.quality))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle").foregroundStyle(.secondary)
                        }
                    }
                    .tint(.primary)
                }
            } header: {
                Text("Premium / Enhanced voices sound close to Siri — Default ones are robotic.")
                    .textCase(nil)
            } footer: {
                Text("Tap a voice to select it and hear a sample. Don't see a Premium voice? Download one in iOS Settings → Accessibility → Spoken Content → Voices → English.")
            }
        }
        .navigationTitle("Reply Voice")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func qualityLabel(_ q: AVSpeechSynthesisVoiceQuality) -> String {
        switch q {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Default"
        }
    }
}

/// Voice-engine picker + Qwen3-TTS model management (download / speaker / delete).
struct QwenVoiceSettingsView: View {
    @ObservedObject private var engine = QwenVoiceEngine.shared
    @AppStorage("hermes.voiceEngine") private var voiceEngine = "system"
    @AppStorage("hermes.qwenPreset") private var presetId = "serena-gentle"
    @AppStorage("hermes.qwenRate") private var rate = 1.15
    @AppStorage("hermes.qwenModelQuality") private var modelQuality = "compact"
    @State private var confirmingDelete = false

    var body: some View {
        Form {
            Section {
                Picker("Engine", selection: $voiceEngine) {
                    Text("System").tag("system")
                    if PhononVoiceEngine.isOffered { Text("Phonon").tag(PhononVoiceEngine.engineID) }
                    Text(PhononVoiceEngine.isOffered ? "Qwen3" : "Qwen3 (Neural)").tag("qwen")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text(voiceEngine == PhononVoiceEngine.engineID && PhononVoiceEngine.isOffered
                     ? "Phonon is a neural voice that runs entirely on this device. It needs a one-time \(PhononVoiceSections.downloadSize) download. Replies use the system voice until it is ready. English only."
                     : "Qwen3 runs a neural voice entirely on-device (MLX). Much more natural than the system voice; needs a one-time ~800 MB model download and uses the GPU while speaking. Replies fall back to the system voice until the model is ready.")
            }

            if voiceEngine == PhononVoiceEngine.engineID, PhononVoiceEngine.isOffered { PhononVoiceSections() }

            if voiceEngine == "qwen" {
                Section {
                    Picker("Model quality", selection: $modelQuality) {
                        Text("Compact · 808 MB").tag("compact")
                        Text("High · 1.5 GB").tag("high")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: modelQuality) { _, _ in engine.refreshModelState() }
                    if let err = engine.loadError {
                        Label(err, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange).font(.footnote)
                    }
                } footer: {
                    Text("Compact is 4-bit quantized — on a small voice model that can surface as occasional slurred words. High is the same voice at full precision (lossless), at the cost of a bigger download and noticeably more memory while speaking (not all devices have the headroom).")
                }

                Section("Model") {
                    switch engine.download {
                    case .idle:
                        Button {
                            engine.downloadModel()
                        } label: {
                            Label("Download model (~800 MB)", systemImage: "arrow.down.circle")
                        }
                    case .downloading(let p):
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Downloading…")
                                Spacer()
                                Text("\(Int(p * 100))%").foregroundStyle(.secondary).monospacedDigit()
                            }
                            ProgressView(value: p)
                        }
                        Button("Cancel", role: .destructive) { engine.cancelDownload() }
                    case .ready:
                        HStack {
                            Label("Model ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: engine.modelSizeBytes, countStyle: .file))
                                .foregroundStyle(.secondary)
                        }
                    case .failed(let msg):
                        Label(msg, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        Button("Retry download") { engine.downloadModel() }
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("Reading speed", systemImage: "gauge.with.needle")
                            Spacer()
                            Text(String(format: "%.2f×", rate)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Slider(value: $rate, in: 1.0...1.5, step: 0.05)
                    }
                } footer: {
                    Text("Speeds up playback without changing pitch — more reliable than making the voice itself talk faster.")
                }

                presetSection(QwenVoiceEngine.gentlePresets, header: "Gentle presets",
                              footer: "Female voices tuned for a soft tone with crisp articulation. Tap to select and hear a sample (once the model is downloaded).")
                presetSection(QwenVoiceEngine.plainPresets, header: "All speakers",
                              footer: "The model's built-in speakers, unstyled. Download on Wi-Fi — it's a one-time ~800 MB fetch from Hugging Face.")
                if engine.download == .ready {
                    Section {
                        Button("Delete model…", role: .destructive) { confirmingDelete = true }
                            .accessibilityIdentifier("voice.deleteModel")
                    } footer: {
                        Text("Frees the space on this device. Replies use the system voice until you download it again.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Delete the Qwen3 voice model?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete model", role: .destructive) { engine.deleteModel() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It frees \(ByteCountFormatter.string(fromByteCount: engine.modelSizeBytes, countStyle: .file)). Downloading it again takes a while.")
        }
        .navigationTitle("Voice Engine")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: voiceEngine) { _, _ in PhononVoiceEngine.shared.stop() }
        .onDisappear {
            QwenVoiceEngine.shared.stop()
            PhononVoiceEngine.shared.stop()
        }
    }

    @ViewBuilder private func presetSection(_ presets: [QwenPreset], header: String, footer: String) -> some View {
        Section {
            ForEach(presets) { p in
                Button {
                    presetId = p.id
                    if engine.download == .ready { engine.preview() }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: presetId == p.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(presetId == p.id ? Color.accentColor : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name)
                            Text(p.blurb).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "play.circle").foregroundStyle(.secondary)
                    }
                }
                .tint(.primary)
            }
        } header: {
            Text(header)
        } footer: {
            Text(footer)
        }
    }
}
