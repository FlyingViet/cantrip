import XCTest
@testable import Cantrip

/// The one route for a cleanup the user approved: the policy refuses the delete itself, `cantrip delete`
/// shows the whole list on one card, and after a yes exactly that list is gone.
final class ApprovedDeletionXCTests: XCTestCase {
    private var root: URL!
    private var tab: String { root.appendingPathComponent("home/project").path }
    private var outside: URL { root.appendingPathComponent("home/old") }
    private var list: URL { root.appendingPathComponent("home/project/list.txt") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: AgentPolicyMatcher.canonical(FileManager.default.temporaryDirectory.path))
            .appendingPathComponent("approved-deletion-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: tab, withIntermediateDirectories: true)
        for name in ["a", "b with space", "keep"] {
            let folder = outside.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 20_000).write(to: folder.appendingPathComponent("file"))
        }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func gate(_ command: String) -> AgentPolicyOutcome { gate(.shell(command)) }

    private func gate(_ request: CantripHomeActionRequest) -> AgentPolicyOutcome {
        // The fixture's folders are temporary ones, so the usual temporary folders don't count here.
        var context = AgentPolicyContext(home: root.appendingPathComponent("home").path, worktree: tab, project: nil, temporaryRoots: [])
        context.repository = { _ in nil }
        var policy = AgentPolicyDocument.starter
        policy.rules.append(.init(id: "everything", effect: .allow, reason: "Imported.", commands: ["*"]))
        return AgentPolicyGate.decide(request, guardrail: nil, approval: .automatic, label: "Notes tab", workdir: tab,
                                      policy: policy, context: context, evaluateHooks: false)
    }

    private func run(_ command: String) -> (code: Int32, said: String, log: [String]) {
        var said: [String] = [], log: [String] = []
        let arguments = Array(ShellCommandText.plainWords(command).dropFirst(2))
        let code = ApprovedDeletion.run(arguments, say: { said.append($0) }, log: { log.append($0) })
        return (code, said.joined(separator: "\n"), log)
    }

    private func left() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: outside.path).sorted() }

    private func write(_ paths: [String]) throws { try Data((paths.joined(separator: "\n") + "\n").utf8).write(to: list) }

    func testTheWholeRoute() throws {
        let targets = [outside.appendingPathComponent("a").path, outside.appendingPathComponent("b with space").path]
        try write(targets)
        // Any way that isn't the card is refused, and the refusal names the card.
        for command in ["rm -rf '\(targets[0])'", "tr '\\n' '\\0' < list.txt | xargs -0 rm -rf", "while read -r f; do rm -rf \"$f\"; done < list.txt"] {
            guard case .deny(let reason, let by) = gate(command) else { return XCTFail("\(command) ran") }
            XCTAssertEqual(by, "Cantrip policy (deletes-outside-workspace)")
            XCTAssertTrue(reason.contains("`cantrip delete --list FILE`"), reason)
        }
        let check = "cantrip delete --list '\(list.path)'"
        XCTAssertTrue(gate(check).explicitlyAllowed, "checking a list asks nothing")
        let checked = run(check)
        XCTAssertEqual(checked.code, 0)
        XCTAssertEqual(try left(), ["a", "b with space", "keep"], "and removes nothing")

        let command = try XCTUnwrap(checked.said.split(separator: "\n").last.map(String.init))
        guard case .ask(let title, let detail, let scope, _, _) = gate(command), case .ask(_, _, let again, _, _) = gate(command) else {
            return XCTFail("no card for \(command)")
        }
        XCTAssertTrue(title.hasPrefix("Notes tab wants to delete 2 items ("), title)
        for target in targets { XCTAssertTrue(detail.contains("\(target) ("), detail) }
        XCTAssertNotEqual(scope, again, "a yes covers one call")
        var typed = CantripHomeActionRequest.shell(command)
        typed.taskInput = true
        guard case .ask = gate(typed) else { return XCTFail("typed into a running task, it needs the card too") }

        let done = run(command)  // what the backend does after the yes
        XCTAssertEqual(done.code, 0, done.said)
        XCTAssertEqual(try left(), ["keep"])
        XCTAssertEqual(done.log.count, 2)
        print("approved deletion: refused without a card, one card for 2 items, then exactly those removed")
    }

    func testAListChangedAfterTheCardRemovesNothing() throws {
        try write([outside.appendingPathComponent("a").path])
        let command = try XCTUnwrap(run("cantrip delete --list '\(list.path)'").said.split(separator: "\n").last.map(String.init))
        try write([outside.appendingPathComponent("keep").path])
        XCTAssertEqual(run(command).code, 1)
        XCTAssertEqual(try left(), ["a", "b with space", "keep"])
        guard case .deny(let reason, _) = gate(command) else { return XCTFail("asked about a list that changed") }
        XCTAssertTrue(reason.contains("The list changed"), reason)
    }

    func testAListThatCannotBeShownAsItIsAsksNothing() throws {
        let link = outside.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent("keep"))
        let good = outside.appendingPathComponent("a").path
        for bad in ["relative/path", "\(good)/..", "\(good)/", "/", "/Users", NSHomeDirectory(), "/System/Library", "/Volumes/Disk",
                    outside.appendingPathComponent("missing").path, link.appendingPathComponent("file").path] {
            try write([good, bad])
            let checked = run("cantrip delete --list '\(list.path)'")
            XCTAssertEqual(checked.code, 1, "\(bad) was accepted")
            XCTAssertTrue(checked.said.hasPrefix(bad), checked.said)
        }
        try write([])
        XCTAssertEqual(run("cantrip delete --list '\(list.path)'").code, 1, "an empty list")
        try write([good, good])
        XCTAssertTrue(run("cantrip delete --list '\(list.path)'").said.contains("To delete 1 item ("), "the same path twice counts once")
        let many = try (0...ApprovedDeletion.mostPaths).map { number -> String in
            let file = root.appendingPathComponent("home/many-\(number)")
            try Data().write(to: file)
            return file.path
        }
        try write(many)
        XCTAssertEqual(run("cantrip delete --list '\(list.path)'").code, 1, "more than one card shows")
        // A link itself can go; what it points to stays.
        try write([link.path])
        XCTAssertEqual(run(try XCTUnwrap(run("cantrip delete --list '\(list.path)'").said.split(separator: "\n").last.map(String.init))).code, 0)
        XCTAssertEqual(try left(), ["a", "b with space", "keep"])
    }

    func testTheCommandHiddenInAnotherIsRefused() throws {
        try write([outside.appendingPathComponent("a").path])
        let command = try XCTUnwrap(run("cantrip delete --list '\(list.path)'").said.split(separator: "\n").last.map(String.init))
        let script = root.appendingPathComponent("home/project/clean.sh")
        try Data("#!/bin/sh\n\(command)\n".utf8).write(to: script)
        for hidden in ["\(command); ls", "ls && \(command)", "sh clean.sh", "eval \"\(command)\"", "H=1 \(command) &"] {
            guard case .deny(_, let by) = gate(hidden) else { return XCTFail("\(hidden) wasn't refused") }
            XCTAssertEqual(by, "Cantrip policy (deletes-outside-workspace)")
        }
    }

    /// The Watch shows 800 characters. A yes covers every path, so a longer list has no Approve there; another
    /// long approval keeps it.
    func testTheWatchHasNoApproveForAListItCuts() throws {
        func blocks(_ detail: String) -> [String]? {
            let request = InputRequestSnapshot(id: UUID(), kind: .approval, source: "Cantrip policy", title: "Agent wants to delete items",
                                               detail: detail, expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970)
            return WatchSurfaceBuilder.fromInput(request, sessionID: UUID())?.blocks.map(\.type)
        }
        let long = (1...60).map { "/Users/fixture/Library/Caches/folder-\($0) (1 MB)" }.joined(separator: "\n")
        XCTAssertEqual(blocks(ApprovedDeletion.warning + "\n\n/Users/fixture/a (1 MB)"), ["approval"])
        XCTAssertEqual(blocks(ApprovedDeletion.warning + "\n\n" + long), ["text"])
        XCTAssertEqual(blocks(long), ["approval"])
    }
}
