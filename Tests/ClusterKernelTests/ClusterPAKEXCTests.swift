import XCTest
@testable import CantripCluster

/// CPace for local adoption: the draft's own vectors, then what the code protects.
final class ClusterPAKEXCTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map { i in UInt8(s.dropFirst(i).prefix(2), radix: 16)! }
    }

    func vectors() throws -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/pake-vectors.json")))
    }

    func testTheDraftsVectors() throws {
        let v = try vectors()
        let password = [UInt8](v["password"]!.utf8), context = hex(v["context"]!), sid = hex(v["sid"]!)
        XCTAssertEqual(ClusterPAKE.generator(password: password, context: context, sid: sid), hex(v["generator"]!))
        let a = try ClusterPAKE(side: .main, password: password, context: context, sid: sid, scalar: hex(v["ya"]!))
        let b = try ClusterPAKE(side: .device, password: password, context: context, sid: sid, scalar: hex(v["yb"]!))
        XCTAssertEqual(a.message, hex(v["Ya"]!))
        XCTAssertEqual(b.message, hex(v["Yb"]!))
        let ada = [UInt8](v["ADa"]!.utf8), adb = [UInt8](v["ADb"]!.utf8)
        XCTAssertEqual(try a.rawKey(b.message, main: ada, device: adb), hex(v["key"]!))
        XCTAssertEqual(try b.rawKey(a.message, main: ada, device: adb), hex(v["key"]!))
        XCTAssertNotEqual(try b.rawKey(a.message, main: adb, device: ada), hex(v["key"]!), "control: swapped labels")
    }

    func pair(_ mine: String, _ theirs: String, _ c1: [String] = ["x"], _ c2: [String] = ["x"]) throws -> (ClusterPAKESession, ClusterPAKESession) {
        let sid = [UInt8](repeating: 7, count: 32)
        let a = try ClusterPAKE(side: .main, code: mine, context: ClusterPAKE.context(c1), sid: sid)
        let b = try ClusterPAKE(side: .device, code: theirs, context: ClusterPAKE.context(c2), sid: sid)
        return (try a.finish(b.message), try b.finish(a.message))
    }

    func testTheRightCodeProvesBothSidesAndKeysTheMessages() throws {
        let (a, b) = try pair("482913", "482913")
        XCTAssertThrowsError(try a.seal(Data("early".utf8)), "nothing is sealed before the proof")
        try a.check(b.proof)
        try b.check(a.proof)
        XCTAssertEqual(try b.open(a.seal(Data("one".utf8))), Data("one".utf8))
        let second = try a.seal(Data("two".utf8))
        XCTAssertThrowsError(try a.open(second), "a message sent back to its sender")
        XCTAssertEqual(try b.open(second), Data("two".utf8))
        XCTAssertThrowsError(try b.open(second), "a replay")
    }

    func testAWrongCodeOrAnotherContextProvesNothing() throws {
        for (a, b) in [try pair("482913", "482914"), try pair("482913", "482913", ["key-1"], ["key-2"])] {
            XCTAssertThrowsError(try a.check(b.proof))
            XCTAssertThrowsError(try b.check(a.proof))
            XCTAssertThrowsError(try a.check(a.proof), "its own proof sent back")
        }
    }

    /// The draft's vectors stop at the key; what we add after it has to match the Windows host too.
    func testBothHostsDeriveTheSameProofsAndMessages() throws {
        struct Fixture: Codable { var exchange: [String: String] }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let x = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/adoption.json"))).exchange
        func run(_ code: String) throws -> [String: [UInt8]] {
            let context = ClusterPAKE.context(["cantrip", x["context"]!]), sid = hex(x["sid"]!), password = [UInt8](code.utf8)
            let main = try ClusterPAKE(side: .main, password: password, context: context, sid: sid, scalar: hex(x["scalarMain"]!))
            let device = try ClusterPAKE(side: .device, password: password, context: context, sid: sid, scalar: hex(x["scalarDevice"]!))
            let a = try main.finish(device.message), b = try device.finish(main.message)
            try a.check(b.proof)
            try b.check(a.proof)
            return ["proofMain": a.proof, "proofDevice": b.proof, "fromMain": try a.seal(Data("one".utf8)), "fromMainNext": try a.seal(Data("two".utf8)),
                    "fromDevice": try b.seal(Data("one".utf8))]
        }
        for (name, bytes) in try run(x["code"]!) { XCTAssertEqual(bytes, hex(x[name]!), name) }
        XCTAssertNotEqual(try run("482914")["proofMain"], hex(x["proofMain"]!), "control: another code")
    }

    func testMalformedPointsAreRefused() throws {
        let a = try ClusterPAKE(side: .main, code: "482913", context: [], sid: [1])
        let one = [1] + [UInt8](repeating: 0, count: 31), zeroHighBit = [UInt8](repeating: 0, count: 31) + [128]
        for bad in [[UInt8](repeating: 0, count: 32), one, zeroHighBit, [1, 2, 3], []] { XCTAssertThrowsError(try a.finish(bad)) }
        let b = try ClusterPAKE(side: .device, code: "482913", context: [], sid: [1])
        XCTAssertNoThrow(try a.finish(b.message), "control")
    }

    func testPartsAreNotAmbiguous() {
        XCTAssertNotEqual(ClusterPAKE.context(["ab", "c"]), ClusterPAKE.context(["a", "bc"]))
        XCTAssertEqual(ClusterPAKE.lengths([[UInt8](repeating: 1, count: 200)]).prefix(2), [200, 1])
    }
}
