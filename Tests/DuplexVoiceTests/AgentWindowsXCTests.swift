import AppKit
import ApplicationServices
import XCTest
@testable import Cantrip

/// Background windows (docs/agent-windows.md): what an agent may do in a Mac app without asking, what asks
/// each time, what is refused, and that the user's Stop, lock and switch always win.
@MainActor
final class AgentWindowsXCTests: XCTestCase {
    private final class Window: NSObject {}

    private final class Driver: AgentWindowDriver {
        var problem: String?
        var apps: [String: AgentWindowApp] = [:]
        var elements: [AgentWindowElement] = []
        var shared = false, restored = false
        var reads = 0, revoked = 0
        var alive = true
        var performed: [(AgentWindowAction, Int)] = []
        var opened = 0, closed = 0, shown = 0
        /// The one window of an app that keeps to one.
        var only: Window?
        var duringPerform: (() -> Void)?

        func unavailable(picture: Bool) -> String? { problem }
        func app(named name: String) -> AgentWindowApp? { apps[name] }
        func isOpen(_ app: AgentWindowApp) -> Bool { shared }
        func open(_ app: AgentWindowApp) async throws -> AgentWindowOpened {
            opened += 1
            return AgentWindowOpened(handle: only ?? Window(), title: "Document", shared: shared, restored: restored)
        }
        func read(_ handle: AnyObject) async throws -> [AgentWindowElement] { reads += 1; return elements }
        func survey(_ handle: AnyObject, around index: Int?) async throws -> AgentWindowSurvey {
            AgentWindowSurvey(elements: elements, target: index, complete: complete)
        }
        var complete = true
        func current(_ handle: AnyObject, _ index: Int) async -> AgentWindowElement? { elements.indices.contains(index) ? elements[index] : nil }
        func perform(_ action: AgentWindowAction, _ handle: AnyObject, _ index: Int) async throws {
            performed.append((action, index))
            if case .setText(let text) = action { elements[index].value = text }
            duringPerform?()
        }
        func picture(_ handle: AnyObject) async throws -> AgentWindowPicture { AgentWindowPicture(jpeg: Data([0xFF, 0xD8, 0xFF]), width: 3, height: 2) }
        func show(_ handle: AnyObject) async throws { shown += 1 }
        func close(_ handle: AnyObject) async { closed += 1 }
        func isAlive(_ handle: AnyObject) -> Bool { alive }
        func revoke(_ handle: AnyObject) { revoked += 1 }
    }

    private var driver: Driver!
    private var windows: AgentWindows!
    private var defaults: UserDefaults!
    private var suite = ""
    private var clock = Date()
    private var asked: [(title: String, detail: String)] = []
    private var answer: () -> Bool = { true }
    private let tab = UUID()

    override func setUp() async throws {
        suite = "agent-windows-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        driver = Driver()
        driver.apps["Notes"] = AgentWindowApp(name: "Notes", bundleID: "com.apple.Notes", path: "/System/Applications/Notes.app")
        asked = []
        answer = { true }
        windows = make()
        windows.setEnabled(true)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func make() -> AgentWindows {
        AgentWindows(defaults: defaults, driver: driver, now: { self.clock }, approve: { _, title, detail in
            self.asked.append((title, detail))
            return self.answer()
        }, tabName: { _ in "Example tab" })
    }

    private func button(_ label: String, role: String = "AXButton") -> AgentWindowElement {
        AgentWindowElement(role: role, label: label, pressable: true)
    }

    private func field(_ value: String = "", label: String = "Title", subrole: String = "") -> AgentWindowElement {
        AgentWindowElement(role: "AXTextField", subrole: subrole, label: label, value: value, editable: true)
    }

    /// Opens Notes showing `elements`, read once, with nothing asked yet.
    private func ready(_ elements: [AgentWindowElement], shared: Bool = false) async throws -> UUID {
        driver.elements = elements
        driver.shared = shared
        let id = try await windows.open("Notes", tab: tab).id
        _ = try await windows.read(id, tab: tab)
        asked = []
        return id
    }

    private func refused(_ expected: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("it went ahead", file: file, line: line)
        } catch {
            let message = (error as? AgentWindowError)?.message ?? "\(error)"
            XCTAssertTrue(expected.isEmpty || message.contains(expected), message, file: file, line: line)
        }
    }

    // MARK: Switch and lock

    func testItIsOffUntilTheUserTurnsItOnAndOffStopsEverything() async throws {
        let off = AgentWindows(defaults: try XCTUnwrap(UserDefaults(suiteName: suite + "-off")), driver: driver, approve: { _, _, _ in true }, tabName: { _ in nil })
        XCTAssertFalse(off.enabled)
        await refused("are off") { _ = try await off.open("Notes", tab: self.tab) }
        XCTAssertEqual(driver.opened, 0)

        let id = try await ready([button("Back")])
        XCTAssertEqual(windows.count, 1)
        windows.setEnabled(false)
        XCTAssertEqual(windows.count, 0)
        await refused("are off") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        await refused("no longer in use") { _ = try await self.windows.picture(id) }
        XCTAssertTrue(driver.performed.isEmpty)
    }

    func testALockedMacRefusesOpeningActingAndPictures() async throws {
        let id = try await ready([button("Back")])
        driver.problem = "The Mac is locked."
        await refused("locked") { _ = try await self.windows.open("Notes", tab: self.tab) }
        await refused("locked") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        await refused("locked") { _ = try await self.windows.look(id, tab: self.tab) }
        await refused("locked") { _ = try await self.windows.picture(id) }
        XCTAssertEqual(windows.status().problem, "The Mac is locked.")
        XCTAssertTrue(driver.performed.isEmpty)
    }

    func testLockingWhileAQuestionIsOpenStopsTheAction() async throws {
        let id = try await ready([button("Delete")])
        answer = { self.driver.problem = "The Mac is locked."; return true }
        await refused("locked") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        XCTAssertTrue(driver.performed.isEmpty)
    }

    // MARK: Opening

    func testOpeningAlwaysAsksAndANoOpensNothing() async throws {
        answer = { false }
        await refused("didn't approve") { _ = try await self.windows.open("Notes", tab: self.tab) }
        XCTAssertEqual(asked.map(\.title), ["Use Notes in the background?"])
        XCTAssertEqual(driver.opened, 0)
        answer = { true }
        _ = try await windows.open("Notes", tab: tab)
        _ = try await windows.open("Notes", tab: tab)
        XCTAssertEqual(asked.count, 3, "each opening asks")
    }

    func testAppsThatHoldCredentialsRunCommandsOrBrowseAreRefusedWithoutAsking() async throws {
        func app(_ id: String, path: String = "/Applications/Example.app", category: String = "", web: Bool = false) -> AgentWindowApp {
            AgentWindowApp(name: "Example", bundleID: id, path: path, category: category, opensWebPages: web)
        }
        for blocked in [app("com.apple.Terminal"), app("com.apple.systempreferences"), app("com.apple.finder"), app("com.bitwarden.desktop"),
                        app("com.apple.Passwords"), app("com.apple.ScreenContinuity"), app("com.wireguard.macos"), app("com.example.editor", category: "public.app-category.developer-tools"),
                        app("com.example.browser", web: true), app("com.example.app", path: "/Users/example/Downloads/Example.app"),
                        app("com.example.cantrip.agent"), app("")] {
            driver.apps["Blocked"] = blocked
            await refused("") { _ = try await self.windows.open("Blocked", tab: self.tab) }
        }
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(driver.opened, 0)
        // The real apps on this Mac carry the IDs the list names.
        for name in ["Terminal", "System Settings", "Passwords", "Safari", "Script Editor", "Shortcuts", "Automator"] {
            guard let real = MacAgentWindowDriver().app(named: name) else { continue }
            XCTAssertNotNil(AgentWindowRules.refusal(real, own: nil), "\(name) (\(real.bundleID))")
        }
    }

    func testOnlyMenuItemsThatOpenAWindowAreUsed() {
        for title in ["New", "New Window", "New Finder Window"] { XCTAssertTrue(MacAgentWindowDriver.opensWindow(title), title) }
        for title in ["New Note", "New Event", "New Reminder", "New Private Tab", "New Message", "New Window…"] {
            XCTAssertFalse(MacAgentWindowDriver.opensWindow(title), title)
        }
    }

    func testAWindowBelongsToOneTabAndThereIsALimit() async throws {
        let id = try await ready([button("Back")])
        await refused("another tab") { _ = try await self.windows.read(id, tab: UUID()) }
        await refused("another tab") { _ = try await self.windows.act(.press, on: 0, in: id, tab: UUID()) }
        await refused("another tab") { try await self.windows.close(id, tab: UUID()) }
        XCTAssertTrue(windows.list(tab: UUID()).isEmpty)
        for _ in 1..<AgentWindows.maxWindows { _ = try await windows.open("Notes", tab: tab) }
        await refused("the limit") { _ = try await self.windows.open("Notes", tab: self.tab) }
        windows.stopAll()
        driver.only = Window()
        _ = try await windows.open("Notes", tab: tab)
        await refused("another agent is using it") { _ = try await self.windows.open("Notes", tab: UUID()) }
    }

    // MARK: Acting

    func testOnlyMovingAroundGoesWithoutAsking() async throws {
        let row = AgentWindowElement(role: "AXRow", label: "Packing list", selectable: true)
        for (element, action) in [(button("Back"), AgentWindowAction.press), (row, .select), (field(), .setText("Hello")),
                                  (button("Details", role: "AXDisclosureTriangle"), .press)] {
            let id = try await ready([element])
            _ = try await windows.act(action, on: 0, in: id, tab: tab)
            XCTAssertTrue(asked.isEmpty, "\(element.label) asked")
        }
        XCTAssertEqual(driver.performed.count, 4)
    }

    func testEverythingElseAsksEachTimeAndNamesTheExactTarget() async throws {
        for label in ["Send", "Delete", "OK", "Done", "Share", "Backup now", "Forward"] {
            let id = try await ready([button(label)])
            answer = { false }
            await refused("didn't approve") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
            XCTAssertEqual(asked.map(\.title), ["Press “\(label)” in Notes?"])
            answer = { true }
            _ = try await windows.act(.press, on: 0, in: id, tab: tab)
            _ = try await windows.read(id, tab: tab)
            _ = try await windows.act(.press, on: 0, in: id, tab: tab)
            XCTAssertEqual(asked.count, 3, "a yes covers one press")
            windows.stopAll()
        }
        XCTAssertEqual(driver.performed.count, 14)
    }

    func testTextTheUserWroteIsNeverReplacedWithoutAsking() async throws {
        var id = try await ready([field("Their words")])
        answer = { false }
        await refused("didn't approve") { _ = try await self.windows.act(.setText("New words"), on: 0, in: id, tab: self.tab) }
        XCTAssertTrue(asked[0].detail.contains("Now: Their words") && asked[0].detail.contains("New: New words"), asked[0].detail)
        // The agent's own text may be changed again; an empty field in the user's window may not.
        answer = { true }
        id = try await ready([field()])
        _ = try await windows.act(.setText("Draft"), on: 0, in: id, tab: tab)
        _ = try await windows.read(id, tab: tab)
        _ = try await windows.act(.setText("Better draft"), on: 0, in: id, tab: tab)
        XCTAssertTrue(asked.isEmpty)
        id = try await ready([field()], shared: true)
        _ = try await windows.act(.setText("Draft"), on: 0, in: id, tab: tab)
        XCTAssertEqual(asked.count, 1)
        driver.restored = true
        id = try await ready([field()])
        _ = try await windows.act(.setText("Draft"), on: 0, in: id, tab: tab)
        XCTAssertEqual(asked.count, 1, "the app brought this window back itself: the empty field may be part of the user's draft")
        driver.restored = false
        id = try await ready([field()])
        try await windows.show(id)
        _ = try await windows.act(.setText("Draft"), on: 0, in: id, tab: tab)
        XCTAssertEqual(asked.count, 1, "a window brought to the front is the user's too")
    }

    func testPasswordsMenusAndUnnamedButtonsAreRefusedWithoutAsking() async throws {
        let secure = field("", label: "Password", subrole: "AXSecureTextField")
        var off = button("Send")
        off.enabled = false
        for (element, action, reason) in [(secure, AgentWindowAction.setText("x"), "password field"), (secure, .submit, "password field"),
                                          (button("Font", role: "AXPopUpButton"), .press, "menu"), (button("More", role: "AXMenuButton"), .press, "menu"),
                                          (button(""), .press, "no name"), (off, .press, "switched off")] {
            let id = try await ready([element])
            await refused(reason) { _ = try await self.windows.act(action, on: 0, in: id, tab: self.tab) }
            windows.stopAll()
        }
        XCTAssertTrue(asked.isEmpty && driver.performed.isEmpty)
        let id = try await ready([secure])
        await refused("password field") { _ = try await self.windows.look(id, tab: self.tab) }
    }

    /// The control under a number is checked again right before the action: after the read and after the answer.
    func testAControlThatChangedIsNeverPressed() async throws {
        var id = try await ready([button("Archive")])
        driver.elements = [button("Delete")]
        await refused("changed") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        XCTAssertTrue(asked.isEmpty)
        windows.stopAll()

        id = try await ready([button("Archive")])
        answer = { self.driver.elements = [self.button("Delete")]; return true }
        await refused("changed") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        windows.stopAll()

        answer = { true }
        id = try await ready([field("Their words")])
        answer = { self.driver.elements[0].value = "Newer words"; return true }
        await refused("changed") { _ = try await self.windows.act(.setText("x"), on: 0, in: id, tab: self.tab) }
        XCTAssertTrue(driver.performed.isEmpty)
        answer = { true }
        // Numbers are good for one action.
        id = try await ready([button("Back"), button("Forward")])
        _ = try await windows.act(.press, on: 0, in: id, tab: tab)
        await refused("Read the window first") { _ = try await self.windows.act(.press, on: 1, in: id, tab: self.tab) }
    }

    /// Looking must not renumber what the agent read: a later press would land on another control with the same name.
    func testLookingLeavesTheNumbersOfTheLastReadAlone() async throws {
        let id = try await ready([button("Archive")])
        let reads = driver.reads
        _ = try await windows.look(id, tab: tab)
        XCTAssertEqual(driver.reads, reads)
        _ = try await windows.act(.press, on: 0, in: id, tab: tab)
        XCTAssertEqual(driver.performed.count, 1)
    }

    private func row(_ label: String, selected: Bool = false) -> AgentWindowElement {
        AgentWindowElement(role: "AXRow", label: label, selectable: true, selected: selected)
    }

    /// Selecting goes without asking, so the card for "Delete" has to say what is selected, and the answer covers only that.
    func testTheCardSaysWhatAPressActsOnAndTheAnswerCoversOnlyThat() async throws {
        var inRow = button("Delete")
        inRow.depth = 1
        let shown = [row("Rent"), row("Packing list", selected: true), inRow, field("Example Person", label: "To"),
                     field("secret", label: "Password", subrole: "AXSecureTextField"), button("Send")]
        var id = try await ready(shown)
        _ = try await windows.act(.press, on: 2, in: id, tab: tab)
        let detail = try XCTUnwrap(asked.first?.detail)
        for line in ["In the row: Packing list", "Selected: Packing list", "To: Example Person"] { XCTAssertTrue(detail.contains(line), detail) }
        XCTAssertFalse(detail.contains("secret") || detail.contains("Rent") || detail.contains("could read"), detail)
        driver.performed = []

        let changes: [(String, () -> Void)] = [
            ("the selection", { self.driver.elements[0].selected = true }),
            ("a filled field", { self.driver.elements[3].value = "Someone Else" }),
            ("what could be read", { self.driver.complete = false }),
        ]
        for (what, change) in changes {
            windows.stopAll()
            driver.complete = true
            answer = { true }
            id = try await ready(shown)
            answer = { change(); return true }
            await refused("changed") { _ = try await self.windows.act(.press, on: 5, in: id, tab: self.tab) }
            XCTAssertTrue(driver.performed.isEmpty, what)
        }
        answer = { true }
        id = try await ready(shown)
        _ = try await windows.act(.press, on: 5, in: id, tab: tab)
        XCTAssertTrue(asked[0].detail.contains("more than Cantrip could read"), asked[0].detail)
    }

    func testTheLogNeverHoldsAControlsName() {
        func title(_ source: String) -> String {
            BackendInputRequest(kind: .approval, source: source, title: "Press “Example Person” in Notes?", detail: "") { _ in }.snapshot.logTitle
        }
        XCTAssertFalse(title(AgentWindows.askSource).contains("Example Person"))
        XCTAssertTrue(title("Cantrip policy").contains("Example Person"))
    }

    // MARK: Stop, show, close

    /// Stop also reaches an action that already left for the app but waits behind another window's work.
    func testStopCancelsAnActionThatIsAlreadyQueued() async throws {
        final class Count: @unchecked Sendable { var value = 0 }
        let applied = Count()
        let real = MacAgentWindowDriver { _, _ in applied.value += 1; return .success }
        for stopped in [false, true] {
            let element = AXUIElementCreateApplication(getpid())
            let handle = MacAgentWindowDriver.Handle(pid: getpid(), window: element, launched: false)
            handle.elements = [element]
            real.queue.suspend()
            let acting = Task { try await real.perform(.press, handle, 0) }
            for _ in 0..<50 { await Task.yield() }
            if stopped { real.revoke(handle) }
            real.queue.resume()
            let result = await acting.result
            if stopped { XCTAssertThrowsError(try result.get()) } else { XCTAssertNoThrow(try result.get()) }
            XCTAssertEqual(applied.value, 1, "stopped: \(stopped)")
        }
        // Every way a tab loses its window goes through it.
        let id = try await ready([])
        try windows.stop(id)
        XCTAssertEqual(driver.revoked, 1)
        _ = try await ready([])
        windows.setEnabled(false)
        XCTAssertEqual(driver.revoked, 2)
    }

    func testStopWhileAQuestionIsOpenWinsOverAYes() async throws {
        let id = try await ready([button("Send")])
        answer = { try? self.windows.stop(id); return true }
        await refused("the user stopped it") { _ = try await self.windows.act(.press, on: 0, in: id, tab: self.tab) }
        XCTAssertTrue(driver.performed.isEmpty)
        answer = { self.windows.stopAll(); return true }
        let before = driver.opened
        await refused("stopped") { _ = try await self.windows.open("Notes", tab: self.tab) }
        XCTAssertEqual(driver.opened, before)
        XCTAssertEqual(driver.closed, 0, "Stop leaves the window open")
    }

    func testTheAgentClosesOnlyAWindowThatIsItsOwn() async throws {
        var id = try await ready([])
        try await windows.close(id, tab: tab)
        XCTAssertEqual(driver.closed, 1)
        id = try await ready([])
        try await windows.show(id)
        XCTAssertEqual(driver.shown, 1)
        try await windows.close(id, tab: tab)
        id = try await ready([], shared: true)
        try await windows.close(id, tab: tab)
        XCTAssertEqual(driver.closed, 1, "one the user looked at, or their own, stays open")
        XCTAssertEqual(windows.count, 0)
    }

    func testUnusedAndClosedWindowsLeaveTheList() async throws {
        _ = try await ready([])
        clock.addTimeInterval(AgentWindows.idleLimit + 1)
        XCTAssertTrue(windows.status().windows.isEmpty)
        _ = try await ready([])
        driver.alive = false
        XCTAssertTrue(windows.status().windows.isEmpty)
    }

    // MARK: Who may ask

    /// "Act on my behalf", hooks and answers kept for later never stand in for the user: the card stays until it's answered.
    func testActOnMyBehalfNeverAnswersTheCard() async throws {
        let settings = AppSettings.shared
        let before = (settings.allowActions, CodeModeHost.manager)
        defer { settings.allowActions = before.0; CodeModeHost.manager = before.1 }
        settings.allowActions = true
        let manager = SessionManager()
        CodeModeHost.manager = manager
        let session = manager.homeSession
        let idle = await AgentWindows.askInTab(session.id, "Press “Send” in Notes?", "")
        XCTAssertFalse(idle, "no turn is running")
        session.isStreaming = true
        defer { session.isStreaming = false }
        for (decision, expected) in [(InputRequestAnswer.Decision.deny, false), (.approve, true)] {
            var result: Bool?
            let asking = Task { result = await AgentWindows.askInTab(session.id, "Press “Send” in Notes?", "Window: Document") }
            while session.pendingInputs.isEmpty { await Task.yield() }
            for _ in 0..<50 { await Task.yield() }
            XCTAssertNil(result, "it was answered without the user")
            let card = try XCTUnwrap(session.pendingInputs.first)
            XCTAssertEqual(card.title, "Press “Send” in Notes?")
            try session.respondToInput(id: card.id, answer: .init(decision: decision))
            await asking.value
            XCTAssertEqual(result, expected)
        }
    }

    func testThePolicyGateLeavesTheQuestionToTheWindowRulesButKeepsEveryRefusal() {
        func outcome(_ tool: String, guardrail: CantripHomeGuardrail? = nil, sandbox: WorkspaceSandboxMode = .off,
                     rules: [AgentPolicyRule] = []) -> AgentPolicyOutcome {
            var context = AgentPolicyContext(home: "/Users/example", worktree: "/tmp", project: nil, temporaryRoots: [])
            context.sandboxMode = sandbox
            var policy = AgentPolicyDocument()
            policy.rules = rules
            return AgentPolicyGate.decide(.init(kind: .mcp, server: AgentWindowsMCP.serverName, tool: tool), guardrail: guardrail, approval: .ask,
                                          label: "Tab", workdir: "/tmp", policy: policy, context: context, evaluateHooks: false)
        }
        func allows(_ outcome: AgentPolicyOutcome) -> Bool { if case .allow = outcome { return true } else { return false } }
        let before = CantripPaths.defaults.object(forKey: AgentWindows.settingKey)
        defer { CantripPaths.defaults.set(before, forKey: AgentWindows.settingKey) }
        CantripPaths.defaults.set(false, forKey: AgentWindows.settingKey)
        XCTAssertFalse(allows(outcome("press")), "nothing is let through while the switch is off")
        CantripPaths.defaults.set(true, forKey: AgentWindows.settingKey)
        for tool in AgentWindowsMCP.toolNames { XCTAssertTrue(allows(outcome(tool)), tool) }
        XCTAssertFalse(allows(outcome("something_else")))
        XCTAssertFalse(allows(outcome("press", sandbox: .workspaceWrite)), "a sandboxed tab asks first")
        XCTAssertFalse(allows(outcome("press", guardrail: .unattended)))
        XCTAssertFalse(allows(outcome("press", rules: [.init(id: "no-windows", effect: .deny, reason: "Off limits.", mcp: ["cantrip_windows"])])))
    }

    func testOnlyAnAttendedTabWithATurnRunningGetsIn() async throws {
        let before = CodeModeHost.manager
        defer { CodeModeHost.manager = before }
        let manager = SessionManager()
        CodeModeHost.manager = manager
        let session = manager.homeSession
        func allowed(_ tab: String?, backend: String = "Copilot") -> Bool {
            if case .success = AgentWindowsMCP.attendedTab(.init(server: AgentWindowsMCP.serverName, tab: tab, backend: backend), tool: "press") { return true }
            return false
        }
        XCTAssertFalse(allowed(nil))
        XCTAssertFalse(allowed(UUID().uuidString))
        XCTAssertFalse(allowed(session.id.uuidString), "no turn is running")
        session.isStreaming = true
        defer { session.isStreaming = false }
        XCTAssertTrue(allowed(session.id.uuidString))
        MCPHost.taskRunTabs.insert(session.id.uuidString)
        XCTAssertFalse(allowed(session.id.uuidString), "a scheduled run is unattended")
        MCPHost.taskRunTabs.remove(session.id.uuidString)
        let background = manager.homeBackgroundSession
        background.isStreaming = true
        defer { background.isStreaming = false }
        XCTAssertFalse(allowed(background.id.uuidString))
    }

    func testServersThatStayPrivateOrRunProgramsNeverReachIt() {
        XCTAssertTrue(PrivateLocalTools.blockedServers.contains(AgentWindowsMCP.serverName))
        XCTAssertTrue(DuplexVoiceToolPolicy.defaultDisabledMCPServers.contains(AgentWindowsMCP.serverName))
        XCTAssertTrue(AgentCompiledPolicy.unavailableBotServers.contains(AgentWindowsMCP.serverName))
        XCTAssertTrue(AgentConsultPolicy.excludedDefaultServers.contains(AgentWindowsMCP.serverName))
        // Code mode and lazy connectors list the registry's servers: this one is never in it.
        let imported = MCPRegistry.importConfigs(copilot: ["mcpServers": ["cantrip_windows": ["command": "relay"]]], claude: nil)
        XCTAssertFalse(imported.servers.contains { $0.name == AgentWindowsMCP.serverName })
        XCTAssertNotNil(TabPin.reason(tool: "mcp__cantrip_windows__open_app", input: nil, policy: PrivacyGateSettings()), "its tab stays on this Mac")
    }

    // MARK: Tools

    private func call(_ name: String, _ arguments: [String: Any] = [:], as tab: UUID? = nil) async -> (text: String, isError: Bool) {
        let result = await AgentWindowsMCP.call(name, arguments, hello: .init(server: AgentWindowsMCP.serverName, tab: nil, backend: nil), windows: windows) { _, _ in
            .success(tab ?? self.tab)
        }
        let content = (result["content"] as? [[String: Any]])?.first
        return (content?["text"] as? String ?? content?["type"] as? String ?? "", result["isError"] as? Bool ?? true)
    }

    func testTheToolsReadActAndHideWhatLooksLikeACredential() async throws {
        driver.elements = [button("Send"), field("sk-ant-api03-" + String(repeating: "a", count: 90)), field("hidden", label: "Password", subrole: "AXSecureTextField")]
        let opened = await call("open_app", ["app": "Notes"])
        XCTAssertFalse(opened.isError, opened.text)
        let id = try XCTUnwrap(windows.windows.first?.id.uuidString)
        let read = await call("read_window", ["window": id])
        XCTAssertTrue(read.text.contains("0 Button “Send” [press]"), read.text)
        XCTAssertTrue(read.text.contains("(password field)"), read.text)
        XCTAssertFalse(read.text.contains("sk-ant-api03-aaaa"), read.text)
        let pressed = await call("press", ["window": id, "element": 0])
        XCTAssertEqual(pressed.text, "Pressed “Send”. Read the window again to see what changed.")
        let other = await call("read_window", ["window": id], as: UUID())
        XCTAssertTrue(other.isError)
        let closed = await call("close_window", ["window": id])
        XCTAssertEqual(closed.text, "Closed.")
        let unknown = await call("run", [:])
        XCTAssertTrue(unknown.isError)
    }

    // MARK: Paired clients

    func testPairedClientsSeeWatchShowAndStopButNeverOpenActOrTurnItOn() async throws {
        let id = try await ready([button("Send")])
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, agentWindows: windows)
        server.advertisesLANService = false
        let port = Int.random(in: 24_000...45_000), token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { withExtendedLifetime(manager) { server.stop() } }
        while !server.isHTTPListenerReady { await Task.yield() }
        func request(_ path: String, _ method: String = "GET", auth: Bool = true) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
            request.httpMethod = method
            if auth { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if method == "POST" { request.httpBody = Data("{}".utf8) }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }
        for path in ["agent-windows", "agent-windows/\(id)/picture"] {
            let anonymous = try await request(path, auth: false)
            XCTAssertEqual(anonymous.0, 401, path)
        }
        let sessions = try await request("sessions")
        XCTAssertEqual(sessions.1["agentWindows"] as? Int, 1, "\(sessions.0) \(sessions.1.keys.sorted())")
        let list = try await request("agent-windows")
        let listed = try XCTUnwrap((list.1["windows"] as? [[String: Any]])?.first)
        XCTAssertEqual(listed["app"] as? String, "Notes")
        XCTAssertEqual(listed["tab"] as? String, "Example tab")
        let picture = try await request("agent-windows/\(id)/picture")
        XCTAssertEqual(picture.1["jpeg"] as? String, Data([0xFF, 0xD8, 0xFF]).base64EncodedString())
        let shown = try await request("agent-windows/\(id)/show", "POST")
        XCTAssertEqual(shown.0, 200)
        XCTAssertEqual(driver.shown, 1)
        for path in ["agent-windows/open", "agent-windows/\(id)/press", "agent-windows/\(id)/act", "agent-windows/enable"] {
            let reply = try await request(path, "POST")
            XCTAssertTrue([404, 405].contains(reply.0), "\(path): \(reply.0)")
        }
        XCTAssertTrue(driver.performed.isEmpty)
        let stopped = try await request("agent-windows/\(id)/stop", "POST")
        XCTAssertEqual((stopped.1["windows"] as? [Any])?.count, 0)
        // The tab list's count follows without anyone asking for the windows.
        let end = Date().addingTimeInterval(20)
        var count: Int?
        repeat { count = try await request("sessions").1["agentWindows"] as? Int } while count != 0 && Date() < end
        XCTAssertEqual(count, 0)
        let gone = try await request("agent-windows/\(id)/picture")
        XCTAssertEqual(gone.0, 409)
        func field(_ value: Any) -> [String: Any]? {
            if let object = value as? [String: Any] {
                return object["key"] as? String == AgentWindows.settingKey ? object : object.values.lazy.compactMap(field).first
            }
            return (value as? [Any])?.lazy.compactMap(field).first
        }
        XCTAssertEqual(field(SettingsManifest.manifest(local: false))?["readOnly"] as? Bool, true, "only the Mac itself turns it on")
    }

    // MARK: On a real Mac

    /// Opt-in (CANTRIP_AGENT_WINDOWS_LIVE=1), on an unlocked Mac: real apps, with the pointer and the front app left alone.
    func testRealAppsWorkBehindTheUsersWindows() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CANTRIP_AGENT_WINDOWS_LIVE"] == "1", "set CANTRIP_AGENT_WINDOWS_LIVE=1")
        let live = AgentWindows(defaults: defaults, driver: MacAgentWindowDriver(), approve: { _, _, _ in true }, tabName: { _ in "Live" })
        live.setEnabled(true)
        if let problem = live.status().problem { throw XCTSkip(problem) }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let pointer = CGEvent(source: nil)?.location
        let calculator = try await live.open("Calculator", tab: tab).id
        for label in ["All Clear", "7", "Multiply", "6", "Equals"] {
            let elements = try await live.read(calculator, tab: tab)
            guard let index = elements.firstIndex(where: { $0.pressable && $0.label.caseInsensitiveCompare(label) == .orderedSame }) else {
                if label == "All Clear" { continue }
                return XCTFail("no \(label): \(elements.map(\.label))")
            }
            _ = try await live.act(.press, on: index, in: calculator, tab: tab)
        }
        let result = try await live.read(calculator, tab: tab)
        XCTAssertTrue(result.contains { ($0.value + $0.label).filter(\.isNumber) == "42" }, "\(result.map(\.value))")
        let picture = try await live.look(calculator, tab: tab)
        XCTAssertGreaterThan(picture.jpeg.count, 2_000)
        let document = try await live.open("TextEdit", tab: tab)
        XCTAssertFalse(document.shared)
        let text = try await live.read(document.id, tab: tab)
        let index = try XCTUnwrap(text.firstIndex { $0.role == "AXTextArea" })
        _ = try await live.act(.setText("Background window check"), on: index, in: document.id, tab: tab)
        let typed = try await live.read(document.id, tab: tab)
        XCTAssertTrue(typed.contains { $0.value == "Background window check" })
        // Emptied again, so closing it asks nothing.
        let again = try XCTUnwrap(typed.firstIndex { $0.role == "AXTextArea" })
        _ = try await live.act(.setText(""), on: again, in: document.id, tab: tab)
        try await live.close(document.id, tab: tab)
        try await live.close(calculator, tab: tab)
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.bundleIdentifier, front)
        XCTAssertEqual(CGEvent(source: nil)?.location, pointer)
    }
}
