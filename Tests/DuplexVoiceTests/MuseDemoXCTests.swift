import Foundation
import XCTest
@testable import Cantrip

/// Cantrip's Muse demo script against both shapes of muse-cli's `World.send`: 0.3.31 added what the
/// message replies to, and every message in demo mode failed on it.
final class MuseDemoXCTests: XCTestCase {
    func testTheDemoSendsWithEitherMuseCLI() throws {
        for (parameters, call) in [("", "world.send('main', 'hello')"),
                                   (", reply_to=None", "world.send('main', 'hello', None)"),
                                   (", reply_to=None", "world.send('main', 'hello', reply_to='m1')")] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-demo-\(UUID())")
            defer { try? FileManager.default.removeItem(at: folder) }
            let package = folder.appendingPathComponent("muse_cli")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try "".write(to: package.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
            try "".write(to: package.appendingPathComponent("bridge.py"), atomically: true, encoding: .utf8)
            try """
            MAIN = "main"
            class World:
                def __init__(self):
                    self.sessions, self.events, self.seq, self.next_session, self.sent = [], {}, 0, 1, []
                def send(self, sid, text\(parameters)):
                    self.sent.append(text)
            """.write(to: package.appendingPathComponent("demo.py"), atomically: true, encoding: .utf8)
            let script = try MuseDemo.install(in: folder)
            let result = try ProcessRunner.run(
                "/usr/bin/python3", ["-c", "import cantrip_muse_demo as d\nworld = d.World()\n\(call)\nprint(world.sent)", folder.path],
                environment: ["PYTHONPATH": folder.path, "PYTHONDONTWRITEBYTECODE": "1", "PATH": "/usr/bin:/bin"],
                errorOutput: .merge, timeout: 30)
            XCTAssertEqual(script.deletingPathExtension().lastPathComponent, "cantrip_muse_demo")
            XCTAssertTrue(result.succeeded && result.text.contains("['hello']"), "\(call): \(result.text)")
        }
    }
}
