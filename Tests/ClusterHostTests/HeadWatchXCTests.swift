import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// The main device goes quiet and a member alerts the owner's phone in its place: a real coordinator, a real member on a
/// clock the test moves, and Apple's end replaced.
@MainActor
final class HeadWatchXCTests: XCTestCase {
    private final class Apple: @unchecked Sendable {
        let lock = NSLock()
        var requests: [URLRequest] = [], status = [Int](), shown: [String] = []
        func take(_ r: URLRequest) throws -> (Data, HTTPURLResponse) {
            let code = lock.withLock { () -> Int in requests.append(r); return status.isEmpty ? 200 : status.removeFirst() }
            if code == 0 { throw URLError(.notConnectedToInternet) }
            return (Data(), HTTPURLResponse(url: r.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
        var count: Int { lock.withLock { requests.count } }
    }

    private var cluster: TestCluster!, apple = Apple()
    private var now: Int64 = 0
    private var push: RemoteNotifications!
    private let key = P256.Signing.PrivateKey()
    private let phone = String(repeating: "ab", count: 32)

    override func setUp() async throws {
        (cluster, apple, now) = (TestCluster(), Apple(), Int64(Date().timeIntervalSince1970 * 1000))
        let config = RemotePushConfiguration(keyID: "ABCDE12345", teamID: "TEAM123456", key: key)
        push = RemoteNotifications(file: cluster.dir.appendingPathComponent("push.json"), configuration: { config },
                                   send: { _ in throw URLError(.notConnectedToInternet) }, tokens: APNsProviderToken())
        await push.activate(fingerprint: "0123456789abcdef")
        try await push.register(RemotePushRegistration(installationID: UUID(), serverID: UUID(), deviceToken: phone, environment: "production"), fingerprint: "0123456789abcdef")
    }

    override func tearDown() async throws { cluster.tearDown() }

    /// The member as its app runs it, after a start: only its files are the same.
    private func watcher(_ m: TestCluster.Member, cut: @escaping () -> Bool = { false }) -> ClusterMember {
        let agent = ClusterMember(host: m.host, clock: { [unowned self] in now }) { [unowned self] request in
            if m.cut || cut() { throw URLError(.cannotConnectToHost) }
            let headers = Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
            let reply = cluster.host.handle(method: request.httpMethod ?? "GET", path: request.url!.path, headers: headers, body: request.httpBody ?? Data(), now: now)
            return (try JSONSerialization.data(withJSONObject: reply.body), reply.status)
        }
        agent.local = m.agent.local
        agent.headWatch.send = { [apple] in try apple.take($0) }
        agent.headWatch.show = { [apple] title, _ in apple.lock.withLock { apple.shown.append(title) } }
        agent.headWatch.pause = { _ in }
        return agent
    }

    private func pass(_ minutes: Int, _ agents: [ClusterMember]) async {
        for _ in 0..<minutes * 2 {
            now += 30_000
            let at = Date(timeIntervalSince1970: Double(now) / 1000)
            cluster.host.headWatch.make = { [push] in await push!.headWatchKit(now: at) }
            await cluster.host.headWatch.refresh()
            for agent in agents {
                await agent.beat()
                await agent.headWatch.sending?.value
            }
        }
    }

    func testAQuietMainDeviceIsOneAlertFromTheMember() async throws {
        let b = try await cluster.join("desk-b")
        var agent = watcher(b)
        await pass(10, [agent])
        XCTAssertEqual(apple.count, 0)
        b.cut = true
        await pass(4, [agent])
        XCTAssertEqual(apple.count, 0, "a short gap")
        await pass(56, [agent])
        XCTAssertEqual(apple.count, 1, "an hour of silence is one alert")
        XCTAssertEqual(apple.shown, ["Desk A stopped reporting"], "and one notification on the member")

        let sent = try XCTUnwrap(apple.requests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.push.apple.com/3/device/\(phone)")
        let parts = try XCTUnwrap(sent.value(forHTTPHeaderField: "authorization")).split(separator: " ")[1].split(separator: ".")
        XCTAssertEqual(parts.count, 3, "a signed pass, never the key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.httpBody!) as? [String: Any])
        let alert = try XCTUnwrap((body["aps"] as? [String: Any])?["alert"] as? [String: String])
        XCTAssertEqual(alert["title"], "Desk A stopped reporting")
        XCTAssertTrue(alert["body"]!.hasPrefix("desk-b last heard from it at "), alert["body"]!)
        print("HEAD-ALERT quiet main device: \(apple.count) alert: \(alert["title"]!)")

        agent = watcher(b) // The member restarts in the middle of the outage.
        await pass(30, [agent])
        XCTAssertEqual(apple.count, 1, "its own restart tells nothing again")
        b.cut = false
        await pass(10, [agent])
        b.cut = true
        await pass(6, [agent])
        XCTAssertEqual(apple.count, 2, "control: the next outage is told")
        for _ in 0..<4 {
            b.cut = false
            await pass(3, [agent])
            b.cut = true
            await pass(8, [agent])
        }
        XCTAssertEqual(apple.count, 2, "one that comes and goes isn't told again within the hour")
        for file in FileManager.default.enumerator(at: b.folder, includingPropertiesForKeys: nil)!.compactMap({ $0 as? URL }) {
            guard let data = try? Data(contentsOf: file) else { continue }
            XCTAssertNil(data.range(of: Data(phone.utf8)), "the phone's address is on no disk but the main device's: \(file.lastPathComponent)")
        }
    }

    func testAPlannedRestartIsNoAlertUnlessItDoesNotComeBack() async throws {
        let b = try await cluster.join("desk-b"), agent = watcher(b), offer = cluster.host.headWatch
        await pass(2, [agent])
        let at = now, left = expectation(description: "the member heard it")
        Task.detached { offer.leaves(.restart, now: at, seconds: 60); left.fulfill() }
        let deadline = Date().addingTimeInterval(60)
        while offer.isLeavingUnheard != false, Date() < deadline { await agent.beat() }
        await fulfillment(of: [left], timeout: 60)
        b.cut = true
        await pass(12, [agent])
        XCTAssertEqual(apple.count, 0, "a planned restart is no outage")
        XCTAssertEqual(apple.shown, [])
        print("HEAD-ALERT after a planned restart of 12 minutes: \(apple.count)")
        await pass(4, [agent])
        XCTAssertEqual(apple.count, 1, "control: one it doesn't come back from is told")
    }

    func testOneMemberWatchesAndAnotherTakesOverForIt() async throws {
        let b = try await cluster.join("desk-b"), c = try await cluster.join("desk-c")
        let first = watcher(b), second = watcher(c)
        await pass(2, [first, second])
        (b.cut, c.cut) = (true, true)
        await pass(10, [first, second])
        XCTAssertEqual(apple.count, 1, "two members, one alert")
        (b.cut, c.cut) = (false, false)
        await pass(11, [second]) // The one that watched is gone.
        c.cut = true
        await pass(6, [second])
        XCTAssertEqual(apple.count, 2, "the other one watches now")
    }

    func testAnAlertAppleDidNotTakeIsTriedAgainOnlyWhileItIsTrue() async throws {
        let b = try await cluster.join("desk-b"), agent = watcher(b)
        await pass(2, [agent])
        apple.status = [0, 503]
        b.cut = true
        await pass(6, [agent])
        XCTAssertEqual(apple.count, 3, "no network, then busy, then taken")
        XCTAssertEqual(Set(apple.requests.map { $0.value(forHTTPHeaderField: "apns-id") }).count, 1, "one alert for Apple")

        b.cut = false
        await pass(11, [agent])
        apple.status = Array(repeating: 0, count: 20)
        b.cut = true
        agent.headWatch.pause = { [unowned self] _ in
            b.cut = false
            await agent.beat()
            _ = self
        }
        await pass(6, [agent])
        XCTAssertEqual(apple.count, 4, "it answered again before the second try")
    }
}
