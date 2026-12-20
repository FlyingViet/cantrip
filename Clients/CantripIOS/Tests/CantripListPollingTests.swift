import Combine
import Foundation
import Network
import XCTest
@testable import Hermes

/// A Mac stub that tags its answers like the host does and counts what it was asked.
private final class ListPollingProtocol: URLProtocol {
    struct Answer {
        var status: Int
        var body: Data
        var etag: String?
    }

    @MainActor static var handler: ((URLRequest) -> Answer)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Task { @MainActor in
            do {
                let answer = try XCTUnwrap(Self.handler)(request)
                var headers = ["Content-Type": "application/json"]
                if let etag = answer.etag { headers["ETag"] = etag }
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: answer.status,
                    httpVersion: "HTTP/1.1", headerFields: headers
                ))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: answer.body)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

/// The tab list is polled every few seconds and rarely changes. A poll the Mac answers "not
/// modified" must not decode the list again or republish it, on the local network too, and the
/// event stream's sequence numbers must not republish it either.
@MainActor
final class CantripListPollingTests: XCTestCase {
    private let tabA = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1"
    private let tabB = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2"
    private let homeID = CantripHomeIdentity.sessionID

    private func row(_ id: String, title: String, home: Bool = false) -> String {
        """
        {"id":"\(id)","title":"\(title)","workdir":"/tmp","isStreaming":false,"canResume":false,
        "councilMode":false,"queuedCount":0,"supportsAutoDelivery":true,"isCantripHome":\(home),
        "supportsPagedHistory":true,"historyRevision":"r1","latestSeq":4,"messages":[]}
        """
    }

    private func listing(_ title: String = "Garden") -> Data {
        Data(#"{"sessions":[\#(row(tabA, title: title)),\#(row(tabB, title: "Kitchen"))],"home":\#(row(homeID, title: "Cantrip Home", home: true))}"#.utf8)
    }

    private func tag(_ data: Data) -> String { "W/\"\(data.count)-\(abs(data.hashValue))\"" }

    private func client() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ListPollingProtocol.self]
        let client = URLSession(configuration: configuration)
        addTeardownBlock { client.invalidateAndCancel() }
        return client
    }

    private func storage(_ rows: [CantripRemoteSession]) -> UnsafeRawPointer? {
        rows.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
    }

    /// The API says "unchanged" only for the list the caller holds; any other 304 is decoded from
    /// the kept copy, and a changed list comes in full with its new tag.
    func testListingIsUnchangedOnlyForTheTagInHand() async throws {
        var current = listing()
        var asked: [String?] = []
        ListPollingProtocol.handler = { [unowned self] request in
            let sent = request.value(forHTTPHeaderField: "If-None-Match")
            asked.append(sent)
            return sent == self.tag(current) ? .init(status: 304, body: Data(), etag: self.tag(current))
                : .init(status: 200, body: current, etag: self.tag(current))
        }
        defer { ListPollingProtocol.handler = nil }
        let store = CantripSavedCopy(directory: nil)
        store.open(pairing: "0a")
        let api = CantripRemoteAPI(transport: .remote(URL(string: "https://cantrip.example")!), token: "t",
                                   urlSession: client(), savedCopy: (store, "0a"))

        guard case .listing(let first, let firstTag) = try await api.sessionListing(holding: nil) else {
            return XCTFail("the first read brings the list")
        }
        XCTAssertEqual(first.sessions.map(\.title), ["Garden", "Kitchen"])
        XCTAssertEqual(firstTag, tag(current))

        guard case .unchanged = try await api.sessionListing(holding: firstTag) else {
            return XCTFail("a 304 for the tag in hand is `unchanged`")
        }
        // A caller holding nothing, or another list, gets the kept copy decoded.
        guard case .listing(let kept, let keptTag) = try await api.sessionListing(holding: nil) else {
            return XCTFail("a 304 with nothing in hand decodes the kept copy")
        }
        XCTAssertEqual(kept.sessions.map(\.title), ["Garden", "Kitchen"])
        XCTAssertEqual(keptTag, firstTag)
        guard case .listing = try await api.sessionListing(holding: "W/\"another\"") else {
            return XCTFail("a 304 for a different tag than the one in hand decodes the kept copy")
        }

        current = listing("Garden plans")
        guard case .listing(let changed, let changedTag) = try await api.sessionListing(holding: firstTag) else {
            return XCTFail("a changed list comes in full")
        }
        XCTAssertEqual(changed.sessions.map(\.title), ["Garden plans", "Kitchen"])
        XCTAssertEqual(changedTag, tag(current))
        XCTAssertEqual(store.entry("sessions"), .init(body: current, etag: tag(current)))
        XCTAssertEqual(asked, [nil, firstTag, firstTag, firstTag, firstTag])
    }

    /// The model's poll: after an unchanged answer the published list is still the very array the
    /// last decode produced (nothing was decoded or assigned), and a change replaces it.
    func testAnUnchangedPollReusesTheDecodedList() async throws {
        var current = listing()
        var listingAnswers: [Int] = []
        ListPollingProtocol.handler = { [unowned self] request in
            let path = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            if path == "/api/v1/sessions/\(self.tabA)" {
                return .init(status: 200, body: Data(#"{"session":\#(self.row(self.tabA, title: "Garden"))}"#.utf8), etag: nil)
            }
            guard path == "/api/v1/sessions" else {
                return .init(status: 404, body: Data(#"{"error":"not found"}"#.utf8), etag: nil)
            }
            let unchanged = request.value(forHTTPHeaderField: "If-None-Match") == self.tag(current)
            listingAnswers.append(unchanged ? 304 : 200)
            return unchanged ? .init(status: 304, body: Data(), etag: self.tag(current))
                : .init(status: 200, body: current, etag: self.tag(current))
        }
        defer { ListPollingProtocol.handler = nil }
        let model = CantripRemoteModel(urlSession: client(), savedCopy: CantripSavedCopy(directory: nil))
        addTeardownBlock { @MainActor in model.setAppActive(false) }
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "list-polling-token",
                                               tailscaleOnly: true)
        XCTAssertTrue(configured, model.errorMessage ?? "configure failed")
        model.setAppActive(true)
        for _ in 0..<300 where model.sessions.count != 2 || model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.sessions.map(\.title), ["Garden", "Kitchen"])
        let decoded = try XCTUnwrap(model.listingInHand)
        XCTAssertEqual(decoded.etag, tag(current))

        // Opening the first tab rewrites its row when its answer lands, and the poll after that
        // compares the list once more. Wait for both; the polls after them find nothing new.
        for _ in 0..<300 where model.selectedSession?.id != tabA || model.selectingSessionID != nil || model.isRefreshing {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.selectedSession?.id, tabA)
        for _ in 0..<5 {
            let writes = model.sessionsWrites, comparisons = model.listComparisons
            await model.refresh()
            if model.sessionsWrites == writes, model.listComparisons == comparisons { break }
        }
        let before = listingAnswers.count
        let published = storage(model.sessions)
        let compared = model.listComparisons
        var announced = 0
        let watching = model.objectWillChange.sink { announced += 1 }
        await model.refresh()
        let perPoll = announced
        await model.refresh()
        watching.cancel()
        XCTAssertEqual(Array(listingAnswers[before...]), [304, 304])
        XCTAssertEqual(storage(model.listingInHand?.listing.sessions ?? []), storage(decoded.listing.sessions),
                       "an unchanged answer was decoded again")
        XCTAssertEqual(storage(model.sessions), published, "an unchanged poll replaced the published list")
        XCTAssertEqual(model.listComparisons, compared, "an unchanged poll compared the whole list again")
        XCTAssertEqual(announced, perPoll * 2, "two unchanged polls did not cost the same")

        // A row written here (a rename, a status from the event stream) is compared once more,
        // and the Mac's unchanged list wins as it did before.
        model.keepListBookkeeping { model.sessions[1].latestSeq = 99 }
        await model.refresh()
        XCTAssertEqual(model.listComparisons, compared + 1)
        XCTAssertEqual(model.sessions[1].latestSeq, 4)
        await model.refresh()
        XCTAssertEqual(model.listComparisons, compared + 1)

        current = listing("Garden plans")
        await model.refresh()
        XCTAssertEqual(listingAnswers.last, 200)
        XCTAssertEqual(model.sessions.map(\.title), ["Garden plans", "Kitchen"])
        XCTAssertEqual(model.listingInHand?.etag, tag(current))
        XCTAssertEqual(model.listComparisons, compared + 2)
    }

    /// The local-network request carries the tag, and its answer's status and tag come back.
    func testLocalNetworkRequestSendsTheTagAndReadsANotModifiedAnswer() throws {
        let request = CantripLANRequest(endpoint: .hostPort(host: "192.0.2.10", port: 4747), token: "t", method: "GET",
                                        path: "/api/v1/sessions", body: nil,
                                        extraHeaders: ["If-None-Match": "W/\"0123abcd\""])
        let head = String(decoding: request.requestData, as: UTF8.self)
        XCTAssertTrue(head.contains("If-None-Match: W/\"0123abcd\"\r\n"), head)

        let notModified = Data("HTTP/1.1 304 Not Modified\r\nETag: W/\"0123abcd\"\r\nContent-Length: 0\r\n\r\n".utf8)
        let unchanged = try XCTUnwrap(CantripLANRequest.response(
            statusCode: 304, headerLines: ["ETag: W/\"0123abcd\"", "Content-Length: 0"][...],
            buffer: notModified, bodyStart: notModified.count))
        XCTAssertEqual(unchanged.statusCode, 304)
        XCTAssertEqual(unchanged.etag, "W/\"0123abcd\"")
        XCTAssertTrue(unchanged.body.isEmpty)

        let body = Data(#"{"sessions":[]}"#.utf8)
        var full = Data("HTTP/1.1 200 OK\r\nETag: W/\"feed\"\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        let start = full.count
        full.append(body)
        let answer = try XCTUnwrap(CantripLANRequest.response(
            statusCode: 200, headerLines: ["ETag: W/\"feed\"", "Content-Length: \(body.count)"][...],
            buffer: full, bodyStart: start))
        XCTAssertEqual(answer.etag, "W/\"feed\"")
        XCTAssertEqual(answer.body, body)
    }

    private func model(rows: [String]) throws -> CantripRemoteModel {
        let suite = "CantripListPollingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let model = CantripRemoteModel(servers: ServerProfiles(
            kind: .cantrip, defaults: defaults,
            credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })))
        let decoded = try JSONDecoder().decode(CantripSessionsResponse.self, from: listing())
        model.sessions = decoded.sessions
        model.homeSummary = decoded.home
        model.selectedSessionID = tabA
        model.selectedSession = decoded.sessions[0]
        XCTAssertEqual(decoded.sessions.count, rows.count)
        return model
    }

    private func status(_ id: String, queued: Int = 0, revision: String?, seq: UInt64?) -> CantripSSEEvent.SessionStatusEntry {
        .init(id: id, isStreaming: false, queuedCount: queued, pendingInputCount: 0, isWaiting: false,
              activeWaitCount: 0, status: nil, historyRevision: revision, latestSeq: seq)
    }

    /// While a reply streams, each status event moves only sequence numbers and revisions: the
    /// rows keep them, and nothing that observes the model is told to redraw.
    func testSequenceOnlyStatusIsKeptWithoutRepublishing() throws {
        let model = try model(rows: [tabA, tabB])
        var announced = 0
        let watching = model.objectWillChange.sink { announced += 1 }
        defer { watching.cancel() }

        for seq in UInt64(5)...40 {
            model.applySSEEvent(.sessionsStatus(.init(
                sessions: [status(tabA, revision: "r\(seq)", seq: seq), status(tabB, revision: "r1", seq: 4)],
                home: status(homeID, revision: "h\(seq)", seq: seq), familiar: nil)), expectedSessionID: tabA)
        }
        XCTAssertEqual(announced, 0, "sequence-only status events republished the model")
        XCTAssertEqual(model.sessions[0].latestSeq, 40)
        XCTAssertEqual(model.sessions[0].historyRevision, "r40")
        XCTAssertEqual(model.sessions[1].latestSeq, 4)
        XCTAssertEqual(model.homeSummary?.latestSeq, 40)
        XCTAssertEqual(model.homeSummary?.historyRevision, "h40")

        // What a row shows still announces, once per event that changes it.
        model.applySSEEvent(.sessionsStatus(.init(
            sessions: [status(tabA, revision: "r41", seq: 41), status(tabB, queued: 2, revision: "r1", seq: 4)],
            home: status(homeID, revision: "h40", seq: 40), familiar: nil)), expectedSessionID: tabA)
        XCTAssertEqual(announced, 1)
        XCTAssertEqual(model.sessions[1].queuedCount, 2)
        XCTAssertEqual(model.sessions[0].latestSeq, 41)

        model.applySSEEvent(.sessionsStatus(.init(
            sessions: [status(tabA, revision: "r41", seq: 41), status(tabB, queued: 2, revision: "r1", seq: 4)],
            home: status(homeID, queued: 1, revision: "h40", seq: 40), familiar: nil)), expectedSessionID: tabA)
        XCTAssertEqual(announced, 2)
        XCTAssertEqual(model.homeSummary?.queuedCount, 1)
    }

    /// The classification itself: what a status entry changes in a row.
    func testStatusEntryChangesAreClassified() throws {
        let rows = try JSONDecoder().decode(CantripSessionsResponse.self, from: listing()).sessions
        var row = rows[0]
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(status(tabA, revision: "r1", seq: 4), to: &row), .none)
        XCTAssertEqual(row, rows[0])
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(status(tabA, revision: "r2", seq: 4), to: &row), .bookkeeping)
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(status(tabA, revision: "r2", seq: 9), to: &row), .bookkeeping)
        // An older sequence number never moves the row back.
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(status(tabA, revision: "r2", seq: 3), to: &row), .none)
        XCTAssertEqual(row.latestSeq, 9)
        XCTAssertEqual(CantripRemoteModel.applySessionStatusEntry(status(tabA, queued: 1, revision: "r3", seq: 10), to: &row), .visible)
        XCTAssertEqual([row.queuedCount, Int(row.latestSeq ?? 0)], [1, 10])
        XCTAssertEqual(row.historyRevision, "r3")
        XCTAssertTrue(CantripListedRowChange.none < .bookkeeping && CantripListedRowChange.bookkeeping < .visible)
    }
}
