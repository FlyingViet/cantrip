#if DEBUG
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

/// Debug-only screens that UI tests launch directly (`-CantripUITestImageViewer`), so real
/// touches can exercise the image viewer without a paired Mac. Never compiled into Release.
enum CantripUITestFixtures {
    static var showsImageViewer: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestImageViewer")
    }

    /// `-CantripUITestRequestBadges` asks for alert and badge permission at launch, as turning on
    /// Cantrip alerts would, so badge tests run without a paired Mac's push setup.
    static func requestBadgesIfAsked() async {
        guard ProcessInfo.processInfo.arguments.contains("-CantripUITestRequestBadges") else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    /// `-CantripUITestLandscape` turns the window to landscape at launch (the folded iPhone Duo
    /// simulator doesn't turn for XCUITest's device orientation).
    @MainActor
    static func turnToLandscapeIfAsked() async {
        #if os(iOS)
        guard ProcessInfo.processInfo.arguments.contains("-CantripUITestLandscape") else { return }
        await settle(seconds: 1)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
        #endif
    }

    /// `-CantripUITestTimingLog YES` appends one line to Documents/launch-timing.jsonl: when the
    /// process started, when this launch first showed Home's chat (its messages set and the launch
    /// splash gone) and, if the saved copy was on screen, when the Mac had confirmed all of it.
    /// Mac epoch seconds (the simulator shares the Mac's clock). CantripLaunchTimingUITests reads it.
    @MainActor
    static func recordLaunchTiming(_ remote: CantripRemoteModel, splash: CantripLaunchSplashController) async {
        guard UserDefaults.standard.bool(forKey: "CantripUITestTimingLog") else { return }
        var record: [String: Double] = [:]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        if sysctl(&mib, 4, &info, &size, nil, 0) == 0 {
            let start = info.kp_proc.p_un.__p_starttime
            record["processStart"] = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        }
        let sawSaved = !remote.savedCopyParts.isEmpty
        if sawSaved { record["savedCopyShown"] = 1 }
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            let now = Date().timeIntervalSince1970
            if record["homeContent"] == nil, !splash.isPresented, remote.selectedSession?.isCantripHome == true,
               remote.selectedSession?.transcript.isEmpty == false {
                record["homeContent"] = now
            }
            if sawSaved, record["savedCopyConfirmed"] == nil, remote.savedCopyParts.isEmpty { record["savedCopyConfirmed"] = now }
            if record["homeContent"] != nil, !sawSaved || record["savedCopyConfirmed"] != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
              let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = folder.appendingPathComponent("launch-timing.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        handle.seekToEndOfFile()
        handle.write(data + Data("\n".utf8))
        try? handle.close()
    }

    /// With `-CantripUITestTimingLog YES` and `-CantripUITestNotifyTab <session>`, appends one line to
    /// Documents/tab-timing.jsonl: when that tab was selected and when its newest message (a reply, or a
    /// prompt waiting for one) was in the transcript on screen. Mac epoch seconds. CantripTabLoadUITests.
    @MainActor
    static func recordTabTiming(_ remote: CantripRemoteModel) async {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "CantripUITestTimingLog"), let tab = defaults.string(forKey: "CantripUITestNotifyTab") else { return }
        var record: [String: Double] = [:]
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline {
            let now = Date().timeIntervalSince1970
            if record["tabSelected"] == nil, remote.selectedSessionID?.caseInsensitiveCompare(tab) == .orderedSame {
                record["tabSelected"] = now
            }
            if record["tabSelected"] != nil, let session = remote.selectedSession,
               session.id.caseInsensitiveCompare(tab) == .orderedSame, let last = session.transcript.last,
               last.role != "user" || session.isStreaming != true {
                record["tabContent"] = now
                record["messages"] = Double(session.transcript.count)
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: .sortedKeys),
              let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = folder.appendingPathComponent("tab-timing.jsonl")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: file) else { return }
        handle.seekToEndOfFile()
        handle.write(data + Data("\n".utf8))
        try? handle.close()
    }

    static var pairsWithFixtureHost: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestRemoteURL")
    }

    /// `-CantripUITestViewFixture /path/view.json` opens a view's screen drawn from that file (what
    /// `GET /api/v1/home/views/<id>` answers) over a Tasks list with its row, so screenshots need no
    /// paired Mac. `-CantripUITestViewFixtureList YES` stays on the list; `-CantripUITestViewTab 1`
    /// picks that tab in the card's tabs. Its buttons, Refresh, Pin and Delete send nothing.
    static var viewFixturePath: String? {
        UserDefaults.standard.string(forKey: "CantripUITestViewFixture")
    }

    /// `-CantripUITestPhoneProof` stands in for App Attest, which the simulator hasn't got. Only tests/clusterDemoHost.ts and Scripts/action-card-fixture-host.py take it.
    static var stubsPhoneProof: Bool { ProcessInfo.processInfo.arguments.contains("-CantripUITestPhoneProof") }

    /// Face ID can't be satisfied from a UI test on the simulator; only fixture-host runs skip it.
    static let authorizeSensitiveAction: (String) async throws -> Void = { reason in
        if pairsWithFixtureHost { return }
        try await CantripBiometrics.authorize(reason)
    }

    /// `-CantripUITestBackendCommands` answers every session's `/commands` call with the generic
    /// contract fixture (and treats every session as listing commands), so "/" suggestions show
    /// against fixture hosts that don't serve the route.
    static let backendCommands: BackendCommandsResponse? = {
        guard ProcessInfo.processInfo.arguments.contains("-CantripUITestBackendCommands") else { return nil }
        return try? JSONDecoder().decode(BackendCommandsResponse.self, from: Data(backendCommandsJSON.utf8))
    }()

    /// The generic fixture from the host contract. Never put real skill names here.
    static let backendCommandsJSON = """
    {"backend":"Copilot","workdir":"/tmp/project","revision":"r1","status":null,"commands":[
     {"name":"plan","description":"Create an implementation plan before coding","kind":"builtin","source":"Copilot","inputHint":"prompt","requiresInput":false,"aliases":[],"insert":"/plan ","availability":"runs","note":null,"action":null},
     {"name":"usage","description":"Display session usage metrics and statistics","kind":"builtin","source":"Copilot","inputHint":null,"requiresInput":false,"aliases":[],"insert":"/usage ","availability":"runs","note":null,"action":null},
     {"name":"model","description":"Select the AI model for this session","kind":"builtin","source":"Copilot","inputHint":"model","requiresInput":false,"aliases":[],"insert":"/model ","availability":"cantrip","note":"Opens this tab's model settings.","action":"modelSettings"},
     {"name":"allow-all","description":"Enable all permissions","kind":"builtin","source":"Copilot","inputHint":"[on|off|show]","requiresInput":false,"aliases":["yolo"],"insert":"/allow-all ","availability":"unavailable","note":"Cantrip's approval settings decide what Copilot may do in this tab.","action":null},
     {"name":"fixture-skill","description":"Fixture project skill for tests","kind":"skill","source":"Project","inputHint":"instructions for the skill","requiresInput":false,"aliases":[],"insert":"/fixture-skill ","availability":"runs","note":null,"action":null},
     {"name":"review-helper","description":"Review the current diff","kind":"custom","source":"Personal","inputHint":null,"requiresInput":false,"aliases":[],"insert":"/review-helper ","availability":"runs","note":null,"action":null}
    ]}
    """

    /// `-CantripUITestHardwareKeyboard` treats a hardware keyboard as attached (compact "/" rows
    /// then show their keyboard highlight) on a simulator without one.
    static var attachesHardwareKeyboard: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestHardwareKeyboard")
    }

    /// `-CantripUITestExpandUnavailableSkills` opens the Duo sidebar's "Can't run here" group.
    static var expandsUnavailableSkills: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestExpandUnavailableSkills")
    }

    /// `-CantripUITestSlashScrollToEnd` scrolls the "/" list to its last rows once it shows.
    static var scrollsSlashListToEnd: Bool {
        ProcessInfo.processInfo.arguments.contains("-CantripUITestSlashScrollToEnd")
    }

    /// `-CantripUITestChooseSlashCommand usage` chooses that row through the same action as a tap
    /// once the "/" list (or, without composer text, the chat's command list) has it, for
    /// end-to-end checks where UI automation can't reach the app.
    static var slashCommandToChoose: String? {
        UserDefaults.standard.string(forKey: "CantripUITestChooseSlashCommand")
    }

    /// `-CantripUITestSettings models` opens Settings on that page once the Mac answers (`home`
    /// opens its list), and `-CantripUITestModelSettings YES` the tab's Model Settings, for screenshots.
    /// Accepts both the 7 new semantic destination IDs and all 10 legacy `SettingsPage` raw values.
    static var settingsTarget: String? { UserDefaults.standard.string(forKey: "CantripUITestSettings") }
    static var settingsPage: SettingsPage? { settingsTarget.flatMap(SettingsDestination.migrate) }
    static var opensModelSettings: Bool { UserDefaults.standard.bool(forKey: "CantripUITestModelSettings") }

    /// `-CantripUITestComposerText "/pl"` types that text into the composer and focuses it once a
    /// session is ready, for screenshots of the "/" suggestions without driving the keyboard.
    static var composerText: String? { UserDefaults.standard.string(forKey: "CantripUITestComposerText") }

    @MainActor
    static func waitUntil(
        attempts: Int = 200,
        interval: Duration = .milliseconds(100),
        _ condition: () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(for: interval) // check:allow-timer: debug-only UITest fixture readiness poll
        }
        return condition()
    }

    @MainActor
    static func settle(seconds: Double) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(for: .seconds(seconds)) // check:allow-timer: debug-only UITest fixture settle wait
    }

    @MainActor
    static func composerTextWhenReady(_ isReady: () -> Bool) async -> String? {
        guard let text = composerText else { return nil }
        guard await waitUntil(isReady) else { return nil }
        await settle(seconds: 1)
        return text
    }

    /// `-CantripUITestRemoteURL http://127.0.0.1:<port> -CantripUITestRemoteToken <token>` pairs
    /// with a local fixture host (saved like a server added in Settings), so UI tests can drive real
    /// Remote and Home flows on the simulator. `-CantripUITestRemoteDirect <host:port>` also saves a
    /// direct address (pass an empty URL to reach the host only through its TLS-PSK listener). `-CantripUITestLane home` opens Cantrip Home, and
    /// `-CantripUITestNotifyHomeRun <session> -CantripUITestNotifyAfter <seconds>` taps a Home
    /// background-run input push through the same handler as a real notification;
    /// `-CantripUITestNotifyApproval <card>` does so for an action card's push.
    @MainActor
    static func pairRemoteIfRequested(_ remote: CantripRemoteModel, env: HermesEnv) async {
        let defaults = UserDefaults.standard
        guard let url = defaults.string(forKey: "CantripUITestRemoteURL"),
              let token = defaults.string(forKey: "CantripUITestRemoteToken") else { return }
        let direct = defaults.string(forKey: "CantripUITestRemoteDirect")
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        func saved() -> SavedServer? {
            remote.servers.servers.first {
                trimmed($0.url) == trimmed(url) && $0.directAddress == direct
                    && (try? remote.servers.credential(for: $0)) == token
            }
        }
        if saved() == nil {
            try? remote.addServer(ServerDraft(name: direct == nil ? "UI test host" : "Work laptop", url: url,
                                              credential: token, tailscaleOnly: !url.isEmpty,
                                              directAddress: direct ?? ""))
        }
        guard let server = saved() else { return }
        do { try await remote.selectServer(server) } catch { return }
        if defaults.string(forKey: "CantripUITestLane") == "home" {
            env.select(.home)
            await remote.selectHome()
        } else {
            env.select(.cantrip)
            _ = await waitUntil(attempts: 50) { !remote.sessions.isEmpty }
            if remote.selectedSession == nil, let first = remote.sessions.first {
                await remote.selectSession(first.id)
            }
        }
        // `-CantripUITestNotifyTab <session> -CantripUITestNotifyAfter <seconds>` taps a tab's
        // completion push, which opens the tab inside Cantrip Home.
        if let sessionID = defaults.string(forKey: "CantripUITestNotifyTab"), let serverID = remote.selectedServerID {
            await settle(seconds: defaults.double(forKey: "CantripUITestNotifyAfter"))
            CantripNotifications.shared.simulateTapForUITest([
                "cantrip": [
                    "eventID": UUID().uuidString, "serverID": serverID.uuidString, "sessionID": sessionID,
                    "fingerprint": CantripRemoteModel.notificationFingerprintForUITest(token), "kind": "completion",
                ],
            ])
        }
        if let card = defaults.string(forKey: "CantripUITestNotifyApproval"), let serverID = remote.selectedServerID {
            await settle(seconds: defaults.double(forKey: "CantripUITestNotifyAfter"))
            CantripNotifications.shared.simulateTapForUITest([
                "cantrip": [
                    "eventID": card, "serverID": serverID.uuidString, "sessionID": CantripHomeIdentity.sessionID,
                    "fingerprint": CantripRemoteModel.notificationFingerprintForUITest(token),
                    "kind": CantripNotificationTarget.approvalKind,
                ],
            ])
        }
        if let sessionID = defaults.string(forKey: "CantripUITestNotifyHomeRun"), let serverID = remote.selectedServerID {
            await settle(seconds: defaults.double(forKey: "CantripUITestNotifyAfter"))
            CantripNotifications.shared.simulateTapForUITest([
                "cantrip": [
                    "eventID": UUID().uuidString, "serverID": serverID.uuidString, "sessionID": sessionID,
                    "fingerprint": CantripRemoteModel.notificationFingerprintForUITest(token), "kind": "input", "home": "run",
                ],
            ])
        }
    }
}

/// `-CantripUITestViewFixture`: a saved view answer on the view's own screen, with no Mac.
struct CantripViewFixtureScreen: View {
    let remote: CantripRemoteModel
    private let detail: CantripHomeViewDetail?
    private let failure: String?
    @State private var stack: [String]

    init(path: String, remote: CantripRemoteModel) {
        self.remote = remote
        do {
            let detail = try JSONDecoder().decode(CantripHomeViewDetail.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            self.detail = detail
            failure = nil
            _stack = State(initialValue: UserDefaults.standard.bool(forKey: "CantripUITestViewFixtureList") ? [] : [detail.view.id])
        } catch {
            detail = nil
            failure = "\(path): \(error)"
            _stack = State(initialValue: [])
        }
    }

    var body: some View {
        if let detail {
            NavigationStack(path: $stack) {
                List {
                    Section("Views") {
                        NavigationLink(value: detail.view.id) { CantripHomeViewThumbnail(view: detail.view, detail: detail, remote: remote) }
                            .buttonStyle(.plain)
                            .viewThumbnailAccessibility(detail.view)
                    }
                }
                .listStyle(.plain)
                .navigationTitle("Tasks")
                .navigationDestination(for: String.self) { _ in
                    CantripHomeViewScreen(remote: remote, summary: detail.view, showChat: {}, fixture: detail)
                }
            }
            .onAppear { selectTab(in: detail.card) }
        } else {
            ContentUnavailableView("No view fixture", systemImage: "rectangle.3.group", description: Text(failure ?? ""))
        }
    }

    private func selectTab(in card: CantripCard) {
        let tab = UserDefaults.standard.integer(forKey: "CantripUITestViewTab")
        guard tab > 0 else { return }
        for (index, block) in card.blocks.enumerated() where block.type == "tabs" {
            CantripCardTabSelections.shared.select(tab, for: "\(card.id):\(index)")
        }
    }
}

#if os(iOS)
struct CantripImageViewerFixtureView: View {
    @State private var source = CantripViewerSource()
    private let image: UIImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 1000), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 400, y: 250, width: 800, height: 500))
        }
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Viewer fixture").font(.largeTitle.bold())
            Button {
                CantripImageViewerPresenter.present(
                    title: "Fixture image", imageLabel: "Fixture image", placeholder: image,
                    sourceFrame: source.frame, loadID: "fixture", load: { [image] in image }
                )
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 180, height: 135)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .cantripViewerSource(source)
            }
            .accessibilityLabel("Open image")
            .accessibilityIdentifier("fixture.openImage")
            Spacer()
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif

/// `-CantripUITestRunsOn pick|benchmark|pinned|moving` shows Runs On over a list of tabs, with made-up devices.
struct CantripRunsOnFixtureScreen: View {
    let screen: String
    @ObservedObject var remote: CantripRemoteModel
    @State private var shows = false

    private var tabs: [CantripRemoteSession] {
        func tab(_ id: String, _ title: String, _ device: CantripTabDevice?) -> CantripRemoteSession {
            var tab = CantripRemoteSession(id: id, title: title, workdir: "/tmp", isStreaming: false, canResume: false, councilMode: false,
                                           queuedCount: 0, status: nil, messages: nil, supportsImageAttachments: true, queued: nil)
            tab.device = device
            tab.isStreaming = id == "a" && ["working", "leaving"].contains(screen)
            return tab
        }
        return [tab("a", "Tidy the release notes", screen == "moving" ? .init(state: .moving, to: "Desk B", message: "Sending the project")
                    : screen == "leaving" ? .init(state: .moving, to: "Desk B", message: "Finishing the current step") : nil),
                tab("b", "Compare two layouts", .init(id: "b", name: "Desk B", online: true)),
                tab("c", "Read the crash log", .init(id: "b", name: "Desk B", online: false)),
                tab("d", "Update the guide", .init(state: .failed, to: "Desk B", message: "Desk B went offline. The tab still runs here."))]
    }

    private var placement: CantripTabPlacement {
        let busy = screen == "benchmark" ? "A benchmark is running on Desk B." : nil
        return CantripTabPlacement(
            devices: [.init(id: "a", name: "Desk A", current: true, eligible: false),
                      .init(id: "b", name: "Desk B", eligible: busy == nil && screen != "pinned", reason: busy),
                      .init(id: "c", name: "Laptop", eligible: false, reason: "Laptop is offline.")],
            moving: ["moving", "leaving"].contains(screen),
            canStay: screen == "leaving",
            reason: screen == "pinned" ? "This tab read Mail, so it stays on this Mac." : nil)
    }

    var body: some View {
        NavigationStack {
            List(tabs) { tab in
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title)
                    if let detail = CantripTabRowText.detail(for: tab) {
                        Text(detail.text).font(.subheadline).foregroundStyle(detail.isActive ? Color.accentColor : .secondary)
                    }
                }
            }
            .navigationTitle("Tabs")
        }
        .onAppear { remote.sessions = tabs; shows = true }
        .sheet(isPresented: $shows) { CantripTabDeviceSheet(model: remote, sessionID: "a", read: { placement }) }
    }
}
#endif
