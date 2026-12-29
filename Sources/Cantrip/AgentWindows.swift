import Foundation

/// Background windows: agents work in Mac apps without taking the screen, the pointer or the
/// keyboard, each in a window of its own that the user can look at, switch to or stop at any time.
/// See docs/agent-windows.md. This file holds the rules; `AgentWindowDriver` talks to macOS.
struct AgentWindowApp: Equatable {
    var name: String
    var bundleID: String
    var path: String
    var category = ""
    /// It opens web links: a browser with the user's own sign-ins.
    var opensWebPages = false
}

struct AgentWindowElement: Equatable {
    var role: String
    var subrole = ""
    var label = ""
    var value = ""
    var depth = 0
    var enabled = true
    var pressable = false
    var selectable = false
    var editable = false
    var selected = false
    var isSecure: Bool { subrole == "AXSecureTextField" }

    /// What must not have changed between reading an element and acting on it.
    var identity: String { [role, subrole, label].joined(separator: "\u{1F}") }
}

struct AgentWindowPicture: Equatable {
    var jpeg: Data
    var width: Int
    var height: Int
}

struct AgentWindowOpened {
    var handle: AnyObject
    var title: String
    /// The app had no way to open another window, so this one is the user's own.
    var shared: Bool
    /// The app brought this window itself when it started, so it may hold what the user left in it.
    var restored = false
}

/// Everything a window shows at one moment, read beside the numbers the agent holds.
struct AgentWindowSurvey {
    var elements: [AgentWindowElement]
    /// Where the element asked about is in `elements`.
    var target: Int?
    /// False when the window shows more than could be read.
    var complete = true
}

/// What a press or a submit would act on, beyond the control itself: "Delete" says nothing without it.
struct AgentWindowContext: Equatable {
    struct Field: Equatable { var label: String, value: String }
    var row: String?
    var selected: [String] = []
    var fields: [Field] = []
    var complete = true

    init(_ survey: AgentWindowSurvey, fields wantsFields: Bool) {
        complete = survey.complete
        let elements = survey.elements
        if let target = survey.target, elements.indices.contains(target) {
            var depth = elements[target].depth
            for element in elements[..<target].reversed() where element.depth < depth {
                depth = element.depth
                if ["AXRow", "AXCell"].contains(element.role), !element.label.isEmpty { row = element.label; break }
            }
        }
        var inside: Int?
        for (index, element) in elements.enumerated() where !element.isSecure {
            if let depth = inside, element.depth <= depth { inside = nil }
            // A selected row and the selected cell in it are one thing to the user.
            if element.selected, inside == nil {
                selected.append(element.label.isEmpty ? "an item without a name" : element.label)
                inside = element.depth
            }
            if wantsFields, index != survey.target, element.editable, !element.value.isEmpty {
                fields.append(Field(label: element.label, value: element.value))
            }
        }
    }

    var lines: [String] {
        func some(_ list: [String], _ limit: Int) -> [String] {
            list.count > limit ? Array(list.prefix(limit)) + ["and \(list.count - limit) more"] : list
        }
        var lines: [String] = []
        if let row { lines.append("In the row: \(AgentWindowContext.clip(row, 200))") }
        if !selected.isEmpty { lines.append("Selected: \(some(selected.map { AgentWindowContext.clip($0, 120) }, 8).joined(separator: ", "))") }
        lines += some(fields.map { "\($0.label.isEmpty ? "Text" : AgentWindowContext.clip($0.label, 60)): \(AgentWindowContext.clip($0.value, 300))" }, 10)
        if !complete { lines.append("This window shows more than Cantrip could read, so something selected or filled in may be missing here.") }
        return lines
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? "\(text.prefix(limit))… (\(text.count) characters)" : text
    }
}

/// What one action does to an element the driver read earlier.
enum AgentWindowAction: Equatable {
    case press, select, submit
    case setText(String)
}

struct AgentWindowError: Error, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
}

/// macOS, or a stand-in in tests. Elements are named by their place in the last `read`.
protocol AgentWindowDriver: AnyObject {
    /// Why nothing can be controlled right now (a permission, a locked screen), or nil.
    func unavailable(picture: Bool) -> String?
    func app(named name: String) -> AgentWindowApp?
    func isOpen(_ app: AgentWindowApp) -> Bool
    func open(_ app: AgentWindowApp) async throws -> AgentWindowOpened
    func read(_ handle: AnyObject) async throws -> [AgentWindowElement]
    /// Reads the window again and leaves the numbers of the last `read` as they are.
    func survey(_ handle: AnyObject, around index: Int?) async throws -> AgentWindowSurvey
    /// The element as it is now, or nil once it is gone.
    func current(_ handle: AnyObject, _ index: Int) async -> AgentWindowElement?
    func perform(_ action: AgentWindowAction, _ handle: AnyObject, _ index: Int) async throws
    func picture(_ handle: AnyObject) async throws -> AgentWindowPicture
    func show(_ handle: AnyObject) async throws
    func close(_ handle: AnyObject) async
    func isAlive(_ handle: AnyObject) -> Bool
    /// From now on no action reaches this window, also one that already waits for its turn.
    func revoke(_ handle: AnyObject)
}

enum AgentWindowRules {
    /// Apps an agent never controls: they hold credentials, run commands, change the Mac or approve
    /// what agents ask for.
    static let blockedApps: Set<String> = [
        "com.apple.systempreferences", "com.apple.passwords", "com.apple.keychainaccess", "com.apple.securityagent",
        "com.apple.localauthentication.ui", "com.apple.finder", "com.apple.scripteditor2", "com.apple.automator", "com.apple.shortcuts",
        "com.apple.terminal", "com.apple.dt.xcode", "com.apple.activitymonitor", "com.apple.diskutility", "com.apple.screensharing", "com.apple.screencontinuity",
        "com.apple.migrateassistant", "com.apple.installer", "com.apple.wallet", "com.apple.console",
        "com.googlecode.iterm2", "dev.warp.warp-stable", "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "co.zeit.hyper", "com.microsoft.vscode", "com.todesktop.230313mzl4w4u92", "dev.zed.zed", "com.sublimetext.4",
        "com.raycast.macos", "com.runningwithcrayons.alfred", "com.bitwarden.desktop", "com.1password.1password", "com.agilebits.onepassword7",
        "com.lastpass.lastpassmacdesktop", "com.dashlane.dashlanephonefinal", "org.keepassxc.keepassxc", "com.stairways.keyboardmaestro.editor", "com.wireguard.macos",
    ]
    private static let blockedCategories: Set<String> = ["public.app-category.developer-tools"]
    private static let roots = ["/Applications/", "/System/Applications/", "/System/Library/CoreServices/Applications/"]

    static func refusal(_ app: AgentWindowApp, own: String?, home: String = NSHomeDirectory()) -> String? {
        let id = app.bundleID.lowercased()
        guard !id.isEmpty, (roots + [home + "/Applications/"]).contains(where: app.path.hasPrefix) else {
            return "Only apps in the Applications folders can be used in the background."
        }
        if id == own?.lowercased() || id.contains("cantrip") { return "Agents can't control Cantrip itself." }
        if app.opensWebPages {
            return "\(app.name) is a web browser with the user's own sign-ins. Use the agent browser (agent_chrome) for web pages."
        }
        if blockedApps.contains(id) || blockedCategories.contains(app.category) {
            return "\(app.name) can run commands, hold credentials or change this Mac, so agents can't control it."
        }
        return nil
    }

    /// Buttons that only move around. Everything else asks, also a button nobody has thought of. A plain
    /// "Forward" isn't here: in a mail app it starts a message.
    private static let navigation: Set<String> = [
        "back", "go back", "go forward", "search", "today", "day", "week", "month", "year",
        "show sidebar", "hide sidebar", "toggle sidebar", "zoom in", "zoom out",
    ]

    enum Verdict: Equatable { case allow, ask, refuse(String) }

    /// `written`: text the agent itself put in this window; `shared`: the window is the user's own.
    static func judge(_ action: AgentWindowAction, _ element: AgentWindowElement, app: AgentWindowApp,
                      shared: Bool, written: Set<String>) -> Verdict {
        guard element.enabled else { return .refuse("That control is switched off right now.") }
        if element.isSecure { return .refuse("That is a password field. Ask the user to fill it in.") }
        switch action {
        case .select:
            return element.selectable ? .allow : .refuse("That item can't be selected.")
        case .setText(let text):
            guard element.editable else { return .refuse("Text can't be set there.") }
            guard text.utf8.count <= 20_000, !text.contains("\0") else { return .refuse("Set at most 20,000 bytes of text.") }
            return !shared && (element.value.isEmpty || written.contains(element.value)) ? .allow : .ask
        case .submit:
            return element.editable ? .ask : .refuse("Only a text field can be submitted.")
        case .press:
            guard element.pressable else { return .refuse("That can't be pressed. Use select for rows.") }
            if element.role == "AXPopUpButton" || element.role == "AXMenuButton" {
                return .refuse("That opens a menu over the user's screen, so it isn't available in the background.")
            }
            guard !element.label.isEmpty else { return .refuse("That button has no name, so the user couldn't tell what they'd approve.") }
            if app.bundleID == "com.apple.calculator" || element.role == "AXDisclosureTriangle" || element.subrole == "AXTabButton" { return .allow }
            return element.role == "AXButton" && navigation.contains(element.label.lowercased()) ? .allow : .ask
        }
    }
}

/// One background window and the tab that has it.
struct AgentWindowSnapshot: Codable, Equatable, Identifiable {
    let id: UUID
    let app: String
    let title: String
    let tabID: UUID
    let tab: String
    /// What the agent did last, in plain words.
    let activity: String
    let waiting: Bool
    let shared: Bool
    let openedAt: Double
    let lastUsedAt: Double
}

struct AgentWindowsStatus: Codable, Equatable {
    let enabled: Bool
    /// Why agents can't use windows although the setting is on.
    let problem: String?
    let windows: [AgentWindowSnapshot]
}

@MainActor
final class AgentWindows: ObservableObject {
    static let shared: AgentWindows = {
        let windows = AgentWindows()
        windows.settingChanged = AgentWindowsMCP.settingChanged
        return windows
    }()
    nonisolated static let settingKey = "agentWindowsEnabled"
    /// Off by default. Read from defaults so the relay's queue can check it.
    nonisolated static var isEnabled: Bool { CantripPaths.defaults.bool(forKey: settingKey) }

    nonisolated static let askSource = "Background windows"
    static let maxWindows = 6
    static let idleLimit: TimeInterval = 30 * 60

    typealias Approve = @MainActor (_ tab: UUID, _ title: String, _ detail: String) async -> Bool

    private final class Lease {
        let id = UUID()
        let app: AgentWindowApp
        let tab: UUID
        let handle: AnyObject
        let shared: Bool
        let restored: Bool
        let openedAt: Date
        var title: String
        var lastUsedAt: Date
        var activity = "Opened"
        var waiting = false
        var busy = false
        /// The user brought it to the front: it's theirs too now, so it is never closed for them.
        var shown = false
        var elements: [AgentWindowElement] = []
        var written: Set<String> = []

        init(app: AgentWindowApp, tab: UUID, opened: AgentWindowOpened, at date: Date) {
            self.app = app; self.tab = tab; handle = opened.handle; shared = opened.shared; restored = opened.restored; title = opened.title
            openedAt = date; lastUsedAt = date
        }
    }

    @Published private(set) var windows: [AgentWindowSnapshot] = []
    @Published private(set) var enabled: Bool
    private var leases: [Lease] = []
    private var opening = 0
    private var watching: Task<Void, Never>?
    /// Moves on every Stop, so an open or an action that was waiting for an answer never goes ahead.
    private var generation = 0
    private let defaults: UserDefaults
    private let driver: AgentWindowDriver
    private let now: () -> Date
    var approve: Approve
    var tabName: @MainActor (UUID) -> String?
    /// Backends read their tool servers from configs that must follow the switch.
    var settingChanged: () -> Void = {}

    init(defaults: UserDefaults = CantripPaths.defaults, driver: AgentWindowDriver = MacAgentWindowDriver(),
         now: @escaping () -> Date = Date.init,
         approve: @escaping Approve = AgentWindows.askInTab,
         tabName: @escaping @MainActor (UUID) -> String? = { CodeModeHost.manager?.managedSession(id: $0)?.title }) {
        self.defaults = defaults; self.driver = driver; self.now = now; self.approve = approve; self.tabName = tabName
        enabled = defaults.bool(forKey: Self.settingKey)
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        defaults.set(on, forKey: Self.settingKey)
        if !on { stopAll() }
        settingChanged()
        Log.write("agent-windows: turned \(on ? "on" : "off")")
    }

    func status() -> AgentWindowsStatus {
        prune()
        return AgentWindowsStatus(enabled: enabled, problem: enabled ? driver.unavailable(picture: true) : nil, windows: windows)
    }

    nonisolated static func countLabel(_ count: Int) -> String { count == 1 ? "1 Background Window" : "\(count) Background Windows" }

    /// How many windows are in use, for the tab list: 0 while the setting is off.
    var count: Int { enabled ? windows.count : 0 }

    // MARK: - The user's side

    /// Takes the window from the agent at once. The window itself stays open.
    func stop(_ id: UUID) throws {
        guard leases.contains(where: { $0.id == id }) else { throw AgentWindowError("That window is no longer in use.") }
        generation += 1
        drop { $0.id == id }
        Log.write("agent-windows: stopped by the user")
    }

    func stopAll() {
        generation += 1
        drop { _ in true }
    }

    func show(_ id: UUID) async throws {
        let lease = try find(id)
        lease.shown = true
        try await driver.show(lease.handle)
    }

    func picture(_ id: UUID) async throws -> AgentWindowPicture {
        let lease = try find(id)
        if let problem = driver.unavailable(picture: true) { throw AgentWindowError(problem) }
        let picture = try await driver.picture(lease.handle)
        // Stopped or switched off while the picture was taken.
        _ = try find(id)
        return picture
    }

    // MARK: - The agent's side

    func list(tab: UUID) -> [AgentWindowSnapshot] {
        prune()
        return windows.filter { $0.tabID == tab }
    }

    func open(_ name: String, tab: UUID) async throws -> AgentWindowSnapshot {
        try ready(picture: false)
        guard let app = driver.app(named: name) else { throw AgentWindowError("No app called \(name) is installed.") }
        if let refusal = AgentWindowRules.refusal(app, own: Bundle.main.bundleIdentifier) { throw AgentWindowError(refusal) }
        guard leases.count + opening < Self.maxWindows else {
            throw AgentWindowError("\(Self.maxWindows) background windows are open, the limit. Close one first.")
        }
        opening += 1
        defer { opening -= 1 }
        let started = generation
        let already = driver.isOpen(app) ? " It's already open: the agent gets a new window, or the one you have if \(app.name) keeps to one." : ""
        guard await approve(tab, "Use \(app.name) in the background?",
                            "The agent reads what this window shows, and that goes to its AI model. It works behind your own windows; "
                            + "buttons that do more than move around still ask you each time.\(already)") else {
            throw AgentWindowError("The user didn't approve using \(app.name). Don't try again unless they ask.")
        }
        guard started == generation else { throw AgentWindowError("The user stopped background windows.") }
        try ready(picture: false)
        let opened = try await driver.open(app)
        guard started == generation, enabled else {
            throw AgentWindowError("The user stopped background windows.")
        }
        guard !leases.contains(where: { $0.handle === opened.handle || $0.handle.isEqual(opened.handle) }) else {
            throw AgentWindowError("\(app.name) has one window and another agent is using it. Try again when it's free.")
        }
        let lease = Lease(app: app, tab: tab, opened: opened, at: now())
        leases.append(lease)
        publish()
        watch()
        log("opened", lease)
        return snapshot(lease)
    }

    func read(_ id: UUID, tab: UUID) async throws -> [AgentWindowElement] {
        let lease = try claim(id, tab: tab)
        defer { release(lease) }
        lease.elements = try await driver.read(lease.handle)
        _ = try find(id)
        note(lease, "Reading the window")
        return lease.elements
    }

    /// The window's picture for the agent's model. Never one with a password field in it.
    func look(_ id: UUID, tab: UUID) async throws -> AgentWindowPicture {
        try ready(picture: true)
        let lease = try claim(id, tab: tab)
        defer { release(lease) }
        // A survey, not a read: the numbers the agent holds must keep meaning what it was shown.
        guard try await !driver.survey(lease.handle, around: nil).elements.contains(where: \.isSecure) else {
            throw AgentWindowError("This window has a password field, so its picture isn't shared.")
        }
        let picture = try await driver.picture(lease.handle)
        _ = try find(id)
        note(lease, "Looking at the window")
        return picture
    }

    func act(_ action: AgentWindowAction, on index: Int, in id: UUID, tab: UUID) async throws -> String {
        let lease = try claim(id, tab: tab)
        defer { release(lease) }
        guard lease.elements.indices.contains(index) else { throw AgentWindowError("Read the window first, then use a number from it.") }
        let target = lease.elements[index]
        let stale = AgentWindowError("The window changed since it was read. Read it again; nothing was done.")
        guard let before = await driver.current(lease.handle, index), before.identity == target.identity else { throw stale }
        var context: AgentWindowContext?
        switch AgentWindowRules.judge(action, before, app: lease.app, shared: lease.shared || lease.restored || lease.shown, written: lease.written) {
        case .refuse(let reason): throw AgentWindowError(reason)
        case .allow: break
        case .ask:
            let seen = try await self.context(action, lease, index)
            context = seen
            lease.waiting = true
            publish()
            let answer = await approve(tab, Self.title(action, before, lease), Self.detail(action, before, lease, seen))
            lease.waiting = false
            publish()
            guard answer else { throw AgentWindowError("The user didn't approve that. Nothing was done.") }
        }
        // The user may have stopped it, or the window moved on, while the question was open.
        _ = try find(id)
        if let context, try await self.context(action, lease, index) != context { throw stale }
        try ready(picture: false)
        guard let current = await driver.current(lease.handle, index), current.identity == before.identity,
              current.value == before.value, current.enabled else { throw stale }
        _ = try find(id)
        try await driver.perform(action, lease.handle, index)
        let done: String
        switch action {
        case .press: done = "Pressed \(Self.name(before))"
        case .select: done = "Selected \(Self.name(before))"
        case .submit: done = "Submitted \(Self.name(before))"
        case .setText(let text):
            lease.written.insert(text)
            done = "Typed in \(Self.name(before))"
        }
        // Element numbers belong to one read: the action may have changed what they mean.
        lease.elements = []
        note(lease, done)
        log(before.role, lease)
        return done + ". Read the window again to see what changed."
    }

    private func context(_ action: AgentWindowAction, _ lease: Lease, _ index: Int) async throws -> AgentWindowContext {
        // New text replaces one field, which the card shows whole; the others don't matter to it.
        var fields = true
        if case .setText = action { fields = false }
        return AgentWindowContext(try await driver.survey(lease.handle, around: index), fields: fields)
    }

    func close(_ id: UUID, tab: UUID) async throws {
        let lease = try claim(id, tab: tab)
        drop { $0.id == id }
        if !lease.shared, !lease.shown { await driver.close(lease.handle) }
        log("closed", lease)
    }

    // MARK: - Leases

    private func ready(picture: Bool) throws {
        guard enabled else { throw AgentWindowError("Background windows are off in Cantrip's settings.") }
        if let problem = driver.unavailable(picture: picture) { throw AgentWindowError(problem) }
    }

    private func find(_ id: UUID) throws -> Lease {
        prune()
        guard enabled, let lease = leases.first(where: { $0.id == id }) else {
            throw AgentWindowError("That window is no longer in use: it was closed or the user stopped it.")
        }
        return lease
    }

    private func claim(_ id: UUID, tab: UUID) throws -> Lease {
        try ready(picture: false)
        let lease = try find(id)
        guard lease.tab == tab else { throw AgentWindowError("That window belongs to another tab.") }
        guard !lease.busy else { throw AgentWindowError("The last action in this window hasn't finished.") }
        lease.busy = true
        return lease
    }

    private func release(_ lease: Lease) {
        lease.busy = false
        lease.lastUsedAt = now()
    }

    private func prune() {
        let limit = now().addingTimeInterval(-Self.idleLimit)
        drop { !self.driver.isAlive($0.handle) || (!$0.busy && $0.lastUsedAt < limit) }
    }

    /// While there are windows, notices the ones the user closed and the unused ones: no client may be looking.
    private func watch() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10)) // check:allow-timer: only while an agent has a window
                guard let self else { return }
                self.prune()
                if self.leases.isEmpty { self.watching = nil; return }
            }
        }
    }

    private func drop(_ gone: (Lease) -> Bool) {
        let ended = leases.filter(gone)
        guard !ended.isEmpty else { return }
        for lease in ended { driver.revoke(lease.handle) }
        leases.removeAll { lease in ended.contains { $0 === lease } }
        publish()
    }

    private func note(_ lease: Lease, _ activity: String) {
        lease.activity = String(activity.prefix(120))
        lease.lastUsedAt = now()
        publish()
    }

    private func publish() {
        let next = leases.map(snapshot)
        if next != windows { windows = next }
    }

    private func snapshot(_ lease: Lease) -> AgentWindowSnapshot {
        AgentWindowSnapshot(id: lease.id, app: lease.app.name, title: lease.title, tabID: lease.tab,
                            tab: tabName(lease.tab) ?? "Closed tab", activity: lease.waiting ? "Waiting for your answer" : lease.activity,
                            waiting: lease.waiting, shared: lease.shared, openedAt: lease.openedAt.timeIntervalSince1970,
                            lastUsedAt: lease.lastUsedAt.timeIntervalSince1970)
    }

    /// Which app and kind of control, never what a window shows.
    private func log(_ what: String, _ lease: Lease) {
        Log.write("agent-windows: \(what) in \(lease.app.bundleID) for tab \(lease.tab.uuidString.prefix(8))")
    }

    // MARK: - Asking

    private static func name(_ element: AgentWindowElement) -> String {
        element.label.isEmpty ? "a text field" : "“\(element.label.prefix(80))”"
    }

    private static func title(_ action: AgentWindowAction, _ element: AgentWindowElement, _ lease: Lease) -> String {
        switch action {
        case .press: return "Press \(name(element)) in \(lease.app.name)?"
        case .select: return "Select \(name(element)) in \(lease.app.name)?"
        case .submit: return "Submit \(name(element)) in \(lease.app.name)?"
        case .setText: return "Change the text in \(name(element)) in \(lease.app.name)?"
        }
    }

    private static func detail(_ action: AgentWindowAction, _ element: AgentWindowElement, _ lease: Lease,
                               _ context: AgentWindowContext) -> String {
        var lines = ["Window: \(lease.title.isEmpty ? lease.app.name : lease.title)"]
        if case .setText(let text) = action {
            if !element.value.isEmpty { lines.append("Now: \(AgentWindowContext.clip(element.value, 600))") }
            lines.append("New: \(AgentWindowContext.clip(text, 1_200))")
        } else if !element.value.isEmpty {
            lines.append("Text: \(AgentWindowContext.clip(element.value, 1_200))")
        }
        lines += context.lines
        lines.append("This is asked once for this action.")
        return lines.joined(separator: "\n")
    }

    /// A card in the agent's own tab, on every paired device. No setting answers it for the user.
    static func askInTab(_ tab: UUID, _ title: String, _ detail: String) async -> Bool {
        guard let session = CodeModeHost.manager?.managedSession(id: tab), session.isStreaming else { return false }
        return await withCheckedContinuation { continuation in
            session.receiveInput(BackendInputRequest(kind: .approval, source: askSource, title: title, detail: detail,
                                                     lifetime: 90) { answer in
                continuation.resume(returning: answer.decision == .approve)
            })
        }
    }
}

extension InputRequestSnapshot {
    /// What Cantrip's log keeps. A background window's title holds the name of a control, which can be
    /// anything the window shows.
    var logTitle: String { source == AgentWindows.askSource ? "an action" : String(title.prefix(120)) }
}
