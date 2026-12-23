import CantripCluster
import Foundation
import XCTest

/// The macOS half of cluster-services.test.ts: the same choice, the same words, the same rows.
final class ClusterServicesXCTests: XCTestCase {
    private let t0: Int64 = 1_766_300_000_000

    private struct Case: Decodable {
        struct Choice: Decodable { var device: String?; var reasons: [String: String] }
        var devices: [PlacementDevice], service: ServiceDefinition, offline: [String], exclusive: [String], not: [String: String]
        var only: String?, prefer: String?
        var choice: Choice, text: String

        func choose(_ d: ServiceDefinition) -> ClusterServices.Choice {
            ClusterServices.choose(devices, name: "builds", d, offline: Set(offline), exclusive: Set(exclusive), not: not, only: only, prefer: prefer)
        }

        /// Why this device must not run the service, said without the code under test.
        func misplaced(_ id: String) -> Bool {
            guard let d = devices.first(where: { $0.id == id }) else { return true }
            return !Set(service.requires).isSubset(of: d.capabilities) || (service.data.kind == .device && service.data.device != id)
                || d.tier != .member || d.state != .ready || !d.roles.contains(.service) || offline.contains(id) || exclusive.contains(id) || not[id] != nil
        }
    }

    private func fixture() throws -> [String: Any] {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/services.json"))) as? [String: Any])
    }

    func testChoosesRefusesAndExplainsAsTheWindowsHostDoes() throws {
        let f = try fixture()
        let cases = try JSONDecoder().decode([Case].self, from: JSONSerialization.data(withJSONObject: f["choices"]!))
        XCTAssertEqual(cases.count, 200)
        for c in cases {
            let mine = c.choose(c.service)
            XCTAssertEqual(mine.device, c.choice.device)
            XCTAssertEqual(mine.reasons, c.choice.reasons)
            XCTAssertEqual(ClusterServices.noHost(mine, names: ["d0": "Desk A"]), c.text)
        }
        let registries = try XCTUnwrap(f["registries"] as? [[String: Any]])
        XCTAssertEqual(registries.count, 11)
        for r in registries {
            let all = try JSONDecoder().decode([String: ServiceDefinition].self, from: JSONSerialization.data(withJSONObject: r["all"]!))
            XCTAssertEqual(ClusterServices.problem(all), r["problem"] as? String)
        }
    }

    /// Phase 4, item 4.
    func testNeverPlacesSimulatorSigningOrPrivateWorkWhereItCannotBe() throws {
        let caps = ["simulator", "signing", "xcode", "private:mail", "macos"]
        var r = SystemRandomNumberGenerator(), placed = 0, nowhere = 0, caught = 0
        func some<T>(_ list: [T], _ p: Double) -> [T] { list.filter { _ in Double.random(in: 0..<1, using: &r) < p } }
        for _ in 0..<20_000 {
            let ids = (0..<Int.random(in: 1...5, using: &r)).map { "d\($0)" }
            let devices: [[String: Any]] = ids.map { id in
                ["id": id, "tier": Bool.random(using: &r) || Bool.random(using: &r) ? "member" : "linux-member", "state": ["ready", "ready", "ready", "draining", "cordoned"].randomElement(using: &r)!,
                 "roles": some(["service", "runner", "executor"], 0.9), "capabilities": some(caps, 0.6) + some(["service:builds"], 0.9), "signins": [String: String](),
                 "freeRamGB": Int.random(in: 0...15, using: &r), "totalRamGB": 16, "slotsFree": Int.random(in: 0...2, using: &r), "slotsTotal": 2]
            }
            let data: [String: Any] = Int.random(in: 0..<5, using: &r) == 0 ? ["kind": "device", "device": ids.randomElement(using: &r)!] : ["kind": "none"]
            var scene: [String: Any] = ["devices": devices, "offline": some(ids, 0.1), "exclusive": some(ids, 0.1), "not": [String: String](), "choice": ["reasons": [String: String]()], "text": "",
                                        "service": ["title": "Builds", "port": 8796, "command": "/bin/ls", "requires": some(caps, 0.2), "data": data] as [String: Any]]
            if Bool.random(using: &r) { scene["prefer"] = ids.randomElement(using: &r)! }
            let c = try JSONDecoder().decode(Case.self, from: JSONSerialization.data(withJSONObject: scene))
            if let device = c.choose(c.service).device { placed += 1; XCTAssertFalse(c.misplaced(device), "\(scene)") } else { nowhere += 1 }
            var careless = c.service // Control: a chooser that forgets what a service needs is caught.
            (careless.requires, careless.data) = ([], .init(kind: .none))
            if let device = c.choose(careless).device, c.misplaced(device) { caught += 1 }
        }
        XCTAssertGreaterThan(placed, 2_000)
        XCTAssertGreaterThan(nowhere, 2_000)
        XCTAssertGreaterThan(caught, 1_000)
        print("SERVICES: 20,000 random clusters, \(placed) placed, \(nowhere) with no host, 0 misplaced; the careless control misplaced \(caught)")
    }

    func testOneDeviceAtATimeAndADrainEmptiesIt() throws {
        let owner = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: 1, count: 32)), k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "Home", id: "desk-a", name: "Desk A", publicKey: owner.publicKey, capabilities: [], now: t0)
        func code(_ f: () throws -> Void) -> String { do { try f(); return "" } catch { return (error as? ClusterError)?.code ?? "error" } }
        try k.syncServices(["builds"], now: t0)
        XCTAssertEqual(k.service("builds"), ServicePlacement(name: "builds", deviceId: "", epoch: 0, state: .waiting, detail: "", since: t0, holder: "desk-a", copiedAt: 0))
        XCTAssertEqual(try k.assignService("builds", epoch: 0, to: "desk-a", state: .running, now: t0), 1)
        XCTAssertEqual(code { try k.assignService("builds", epoch: 0, to: "desk-a", state: .running, now: t0) }, "stale-service")
        XCTAssertEqual(k.services(on: "desk-a"), ["builds": 1])
        XCTAssertEqual(try k.drain("desk-a", deadline: t0 + 1000, now: t0).state, .draining, "it still runs a service")
        XCTAssertEqual(code { try k.assignService("builds", epoch: 1, to: "desk-a", state: .running, now: t0) }, "not-placeable")
        try k.tick(t0 + 1000)
        XCTAssertEqual(k.device("desk-a")?.state, .drained)
        XCTAssertEqual(k.service("builds")?.deviceId, "")
        XCTAssertEqual(k.service("builds")?.epoch, 2)
        try k.syncServices([], now: t0)
        try k.syncServices(["builds"], now: t0)
        XCTAssertEqual(k.service("builds")?.epoch, 3, "nothing left from before is current")

        let body = #"{"builds":{"command":"/bin/ls","port":8796,"title":"Builds"}}"#, hash = try k.putBlob(body)
        XCTAssertEqual(code { try k.setClusterSetting(ClusterServices.key, value: hash, baseRevision: 0) }, "unsigned")
        XCTAssertEqual(k.serviceRegistry(), [:])
        let signature = ClusterCrypto.sign(try ClusterText.setting(key: ClusterServices.key, value: hash, revision: 1, signerId: "desk-a"), secretKey: owner.secretKey)
        try k.setClusterSetting(ClusterServices.key, value: hash, baseRevision: 0, signerId: "desk-a", signature: signature)
        XCTAssertEqual(Array(k.serviceRegistry().keys), ["builds"])
    }
}
