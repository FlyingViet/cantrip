import XCTest
@testable import Cantrip

/// The built-in message rule through the real gate, as a policy file saved before this change holds it: a real
/// send asks every time, and a command that only reads never does.
final class MessageRuleXCTests: XCTestCase {
    private var folder: URL!
    private var policy: AgentPolicyDocument!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("message-rule-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The rule's words as saved by an older host, with an address of the user's own added.
        let saved = #"""
        {"version":1,"revision":7,"enabled":true,"rules":[{"id":"outbound-messages","effect":"ask","enabled":true,"source":"default",
        "reason":"Messages, emails and posts can't be unsent.","askEveryTime":true,"mcp":["*"],"verbs":["send","post","reply"],
        "commands":["re:^messages-send\\b(?!.*--detect)","sendmail","msmtp","mail","mailx",
        "re:^osascript\\b.*\\b(messages|mail|messenger|whatsapp|discord|slack|telegram)\\b.*\\b(send|keystroke|click|return)\\b",
        "re:\\b(slack\\.com/api/chat\\.post|api\\.sendgrid\\.com)\\b"]}]}
        """#
        let file = folder.appendingPathComponent("policy.json")
        try Data(saved.utf8).write(to: file)
        let store = AgentPolicyStore(url: file)
        policy = store.current()
        XCTAssertNil(store.loadError)
        XCTAssertEqual(policy.rules.map(\.id), ["outbound-messages"])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func outcome(_ command: String) -> AgentPolicyOutcome {
        AgentPolicyGate.decide(.shell(command), guardrail: nil, approval: .automatic, label: "Tab", workdir: folder.path,
                               policy: policy, context: .current(workdir: folder.path), evaluateHooks: false)
    }

    private func asks(_ command: String) -> Bool {
        if case .ask = outcome(command) { return true }
        return false
    }

    /// What the gate decided, for the verification gate.
    private func record(_ commands: [String], sends: Bool, as name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rows = commands.map { ["command": $0, "sends": sends, "asks": asks($0)] as [String: Any] }
        try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func testCommandsThatOnlyReadDoNotAsk() throws {
        let probe = #"osascript -e 'with timeout of 5 seconds' -e 'tell application "Mail" to return (count of accounts)' -e 'end timeout' 2>&1"#
        // A stand-in for the app's own program, and a tool of the user's own with the same file name.
        let app = folder.appendingPathComponent("Mail.app/Contents/MacOS/Mail")
        let tool = folder.appendingPathComponent("build/Mail")
        for file in [app, tool] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: file)
        }
        let reads = [
            probe,
            "date; time \(probe); sysctl vm.swapusage",
            "( \(probe) ); echo done",
            #"osascript -e 'tell application "Mail" to return {name of every window, visible of every window}'"#,
            #"osascript -e 'if application "Mail" is running then' -e 'tell application "Mail" to return (count of accounts)' -e 'else' -e 'return "not running"' -e 'end if'"#,
            #"osascript -e 'tell application "System Events" to tell process "Mail"' -e 'set out to ""' -e 'repeat with w in windows' -e 'set out to out & (name of w) & linefeed' -e 'end repeat' -e 'return out' -e 'end tell'"#,
            "osascript <<'EOF'\ntell application \"Mail\" to return unread count of inbox\nEOF",
            "open -g -a Mail",
            "\(app.path) >/dev/null 2>&1 &",
            "$D/Mail.app/Contents/MacOS/Mail &",
            "build/Mail --version",
        ]
        for command in reads { XCTAssertFalse(asks(command), "asked for: \(command)") }
        try record(reads, sends: false, as: "message_reads.json")
    }

    func testRealSendsAskEveryTime() throws {
        // The sender under another name is still the sender.
        let link = folder.appendingPathComponent("Mail")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/mail")
        let sends = [
            #"osascript -e 'tell application "Messages" to send "hi" to buddy "x"'"#,
            #"osascript -e 'tell application "Mail" to send (first message of drafts)' -e 'return 1'"#,
            #"osascript -e 'set send to 1' -e 'tell application "Messages" to send "hi" to buddy "x"'"#,
            #"osascript -e 'tell application "System Events" to tell process "Messenger" to keystroke "hi"'"#,
            #"osascript -e 'tell application "Slack" to activate' -e 'tell application "System Events" to keystroke return'"#,
            #"osascript -e 'tell application "System Events" to tell process "Mail" to click button "Send" of window 1'"#,
            #"osascript -e 'tell application "Mail" to return 1' -e "$MORE""#,
            #"osascript -e 'tell application "Mail" to return (count of accounts)' && mail -s hi x"#,
            "osascript <<'EOF'\ntell application \"Messages\"\n  send \"hi\" to buddy \"x\"\nend tell\nEOF",
            "osascript -e 'tell application \"Mail\"\nsend m\nend tell'",
            "mail -s hi x", "Mail -s hi x", "/usr/bin/Mail -s hi x", "\(link.path) -s hi x", "mailx x", "sendmail x",
            "/usr/sbin/sendmail x", "msmtp x", "messages-send someone hi", "Scripts/messages-send someone hi",
            "curl https://api.sendgrid.com/v3/x",
        ]
        for command in sends {
            guard case .ask(_, _, let first, _, _) = outcome(command), case .ask(_, _, let second, _, _) = outcome(command) else {
                XCTFail("didn't ask for: \(command)")
                continue
            }
            XCTAssertNotEqual(first, second, "one approval would cover the next: \(command)")
        }
        try record(sends, sends: true, as: "message_sends.json")
    }
}
