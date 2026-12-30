import Foundation
import XCTest
@testable import Cantrip

/// Every test of a `swift test` run shares one home, so a tool server list that one test saves there is
/// read by all that follow. This fails the test that leaves one, by name, and removes it.
///
/// A property of `MCPSharedProcessXCTests` adds it before the first test runs. (Overriding `defaultTestSuite`
/// would too, but XCTest then silently runs none of that class's tests in a run with a filter.)
final class ToolServerListGuard: NSObject, XCTestObservation {
    static let shared = ToolServerListGuard()
    private static let added: Bool = {
        XCTestObservationCenter.shared.addTestObserver(shared)
        return true
    }()

    static func install() -> Bool { added }

    /// The shared home's own list, wherever a test's `CANTRIP_MCP_REGISTRY` points.
    static let sharedList = CantripPaths.cache("mcp/servers.json")

    /// Runs after the test's own teardown blocks and before its `tearDown()`: a test that needs a list
    /// keeps it in a file of its own.
    func testCaseWillStart(_ testCase: XCTestCase) {
        let name = testCase.name
        testCase.addTeardownBlock { Self.check(name) }
    }

    static func check(_ test: String) {
        guard FileManager.default.fileExists(atPath: sharedList.path) else { return }
        try? FileManager.default.removeItem(at: sharedList)
        XCTFail("\(test) left a tool server list in the home every test shares. Save it to a file of the test's own (`registrySave`, or CANTRIP_MCP_REGISTRY).")
    }
}
