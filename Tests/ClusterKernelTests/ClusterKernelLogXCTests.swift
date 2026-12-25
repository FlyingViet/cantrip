@testable import CantripCluster
import Foundation
import XCTest

/// Phase 3: the copy another device keeps of the kernel has every change, whoever made it, and nothing else is written for it.
final class ClusterKernelLogXCTests: XCTestCase {
    private func key(_ n: UInt8) -> String { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: n, count: 32)).publicKey }

    private func kernel(_ path: String = ":memory:") throws -> ClusterKernel {
        let k = try ClusterKernel(path: path)
        try k.found(clusterName: "f", id: "desk-a", name: "Desk A", publicKey: key(1), capabilities: ["macos"], now: 1)
        try k.insert(DeviceRecord(id: "desk-b", name: "desk-b", publicKey: key(2), tier: .member, roles: [.runner], state: .ready, owner: false, capabilities: [],
                                  probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
        return k
    }

    /// Through JSON, as it travels.
    private func send(_ from: ClusterKernel, _ to: ClusterKernel) throws -> [String: Any] {
        let body = try XCTUnwrap(try from.copy(after: to.copied))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: body)) as? [String: Any])
        try to.apply(sent)
        return sent
    }

    func testNothingIsWrittenWithoutACopy() throws {
        let k = try kernel()
        try k.setHold(scope: "cluster", source: "person", reason: "r", until: nil)
        let left = try k.db.rows("SELECT name FROM sqlite_master WHERE type = 'trigger' OR name = 'kernel_log'")
        XCTAssertTrue(left.isEmpty)
        XCTAssertNil(k.logHead)
        XCTAssertNil(try k.copy(after: nil))
        try k.setLogging(true)
        XCTAssertNotNil(k.logHead)
        try k.setLogging(false)
        XCTAssertTrue(try k.db.rows("SELECT name FROM sqlite_master WHERE type = 'trigger' OR name = 'kernel_log'").isEmpty, "gone with the last copy")
    }

    func testACopyFollowsRandomChanges() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kernel-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("kernel.sqlite").path
        let a = try kernel(path), b = try ClusterKernel(path: ":memory:")
        // `cantrip cluster` changes the same file from its own process.
        let cli = try ClusterKernel(path: path)
        try a.setLogging(true)
        XCTAssertNotNil(try send(a, b)["tables"], "the first copy is everything")
        var random = Mulberry32(seed: UInt32(ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(Int.init) ?? 11))
        var epochs: [String: (String, Int)] = [:], incremental = 0
        for i in 0..<600 {
            let k = random.next() < 0.3 ? cli : a, n = Int(random.next() * 6), now = Int64(1_000 + i)
            switch Int(random.next() * 9) {
            case 0: _ = try k.acquireLease("r\(n)", holder: "h\(i)", deviceId: "desk-b", ttlMs: Int64(random.next() * 40), now: now)
            case 1: _ = try k.setHold(scope: "device:d\(n)", source: "s", reason: "Grund “\(i)” | ~\n", until: n < 3 ? now + 5 : nil)
            case 2: _ = k.holds(now: now)
            case 3:
                let id = "tab-\(n)", at = epochs[id] ?? ("desk-a", 0), to = at.0 == "desk-a" ? "desk-b" : "desk-a"
                try k.uncordon("desk-b")
                epochs[id] = (to, try k.moveSession(id, from: at.0, to: to, epoch: at.1))
            case 4: try k.addRecoveryKey("k\(n)", now: now)
            case 5: _ = try k.setClusterSetting("x\(n)", value: "v\(i)", baseRevision: k.settingsRevision)
            case 6:
                _ = try k.putBlob("blob \(i)")
                try k.pruneBlobs(keep: [])
            case 7: try k.recordRepository("k\(n)", remote: n < 3 ? "https://example.com/a/b\(i).git" : nil, deviceId: "desk-b", path: "/work/\(i)")
            default: _ = try (n < 3 ? k.cordon("desk-b") : k.uncordon("desk-b")); if n == 5 { try k.setAutoPlace(i % 2 == 0) }
            }
            if random.next() < 0.4 {
                if try send(a, b)["changes"] != nil { incremental += 1 }
                XCTAssertEqual(try a.contentDigest(), try b.contentDigest(), "after change \(i)")
            }
        }
        XCTAssertGreaterThan(incremental, 150, "only the first copy was everything")
        XCTAssertEqual(b.copied?.log, a.logHead?.log)
        XCTAssertFalse(b.isLogging)
    }

    func testAHeartbeatAloneIsNoChangeAndWhatIsLocalStays() throws {
        let a = try kernel(), b = try ClusterKernel(path: ":memory:")
        try a.setLogging(true)
        _ = try send(a, b)
        let head = try XCTUnwrap(a.logHead)
        try a.db.run("UPDATE devices SET last_seen = 99")
        try a.requestProbe("desk-b")
        _ = try a.requestJoin(deviceId: "desk-c", name: "c", publicKey: key(3), tier: .member, requestedRoles: [.runner], nonce: "n", tailnetNode: nil, proto: 1, now: 5)
        _ = try a.queueCommand("desk-b", body: "{}", now: 5)
        XCTAssertEqual(a.logHead, head, "a heartbeat, a join code or a command is never copied")
        try b.setMeta("local.note", "mine")
        try a.setAutoPlace(true)
        _ = try send(a, b)
        XCTAssertTrue(b.autoPlace)
        XCTAssertEqual(b.meta("local.note"), "mine")
        XCTAssertNil(b.meta("local.log"), "the coordinator's own log isn't the copy's")
    }

    func testDoubtMeansEverythingAgain() throws {
        let a = try kernel(), b = try ClusterKernel(path: ":memory:")
        try a.setLogging(true)
        _ = try send(a, b)
        for i in 0..<Int(2 * ClusterKernel.logKept) { try a.setMeta("n", "\(i)") }
        XCTAssertNotNil(try send(a, b)["changes"], "all of it is still there")
        let old = b.copied, mine = try b.contentDigest()
        for i in 0..<5 { try a.setMeta("m", "\(i)") }
        _ = try a.copy(after: nil)
        XCTAssertEqual(try a.db.rows("SELECT COUNT(*) AS n FROM kernel_log").first?["n"]?.int, ClusterKernel.logKept, "old changes go")
        XCTAssertNotNil(try a.copy(after: KernelPosition(log: old!.log, seq: 1))?["tables"], "too far behind")
        XCTAssertNotNil(try a.copy(after: KernelPosition(log: "another", seq: old!.seq))?["tables"], "another coordinator's log")
        XCTAssertNotNil(try a.copy(after: KernelPosition(log: old!.log, seq: 1 << 40))?["tables"], "ahead of the log")
        // A change of a log this copy doesn't follow is refused whole.
        let c = try ClusterKernel(path: ":memory:"), before = try c.contentDigest()
        XCTAssertThrowsError(try c.apply(["log": "x", "seq": 3, "changes": [["t": "meta", "o": "put", "r": ["key": "auto_place", "value": "1"]]]]))
        XCTAssertThrowsError(try b.apply(["log": b.copied!.log, "seq": NSNumber(value: b.copied!.seq + 1), "changes": [["t": "meta", "o": "put", "r": ["key": "auto_place", "value": "0"]], ["t": 1]]]))
        XCTAssertEqual(try c.contentDigest(), before)
        XCTAssertEqual(try b.contentDigest(), mine, "never a part of a batch")
        XCTAssertEqual(b.copied, old)
        // Tables outside the list are never written, whatever a copy names.
        XCTAssertNoThrow(try b.apply(["log": b.copied!.log, "seq": NSNumber(value: b.copied!.seq), "changes": [["t": "device_commands", "o": "put", "r": ["id": "x", "device_id": "y", "body": "{}", "expires_at": 1]]]]))
        XCTAssertTrue(try b.db.rows("SELECT * FROM device_commands").isEmpty)
    }

    /// Tests/Fixtures/cluster/kernel-copy.json: what the TypeScript kernel sent, and the digest it had.
    func testTheWindowsHostsCopyReadsTheSame() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/kernel-copy.json")))
        let steps = try XCTUnwrap(json as? [[String: Any]]), k = try ClusterKernel(path: ":memory:")
        XCTAssertGreaterThan(steps.count, 2)
        for (i, step) in steps.enumerated() {
            try k.apply(try XCTUnwrap(step["copy"] as? [String: Any]))
            XCTAssertEqual(try k.contentDigest(), step["digest"] as? String, "step \(i)")
        }
        // And this kernel's own triggers give what the other host can take: the same rows.
        try k.setLogging(true)
        let again = try ClusterKernel(path: ":memory:")
        _ = try send(k, again)
        XCTAssertEqual(try again.contentDigest(), steps.last?["digest"] as? String)
    }
}
