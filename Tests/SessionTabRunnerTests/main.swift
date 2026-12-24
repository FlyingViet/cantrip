import Foundation

// The runner of make test-session-tabs against a stand-in suite: one test fails a precondition, one
// never ends, one ends the process with status 0 and one throws. Each is reported by name and the
// tests after it still run, each in a home that nothing before it touched.
let environment = ProcessInfo.processInfo.environment
let ran = environment["RUNNER_TEST_LOG"].map(URL.init(fileURLWithPath:))
func body(_ name: String) throws {
    let handle = try FileHandle(forWritingTo: ran!)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("\(name) ".utf8))
    try handle.close()
    switch name {
    case "fails": preconditionFailure("this stand-in test fails")
    case "hangs": while true { sleep(60) }
    case "exits": exit(0)
    case "throws": throw CocoaError(.fileNoSuchFile)
    default: break
    }
}
let tests = ["first", "fails", "afterFailure", "hangs", "afterHang", "exits", "afterExit", "throws", "last"]

switch environment["RUNNER_TEST_ROLE"] {
case "suite":
    var suite = SuiteRunner()
    for name in tests {
        try await suite.run(name) {
            // What a test leaves in its home must not be there for the next one.
            let left = URL(fileURLWithPath: environment["RUNNER_TEST_HOME"]!).appendingPathComponent("left")
            precondition(!FileManager.default.fileExists(atPath: left.path), "\(name) sees what an earlier test left")
            try Data().write(to: left)
            try body(name)
        }
    }
    try suite.finish()
case "old":
    // The suite as it was until 2026-12-23: every test in one process, called one after another.
    for name in tests { try body(name) }
default:
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-runner-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: log) }
    func start(_ role: String, _ extra: [String: String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.environment = environment.merging(["RUNNER_TEST_ROLE": role, "RUNNER_TEST_LOG": log.path]) { $1 }
            .merging(extra) { $1 }
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
    func names() throws -> [String] {
        try String(contentsOf: log, encoding: .utf8).split(separator: " ").map(String.init)
    }
    func run(_ extra: [String: String] = [:]) throws -> (SuiteRunner.Outcome, [String]) {
        try Data().write(to: log)
        let outcome = try SuiteRunner.runAll(quietLimit: 3) {
            let home = log.appendingPathExtension(UUID().uuidString)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            return (try start("suite", $0.merging(extra) { $1 }.merging(["RUNNER_TEST_HOME": home.path]) { $1 }),
                    { try? FileManager.default.removeItem(at: home) })
        }
        return (outcome, try names())
    }
    let (outcome, order) = try run()
    precondition(outcome.failed == ["fails", "hangs", "exits", "throws"] && outcome.passed == 5, outcome.summary)
    precondition(order == tests, "every test runs once, in order: \(order)")
    precondition(outcome.summary == "Session tab suite: FAILED 4 of 9: fails, hangs, exits, throws", outcome.summary)

    let good = ["first", "afterFailure", "last"].joined(separator: ",")
    let (passing, _) = try run([SuiteRunner.pickKey: good])
    precondition(passing.failed.isEmpty && passing.summary == "Session tab suite: 3 tests passed", passing.summary)
    let (broken, brokenOrder) = try run([SuiteRunner.pickKey: good, SuiteRunner.breakKey: "afterFailure"])
    precondition(broken.failed == ["afterFailure"] && brokenOrder == ["first", "last"], broken.summary)
    let (misspelled, _) = try run([SuiteRunner.pickKey: "first,nosuch"])
    precondition(!misspelled.failed.isEmpty, "a test name that doesn't exist fails the run")
    print("Session tab runner: a test that fails, hangs, exits or throws is reported and the later ones still run")

    // Negative control: the old way stops at the first failure.
    try Data().write(to: log)
    let old = try start("old", [:])
    old.waitUntilExit()
    let oldOrder = try names()
    precondition(old.terminationStatus != 0 && oldOrder == ["first", "fails"], "\(oldOrder)")
    print("Session tab runner control: called one after another in one process, 7 of 9 tests never ran")
}
