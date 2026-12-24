@testable import CantripCluster
import Foundation
import XCTest
@testable import Cantrip

/// Two releases in one cluster (design section 14.1). A recording holds everything a coordinator and a
/// member of one release said to each other, and that coordinator's records. This build has to serve the
/// recorded requests, follow the recorded replies and open the recorded records.
///
/// `Scripts/cluster-contract-replay` runs this both ways between the previous release and this one:
///   CANTRIP_CLUSTER_CONTRACT_DIR  the recordings to replay (default Tests/Fixtures/cluster/contract)
///   CANTRIP_CLUSTER_CONTRACT_OUT  writes this build's own recording there
/// The Windows twin is windows/tests/cluster-contract.test.ts. This file is also compiled inside older
/// releases, so it uses only what v1.1.46 has.
final class ClusterContractXCTests: XCTestCase {
    typealias JSON = [String: Any]
    static let start: Int64 = 1_766_300_000_000
    static let environment = ProcessInfo.processInfo.environment
    static let folder: URL = {
        if let dir = environment["CANTRIP_CLUSTER_CONTRACT_DIR"], !dir.isEmpty { return URL(fileURLWithPath: dir) }
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cluster/contract")
    }()

    var dir: URL!

    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-contract-\(UUID().uuidString)") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: parts

    final class Box: @unchecked Sendable {
        var now = ClusterContractXCTests.start
        var steps: [JSON] = []
        var values: [String: String] = [:]
        var commands: [JSON] = []
    }

    func key(_ n: UInt8) -> DeviceKeyPair { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: n, count: 32)) }

    func host(_ name: String, seed: UInt8) throws -> ClusterHost {
        let folder = dir.appendingPathComponent(name), store = ClusterKeyStore.file(folder.appendingPathComponent("device-key.json"))
        try store.save(try JSONEncoder().encode(key(seed)))
        return ClusterHost(kernelPath: folder.appendingPathComponent("kernel.sqlite").path, keyStore: store, deviceName: { name })
    }

    func member(_ box: Box, send: @escaping ClusterMember.Transport) throws -> ClusterMember {
        let agent = ClusterMember(host: try host("desk-b", seed: 2), clock: { box.now }, send: send)
        agent.local = .init(
            apply: { box.values[$0] = $1; return $1 },
            settings: { ("r1", ["version": 1, "pages": [["id": "home", "title": "Home & tabs", "sections": [] as [Any]] as JSON]]) },
            run: { box.commands.append($0); return ["result": ["saved": true]] },
            probe: { ClusterProbe(capabilities: ["macos", "arch:arm64"], signins: ["claude": .verified],
                                  details: ["os": "macOS", "arch": "arm64", "totalRamGB": 16, "freeRamGB": 8, "build": "v1.0.0"]) },
            bundles: ClusterBundles())
        return agent
    }

    static func object(_ value: Any?) -> JSON { value as? JSON ?? [:] }
    static func list(_ value: Any?) -> [JSON] { value as? [JSON] ?? [] }
    static func int(_ value: Any?) -> Int64 { (value as? NSNumber)?.int64Value ?? 0 }
    static func parse(_ text: String) -> JSON { object(try? JSONSerialization.jsonObject(with: Data(text.utf8))) }

    // MARK: recording

    func record() async throws -> JSON {
        let box = Box(), a = try host("desk-a", seed: 1), owner = key(1)
        let agent = try member(box) { request in
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self), path = request.url!.path
            let headers = Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }).filter { $0.key.hasPrefix("x-cantrip-") }
            let reply = a.handle(method: request.httpMethod!, path: path, headers: headers, body: Data(body.utf8), now: box.now)
            box.steps.append(["do": "exchange", "at": box.now, "method": request.httpMethod!, "path": path, "headers": headers, "body": body, "status": reply.status, "reply": Self.parse(String(decoding: reply.data, as: UTF8.self))])
            return (reply.data, reply.status)
        }
        _ = try await agent.requestJoin("http://127.0.0.1:1", name: "desk-b")
        box.now += 1000
        let pending = try await agent.pollJoin()
        XCTAssertEqual(pending, "pending")

        let k = try XCTUnwrap(a.openKernel()), request = try XCTUnwrap(k.pendingRequests(now: box.now).first)
        var approval = k.approvalFor(request, signerId: "desk-a", roles: [.runner, .executor, .service, .storage], now: box.now, code: request.code)
        approval.signature = ClusterCrypto.sign(try ClusterText.approval(approval), secretKey: owner.secretKey)
        try k.admit(approval, now: box.now)
        box.steps.append(["do": "approve", "at": box.now, "approval": try JSONSerialization.jsonObject(with: JSONEncoder().encode(approval))])
        box.now += 1000
        let admitted = try await agent.pollJoin()
        XCTAssertEqual(admitted, "admitted")

        let signature = ClusterCrypto.sign(try ClusterText.setting(key: "permissionMode", value: "ask", revision: 1, signerId: "desk-a"), secretKey: owner.secretKey)
        try k.setClusterSetting("permissionMode", value: "ask", baseRevision: 0, signerId: "desk-a", signature: signature)
        box.steps.append(["do": "setting", "at": box.now, "key": "permissionMode", "value": "ask", "base": 0, "signerId": "desk-a", "signature": signature])
        try k.setClusterSetting("exampleSetting", value: "on", baseRevision: 1)
        box.steps.append(["do": "setting", "at": box.now, "key": "exampleSetting", "value": "on", "base": 1])
        await agent.beat()

        box.now += 2000
        let hold = try k.setHold(scope: "device:desk-b", source: "owner", reason: "A long run", until: nil)
        box.steps.append(["do": "hold", "at": box.now, "id": hold.id, "scope": hold.scope, "source": hold.source, "reason": hold.reason])
        let order = #"{"changes":{"exampleSlots":3}}"#, id = try k.queueCommand("desk-b", body: order, now: box.now)
        box.steps.append(["do": "command", "at": box.now, "id": id, "device": "desk-b", "body": order])
        await agent.beat()

        box.now += 2000
        try k.drain("desk-b", deadline: box.now + 600_000, now: box.now)
        box.steps.append(["do": "drain", "at": box.now, "device": "desk-b", "deadline": box.now + 600_000])
        await agent.beat()
        box.now += 2000
        await agent.beat()

        var rows: JSON = [:], schema: [String] = []
        for table in try k.db.rows("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") {
            let name = table["name"]!.string
            schema.append(table["sql"]!.string)
            let all = try k.db.rows("SELECT * FROM \(name)").map { row in
                row.mapValues { value -> Any in
                    switch value {
                    case .text(let s): return s
                    case .int(let i): return i
                    case .null: return NSNull()
                    }
                }
            }
            if !all.isEmpty { rows[name] = all }
        }
        return ["host": "macos", "tier": "member", "ownerSeed": 1, "memberSeed": 2, "steps": box.steps, "kernel": ["schema": schema, "rows": rows],
                "expect": Self.expectation(k, box.steps)]
    }

    /// What has to be true at the end, whichever build plays the coordinator.
    static func expectation(_ k: ClusterKernel, _ steps: [JSON]) -> JSON {
        let id = steps.compactMap { ($0["approval"] as? JSON)?["requestId"] as? String }.first ?? ""
        guard let request = k.joinRequest(id), let device = k.device(request.deviceId) else { return [:] }
        let commands = steps.filter { $0["do"] as? String == "command" }.compactMap { $0["id"] as? String }
        var out: JSON = ["device": device.id, "state": device.state.rawValue, "roles": device.roles.map(\.rawValue).sorted(), "capabilities": device.capabilities.sorted(),
                         "settings": k.clusterSettings(), "answered": commands.filter { k.commandResult($0) != nil }.count]
        if let own = k.deviceSettings(device.id) { out["manifest"] = own.revision }
        return out
    }

    // MARK: replaying

    static func recordings() throws -> [(name: String, json: JSON)] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
            .map { ($0.lastPathComponent, parse(String(decoding: try Data(contentsOf: $0), as: UTF8.self))) }
    }

    /// Recorded requests, unchanged and with their signatures, against this build's coordinator.
    func serve(_ name: String, _ recording: JSON) throws {
        dir = dir.appendingPathComponent(UUID().uuidString)
        let a = try host("desk-a", seed: UInt8(Self.int(recording["ownerSeed"])))
        for (n, step) in Self.list(recording["steps"]).enumerated() {
            let now = Self.int(step["at"]), what = "\(name) step \(n) (\(step["do"] ?? "") \(step["path"] ?? ""))"
            func text(_ key: String) -> String { step[key] as? String ?? "" }
            if text("do") == "exchange" {
                let was = Self.object(step["reply"])
                let reply = a.handle(method: text("method"), path: text("path"), headers: step["headers"] as? [String: String] ?? [:], body: Data(text("body").utf8), now: now)
                XCTAssertEqual(reply.status, Int(Self.int(step["status"])), "\(what): \(reply.body["error"] ?? "")")
                let now = Self.parse(String(decoding: reply.data, as: UTF8.self))
                for field in ["state", "settingsRevision"] { XCTAssertEqual("\(now[field] ?? "")", "\(was[field] ?? "")", "\(what) \(field)") }
                for field in ["commands", "holds", "secrets", "settings"] { XCTAssertEqual(Self.list(now[field]).count, Self.list(was[field]).count, "\(what) \(field)") }
                if let new = now["requestId"] as? String, let k = a.openKernel() {
                    // The owner's recorded approval names the recorded request.
                    try k.db.run("UPDATE join_requests SET id = ?, code = ? WHERE id = ?", [.text(was["requestId"] as? String ?? ""), .text(was["code"] as? String ?? ""), .text(new)])
                }
                continue
            }
            let k = try XCTUnwrap(a.openKernel(), what)
            switch text("do") {
            case "approve": try k.admit(try JSONDecoder().decode(JoinApproval.self, from: JSONSerialization.data(withJSONObject: step["approval"]!)), now: now)
            case "setting": try k.setClusterSetting(text("key"), value: text("value"), baseRevision: Int(Self.int(step["base"])), signerId: step["signerId"] as? String, signature: step["signature"] as? String)
            case "hold": try k.setHold(scope: text("scope"), source: text("source"), reason: text("reason"), until: nil)
            case "command":
                let id = try k.queueCommand(text("device"), body: text("body"), now: now)
                try k.db.run("UPDATE device_commands SET id = ? WHERE id = ?", [.text(text("id")), .text(id)])
            case "secret": try k.db.run("INSERT INTO secrets (name, envelope) VALUES (?, ?)", [.text(text("name")), .text(text("envelope"))])
            case "drain": try k.drain(text("device"), deadline: Self.int(step["deadline"]), now: now)
            default: XCTFail("\(what): this build can't replay it")
            }
        }
        let k = try XCTUnwrap(a.openKernel())
        XCTAssertEqual(NSDictionary(dictionary: Self.expectation(k, Self.list(recording["steps"]))), NSDictionary(dictionary: Self.object(recording["expect"])), "\(name): how the cluster ended up")
    }

    /// Recorded replies, unchanged, for this build's member.
    func follow(_ name: String, _ recording: JSON) async throws {
        dir = dir.appendingPathComponent(UUID().uuidString)
        let box = Box()
        var left = Self.list(recording["steps"]).filter { $0["do"] as? String == "exchange" }
        let heartbeat = "/cluster/v1/heartbeat"
        let agent = try member(box) { request in
            // Polls repeat; anything the recorded coordinator was never asked is unknown to it.
            guard let i = left.firstIndex(where: { $0["path"] as? String == request.url!.path && $0["method"] as? String == request.httpMethod }) else { return (Data("{}".utf8), 404) }
            let step = left.remove(at: i)
            box.now = Self.int(step["at"])
            return (try JSONSerialization.data(withJSONObject: step["reply"]!), Int(Self.int(step["status"])))
        }
        _ = try await agent.requestJoin("http://127.0.0.1:1", name: "desk-b")
        _ = try await agent.pollJoin()
        let state = try await agent.pollJoin()
        XCTAssertEqual(state, "admitted", name)
        while left.contains(where: { $0["path"] as? String == heartbeat }) {
            let outcome = await agent.beat()
            guard outcome == .ok else { return XCTFail("\(name): a heartbeat ended \(outcome)") }
        }
        let expect = Self.object(recording["expect"]), m = try XCTUnwrap(agent.membership, name)
        XCTAssertEqual(m.state, expect["state"] as? String, name)
        XCTAssertEqual(m.roles.sorted(), expect["roles"] as? [String], name)
        XCTAssertEqual(box.values, expect["settings"] as? [String: String], "\(name): settings applied, \(m.steps)")
        XCTAssertEqual(box.commands.count, Int(Self.int(expect["answered"])), "\(name): commands run")
    }

    /// The recorded coordinator's records, opened by this build after an upgrade.
    func open(_ name: String, _ recording: JSON) throws {
        let kernel = Self.object(recording["kernel"]), path = dir.appendingPathComponent("\(UUID().uuidString)/kernel.sqlite")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try { // Closed again before this build opens it.
            let db = try ClusterSQLite(path: path.path)
            for sql in kernel["schema"] as? [String] ?? [] { try db.exec(sql) }
            for (table, rows) in Self.object(kernel["rows"]) {
                for row in Self.list(rows) {
                    let columns = row.keys.sorted()
                    try db.run("INSERT INTO \(table) (\(columns.joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))",
                               columns.map { c in (row[c] as? String).map { .text($0) } ?? (row[c] as? NSNumber).map { .int($0.int64Value) } ?? .null })
                }
            }
        }()
        let k = try ClusterKernel(path: path.path)
        let expect = Self.object(recording["expect"])
        XCTAssertEqual(NSDictionary(dictionary: Self.expectation(k, Self.list(recording["steps"]))), NSDictionary(dictionary: expect), "\(name): the records after the upgrade")
        XCTAssertEqual(k.coordinatorId, "desk-a", name)
        XCTAssertEqual(k.refusedSignedSettings(k.settingRows().map { ($0.key, $0.value, $0.revision, $0.signerId, $0.signature) }), [], name)
        // And it goes on from there.
        let next = k.settingsRevision + 1, device = try XCTUnwrap(expect["device"] as? String)
        let signature = ClusterCrypto.sign(try ClusterText.setting(key: "permissionMode", value: "auto", revision: next, signerId: "desk-a"), secretKey: key(1).secretKey)
        XCTAssertEqual(try k.setClusterSetting("permissionMode", value: "auto", baseRevision: next - 1, signerId: "desk-a", signature: signature), next)
        XCTAssertEqual(try k.uncordon(device).state, .ready)
    }

    func testThisBuildServesFollowsAndOpensEveryRecordedRelease() async throws {
        guard (Self.environment["CANTRIP_CLUSTER_CONTRACT_OUT"] ?? "").isEmpty else { return } // Only recording.
        let recordings = try Self.recordings()
        XCTAssertFalse(recordings.isEmpty, "no recordings in \(Self.folder.path)")
        for (name, json) in recordings {
            XCTAssertFalse(Self.list(json["steps"]).isEmpty, name)
            try serve(name, json)
            if json["tier"] as? String == "member" { try await follow(name, json) }
            if json["host"] as? String == "macos" { try open(name, json) }
            print("CONTRACT: macos replayed \(name)")
        }
    }

    /// A change to the wire or the records needs a new recording: run this with
    /// CANTRIP_CLUSTER_CONTRACT_OUT=Tests/Fixtures/cluster/contract.
    func testTheCheckedInRecordingIsWhatThisBuildSays() async throws {
        let fresh = try await record()
        XCTAssertEqual((fresh["expect"] as? JSON)?["state"] as? String, "drained")
        if let out = Self.environment["CANTRIP_CLUSTER_CONTRACT_OUT"], !out.isEmpty {
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            try (try JSONSerialization.data(withJSONObject: fresh, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("macos.json"))
            print("CONTRACT: macos recorded")
            return
        }
        // Another release's recordings are in place of this build's own.
        guard (Self.environment["CANTRIP_CLUSTER_CONTRACT_DIR"] ?? "").isEmpty else { return }
        let checkedIn = Self.parse(String(decoding: try Data(contentsOf: Self.folder.appendingPathComponent("macos.json")), as: UTF8.self))
        XCTAssertEqual(Self.shape(fresh).symmetricDifference(Self.shape(checkedIn)).sorted(), [], "record it again (see above)")
    }

    /// Every field with its type, whatever its value.
    static func shape(_ value: Any, _ path: String = "") -> Set<String> {
        switch value {
        case let o as JSON: return o.reduce(into: ["\(path){}"]) { $0.formUnion(shape($1.value, "\(path).\($1.key)")) }
        case let a as [Any]:
            if path == ".steps" { return a.enumerated().reduce(into: []) { $0.formUnion(shape($1.element, "\(path)[\($1.offset)]")) } }
            return a.reduce(into: ["\(path)[]"]) { $0.formUnion(shape($1, "\(path)[]")) }
        case let s as String:
            if path.hasPrefix(".kernel.schema") { return ["\(path) \(s)"] }
            return s.hasPrefix("{") ? shape(parse(s), path + "$") : ["\(path):text"]
        case is NSNull: return ["\(path):null"]
        default: return ["\(path):number"]
        }
    }
}
