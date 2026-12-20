import Foundation
import XCTest
@testable import Hermes

/// A Mac that never answers: a request waits until its session is cancelled.
private final class SavedTabsSilentMacProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// A cold launch used to decode every saved tab, transcript and all, on the main thread before the
/// first frame. Only the tab list and Home are decoded there now.
@MainActor
final class CantripSavedTabsTests: XCTestCase {
    private let homeID = CantripHomeIdentity.sessionID

    private func session(_ id: String, title: String, home: Bool, reply: String?, revision: String = "r1") -> String {
        let messages = reply.map { #"[{"id":"40000000-0000-0000-0000-000000000001","role":"assistant","text":"\#($0)","thinking":"","activities":[]}]"# } ?? "[]"
        return """
        {"id":"\(id)","title":"\(title)","workdir":"/tmp","isStreaming":false,"canResume":false,
        "councilMode":false,"queuedCount":0,"supportsAutoDelivery":true,"isCantripHome":\(home),
        "supportsPagedHistory":true,"historyRevision":"\(revision)","messages":\(messages)}
        """
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("saved-tabs-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func tabID(_ index: Int) -> String { String(format: "30000000-0000-0000-0000-0000000001%02d", index) }

    private func tabDetail(_ index: Int, exchanges: Int = 1) -> Data {
        let messages = (0..<exchanges).map { turn in
            #"{"id":"\#(String(format: "5%07d-0000-0000-0000-%012d", index, turn))","role":"assistant","text":"Saved reply \#(index)","thinking":"","activities":[]}"#
        }.joined(separator: ",")
        return Data("""
        {"session":{"id":"\(tabID(index))","title":"Tab \(index)","workdir":"/tmp","isStreaming":false,"canResume":false,
        "councilMode":false,"queuedCount":0,"supportsAutoDelivery":true,"isCantripHome":false,
        "supportsPagedHistory":true,"historyRevision":"r1","messages":[\(messages)]}}
        """.utf8)
    }

    /// A model whose saved copy holds the tab list, Home and `tabs` tabs, with a Mac that never
    /// answers; the copy is opened again by `reopen`, with nothing in between.
    private func coldModel(tabs: Int, exchanges: Int = 1) async throws -> CantripRemoteModel {
        let folder = try directory()
        let store = CantripSavedCopy(directory: folder)
        let key = CantripSavedCopy.pairingKey(url: "https://cantrip.example", directAddress: nil, token: "saved-copy-token")
        store.open(pairing: key)
        let rows = (0..<tabs).map { session(tabID($0), title: "Tab \($0)", home: false, reply: nil) }.joined(separator: ",")
        let home = session(homeID, title: "Cantrip Home", home: true, reply: nil)
        store.keep("sessions", body: Data(#"{"sessions":[\#(rows)],"home":\#(home)}"#.utf8), etag: nil, pairing: key)
        let homeDetail = Data(#"{"session":\#(session(homeID, title: "Cantrip Home", home: true, reply: "Saved reply from the Mac"))}"#.utf8)
        store.keep("home", body: homeDetail, etag: nil, pairing: key)
        for index in 0..<tabs {
            store.keep(CantripSavedCopy.Part.tab(tabID(index)), body: tabDetail(index, exchanges: exchanges), etag: nil, pairing: key)
        }
        store.flush()

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedTabsSilentMacProtocol.self]
        let client = URLSession(configuration: configuration)
        let model = CantripRemoteModel(urlSession: client, savedCopy: CantripSavedCopy(directory: folder))
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "saved-copy-token",
                                               tailscaleOnly: true)
        XCTAssertTrue(configured, model.errorMessage ?? "configure failed")
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            client.invalidateAndCancel()
        }
        XCTAssertEqual(model.sessions.count, tabs, "the saved tab list wasn't drawn")
        try await until { model.pendingSavedTabs.isEmpty }
        return model
    }

    /// Opens the saved copy again as a cold launch does. Nothing can land before this returns.
    private func reopen(_ model: CantripRemoteModel) {
        model.resetHistory()
        model.sessions = []
        model.savedCopyPairing = nil
        model.openSavedCopy()
    }

    func testOpeningTheSavedCopyDecodesTheTabListAndHomeOnly() async throws {
        let model = try await coldModel(tabs: 3)
        reopen(model)

        XCTAssertEqual(model.sessions.map(\.title), ["Tab 0", "Tab 1", "Tab 2"])
        XCTAssertEqual(Set(model.detailCache.keys), [homeID], "a tab's transcript was decoded before the first frame")
        XCTAssertEqual(model.savedCopyParts, ["sessions", "home"])
        XCTAssertEqual(model.pendingSavedTabs.count, 3)

        // The tabs follow, off the main thread, marked as a saved copy like before.
        try await until { model.pendingSavedTabs.isEmpty }
        XCTAssertEqual(Set(model.detailCache.keys), [homeID, tabID(0), tabID(1), tabID(2)])
        XCTAssertEqual(model.detailCache[tabID(1)]?.transcript.last?.text, "Saved reply 1")
        XCTAssertEqual(model.savedCopyParts, ["sessions", "home", "tab-" + tabID(0), "tab-" + tabID(1), "tab-" + tabID(2)])
        XCTAssertTrue(model.isSavedCopy(forSession: tabID(2)))
    }

    func testATabOpenedBeforeItsDecodeLandsShowsItsSavedCopyAtOnce() async throws {
        let model = try await coldModel(tabs: 3)
        reopen(model)

        XCTAssertNotNil(model.showSession(tabID(1)))
        XCTAssertEqual(model.selectedSession?.transcript.last?.text, "Saved reply 1", "the tab opened empty")
        XCTAssertTrue(model.savedCopyParts.contains("tab-" + tabID(1)))
        XCTAssertEqual(model.pendingSavedTabs.count, 2)

        try await until { model.pendingSavedTabs.isEmpty }
        XCTAssertEqual(Set(model.detailCache.keys), [homeID, tabID(0), tabID(1), tabID(2)])
        XCTAssertEqual(model.selectedSession?.transcript.last?.text, "Saved reply 1")
    }

    /// What the Mac said meanwhile wins: a tab it answered for isn't marked a saved copy again, and
    /// a tab it no longer lists doesn't come back.
    func testALateDecodeNeverReplacesWhatTheMacSaid() async throws {
        let model = try await coldModel(tabs: 3)
        reopen(model)

        model.confirmSaved("tab-" + tabID(0))
        model.dropSavedTabs(keeping: [homeID, tabID(0), tabID(1)])
        try await until { model.pendingSavedTabs.isEmpty && model.detailCache[tabID(1)] != nil }

        XCTAssertEqual(Set(model.detailCache.keys), [homeID, tabID(1)])
        XCTAssertEqual(model.savedCopyParts, ["sessions", "home", "tab-" + tabID(1)])

        // And none of it after a switch of Macs.
        reopen(model)
        model.savedCopyPairing = "another-mac"
        model.drawSavedTabs(
            CantripSavedTabs(sessions: model.pendingSavedTabs.compactMapValues(CantripRemoteAPI.savedSession)),
            pairing: CantripSavedCopy.pairingKey(url: "https://cantrip.example", directAddress: nil, token: "saved-copy-token")
        )
        XCTAssertEqual(Set(model.detailCache.keys), [homeID])
    }

    /// For the record: what opening the copy holds the main thread for with sixteen long tabs, and
    /// what decoding those tabs there used to add. Only the order is asserted, not the times.
    func testWhatOpeningALargeSavedCopyCosts() async throws {
        let model = try await coldModel(tabs: 16, exchanges: 400)
        let clock = ContinuousClock()
        var bodies: [String: Data] = [:]
        let open = clock.measure {
            reopen(model)
            bodies = model.pendingSavedTabs
        }
        XCTAssertEqual(bodies.count, 16)
        XCTAssertEqual(Set(model.detailCache.keys), [homeID])
        let decode = clock.measure { _ = bodies.compactMapValues(CantripRemoteAPI.savedSession) }
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        print(String(
            format: "saved-copy-open: %.1f ms on the main thread, %.1f ms more when the %d tabs (%d KB) were decoded there",
            ms(open), ms(decode), bodies.count, bodies.values.reduce(0) { $0 + $1.count } / 1024
        ))
        try await until { model.pendingSavedTabs.isEmpty }
        XCTAssertEqual(model.detailCache.count, 17)
    }
}
