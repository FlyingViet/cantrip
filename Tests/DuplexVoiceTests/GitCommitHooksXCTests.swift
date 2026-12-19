import XCTest
@testable import Cantrip

/// The commit-msg hook (`GitCommitHooks`) rejects an email address at commit time with the privacy
/// scan's rule, in every worktree of a repository that carries it.
final class GitCommitHooksXCTests: XCTestCase {
    /// Built at runtime so the repository never contains an address the privacy scan rejects.
    private static let anthropicNoreply = "noreply" + "@" + "anthropic.com"
    private var temp: URL!
    private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("commit-attr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: temp)
    }

    @discardableResult
    private func git(_ dir: URL, _ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", dir.path] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "FlyingViet"; env["GIT_COMMITTER_NAME"] = "FlyingViet"
        env["GIT_AUTHOR_EMAIL"] = "1+FlyingViet@users.noreply.github.com"; env["GIT_COMMITTER_EMAIL"] = env["GIT_AUTHOR_EMAIL"]
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try? process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// A repository that carries the rule, like the Cantrip monorepo.
    private func makeRepo() throws -> URL {
        let repo = temp.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Scripts/git-hooks"), withIntermediateDirectories: true)
        let rule = repo.appendingPathComponent(GitCommitHooks.ruleScript)
        try FileManager.default.copyItem(at: repoRoot.appendingPathComponent(GitCommitHooks.ruleScript), to: rule)
        git(repo, ["init", "-q", "-b", "main"])
        git(repo, ["config", "commit.gpgsign", "false"])
        git(repo, ["add", "."])
        XCTAssertEqual(git(repo, ["commit", "-q", "-m", "Add the rule"]).status, 0)
        return repo
    }

    func testHookRejectsAnEmailAtCommitTimeInEveryWorktreeAndAcceptsACleanMessage() throws {
        let repo = try makeRepo()
        guard case .installed(let hook) = GitCommitHooks.install(worktree: repo.path) else { return XCTFail("not installed") }
        XCTAssertEqual(GitCommitHooks.install(worktree: repo.path), .current(hook), "idempotent")
        // A child-tab-style worktree shares the hook.
        let child = temp.appendingPathComponent("child", isDirectory: true)
        XCTAssertEqual(git(repo, ["worktree", "add", "-q", "-b", "child", child.path]).status, 0)
        for dir in [repo, child] {
            try Data("x\n".utf8).write(to: dir.appendingPathComponent("f-\(dir.lastPathComponent).txt"))
            git(dir, ["add", "."])
            let bad = git(dir, ["commit", "-q", "-m", "Change\n\nCo-Authored-By: Claude Opus 5.5 <\(Self.anthropicNoreply)>"])
            print("HOOK-REJECT [\(dir.lastPathComponent)] exit=\(bad.status)\n\(bad.output)")
            XCTAssertNotEqual(bad.status, 0)
            XCTAssertTrue(bad.output.contains("line 3: \(Self.anthropicNoreply)"), bad.output)
            let good = git(dir, ["commit", "-q", "-m", "Change\n\nCo-Authored-By: Claude Opus 5.5"])
            print("HOOK-ACCEPT [\(dir.lastPathComponent)] exit=\(good.status) log=\(git(dir, ["log", "-1", "--format=%B"]).output.debugDescription)")
            XCTAssertEqual(good.status, 0, good.output)
        }
    }

    func testForeignCommitMsgHookIsLeftAlone() throws {
        let repo = try makeRepo()
        let hooks = repo.appendingPathComponent(".git/hooks")
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        let theirs = hooks.appendingPathComponent("commit-msg")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: theirs)
        guard case .foreignHook = GitCommitHooks.install(worktree: repo.path) else { return XCTFail("must not overwrite") }
        XCTAssertEqual(try String(contentsOf: theirs, encoding: .utf8), "#!/bin/sh\nexit 0\n")
    }

    func testRepositoryWithoutTheRuleIsUntouched() throws {
        let plain = temp.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        git(plain, ["init", "-q"])
        XCTAssertEqual(GitCommitHooks.install(worktree: plain.path), .notApplicable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathComponent(".git/hooks/commit-msg").path))
    }
}
