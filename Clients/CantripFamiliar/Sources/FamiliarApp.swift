import SwiftUI

@main
struct FamiliarApp: App {
    @UIApplicationDelegateAdaptor(AgentGatewayAppDelegate.self) private var appDelegate
    @ObservedObject private var notifications = CantripNotifications.shared
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var env = HermesEnv()
    @StateObject private var store = FamiliarStore()

    #if DEBUG
    @State private var remoteModel = CantripRemoteModel(
        liveStatus: .shared,
        savedCopy: .onDevice(),
        outboxStore: .shared,
        authorizeSensitiveAction: CantripUITestFixtures.authorizeSensitiveAction
    )
    #else
    @State private var remoteModel = CantripRemoteModel(
        liveStatus: .shared,
        savedCopy: .onDevice(),
        outboxStore: .shared
    )
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let agentsMode = CantripAgentsFixtureMode.current {
                CantripAgentsFixtureScreen(mode: agentsMode, remote: remoteModel)
            } else {
                mainScene
            }
            #else
            mainScene
            #endif
        }
    }

    @AppStorage("familiar.appearance") private var appearanceMode = "system"

    private var preferredScheme: ColorScheme? {
        switch appearanceMode {
        case "light": return .light
        case "system": return nil
        default: return .dark
        }
    }

    private var mainScene: some View {
        FamiliarRootView(env: env, remote: remoteModel, store: store)
                .preferredColorScheme(preferredScheme)
                .onAppear {
                    if scenePhase == .active {
                        notifications.clearBadge()
                        CantripLocationSharing.shared.warmIfEnabled()
                    }
                    remoteModel.defaultDestinationOnServerSwitch = .familiar
                    remoteModel.setAppActive(scenePhase == .active)
                    env.select(.home)
                    store.attach(to: remoteModel)
                }
                #if DEBUG
                .task {
                    await CantripUITestFixtures.pairRemoteIfRequested(remoteModel, env: env)
                }
                #endif
                .task(id: remoteModel.selectedServerID) {
                    store.attach(to: remoteModel)
                    guard remoteModel.isConfigured else { return }
                    if notifications.pendingTarget != nil {
                        openNotification()
                    } else {
                        await store.restoreConversation()
                    }
                    guard !Task.isCancelled else { return }
                    await store.refreshAll(silent: false)
                    #if DEBUG
                    if !Task.isCancelled {
                        let args = ProcessInfo.processInfo.arguments
                        if let idx = args.firstIndex(of: "-FamiliarUITestOpenSpace"), idx + 1 < args.count {
                            store.openSpace(id: args[idx + 1])
                        } else if let idx = args.firstIndex(of: "-FamiliarUITestTab"), idx + 1 < args.count,
                                  let tab = FamiliarTab(rawValue: args[idx + 1]) {
                            store.selectedTab = tab
                        }
                        if let idx = args.firstIndex(of: "-FamiliarUITestIslandOpen"), idx + 1 < args.count {
                            store.openFromIsland(agentID: args[idx + 1] == "pip" ? nil : args[idx + 1])
                        }
                        if args.contains("-FamiliarUITestOpenNewSpace") {
                            store.showingNewSpaceSheet = true
                        }
                    }
                    #endif
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        notifications.clearBadge()
                        CantripLocationSharing.shared.warmIfEnabled()
                    }
                    remoteModel.setAppActive(phase == .active)
                    if phase == .active {
                        openNotification()
                        store.startPolling()
                        Task { await store.refreshAll(silent: true) }
                    } else {
                        store.stopPolling()
                    }
                }
                .onChange(of: notifications.pendingTarget) { _, _ in
                    openNotification()
                }
                .onChange(of: notifications.presentedTarget) { _, target in
                    guard let target else { return }
                    notifications.clearBadge()
                    remoteModel.noteAlert(forSessionID: target.sessionID)
                    Task {
                        if target.kind == "proactiveSuggestion" {
                            await store.refreshAll(silent: true)
                        } else {
                            await remoteModel.refreshNow()
                        }
                    }
                }
                .onChange(of: notifications.deviceToken) { _, _ in
                    remoteModel.refreshCompletionNotificationRegistration(force: true)
                }
                .onChange(of: remoteModel.selectedServerID) { _, _ in
                    store.serverChanged()
                }
                .onOpenURL { url in
                    handleOpenURL(url)
                }
    }

    private func openNotification() {
        guard scenePhase == .active, let target = notifications.pendingTarget else { return }
        notifications.consumeTarget()
        notifications.clearBadge()
        Task {
            let opened = await remoteModel.openFamiliarNotification(target)
            guard opened else { return }
            await store.handleNotificationTarget(target)
        }
    }

    private func handleOpenURL(_ url: URL) {
        if let pairing = parseFamiliarOrCantripPairing(url) {
            CantripPairingPresenter.present(CantripPairingPrompt(result: pairing), model: remoteModel) {
                env.select(.home)
                Task {
                    await remoteModel.selectFamiliar()
                    await store.refreshAll(silent: false)
                }
            }
            return
        }
        // Deep link directly into a Space: cantripfamiliar://space/<uuid>
        if url.scheme?.lowercased() == "cantripfamiliar",
           url.host?.lowercased() == "space" {
            let id = url.pathComponents.dropFirst().first ?? ""
            if !id.isEmpty {
                store.openSpace(id: id)
            }
        }
    }

    private func parseFamiliarOrCantripPairing(_ url: URL) -> Result<CantripPairingLink, CantripPairingLinkError>? {
        if let direct = CantripPairingLink.parse(url) { return direct }
        guard url.scheme?.lowercased() == "cantripfamiliar",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == CantripPairingLink.host else { return nil }
        components.scheme = CantripDeepLink.scheme
        guard let rewritten = components.url else { return nil }
        return CantripPairingLink.parse(rewritten)
    }
}
