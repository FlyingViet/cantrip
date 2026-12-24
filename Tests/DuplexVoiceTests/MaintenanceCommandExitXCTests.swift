import Foundation
import XCTest
@testable import Cantrip

/// Update, Rebuild and Check run git and make through `RemoteMaintenance.runCommand`. It handed output on
/// with an `await` and then waited for the exit in the run loop of whichever thread it had come back
/// on, so an exit posted to the first thread was missed and the job never ended.
final class MaintenanceCommandExitXCTests: XCTestCase {
    func testACommandEndsWhenItsOutputWasHandedOnBeforeItExited() {
        let commands = 40
        let ended = expectation(description: "every command ends")
        ended.expectedFulfillmentCount = commands
        Task.detached {
            for index in 0..<commands {
                let text = try await RemoteMaintenance.runCommand(
                    "/bin/sh", ["-c", "echo \(index); exec >&- 2>&-; sleep 0.02"], URL(fileURLWithPath: "/")
                ) { _ in try? await Task.sleep(for: .milliseconds(2)) }
                XCTAssertEqual(text, "\(index)\n")
                ended.fulfill()
            }
        }
        wait(for: [ended], timeout: 30)
    }

    func testAFailedCommandReportsItsStatusAndOutput() async {
        do {
            _ = try await RemoteMaintenance.runCommand(
                "/bin/sh", ["-c", "echo broken; exit 3"], URL(fileURLWithPath: "/")) { _ in }
            XCTFail("a failed command must throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "sh failed (3). broken\n")
        }
    }
}
