import CantripCluster
import XCTest
@testable import Cantrip

/// Phase 3 item 5 over HTTP: a client signs in on both devices with its own key, and a removal ends all of it at once.
@MainActor
final class ClusterClientsTwoDevicesXCTests: TwoDevicesTestCase {
    private func ask(_ base: String, _ method: String, _ path: String, _ body: [String: Any]? = nil, bearer: String = "") async throws -> (status: Int, json: [String: Any], coordinator: String?) {
        var r = URLRequest(url: URL(string: "\(base)/api/v1/\(path)")!, timeoutInterval: 20)
        r.httpMethod = method
        if !bearer.isEmpty { r.setValue("Bearer \(bearer)", forHTTPHeaderField: "authorization") }
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body); r.setValue("application/json", forHTTPHeaderField: "content-type") }
        let (data, response) = try await URLSession.shared.data(for: r), http = response as! HTTPURLResponse
        return (http.statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:], http.value(forHTTPHeaderField: "X-Cantrip-Coordinator"))
    }

    private func signIn(_ app: ClientApp, _ base: String) async throws -> String? {
        let c = try await ask(base, "POST", "clients/challenge", [:])
        return try await ask(base, "POST", "clients/session", try app.session(c.json)).json["pass"] as? String
    }

    private func enroll(_ app: ClientApp, _ base: String) async throws {
        let c = try await ask(base, "POST", "clients/challenge", [:])
        XCTAssertEqual(c.status, 200)
        let refused = try await ask(base, "POST", "clients", try app.enrolment(c.json))
        XCTAssertEqual(refused.status, 401, "not without the pairing token")
        let done = try await ask(base, "POST", "clients", try app.enrolment(c.json), bearer: device.token)
        XCTAssertEqual(done.status, 200, "\(done.json)")
    }

    /// A client's request for a tab on desk-b goes through desk-a, which says for whom; desk-b takes none without that.
    func testAForwardedRequestNeedsAPairedClient() async throws {
        let a = "http://127.0.0.1:\(device.port)", app = ClientApp(name: "Tablet")
        try await enroll(app, a)
        let signedIn = try await signIn(app, a), pass = try XCTUnwrap(signedIn)
        let folder = dir.appendingPathComponent("a/projects/forwarded")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for arguments in [["init", "-q", "-b", "main"], ["commit", "-qm", "first", "--allow-empty"]] { _ = try ClusterWorkspace.git(folder.path, arguments) }
        let tab = try device.tab(in: folder), path = "sessions/\(tab.id.uuidString)"
        let moved = try await ask(a, "POST", "\(path)/placement", ["deviceID": other], bearer: pass)
        XCTAssertEqual(moved.status, 202, "\(moved.json)")
        try await wait("the tab on desk-b") { TabPlacements.away(tab.id)?.deviceID == self.other && TabPlacements.blocked("POST", "/api/v1/\(path)/messages") == nil }
        try await wait("its answer") { try await self.ask(a, "GET", path, bearer: pass).status == 200 }
        let byToken = try await ask(a, "GET", path, bearer: device.token)
        XCTAssertEqual(byToken.status, 200)

        final class Said: @unchecked Sendable { private let lock = NSLock(); private var chunk: ClusterRelay.Chunk?; func set(_ c: ClusterRelay.Chunk) { lock.withLock { chunk = c } }; var now: ClusterRelay.Chunk? { lock.withLock { chunk } } }
        func forwarded(_ client: Any?) async throws -> (Int, String) {
            var call: [String: Any] = ["kind": "http", "method": "GET", "target": "/api/v1/\(path)", "headers": [String: String]()]
            call["client"] = client
            let said = Said()
            ClusterRelay.shared.start(other, call) { said.set($0); return true }
            try await wait("an answer") { said.now?.end == true }
            let json = (try? JSONSerialization.jsonObject(with: said.now?.data ?? Data())) as? [String: Any]
            return (said.now?.status ?? 0, json?["code"] as? String ?? "")
        }
        let named = try await forwarded(app.id), missing = try await forwarded(nil), forged = try await forwarded("app:\(String(repeating: "0", count: 32))")
        XCTAssertEqual(named.0, 200)
        XCTAssertEqual([missing.0, forged.0], [403, 403])
        XCTAssertEqual([missing.1, forged.1], ["no-client", "unknown-client"])
        _ = try await SettingsManifest.handle(["action": "cluster.unpair.\(app.id)"], local: true)
        try await wait("desk-b to refuse it", seconds: 20) { try await forwarded(app.id).1 == "revoked" }
        let again = try await ask(a, "GET", path, bearer: device.token)
        XCTAssertEqual(again.status, 200, "others notice nothing")
    }

    func testAClientUsesBothDevicesUntilItIsRemoved() async throws {
        let a = "http://127.0.0.1:\(device.port)", app = ClientApp(name: "Old phone"), kept = ClientApp(name: "Laptop"), old = device.token
        try ClusterHost.shared.withKernel { try $0.requestProbe(self.other) }
        try await wait("its address") { ClusterHost.shared.withKernel { $0.device(self.other).flatMap(Succession.address) } ?? nil != nil }
        let b = try XCTUnwrap(ClusterHost.shared.withKernel { $0.device(self.other).flatMap(Succession.address) } ?? nil)
        // Apps wait for this before they make a key of their own.
        try await wait("the offer in the tab list") { try await self.ask(a, "GET", "sessions", bearer: old).json["clusterClients"] as? Bool == true }
        try await enroll(app, a)
        try await enroll(kept, a)
        var onB: String?
        try await wait("desk-b to know the client", seconds: 20) { onB = try await self.signIn(app, b); return onB != nil }
        let signedInA = try await signIn(app, a), signedInKept = try await signIn(kept, a)
        let onA = try XCTUnwrap(signedInA), passB = try XCTUnwrap(onB), keptA = try XCTUnwrap(signedInKept)
        for (base, pass) in [(a, onA), (b, passB)] {
            let ready = try await ask(base, "GET", "ready", bearer: pass)
            XCTAssertEqual(ready.status, 200)
            XCTAssertTrue(ready.coordinator?.hasPrefix("1;\(me);") == true, "\(ready.coordinator ?? "none")")
            let wrong = try await ask(base, "GET", "ready", bearer: pass + "x")
            XCTAssertEqual(wrong.status, 401)
        }
        // A pass never sees a pairing token: that would outlast its removal.
        let rotate = try await ask(a, "POST", "settings", ["action": "rotatePairingToken"], bearer: onA)
        XCTAssertEqual(rotate.status, 403)
        XCTAssertEqual(device.token, old)

        // A stream of each on desk-a.
        let tab = try device.tab(in: dir)
        device.server.scheduleMVCCPublish()
        try await wait("the tab in the list") { try await self.ask(a, "GET", "sessions/\(tab.id.uuidString)", bearer: onA).status == 200 }
        func stream(_ pass: String) async throws -> Task<Void, Never> {
            var r = URLRequest(url: URL(string: "\(a)/api/v1/sessions/\(tab.id.uuidString)/events")!, timeoutInterval: 120)
            r.setValue("Bearer \(pass)", forHTTPHeaderField: "authorization")
            let (bytes, response) = try await URLSession.shared.bytes(for: r)
            XCTAssertEqual((response as! HTTPURLResponse).statusCode, 200)
            return Task { do { for try await _ in bytes {} } catch {} }
        }
        final class Ended: @unchecked Sendable { private let lock = NSLock(); private var names: Set<String> = []; func add(_ n: String) { lock.withLock { _ = names.insert(n) } }; var all: Set<String> { lock.withLock { names } } }
        let ended = Ended(), lost = try await stream(onA), stays = try await stream(keptA)
        Task { await lost.value; ended.add("lost") }
        Task { await stays.value; ended.add("kept") }

        _ = try await SettingsManifest.handle(["action": "cluster.unpair.\(app.id)"], local: true)
        try await wait("its stream to end", seconds: 5) { ended.all.contains("lost") }
        let gone = try await ask(a, "GET", "ready", bearer: onA), others = try await ask(a, "GET", "ready", bearer: keptA), token = try await ask(a, "GET", "ready", bearer: old)
        XCTAssertEqual([gone.status, others.status, token.status], [401, 200, 401])
        XCTAssertNotEqual(device.token, old)
        let new = try await ask(a, "GET", "ready", bearer: device.token)
        XCTAssertEqual(new.status, 200)
        try await wait("desk-b to refuse it too", seconds: 20) { try await self.ask(b, "GET", "ready", bearer: passB).status == 401 }
        XCTAssertFalse(ended.all.contains("kept"), "the other client noticed nothing")
        stays.cancel()
    }
}
