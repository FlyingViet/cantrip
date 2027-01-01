import SwiftUI
import AppKit

/// The pinned encrypted-LAN port. Commits on Return or focus loss, not per keystroke, because
/// each change restarts the listener and drops connected clients.
struct RemoteLANPortField: View {
    @ObservedObject var settings: AppSettings
    @State var text = ""
    @FocusState var focused: Bool

    var body: some View {
        TextField("Auto", text: $text)
            .textFieldStyle(.roundedBorder)
            .frame(width: 72)
            .focused($focused)
            .onSubmit(commit)
            .onChange(of: focused) { _, isFocused in
                if !isFocused { commit() }
            }
            // Follow changes made elsewhere (e.g. Import Settings) unless the user is typing.
            .onChange(of: settings.remoteLANPort) { _, port in
                if !focused { text = Self.display(port) }
            }
            .onAppear { text = Self.display(settings.remoteLANPort) }
            .onDisappear(perform: commit)
    }

    func commit() {
        guard text != Self.display(settings.remoteLANPort) else { return }
        let value = text.trimmingCharacters(in: .whitespaces)
        if value.isEmpty {
            settings.remoteLANPort = 0
        } else if let port = Int(value), (1...65535).contains(port), port != settings.remoteControlPort {
            settings.remoteLANPort = port
        }
        text = Self.display(settings.remoteLANPort)
    }

    static func display(_ port: Int) -> String { port == 0 ? "" : String(port) }
}

struct SettingsView: View {
    @ObservedObject var settings = AppSettings.shared
    var busySessions = 0
    var onUpdate: (() -> Void)?
    @State private var showEfficiencyScoreboard = false

    /// Panel (this window) or Cantrip Gateway's Home window, both on this Mac's sessions.
    var interfacePicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Interface").font(.caption).foregroundStyle(.secondary)
            // Side by side when the pane is wide enough; stacked otherwise, so Settings never
            // grows wider than its pane.
            ViewThatFits(in: .horizontal) {
                interfaceModePicker.pickerStyle(.segmented)
                interfaceModePicker.pickerStyle(.radioGroup)
            }
            Text(HomeWindow.unavailableReason
                 ?? "The Home window has a sidebar of tabs, Home, tasks, artifacts and a terminal. ⌥Space and the menu bar icon open whichever you pick; the other stays available from the menu.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var interfaceModePicker: some View {
        Picker("", selection: $settings.interfaceMode) {
            Text("Panel (⌥Space)").tag(InterfaceMode.panel)
            Text("Home window, like Cantrip Gateway").tag(InterfaceMode.window)
                .disabled(!HomeWindow.isAvailable)
        }
        .labelsHidden()
    }

    var body: some View {
        ScrollView(.vertical) {
            settingsContent
        }
        .frame(maxHeight: 500)
    }

    var settingsContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            interfacePicker
            Divider().opacity(0.3)
            VStack(alignment: .leading, spacing: 2) {
                Text("Backend").font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $settings.backend) {
                    ForEach(BackendKind.allCases) { kind in
                        Text(settings.backendLabel(kind)).tag(kind)
                    }
                }
                .labelsHidden()
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("Prompt efficiency").foregroundStyle(.secondary)
                AdaptivePromptControl(settings: settings).toggleStyle(.checkbox)
            }
            .font(.caption)
            Divider().opacity(0.3)
            switch settings.backend {
            case .claudeCode:
                labeledField("claude path (blank = auto)", text: $settings.claudePath, prompt: "/usr/local/bin/claude")
                claudeModelPicker
                VStack(alignment: .leading, spacing: 2) {
                    Text("Effort").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.claudeEffort) {
                        Text(settings.claudeSelectedEfforts == [] ? "Default (effort not supported)" : "Default").tag("")
                        ForEach(settings.claudeEffortChoices, id: \.value) { level in
                            Text(level.label + (level.supported ? "" : " (not supported)"))
                                .foregroundStyle(level.supported ? .primary : .secondary)
                                .tag(level.value)
                        }
                    }
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.claudePermissionMode) {
                        ForEach(AppSettings.claudePermissionModes, id: \.value) { mode in
                            Text(mode.label).tag(mode.value)
                        }
                    }
                    .labelsHidden()
                }
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
            case .copilot:
                labeledField("copilot path (blank = auto)", text: $settings.copilotPath, prompt: "/opt/homebrew/bin/copilot")
                copilotModelPicker
                VStack(alignment: .leading, spacing: 2) {
                    Text("Effort").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.copilotEffort) {
                        ForEach(copilotEffortOptions, id: \.value) { level in
                            Text(level.label).tag(level.value)
                                .disabled(!level.value.isEmpty && selectedCopilotModelInfo?.reasoningEfforts?.contains(level.value) == false)
                        }
                    }
                    .labelsHidden()
                    if !settings.copilotEffort.isEmpty,
                       selectedCopilotModelInfo?.reasoningEfforts?.contains(settings.copilotEffort) == false {
                        Text("The saved effort is not supported by this model. Choose Default or a supported level.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Context window").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.copilotContextTier) {
                        Text("Default (\(settings.copilotFileContextTier ?? "standard"))").tag("")
                        ForEach(copilotContextTierOptions, id: \.self) { tier in
                            Text(contextTierLabel(tier)).tag(tier)
                                .disabled(selectedCopilotModelInfo?.contextTiers?.contains(tier) == false)
                        }
                    }
                    .labelsHidden()
                    if let tier = settings.effectiveCopilotContextTier,
                       selectedCopilotModelInfo?.contextTiers?.contains(tier) == false {
                        Text("The saved context tier is not supported by this model. Choose Standard.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
                Toggle("Allow all tools (--allow-all-tools) — lets Copilot run commands unprompted", isOn: $settings.copilotAllowTools)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                Toggle("Allow subagents for broad searches, noisy builds/tests and parallel work — off removes them", isOn: $settings.copilotAllowSubagents)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                Toggle("Show interactive MCP App views (e.g. Mobbin galleries) inline in chat", isOn: $settings.copilotMCPApps)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Free an idle tab's memory after").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.copilotIdleReleaseMinutes) {
                        ForEach(AppSettings.copilotIdleReleaseChoices, id: \.minutes) { choice in
                            Text(choice.label).tag(choice.minutes)
                        }
                    }
                    .labelsHidden()
                    Text("Each tab's Copilot runtime holds 0.5–3 GB. A freed tab picks up its conversation on your next message, about 3 seconds slower. Tabs with running commands or background agents are kept.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            case .copilotRemote:
                labeledField("ACP server (host:port)", text: $settings.acpAddress, prompt: "127.0.0.1:3000")
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
                Text("Connects to a Copilot CLI running as an ACP server: `copilot --acp --port 3000`. It binds loopback only, so reach a remote machine through a tunnel — `ssh -N -L 3000:127.0.0.1:3000 yourbox` — then point this at 127.0.0.1:3000. Model & tools are whatever the server was started with; \"Act on my behalf\" approves its tool requests, otherwise they're declined.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            case .codex:
                labeledField("codex path (blank = auto)", text: $settings.codexPath, prompt: "~/.local/bin/codex")
                codexModelSettings
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.codexPermissionMode) {
                        Text("Ask before edits, commands and MCP tools").tag("default")
                        Text("Full access (no sandbox, no approvals)").tag("bypassPermissions")
                    }
                    .labelsHidden()
                }
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
                Text("Requires the OpenAI Codex CLI (`codex`), signed in with `codex login`. Cantrip runs `codex app-server` in a workspace-write sandbox and answers each approval itself; council seats are read-only. \"Act on my behalf\" or Full access starts threads with danger-full-access, and Cantrip still approves each command, edit and MCP tool against the agent policy.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            case .antigravity:
                labeledField("agy path (blank = auto)", text: $settings.agyPath, prompt: "~/.local/bin/agy")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Model").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Picker("", selection: $settings.agyModel) {
                            Text("Default (Auto: Argon / Gemini 3.8 Flash)").tag("")
                            ForEach(settings.agyModelOptions, id: \.self) { model in
                                Text(settings.agyModelLabel(model)).tag(model)
                            }
                        }
                        .labelsHidden()
                        Button(action: { settings.refreshAntigravityModels() }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .disabled(settings.agyRefreshInFlight)
                        .accessibilityLabel("Refresh Antigravity models")
                        .help("Refresh the model list from `agy models` (Gemini, Claude Opus/Sonnet and more). No chat or model request is made.")
                    }
                    if settings.agyRefreshInFlight {
                        Text("Refreshing Antigravity models…").font(.caption).foregroundStyle(.secondary)
                    } else if let error = settings.agyModelRefreshError {
                        Text("\(error) Previously cached models are unchanged.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if let date = settings.agyCatalogUpdatedAt {
                        Text("Models refreshed \(date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onAppear { settings.refreshAntigravityModelsIfNeeded() }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Effort").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.agyEffort) {
                        Text("Default").tag("")
                        Text("Low").tag("low")
                        Text("Medium").tag("medium")
                        Text("High").tag("high")
                    }
                    .labelsHidden()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Permissions").font(.caption).foregroundStyle(.secondary)
                    Picker("", selection: $settings.agyPermissionMode) {
                        Text("Ask before edits and commands").tag("default")
                        Text("Sandbox (--sandbox)").tag("sandbox")
                        Text("Allow everything (--dangerously-skip-permissions)").tag("bypassPermissions")
                    }
                    .labelsHidden()
                }
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
                Text("Requires the Google Antigravity CLI (`agy`). \"Act on my behalf\" maps to --dangerously-skip-permissions. Either way Cantrip checks each tool call through a hook it adds to ~/.gemini/config/hooks.json; agy runs Cantrip didn't start get only the agent policy's deny rules.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            case .acp:
                MacACPProfilesSettingsSection(settings: settings)
                labeledField("Working directory", text: $settings.claudeWorkdir, prompt: NSHomeDirectory())
                Text("Connects to any Agent Client Protocol (JSON-RPC 2.0 over stdio) coding CLI. Every permission, file access, and terminal callback is enforced through Cantrip's Agent Policy and Seatbelt Sandbox.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            case .localModel:
                labeledField("Base URL", text: $settings.localBaseURL, prompt: "http://hermes.local:8000/v1")
                labeledField("Model", text: $settings.localModel, prompt: "hermes")
                labeledField("API key (optional)", text: $settings.localAPIKey, prompt: "")
                labeledField("System prompt", text: $settings.localSystemPrompt, prompt: "")
            }
            Divider().opacity(0.3)
            usageLimitFallbacks
            Divider().opacity(0.3)
            ModelTierSettingsView(settings: settings)
            Divider().opacity(0.3)
            Toggle("Act on my behalf — all backends (run what the agent policy doesn't block or ask about, without asking)", isOn: $settings.allowActions)
                .font(.caption)
                .toggleStyle(.checkbox)
            Text("Every tab, child tab and Home run still checks each tool call against the agent policy below, on every backend, so a backup backend can't do more than the main one. Cantrip Home's blocked commands are always refused.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Start independent queued messages in child tabs automatically (Auto delivery, Home handoffs and paired devices)", isOn: $settings.childTabsAutoFork)
                .font(.caption)
                .toggleStyle(.checkbox)
            Text("Each runs in its own tab and git branch and merges back when done; requests that depend on it follow it there. A message queued with Queue on this Mac waits for Run in Child Tab. Its card's Run in This Tab Instead puts it back in the queue.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            FlowLayout(spacing: 16, lineSpacing: 4) {
                Stepper(value: $settings.childTabsPerParentLimit, in: 1...ChildTabCapacity.maximumPerParent) {
                    Text("Child tabs per tab: \(settings.childTabsPerParentLimit)")
                        .font(.caption)
                }
                Stepper(value: $settings.childTabsOverallLimit, in: 1...ChildTabCapacity.maximumOverall) {
                    Text("In all: \(settings.childTabsOverallLimit)")
                        .font(.caption)
                }
            }
            .help("Run in Child Tab stops at these. Auto-fork also waits while the Mac is busy, disk is short or no Simulator is free, and runs one fewer while the Mac is fairly busy.")
            Toggle("Land finished child tabs together (stack on latest main, test once, fast-forward push)", isOn: $settings.childTabsLandingLine)
                .font(.caption)
                .toggleStyle(.checkbox)
            Text("When two or more finished child tabs push to the same remote branch, Cantrip stacks them in order, runs ship gates once on the top, and pushes together. Turn off to land one at a time.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Memory vault — remember procedures that worked (markdown notes, Obsidian-compatible)", isOn: $settings.memoryEnabled)
                .font(.caption)
                .toggleStyle(.checkbox)
            if settings.memoryEnabled {
                labeledField("Memory vault folder", text: $settings.memoryPath, prompt: "\(NSHomeDirectory())/Cantrip Memory")
                Toggle("Search memory with a local index (SQLite on this Mac, rebuilt from the notes)",
                       isOn: $settings.memorySearchIndex)
                    .font(.caption)
                    .toggleStyle(.checkbox)
            }
            if AntigravityBackend.isInstalled(customPath: settings.agyPath) {
                // Opt-ins: both send content to Google through Antigravity; off by default.
                Toggle("Use Antigravity's Gemini Flash for routing, queue plans and Done-when checks in every tab (sends those messages to Google)",
                       isOn: $settings.agyAuxiliaryRouting)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                if settings.memoryEnabled {
                    Toggle("Consolidate memory with Antigravity's Gemini Flash (sends your memory notes to Google)",
                           isOn: $settings.agyMemoryConsolidation)
                        .font(.caption)
                        .toggleStyle(.checkbox)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Panel opacity — \(Int(settings.panelOpacity * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $settings.panelOpacity, in: 0.5...1.0, step: 0.05)
            }
            Toggle("Launch at login", isOn: Binding(
                get: { settings.launchAtLogin },
                set: { settings.launchAtLogin = $0 }))
                .font(.caption)
                .toggleStyle(.checkbox)
            if let error = settings.launchAtLoginError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            Divider().opacity(0.3)
            Toggle("Remote control daemon", isOn: $settings.remoteControlEnabled)
                .font(.caption)
                .toggleStyle(.checkbox)
            if settings.remoteControlEnabled {
                Toggle("Cantrip Home — hidden always-on assistant for Chat, Tasks, and Artifacts",
                       isOn: $settings.cantripHomeEnabled)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                if settings.cantripHomeEnabled {
                    Text("Cantrip must remain running. Scheduled Home tasks use this Mac's selected backend and the Home session's model settings.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Stepper(value: $settings.cantripHomeParallelRuns,
                            in: 1...CantripHomeBackgroundRunner.maximumParallelLimit) {
                        Text("Background jobs at once: \(settings.cantripHomeParallelRuns)")
                            .font(.caption)
                    }
                    .help("Each scheduled task or incident runs in its own hidden session. Lower this if the Mac is short on memory.")
                    .onChange(of: settings.cantripHomeParallelRuns) { _, _ in
                        CantripHomeStore.shared.checkNow()
                    }
                    Toggle("Notify for background jobs", isOn: $settings.cantripHomeBackgroundNotifications)
                        .font(.caption)
                        .toggleStyle(.checkbox)
                        .help("Send Mac and push alerts when Home background jobs finish or hand off to a tab. Input-needed alerts still notify.")
                }
                MacAccessView()
                FlowLayout(spacing: 8, lineSpacing: 4) {
                    Text("Port")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("8765", text: Binding(
                        get: { String(settings.remoteControlPort) },
                        set: {
                            if let port = Int($0), (1...65535).contains(port) {
                                settings.remoteControlPort = port
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 72)
                    Button("Copy pairing token") {
                        if let token = settings.ensureRemoteControlToken() {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(token, forType: .string)
                        }
                    }
                    .font(.caption)
                    Button("Regenerate") {
                        settings.regenerateRemoteControlToken()
                    }
                    .font(.caption)
                    Button("Revoke QR") {
                        _ = PairingTicketStore.shared.revokeAll()
                    }
                    .font(.caption)
                    .help("Immediately invalidates all pending single-use QR pairing tickets.")
                }
                Text("Tailscale Serve can proxy 127.0.0.1:\(settings.remoteControlPort). Cantrip Agent also discovers an end-to-end encrypted connection automatically on the same local network. Regenerating the token disconnects paired clients.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                HStack(spacing: 8) {
                    Text("Direct port")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    RemoteLANPortField(settings: settings)
                    .help("Fixed port for the encrypted local-network connection (for example 8766), so Cantrip Agent can save this Mac's direct address. Leave empty for an automatic port.")
                }
                Text(RemoteLANStatusText.describe(settings.remoteLANStatus, pinnedPort: settings.remoteLANPort,
                                                  addresses: RemoteLANAddresses.ipv4()))
                    .font(.caption2)
                    .foregroundStyle(settings.remoteLANStatus?.fellBack == true ? Color.orange : Color.secondary)
                    .textSelection(.enabled)
                if settings.cantripHomeEnabled {
                    AppleWatchSettingsView()
                }
            }
            if let error = settings.remoteControlError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
            OpenAIEndpointSettingsView(settings: settings)
            Toggle("Show web link preview cards under replies", isOn: $settings.linkPreviewsEnabled)
                .font(.caption)
                .toggleStyle(.checkbox)
            Toggle("Search my documents' contents as context (Spotlight index)", isOn: $settings.fileRAGEnabled)
                .font(.caption)
                .toggleStyle(.checkbox)
            Toggle("Share my calendar as context (next 48h, via Calendar.app)", isOn: $settings.shareCalendar)
                .font(.caption)
                .toggleStyle(.checkbox)
                .onChange(of: settings.shareCalendar) { _, enabled in
                    if enabled { CalendarProvider.shared.refresh() }
                }
            HStack(spacing: 6) {
                Toggle("Share my location as context (enables \"what's the weather\"-style queries)", isOn: $settings.shareLocation)
                    .font(.caption)
                    .toggleStyle(.checkbox)
                    .onChange(of: settings.shareLocation) { _, enabled in
                        if enabled { LocationProvider.shared.refresh() }
                    }
                if settings.shareLocation, let loc = LocationProvider.shared.contextLine {
                    Text("· \(loc)").font(.caption).foregroundStyle(.tertiary)
                }
            }
            Divider().opacity(0.3)
            StorageUpkeepView()
            Divider().opacity(0.3)
            BackendsStatusView()
            Divider().opacity(0.3)
            MCPServersView()
            Divider().opacity(0.3)
            AgentPolicyView()
            Divider().opacity(0.3)
            CantripHooksView()
            Divider().opacity(0.3)
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Efficiency & Evals").font(.caption).foregroundStyle(.secondary)
                    Text("Local harness telemetry scoreboard and deterministic regression evals.")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer()
                Button("Efficiency & Evals…") { showEfficiencyScoreboard = true }
                    .controlSize(.small)
            }
            .sheet(isPresented: $showEfficiencyScoreboard) {
                HarnessTelemetryView()
            }
            Divider().opacity(0.3)
            SkillsSettingsView()
            Divider().opacity(0.3)
            SecretsView()
            Divider().opacity(0.3)
            CantripVersionView(busySessions: busySessions, onUpdate: onUpdate)
        }
        .padding(16)
    }

    var claudeModelPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Model").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Picker("", selection: $settings.claudeModel) {
                    Text("Default (account setting)").tag("")
                    ForEach(settings.claudeModelOptions, id: \.self) { model in
                        Text(settings.claudeModelLabel(model)).tag(model)
                    }
                }
                .labelsHidden()
                Button(action: { settings.refreshClaudeModels() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(settings.claudeRefreshInFlight)
                .accessibilityLabel("Refresh Claude Code models")
                .help("Refresh models and supported efforts from the signed-in Claude Code CLI. No chat or model request is made.")
            }
            if settings.claudeRefreshInFlight {
                Text("Refreshing Claude Code models…").font(.caption).foregroundStyle(.secondary)
            } else if let error = settings.claudeModelRefreshError {
                Text("\(error) Previously cached models are unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let date = settings.claudeCatalogUpdatedAt {
                Text("Catalog refreshed \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { settings.refreshClaudeModelsIfNeeded() }
    }

    /// Codex's model and effort pickers, from the app server's `model/list`.
    var codexModelSettings: some View {
        let selected = settings.codexAvailableModels.first { $0.id == settings.codexModel }
            ?? settings.codexAvailableModels.first(where: \.isDefault)
        return Group {
            VStack(alignment: .leading, spacing: 2) {
                Text("Model").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Picker("", selection: $settings.codexModel) {
                        Text("Default (\(settings.codexAvailableModels.first(where: \.isDefault)?.displayName ?? "Codex's choice"))").tag("")
                        ForEach(CopilotModelInfo.choices(supported: settings.codexAvailableModels.map(\.id), fallback: [],
                                                         selected: settings.codexModel), id: \.self) { model in
                            Text(settings.codexModelLabel(model)).tag(model)
                        }
                    }
                    .labelsHidden()
                    Button(action: { settings.refreshCodexModels() }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(settings.codexRefreshInFlight)
                    .accessibilityLabel("Refresh Codex models")
                    .help("Refresh the model list from Codex's app server. No chat or model request is made.")
                }
                if settings.codexRefreshInFlight {
                    Text("Refreshing Codex models…").font(.caption).foregroundStyle(.secondary)
                } else if let error = settings.codexModelRefreshError {
                    Text("\(error) Previously cached models are unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let date = settings.codexCatalogUpdatedAt {
                    Text("Models refreshed \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .onAppear { settings.refreshCodexModelsIfNeeded() }
            VStack(alignment: .leading, spacing: 2) {
                Text("Effort").font(.caption).foregroundStyle(.secondary)
                Picker("", selection: $settings.codexEffort) {
                    Text("Default (\(selected?.defaultEffort?.capitalized ?? "model default"))").tag("")
                    ForEach(CopilotModelInfo.choices(supported: selected?.efforts, fallback: ["low", "medium", "high"],
                                                     selected: settings.codexEffort), id: \.self) { effort in
                        Text(effort.capitalized).tag(effort)
                    }
                }
                .labelsHidden()
            }
        }
    }

    var selectedCopilotModelInfo: CopilotModelInfo? {
        settings.effectiveCopilotModel.flatMap { settings.copilotModelInfo($0) }
    }

    func contextHint(for model: String) -> String? {
        settings.copilotModelInfo(model)?.contextLabel.map { "\($0) max" }
    }

    var copilotEffortOptions: [(value: String, label: String)] {
        let supported = selectedCopilotModelInfo?.reasoningEfforts
        let values = CopilotModelInfo.choices(
            supported: supported, fallback: settings.copilotEffortChoices, selected: settings.copilotEffort)
        let defaultLabel = supported == [] ? "Default (effort not supported)" : "Default"
        return [("", defaultLabel)] + values.map { value in
            (value,
             (AppSettings.copilotEffortLevels.first { $0.value == value }?.label ?? value.capitalized)
                + (supported?.contains(value) == false ? " (not supported)" : ""))
        }
    }

    var copilotContextTierOptions: [String] {
        CopilotModelInfo.choices(
            supported: selectedCopilotModelInfo?.contextTiers,
            fallback: settings.copilotContextTierChoices, selected: settings.copilotContextTier)
    }

    func contextTierLabel(_ tier: String) -> String {
        let name: String
        switch tier {
        case "default": name = "Standard"
        case "long_context": name = "Long"
        default: name = tier.replacingOccurrences(of: "_", with: " ").capitalized
        }
        if selectedCopilotModelInfo?.contextTiers?.contains(tier) == false {
            return "\(name) (not supported)"
        }
        guard let tokens = selectedCopilotModelInfo?.promptTokens(for: tier) else { return name }
        return "\(name) · \(CopilotModelInfo.tokenLabel(tokens)) input"
    }

    func copilotModelLabel(_ model: String) -> String {
        if let hint = contextHint(for: model) { return "\(model) · \(hint)" }
        return model
    }

    var copilotModelOptions: [String] {
        var options = settings.copilotAvailableModels
        if !options.contains("auto") { options.insert("auto", at: 0) }
        let current = settings.copilotModel.trimmingCharacters(in: .whitespaces)
        if !current.isEmpty && !options.contains(current) { options.append(current) }
        return options
    }

    var copilotModelPicker: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Model").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Picker("", selection: $settings.copilotModel) {
                    Text("Default (\(settings.copilotFileDefaultModel ?? "auto"))").tag("")
                    ForEach(copilotModelOptions, id: \.self) { model in
                        Text(copilotModelLabel(model)).tag(model)
                    }
                }
                .labelsHidden()
                Button(action: { settings.refreshCopilotModels() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(settings.copilotRefreshInFlight)
                .accessibilityLabel("Refresh Copilot models")
                .help("Refresh models, supported efforts, and context limits from the signed-in Copilot CLI. No chat or model request is made.")
            }
            if settings.copilotRefreshInFlight {
                Text("Refreshing Copilot models…").font(.caption).foregroundStyle(.secondary)
            } else if let error = settings.copilotModelRefreshError {
                Text("\(error) Previously cached models are unchanged.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let date = settings.copilotCatalogUpdatedAt {
                Text("Catalog refreshed \(date.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            settings.refreshCopilotModelsIfNeeded()
        }
    }

    /// "Claude Code · Fable limited until 8:00 PM; Opus available", per backend with a model limit.
    var modelLimitNotes: [String] {
        BackendFallback.modelLimitNotes(label: { UsageFallbackRemote.shortScopeLabel($0, scope: $1, settings: settings) },
                                        available: { kind in
            var names: [String] = []
            for entry in settings.limitFallbackEntries + [FallbackEntry(backend: settings.backend.rawValue)] where entry.kind == kind {
                let model = settings.effectiveModel(kind, chosen: settings.resolvedModel(kind, chosen: entry.model))
                guard !model.isEmpty, BackendLimitTracker.shared.routingBlock(kind, model: model) == nil else { continue }
                let name = BackendLimitTracker.limitScopes(kind, model: model).first
                    .map { UsageFallbackRemote.shortScopeLabel(kind, scope: $0, settings: settings) } ?? settings.fallbackModelLabel(kind, model)
                if !names.contains(name) { names.append(name) }
            }
            return names
        })
    }

    /// Backups tried in order when the backend and model a run is on report the plan's usage limit.
    /// A backend can be listed again with another model, the Mac's own backend included.
    var usageLimitFallbacks: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Usage limit fallbacks").font(.caption).foregroundStyle(.secondary)
            let entries = settings.limitFallbackEntries
            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                let kind = entry.kind ?? .copilot
                HStack(spacing: 6) {
                    Text("\(index + 1).").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(kind.rawValue).font(.caption).lineLimit(1)
                    let resolvedEntryModel = settings.effectiveModel(kind, chosen: settings.resolvedModel(kind, chosen: entry.model))
                    if let block = BackendLimitTracker.shared.routingBlock(kind, model: resolvedEntryModel) {
                        switch block {
                        case .signedOut:
                            Text("signed out").font(.caption2).foregroundStyle(.orange)
                        case .usageLimit(let until):
                            Text("at its limit until \(BackendFallback.untilLabel(until))").font(.caption2).foregroundStyle(.orange)
                        case .outage(let state):
                            Text("outage until \(BackendFallback.untilLabel(state.until))").font(.caption2).foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength: 4)
                    Button { moveFallback(at: index, by: -1) } label: { Image(systemName: "chevron.up") }
                        .disabled(index == 0)
                        .help("Try earlier")
                    Button { moveFallback(at: index, by: 1) } label: { Image(systemName: "chevron.down") }
                        .disabled(index == entries.count - 1)
                        .help("Try later")
                    Button { settings.limitFallbackEntries.remove(at: index) } label: { Image(systemName: "minus.circle") }
                        .help("Remove \(settings.fallbackRun(for: entry).label)")
                }
                .buttonStyle(.borderless)
                fallbackModelPickers(at: index)
            }
            // A model at its own limit leaves the backend's other models running: say which.
            ForEach(modelLimitNotes, id: \.self) { note in
                Text(note).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            let addable = BackendKind.allCases.filter { freeFallbackModel($0) != nil }
            Menu(entries.isEmpty ? "Off — add a backup" : "Add a backup") {
                ForEach(addable) { kind in
                    let again = kind == settings.backend || entries.contains { $0.kind == kind }
                    Button(again ? "\(kind.rawValue) with another model" : settings.backendLabel(kind)) {
                        if let model = freeFallbackModel(kind) {
                            settings.limitFallbackEntries.append(FallbackEntry(backend: kind.rawValue, model: model))
                        }
                    }
                }
            }
            .font(.caption)
            .fixedSize()
            .disabled(addable.isEmpty)
            Text(entries.isEmpty
                 ? "Off: when a backend hits a usage limit or outage, the run stops and shows the error."
                 : "When a backend hits a usage limit or provider outage (HTTP 5xx, model unavailable, CLI crash, or timeout), Cantrip automatically continues the task on the first healthy backup in this exact order across tabs, Cantrip Home, background tasks, and Specialist Agents. Outage cooldowns last 5 minutes and clear automatically as soon as the provider recovers; usage limits hold until reset (an hour when unspecified). Council seats, Private Local tabs, and Local-Only agents never fail over to cloud subscriptions.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The model a new backup on `kind` would run that the chain doesn't have yet (and that isn't
    /// the Mac's own model, for its own backend): the default first, then the backend's list.
    func freeFallbackModel(_ kind: BackendKind, except index: Int? = nil) -> String? {
        let used = Set(settings.limitFallbackEntries.enumerated()
            .filter { $0.offset != index && $0.element.kind == kind }
            .map { settings.effectiveModel(kind, chosen: $0.element.model) })
        let own = kind == settings.backend ? settings.effectiveModel(kind, chosen: "") : nil
        func free(_ model: String) -> Bool {
            let effective = settings.effectiveModel(kind, chosen: model)
            return !used.contains(effective) && effective != own
        }
        if free("") { return "" }
        guard AppSettings.fallbackModelBackends.contains(kind) else { return nil }
        return settings.tabModelCatalog(for: kind).models.map(\.id).first(where: free)
    }

    /// The model and effort a backup runs with, from the backend's own lists ("Default" = the
    /// Mac's setting for that backend), leaving out models another entry of the backend runs.
    /// Backends without a model picker always run their default.
    @ViewBuilder
    func fallbackModelPickers(at index: Int) -> some View {
        if settings.limitFallbackEntries.indices.contains(index), let kind = settings.limitFallbackEntries[index].kind,
           AppSettings.fallbackModelBackends.contains(kind) {
            let entry = settings.limitFallbackEntries[index]
            let catalog = settings.tabModelCatalog(for: kind)
            let defaults = settings.tabModelDefaults(for: kind)
            let others = Set(settings.limitFallbackEntries.enumerated()
                .filter { $0.offset != index && $0.element.kind == kind }
                .map { settings.effectiveModel(kind, chosen: $0.element.model) })
                .union(kind == settings.backend ? [settings.effectiveModel(kind, chosen: "")] : [])
            let offered = catalog.models.filter { $0.id == entry.model || !others.contains($0.id) }
            let tiers = settings.tierOptions(for: kind).filter { $0.id == entry.model || !others.contains($0.id) }
            let defaultFree = entry.model.isEmpty || !others.contains(settings.effectiveModel(kind, chosen: ""))
            let runs = entry.model.isEmpty ? defaults.model : settings.resolvedModel(kind, chosen: entry.model)
            let efforts = catalog.info(runs)?.reasoningEfforts ?? []
            HStack(spacing: 8) {
                Picker("Model", selection: Binding(get: { entry.model }, set: { setFallbackModel(at: index, model: $0, effort: "") })) {
                    if defaultFree {
                        Text(defaults.model.isEmpty ? "Default model" : "Default (\(settings.pickerModelLabel(kind, defaults.model)))").tag("")
                    }
                    ForEach(tiers, id: \.id) { Text("\($0.label) — \($0.modelLabel)").tag($0.id) }
                    ForEach(offered) { Text(settings.pickerModelLabel(kind, $0.id)).tag($0.id) }
                    if !entry.model.isEmpty, ModelTier(model: entry.model) == nil, !catalog.models.contains(where: { $0.id == entry.model }) {
                        Text("\(entry.model) (not offered now)").tag(entry.model)
                    }
                }
                .help("The model \(kind.rawValue) runs as this backup")
                if !efforts.isEmpty {
                    Picker("Effort", selection: Binding(get: { entry.effort }, set: { setFallbackModel(at: index, model: entry.model, effort: $0) })) {
                        Text("Default effort").tag("")
                        ForEach(efforts, id: \.self) { Text($0).tag($0) }
                    }
                    .help("The reasoning effort it runs with")
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.small)
            .font(.caption)
            .padding(.leading, 18)
            .onAppear { settings.refreshTabModelsIfNeeded(for: kind) }
        }
    }

    func setFallbackModel(at index: Int, model: String, effort: String) {
        guard settings.limitFallbackEntries.indices.contains(index) else { return }
        settings.limitFallbackEntries[index].model = model
        settings.limitFallbackEntries[index].effort = effort
    }

    func moveFallback(at index: Int, by offset: Int) {
        var chain = settings.limitFallbackEntries
        guard chain.indices.contains(index), chain.indices.contains(index + offset) else { return }
        chain.swapAt(index, index + offset)
        settings.limitFallbackEntries = chain
    }

    func labeledField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
        }
    }
}

/// The panel's child-tab alerts: confirm Discard and Run in This Tab Instead, and show errors.
struct ChildTabAlerts: ViewModifier {
    @Binding var discarding: ChildTab?
    @Binding var requeueing: ChildTab?
    @Binding var error: String?
    let perform: (String, ChildTab) -> Void

    func body(content: Content) -> some View {
        content
            .alert(discarding.map { "Discard \u{201C}\($0.title)\u{201D}?" } ?? "Discard Child Tab?", isPresented: Binding(
                get: { discarding != nil },
                set: { if !$0 { discarding = nil } }
            ), presenting: discarding) { child in
                Button("Discard", role: .destructive) { perform("discard", child) }
                Button("Cancel", role: .cancel) {}
            } message: { child in
                Text(child.branch.map { "Its work on \($0) is deleted. The conversation stays in history." }
                     ?? "The conversation stays in history.")
            }
            .alert(requeueing.map { "Run \u{201C}\($0.title)\u{201D} in This Tab Instead?" } ?? "Run in This Tab Instead?", isPresented: Binding(
                get: { requeueing != nil },
                set: { if !$0 { requeueing = nil } }
            ), presenting: requeueing) { child in
                Button("Run Here Instead") { perform("requeue", child) }
                Button("Cancel", role: .cancel) {}
            } message: { child in
                Text("The child tab stops\(child.branch.map { " and its work on \($0) is deleted" } ?? ""). The request goes back to the front of this tab's queue.")
            }
            .alert("Child Tab", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
    }
}

/// Full native ACP profile CRUD inside the Mac Launcher Settings pane (works on macOS 14–25+
/// without requiring the macOS 26 Home Window).
private struct MacACPProfilesSettingsSection: View {
    @ObservedObject var settings: AppSettings
    @State private var editID: String?
    @State private var editPresetID: String?
    @State private var showEditor = false
    @State private var draftName = ""
    @State private var draftExecutable = ""
    @State private var draftArgs = ""
    @State private var draftWorkdir = ""
    @State private var draftEnvLines = ""
    @State private var existingEnvKeys: [String] = []
    @State private var removeEnvKeys: Set<String> = []
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var pendingDelete: ACPAgentProfile?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Default ACP agent").font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Picker("Default ACP agent", selection: $settings.acpDefaultProfileID) {
                    Text("Automatic (first available)").tag("")
                    ForEach(settings.effectiveACPProfiles) { profile in
                        Text("\(profile.name) (\(profile.commandSummary))").tag(profile.id)
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Default ACP agent")
                Button("Detect") {
                    do {
                        let res = try ACPAgentProfileStore.shared.mergeDetectedPresets()
                        settings.reloadACPProfiles()
                        errorMessage = nil
                        statusMessage = res.added == 0
                            ? "Checked PATH — no new ACP presets found."
                            : "Added \(res.added) detected ACP agent profile(s)."
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .controlSize(.small)
                Button(showEditor ? "Close Form" : "Add…") {
                    if showEditor {
                        resetDraft()
                    } else {
                        resetDraft()
                        showEditor = true
                    }
                }
                .controlSize(.small)
            }

            if let errorMessage {
                Text(errorMessage).font(.caption2).foregroundStyle(.red)
            } else if let statusMessage {
                Text(statusMessage).font(.caption2).foregroundStyle(.secondary)
            }

            if settings.effectiveACPProfiles.isEmpty {
                Text("No ACP agents configured or detected yet (OpenCode, Gemini CLI, Cursor Agent, Kiro). Click Detect or Add… to configure a custom stdio ACP agent.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(settings.effectiveACPProfiles) { profile in
                    HStack(spacing: 6) {
                        Image(systemName: ACPAgentProfileStore.resolveExecutable(profile.executable) != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(ACPAgentProfileStore.resolveExecutable(profile.executable) != nil ? .green : .orange)
                        Text(profile.name).font(.caption.weight(.medium))
                        Text(profile.commandSummary).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button("Edit") { beginEdit(profile) }
                            .controlSize(.mini)
                            .accessibilityLabel("Edit \(profile.name)")
                        Button("Remove", role: .destructive) { pendingDelete = profile }
                            .controlSize(.mini)
                            .accessibilityLabel("Remove \(profile.name)")
                    }
                }
            }

            if showEditor {
                VStack(alignment: .leading, spacing: 5) {
                    Text(editID == nil ? "Add ACP Agent Profile" : "Edit ACP Agent Profile")
                        .font(.caption.weight(.semibold))
                    TextField("Display name (e.g. OpenCode)", text: $draftName)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ACP agent display name")
                    TextField("Executable (e.g. opencode or /usr/local/bin/agent)", text: $draftExecutable)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ACP agent executable")
                    TextField("Arguments (e.g. acp)", text: $draftArgs)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ACP agent arguments")
                    TextField("Working directory override (optional project folder)", text: $draftWorkdir)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ACP agent working directory")
                    if !existingEnvKeys.isEmpty {
                        HStack(spacing: 8) {
                            Text("Saved env (uncheck to remove):").font(.caption2).foregroundStyle(.secondary)
                            ForEach(existingEnvKeys, id: \.self) { key in
                                Toggle(key, isOn: Binding(
                                    get: { !removeEnvKeys.contains(key) },
                                    set: { keep in
                                        if keep { removeEnvKeys.remove(key) }
                                        else { removeEnvKeys.insert(key) }
                                    }
                                ))
                                .toggleStyle(.checkbox)
                                .font(.caption2.monospaced())
                            }
                        }
                    }
                    TextField("Environment (KEY=VALUE, comma or newline separated)", text: $draftEnvLines)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("ACP agent environment variables")
                    HStack(spacing: 6) {
                        Button(editID == nil ? "Save Profile" : "Update Profile") { saveDraft() }
                            .controlSize(.small)
                            .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || draftExecutable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button("Cancel") { resetDraft() }
                            .controlSize(.small)
                    }
                }
                .padding(8)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .alert(
            pendingDelete.map { "Remove “\($0.name)”?" } ?? "Remove ACP Agent?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { target in
            Button("Remove", role: .destructive) {
                do {
                    _ = try ACPAgentProfileStore.shared.delete(id: target.id)
                    if settings.acpDefaultProfileID == target.id {
                        settings.acpDefaultProfileID = ""
                    }
                    settings.reloadACPProfiles()
                    if editID == target.id { resetDraft() }
                    errorMessage = nil
                    statusMessage = "Removed “\(target.name)”."
                } catch {
                    errorMessage = error.localizedDescription
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { target in
            Text(settings.acpDefaultProfileID == target.id
                 ? "Deletes this saved ACP agent profile from your Mac. Because “\(target.name)” is your default ACP agent, new ACP tabs will return to Automatic."
                 : "Deletes this saved ACP agent profile from your Mac.")
        }
    }

    private func beginEdit(_ profile: ACPAgentProfile) {
        editID = profile.id
        editPresetID = profile.presetID
        draftName = profile.name
        draftExecutable = profile.executable
        draftArgs = profile.arguments.joined(separator: " ")
        draftWorkdir = profile.workingDirectory ?? ""
        draftEnvLines = ""
        existingEnvKeys = profile.environment.keys.sorted()
        removeEnvKeys = []
        errorMessage = nil
        showEditor = true
    }

    private func resetDraft() {
        editID = nil
        editPresetID = nil
        draftName = ""
        draftExecutable = ""
        draftArgs = ""
        draftWorkdir = ""
        draftEnvLines = ""
        existingEnvKeys = []
        removeEnvKeys = []
        showEditor = false
    }

    private func saveDraft() {
        let trimmedName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExe = draftExecutable.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedArgs = draftArgs.split(whereSeparator: \.isWhitespace).map(String.init)
        let id = editID ?? UUID().uuidString
        let existing = ACPAgentProfileStore.shared.loadProfiles().first(where: { $0.id == id })
        let identityChanged = existing.map { $0.executable != trimmedExe || $0.arguments != parsedArgs } ?? false
        var env = identityChanged ? [:] : (existing?.environment ?? [:])
        for key in removeEnvKeys { env.removeValue(forKey: key) }
        for raw in draftEnvLines.components(separatedBy: CharacterSet(charactersIn: "\n,")) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else {
                errorMessage = "Environment entries must use KEY=VALUE format."
                return
            }
            let k = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let v = String(line[line.index(after: eq)...])
            if !k.isEmpty { env[k] = v }
        }
        let workdir = draftWorkdir.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = ACPAgentProfile(
            id: id,
            name: trimmedName,
            executable: trimmedExe,
            arguments: parsedArgs,
            environment: env,
            workingDirectory: workdir.isEmpty ? nil : workdir,
            presetID: editPresetID,
            enabled: true
        )
        do {
            _ = try ACPAgentProfileStore.shared.upsert(profile)
            settings.reloadACPProfiles()
            if settings.acpDefaultProfileID.isEmpty { settings.acpDefaultProfileID = profile.id }
            errorMessage = nil
            statusMessage = identityChanged && !(existing?.environment.isEmpty ?? true)
                ? "Saved “\(profile.name)” (previous hidden env vars cleared due to command change)."
                : "Saved “\(profile.name)”."
            resetDraft()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
