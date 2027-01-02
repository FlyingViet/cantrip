import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import XCTest
@testable import Hermes

private final class HistoryRequestProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest) async throws -> (Int, Data))?
    private var responseTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { responseTask?.cancel() }
    override func startLoading() {
        responseTask = Task { @MainActor in
            do {
                let handler = try XCTUnwrap(Self.handler)
                let (status, data) = try await handler(request)
                try Task.checkCancellation()
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: status,
                    httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
                ))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

@MainActor
private struct HistoryTranscriptHarness: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var vm: ChatViewModel

    var body: some View {
        ChatTranscriptScrollView(
            prependRevision: vm.historyPrependRevision,
            prependAnchor: vm.historyPrependAnchor,
            loadOlder: { remote.requestOlderMessages() }
        ) {
            CantripHistoryControls(model: remote)
            ForEach(vm.turns) { turn in
                Text(turn.text)
                    .frame(maxWidth: .infinity)
                    .frame(height: turn.role == .user ? 80 : 600)
                    .id(turn.id)
            }
        }
        .onChange(of: remote.transcriptRevision) { _, _ in vm.syncRemoteTranscript() }
        .frame(height: 500)
    }
}

@MainActor
final class CantripHistoryTests: XCTestCase {
    private let id = "00000000-0000-0000-0000-000000000001"
    private func messageID(_ value: Int) -> String {
        String(format: "00000000-0000-0000-0001-%012d", value)
    }

    private func session(revision: String = "r1", start: String = "start", values: [Int] = [3, 4],
                         older: Bool = true, list: Bool = false, title: String = "Tab",
                         legacy: Bool = false, fullContent: Bool = false,
                         prompts: Set<Int> = [], streaming: Bool = false) throws -> Data {
        var session: [String: Any] = [
            "id": id, "title": title, "workdir": "/tmp", "isStreaming": streaming,
            "canResume": false, "councilMode": false, "queuedCount": 0,
            "supportsAutoDelivery": true,
        ]
        if !legacy {
            session["supportsPagedHistory"] = true
            session["historyRevision"] = revision
            if !list {
                session["historyStartID"] = start
                session["hasOlderMessages"] = older
            }
        }
        if !list {
            session["messages"] = values.map { value in
                ["id": messageID(value), "role": prompts.contains(value) ? "user" : "assistant",
                 "text": fullContent ? String(repeating: "Reply \(value)\n", count: 4000) : "Reply \(value)",
                 "thinking": fullContent ? String(repeating: "Reasoning\n", count: 1000) : "",
                 "activities": fullContent ? (0..<60).map {
                     ["id": "tool-\($0)", "title": "Step \($0)", "toolName": "bash",
                      "state": "succeeded", "input": "Input \($0)", "output": "Output \($0)"]
                 } : []] as [String: Any]
            }
        }
        return try JSONSerialization.data(withJSONObject: list ? ["sessions": [session]] : ["session": session])
    }

    private func model() async throws -> CantripRemoteModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HistoryRequestProtocol.self]
        let client = URLSession(configuration: configuration)
        let model = CantripRemoteModel(urlSession: client)
        let configured = await model.configure(
            url: "https://cantrip.example", pairingToken: "history-test-token", tailscaleOnly: true
        )
        XCTAssertTrue(configured, model.errorMessage ?? "Configuration failed")
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            client.invalidateAndCancel()
            HistoryRequestProtocol.handler = nil
        }
        return model
    }

    private func waitForRefresh(_ model: CantripRemoteModel) async throws {
        for _ in 0..<200 {
            if model.selectedSession != nil && !model.isRefreshing { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail(model.errorMessage ?? model.detailError ?? "No conversation loaded")
    }

    func testPollingIsFastOnlyForTheViewedTabAndSlowsBehindOtherApps() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            guard request.url!.path == "/api/v1/sessions" else { return (200, try self.session()) }
            // The selected tab is idle while another tab works.
            var list = try XCTUnwrap(JSONSerialization.jsonObject(with: try self.session(list: true)) as? [String: Any])
            var tabs = try XCTUnwrap(list["sessions"] as? [[String: Any]])
            var other = tabs[0]
            other["id"] = "00000000-0000-0000-0000-000000000002"
            other["title"] = "Other tab"
            other["isStreaming"] = true
            tabs.append(other)
            list["sessions"] = tabs
            return (200, try JSONSerialization.data(withJSONObject: list))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSessionID, id)
        XCTAssertEqual(model.pollDelay, .seconds(5), "Another tab working does not speed up polling")
        model.setFrontmost(false)
        XCTAssertEqual(model.pollDelay, .seconds(15), "The Mac app polls slowly behind other apps")
        model.setFrontmost(true)
        XCTAssertEqual(model.pollDelay, .seconds(5))

        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r2", list: request.url!.path == "/api/v1/sessions", streaming: true))
        }
        await model.refreshNow()
        XCTAssertEqual(model.pollDelay, .milliseconds(1500), "The tab on screen working polls fast")
        model.setFrontmost(false)
        XCTAssertEqual(model.pollDelay, .seconds(15))
        model.setFrontmost(true)

        // Behind other apps the next poll is 15 s away; the connection must not read as lost
        // after the usual 10 s in between.
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r3", list: request.url!.path == "/api/v1/sessions"))
        }
        await model.refreshNow()
        XCTAssertTrue(model.isConnected)
        model.setFrontmost(false)
        try await Task.sleep(for: .milliseconds(11_500))
        XCTAssertTrue(model.isConnected, "A slower background poll is not a lost connection")
        model.setFrontmost(true)
    }

    func testPagedQueriesConditionalRefreshAndLegacyFallback() async throws {
        let model = try await model()
        var paths: [String] = []
        HistoryRequestProtocol.handler = { request in
            paths.append(request.url!.path)
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertTrue(items.contains(URLQueryItem(name: "history", value: "recent")))
            XCTAssertEqual(items.first { $0.name == "recentExchanges" }?.value,
                           request.url!.path == "/api/v1/sessions" ? nil : "3")
            XCTAssertEqual(request.timeoutInterval, request.url!.path == "/api/v1/sessions"
                           ? CantripRemoteAPI.Limits.readStall : CantripRemoteAPI.Limits.contentStall,
                           "Only conversation reads receive a larger download budget")
            return (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.pollDelay, .seconds(5))
        let initialRevision = model.transcriptRevision
        await model.refreshNow()
        XCTAssertEqual(paths.filter { $0 != "/api/v1/sessions" }.count, 1,
                       "An unchanged summary must not download the conversation again")
        XCTAssertEqual(model.transcriptRevision, initialRevision)
        HistoryRequestProtocol.handler = { request in
            if request.url!.path == "/api/v1/sessions" {
                return (200, try self.session(revision: "r2", list: true))
            }
            XCTAssertTrue(request.url!.query!.contains("revision=r1"))
            XCTAssertTrue(request.url!.query!.contains("recentExchanges=3"))
            return (200, Data(#"{"unchanged":true}"#.utf8))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
        XCTAssertNil(model.detailError)
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: [1, 2, 3, 4], list: request.url!.path == "/api/v1/sessions", legacy: true))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.count, 4)
        XCTAssertNil(model.selectedSession?.hasOlderMessages)
    }

    func testFullContentLoadsByDefaultAndRefreshNeverPrefetchesOlderPages() async throws {
        let model = try await model()
        var olderReads = 0
        HistoryRequestProtocol.handler = { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertFalse(request.url!.path.contains("/messages/"), "No per-message detail request is needed")
            let older = items.contains { $0.name == "before" }
            if older {
                olderReads += 1
                XCTAssertEqual(items.first { $0.name == "before" }?.value, self.messageID(3))
                XCTAssertFalse(items.contains { $0.name == "recentExchanges" })
            }
            return (200, try self.session(values: older ? [1, 2] : [3, 4], older: !older,
                                          list: request.url!.path == "/api/v1/sessions", fullContent: true))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        await model.refreshNow()
        XCTAssertEqual(olderReads, 0)
        let recent = try XCTUnwrap(model.selectedSession?.transcript.last)
        XCTAssertEqual(recent.text, String(repeating: "Reply 4\n", count: 4000))
        XCTAssertEqual(recent.thinking, String(repeating: "Reasoning\n", count: 1000))
        XCTAssertEqual(recent.activities.count, 60)
        XCTAssertEqual(recent.activities.first?.input, "Input 0")
        XCTAssertEqual(recent.activities.last?.output, "Output 59")
        XCTAssertNotEqual(recent.isPreview, true)
        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        vm.syncRemoteTranscript()
        XCTAssertEqual(vm.turns.last?.text, recent.text)
        XCTAssertEqual(vm.turns.last?.thinking, recent.thinking)
        XCTAssertEqual(vm.turns.last?.tools.first?.arguments, "Step 0\nInput 0")
        XCTAssertEqual(vm.turns.last?.tools.last?.output, "Output 59")
        await model.loadOlderMessages()
        XCTAssertEqual(olderReads, 1)
        let oldest = try XCTUnwrap(model.selectedSession?.transcript.first)
        XCTAssertEqual(oldest.text, String(repeating: "Reply 1\n", count: 4000))
        XCTAssertEqual(oldest.thinking, recent.thinking)
        XCTAssertEqual(oldest.activities, recent.activities)
        XCTAssertEqual(model.selectedSession?.transcript.count, 4)
        await model.refreshNow()
        XCTAssertEqual(olderReads, 1, "Refresh never prefetches more old history")
    }

    func testSlowRecentPageKeepsPollingAndDoesNotBlockMutations() async throws {
        let model = try await model()
        let started = expectation(description: "Conversation download started")
        let polled = expectation(description: "Tabs refreshed during conversation download")
        var release: CheckedContinuation<Void, Never>?
        var lists = 0
        var details = 0
        HistoryRequestProtocol.handler = { request in
            let list = request.url!.path == "/api/v1/sessions" && request.httpMethod == "GET"
            if list {
                lists += 1
                if lists == 2 { polled.fulfill() }
            } else if request.httpMethod == "GET" {
                details += 1
                started.fulfill()
                await withCheckedContinuation { release = $0 }
            }
            return (200, try self.session(list: list))
        }
        model.setAppActive(true)
        await fulfillment(of: [started, polled], timeout: 7)
        XCTAssertEqual(details, 1, "Polling must not duplicate an in-flight conversation download")
        XCTAssertTrue(model.isConnected)
        let created = expectation(description: "Mutation finished before history")
        let mutation = Task {
            let success = await model.createSession()
            XCTAssertTrue(success)
            created.fulfill()
        }
        await fulfillment(of: [created], timeout: 1)
        release?.resume()
        await mutation.value
        await model.refreshNow()
    }

    func testOlderPageDownloadDoesNotBlockTabRefresh() async throws {
        let model = try await model()
        var release: CheckedContinuation<Void, Never>?
        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                await withCheckedContinuation { release = $0 }
                return (200, try self.session(values: [1, 2], older: false))
            }
            return (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let download = Task { await model.loadOlderMessages() }
        for _ in 0..<100 {
            if release != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(release)
        let refreshed = expectation(description: "Lightweight refresh finishes while older page is loading")
        let refresh = Task { await model.refreshNow(); refreshed.fulfill() }
        await fulfillment(of: [refreshed], timeout: 1)
        release?.resume()
        await download.value
        await refresh.value
        XCTAssertEqual(model.selectedSession?.transcript.count, 4)
    }

    func testPollingDoesNotDuplicateAnExplicitTabLoad() async throws {
        let model = try await model()
        var release: CheckedContinuation<Void, Never>?
        var details = 0
        HistoryRequestProtocol.handler = { request in
            let list = request.url!.path == "/api/v1/sessions"
            if !list {
                details += 1
                await withCheckedContinuation { release = $0 }
            }
            return (200, try self.session(list: list))
        }
        let selection = Task { await model.selectSession(id) }
        for _ in 0..<100 {
            if release != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(release)
        model.setAppActive(true)
        await model.refreshNow()
        XCTAssertEqual(details, 1)
        release?.resume()
        await selection.value
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
    }

    func testSlowDetailPublishesTabsAndKeepsConnectionAndCachedTranscript() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        HistoryRequestProtocol.handler = { request in
            if request.url!.path == "/api/v1/sessions" {
                return (200, try self.session(revision: "r2", list: true, title: "Updated tab"))
            }
            XCTAssertEqual(model.sessions.first?.title, "Updated tab",
                           "Publish the successful list before awaiting detail")
            throw URLError(.timedOut)
        }
        await model.refreshNow()
        XCTAssertEqual(model.sessions.first?.title, "Updated tab")
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
        XCTAssertTrue(model.isConnected)
        XCTAssertNotNil(model.detailError)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.pollDelay, .milliseconds(1500))
        // Retry conversation (CantripDetailNotice) runs refreshNow; a load that works clears the notice.
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r3", list: request.url!.path == "/api/v1/sessions", title: "Updated tab"))
        }
        await model.refreshNow()
        XCTAssertNil(model.detailError)
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
        HistoryRequestProtocol.handler = { _ in throw URLError(.networkConnectionLost) }
        await model.refreshNow()
        XCTAssertEqual(model.connectionState, .reconnecting)
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
    }

    func testOlderHistorySurvivesRefreshWithoutDuplicatesAndResetReplacesIt() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        HistoryRequestProtocol.handler = { request in
            XCTAssertTrue(request.url!.query!.contains("before=\(self.messageID(3))"))
            return (200, try self.session(values: [1, 2], older: false))
        }
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.text), (1...4).map { "Reply \($0)" })
        XCTAssertEqual(model.historyPrependAnchor, messageID(3))
        XCTAssertEqual(model.historyPrependRevision, 1)
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r2", values: [4, 5], list: request.url!.path == "/api/v1/sessions"))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.text), (1...5).map { "Reply \($0)" })
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "reset", start: "new", values: [6],
                                  older: false, list: request.url!.path == "/api/v1/sessions"))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.text), ["Reply 6"])
    }

    /// The older-history anchor holds the reading place only on the visit that loaded it: left set,
    /// the tab's transcript would never follow its latest message again when reopened.
    func testOlderHistoryAnchorEndsWhenTheTabIsLeft() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        HistoryRequestProtocol.handler = { _ in (200, try self.session(values: [1, 2], older: false)) }
        await model.loadOlderMessages()
        XCTAssertEqual(model.historyPrependAnchor, messageID(3))
        model.setAppActive(false)
        HistoryRequestProtocol.handler = { _ in throw URLError(.timedOut) }
        await model.selectSession("00000000-0000-0000-0000-000000000002")
        XCTAssertNil(model.historyPrependAnchor, "Another tab never inherits the anchor")
        await model.selectSession(id)
        XCTAssertEqual(model.selectedSession?.transcript.count, 4, "The tab reopens with the history it loaded")
        XCTAssertNil(model.historyPrependAnchor, "and follows its latest message again")
    }

    func testOlderHistoryFailureAndServerSwitchDoNotMixTranscripts() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        HistoryRequestProtocol.handler = { _ in
            (409, Data(#"{"error":"History changed"}"#.utf8))
        }
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)
        XCTAssertNotNil(model.olderHistoryError)
        XCTAssertFalse(model.isLoadingHistory)
        model.setAppActive(false)
        let switched = await model.configure(url: "https://other.example", pairingToken: "other-token", tailscaleOnly: true)
        XCTAssertTrue(switched)
        XCTAssertNil(model.selectedSession)
        XCTAssertNil(model.detailError)
        XCTAssertTrue(model.olderHistoryFailures.isEmpty, "Switching servers clears paused history")
        HistoryRequestProtocol.handler = { _ in throw URLError(.timedOut) }
        await model.selectSession(id)
        XCTAssertNil(model.selectedSession, "Never show another server's cached conversation")
    }

    func testExplicitFullMessageDownloadDoesNotBlockLightweightRefresh() async throws {
        let model = try await model()
        var release: CheckedContinuation<Void, Never>?
        var lists = 0
        HistoryRequestProtocol.handler = { request in
            if request.url!.path.contains("/messages/") {
                XCTAssertEqual(request.timeoutInterval, CantripRemoteAPI.Limits.contentStall)
                await withCheckedContinuation { release = $0 }
                return (200, try JSONSerialization.data(withJSONObject: [
                    "message": ["id": self.messageID(4), "role": "assistant",
                                "text": "Full response", "thinking": "", "activities": []]
                ]))
            }
            let list = request.url!.path == "/api/v1/sessions"
            if list { lists += 1 }
            return (200, try self.session(list: list))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let download = Task { try await model.fullMessage(sessionID: id, messageID: messageID(4)) }
        for _ in 0..<100 {
            if release != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(release)
        let before = lists
        await model.refreshNow()
        XCTAssertEqual(lists, before + 1)
        XCTAssertTrue(model.isConnected)
        release?.resume()
        let message = try await download.value
        XCTAssertEqual(message.text, "Full response")
    }

    func testCachedSelectionAndMissedWindowNeverInventHistoryContinuity() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { _ in (200, try self.session()) }
        await model.selectSession(id)
        HistoryRequestProtocol.handler = { _ in throw URLError(.timedOut) }
        await model.selectSession("00000000-0000-0000-0000-000000000002")
        await model.selectSession(id)
        XCTAssertEqual(model.selectedSession?.transcript.count, 2, "A failed revisit keeps cached history")
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "gap", values: [10, 11], list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        for _ in 0..<200 {
            if model.selectedSession?.historyRevision == "gap", !model.isRefreshing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.selectedSession?.transcript.map(\.text), ["Reply 10", "Reply 11"])
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, true,
                       "A missed window must be filled by paging, not concatenated across a gap")
    }

    func testUnattendedHistoryStaysBoundedUntilExplicitlyExpanded() async throws {
        let model = try await model()
        var step = 0
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r\(step)", values: Array((step * 20)..<(step * 20 + 30)),
                                  list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        for next in 1...7 {
            step = next
            await model.refreshNow()
        }
        XCTAssertEqual(model.selectedSession?.transcript.count, 120)
        XCTAssertEqual(model.selectedSession?.transcript.first?.id, messageID(50))
        HistoryRequestProtocol.handler = { _ in
            (200, try self.session(revision: "r7", values: Array(40..<50)))
        }
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.count, 130,
                       "Only explicit older-history loading expands the rolling memory window")
    }

    func testRollingHistoryRetainsPromptAtBoundaryAndPagesBeforeIt() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: Array(0..<122),
                                  list: request.url!.path == "/api/v1/sessions", prompts: [0, 1, 2, 4]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.count, 121)
        XCTAssertEqual(model.selectedSession?.transcript.first?.id, messageID(1))
        XCTAssertEqual(model.selectedSession?.transcript.first?.role, "user")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, true)

        HistoryRequestProtocol.handler = { request in
            XCTAssertTrue(request.url!.query!.contains("before=\(self.messageID(1))"))
            return (200, try self.session(values: [0], older: false, prompts: [0]))
        }
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<122).map(messageID))
        XCTAssertEqual(model.historyPrependAnchor, messageID(1))
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)

        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r2", values: Array(4..<124),
                                  list: request.url!.path == "/api/v1/sessions", prompts: [4]))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<124).map(messageID),
                       "Refreshing must preserve explicitly loaded prompts and their responses")
    }

    func testSingleLongTurnAndResetKeepPromptWithoutInventingOlderHistory() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: Array(0..<130), older: false,
                                  list: request.url!.path == "/api/v1/sessions", prompts: [0]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.count, 130)
        XCTAssertEqual(model.selectedSession?.transcript.first?.role, "user")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)

        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "reset", start: "new", values: [200, 201],
                                  older: false, list: request.url!.path == "/api/v1/sessions",
                                  prompts: [200]))
        }
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [200, 201].map(messageID))
        XCTAssertEqual(model.selectedSession?.transcript.first?.role, "user")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
    }

    func testAutomaticHistoryLoadsWholePagesUntilTheStartOfHistory() async throws {
        let model = try await model()
        var olderReads = 0
        let prompts = Set(stride(from: 0, through: 30, by: 2))
        HistoryRequestProtocol.handler = { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if let before = items.first(where: { $0.name == "before" })?.value {
                olderReads += 1
                XCTAssertEqual(before, self.messageID(olderReads == 1 ? 26 : 10))
                return (200, try self.session(values: Array((olderReads == 1 ? 10 : 0)..<(olderReads == 1 ? 26 : 10)),
                                              older: olderReads == 1, prompts: prompts))
            }
            return (200, try self.session(values: Array(26..<32),
                                          list: request.url!.path == "/api/v1/sessions", prompts: prompts))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertTrue(model.canAutomaticallyLoadHistory)
        XCTAssertEqual(olderReads, 0, "Opening a conversation never prefetches history")
        await model.loadOlderMessages(automatically: true)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (10..<32).map(messageID),
                       "A whole page is kept, with no ten-exchange cutoff")
        XCTAssertEqual(model.historyPrependAnchor, messageID(26))
        XCTAssertTrue(model.canAutomaticallyLoadHistory, "Automatic loading continues past ten exchanges")
        await model.refreshNow()
        await model.loadOlderMessages(automatically: true)
        XCTAssertEqual(olderReads, 2)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<32).map(messageID))
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
        model.requestOlderMessages()
        await model.loadOlderMessages(automatically: true)
        XCTAssertEqual(olderReads, 2, "Nothing is requested once the start of history is reached")
    }

    func testAutomaticHistoryKeepsLoadingWellBeyondTheOldTenGroupBoundary() async throws {
        let model = try await model()
        var reads = 0
        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                reads += 1
                let start = 3000 - reads * 150
                return (200, try self.session(values: Array(start..<(start + 150)), older: reads < 14,
                                              prompts: [start]))
            }
            return (200, try self.session(values: [3000, 3001],
                                          list: request.url!.path == "/api/v1/sessions", prompts: [3000]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        for _ in 0..<20 { await model.loadOlderMessages(automatically: true) }
        XCTAssertEqual(reads, 14)
        XCTAssertEqual(model.selectedSession?.transcript.count, 2 + 14 * 150,
                       "Whole groups remain intact even beyond the rolling message window")
        XCTAssertEqual(model.selectedSession?.transcript.first?.role, "user")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
    }

    func testInitialPageKeepsThreeExchangesAndResetRestoresAutomaticLoading() async throws {
        let model = try await model()
        var reset = false
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: reset ? "r2" : "r1", start: reset ? "new" : "start",
                                  values: reset ? [40, 41] : Array(0..<32),
                                  older: reset, list: request.url!.path == "/api/v1/sessions",
                                  prompts: reset ? [40] : Set(stride(from: 0, through: 30, by: 2))))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (26..<32).map(messageID))
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, true)
        XCTAssertTrue(model.canAutomaticallyLoadHistory)
        reset = true
        await model.refreshNow()
        XCTAssertTrue(model.canAutomaticallyLoadHistory)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [40, 41].map(messageID))
    }

    func testThreeCompleteExchangesExceedLegacyMessageAndByteLimits() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: Array(0..<162), older: false,
                                  list: request.url!.path == "/api/v1/sessions",
                                  fullContent: true, prompts: [0, 2, 4, 156]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let messages = try XCTUnwrap(model.selectedSession?.transcript)
        XCTAssertEqual(messages.map(\.id), (2..<162).map(messageID))
        XCTAssertEqual(messages.filter { $0.role == "user" }.count, 3)
        XCTAssertEqual(messages[1].text, String(repeating: "Reply 3\n", count: 4000))
        XCTAssertEqual(messages[1].thinking, String(repeating: "Reasoning\n", count: 1000))
        XCTAssertEqual(messages[1].activities.count, 60)
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, true)
    }

    func testFollowUpKeepsEveryShownExchangeThroughoutSendAndCompletion() async throws {
        let model = try await model()
        var stage = 0
        var writes = 0
        let prompts: Set<Int> = [0, 2, 4, 6]
        HistoryRequestProtocol.handler = { request in
            let list = request.url!.path == "/api/v1/sessions"
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            if !list {
                XCTAssertEqual(items.first { $0.name == "recentExchanges" }?.value, "3")
            }
            if request.httpMethod == "POST" {
                XCTAssertEqual(request.url!.path, "/api/v1/sessions/\(self.id)/messages")
                writes += 1
                stage = 1
            }
            return (200, try self.session(
                revision: "r\(stage)", values: stage == 0 ? Array(0..<6) : Array(2..<(stage == 1 ? 7 : 8)),
                older: stage > 0, list: list, prompts: prompts, streaming: stage == 1
            ))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        vm.syncRemoteTranscript()
        let previousTurnIDs = Array(vm.turns.suffix(4).map(\.id))
        var publishedPromptCounts: [Int] = []
        let observation = model.$selectedSession.sink { session in
            if let session { publishedPromptCounts.append(session.transcript.filter { $0.role == "user" }.count) }
        }
        defer { observation.cancel() }

        let sent = await vm.sendRemote("Follow-up")
        XCTAssertTrue(sent, model.errorMessage ?? "")
        XCTAssertEqual(writes, 1)
        // The open tab keeps what it showed: its oldest exchange doesn't drop out above a reader.
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<7).map(messageID))
        XCTAssertEqual(vm.turns.filter { $0.role == .user }.count, 4)
        XCTAssertEqual(Array(vm.turns.dropFirst(2).prefix(4).map(\.id)), previousTurnIDs,
                       "Prior exchanges stay mounted when optimistic messages become authoritative")
        stage = 2
        await model.refreshNow()
        vm.syncRemoteTranscript()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<8).map(messageID))
        XCTAssertEqual(vm.turns.count, 8)
        XCTAssertGreaterThanOrEqual(publishedPromptCounts.min() ?? 0, 3)
        XCTAssertEqual(publishedPromptCounts, publishedPromptCounts.sorted(),
                       "Neither acknowledgement nor polling may drop an exchange the tab has shown")
    }

    func testOpenTabKeepsShownMessagesAsNewOnesArrive() async throws {
        let model = try await model()
        var values = Array(0..<6)
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(revision: "r\(values.count)", values: values, older: true,
                                  list: request.url!.path == "/api/v1/sessions", prompts: [0, 2, 4, 6, 8]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<6).map(messageID))
        values = Array(2..<10)
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<10).map(messageID),
                       "Two new exchanges leave the two oldest shown ones in place")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, true)
    }

    func testPollThatFindsNothingNewPublishesNothing() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: Array(0..<6), older: true,
                                  list: request.url!.path == "/api/v1/sessions", prompts: [0, 2, 4]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        await model.refreshNow()
        var changes = 0
        let observation = model.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        await model.refreshNow()
        await model.refreshNow()
        XCTAssertEqual(changes, 0, "an unchanged poll must not redraw the open conversation")
    }

    func testUnpagedLegacyHostKeepsAllExchangesAccessible() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            (200, try self.session(values: Array(0..<12), older: false,
                                  list: request.url!.path == "/api/v1/sessions", legacy: true,
                                  prompts: Set(stride(from: 0, through: 10, by: 2))))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), (0..<12).map(messageID))
        XCTAssertNil(model.selectedSession?.hasOlderMessages)
    }

    func testAutomaticHistoryCoalescesAndFailureRequiresManualRetry() async throws {
        let model = try await model()
        var reads = 0
        var release: CheckedContinuation<Void, Never>?
        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                reads += 1
                if reads == 1 {
                    await withCheckedContinuation { release = $0 }
                    throw URLError(.timedOut)
                }
                return (200, try self.session(values: [1, 2], older: false, prompts: [1]))
            }
            return (200, try self.session(list: request.url!.path == "/api/v1/sessions", prompts: [3]))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let download = Task { await model.loadOlderMessages(automatically: true) }
        for _ in 0..<100 {
            if release != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(release)
        await model.loadOlderMessages(automatically: true)
        XCTAssertEqual(reads, 1)
        model.requestOlderMessages()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(reads, 1, "A page already loading is never requested twice")
        release?.resume()
        await download.value
        XCTAssertNotNil(model.olderHistoryError)
        XCTAssertNil(model.detailError, "The failure shows inline at the top of the transcript")
        XCTAssertTrue(model.isConnected)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
        await model.loadOlderMessages(automatically: true)
        model.requestOlderMessages()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(reads, 1, "A failed page pauses automatic loading until Retry")
        await model.loadOlderMessages()
        XCTAssertEqual(reads, 2)
        XCTAssertNil(model.olderHistoryError)
        XCTAssertEqual(model.selectedSession?.transcript.count, 4)
    }

    func testAutomaticHistoryRejectsNonAdvancingPageAndLoadsLegacyPagesToTheStart() async throws {
        let model = try await model()
        var reads = 0
        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                reads += 1
                return (200, try self.session(values: [3, 4]))
            }
            return (200, try self.session(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        await model.loadOlderMessages(automatically: true)
        XCTAssertNotNil(model.olderHistoryError)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
        XCTAssertEqual(model.selectedSession?.transcript.count, 2)

        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                reads += 1
                return (200, try self.session(start: "legacy", values: [100 - reads], older: reads < 31))
            }
            return (200, try self.session(revision: "r2", start: "legacy",
                                          values: [100, 101],
                                          list: request.url!.path == "/api/v1/sessions"))
        }
        await model.refreshNow()
        XCTAssertNil(model.olderHistoryError, "A reset clears the paused failure")
        for _ in 0..<40 { await model.loadOlderMessages(automatically: true) }
        XCTAssertEqual(reads, 31, "Ungrouped legacy pages also load until the host reports the start")
        XCTAssertEqual(model.selectedSession?.transcript.count, 32)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
    }

    func testExpandedHistoryCollapsesAtBottomIdleAndNeverWhileScrolledUp() async throws {
        let model = try await model()
        let allPrompts = Set(stride(from: 0, to: 200, by: 2))
        HistoryRequestProtocol.handler = { request in
            if request.url!.query?.contains("before=") == true {
                return (200, try self.session(
                    revision: "r1", values: Array(0..<194), older: false, prompts: allPrompts
                ))
            }
            return (200, try self.session(
                revision: "r1", values: Array(194..<200), older: true,
                list: request.url!.path == "/api/v1/sessions", prompts: allPrompts
            ))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.count, 200)
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
        XCTAssertTrue(model.expandedHistory.contains(id))

        // While scrolled up (isAtBottomIdle: false), history MUST never trim.
        XCTAssertFalse(model.collapseExpandedHistoryIfAtBottom(sessionID: id, isAtBottomIdle: false))
        XCTAssertEqual(model.selectedSession?.transcript.count, 200)
        XCTAssertTrue(model.expandedHistory.contains(id))

        // Once back at bottom and scroll is idle, expanded history collapses to the bounded window.
        XCTAssertTrue(model.collapseExpandedHistoryIfAtBottom(sessionID: id, isAtBottomIdle: true))
        XCTAssertFalse(model.expandedHistory.contains(id))
        let collapsed = try XCTUnwrap(model.selectedSession)
        XCTAssertLessThanOrEqual(collapsed.transcript.count, CantripHistoryWindow.maximumShownMessages)
        XCTAssertEqual(collapsed.transcript.first?.role, "user")
        XCTAssertEqual(collapsed.transcript.last?.id, messageID(199))
        XCTAssertEqual(collapsed.hasOlderMessages, true)
    }

    func testExpandedHistoryCollapsesOnSwitchAwayAndSkipsFamiliar() async throws {
        let model = try await model()
        let tabB = "00000000-0000-0000-0000-000000000002"
        let allPrompts = Set(stride(from: 0, to: 40, by: 2))
        HistoryRequestProtocol.handler = { request in
            if request.url!.query?.contains("before=") == true {
                return (200, try self.session(
                    revision: "r1", values: Array(0..<34), older: false, prompts: allPrompts
                ))
            }
            return (200, try self.session(
                revision: "r1", values: Array(34..<40), older: true,
                list: request.url!.path == "/api/v1/sessions", prompts: allPrompts
            ))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.count, 40)
        XCTAssertTrue(model.expandedHistory.contains(id))

        // Leaving the tab trims cached expanded history back to the recent 3 exchanges.
        model.selectedSessionID = tabB
        XCTAssertFalse(model.expandedHistory.contains(id))
        let trimmedTabA = try XCTUnwrap(model.detailCache[id])
        XCTAssertEqual(trimmedTabA.transcript.filter { $0.role == "user" }.count, CantripHistoryWindow.recentExchanges)
        XCTAssertEqual(trimmedTabA.transcript.last?.id, messageID(39))
        XCTAssertEqual(trimmedTabA.hasOlderMessages, true)

        // Familiar sessions are explicitly exempt from both collapse paths.
        let familiarID = CantripFamiliarIdentity.sessionID
        let familiarMsgs: [[String: Any]] = (0..<200).map { value in
            ["id": messageID(value), "role": value.isMultiple(of: 2) ? "user" : "assistant",
             "text": "Familiar msg \(value)", "thinking": "", "activities": []]
        }
        let familiarData = try JSONSerialization.data(withJSONObject: [
            "id": familiarID, "title": "Familiar", "workdir": "/tmp", "isStreaming": false,
            "canResume": false, "councilMode": false, "queuedCount": 0,
            "supportsAutoDelivery": true, "supportsPagedHistory": true,
            "hasOlderMessages": false, "isFamiliar": true, "messages": familiarMsgs,
        ])
        let familiarSession = try JSONDecoder().decode(CantripRemoteSession.self, from: familiarData)
        model.detailCache[familiarID] = familiarSession
        model.selectedSessionID = familiarID
        model.selectedSession = familiarSession
        model.expandedHistory.insert(familiarID)

        XCTAssertFalse(model.collapseExpandedHistoryIfAtBottom(sessionID: familiarID, isAtBottomIdle: true))
        XCTAssertTrue(model.expandedHistory.contains(familiarID))
        XCTAssertEqual(model.selectedSession?.transcript.count, 200)

        model.selectedSessionID = tabB
        XCTAssertTrue(model.expandedHistory.contains(familiarID), "Switch-away must not collapse Familiar")
        XCTAssertEqual(model.detailCache[familiarID]?.transcript.count, 200)
    }

    func testSidebarSessionsStayMetadataOnlyAcrossHydrationHistorySSEAndActions() async throws {
        let model = try await model()
        HistoryRequestProtocol.handler = { request in
            if request.url!.query?.contains("before=") == true {
                return (200, try self.session(revision: "r1", values: Array(0..<10), older: false))
            }
            if request.httpMethod == "PATCH" {
                return (200, try self.session(revision: "r2", values: Array(10..<20), older: true, title: "Renamed"))
            }
            // Simulate a server response that includes messages on both list and detail endpoints.
            return (200, try self.session(
                revision: "r1", values: Array(10..<20), older: true,
                list: request.url!.path == "/api/v1/sessions", title: "Tab"
            ))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)

        XCTAssertEqual(model.selectedSession?.transcript.count, 10)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertNil(model.sessions[0].messages, "sessions[] must stay metadata-only after hydration")

        await model.loadOlderMessages()
        XCTAssertEqual(model.selectedSession?.transcript.count, 20)
        XCTAssertNil(model.sessions[0].messages, "sessions[] must stay metadata-only after loadOlderMessages")

        // SSE status transition triggers sidebar mutation; messages must remain stripped.
        model.applySSEEvent(
            .turnComplete(
                id: "evt-1",
                .init(
                    sessionID: id,
                    messageID: messageID(19),
                    outcome: "completed",
                    isStreaming: false,
                    queuedCount: 1,
                    historyRevision: "r2"
                )
            ),
            expectedSessionID: id
        )
        XCTAssertNil(model.sessions[0].messages, "sessions[] must stay metadata-only after SSE mutations")

        // Direct updateListedSession (used by actions & outbox) must strip messages too.
        let hydrated = try XCTUnwrap(model.selectedSession)
        XCTAssertNotNil(hydrated.messages)
        model.updateListedSession(hydrated)
        XCTAssertNil(model.sessions[0].messages, "updateListedSession must strip messages")
    }

#if os(iOS)
    func testMappedTranscriptAutomaticallyLoadsAndPreservesReadingPosition() async throws {
        let model = try await model()
        var release: CheckedContinuation<Void, Never>?
        let prompts = Set(stride(from: 0, through: 30, by: 2))
        HistoryRequestProtocol.handler = { request in
            if request.url!.query!.contains("before=") {
                await withCheckedContinuation { release = $0 }
                return (200, try self.session(values: Array(0..<28), older: false, prompts: prompts))
            }
            return (200, try self.session(values: [28, 29, 30, 31],
                                          list: request.url!.path == "/api/v1/sessions", prompts: prompts))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        vm.syncRemoteTranscript()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: HistoryTranscriptHarness(remote: model, vm: vm))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; release?.resume() }
        func scrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(300))
        let scroll = try XCTUnwrap(scrollView(in: controller.view))
        XCTAssertNil(release, "Initial rendering does not fetch history")
        scroll.setContentOffset(CGPoint(x: 0, y: 240), animated: false)
        try await Task.sleep(for: .milliseconds(100))
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        try await Task.sleep(for: .milliseconds(100))
        scroll.setContentOffset(CGPoint(x: 0, y: 60), animated: false)
        for _ in 0..<100 {
            if release != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(release)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(200))
        let offset = scroll.contentOffset.y
        let height = scroll.contentSize.height
        release?.resume()
        release = nil
        try await Task.sleep(for: .milliseconds(500))
        controller.view.layoutIfNeeded()
        XCTAssertEqual(vm.turns.count, 32)
        XCTAssertFalse(model.canAutomaticallyLoadHistory)
        XCTAssertEqual(scroll.contentOffset.y, offset + scroll.contentSize.height - height, accuracy: 3,
                       "Mapped turns and changing pagination controls preserve the same reading position")
    }
#endif

    private func childCardMessage(
        id: String, childID: String, state: String, statusLine: String, actions: [String]
    ) -> [String: Any] {
        [
            "id": id, "role": "assistant", "text": "Child tab: \(statusLine)",
            "thinking": "", "activities": [],
            "childResult": [
                "id": childID, "parentID": self.id, "title": "Specialist Agents",
                "prompt": "Build specialist agents", "parentTitle": "Tab",
                "state": state, "statusLine": statusLine, "summary": "Summary",
                "replies": [], "files": [], "added": 0, "removed": 0,
                "conflictFiles": [], "cleanFileCount": 0, "actions": actions,
                "createdAt": 1, "updatedAt": 2,
            ] as [String: Any],
        ]
    }

    private func rawSession(revision: String, messages: [[String: Any]], older: Bool = true, list: Bool = false) throws -> Data {
        var session: [String: Any] = [
            "id": id, "title": "Tab", "workdir": "/tmp", "isStreaming": false,
            "canResume": false, "councilMode": false, "queuedCount": 0,
            "supportsAutoDelivery": true, "supportsPagedHistory": true,
            "historyRevision": revision,
        ]
        if !list {
            session["historyStartID"] = "start"
            session["hasOlderMessages"] = older
            session["messages"] = messages
        }
        return try JSONSerialization.data(withJSONObject: list ? ["sessions": [session]] : ["session": session])
    }

    func testMovedChildTabCardDeduplicatesStalePrefixAndUpdatesChatViewModel() async throws {
        let model = try await model()
        let childID = "E5B9B718-6459-4085-9344-FED37EA120F0"
        let cardID = messageID(2)
        let u1: [String: Any] = ["id": messageID(1), "role": "user", "text": "First", "thinking": "", "activities": []]
        let u2: [String: Any] = ["id": messageID(3), "role": "user", "text": "Second", "thinking": "", "activities": []]
        let a2: [String: Any] = ["id": messageID(4), "role": "assistant", "text": "Done", "thinking": "", "activities": []]
        let staleCard = childCardMessage(
            id: cardID, childID: childID, state: "finished",
            statusLine: "Waiting: pre-merge check failed", actions: ["retry", "discard", "open"]
        )
        let mergedCard = childCardMessage(
            id: cardID, childID: childID, state: "merged",
            statusLine: "Merged into main · 60 files +9897 −272", actions: ["open"]
        )

        var merged = false
        HistoryRequestProtocol.handler = { request in
            let list = request.url!.path == "/api/v1/sessions"
            let msgs = merged ? [u2, a2, mergedCard] : [u1, staleCard, u2, a2]
            return (200, try self.rawSession(revision: merged ? "r2" : "r1", messages: msgs, older: true, list: list))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        let env = HermesEnv()
        env.select(.cantrip)
        let vm = ChatViewModel(env: env, remote: model, voice: VoiceController())
        vm.syncRemoteTranscript()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [messageID(1), cardID, messageID(3), messageID(4)])

        // Child merges and moves to the end with the same message ID; incoming page starts at u2.
        merged = true
        await model.refreshNow()
        vm.syncRemoteTranscript()

        let transcript = try XCTUnwrap(model.selectedSession?.transcript)
        XCTAssertEqual(transcript.map(\.id), [messageID(1), messageID(3), messageID(4), cardID],
                       "Moved child card must not leave a stale duplicate copy in the cached prefix")
        XCTAssertEqual(transcript.filter { $0.id == cardID }.count, 1)
        XCTAssertEqual(transcript.last?.childResult?.state, .merged)
        XCTAssertEqual(transcript.last?.childResult?.actions, ["open"])

        let cardTurnID = try XCTUnwrap(vm.turnID(forRemoteMessageID: cardID))
        let resolved = try XCTUnwrap(vm.remoteMessage(for: cardTurnID))
        XCTAssertEqual(resolved.childResult?.state, .merged,
                       "ChatViewModel must resolve the moved card to its latest merged state")
    }

    func testFailedChildActionReconcilesStaleCardFromMac() async throws {
        let model = try await model()
        let childID = "E5B9B718-6459-4085-9344-FED37EA120F0"
        let cardID = messageID(2)
        let u1: [String: Any] = ["id": messageID(1), "role": "user", "text": "First", "thinking": "", "activities": []]
        let staleCard = childCardMessage(
            id: cardID, childID: childID, state: "finished",
            statusLine: "Waiting: pre-merge check failed", actions: ["retry", "discard", "open"]
        )
        let mergedCard = childCardMessage(
            id: cardID, childID: childID, state: "merged",
            statusLine: "Merged into main · 60 files +9897 −272", actions: ["open"]
        )

        var serverMerged = false
        HistoryRequestProtocol.handler = { request in
            if request.httpMethod == "POST", request.url!.path.hasSuffix("/children/\(childID)/retry") {
                serverMerged = true
                return (409, Data(#"{"error":"Already merged into main. Refresh and try again."}"#.utf8))
            }
            let list = request.url!.path == "/api/v1/sessions"
            let msgs = serverMerged ? [u1, mergedCard] : [u1, staleCard]
            return (200, try self.rawSession(revision: serverMerged ? "r2" : "r1", messages: msgs, older: false, list: list))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.last?.childResult?.state, .finished)

        let ok = await model.performChildAction("retry", childID: childID, parentID: id)
        XCTAssertFalse(ok)
        XCTAssertTrue(model.errorMessage?.contains("Already merged into main. Refresh and try again.") == true,
                      model.errorMessage ?? "Expected 409 conflict message")
        XCTAssertEqual(model.selectedSession?.transcript.last?.childResult?.state, .merged,
                       "A 409 on a stale child action must immediately reconcile the card from the Mac")
    }

    func testPreviousMessageIDStitchesOversizedReplyAndRollingHistoryTrim() async throws {
        let model = try await model()
        let u1: [String: Any] = ["id": messageID(1), "role": "user", "text": "Turn 1", "thinking": "", "activities": []]
        let a1: [String: Any] = ["id": messageID(2), "role": "assistant", "text": "Reply 1", "thinking": "", "activities": []]
        let u2: [String: Any] = ["id": messageID(3), "role": "user", "text": "Turn 2", "thinking": "", "activities": []]
        let a2Huge: [String: Any] = ["id": messageID(4), "role": "assistant", "text": "Oversized reply >128KB", "thinking": "", "activities": []]
        let u3: [String: Any] = ["id": messageID(5), "role": "user", "text": "Turn 3", "thinking": "", "activities": []]
        let a3: [String: Any] = ["id": messageID(6), "role": "assistant", "text": "Reply 3", "thinking": "", "activities": []]
        let u4: [String: Any] = ["id": messageID(7), "role": "user", "text": "Turn 4", "thinking": "", "activities": []]
        let a4: [String: Any] = ["id": messageID(8), "role": "assistant", "text": "Reply 4", "thinking": "", "activities": []]

        enum Phase { case initial, oversizedDrop, rollingTrim, genuineReset }
        var phase = Phase.initial

        func makeResponse(list: Bool) throws -> Data {
            var session: [String: Any] = [
                "id": id, "title": "Tab", "workdir": "/tmp", "isStreaming": false,
                "canResume": false, "councilMode": false, "queuedCount": 0,
                "supportsAutoDelivery": true, "supportsPagedHistory": true,
            ]
            switch phase {
            case .initial:
                session["historyRevision"] = "r1"
                if !list {
                    session["historyStartID"] = messageID(1)
                    session["hasOlderMessages"] = false
                    session["messages"] = [u1, a1, u2, a2Huge]
                }
            case .oversizedDrop:
                // Host dropped [u1, a1, u2, a2Huge] because a2Huge > 128 KB and returned only [u3, a3]
                // with previousMessageID pointing at a2Huge (zero overlap on u3.id).
                session["historyRevision"] = "r2"
                if !list {
                    session["historyStartID"] = messageID(1)
                    session["hasOlderMessages"] = true
                    session["previousMessageID"] = messageID(4)
                    session["messages"] = [u3, a3]
                }
            case .rollingTrim:
                // Host trimmed oldest exchange [u1, a1] so historyStartID shifted to u2 while appending [u4, a4].
                session["historyRevision"] = "r3"
                if !list {
                    session["historyStartID"] = messageID(3)
                    session["hasOlderMessages"] = true
                    session["previousMessageID"] = messageID(6)
                    session["messages"] = [u4, a4]
                }
            case .genuineReset:
                session["historyRevision"] = "r4"
                if !list {
                    session["historyStartID"] = messageID(99)
                    session["hasOlderMessages"] = false
                    session["messages"] = [["id": messageID(99), "role": "user", "text": "Fresh", "thinking": "", "activities": []]]
                }
            }
            return try JSONSerialization.data(withJSONObject: list ? ["sessions": [session]] : ["session": session])
        }

        HistoryRequestProtocol.handler = { request in
            (200, try makeResponse(list: request.url!.path == "/api/v1/sessions"))
        }
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [messageID(1), messageID(2), messageID(3), messageID(4)])

        // 1. Oversized drop: stitches via previousMessageID instead of wiping visible history.
        phase = .oversizedDrop
        await model.refreshNow()
        XCTAssertEqual(
            model.selectedSession?.transcript.map(\.id),
            [messageID(1), messageID(2), messageID(3), messageID(4), messageID(5), messageID(6)],
            "previousMessageID bridge must keep all previously visible messages when server drops oversized reply"
        )
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false,
                       "Original hasOlderMessages=false must be preserved when stitching onto index 0")

        // 2. Rolling oldest-message trim: keeps [u2..a4] instead of wiping everything on historyStartID shift.
        phase = .rollingTrim
        await model.refreshNow()
        XCTAssertEqual(
            model.selectedSession?.transcript.map(\.id),
            [messageID(3), messageID(4), messageID(5), messageID(6), messageID(7), messageID(8)],
            "Rolling historyStartID shift must retain the overlapping suffix and append new turns"
        )
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)

        // 3. Genuine reset with unrelated historyStartID and no previousMessageID replaces transcript cleanly.
        phase = .genuineReset
        await model.refreshNow()
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [messageID(99)])
    }

    func testDeltaTranscriptSyncSendsAfterMessageIDMergesTailUpdatesDeletesAndLegacyHosts() async throws {
        let model = try await model()
        let u1: [String: Any] = ["id": messageID(1), "role": "user", "text": "Turn 1", "thinking": "", "activities": []]
        let a1: [String: Any] = ["id": messageID(2), "role": "assistant", "text": "Reply 1", "thinking": "", "activities": []]
        let u2: [String: Any] = ["id": messageID(3), "role": "user", "text": "Turn 2", "thinking": "", "activities": []]
        let a2v1: [String: Any] = ["id": messageID(4), "role": "assistant", "text": "Streaming…", "thinking": "", "activities": []]
        let a2v2: [String: Any] = ["id": messageID(4), "role": "assistant", "text": "Streaming complete!", "thinking": "", "activities": []]
        let u3: [String: Any] = ["id": messageID(5), "role": "user", "text": "Turn 3", "thinking": "", "activities": []]
        let a3: [String: Any] = ["id": messageID(6), "role": "assistant", "text": "Reply 3", "thinking": "", "activities": []]

        enum Stage { case initial, streamingTailDelta, appendedWithDeleteDelta, legacyHostIgnoresDelta }
        var stage = Stage.initial
        var observedAfterIDs: [String?] = []

        HistoryRequestProtocol.handler = { request in
            let isList = request.url!.path == "/api/v1/sessions"
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if !isList {
                observedAfterIDs.append(items.first(where: { $0.name == "afterMessageID" })?.value)
            }
            var session: [String: Any] = [
                "id": self.id, "title": "Tab", "workdir": "/tmp",
                "isStreaming": stage == .streamingTailDelta,
                "canResume": false, "councilMode": false, "queuedCount": 0,
                "supportsAutoDelivery": true, "supportsPagedHistory": true,
            ]
            switch stage {
            case .initial:
                session["historyRevision"] = "r1"
                if !isList {
                    session["historyStartID"] = self.messageID(1)
                    session["hasOlderMessages"] = false
                    session["messages"] = [u1, a1, u2, a2v1]
                }
            case .streamingTailDelta:
                session["historyRevision"] = "r2"
                if !isList {
                    session["historyStartID"] = self.messageID(1)
                    session["hasOlderMessages"] = true
                    session["isDelta"] = true
                    session["deltaAnchorID"] = self.messageID(4)
                    session["previousMessageID"] = self.messageID(3)
                    session["messages"] = [a2v2]
                }
            case .appendedWithDeleteDelta:
                // Host deleted [u1, a1] and appended [u3, a3] while sending only the delta from a2v2 onward.
                session["historyRevision"] = "r3"
                if !isList {
                    session["historyStartID"] = self.messageID(3)
                    session["hasOlderMessages"] = true
                    session["isDelta"] = true
                    session["deltaAnchorID"] = self.messageID(4)
                    session["previousMessageID"] = self.messageID(3)
                    session["deletedMessageIDs"] = [self.messageID(1), self.messageID(2)]
                    session["messages"] = [a2v2, u3, a3]
                }
            case .legacyHostIgnoresDelta:
                // Older host ignores ?afterMessageID= and sends full recent exchanges without isDelta.
                session["historyRevision"] = "r4"
                if !isList {
                    session["historyStartID"] = self.messageID(3)
                    session["hasOlderMessages"] = false
                    session["messages"] = [u2, a2v2, u3, a3]
                }
            }
            return (200, try JSONSerialization.data(withJSONObject: isList ? ["sessions": [session]] : ["session": session]))
        }

        // 1. Cold initial load omits afterMessageID.
        model.setAppActive(true)
        try await waitForRefresh(model)
        XCTAssertEqual(observedAfterIDs.last ?? nil, nil)
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [1, 2, 3, 4].map(messageID))

        // 2. Streaming tail update sends afterMessageID=msg4 and merges only [a2v2] cleanly, preserving hasOlderMessages=false.
        stage = .streamingTailDelta
        await model.refreshNow()
        XCTAssertEqual(observedAfterIDs.last ?? nil, messageID(4))
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [1, 2, 3, 4].map(messageID))
        XCTAssertEqual(model.selectedSession?.transcript.last?.text, "Streaming complete!")
        XCTAssertEqual(model.selectedSession?.hasOlderMessages, false)
        XCTAssertNil(model.selectedSession?.isDelta, "Cached session must clear transient delta marker")

        // 3. Delta with appended turns + deletedMessageIDs removes [1, 2] and appends [5, 6] without duplicates.
        stage = .appendedWithDeleteDelta
        await model.refreshNow()
        XCTAssertEqual(observedAfterIDs.last ?? nil, messageID(4))
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [3, 4, 5, 6].map(messageID))

        // 4. Older host ignoring ?afterMessageID= still merges full response seamlessly.
        stage = .legacyHostIgnoresDelta
        await model.refreshNow()
        XCTAssertEqual(observedAfterIDs.last ?? nil, messageID(6))
        XCTAssertEqual(model.selectedSession?.transcript.map(\.id), [3, 4, 5, 6].map(messageID))
    }
}
