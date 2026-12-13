import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// The AppKit stand-ins that let the shared iOS sources run on macOS.
@MainActor
final class PlatformCompatTests: XCTestCase {
    private func solidImage(width: Int, height: Int, color: NSColor = .systemTeal) throws -> NSImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSImage(cgImage: try XCTUnwrap(context.makeImage()))
    }

    func testImageKeepsPixelSizeAndEncodes() throws {
        let image = try solidImage(width: 40, height: 20)
        XCTAssertEqual(image.size, CGSize(width: 40, height: 20))
        XCTAssertEqual(image.cgImage?.width, 40)
        let jpeg = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        let png = try XCTUnwrap(image.pngData())
        XCTAssertEqual(NSImage(data: jpeg)?.size, CGSize(width: 40, height: 20))
        XCTAssertEqual(NSImage(data: png)?.size, CGSize(width: 40, height: 20))
    }

    /// The shared decoder (used for every chat image) returns a correctly sized Mac image.
    func testSharedDecoderProducesMacImages() throws {
        let png = try XCTUnwrap(try solidImage(width: 300, height: 150).pngData())
        let decoded = try ChatImageDecoder.decode(png, maximumDimension: 100)
        XCTAssertEqual(decoded.size, CGSize(width: 100, height: 50))
    }

    func testTraitsFollowAppearance() {
        let dark = UITraitCollection(appearance: NSAppearance(named: .darkAqua)!, increaseContrast: false)
        XCTAssertEqual(dark.userInterfaceStyle, .dark)
        XCTAssertEqual(dark.accessibilityContrast, .normal)
        XCTAssertEqual(UITraitCollection(appearance: NSAppearance(named: .aqua)!).userInterfaceStyle, .light)
        // System Settings > Accessibility > Increase contrast maps to UIKit's high contrast.
        let increased = UITraitCollection(appearance: NSAppearance(named: .aqua)!, increaseContrast: true)
        XCTAssertEqual(increased.userInterfaceStyle, .light)
        XCTAssertEqual(increased.accessibilityContrast, .high)
    }

    /// Shared dynamic colors (e.g. Home's AA-safe orange) resolve per appearance.
    func testDynamicColorsResolvePerAppearance() throws {
        let color = NSColor { $0.userInterfaceStyle == .dark ? .white : .black }
        func resolved(_ name: NSAppearance.Name) throws -> CGFloat {
            var white: CGFloat = -1
            try XCTUnwrap(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                white = color.usingColorSpace(.deviceGray)?.whiteComponent ?? -1
            }
            return white
        }
        XCTAssertEqual(try resolved(.darkAqua), 1, accuracy: 0.01)
        XCTAssertEqual(try resolved(.aqua), 0, accuracy: 0.01)
    }

    func testLiveActivitiesAreInertOnMac() async {
        XCTAssertTrue(Activity<CantripTabsAttributes>.activities.isEmpty)
        XCTAssertFalse(ActivityAuthorizationInfo().areActivitiesEnabled)
        var updates = 0
        for await _ in Activity<CantripTabsAttributes>.activityUpdates { updates += 1 }
        XCTAssertEqual(updates, 0)
    }

    func testDeviceReportsMac() {
        XCTAssertEqual(UIDevice.current.userInterfaceIdiom, .mac)
    }
}

/// The magnifiable image stage and window sizing behind the shared image viewer.
@MainActor
final class MacImageViewerTests: XCTestCase {
    private func image(_ width: CGFloat, _ height: CGFloat) -> NSImage {
        NSImage(size: CGSize(width: width, height: height))
    }

    func testStageFitsLargeImagesAndNeverUpscalesSmallOnes() {
        let stage = CantripImageStage()
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        stage.setImage(image(1600, 600))
        stage.layoutSubtreeIfNeeded()
        XCTAssertEqual(stage.magnification, 0.25, accuracy: 0.001)
        XCTAssertEqual(stage.minMagnification, 0.25, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(stage.maxMagnification, 1)

        stage.setImage(image(100, 50))
        stage.layoutSubtreeIfNeeded()
        XCTAssertEqual(stage.magnification, 1, accuracy: 0.001)
    }

    func testStageRefitsWhenTheWindowResizes() {
        let stage = CantripImageStage()
        stage.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        stage.setImage(image(1600, 1200))
        stage.layoutSubtreeIfNeeded()
        XCTAssertEqual(stage.magnification, 0.25, accuracy: 0.001)
        stage.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        stage.layoutSubtreeIfNeeded()
        XCTAssertEqual(stage.magnification, 0.5, accuracy: 0.001)
    }

    func testViewerWindowKeepsTheImageAspectWithinTheScreen() {
        let screen = CGSize(width: 1512, height: 945)
        let portrait = CantripImageViewerPresenter.initialFrame(for: image(600, 900), screen: screen)
        XCTAssertEqual(portrait.height, 756)
        XCTAssertEqual(portrait.height / portrait.width, 1.5, accuracy: 0.05)
        // Very tall images fit the height; the window keeps its minimum width.
        let tall = CantripImageViewerPresenter.initialFrame(for: image(200, 600), screen: screen)
        XCTAssertEqual(tall.size, CGSize(width: 480, height: 756))
        let wide = CantripImageViewerPresenter.initialFrame(for: image(1000, 500), screen: screen)
        XCTAssertLessThanOrEqual(wide.width, 1100)
        XCTAssertEqual(wide.width / wide.height, 2, accuracy: 0.05)
        let unknown = CantripImageViewerPresenter.initialFrame(for: nil, screen: screen)
        XCTAssertEqual(unknown.size, CGSize(width: 960, height: 720))
    }

    func testChatImageClipboardCopiesImageOnMac() throws {
        var captured: NSImage?
        ChatImageClipboard.writer = { captured = $0 }
        defer { ChatImageClipboard.writer = nil }
        let sample = NSImage(size: CGSize(width: 64, height: 32), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        ChatImageClipboard.copy(sample)
        XCTAssertEqual(captured?.size, CGSize(width: 64, height: 32))
    }
}

@MainActor
final class MacHomeNavigationTests: XCTestCase {
    func testOpenChatSwitchesSectionPrefillsAndFocuses() {
        let navigation = MacHomeNavigation()
        navigation.section = .tasks
        navigation.openChat(prefill: "Create a task to ")
        XCTAssertEqual(navigation.section, .chat)
        XCTAssertEqual(navigation.composerPrefill, "Create a task to ")
        XCTAssertEqual(navigation.composerFocusRequest, 1)
        navigation.openChat()
        XCTAssertEqual(navigation.composerPrefill, "Create a task to ", "No prefill keeps a pending one")
        XCTAssertEqual(navigation.composerFocusRequest, 2)
    }

    /// Like iOS, a waiting background run opens Home's Background list focused on that run.
    func testOpenRunFocusesBackgroundList() {
        let navigation = MacHomeNavigation()
        let memory = ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        let servers = ServerProfiles(kind: .cantrip, defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                     credentials: memory)
        let remote = CantripRemoteModel(servers: servers)
        navigation.openRun("run-1", remote: remote)
        XCTAssertEqual(remote.homeBackgroundFocus, "run-1")
        XCTAssertTrue(navigation.showingBackground)
        navigation.sheet = .memory
        navigation.closeAll()
        XCTAssertNil(navigation.sheet)
        XCTAssertFalse(navigation.showingBackground)
    }

    /// Background's Full Log opens Home's background log once the Mac has named it; until then
    /// the list stays open.
    func testFullLogWaitsForTheLogSession() throws {
        let memory = ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let remote = CantripRemoteModel(servers: ServerProfiles(kind: .cantrip, defaults: defaults, credentials: memory))
        let env = HermesEnv(servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: memory),
                            defaults: defaults)
        let navigation = MacHomeNavigation()
        navigation.attach(env: env, remote: remote)
        navigation.showBackground()
        XCTAssertNil(remote.homeBackground?.sessionID)
        navigation.openBackgroundLog()
        XCTAssertTrue(navigation.showingBackground, "no log session yet: nothing to open")
        XCTAssertEqual(env.executionLane, .home)
    }

    /// Project tabs open in Home's detail pane (sidebar rows, handoff cards, Background) and
    /// any Home section, ⌘1-3 or Background brings Home back.
    func testTabsOpenInPlaceAndHomeSectionsReturn() throws {
        let memory = ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let remote = CantripRemoteModel(servers: ServerProfiles(kind: .cantrip, defaults: defaults, credentials: memory))
        let env = HermesEnv(servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: memory),
                            defaults: defaults)
        let navigation = MacHomeNavigation()
        navigation.attach(env: env, remote: remote)
        XCTAssertEqual(env.executionLane, .home)
        XCTAssertFalse(navigation.isTabOpen)

        navigation.sheet = .memory
        navigation.openTab("50000000-0000-0000-0000-000000000001")
        XCTAssertEqual(env.executionLane, .cantrip, "The tab opens in the window, not the browser")
        XCTAssertTrue(navigation.isTabOpen)
        XCTAssertNil(navigation.sheet, "Opening a tab closes sheets such as Background")
        XCTAssertEqual(defaults.string(forKey: "hermes.executionLane"), "home",
                       "A relaunch still opens Home")

        navigation.showHome(.tasks)
        XCTAssertEqual(env.executionLane, .home)
        XCTAssertEqual(navigation.section, .tasks)

        navigation.openTab("50000000-0000-0000-0000-000000000002")
        navigation.showBackground()
        XCTAssertEqual(env.executionLane, .home, "Background runs load from Home")
        XCTAssertTrue(navigation.showingBackground)

        navigation.openTab("50000000-0000-0000-0000-000000000002")
        navigation.openChat(prefill: "Hi")
        XCTAssertEqual(env.executionLane, .home)
        XCTAssertEqual(navigation.section, .chat)

        // Inspector toggle and Terminal integration
        navigation.showingInspector = false
        navigation.toggleInspector()
        XCTAssertTrue(navigation.showingInspector)
        navigation.toggleTerminalInspector()
        XCTAssertTrue(navigation.showingInspector)
        XCTAssertEqual(navigation.inspectorSegment, .terminal)
        navigation.toggleTerminalInspector()
        XCTAssertFalse(navigation.showingInspector)
    }
}

@MainActor
final class MacHomeWindowSmokeTests: XCTestCase {
    /// The whole Home window (sidebar, chat, composer, toolbar) lays out for an unpaired Mac.
    func testHomeWindowRendersUnpaired() throws {
        let memory = ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let remote = CantripRemoteModel(servers: ServerProfiles(kind: .cantrip, defaults: defaults, credentials: memory))
        let env = HermesEnv(servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: memory),
                            defaults: defaults)
        let navigation = MacHomeNavigation()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 760),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let localStore = DirectLocalStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("direct-local-\(UUID().uuidString)"),
            defaults: defaults)
        window.contentView = NSHostingView(rootView: MacHomeWindow(
            env: env, remote: remote, voice: VoiceController(), navigation: navigation,
            directLocal: DirectLocalChat(store: localStore)
        ))
        window.layoutIfNeeded()
        XCTAssertEqual(env.executionLane, .home)
        XCTAssertFalse(remote.isConfigured)
        for section in CantripHomeSection.allCases {
            navigation.section = section
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            window.layoutIfNeeded()
        }
        // Direct local mode renders without a paired host.
        navigation.showDirectLocal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.layoutIfNeeded()
        XCTAssertTrue(navigation.showingDirectLocal)
        navigation.showHome(.chat)
        XCTAssertFalse(navigation.showingDirectLocal, "Home sections leave direct local mode")
        let content = try XCTUnwrap(window.contentView)
        XCTAssertGreaterThan(content.fittingSize.width, 0)
        window.close()
    }

    func testShowHomeRecoversCantripHomeEvenWhenExecutionLaneIsAlreadyHomeAndFamiliarWasSelected() async {
        let env = HermesEnv()
        env.select(.home)
        let defaults = UserDefaults(suiteName: "MacHomeFamiliarRecoveryTests.\(UUID().uuidString)")!
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults,
                                      credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in }))
        let remote = CantripRemoteModel(servers: profiles)
        let vm = ChatViewModel(env: env, remote: remote, voice: VoiceController())
        let navigation = MacHomeNavigation()
        navigation.attach(env: env, remote: remote)
        navigation.chat = vm

        // Simulate a stale Familiar selection while env.executionLane is still `.home`.
        await remote.selectFamiliar()
        XCTAssertTrue(remote.isFamiliarSelected)
        XCTAssertFalse(remote.isHomeSelected)
        XCTAssertEqual(env.executionLane, .home)

        // Switching to Home chat must always clear Familiar and re-select Cantrip Home.
        navigation.showHome(.chat)
        XCTAssertFalse(navigation.showingFamiliar)
        XCTAssertFalse(remote.isFamiliarSelected, "showHome must clear stale Familiar selection even when executionLane is already .home")
        XCTAssertTrue(remote.isHomeSelected, "showHome must restore Cantrip Home selection")
    }
}

/// A stray key never picks a tab: switching or typing in the sidebar puts it in the composer,
/// while the arrow keys still walk the list.
@MainActor
final class MacComposerFocusTests: XCTestCase {
    private func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false,
                         keyCode: code)
    }

    func testOnlyPlainListKeysKeepTheListFocused() {
        XCTAssertTrue(MacHomeNavigation.isListNavigation(key(125)), "down arrow")
        XCTAssertTrue(MacHomeNavigation.isListNavigation(key(126, [.numericPad, .function])), "up arrow")
        XCTAssertTrue(MacHomeNavigation.isListNavigation(key(119)), "End")
        XCTAssertFalse(MacHomeNavigation.isListNavigation(key(125, .command)))
        XCTAssertFalse(MacHomeNavigation.isListNavigation(key(8)), "a letter")
        XCTAssertFalse(MacHomeNavigation.isListNavigation(nil), "a programmatic switch")
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        XCTAssertFalse(MacHomeNavigation.isListNavigation(click))
    }

    func testSidebarHandsOnlyPrintableKeysToTheComposer() {
        XCTAssertEqual(MacHomeSidebar.composerText("c", modifiers: []), "c")
        XCTAssertEqual(MacHomeSidebar.composerText("C", modifiers: .shift), "C")
        XCTAssertEqual(MacHomeSidebar.composerText(" ", modifiers: []), " ")
        XCTAssertNil(MacHomeSidebar.composerText("c", modifiers: .command), "shortcuts keep working")
        XCTAssertNil(MacHomeSidebar.composerText("c", modifiers: .control))
        XCTAssertNil(MacHomeSidebar.composerText("\r", modifiers: []))
        XCTAssertNil(MacHomeSidebar.composerText("\u{1B}", modifiers: []))
        XCTAssertNil(MacHomeSidebar.composerText("\u{F700}", modifiers: []), "arrow keys move the list")
        XCTAssertNil(MacHomeSidebar.composerText("", modifiers: []))
    }

    func testListTypingGoesToTheComposerOnlyWhereThereIsOne() {
        let navigation = MacHomeNavigation()
        navigation.section = .tasks
        navigation.typeIntoComposer("x")
        XCTAssertNil(navigation.composerTyping, "Tasks has no composer")
        XCTAssertEqual(navigation.composerFocusRequest, 0)

        navigation.section = .chat
        navigation.typeIntoComposer("h")
        navigation.typeIntoComposer("i")
        XCTAssertEqual(navigation.composerTyping, "hi")
        XCTAssertEqual(navigation.composerFocusRequest, 2)
    }

    func testOpeningTheTerminalHandsItTheCursor() {
        let key = "cantrip.terminal.open"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let navigation = MacHomeNavigation()
        navigation.showingTerminal = false
        navigation.terminalWantsFocus = false
        navigation.showingTerminal = true
        XCTAssertTrue(navigation.terminalWantsFocus)
        navigation.terminalWantsFocus = false
        navigation.showingTerminal = true
        XCTAssertFalse(navigation.terminalWantsFocus, "Only opening it moves the cursor")
    }
}

/// Shift-Return adds a line in Mac composers; Return alone and other combinations keep their meaning.
final class ComposerNewlineKeyTests: XCTestCase {
    func testShiftReturnAddsALine() {
        func adds(_ flags: NSEvent.ModifierFlags, key: UInt16 = 36, composing: Bool = false) -> Bool {
            MacComposerNewlineKeys.addsLine(keyCode: key, modifiers: flags, composing: composing)
        }
        XCTAssertTrue(adds(.shift))
        XCTAssertTrue(adds(.shift, key: 76), "Shift-Enter on a keypad")
        XCTAssertTrue(adds([.shift, .capsLock]))
        XCTAssertFalse(adds([]), "Return sends")
        XCTAssertFalse(adds(.option), "Option-Return adds a line natively")
        XCTAssertFalse(adds([.shift, .command]))
        XCTAssertFalse(adds(.shift, key: 48), "Shift-Tab moves focus")
        XCTAssertFalse(adds(.shift, composing: true), "an input method keeps its keys")
    }
}
