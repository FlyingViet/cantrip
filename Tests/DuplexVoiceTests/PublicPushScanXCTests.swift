import XCTest
@testable import Cantrip

/// The privacy scan of a push of a new branch, through the real gate and real repositories: the outgoing
/// commits are read, also when the same command line makes the branch, and only a clean scan lets it run.
final class PublicPushScanXCTests: XCTestCase {
    private var root: URL!
    private var work: String!
    private let commit = "git -c user.name=Bot -c user.email=bot@users.noreply.github.com commit -q"
    /// Built here so this file holds no address for the repository's own scan.
    private let address = "someone" + "@example.org"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("push-scan-\(UUID().uuidString)")
        work = root.appendingPathComponent("work").path
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        try sh("git -c init.defaultBranch=main init -q --bare ../public.git && git -c init.defaultBranch=main init -q . "
               + "&& git remote add origin ../public.git && echo a > a && git add a && \(commit) -m first && git push -q origin main")
        // One clean commit that isn't on the remote, and a branch with a private detail.
        try sh("git checkout -q -b found && echo 'contact: \(address)' > b && git add b && \(commit) -m found && git checkout -q main "
               + "&& echo c > c && git add c && \(commit) -m clean")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    private func sh(_ script: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        process.currentDirectoryURL = URL(fileURLWithPath: work)
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"] { environment[key] = nil }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, script)
    }

    /// nil when the push runs without asking, else the approval card's text.
    private func card(_ command: String) -> String? {
        let policy = AgentPolicyDocument(rules: [.init(id: "public-push", effect: .ask, reason: "Public.", commands: ["git push"], privacyScan: true)])
        var context = AgentPolicyContext.current(workdir: work)
        context.repository = { _ in nil }
        let outcome = AgentPolicyGate.decide(.shell(command), guardrail: nil, approval: .ask, label: "Tab", workdir: work,
                                             policy: policy, context: context, evaluateHooks: false)
        if case .ask(_, let detail, _, _, _) = outcome { return detail }
        XCTAssertEqual(outcome, .allow(by: "Cantrip policy (public-push, privacy scan clean)"), command)
        return nil
    }

    func testANewBranchIsScannedBeforeItsFirstPush() throws {
        try sh("git branch clean")
        let clean = [
            "git push -q origin clean", "git push -u origin clean",
            "git checkout -qb fix && git push -q origin fix", "git switch -c fix && git push -u origin fix 2>&1 | tail -5",
            "cd \(work!) && git switch -q -c fix origin/main && git push -u origin HEAD", "git branch fix; git push origin fix:fix",
            "git checkout -b one && git checkout -b two one && git push origin two",
        ]
        for command in clean { XCTAssertNil(card(command), command) }
        XCTAssertEqual(AgentPolicyPrivacyScan.scan(folder: work, push: ["git", "push", "origin", "fix"], privateTerms: [],
                                                   newBranches: ["fix": "HEAD"]).commits, 1, "the outgoing commit is read")

        let found = [
            "git push -q origin found", "git push -u origin found",
            "git checkout -qb fix found && git push -q origin fix", "git switch -c fix found && git push -u origin HEAD",
            "git branch fix found; git push origin fix", "git checkout -b one found && git checkout -b two one && git push origin two",
        ]
        for command in found { XCTAssertTrue(card(command)?.contains("email address: \(address)") == true, command) }

        // What the push would send can't be read before the line runs.
        let unread = [
            "git push origin nowhere", "git checkout -b fix nowhere && git push origin fix",
            "git checkout -qb fix && git add -A && git commit -qm x && git push -q origin fix",
            "make build && git checkout -b fix && git push origin fix", "./setup.sh; git switch -c fix && git push origin fix",
            "git switch -c fix && git merge found && git push origin fix", "git checkout main && git checkout -b fix && git push origin fix",
            "git branch fix found; git branch fix main; git push -u origin fix",
            "git checkout -b fix - && git push -u origin fix", "git switch -c fix @{-1} && git push -u origin fix",
            "git switch -c fix $START && git push origin fix", "git switch -c fix $(cat start) && git push origin fix",
            "echo x > .git/HEAD; git switch -c fix && git push origin fix",
            "cd .. && git switch -c fix && cd work && git push origin fix",
            "for b in 1 2; do git switch -c fix; git push origin fix; git commit -qam x; done",
        ]
        for command in unread { XCTAssertTrue(card(command)?.contains("couldn't run (git log failed)") == true, command) }

        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = [("clean", clean), ("found", found), ("unread", unread)].flatMap { kind, commands in
            commands.map { command in
                // `named`: what a scan of only the names in the push says, all it looked at before.
                ["command": command.replacingOccurrences(of: work, with: "/work"), "kind": kind, "asks": card(command) != nil,
                 "named": AgentPolicyPrivacyScan.scan(folder: work, push: pushWords(command), privateTerms: []).isClean] as [String: Any]
            }
        }
        try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("push_scans.json"), options: .atomic)
    }

    private func pushWords(_ command: String) -> [String] {
        AgentPolicyMatcher(request: .shell(command), context: .current(workdir: work)).runs.map(\.words).first { $0.starts(with: ["git", "push"]) } ?? []
    }
}
