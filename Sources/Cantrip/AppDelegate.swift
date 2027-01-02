import AppKit
import SwiftUI
import Carbon.HIToolbox
import Combine
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var panel: LauncherPanel!
    /// Latest size the panel content asked for, applied once per run-loop turn.
    private var pendingPanelSize: CGSize?
    private var hotkey: HotkeyManager!
    private var selectionHotkey: HotkeyManager!
    private var pasteMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    private let manager: SessionManager
    private let services: HostServices
    private let recoveryReport: CrashRecovery.Report?
    private var remoteControlMenuItem: NSMenuItem?
    private var panelInterfaceMenuItem: NSMenuItem?
    private var windowInterfaceMenuItem: NSMenuItem?
    private var openHomeWindowMenuItem: NSMenuItem?

    init(recoveryReport: CrashRecovery.Report?) {
        self.recoveryReport = recoveryReport
        manager = SessionManager()
        services = HostServices(manager: manager)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Refresh discovered model catalogs for installed tier backends so pickers and unedited
        // model tiers adapt to each CLI's live offered models.
        AppSettings.shared.refreshInstalledTierModelCatalogsIfNeeded()
        // Main menu: invisible for accessory apps, but REQUIRED for standard
        // keyboard shortcuts (⌘C/⌘V/⌘X/⌘A/⌘Z) to route to the text field.
        NSApp.mainMenu = Self.mainMenu(settingsTarget: self)

        // Menu bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "sparkle.magnifyingglass",
                                   accessibilityDescription: "Cantrip")
        }
        let menu = NSMenu()
        menu.addItem(withTitle: "Toggle (⌥Space)", action: #selector(togglePanel), keyEquivalent: "")
        let openHomeWindowMenuItem = NSMenuItem(title: "Open Home Window", action: #selector(openHomeWindow),
                                                keyEquivalent: "")
        openHomeWindowMenuItem.target = self
        menu.addItem(openHomeWindowMenuItem)
        self.openHomeWindowMenuItem = openHomeWindowMenuItem
        let settingsMenuItem = NSMenuItem(title: "Settings…", action: #selector(openSettingsWindow), keyEquivalent: "")
        settingsMenuItem.target = self
        menu.addItem(settingsMenuItem)
        let setupMenuItem = NSMenuItem(title: "Run Setup Wizard…", action: #selector(openOnboardingWizard), keyEquivalent: "")
        setupMenuItem.target = self
        menu.addItem(setupMenuItem)
        menu.addItem(withTitle: "Stop Current Request", action: #selector(stopRequest), keyEquivalent: "")
        menu.addItem(withTitle: "End Remote View", action: #selector(endRemoteView), keyEquivalent: "")
        menu.addItem(withTitle: "Hide Panel & Overlays", action: #selector(forceHide), keyEquivalent: "")
        menu.addItem(.separator())
        let remoteControlMenuItem = NSMenuItem(
            title: "Remote Control Daemon",
            action: #selector(toggleRemoteControlDaemon),
            keyEquivalent: ""
        )
        remoteControlMenuItem.target = self
        menu.addItem(remoteControlMenuItem)
        self.remoteControlMenuItem = remoteControlMenuItem
        menu.addItem(.separator())
        // Interface: the floating panel or Cantrip Gateway's Home window (macOS 26).
        for mode in InterfaceMode.allCases {
            let item = NSMenuItem(title: "Interface: \(mode.label)", action: #selector(chooseInterface(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            menu.addItem(item)
            if mode == .panel { panelInterfaceMenuItem = item } else { windowInterfaceMenuItem = item }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Cantrip", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        AppSettings.shared.$interfaceMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in self?.applyInterfaceMode(mode) }
            .store(in: &cancellables)

        // Floating panel
        panel = LauncherPanel()
        PanelVisibility.shared.track(panel)
        panel.install(LauncherView(
            manager: manager,
            onDismiss: { [weak self] in self?.hidePanel() },
            onSizeChange: { [weak self] size in
                // Defer: resizing the window inside SwiftUI's layout pass
                // causes layout recursion and a blank (invisible) panel.
                // Coalesce: a layout that settles over two passes (the
                // composer gains a line, then the transcript gives it back)
                // resizes once, instead of tripping the flip-flop damping.
                guard let self else { return }
                let scheduled = self.pendingPanelSize != nil
                self.pendingPanelSize = size
                guard !scheduled else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, let size = self.pendingPanelSize else { return }
                    self.pendingPanelSize = nil
                    self.panel.resizeContent(to: size)
                }
            },
            onKeepVisibleChange: { [weak self] keep in self?.panel.keepVisibleWhileUnfocused = keep },
            onOpenSettings: { [weak self] in self?.showSettingsWindow() ?? false },
            onOpenHomeWindow: { [weak self] in self?.openHomeWindow() }
        ))
        // The Home and Settings windows reach this Mac on loopback: follow a new port or token.
        Publishers.CombineLatest(AppSettings.shared.$remoteControlPort.removeDuplicates(),
                                 AppSettings.shared.$remoteControlCredentialRevision.removeDuplicates())
            .dropFirst()
            .debounce(for: .milliseconds(600), scheduler: DispatchQueue.main)
            .sink { port, _ in
                guard let token = AppSettings.shared.ensureRemoteControlToken() else { return }
                HomeWindow.refresh(port: port, token: token)
            }
            .store(in: &cancellables)

        // Global hotkey: Option + Space
        hotkey = HotkeyManager { [weak self] in
            self?.togglePanel()
        }

        // Selection hotkey: Option + Shift + Space — grab the selected text
        // from the frontmost app, then open the panel with it attached.
        selectionHotkey = HotkeyManager(keyCode: UInt32(kVK_Space),
                                        modifiers: UInt32(optionKey | shiftKey),
                                        id: 2) { [weak self] in
            guard let self else { return }
            let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "the frontmost app"
            if let text = SelectionGrabber.grab(),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.manager.active.selectionContext = SelectionContext(text: text, appName: appName)
                Log.write("selection: grabbed \(text.count) chars from \(appName)")
            }
            if !self.panel.isVisible { self.togglePanel() }
        }

        // Panel opacity follows the settings slider, live.
        panel.alphaValue = AppSettings.shared.panelOpacity
        AppSettings.shared.$panelOpacity
            .receive(on: DispatchQueue.main)
            .sink { [weak self] opacity in
                self?.panel.animator().alphaValue = opacity
            }
            .store(in: &cancellables)

        // Menu bar icon reflects streaming state.
        UNUserNotificationCenter.current().delegate = self
        manager.$anyStreaming
            .receive(on: DispatchQueue.main)
            .sink { [weak self] streaming in
                self?.statusItem.button?.image = NSImage(
                    systemSymbolName: streaming ? "sparkles" : "sparkle.magnifyingglass",
                    accessibilityDescription: "Cantrip")
            }
            .store(in: &cancellables)

        // Sessions, the CLI socket, Remote and Cantrip Home; the panel and menus are added here.
        services.onRunFinished = { [weak self] finished in self?.notifyIfHidden(for: finished) }
        services.onRemoteControlEnabledChange = { [weak self] enabled in
            self?.remoteControlMenuItem?.state = enabled ? .on : .off
        }
        services.start(recoveryReport: recoveryReport)
        // The tab on screen in the panel counts as seen for the badge on paired iPhones.
        services.remoteControlServer?.isOnScreen = { [weak self] id in
            guard let self else { return false }
            return !self.usesHomeWindow && self.panel.isVisible && self.manager.active.id == id
        }
        manager.$activeIndex
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.markActiveTabSeen() }
            .store(in: &cancellables)

        // Local key monitor: ⌘V image-paste, and ⌘-arrows (borderless panels don't always
        // deliver them to the editor).
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  self.panel.isKeyWindow,
                  event.modifierFlags.contains(.command) else { return event }

            let editor = self.panel.firstResponder as? NSTextView
            switch Self.commandArrow(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                     text: editor?.string, composing: editor?.hasMarkedText() ?? false) {
            case .edit:
                editor?.interpretKeyEvents([event])
                return nil
            case .previousTab:
                self.manager.selectPrevious()
                return nil
            case .nextTab:
                self.manager.selectNext()
                return nil
            case .pass:
                break
            }

            // ⌘V with an image on the clipboard → attach it.
            if !self.manager.showingRemote,
               event.charactersIgnoringModifiers?.lowercased() == "v",
               let path = ImagePasteboard.capture() {
                self.manager.active.attachments.append(path)
                return nil // consumed
            }
            return event
        }

        AppSettings.shared.refreshLaunchAtLoginRegistrationIfNeeded()
        BackgroundEngine.onSettingChange = { [weak self] in self?.backgroundEngineSettingChanged() }
        backgroundEngineSettingChanged()
        if recoveryReport != nil {
            DispatchQueue.main.async { [weak self] in self?.showPanel() }
        } else if CommandLine.arguments.contains(BackgroundEngine.openSettingsArgument) {
            // Reopened after switching to or from the background agents with this window up.
            DispatchQueue.main.async { [weak self] in self?.openSettingsWindow() }
        } else if CommandLine.arguments.contains(BackgroundEngine.openHomeArgument) {
            DispatchQueue.main.async { [weak self] in self?.togglePanel() }
        } else if !CantripPaths.isXCTestHost, MacOnboardingState.shouldShowOnLaunch() {
            // Genuine fresh installs get the 3-step Setup Wizard (never interrupts upgrades or tests).
            DispatchQueue.main.async {
                MacOnboardingWindowController.shared.show(isFirstRun: true)
            }
        }
        services.continueRestoredWork()
    }

    @objc func openOnboardingWizard() {
        MacOnboardingWindowController.shared.show(isFirstRun: false)
    }

    func applicationWillTerminate(_ notification: Notification) {
        services.stop()
        AgentWindows.shared.stopAll()
        #if canImport(CantripCluster)
        ClusterHost.shared.voting.halt(handOver: true)
        #endif
    }

    @objc func stopRequest() {
        guard !manager.showingRemote else { return }
        manager.active.stop()
    }

    @objc func toggleRemoteControlDaemon() {
        AppSettings.shared.remoteControlEnabled.toggle()
    }

    @objc func exportSettings() {
        AppSettings.shared.exportDotfile()
    }

    @objc func importSettings() {
        AppSettings.shared.importDotfile()
    }

    @objc func resetPanelSize() {
        PanelMetrics.shared.clearUserSize()
        LauncherPanel.clearUserPosition()
        for key in ["councilPaneUserWidth", "settingsPaneUserWidth",
                    "stepsPaneUserWidth", "pluginPaneUserWidth"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        panel.center(onActiveScreen: true)
    }

    @objc func newSessionAction() {
        manager.newSession()
        if !panel.isVisible { togglePanel() }
    }

    @objc func closeCurrentSession() {
        manager.closeSelectedTab()
    }

    @objc func selectPreviousSession() {
        manager.selectPrevious()
    }

    @objc func selectNextSession() {
        manager.selectNext()
    }

    /// The main menu. Its key equivalents reach the menu before any text field, so none of them may
    /// use a key that moves or edits text: Previous/Next Tab once took ⌘←/⌘→, so the caret couldn't
    /// move to a line's ends in the Home window. Tabs switch with ⌘⇧[ / ⌘⇧] and, in the panel's
    /// empty field, ⌘←/⌘→ (`commandArrow`).
    static func mainMenu(settingsTarget: AnyObject) -> NSMenu {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "New Conversation", action: #selector(AppDelegate.newConversation), keyEquivalent: "n")
        appMenu.addItem(withTitle: "New Session", action: #selector(AppDelegate.newSessionAction), keyEquivalent: "t")
        appMenu.addItem(withTitle: "Reset Panel Size", action: #selector(AppDelegate.resetPanelSize), keyEquivalent: "")
        appMenu.addItem(withTitle: "Close Tab", action: #selector(AppDelegate.closeCurrentSession), keyEquivalent: "w")
        appMenu.addItem(withTitle: "Previous Tab", action: #selector(AppDelegate.selectPreviousSession), keyEquivalent: "")
        appMenu.addItem(withTitle: "Next Tab", action: #selector(AppDelegate.selectNextSession), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(AppDelegate.openSettingsWindow), keyEquivalent: ",")
        settingsItem.target = settingsTarget
        appMenu.addItem(settingsItem)
        let wizardItem = NSMenuItem(title: "Run Setup Wizard…", action: #selector(AppDelegate.openOnboardingWizard), keyEquivalent: "")
        wizardItem.target = settingsTarget
        appMenu.addItem(wizardItem)
        appMenu.addItem(withTitle: "Export Settings to ~/.cantriprc",
                        action: #selector(AppDelegate.exportSettings), keyEquivalent: "")
        appMenu.addItem(withTitle: "Import Settings from ~/.cantriprc",
                        action: #selector(AppDelegate.importSettings), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Cantrip",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)
        return mainMenu
    }

    /// Keys a text field uses to move or delete: arrows, Home/End, Page Up/Down and both deletes.
    static let textNavigationKeys: Set<String> = [
        "\u{F700}", "\u{F701}", "\u{F702}", "\u{F703}", "\u{F729}", "\u{F72B}", "\u{F72C}", "\u{F72D}",
        "\u{8}", "\u{7F}", "\u{F728}",
    ]

    enum CommandArrow: Equatable { case edit, previousTab, nextTab, pass }

    /// What a ⌘-arrow does in the panel. With text in the field it moves the caret through the
    /// standard key bindings, as in any Mac text field (⌘←/⌘→ to the ends of the line, ⌘↑/⌘↓ to the
    /// ends of the message, ⇧ extends the selection); in an empty field ⌘←/⌘→ switch tabs. Other
    /// modifiers, other keys and text being composed (an input method) pass through.
    static func commandArrow(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, text: String?,
                             composing: Bool) -> CommandArrow {
        guard [123, 124, 125, 126].contains(keyCode),
              modifiers.intersection([.command, .option, .control]) == .command, !composing else { return .pass }
        if let text, !text.isEmpty { return .edit }
        switch keyCode {
        case 123: return .previousTab
        case 124: return .nextTab
        default: return .pass
        }
    }

    private func notifyIfHidden(for finished: ChatSession) {
        // Notify if the panel is hidden OR the finished session isn't the
        // one on screen (background session completed).
        guard !panel.isVisible || finished.id != manager.active.id else { return }
        MacNotices.post(HostServices.runFinishedNotice(finished))
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let actionID = response.notification.request.content.userInfo["actionID"] as? String
        Task { @MainActor [weak self] in
            guard let self else { return }
            // An approval opens on its card, in the Home window where there is one.
            if let card = actionID, HomeWindow.isAvailable {
                openHomeWindow()
                HomeWindow.openApproval(card)
                return
            }
            if let raw = response.notification.request.content.userInfo["sessionID"] as? String,
               let id = UUID(uuidString: raw), manager.sessions.contains(where: { $0.id == id }) {
                manager.select(id)
            }
            if !panel.isVisible { togglePanel() }
        }
        completionHandler()
    }

    @objc func endRemoteView() {
        RemoteDesktop.shared.stop()
    }

    @objc func newConversation() {
        guard !manager.showingRemote else { return }
        manager.active.newConversation()
    }

    @objc func forceHide() {
        if !manager.showingRemote {
            manager.active.cancel()
        }
        OverlayController.shared.clear()
        panel.keepVisibleWhileUnfocused = false
        panel.orderOut(nil)
    }

    @objc func togglePanel() {
        if usesHomeWindow {
            toggleHomeWindow()
            return
        }
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        ScreenCapture.shared.captureNow()  // before the panel covers the screen
        LocationProvider.shared.refresh()  // no-op unless enabled in settings
        CalendarProvider.shared.refresh()  // cached 15 min; no-op if disabled
        UpdateChecker.shared.checkIfDue()
        NSApp.activate(ignoringOtherApps: true)
        panel.center(onActiveScreen: true)
        panel.orderFrontRegardless()
        panel.makeKey()
        manager.active.focusRequested = true
        markActiveTabSeen()
        Log.write("showPanel: frame=\(panel.frame), visible=\(panel.isVisible), key=\(panel.isKeyWindow), screen=\(NSScreen.main?.visibleFrame ?? .zero)")
    }

    private func hidePanel() {
        panel.orderOut(nil)
    }

    /// The panel shows this tab: its alerts stop counting toward the app icon's badge.
    private func markActiveTabSeen() {
        guard !usesHomeWindow, panel.isVisible else { return }
        services.remoteControlServer?.markSeen(manager.active.id)
    }

    // MARK: - Home window (Window interface)

    private var usesHomeWindow: Bool {
        AppSettings.shared.interfaceMode == .window && HomeWindow.isAvailable
    }

    private func toggleHomeWindow() {
        if HomeWindow.isOpen, NSApp.isActive {
            HomeWindow.close()
        } else {
            openHomeWindow()
        }
    }

    /// Opens the Home window on this host's own server (loopback), hiding the panel.
    @objc func openHomeWindow() {
        guard HomeWindow.isAvailable else {
            presentHomeWindowUnavailable()
            return
        }
        guard let token = AppSettings.shared.ensureRemoteControlToken() else {
            Log.write("home-window: no server token")
            return
        }
        hidePanel()
        HomeWindow.open(port: AppSettings.shared.remoteControlPort, token: token) {}
    }

    @objc func openSettingsWindow() {
        if !showSettingsWindow() {
            // No Settings window on this Mac (macOS before 26): the panel's Settings column.
            showPanelSettings()
        }
    }

    private func showPanelSettings() {
        if !panel.isVisible { togglePanel() }
        NotificationCenter.default.post(name: LauncherView.showSettingsNotification, object: nil)
    }

    /// Cantrip's Settings window: the same pages as Cantrip Agent and Gateway, with this Mac's
    /// own settings too. False when the Home window plug-in isn't available (older macOS).
    @discardableResult
    func showSettingsWindow() -> Bool {
        guard HomeWindow.isAvailable else { return false }
        guard let token = AppSettings.shared.ensureRemoteControlToken() else {
            Log.write("settings-window: no server token")
            return true
        }
        let settings = AppSettings.shared
        // The loopback server runs for the window; start it first if nothing else needs it.
        let wasServing = settings.remoteControlEnabled || settings.interfaceMode == .window
            || settings.localSettingsWindowOpen
        settings.localSettingsWindowOpen = true
        hidePanel()
        let open = {
            HomeWindow.openSettings(port: settings.remoteControlPort, token: token) {
                AppSettings.shared.localSettingsWindowOpen = false
            }
        }
        if wasServing { open() } else { DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { open() } }
        return true
    }

    @objc func chooseInterface(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = InterfaceMode(rawValue: raw) else { return }
        if mode == .window, !HomeWindow.isAvailable {
            presentHomeWindowUnavailable()
            return
        }
        AppSettings.shared.interfaceMode = mode
    }

    /// Switching interface opens the one picked and puts the other away.
    private func applyInterfaceMode(_ mode: InterfaceMode) {
        panelInterfaceMenuItem?.state = mode == .panel ? .on : .off
        windowInterfaceMenuItem?.state = mode == .window ? .on : .off
        openHomeWindowMenuItem?.isHidden = !HomeWindow.isAvailable
        guard didApplyInterface else {
            didApplyInterface = true
            return
        }
        if mode == .window, HomeWindow.isAvailable {
            // After the server has picked up the change (its settings are debounced).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.openHomeWindow() }
        } else {
            HomeWindow.close()
        }
    }
    private var didApplyInterface = false

    private func presentHomeWindowUnavailable() {
        let alert = NSAlert()
        alert.messageText = "The Home window isn't available"
        alert.informativeText = HomeWindow.unavailableReason ?? ""
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Background agents

    private var engineSwitchTimer: Timer?

    /// "Keep agents running when Cantrip quits" was turned on: once nothing is working, register
    /// the background engine (it takes over this app's tabs) and reopen Cantrip as its window.
    private func backgroundEngineSettingChanged() {
        guard BackgroundEngine.isEnabled, BackgroundEngine.unavailableReason == nil, engineSwitchTimer == nil else { return }
        // First check after the Settings window has its answer.
        engineSwitchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.switchToEngineWhenIdle() }
        }
    }

    private func switchToEngineWhenIdle() {
        guard BackgroundEngine.isEnabled, BackgroundEngine.unavailableReason == nil else {
            engineSwitchTimer?.invalidate()
            engineSwitchTimer = nil
            return
        }
        guard services.busyWork == 0 else { return }
        engineSwitchTimer?.invalidate()
        engineSwitchTimer = nil
        do {
            try BackgroundEngine.register()
        } catch {
            BackgroundEngine.isEnabled = false
            BackgroundEngine.lastError = error.localizedDescription
            Log.write("engine: \(error.localizedDescription)")
            return
        }
        Log.write("engine: handing the tabs to the background agents; reopening Cantrip as their window")
        let window = AppSettings.shared.localSettingsWindowOpen ? BackgroundEngine.openSettingsArgument
            : usesHomeWindow && HomeWindow.isOpen ? BackgroundEngine.openHomeArgument : nil
        BackgroundEngine.relaunchApp(opening: window)
    }

    /// Opening Cantrip.app again (Finder, Spotlight, the Dock while the window is up) shows the
    /// interface: the Home window in the Window interface.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if usesHomeWindow { openHomeWindow() }
        return false
    }
}
