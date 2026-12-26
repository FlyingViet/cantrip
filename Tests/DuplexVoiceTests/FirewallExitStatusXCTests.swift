import XCTest
@testable import Cantrip

/// The personal-agent firewall and `$?`, through the real rule library, agent store and gate: a command that
/// prints or keeps an exit status runs, and one that could reach another project doesn't.
@MainActor
final class FirewallExitStatusXCTests: XCTestCase {
    private var root: URL!
    private var home: URL!
    private var policy: AgentCompiledPolicy!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("firewall-status-\(UUID().uuidString)")
        home = root.appendingPathComponent("home")
        // The first one is what a command that can't be read is said to reach. `app1` can be reached with `app$?`.
        let blocked = ["worktrees/7FD4-unrelated", "repos/app1", "repos/app-repo", "repos/123"].map(home.appendingPathComponent)
        for folder in blocked + ["work", "repos/own"].map(home.appendingPathComponent) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("fixture\n".utf8).write(to: folder.appendingPathComponent("App.swift"))
        }
        let library = SharedRuleLibrary(fileURL: root.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: root.appendingPathComponent("agents.json"), ruleLibrary: library)
        let agent = try store.create(.init(name: "Personal Ops", subtitle: "Daily summary", canAccessCodingProjects: false))
        policy = try XCTUnwrap(store.compiledPolicy(for: agent.id, blockedProjectPaths: blocked.map(\.path)))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func denies(_ command: String) -> Bool {
        let workdir = home.appendingPathComponent("work").path
        let context = AgentPolicyContext(
            home: AgentPolicyMatcher.canonical(home.path), worktree: AgentPolicyMatcher.canonical(workdir), project: nil,
            temporaryRoots: ["/tmp"], repository: { _ in nil }, gitAuthor: { _ in nil })
        let outcome = AgentPolicyGate.decide(.shell(command), guardrail: .unattended, approval: .automatic, label: "Daily summary",
                                             workdir: workdir, policy: AgentPolicyDocument(rules: []), context: context,
                                             agentPolicy: policy, evaluateHooks: false)
        guard case .deny(let reason, _) = outcome else { return false }
        XCTAssertTrue(reason.contains("personal-agent firewall"), "\(command): \(reason)")
        return true
    }

    /// What the gate decided, for the verification gate.
    private func record(_ commands: [String], reaches: Bool, as name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = commands.map { ["command": $0, "reaches": reaches, "denied": denies($0)] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func testAnExitStatusReachesNoProject() throws {
        let commands = [
            // The refused command's shape: a query from a file, its status, the errors, then a script that reads the result.
            """
            cd ~/repos/own && dbtool query --linked -o json "$(cat /tmp/q.sql)" > /tmp/q_out.txt 2>/tmp/q_err.txt; echo exit=$?; tail -c 300 /tmp/q_err.txt; /usr/bin/python3 - <<'EOF'
            s=open('/tmp/q_out.txt').read()
            print(s[s.find('['):], {'a': 1})
            EOF
            """,
            "true; echo $?",
            "true; echo exit=$?",
            "true; echo status:$?/$?",
            "true; rc=$?; echo done",
            "true; export RC=$?",
            "cd ~/repos; true; echo exit=$?",
            "cd ~/worktrees; true; echo $?",
            "bash -c 'true; echo exit=$?'",
            "cat ~/repos/own$?/App.swift",
        ]
        for command in commands { XCTAssertFalse(denies(command), "refused: \(command)") }
        XCTAssertFalse(denies("true; echo \"exit=$?\""), "a quoted status was never refused")
        try record(commands, reaches: false, as: "firewall_exit_status.json")
    }

    func testAProjectReachedWithAnExitStatusStaysBlocked() throws {
        let commands = [
            "true; echo exit=$?; cat ~/repos/app-repo/App.swift",
            "cd ~/worktrees/7FD4-unrelated && git status; echo exit=$?",
            "cat ~/repos/app-repo/$?",
            "false; cat ~/repos/app$?/App.swift",
            "false; cat ~/repos/app\"$?\"/App.swif?",
            "cd ~/repos; false; cat app$?/App.swift",
            "false; P=~/repos/app$?; cat $P/App.swift",
            "cat ~/repos/$?$?$?/App.swift",
            "cat ~/repos/$?/App.swift",
            "cat ~/repos/$?/../app-repo/App.swift",
            "cat ~/repos/{own,app$?}/App.swift",
            "false; bash -c 'cat ~/repos/app$?/App.swift'",
            "true; echo hi > ~/repos/app$?/App.swift",
            // Not an exit status: the process ID before a wildcard, an unknown variable, and too many to try.
            "echo $$?", "cat ~/$X$?/App.swift", "cat ~/repos/$X?", "echo $?$?$?$?",
        ]
        for command in commands { XCTAssertTrue(denies(command), "allowed: \(command)") }
        try record(commands, reaches: true, as: "firewall_exit_status_blocked.json")
    }
}
