import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
@testable import Hermes

/// The Chat page never opens blank: it comes back on screen after a swipe away, and while its
/// conversation is still loading (or can't load) it says so above a composer that stays put.
@MainActor
final class FamiliarChatOpensTests: XCTestCase {
    private final class HeldProto: URLProtocol {
        enum Reply { case held, fails(URLError.Code) }
        nonisolated(unsafe) static var familiar: Reply = .held
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            if request.url?.path == "/api/v1/home/familiar" || request.url?.path.contains(CantripFamiliarIdentity.sessionID) == true {
                if case .fails(let code) = Self.familiar { client?.urlProtocol(self, didFailWithError: URLError(code)) }
                return
            }
            let body = request.url?.path == "/api/v1/sessions" ? #"{"sessions":[]}"# : "{}"
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private func show(_ page: some View, size: CGSize = CGSize(width: 393, height: 760)) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: page.background(Color.black).environment(\.colorScheme, .dark))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }
        return window
    }

    private func settle(_ milliseconds: Int = 500) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds)) // check:allow-timer: lets the hosted view lay out
    }

    private func descendants<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants(type, in: $0) }
    }

    /// Where the transcript and the composer's text field are in the window.
    private func places(in window: UIWindow) throws -> (transcript: CGRect, composer: CGRect) {
        let list = try XCTUnwrap(descendants(UICollectionView.self, in: window).first, "no transcript in the window")
        let field = try XCTUnwrap(descendants(UITextView.self, in: window).last, "no composer in the window")
        return (list.convert(list.bounds, to: window), field.convert(field.bounds, to: window))
    }

    /// The page's edge recognizer, reporting a scripted finger.
    private final class ScriptedPan: CantripSpaceEdgePanRecognizer {
        var phase: UIGestureRecognizer.State = .possible
        var x: CGFloat = 0
        override var state: UIGestureRecognizer.State { get { phase } set { phase = newValue } }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
        override func velocity(in view: UIView?) -> CGPoint { .zero }
    }

    /// Sends a swipe across `distance` points through the page's own gesture handler.
    private func swipeBack(in window: UIWindow, distance: CGFloat = 260) async throws {
        let live = try XCTUnwrap(window.gestureRecognizers?.compactMap { $0 as? CantripSpaceEdgePanRecognizer }.first,
                                 "the open chat has a swipe back")
        let handler = try XCTUnwrap(live.delegate as? NSObject)
        let pan = ScriptedPan(target: nil, action: nil)
        pan.anchorView = live.anchorView
        for (phase, x) in [(UIGestureRecognizer.State.began, 20), (.changed, distance), (.ended, distance)] {
            (pan.phase, pan.x) = (phase, x)
            handler.perform(NSSelectorFromString("handlePan:"), with: pan)
        }
        try await settle(700)
    }

    func testChatIsOnScreenAgainAfterSwipingBackFromIt() async throws {
        let store = FamiliarStore()
        store.section = .companion
        let window = try show(FamiliarCompactPages(store: store, remote: CantripRemoteModel()))
        try await settle()
        let before = try places(in: window)
        XCTAssertEqual(before.transcript.minX, 0, accuracy: 1)
        XCTAssertTrue(window.bounds.contains(before.composer), "\(before.composer)")

        for round in 1...2 {
            try await swipeBack(in: window)
            XCTAssertNil(store.section, "swipe \(round) left the chat")
            store.section = .companion
            try await settle()
            let after = try places(in: window)
            XCTAssertEqual(after.transcript.minX, 0, accuracy: 1, "the chat reopened off-screen after swipe \(round)")
            XCTAssertTrue(window.bounds.contains(after.composer), "the composer reopened off-screen: \(after.composer)")
        }
    }

    /// A swipe during a call belongs to the call, never to the chat underneath it.
    func testChatUnderACallHasNoSwipeBack() async throws {
        let store = FamiliarStore()
        store.section = .companion
        let window = try show(FamiliarCompactPages(store: store, remote: CantripRemoteModel()))
        try await settle()
        XCTAssertEqual(window.gestureRecognizers?.filter { $0 is CantripSpaceEdgePanRecognizer }.count, 1)
        store.showingVoiceMode = true
        try await settle()
        XCTAssertEqual(window.gestureRecognizers?.filter { $0 is CantripSpaceEdgePanRecognizer }.count ?? 0, 0)
    }

    /// Distinct brightness levels in the middle of the transcript: 1 is a bare background.
    private func shades(in window: UIWindow) throws -> Int {
        let area = try places(in: window).transcript.insetBy(dx: 24, dy: 8)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: area, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let picture = XCTAttachment(image: image)
        picture.lifetime = .keepAlways
        add(picture)
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * source.height)
        pixels.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: source.width, height: source.height, bitsPerComponent: 8,
                      bytesPerRow: source.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?
                .draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        }
        return Set(pixels.map { $0 / 8 }).count
    }

    private func openChat(familiar: HeldProto.Reply) async throws -> (UIWindow, CantripRemoteModel) {
        HeldProto.familiar = familiar
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HeldProto.self]
        let session = URLSession(configuration: config)
        let model = CantripRemoteModel(urlSession: session)
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            session.invalidateAndCancel()
        }
        Task { _ = await model.configure(url: "https://cantrip.example", pairingToken: "tok", tailscaleOnly: true) }
        try await settle()
        Task { await model.selectFamiliar() }
        let store = FamiliarStore()
        store.section = .companion
        store.isCompanionVisible = true
        let window = try show(FamiliarCompactPages(store: store, remote: model))
        try await settle(900)
        XCTAssertNil(model.selectedSession)
        return (window, model)
    }

    /// Every way the transcript can be empty has something to show in its place.
    func testEveryEmptyChatHasAStandIn() {
        func standIn(_ session: CantripRemoteSession?, content: Bool = false, error: String? = nil, connected: Bool = true) -> FamiliarChatStandIn? {
            .resolve(session: session, hasContent: content, error: error, isConnected: connected, status: "Thinking…")
        }
        XCTAssertEqual(standIn(nil), .loading("Loading your conversation…"))
        XCTAssertEqual(standIn(nil, connected: false), .loading("Connecting to your Mac…"))
        XCTAssertEqual(standIn(nil, error: "Timed out."), .unavailable("Timed out."))
        XCTAssertEqual(standIn(nil, error: ""), .loading("Loading your conversation…"))
        XCTAssertEqual(standIn(Self.session(streaming: false)), .welcome)
        XCTAssertEqual(standIn(Self.session(streaming: true)), .working("Thinking…"))
        XCTAssertEqual(standIn(Self.session(streaming: false), error: "Offline."), .welcome)
        XCTAssertNil(standIn(Self.session(streaming: false), content: true, error: "Offline."), "saved messages stay")
        XCTAssertNil(standIn(nil, content: true), "a message waiting to send stays")
    }

    private static func session(streaming: Bool) -> CantripRemoteSession {
        let object: [String: Any] = ["id": CantripFamiliarIdentity.sessionID, "title": "Familiar", "workdir": "/tmp",
                                     "isStreaming": streaming, "canResume": false, "councilMode": false, "queuedCount": 0,
                                     "isFamiliar": true, "messages": []]
        return try! JSONDecoder().decode(CantripRemoteSession.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testChatStillLoadingIsNotABareBackground() async throws {
        let (window, _) = try await openChat(familiar: .held)
        XCTAssertGreaterThan(try shades(in: window), 3, "a chat that is still loading shows nothing at all")
        XCTAssertTrue(window.bounds.contains(try places(in: window).composer))
    }

    func testChatThatCannotLoadIsNotABareBackground() async throws {
        let (window, _) = try await openChat(familiar: .fails(.networkConnectionLost))
        XCTAssertGreaterThan(try shades(in: window), 3, "a chat that failed to load shows nothing at all")
        XCTAssertTrue(window.bounds.contains(try places(in: window).composer))
    }
}
