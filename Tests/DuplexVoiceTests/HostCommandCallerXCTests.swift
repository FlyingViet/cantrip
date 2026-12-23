import Foundation
import XCTest
@testable import Cantrip

/// Which tab the host decides a `cantrip` command belongs to, for every small process tree.
/// `Verification/reference/host_command_caller.py` decides the same trees from the rules.
final class HostCommandCallerXCTests: XCTestCase {
    func testRecordedCallerDecisions() throws {
        let tabs = ["A": UUID(), "B": UUID()]
        let hostPID: pid_t = 50_000
        var rows: [[String: Any]] = []

        // `ids` runs from the caller (first) to the top of its tree (last).
        func record(_ ids: [String], hostCommand: Int, underHost: Bool) {
            let pids = ids.indices.map { pid_t(60_000 + $0) }
            func position(_ pid: pid_t) -> Int? { pids.firstIndex(of: pid) }
            let caller = CLIServer.resolveVerifiedCaller(
                peerPID: pids[0], hostPID: hostPID,
                parentPID: { pid in
                    guard let at = position(pid) else { return nil }
                    return at + 1 < pids.count ? pids[at + 1] : (underHost ? hostPID : 1)
                },
                tabIDForPID: { pid in position(pid).flatMap { tabs[ids[$0]]?.uuidString } },
                isHostCommand: { position($0) == hostCommand })
            let result: String
            switch caller {
            case .tab(let id): result = tabs.first { $0.value == id }?.key ?? "unknown"
            case .terminal: result = "terminal"
            case .unverified: result = "unverified"
            }
            rows.append(["event": ["ids": ids, "hostCommand": hostCommand, "underHost": underHost], "result": result])
        }

        var trees: [[String]] = [[]]
        for depth in 1...4 {
            trees = trees.flatMap { tree in ["none", "A", "B"].map { tree + [$0] } }
            for ids in trees {
                record(ids, hostCommand: -1, underHost: false)
                for at in -1..<depth { record(ids, hostCommand: at, underHost: true) }
            }
        }
        XCTAssertEqual(rows.count, 3 * 3 + 9 * 4 + 27 * 5 + 81 * 6)

        if let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
                .write(to: directory.appendingPathComponent("host_command_caller.json"), options: .atomic)
        }

        for row in rows {
            let event = row["event"] as! [String: Any]
            if event["hostCommand"] as! Int >= 0 {
                XCTAssertEqual(row["result"] as? String, "unverified", "\(event)")
            }
        }
    }
}
