import SwiftUI
import AppKit
import Combine

extension LauncherView {
    // MARK: - Extensions (plugins)

    /// A plugin's dashboard, as a right-side pane. Definite height (the
    /// transcript's max) because a WKWebView has no intrinsic size and the
    /// panel lays out with fixedSize(vertical: true).
    func pluginSidebar(_ plugin: Plugin) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(plugin.panelTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: { pluginReloadToken += 1 }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Reload the plugin page")
                Button(action: { activePluginPanelID = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Close this dashboard")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            PluginPanelView(plugin: plugin, reloadToken: pluginReloadToken) { prompt in
                session.submit(prompt)
            }
            .id(plugin.id)
            .frame(height: metrics.transcriptMaxHeight)
        }
        .frame(width: CGFloat(pluginPaneUserWidth), alignment: .topLeading)
    }

    var extensionsPopover: some View {
        Group {
            if let plugin = pendingApproval {
                approvalCard(plugin)
            } else {
                pluginList
            }
        }
        .frame(width: 340)
    }

    var pluginList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Extensions")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if pluginManager.plugins.isEmpty {
                Text("No plugins installed. Drop a folder containing a manifest.json into the plugins directory — PLUGINS.md in the repo has the format and a starter example.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(pluginManager.plugins) { plugin in
                pluginRow(plugin)
            }
            Divider()
            HStack {
                Button("Open Plugins Folder") {
                    NSWorkspace.shared.open(PluginManager.pluginsDirectory)
                }
                Spacer()
                Button("Rescan") { pluginManager.reload() }
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
    }

    func pluginRow(_ plugin: Plugin) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(plugin.manifest.name)
                        .font(.callout)
                    if let version = plugin.manifest.version {
                        Text("v\(version)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    if pluginManager.isEnabled(plugin), !pluginManager.isApproved(plugin) {
                        // Manifest changed since approval (or never approved):
                        // stays inert until the user re-reviews it.
                        Text("needs approval")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                if let description = plugin.manifest.description {
                    Text(description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer()
            if pluginManager.isActive(plugin), plugin.panelURL != nil {
                Button(action: {
                    activePluginPanelID =
                        activePluginPanelID == plugin.id ? "" : plugin.id
                }) {
                    Image(systemName: "sidebar.trailing")
                        .font(.system(size: 12))
                        .foregroundStyle(activePluginPanelID == plugin.id
                                         ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(activePluginPanelID == plugin.id
                      ? "Hide this plugin's dashboard"
                      : "Show this plugin's dashboard")
            }
            // The toggle reflects ACTIVE (enabled + approved): a plugin
            // whose manifest changed since approval reads as OFF, and
            // switching it on re-opens the approval card.
            Toggle("", isOn: Binding(
                get: { pluginManager.isActive(plugin) },
                set: { on in
                    if on, !pluginManager.isApproved(plugin) {
                        pendingApproval = plugin // approve-on-install gate
                    } else {
                        pluginManager.setEnabled(plugin, on)
                        if !on, activePluginPanelID == plugin.id {
                            activePluginPanelID = ""
                        }
                    }
                }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
        }
    }

    func approvalCard(_ plugin: Plugin) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Approve “\(plugin.manifest.name)”?")
                .font(.callout.weight(.semibold))
            if let description = plugin.manifest.description {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("This plugin provides:")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if plugin.capabilitySummary.isEmpty {
                Text("• Nothing — the manifest declares no panel or MCP servers.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(plugin.capabilitySummary, id: \.self) { line in
                Text("• \(line)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Dashboard pages run with full network access; MCP server commands run as your user. Approval is tied to this exact manifest — any edit asks again.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { pendingApproval = nil }
                Button("Approve & Enable") {
                    pluginManager.approve(plugin)
                    pluginManager.setEnabled(plugin, true)
                    pendingApproval = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
    }

    func keycap(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    /// Progress + pending queue: what's running now and what runs next.
    var queueView: some View {
        VStack(alignment: .leading, spacing: 4) {
            if session.pendingInputs.contains(where: { $0.kind == .secret }) {
                Button("Enter password securely") {
                    showingInputRequests = true
                }
                .buttonStyle(.bordered)
            }
            if let request = session.chatInputRequest {
                Text("Question waiting: \(request.title). Use Auto to reply.").font(.caption).foregroundStyle(.secondary)
            }
            if session.isStreaming {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(session.currentActivity.map { "Now: \($0.title)" }
                         ?? session.statusText.map { "Now: \($0)" }
                         ?? "Working…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Picker("Delivery", selection: $deliveryMode) {
                        ForEach(MessageDeliveryMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("Auto interprets your message; choose a mode to override it.")
                    if session.effectiveBackendKind == .claudeCode {
                        keycap("⌥↩", "add context")
                    }
                    keycap("⌘↩", "interrupt")
                }
            }
            if let status = session.deliveryStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.queuePaused {
                // Stop paused the queue; it runs again only when asked.
                Button {
                    session.resumeQueue()
                } label: {
                    Label("Resume queue", systemImage: "play.circle")
                }
                .font(.caption)
                .help("Run the queued messages again, from the first one")
            }
            ForEach(Array(session.queued.enumerated()), id: \.offset) { index, item in
                HStack(spacing: 6) {
                    Text("\(index + 1)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .background(Circle().fill(.quaternary))
                    PromptTextView(text: item.text)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if let plan = session.queuePlans[item.id] {
                        Text(plan.reason)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(plan.kind == .fork ? AnyShapeStyle(ChildTabColors.lane) : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(plan.kind == .fork ? AnyShapeStyle(ChildTabColors.lane.opacity(0.13)) : AnyShapeStyle(.quaternary),
                                        in: Capsule())
                            .layoutPriority(-1)
                            .help(plan.reason)
                    }
                    if session.supportsChildTabs {
                        let unavailable = manager.childTabs.forkUnavailableReason(session)
                        Button(action: { forkQueued(item.id) }) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(unavailable == nil ? AnyShapeStyle(ChildTabColors.lane) : AnyShapeStyle(.tertiary))
                        }
                        .buttonStyle(.plain)
                        .disabled(unavailable != nil)
                        .help(unavailable ?? "Run in a child tab: its own tab and branch, merged back when it's done.")
                        .accessibilityLabel("Run in Child Tab")
                        .accessibilityHint(unavailable ?? "")
                    }
                    if session.queued.count > 1 {
                        Button(action: { try? session.moveQueued(id: item.id, toIndex: max(0, index - 1)) }) {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(index == 0 ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.secondary))
                        }
                        .buttonStyle(.plain)
                        .disabled(index == 0)
                        .help("Move earlier in queue")
                        .accessibilityLabel("Move earlier in queue")
                        Button(action: { try? session.moveQueued(id: item.id, toIndex: min(session.queued.count - 1, index + 1)) }) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(index >= session.queued.count - 1 ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.secondary))
                        }
                        .buttonStyle(.plain)
                        .disabled(index >= session.queued.count - 1)
                        .help("Move later in queue")
                        .accessibilityLabel("Move later in queue")
                    }
                    Button(action: { session.sendQueuedNow(id: item.id) }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Send now, without waiting. Anything already running keeps going in the background.")
                    .accessibilityLabel("Send now")
                    Button(action: { session.removeQueued(at: index) }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove from queue")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    var attachmentChips: some View {
        HStack(spacing: 8) {
            ForEach(Array(session.attachments.enumerated()), id: \.offset) { index, path in
                ZStack(alignment: .topTrailing) {
                    if let image = NSImage(contentsOfFile: path),
                       ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "svg"]
                           .contains((path as NSString).pathExtension.lowercased()) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(.white.opacity(0.2)))
                            .help(path)
                    } else {
                        VStack(spacing: 2) {
                            Image(nsImage: AppCatalog.shared.icon(
                                for: URL(fileURLWithPath: path)))
                                .resizable()
                                .frame(width: 28, height: 28)
                            Text((path as NSString).lastPathComponent)
                                .font(.system(size: 8))
                                .lineLimit(1)
                                .frame(width: 48)
                        }
                        .frame(width: 52, height: 44)
                        .help(path)
                    }
                    Button(action: { session.attachments.remove(at: index) }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.white, .black.opacity(0.6))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 5, y: -5)
                }
            }
            Text("attached — will be analyzed with your next question")
                .font(.caption)
                .foregroundStyle(.tertiary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    var placeholder: String {
        session.isLocalPrivate ? "Private Local - saved, self-hosted models"
            : session.isPrivate ? "Private — nothing is saved" : "How can I help you?"
    }

    /// Dropdown row labels: backend + its currently selected model.
    func pickerLabel(for kind: BackendKind) -> String {
        switch kind {
        case .claudeCode:
            let model = settings.claudeModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Claude Code" : "Claude Code · \(model)"
        case .copilot:
            if let model = settings.effectiveCopilotModel {
                return "Copilot · \(model)"
            }
            return "Copilot"
        case .copilotRemote:
            return "Copilot Remote · \(settings.acpAddress)"
        case .codex:
            let model = settings.codexModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Codex" : "Codex · \(settings.codexModelLabel(model))"
        case .antigravity:
            let model = settings.agyModel.trimmingCharacters(in: .whitespaces)
            return model.isEmpty ? "Antigravity" : "Antigravity · \(model)"
        case .localModel:
            return "Local · \(settings.localModel)"
        }
    }

    /// Backend + model, shown subtly since the placeholder no longer does.
    var backendBadge: String {
        if session.isLocalPrivate {
            return (try? session.privateLocalConfiguration())?.api == .openAI
                ? "Private Local - OpenAI-compatible" : "Private Local - Ollama"
        }
        // The tab's own model on its backend, else the Mac's.
        let own = session.ownModelSelection?.model.trimmingCharacters(in: .whitespaces) ?? ""
        switch session.effectiveBackendKind {
        case .claudeCode:
            let model = own.isEmpty ? settings.claudeModel.trimmingCharacters(in: .whitespaces) : own
            return model.isEmpty ? "Claude Code" : "Claude Code · \(model)"
        case .copilot:
            if let model = own.isEmpty ? settings.effectiveCopilotModel : own {
                return "Copilot · \(model)"
            }
            return "Copilot"
        case .copilotRemote:
            return "Copilot Remote · \(settings.acpAddress)"
        case .codex:
            let model = own.isEmpty ? settings.codexModel.trimmingCharacters(in: .whitespaces) : own
            return model.isEmpty ? "Codex" : "Codex · \(settings.codexModelLabel(model))"
        case .antigravity:
            let model = own.isEmpty ? settings.agyModel.trimmingCharacters(in: .whitespaces) : own
            return model.isEmpty ? "Antigravity" : "Antigravity · \(model)"
        case .localModel: return settings.localModel
        }
    }

    // MARK: - Workdir & git

    var isGitRepo: Bool {
        FileManager.default.fileExists(atPath: session.workdir + "/.git")
    }

    func pickWorkdir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: session.workdir)
        panel.prompt = "Use as Working Directory"
        if panel.runModal() == .OK, let url = panel.url {
            session.workdir = url.path
        }
    }

    // ── Council mode: pick model seats; same backend may hold several ──

    var councilMenu: some View {
        Menu {
            Toggle(isOn: Binding(
                get: { session.councilMode },
                set: { session.councilMode = $0 })) {
                Text("Council mode")
            }
            .disabled(settings.councilMembers.count < 2)

            Picker("Convene for", selection: Binding(
                get: { settings.councilScope },
                set: { settings.councilScope = $0 })) {
                Text("Planning & review only").tag("planReview")
                Text("Every message").tag("always")
            }

            if !settings.councilMembers.isEmpty {
                Section("Seats (click to remove)") {
                    ForEach(settings.councilMembers) { member in
                        Button {
                            settings.councilMembers.removeAll { $0.id == member.id }
                            if settings.councilMembers.count < 2 { session.councilMode = false }
                        } label: {
                            Label(member.label, systemImage: "minus.circle")
                        }
                    }
                }
            }

            Section("Add a seat") {
                Menu("Claude Code") {
                    councilModelButtons(backend: .claudeCode,
                                        models: AppSettings.claudeModelAliases)
                }
                Menu("Copilot") {
                    councilModelButtons(backend: .copilot,
                                        models: settings.copilotAvailableModels)
                }
                Menu("Codex") {
                    councilModelButtons(backend: .codex,
                                        models: settings.codexAvailableModels.map(\.id))
                }
                Menu("Antigravity") {
                    councilModelButtons(backend: .antigravity,
                                        models: settings.agyAvailableModels)
                }
                Menu("Local Model") {
                    councilModelButtons(backend: .localModel,
                                        models: [settings.localModel].filter { !$0.isEmpty })
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: session.councilMode ? "person.3.fill" : "person.3")
                    .font(.system(size: 13))
                if session.councilMode {
                    Text("\(settings.councilMembers.count)")
                        .font(.caption)
                }
            }
            .foregroundStyle(session.councilMode ? Color.accentColor : Color.secondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(session.councilMode
              ? "Council mode ON: \(settings.councilMembers.map(\.label).joined(separator: " + ")) answer in parallel; \(settings.backendLabel(settings.backend)) chairs the verdict"
              : "Council mode — pick 2+ model seats, then every prompt gets parallel answers and a joint verdict")
    }

    @ViewBuilder
    func councilModelButtons(backend: BackendKind, models: [String]) -> some View {
        Button("Configured default") { addCouncilSeat(backend: backend, model: "") }
        ForEach(models, id: \.self) { model in
            Button(settings.fallbackModelLabel(backend, model)) {
                addCouncilSeat(backend: backend, model: model)
            }
        }
    }

    func addCouncilSeat(backend: BackendKind, model: String) {
        let member = CouncilMember(backend: backend.rawValue, model: model)
        guard !settings.councilMembers.contains(member),
              settings.councilMembers.count < 8 else { return }
        settings.councilMembers.append(member)
        if settings.councilMembers.count >= 2 { session.councilMode = true }
    }

    var gitMenu: some View {
        Menu {
            Button("Summarize repo status") {
                session.submit("Run `git status` and `git log --oneline -10` here and summarize what's going on in this repo, briefly.")
            }
            Button("Commit message from staged diff") {
                session.submit("Run `git diff --staged`. If nothing is staged, say so. Otherwise write one concise conventional commit message for it — output only the message in a code block.")
            }
            Button("Review uncommitted changes") {
                session.submit("Run `git diff` and `git diff --staged` and review the changes: bugs, risks, missed edge cases. Be specific and brief.")
            }
            Button("Review branch vs default") {
                session.submit("Determine this repo's default branch, then review `git diff <default>...HEAD`: summarize the changeset and flag any issues.")
            }
        } label: {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Git quick actions (\((session.workdir as NSString).lastPathComponent))")
    }

    // MARK: - Command (skill) typeahead

    /// The window height request: normally the measured content, but when
    /// the floating dropdown reaches past the content's bottom the window
    /// extends downward to contain it (top edge is fixed, so existing UI
    /// never moves — the panel just gains room underneath). The dropdown
    /// bottom is arithmetic — composer bottom + capped list height — so
    /// no geometry needs measuring through the offset.
    func reportSize() {
        var size = measuredContentSize
        if lowerSectionVisible, hasSuggestions, inputBarFrame != .zero {
            let dropdownBottom = inputBarFrame.maxY
                + min(max(suggestionListHeight, 1), 320)
            size.height = max(size.height, dropdownBottom + 16)
        }
        onSizeChange(size)
    }

    /// Below the composer, sections give up whatever height extra
    /// composer lines take, so the panel keeps its size instead of
    /// pushing the tabs out of the height-capped window.
    var lowerSectionMaxHeight: CGFloat {
        let growth = composerOneLineHeight.isFinite ? max(0, composerHeight - composerOneLineHeight) : 0
        return max(160, metrics.transcriptMaxHeight - growth)
    }

    /// The section below the input bar exists (transcript, terminal,
    /// history, or usage) — i.e. there is content for suggestions to
    /// float over.
    var lowerSectionVisible: Bool {
        showTerminal || showUsage || showHistory || artifactsVisible
            || !session.messages.isEmpty || session.statusText != nil
    }

    var hasSuggestions: Bool {
        !session.isLocalPrivate && (appSuggestion != nil
            || slashToken != nil
            || showsMentionSuggestions
            || (!fileSearch.results.isEmpty && !browsingList))
    }

    /// The suggestion rows themselves, shared between the inline layout
    /// (empty panel) and the floating overlay.
    @ViewBuilder var suggestionRows: some View {
        if showsMentionSuggestions {
            mentionSuggestionRows
        } else {
            if let suggestion = appSuggestion {
                appSuggestionRow(suggestion)
            }
            if slashToken != nil {
                commandSuggestionRows
            }
            if !fileSearch.results.isEmpty && !browsingList {
                fileResultsRows
            }
        }
    }

    /// The rows in a scroll container capped at 320pt. A ScrollView is
    /// greedy (it takes whatever height it's offered), so the rows'
    /// natural height is measured and the frame pinned to
    /// min(content, cap): short lists hug their content, long lists
    /// scroll instead of growing the dropdown or the panel.
    var suggestionList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    suggestionRows
                }
                .background(GeometryReader { geo in
                    Color.clear.preference(key: SuggestionListHeightKey.self,
                                           value: geo.size.height)
                })
            }
            // Keyboard selection keeps the highlighted command or tab in view.
            .onChange(of: commandHighlight) { _, index in
                if let index { proxy.scrollTo("command-\(index)") }
            }
            .onChange(of: mentionHighlight) { _, index in
                if let index { proxy.scrollTo("mention-\(index)") }
            }
        }
        .frame(height: min(max(suggestionListHeight, 1), 320))
        .onPreferenceChange(SuggestionListHeightKey.self) {
            suggestionListHeight = $0
            reportSize() // dropdown height feeds the window's extent
        }
        // Preferences don't fire on removal, so reset — otherwise the
        // next appearance flashes one frame at the previous height, and
        // the window would keep the dropdown's extra room. Guarded: when
        // the list is merely MOVING between the inline site and the
        // floating overlay (hasSuggestions still true), the other
        // instance may already have re-reported the same height — its
        // preference won't fire again for an unchanged value, so zeroing
        // here after it appeared would stick the dropdown at 1pt.
        .onDisappear {
            if !hasSuggestions { suggestionListHeight = 0 }
            reportSize()
        }
    }

    /// Floating dropdown: opaque enough to read over the transcript,
    /// shadowed so it reads as a layer, and never part of the layout —
    /// showing or dismissing it cannot move or resize anything.
    var suggestionsOverlay: some View {
        suggestionList
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.white.opacity(0.12)))
            .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
            .padding(.horizontal, 8)
    }

    var commandSuggestionRows: some View {
        let matches = commandMatches
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(matches.enumerated()), id: \.element.command.name) { index, match in
                commandRow(match.command, highlighted: index == commandHighlight)
                    .id("command-\(index)")
            }
            if matches.isEmpty, commandsLoading {
                commandInfoRow("Loading commands…")
            } else if matches.isEmpty, slashToken?.isEmpty == false {
                commandInfoRow("No matching commands. Return sends your text as typed.")
            }
            if let status = currentCommandList?.status {
                commandInfoRow(status)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command suggestions")
    }

    func commandInfoRow(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
    }

    func commandRow(_ command: BackendCommand, highlighted: Bool) -> some View {
        let unavailable = command.availability == .unavailable
        let choice = BackendCommandFilter.choose(command, canOpenModelSettings: canOpenModelSettingsFromCommand)
        let detail = unavailable || command.availability == .cantrip ? (command.note ?? command.description) : command.description
        return Button(action: { chooseCommand(command, viaTab: false) }) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: Self.commandIcon(command.kind))
                    .font(.system(size: 12))
                    .foregroundStyle(unavailable ? Color.secondary : Color.accentColor)
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(command.title)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .layoutPriority(2)
                if let hint = command.inputHint {
                    Text(hint)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .layoutPriority(0)
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 6)
                Text(command.source)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
                if highlighted, !unavailable {
                    keycap("↩", { if case .insert(_, true) = choice { return "run" }; return "insert" }())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(highlighted ? Color.accentColor.opacity(0.18) : Color.clear)
            .opacity(unavailable ? 0.55 : 1)
        }
        .buttonStyle(.plain)
        .disabled(unavailable)
        .help(unavailable ? (command.note ?? "Not available in Cantrip") : command.description)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.commandAccessibilityLabel(command))
        .accessibilityHint(unavailable ? "" : {
            switch choice {
            case .insert(_, true): return "Runs the command"
            case .openModelSettings: return "Opens this tab's model settings"
            default: return "Inserts the command"
            }
        }())
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    static func commandIcon(_ kind: BackendCommand.Kind) -> String {
        switch kind {
        case .builtin: return "command"
        case .custom: return "text.badge.star"
        case .skill: return "wand.and.stars"
        case .cantrip: return "puzzlepiece.extension"
        }
    }

    static func commandAccessibilityLabel(_ command: BackendCommand) -> String {
        var parts = [command.title]
        if !command.description.isEmpty { parts.append(command.description) }
        parts.append(command.source)
        if let note = command.note { parts.append(note) }
        if command.availability == .unavailable { parts.append("unavailable") }
        return parts.joined(separator: ", ")
    }

    // MARK: - Command suggestions

    /// The command name being typed, unless the suggestions were dismissed for this text.
    var slashToken: String? {
        guard !session.isLocalPrivate, !browsingList, dismissedSlashText != query else { return nil }
        return BackendCommandFilter.slashToken(query)
    }

    /// This tab's list, or Cantrip's own scripts until the backend's list arrives.
    var currentCommandList: BackendCommandList? {
        if commandListSession == session.id, let commandList { return commandList }
        return nil
    }

    var commandMatches: [BackendCommandFilter.Match] {
        guard let token = slashToken else { return [] }
        let commands = currentCommandList?.commands
            ?? BackendCommandParsers.cantripScripts(CommandRegistry.shared.commands.map { ($0.name, $0.description) })
        return BackendCommandFilter.matches(token: token, in: commands)
    }

    var canOpenModelSettingsFromCommand: Bool {
        !session.isLocalPrivate && session.modelSettingsUnavailableReason == nil
    }

    func loadCommands() {
        let chat = session
        CommandRegistry.shared.reload()
        commandsLoading = true
        Task { @MainActor in
            let list = await BackendCommandCatalog.shared.list(for: chat)
            guard chat.id == session.id else { return }
            commandList = list
            commandListSession = chat.id
            commandsLoading = false
            resetCommandHighlight()
        }
    }

    func commandQueryChanged(from oldValue: String, to newValue: String) {
        if dismissedSlashText != nil, dismissedSlashText != newValue { dismissedSlashText = nil }
        let wasOpen = BackendCommandFilter.slashToken(oldValue) != nil
        guard slashToken != nil else { commandHighlight = nil; return }
        if !wasOpen {
            loadCommands()
            let count = commandMatches.count
            if count > 0 {
                AccessibilityNotification.Announcement(count == 1 ? "1 command" : "\(count) commands").post()
            }
        }
        resetCommandHighlight()
    }

    func resetCommandHighlight() {
        guard let token = slashToken else { commandHighlight = nil; return }
        commandHighlight = BackendCommandFilter.defaultHighlight(token: token, matches: commandMatches)
    }

    /// Up/Down move through the suggestions, Tab inserts, Escape hides them for this text.
    func handleCommandKey(_ press: KeyPress) -> KeyPress.Result {
        if showsMentionSuggestions, press.modifiers.intersection([.command, .option, .control]).isEmpty {
            return handleMentionKey(press)
        }
        guard slashToken != nil, press.modifiers.intersection([.command, .option, .control]).isEmpty else {
            return .ignored
        }
        let matches = commandMatches
        let choosable = matches.indices.filter { matches[$0].command.availability != .unavailable }
        switch press.key {
        case .escape:
            dismissedSlashText = query
            commandHighlight = nil
            return .handled
        case .tab:
            guard !press.modifiers.contains(.shift) else { return .ignored }
            guard let index = commandHighlight.flatMap({ matches.indices.contains($0) ? $0 : nil }) ?? choosable.first
            else { return .handled }
            chooseCommand(matches[index].command, viaTab: true)
            return .handled
        case .downArrow, .upArrow:
            guard !choosable.isEmpty else { return .handled }
            let down = press.key == .downArrow
            if let current = commandHighlight, let position = choosable.firstIndex(of: current) {
                let next = (position + (down ? 1 : choosable.count - 1)) % choosable.count
                commandHighlight = choosable[next]
            } else {
                commandHighlight = down ? choosable.first : choosable.last
            }
            return .handled
        default:
            return .ignored
        }
    }

    func chooseCommand(_ command: BackendCommand, viaTab: Bool) {
        switch BackendCommandFilter.choose(command, viaTab: viaTab, canOpenModelSettings: canOpenModelSettingsFromCommand) {
        case .none:
            return
        case .openModelSettings:
            query = ""
            modelSettingsSession = session
        case .insert(let text, let send):
            commandHighlight = nil
            if send {
                query = text.trimmingCharacters(in: .whitespaces)
                submit()
            } else {
                query = text
                inputFocused = true
            }
        }
    }

    // MARK: - Tab mentions

    var currentMentions: [TabMentions.Pick] { tabMentions[session.id] ?? [] }

    /// The caret in the composer, when its field editor shows this text (end of text otherwise).
    var composerCaret: String.Index? {
        guard let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == query else { return nil }
        let range = editor.selectedRange()
        guard range.length == 0 else { return nil }
        return Range(NSRange(location: range.location, length: 0), in: query)?.lowerBound
    }

    /// The "@query" being typed, unless its list was dismissed.
    var mentionToken: (at: String.Index, query: String)? {
        guard !manager.showingRemote, !browsingList, TabMentions.supportsMentions(session),
              let found = TabMentions.query(in: query, caret: composerCaret),
              dismissedMention != mentionPlace(found.at, in: query),
              !TabMentions.isPicked(at: found.at, in: query, picks: currentMentions) else { return nil }
        return found
    }

    func mentionPlace(_ at: String.Index, in text: String) -> String {
        "\(session.id) \(text.distance(from: text.startIndex, to: at))"
    }

    var mentionCandidates: [TabMentions.Candidate] {
        TabMentions.candidates(for: session, in: manager)
    }

    var mentionMatches: [TabMentions.Candidate] {
        guard let token = mentionToken else { return [] }
        return TabMentions.matches(token.query, in: mentionCandidates)
    }

    /// Shown while an "@query" is typed and there are tabs to mention. A space with no match
    /// means the "@" was ordinary text.
    var showsMentionSuggestions: Bool {
        guard let token = mentionToken else { return false }
        let candidates = mentionCandidates
        guard !candidates.isEmpty else { return false }
        return !TabMentions.matches(token.query, in: candidates).isEmpty || !token.query.contains(where: \.isWhitespace)
    }

    var mentionSuggestionRows: some View {
        let matches = mentionMatches
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, candidate in
                mentionRow(candidate, highlighted: index == mentionHighlight)
                    .id("mention-\(index)")
            }
            if matches.isEmpty, let token = mentionToken {
                commandInfoRow("No open tab matches “\(token.query)”. Return sends your text as typed.")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tab suggestions")
    }

    func mentionRow(_ candidate: TabMentions.Candidate, highlighted: Bool) -> some View {
        let isChild = candidate.parentTitle != nil
        return Button(action: { chooseMention(candidate) }) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: isChild ? "arrow.triangle.branch" : "macwindow")
                    .font(.system(size: 12))
                    .foregroundStyle(isChild ? AnyShapeStyle(ChildTabColors.lane) : AnyShapeStyle(Color.accentColor))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                Text(candidate.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .layoutPriority(2)
                if !candidate.detail.isEmpty {
                    Text(candidate.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
                Spacer(minLength: 6)
                if highlighted {
                    keycap("↩", "mention")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .background(highlighted ? Color.accentColor.opacity(0.18) : Color.clear)
        }
        .buttonStyle(.plain)
        .help(candidate.detail.isEmpty ? "Mention “\(candidate.title)”" : "Mention “\(candidate.title)” · \(candidate.detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(candidate.accessibilityLabel)
        .accessibilityHint("Mentions this tab, so the model looks into exactly this tab")
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    /// Picked tabs, each sent with its ID; removing one removes its "@Label" from the text.
    var mentionChips: some View {
        HStack(spacing: 6) {
            ForEach(currentMentions, id: \.self) { mention in
                HStack(spacing: 3) {
                    Text("@" + mention.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button(action: { removeMention(mention) }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove mention")
                    .accessibilityLabel("Remove mention \(mention.label)")
                }
                .padding(.leading, 8)
                .padding(.trailing, 4)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.13), in: Capsule())
                .help("Sent with this tab's ID: the model looks into exactly “\(mention.label)”.")
            }
            Text("mentioned — the model looks into exactly these tabs")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mentioned tabs")
    }

    func mentionQueryChanged(from oldValue: String, to newValue: String) {
        let kept = TabMentions.remaining(currentMentions, in: newValue)
        if kept != currentMentions { tabMentions[session.id] = kept.isEmpty ? nil : kept }
        let found = TabMentions.query(in: newValue, caret: composerCaret)
        if let dismissed = dismissedMention, found.map({ mentionPlace($0.at, in: newValue) }) != dismissed {
            dismissedMention = nil
        }
        guard showsMentionSuggestions else { mentionHighlight = nil; return }
        let matches = mentionMatches
        let wasOpen = TabMentions.query(in: oldValue) != nil && mentionHighlight != nil
        mentionHighlight = matches.isEmpty ? nil : 0
        if !wasOpen {
            AccessibilityNotification.Announcement(matches.count == 1 ? "1 tab" : "\(matches.count) tabs").post()
        }
    }

    /// Up/Down move through the tabs, Tab mentions one, Escape hides the list for this "@".
    func handleMentionKey(_ press: KeyPress) -> KeyPress.Result {
        let matches = mentionMatches
        switch press.key {
        case .escape:
            if let token = mentionToken { dismissedMention = mentionPlace(token.at, in: query) }
            mentionHighlight = nil
            return .handled
        case .tab:
            guard !press.modifiers.contains(.shift) else { return .ignored }
            guard let index = mentionHighlight.flatMap({ matches.indices.contains($0) ? $0 : nil }) ?? matches.indices.first
            else { return .handled }
            chooseMention(matches[index])
            return .handled
        case .downArrow, .upArrow:
            guard !matches.isEmpty else { return .handled }
            let down = press.key == .downArrow
            if let current = mentionHighlight, matches.indices.contains(current) {
                mentionHighlight = (current + (down ? 1 : matches.count - 1)) % matches.count
            } else {
                mentionHighlight = down ? 0 : matches.count - 1
            }
            return .handled
        default:
            return .ignored
        }
    }

    func chooseMention(_ candidate: TabMentions.Candidate) {
        guard let token = mentionToken else { return }
        let result = TabMentions.insert(candidate, at: token.at, caret: composerCaret, in: query,
                                        label: TabMentions.uniqueLabel(for: candidate, among: currentMentions))
        let caret = NSRange(result.caret..<result.caret, in: result.text).location
        query = result.text
        tabMentions[session.id] = currentMentions.filter { !($0.id == candidate.id && $0.label == result.label) }
            + [TabMentions.Pick(label: result.label, id: candidate.id)]
        mentionHighlight = nil
        inputFocused = true
        placeComposerCaret(at: caret, in: result.text)
        AccessibilityNotification.Announcement("Mentioned \(candidate.title)").post()
    }

    /// Puts the caret after a picked mention. Return ends the field's editing and refocusing
    /// selects all of its text, so this waits for the field editor to show `text`.
    func placeComposerCaret(at location: Int, in text: String, attempt: Int = 0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.05)) {
            guard query == text else { return }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == text {
                editor.setSelectedRange(NSRange(location: location, length: 0))
            } else if attempt < 6 {
                placeComposerCaret(at: location, in: text, attempt: attempt + 1)
            }
        }
    }

    func removeMention(_ mention: TabMentions.Pick) {
        query = TabMentions.removing(mention, from: query, among: currentMentions)
        let kept = currentMentions.filter { $0 != mention }
        tabMentions[session.id] = kept.isEmpty ? nil : kept
        inputFocused = true
    }

    // MARK: - App typeahead

    /// Top app hit for the current query (Spotlight-style).
    var appSuggestion: AppMatch? {
        guard !session.isLocalPrivate, !browsingList, !session.isStreaming,
              !query.contains(where: \.isNewline), mentionToken == nil else { return nil }
        return AppCatalog.shared.match(query: query)
    }

    func appSuggestionRow(_ suggestion: AppMatch) -> some View {
        Button(action: { launchApp(suggestion) }) {
            HStack(spacing: 10) {
                Image(nsImage: AppCatalog.shared.icon(for: suggestion.url))
                    .resizable()
                    .frame(width: 24, height: 24)
                Text("\(suggestion.isRunning ? "Switch to" : "Open") \(suggestion.name)")
                    .font(.system(size: 14))
                Spacer()
                keycap("↩", suggestion.isRunning ? "switch" : "open")
                keycap("⌘↩", "ask AI instead")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(.quaternary.opacity(0.4))
        }
        .buttonStyle(.plain)
    }

    func launchApp(_ suggestion: AppMatch) {
        AppCatalog.shared.launch(suggestion)
        query = ""
        fileSearch.clear()
        onDismiss()
    }

    var fileResultsRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(fileSearch.results, id: \.self) { url in
                Button(action: {
                    NSWorkspace.shared.open(url)
                    query = ""
                    fileSearch.clear()
                    onDismiss()
                }) {
                    HStack(spacing: 10) {
                        Image(nsImage: AppCatalog.shared.icon(for: url))
                            .resizable()
                            .frame(width: 20, height: 20)
                        Text(url.lastPathComponent)
                            .font(.system(size: 13))
                            .lineLimit(1)
                        Text(url.deletingLastPathComponent().path
                            .replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                        Spacer()
                        Button(action: {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                            onDismiss()
                        }) {
                            Image(systemName: "magnifyingglass.circle")
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .help("Reveal in Finder")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 4)
    }

    func toggleVoiceMode() {
        settings.voiceMode.toggle()
        if settings.voiceMode {
            if !speech.isRecording { speech.start(requireOnDevice: session.isLocalPrivate) }
        } else {
            SpeechSynth.shared.stop()
            if speech.isRecording { speech.stop() }
        }
    }

    /// Home's artifacts, shown only while Cantrip Home is on.
    var artifactsVisible: Bool { showArtifacts && settings.cantripHomeEnabled }

    /// History or Artifacts is open: a list with its own search field, so suggestions stay hidden.
    var browsingList: Bool { showHistory || artifactsVisible }

    func toggleArtifacts() {
        withAnimation(.easeOut(duration: 0.15)) {
            showArtifacts.toggle()
            if showArtifacts { showHistory = false; showUsage = false; showTerminal = false }
        }
        // Picks up files saved into the artifacts folder outside a Home reply.
        if showArtifacts { try? CantripHomeStore.shared.recoverUnregisteredArtifacts() }
    }

    func toggleHistory() {
        withAnimation(.easeOut(duration: 0.15)) {
            showHistory.toggle()
            if showHistory { showUsage = false; showTerminal = false; showArtifacts = false }
        }
        if showHistory {
            historyEntries = HistoryStore.load()
            archivedSessions = manager.archivedSessions()
        }
    }

    func toggleUsage() {
        withAnimation(.easeOut(duration: 0.15)) {
            showUsage.toggle()
            if showUsage { showHistory = false; showTerminal = false; showArtifacts = false }
        }
        if showUsage { usage.refreshQuotas() }
    }

    /// The transcript's width after yielding to open sidebars. The window
    /// itself is clamped to 95% of the screen (LauncherPanel.resizeContent),
    /// so when the stored contentWidth plus the panes can't fit — panel
    /// already at max width, then settings opens — something must give.
    /// It's the transcript, down to its 560pt floor, and only while the
    /// panes are open: this is computed, never persisted, so closing the
    /// pane restores the full width. Without this the content laid out
    /// wider than the window could grow and the UI clipped.
    var effectiveContentWidth: CGFloat {
        let available = metrics.availableTotalWidth
        guard available > 0 else { return metrics.contentWidth }
        return min(metrics.contentWidth, max(560, available - sidebarExtra))
    }

    /// Width consumed by open sidebars (for resize math).
    var sidebarExtra: CGFloat {
        guard !manager.showingRemote else { return 0 }
        return (showSettings ? CGFloat(settingsPaneUserWidth) + 7 : 0)
            + (showSteps ? CGFloat(stepsPaneUserWidth) + 7 : 0)
            + (activePluginPanel != nil ? CGFloat(pluginPaneUserWidth) + 7 : 0)
            + councilPaneWidth
    }

    /// The plugin whose dashboard pane is showing: it must still be
    /// enabled, approved, and have a valid panel entry file — disabling
    /// or editing the plugin closes the pane automatically.
    var activePluginPanel: Plugin? {
        guard !activePluginPanelID.isEmpty else { return nil }
        return pluginManager.activePlugins.first {
            $0.id == activePluginPanelID && $0.panelURL != nil
        }
    }

    /// The council seat column's contribution to the panel width. MUST be
    /// counted here AND in mainColumn's frame with the same value — drag
    /// resizing subtracts sidebarExtra before persisting contentWidth, so
    /// an unaccounted column makes every drag re-add its width (the
    /// resize feedback glitch).
    var councilActive: Bool {
        !manager.showingRemote && session.councilMode && settings.councilMembers.count >= 2
            && !showUsage && !showHistory && !artifactsVisible
            && (!session.messages.isEmpty || session.statusText != nil)
    }

    var councilPaneWidth: CGFloat {
        guard councilActive else { return 0 }
        return showCouncilPanes ? CGFloat(councilPaneUserWidth) + 7 : 27
    }

    /// Inner-pane resize: redistribute width between the transcript and
    /// the dragged pane so the OUTER window never changes size. The setter
    /// asks the transcript to give up (or take back) width first, then
    /// applies to the pane only what the transcript actually yielded —
    /// so when either side hits its clamp, both simply stop moving and
    /// the window total stays exact.
    func paneBinding(_ storage: Binding<Double>,
                             range: ClosedRange<Double>) -> Binding<Double> {
        Binding(
            get: { storage.wrappedValue },
            set: { proposed in
                let clamped = min(max(proposed, range.lowerBound), range.upperBound)
                let requested = clamped - storage.wrappedValue
                guard abs(requested) > 0.01 else { return }
                // Stored width above what's visible (panel squeezed onto a
                // smaller screen) is phantom slack: with it in place, a
                // shrink-the-pane drag would eat the slack invisibly and
                // the divider would feel dead. Snap it away so the trade
                // operates on the width the user actually sees.
                if metrics.contentWidth > effectiveContentWidth {
                    PanelMetrics.shared.adjustContentWidth(
                        by: effectiveContentWidth - metrics.contentWidth)
                }
                let given = PanelMetrics.shared.adjustContentWidth(by: -CGFloat(requested))
                guard given != 0 else { return } // transcript pinned at its clamp
                storage.wrappedValue -= Double(given)
            }
        )
    }

    /// A command (yours or the agent's) is running in the shell.
    var terminalBusy: Bool {
        session.shell.isRunning || session.shell.hasAgentCommandRunning
    }

    func toggleTerminal() {
        guard !session.isLocalPrivate else {
            session.tabActionError = "Shell commands and tools are disabled in Private Local."
            return
        }
        withAnimation(.easeOut(duration: 0.15)) {
            showTerminal.toggle()
            if showTerminal { showHistory = false; showUsage = false; showArtifacts = false }
        }
    }

    func toggleProgressPane(_ section: ProgressPaneSection) {
        withAnimation(.easeOut(duration: 0.15)) {
            if showSteps, progressPaneSection == section {
                showSteps = false
            } else {
                progressPaneSection = section
                showSteps = true
            }
        }
    }

    func openProgressPane(_ section: ProgressPaneSection) {
        withAnimation(.easeOut(duration: 0.15)) {
            progressPaneSection = section
            showSteps = true
        }
    }

}
