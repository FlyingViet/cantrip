import XCTest
@testable import Cantrip

/// The "approval before spending" guardrail, through the real rule library, agent store and compiled policy:
/// it asks for commands and tools that can spend money, not for text that mentions a payment word.
@MainActor
final class SpendingGuardrailXCTests: XCTestCase {
    private var folder: URL!
    private var policy: AgentCompiledPolicy!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("spending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = SharedRuleLibrary(fileURL: folder.appendingPathComponent("rules.json"))
        let store = SpecialistAgentStore(fileURL: folder.appendingPathComponent("agents.json"), ruleLibrary: library)
        let rule = try library.create(instruction: "Ask before spending", kind: .guardrail, category: "safety", enabled: true,
                                      autoAttachToNewAgents: false,
                                      guardrailSpec: AgentGuardrailSpec(preset: .approvalBeforeSpending))
        let agent = try store.create(SpecialistAgentCreateInput(
            name: "Site Reporter", subtitle: "Daily report", sharedRuleLinks: [AgentRuleLink(ruleID: rule.id, paused: false)]))
        policy = try XCTUnwrap(store.compiledPolicy(for: agent.id, blockedProjectPaths: []))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func asks(_ request: CantripHomeActionRequest) -> Bool {
        let outcome = policy.evaluate(request, context: .current(workdir: "/tmp"), label: "Site Reporter")
        if case .ask = outcome { return true }
        return false
    }

    private func asks(_ command: String) -> Bool { asks(CantripHomeActionRequest(kind: .shell, command: command)) }

    /// What the guardrail decided, for the verification gate.
    private func record(_ commands: [String], spends: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = commands.map { ["command": $0, "spends": spends, "asks": asks($0)] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(spends ? "spending_commands.json" : "harmless_commands.json"), options: .atomic)
    }

    func testTextSearchesPathsAndGitDoNotAsk() throws {
        let harmless = [
            #"echo "abc in live checkout""#,
            "git checkout main",
            #"grep -i "transfer|paypal" file.log"#,
            #"sqlite3 -readonly data.db "SELECT name FROM items WHERE name LIKE '%PayPal%'""#,
            #"sqlite3 ./data.db "select count(*) from rows where kind = 'transfer'" | head -3"#,
            "echo abc IS in live checkout",
            "printf '%s\\n' 'transfer done'",
            #"cd /srv/site && (git merge-base --is-ancestor abc HEAD && echo "abc in live checkout" || echo "abc NOT in live checkout"); grep -o '"n":[0-9]*' a.log | tail -3"#,
            #"echo "--- live checkout"; git status -sb | head -3; python3 report.py"#,
            #"echo "HEAD $(git rev-parse --short HEAD) in live checkout""#,
            #"grep -n -i -E "live checkout|behind" "/srv/my notes/site.md" | cut -c1-400 | head -20"#,
            "git -C /srv/site checkout -b fix && git commit -m 'stripe checkout page'",
            "cat docs/checkout/pay.md 2>/dev/null | wc -l",
            "ls /srv/checkout 2>&1",
            "cd /srv/checkout && make test",
            #"find . -name "checkout*" -not -path "./.git/*""#,
            #"bash -c 'echo "in live checkout"'"#,
            "env LC_ALL=C grep -c paypal a.log",
            "git ls-files | xargs grep -n checkout",
            #"sed -n '/checkout/p' a.log"#,
            #"if grep -q paypal a.log; then echo "paypal seen"; fi"#,
            "echo 'in live checkout' >> notes.md",
            "cat <<'EOF'\nlive checkout\nEOF",
            "make test # after the checkout",
        ]
        for command in harmless {
            // The words alone, all the rule looked at before, find every one of these.
            XCTAssertTrue(SpendingShellCommand.mentions(command), "no payment word in: \(command)")
            XCTAssertFalse(asks(command), "asked for: \(command)")
        }
        try record(harmless, spends: false)
    }

    func testCommandsThatCanSpendStillAsk() throws {
        let spending = [
            "stripe charges create --amount 500",
            "bash -c 'stripe charges create --amount 500'",
            #"bash -lc "echo ok && stripe payouts create""#,
            "/bin/sh -c 'env A=b stripe charges create'",
            "env MODE=live stripe charges create",
            "FOO=bar timeout 5 stripe charges create",
            "sudo stripe charges create",
            "npx stripe charges create",
            "echo 500 | stripe charges create",
            "echo 'stripe charges create' | bash",
            "printf 'stripe charges create' | cat | sh",
            "(echo 'stripe charges create') | sh",
            "{ echo 'stripe charges create'; } | sh",
            "for x in 1 2; do echo stripe charges create; done | sh",
            "bash <<< 'stripe charges create'",
            "bash <(echo stripe charges create)",
            "bash <<'EOF'\nstripe charges create\nEOF",
            "echo 'stripe charges create' > run.sh",
            "echo 'stripe charges create' > a.txt; bash a.txt",
            "echo 'stripe charges create' | tee a.txt && bash a.txt",
            #"X="stripe charges create"; $X"#,
            "for c in pay transfer; do acme $c 500; done",
            #"echo "$(stripe charges create)""#,
            "echo `stripe charges create`",
            #"eval "stripe charges create""#,
            #"echo in live checkout; stripe charges create"#,
            "echo checkout && ./pay.sh",
            "curl -X POST https://api.stripe.com/v1/charges -d amount=500",
            "wget --post-data=a=1 https://www.paypal.com/x",
            "bash -c 'curl https://api.stripe.com/v1/charges -d amount=500'",
            "cat pay.json | curl -d @- https://bank.example/x",
            "echo '{\"type\":\"transfer\"}' | http POST bank.example/x",
            "echo pay 500 > /dev/tcp/bank.example/80",
            "python3 -c 'import stripe; stripe.Charge.create()'",
            "python3 pay.py", "node checkout.js", "npm run checkout", "acme transfer --to a --amount 5",
            "git -c alias.x='!stripe charges create' x",
            "git config alias.x '!stripe charges create'",
            "git rebase --exec 'stripe charges create' main",
            "git pay", "GIT_SSH_COMMAND='stripe charges create' git fetch",
            "find . -name x -exec stripe charges create ';'",
            "ls | xargs -I{} stripe charges create {}",
            #"sqlite3 a.db ".shell stripe charges create""#,
            #"sqlite3 a.db "insert into transfer values (1)""#,
            #"awk 'BEGIN { system("stripe charges create") }'"#,
            "rg --pre 'stripe' x", "./echo pay 500", "echo \\ #; stripe charges create",
            "pay() { acme \"$@\"; }; pay 500", "echo 'pay",
            "alias e='stripe charges create'; e",
        ]
        for command in spending { XCTAssertTrue(asks(command), "did not ask for: \(command)") }
        try record(spending, spends: true)
        var typed = CantripHomeActionRequest(kind: .shell, command: "echo pay 500")
        typed.taskInput = true
        XCTAssertTrue(asks(typed), "text typed into a running program")
    }

    func testMCPLookupsDoNotAskAndSpendingToolsDo() {
        func tool(_ server: String, _ name: String) -> Bool { asks(CantripHomeActionRequest(kind: .mcp, server: server, tool: name)) }
        for (server, name) in [
            ("seats_aero", "list_transfer_partners"), ("seats_aero", "list_transfer_program_mileage_programs"),
            ("uber", "uber_eats_track_order"), ("uber", "uber_eats_orders"), ("homelab", "firefly_spending"),
            ("homelab", "firefly_transactions"), ("revenuecat", "list-purchases"),
        ] { XCTAssertFalse(tool(server, name), "\(server)/\(name)") }
        for (server, name) in [
            ("uber", "uber_eats_place_order"), ("bank", "wallet-withdraw"),
            ("bank", "transfer"), ("bank", "create_payment"), ("shop", "checkout"), ("shop", "list_and_purchase"),
            ("other", "list_transfer_partners"),
        ] { XCTAssertTrue(tool(server, name), "\(server)/\(name)") }
    }
}
