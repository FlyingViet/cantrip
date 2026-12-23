import Foundation
import XCTest
@testable import Hermes

/// The same turn on the Mac and on another device, as this client shows it (docs/distributed-control-plane.md, section 16,
/// phase 2, items 1 and 7). ClusterTwoDevicesXCTests records the frames and checks that a host still sends them.
/// Compiled for the iPhone, iPad and Duo app and for the Mac's Home window.
@MainActor
final class CantripClusterStreamTests: XCTestCase {
    private struct Shown: Equatable { var working: Bool, status: String?, messages: [String], timeline: [String] }

    private func recorded(_ name: String) throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/\(name).json"))) as? [String: Any])
    }
    private func session(_ json: Any?) throws -> CantripRemoteSession {
        try JSONDecoder().decode(CantripSessionResponse.self, from: JSONSerialization.data(withJSONObject: ["session": try XCTUnwrap(json)])).session
    }
    /// Through the client's own parser, line by line as they arrive.
    private func events(_ json: Any?) throws -> [CantripSSEEvent] {
        var parser = CantripSSEParser()
        return try XCTUnwrap(json as? [[String: Any]]).compactMap { frame in
            if let id = frame["id"] as? String { XCTAssertNil(parser.feedLine("id: \(id)")) }
            XCTAssertNil(parser.feedLine("event: \(try XCTUnwrap(frame["event"] as? String))"))
            XCTAssertNil(parser.feedLine("data: " + String(decoding: try JSONSerialization.data(withJSONObject: XCTUnwrap(frame["data"])), as: UTF8.self)))
            return parser.feedLine("")
        }
    }
    private func model() throws -> CantripRemoteModel {
        let suite = "CantripClusterStreamTests.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return CantripRemoteModel(servers: ServerProfiles(kind: .cantrip, defaults: defaults, credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })))
    }
    /// Without what differs between two runs: IDs and times.
    private func shown(_ model: CantripRemoteModel, _ id: String) throws -> Shown {
        let tab = try XCTUnwrap(model.detailCache[id])
        return Shown(working: tab.isStreaming, status: tab.status,
                     messages: tab.transcript.map { m in "\(m.role): \(m.text) | \((m.reasoning ?? []).map(\.title)) | \(m.activities.map { "\($0.title) \($0.toolName) \($0.state)" })" },
                     timeline: tab.transcript.flatMap { $0.activityTimeline ?? [] }.map { "\($0.kind) \($0.title) \($0.state)" })
    }

    func testATurnOnAnotherDeviceShowsWhatATurnOnTheMacShows() throws {
        let turn = try recorded("client-turn")
        func replay(_ side: String, dropping lost: Int? = nil) throws -> (live: [Shown], after: Shown, device: String?) {
            let run = try XCTUnwrap(turn[side] as? [String: Any]), model = try model(), after = try session(run["after"])
            model.selectedSessionID = after.id
            // The message is on screen when its reply streams: the client asks for the tab once it is sent.
            var start = try XCTUnwrap(run["after"] as? [String: Any]), messages = try XCTUnwrap(start["messages"] as? [[String: Any]])
            messages[messages.count - 1].merge(["text": "", "thinking": "", "activities": [Any]()]) { $1 }
            for key in ["completedAt", "reasoning", "activityTimeline"] { messages[messages.count - 1][key] = nil }
            (start["messages"], start["isStreaming"], start["latestSeq"]) = (messages, true, (run["before"] as? [String: Any])?["latestSeq"])
            model.apply(try session(start))
            var live: [Shown] = []
            for (index, event) in try events(run["frames"]).enumerated() where index != lost {
                model.applySSEEvent(event, expectedSessionID: after.id)
                live.append(try shown(model, after.id))
            }
            model.apply(after)
            return (live, try shown(model, after.id), model.detailCache[after.id]?.device?.name)
        }
        let here = try replay("local"), there = try replay("remote")
        XCTAssertEqual(there.live, here.live, "after every frame")
        XCTAssertEqual(there.after, here.after)
        XCTAssertEqual(here.live.last?.messages.last, "assistant: The notes say: remember app. All done. | [\"Looking at the folder\"] | [\"Read the notes Bash succeeded\"]")
        XCTAssertEqual(here.live.last?.working, false)
        XCTAssertNil(here.device)
        XCTAssertEqual(there.device, "desk-b")
        // Control: one lost step shows.
        XCTAssertNotEqual(try replay("remote", dropping: 4).live.last, here.live.last)
        print("CLIENT turn: \(here.live.count) frames, the same after each on both devices")
    }

    func testNothingThatOnlyALostDeviceHadStaysOnScreen() throws {
        let lost = try recorded("client-lost"), model = try model(), final = try session(lost["after"]), id = final.id
        model.selectedSessionID = id
        model.apply(try session(lost["before"]))
        model.apply(try session(lost["during"]))
        let seen = try XCTUnwrap(try shown(model, id).messages.last)
        XCTAssertTrue(seen.contains("Step 2 Bash succeeded"), "control: it saw a step that no copy has: \(seen)")
        for event in try events(lost["afterLoss"]) { model.applySSEEvent(event, expectedSessionID: id) }
        XCTAssertNotNil(model.sseResyncBuffers[id], "it asks for the tab once")
        model.apply(try session(lost["answer"]))
        model.finishSSEResync(for: id)
        let got = try shown(model, id)
        XCTAssertFalse(got.messages.contains(seen))
        XCTAssertEqual(model.detailCache[id]?.transcript.map(\.id), final.transcript.map(\.id), "each message once, in order")
        let fresh = try self.model()
        fresh.selectedSessionID = id
        fresh.apply(final)
        XCTAssertEqual(got.messages, try shown(fresh, id).messages)
        XCTAssertEqual(got.messages.last?.hasPrefix("assistant: All six steps are done."), true)
        XCTAssertFalse(got.working)
    }
}
