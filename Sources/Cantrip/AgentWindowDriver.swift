import AppKit
import ApplicationServices
import ScreenCaptureKit

/// macOS's side of background windows. It works through Accessibility, which reaches a control
/// without the pointer or the keyboard, and pictures one window at a time.
final class MacAgentWindowDriver: AgentWindowDriver, @unchecked Sendable {
    final class Handle: NSObject {
        let pid: pid_t
        let window: AXUIElement
        /// Cantrip started the app for this window, so it may quit it again.
        let launched: Bool
        var elements: [AXUIElement] = []
        private let lock = NSLock()
        private var gone = false
        private var checking = false
        private var revoked = false

        init(pid: pid_t, window: AXUIElement, launched: Bool) {
            self.pid = pid; self.window = window; self.launched = launched
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Handle else { return false }
            return pid == other.pid && CFEqual(window, other.window)
        }
        override var hash: Int { Int(pid) }

        var isRevoked: Bool { lock.withLock { revoked } }
        func revoke() { lock.withLock { revoked = true } }
        /// What the last check found. Asking the app here would let a hung one hold up the main thread.
        var isGone: Bool { lock.withLock { gone } }
        /// False while an earlier check still waits for the app.
        func beginCheck() -> Bool { lock.withLock { defer { checking = true }; return !checking } }
        func endCheck(gone found: Bool) { lock.withLock { checking = false; gone = gone || found } }
    }

    /// Accessibility calls wait on the other app, so they never run on the main thread.
    let queue = DispatchQueue(label: "cantrip.agent-windows", qos: .userInitiated)
    /// The one place that changes something in an app. Tests put their own here.
    private let apply: (AgentWindowAction, AXUIElement) -> AXError

    init(apply: @escaping (AgentWindowAction, AXUIElement) -> AXError = MacAgentWindowDriver.apply) { self.apply = apply }

    private static let maxElements = 1_500

    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    // MARK: - Availability

    func unavailable(picture: Bool) -> String? {
        if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true {
            return "The Mac is locked. Background windows work while it's unlocked."
        }
        guard AXIsProcessTrusted() else { return "Cantrip needs the Accessibility permission on the Mac for background windows." }
        if picture, !CGPreflightScreenCaptureAccess() { return "Cantrip needs the Screen Recording permission on the Mac to show background windows." }
        return nil
    }

    // MARK: - Apps

    func app(named name: String) -> AgentWindowApp? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, !wanted.contains("/") else { return nil }
        if wanted.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) { return Self.app(at: url) }
        let files = FileManager.default
        for root in ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                     NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"] {
            guard let match = (try? files.contentsOfDirectory(atPath: root))?.first(where: {
                $0.hasSuffix(".app") && ($0 as NSString).deletingPathExtension.caseInsensitiveCompare(wanted) == .orderedSame
            }) else { continue }
            return Self.app(at: URL(fileURLWithPath: root).appendingPathComponent(match))
        }
        return nil
    }

    static func app(at url: URL) -> AgentWindowApp? {
        // A link in Applications counts as what it points at.
        let url = url.resolvingSymlinksInPath()
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
        let schemes = (bundle.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]] ?? [])
            .flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() }
        return AgentWindowApp(name: url.deletingPathExtension().lastPathComponent, bundleID: id, path: url.path,
                              category: bundle.infoDictionary?["LSApplicationCategoryType"] as? String ?? "",
                              opensWebPages: schemes.contains("http") || schemes.contains("https"))
    }

    func isOpen(_ app: AgentWindowApp) -> Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty }

    // MARK: - Opening

    func open(_ app: AgentWindowApp) async throws -> AgentWindowOpened {
        let focus = FocusKeeper(app.bundleID)
        defer { focus.finish() }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).first
        let process: NSRunningApplication
        if let running {
            process = running
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.addsToRecentItems = false
            process = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: configuration)
        }
        let pid = process.processIdentifier
        let before = running == nil ? [] : try await onQueue { Self.windows(pid) }
        // An app that was closed usually brings its own window, perhaps with what the user left in it; one
        // that was open is asked for another.
        if running == nil, let window = await firstWindow(pid, besides: [], tries: 40) {
            return await opened(pid, window, launched: true, shared: false, restored: true)
        }
        if try await onQueue({ Self.pressNewWindow(pid) }), let window = await firstWindow(pid, besides: before, tries: 20) {
            return await opened(pid, window, launched: running == nil, shared: false)
        }
        guard let window = before.first else {
            throw AgentWindowError("\(app.name) didn't show a window in the background. The user may need to open it once.")
        }
        return await opened(pid, window, launched: false, shared: true)
    }

    private func opened(_ pid: pid_t, _ window: AXUIElement, launched: Bool, shared: Bool, restored: Bool = false) async -> AgentWindowOpened {
        let title = try? await onQueue { Self.text(window, kAXTitleAttribute) }
        return AgentWindowOpened(handle: Handle(pid: pid, window: window, launched: launched), title: title ?? "", shared: shared, restored: restored)
    }

    private func firstWindow(_ pid: pid_t, besides known: [AXUIElement], tries: Int) async -> AXUIElement? {
        for _ in 0..<tries {
            let found = try? await onQueue { Self.windows(pid).first { window in !known.contains { CFEqual($0, window) } } }
            if let window = found ?? nil { return window }
            try? await Task.sleep(for: .milliseconds(250)) // check:allow-timer: bounded wait for another app's window
        }
        return nil
    }

    private static func windows(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        // Electron apps describe their pages only when asked.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return (attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .filter { AXUIElementSetMessagingTimeout($0, 2); return text($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String }
    }

    /// Presses the app's own ⌘N menu item, but only when it opens a window or an empty document:
    /// in Calendar, Notes or Reminders ⌘N adds something to the user's data.
    private static func pressNewWindow(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let bar = attribute(app, kAXMenuBarAttribute), CFGetTypeID(bar as CFTypeRef) == AXUIElementGetTypeID() else { return false }
        for menu in children(bar as! AXUIElement) {
            for item in children(menu).flatMap(children) where opensWindow(text(item, kAXTitleAttribute)) {
                guard attribute(item, kAXMenuItemCmdCharAttribute) as? String == "N",
                      attribute(item, kAXMenuItemCmdModifiersAttribute) as? Int == 0 else { continue }
                return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    static func opensWindow(_ title: String) -> Bool {
        title == "New" || title.range(of: #"^New( [A-Za-z]+)* Window$"#, options: .regularExpression) != nil
    }

    // MARK: - Reading

    func read(_ handle: AnyObject) async throws -> [AgentWindowElement] {
        guard let handle = handle as? Handle else { return [] }
        return try await onQueue {
            let (found, _) = Self.walk(handle.window)
            handle.elements = found.map(\.0)
            return found.map(\.1)
        }
    }

    func survey(_ handle: AnyObject, around index: Int?) async throws -> AgentWindowSurvey {
        guard let handle = handle as? Handle else { throw AgentWindowError("No window.") }
        return try await onQueue {
            let (found, complete) = Self.walk(handle.window)
            let element = index.flatMap { handle.elements.indices.contains($0) ? handle.elements[$0] : nil }
            return AgentWindowSurvey(elements: found.map(\.1), target: element.flatMap { element in found.firstIndex { CFEqual($0.0, element) } },
                                     complete: complete)
        }
    }

    private static func walk(_ window: AXUIElement) -> (found: [(AXUIElement, AgentWindowElement)], complete: Bool) {
        var found: [(AXUIElement, AgentWindowElement)] = []
        let deadline = Date().addingTimeInterval(4)
        var visited = 0, complete = true
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard visited < Self.maxElements, depth < 60, Date() < deadline else { complete = false; return }
            visited += 1
            let item = Self.describe(element, depth: depth)
            if item.pressable || item.selectable || item.selected || item.editable || item.isSecure || !item.label.isEmpty || !item.value.isEmpty {
                found.append((element, item))
            }
            for child in Self.children(element) { walk(child, depth + 1) }
        }
        for child in Self.children(window) { walk(child, 0) }
        return (found, complete)
    }

    func current(_ handle: AnyObject, _ index: Int) async -> AgentWindowElement? {
        guard let handle = handle as? Handle else { return nil }
        return try? await onQueue {
            guard handle.elements.indices.contains(index) else { throw AgentWindowError("gone") }
            let element = handle.elements[index]
            // Still in this window, not only still in memory.
            guard let window = Self.attribute(element, kAXWindowAttribute), CFEqual(window as CFTypeRef, handle.window),
                  !Self.text(element, kAXRoleAttribute).isEmpty else { throw AgentWindowError("gone") }
            return Self.describe(element, depth: 0)
        }
    }

    private static func describe(_ element: AXUIElement, depth: Int) -> AgentWindowElement {
        var item = AgentWindowElement(role: text(element, kAXRoleAttribute))
        item.subrole = text(element, kAXSubroleAttribute)
        item.depth = depth
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute]
        item.label = names.lazy.map { text(element, $0) }.first { !$0.isEmpty } ?? ""
        item.enabled = attribute(element, kAXEnabledAttribute) as? Bool ?? true
        if !item.isSecure {
            switch attribute(element, kAXValueAttribute) {
            case let value as String: item.value = value
            case let value as NSNumber: item.value = value.stringValue
            default: break
            }
        }
        var actions: CFArray?
        AXUIElementCopyActionNames(element, &actions)
        item.pressable = (actions as? [String])?.contains(kAXPressAction) == true
        if [kAXRowRole, "AXCell", kAXGroupRole, kAXImageRole].contains(item.role) {
            item.selected = attribute(element, kAXSelectedAttribute) as? Bool ?? false
            if item.selected, item.label.isEmpty { item.label = firstText(in: element, depth: 0) ?? "" }
        }
        var settable = DarwinBoolean(false)
        if [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(item.role) {
            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
            item.editable = settable.boolValue
        } else if [kAXRowRole, "AXCell"].contains(item.role) {
            AXUIElementIsAttributeSettable(element, kAXSelectedAttribute as CFString, &settable)
            item.selectable = settable.boolValue
            // A row is named by the text in it.
            if item.label.isEmpty { item.label = firstText(in: element, depth: 0) ?? "" }
        }
        return item
    }

    private static func firstText(in element: AXUIElement, depth: Int) -> String? {
        guard depth < 5 else { return nil }
        for child in children(element).prefix(12) {
            if text(child, kAXRoleAttribute) == kAXStaticTextRole as String {
                let value = text(child, kAXValueAttribute)
                if !value.isEmpty { return value }
            }
            if let found = firstText(in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    // MARK: - Acting

    func perform(_ action: AgentWindowAction, _ handle: AnyObject, _ index: Int) async throws {
        guard let handle = handle as? Handle else { return }
        let focus = FocusKeeper(NSRunningApplication(processIdentifier: handle.pid)?.bundleIdentifier ?? "")
        defer { focus.finish() }
        let apply = apply
        let result: AXError = try await onQueue {
            // Stopped while this waited behind another window's work.
            guard !handle.isRevoked else { throw AgentWindowError("The user stopped using that window. Nothing was done.") }
            guard handle.elements.indices.contains(index) else { return .invalidUIElement }
            return apply(action, handle.elements[index])
        }
        switch result {
        case .success: return
        // The app took the action but answered late (a sheet it opened, say): never a reason to repeat it.
        case .cannotComplete: throw AgentWindowError("The app didn't confirm it in time. It may have worked: read the window before trying again.")
        default: throw AgentWindowError("The app refused that action. Nothing was confirmed; read the window again.")
        }
    }

    private static func apply(_ action: AgentWindowAction, _ element: AXUIElement) -> AXError {
        switch action {
        case .press: return AXUIElementPerformAction(element, kAXPressAction as CFString)
        case .submit: return AXUIElementPerformAction(element, kAXConfirmAction as CFString)
        case .select: return AXUIElementSetAttributeValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        case .setText(let text): return AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
        }
    }

    func revoke(_ handle: AnyObject) { (handle as? Handle)?.revoke() }

    // MARK: - Pictures

    func picture(_ handle: AnyObject) async throws -> AgentWindowPicture {
        guard let handle = handle as? Handle else { throw AgentWindowError("No window.") }
        let (title, frame) = try await onQueue { (Self.text(handle.window, kAXTitleAttribute), Self.frame(handle.window)) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let same = content.windows.filter {
            $0.owningApplication?.processID == handle.pid && $0.windowLayer == 0
                && abs($0.frame.minX - frame.minX) < 2 && abs($0.frame.minY - frame.minY) < 2
                && abs($0.frame.width - frame.width) < 2 && abs($0.frame.height - frame.height) < 2
        }
        let named = same.filter { $0.title == title }
        // Two windows of one app exactly on top of each other can't be told apart: show neither.
        guard let window = named.count == 1 ? named[0] : same.count == 1 ? same[0] : nil else {
            throw AgentWindowError("This window has no picture right now.")
        }
        let filter = ScreenCapture.neverCaptured(content.windows).contains(window) ? nil : SCContentFilter(desktopIndependentWindow: window)
        guard let filter else { throw AgentWindowError("This window has no picture right now.") }
        let configuration = SCStreamConfiguration()
        let scale = min(2, 1_400 / max(frame.width, frame.height, 1))
        configuration.width = max(1, Int(frame.width * scale))
        configuration.height = max(1, Int(frame.height * scale))
        configuration.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.65]) else {
            throw AgentWindowError("This window has no picture right now.")
        }
        return AgentWindowPicture(jpeg: jpeg, width: image.width, height: image.height)
    }

    private static func frame(_ window: AXUIElement) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        if let value = attribute(window, kAXPositionAttribute), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgPoint, &origin)
        }
        if let value = attribute(window, kAXSizeAttribute), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: origin, size: size)
    }

    // MARK: - Showing and closing

    func show(_ handle: AnyObject) async throws {
        guard let handle = handle as? Handle else { return }
        try await onQueue {
            AXUIElementSetAttributeValue(handle.window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(handle.window, kAXRaiseAction as CFString)
            guard Self.bringForward(handle.pid) else { throw AgentWindowError("The window couldn't be brought to the front.") }
        }
    }

    func close(_ handle: AnyObject) async {
        guard let handle = handle as? Handle else { return }
        try? await onQueue {
            if handle.launched, Self.windows(handle.pid).count <= 1 {
                // Asks politely: an app with unsaved work keeps its window and its question.
                NSRunningApplication(processIdentifier: handle.pid)?.terminate()
            } else if let button = Self.attribute(handle.window, kAXCloseButtonAttribute), CFGetTypeID(button as CFTypeRef) == AXUIElementGetTypeID() {
                AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
            }
        }
    }

    func isAlive(_ handle: AnyObject) -> Bool {
        guard let handle = handle as? Handle, let app = NSRunningApplication(processIdentifier: handle.pid), !app.isTerminated else { return false }
        if handle.beginCheck() {
            queue.async {
                var role: CFTypeRef?
                handle.endCheck(gone: AXUIElementCopyAttributeValue(handle.window, kAXRoleAttribute as CFString, &role) == .invalidUIElement)
            }
        }
        return !handle.isGone
    }

    @discardableResult
    fileprivate static func bringForward(_ pid: pid_t) -> Bool {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
    }

    // MARK: - Accessibility values

    private static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func text(_ element: AXUIElement, _ name: String) -> String {
        (attribute(element, name) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] { attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
}

/// Some apps pull themselves to the front when they start or react. While an agent acts, and for a
/// moment after, the app the user was in gets the front back, once.
private final class FocusKeeper {
    private let bundleID: String
    private let front: NSRunningApplication?
    private var observer: NSObjectProtocol?

    init(_ bundleID: String) {
        self.bundleID = bundleID
        let current = NSWorkspace.shared.frontmostApplication
        // The user is in that app already: nothing to give back.
        front = current?.bundleIdentifier == bundleID ? nil : current
        guard let front else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == bundleID else { return }
            MacAgentWindowDriver.bringForward(front.processIdentifier)
            self?.remove()
        }
    }

    func finish() {
        // check:allow-timer: an app can activate itself just after its window appears
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.remove() }
    }

    private func remove() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
    }
}
