import Foundation

// Agent policy: rule matching, precedence, project overrides and storage. Fixture paths only.

func check(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    if !condition {
        print("FAILED (line \(line)): \(message())")
        exit(1)
    }
}

let home = "/Users/fixture"
let app = home + "/Coding/app"
let other = home + "/Coding/other"
var author = "Someone Else <someone@example.com>"
var context = AgentPolicyContext(
    home: home, worktree: app, project: app,
    temporaryRoots: ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/folders/xy/T"]
)
context.repository = { folder in
    if folder == app || folder.hasPrefix(app + "/") {
        return AgentPolicyRepository(root: app, remote: "git@github.com:example/app.git")
    }
    if folder == other || folder.hasPrefix(other + "/") {
        return AgentPolicyRepository(root: other, remote: "https://github.com/example/other.git")
    }
    return nil
}
context.gitAuthor = { _ in author }
var calendar = Calendar(identifier: .gregorian)
calendar.timeZone = TimeZone(identifier: "UTC")!
context.calendar = calendar
func at(_ hour: Int, _ minute: Int) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: hour, minute: minute))!
}
context.now = at(12, 0)

let personal: [AgentPolicyRule] = [
    .init(id: "no-store-cli", effect: .deny, reason: "Install apps another way.", commands: ["mas"]),
    .init(id: "keychain-lock", effect: .deny, reason: "Keep the keychain unlocked for builds.",
          commands: [#"re:^security set-keychain-settings\b.*\s-[a-z]*[lu]"#]),
    .init(id: "restart-window", effect: .deny, reason: "Scheduled tasks are running.",
          commands: ["@cantrip-restart"], hours: ["21:45-22:50", "23:30-00:30"]),
    .init(id: "notes-read-only", effect: .deny, reason: "The notes server is read-only.",
          mcp: ["notes/*"], verbs: AgentPolicyRule.mutatingVerbs),
    .init(id: "bitwarden-no-delete-or-send", effect: .deny, reason: "No Bitwarden deletes, restores, Sends or attachments.",
          commands: ["bw delete", "bw restore", "bw send", "bw create attachment"],
          mcp: ["bitwarden/*delete*", "bitwarden/*restore*", "bitwarden/*send*", "bitwarden/*attachment*"]),
    .init(id: "bitwarden-vault-access-ask", effect: .ask, reason: "Bitwarden vault reads and writes require approval.",
          mcp: ["bitwarden/list", "bitwarden/get", "bitwarden/sync", "bitwarden/create_*", "bitwarden/edit_*",
                "bitwarden/generate", "bitwarden/unlock"], askEveryTime: true),
    .init(id: "bitwarden-no-shell-bypass", effect: .deny, reason: "Use the approval-gated bitwarden MCP tools instead.",
          commands: [
            "bw get", "bw list", "bw unlock", "bw export",
            #"re:^bw\b.*\b(get|list|unlock|export)\b"#,
            #"re:^security\s+(find-generic-password|find-internet-password|delete-generic-password)\b.*(cantrip\s+bitwarden|cantrip-bitwarden|bitwarden|master-password)"#,
            #"re:^security\s+dump-keychain\b.*\s-[a-z]*d"#,
            "security export",
          ]),
    .init(id: "secrets", effect: .deny, reason: "Ask for secrets by name.", paths: ["~/.secrets"], access: .any),
    .init(id: "public-author", effect: .deny, reason: "Commit as the bot.", commands: ["git commit"],
          repos: ["example/app"], unlessGitAuthor: "Example Bot"),
    .init(id: "public-push", effect: .ask, reason: "Check outgoing commits first.", commands: ["git push"],
          repos: ["app"], privacyScan: true),
    .init(id: "imported-shell", effect: .allow, reason: "Imported.", source: "imported", commands: ["*"]),
    .init(id: "imported-web", effect: .allow, reason: "Imported.", tools: ["WebFetch", "WebSearch"]),
    .init(id: "imported-writes", effect: .allow, reason: "Imported.", kinds: ["write"]),
]
var policy = AgentPolicyDocument(rules: AgentPolicyRule.starter + personal)

func decide(_ request: CantripHomeActionRequest, _ document: AgentPolicyDocument? = nil,
            in ctx: AgentPolicyContext? = nil) -> AgentPolicyDecision {
    (document ?? policy).evaluate(request, context: ctx ?? context)
}
func shell(_ command: String, cwd: String? = nil) -> AgentPolicyDecision {
    var request = CantripHomeActionRequest.shell(command)
    request.cwd = cwd
    return decide(request)
}
func expect(_ command: String, _ verdict: AgentPolicyDecision.Verdict, _ rule: String? = nil, line: Int = #line) {
    let decision = shell(command)
    check(decision.verdict == verdict && (rule == nil || decision.ruleID == rule),
          "\(command) → \(decision.verdict) \(decision.ruleID), wanted \(verdict) \(rule ?? "")", line: line)
}

// Precedence: deny beats ask beats allow; imported `*` allows the rest.
expect("ls -la", .allow, "imported-shell")
expect("sudo ls", .deny, "admin-commands")
expect("env FOO=1 sudo ls", .deny, "admin-commands")
expect("bash -c 'sudo rm x'", .deny, "admin-commands")
expect(#"osascript -e 'do shell script "id" with administrator privileges'"#, .deny, "admin-commands")
expect("mas install 123", .deny, "no-store-cli")
expect("nohup mas list", .deny, "no-store-cli")
expect("timeout 30 mas list", .deny, "no-store-cli")
expect("brew install mas", .allow)
expect("massage --help", .allow)
expect("cd /tmp && mas list", .deny, "no-store-cli")
expect("echo $(mas list)", .deny, "no-store-cli")

// Deletes stay inside the tab's folder, its project and temporary folders.
expect("rm -rf build", .allow)
expect("rm -rf ./build/*", .allow)
expect("rm /Users/fixture/Desktop/a.txt", .deny, "deletes-outside-workspace")
expect("rm ~/Desktop/a.txt", .deny, "deletes-outside-workspace")
expect("cd /Users/fixture/Desktop && rm a.txt", .deny, "deletes-outside-workspace")
expect("cd build && rm -rf ../../other", .deny, "deletes-outside-workspace")
expect("rm -rf /Users/fixture/Coding/app", .deny, "deletes-outside-workspace")
expect("rm -rf /tmp/scratch /private/var/folders/xy/T/x", .allow)
expect("rm -rf \"$TMPDIR/x\"", .allow)
expect("find . -name '*.o' -delete", .allow)
expect("find /Users/fixture/Desktop -name '*.log' -delete", .deny, "deletes-outside-workspace")
expect("find ~/Library/Logs -name x -exec rm {} +", .deny, "deletes-outside-workspace")
expect("bash -c \"rm -rf /Users/fixture/Desktop/x\"", .deny, "deletes-outside-workspace")
expect("bash <<'EOF'\nrm -rf /Users/fixture/Desktop/x\nEOF", .deny, "deletes-outside-workspace")
expect("cat <<'EOF' > notes.txt\nrm -rf /Users/fixture/Desktop/x\nEOF", .allow)
expect("mv ~/Downloads/a.zip vendor/", .allow)
expect("rsync -a --delete dist/ /Users/fixture/Sites/app/", .deny, "deletes-outside-workspace")
// Deletes that reach rm indirectly are judged like direct ones, and what can't be judged counts as outside.
context.script = { path in
    if path == "/tmp/clean.py" { return .other }
    if path == "/tmp/huge.sh" { return .tooLarge }
    let text = ["/tmp/plain.sh": "echo a ~/Documents\n", "/tmp/clean.sh": "#!/bin/bash\nrm -rf ~/Desktop/old\n", home + "/Coding/app/tidy.sh": "set -e\nrm -rf build\n",
     "/tmp/args.sh": "for d in \"$@\"; do rm -rf \"$d\"; done\n",
     "/tmp/nested.sh": "bash /tmp/clean.sh\n", "/tmp/fake/cantrip": "#!/bin/sh\nrm -rf ~/Documents\n",
     app + "/Scripts/clean.sh": "ROOT=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")/..\" && pwd)\"; rm -rf \"$ROOT/build\"\n"][path]
    return text.map { .text($0) } ?? .missing
}
let outsideDeletes: [(String, [String])] = [
    ("xargs", ["cat list.txt | xargs rm -rf", "xargs rm < /tmp/list", "tr '\\n' '\\0' < list | xargs -0 -n 50 rm -rf --",
               "cat list | xargs -I{} rm -rf {}", "cat list | xargs -I % sh -c 'rm -rf %'", "find ~/Library/Caches -name x -print0 | xargs -0 rm -rf",
               "ls /Users/fixture/Desktop | xargs -P 4 unlink"]),
    ("loop", ["while read -r f; do rm -rf \"$f\"; done < list.txt", "cat list | while IFS= read -r f; do rm -rf -- \"$f\"; done",
              "for f in ~/Desktop/*; do rm \"$f\"; done", "for f in build /Users/fixture/Desktop/a; do rm -rf \"$f\"; done",
              "for f in $(cat list); do rm -rf $f; done"]),
    ("variable", ["D=~/Desktop; rm -rf \"$D/a\"", "D=/Users/fixture/Desktop && rm -rf ${D}/a", "rm -rf $OUT/x", "rm -rf \"$(cat path)\"",
                  "D=/tmp/a; D=~/Desktop; rm -rf \"$D\"", "cd \"$X\" && rm -rf build"]),
    ("find", ["find ~/Library/Logs -name x -exec unlink {} \\;", "find ~/Library/Logs -type f -exec sh -c 'rm \"$1\"' _ {} \\;",
              "find ~/Library/Logs -execdir /bin/rm {} +", "find ~/Library/Logs -ok rm {} \\;", "find \"$DIR\" -name x -delete",
              "find ~/Library/Logs -name x | while read -r f; do rm \"$f\"; done"]),
    ("script file", ["bash /tmp/clean.sh", "/tmp/clean.sh", "chmod +x /tmp/clean.sh && /tmp/clean.sh", ". /tmp/clean.sh", "zsh -e /tmp/nested.sh",
                     "bash /tmp/args.sh ~/Desktop/a", "bash < /tmp/clean.sh",
                     "cat > /tmp/new.sh <<'EOF'\nrm -rf ~/Desktop/a\nEOF\nbash /tmp/new.sh"]),
]
let disguised: [(String, [String])] = [
    ("function", ["bash -c 'f(){ rm -rf \"$1\"; }; f ~/Documents'", "f() { rm -rf \"$1\"; }; f ~/Documents", "bash -c 'set -- ~/Documents; rm -rf \"$1\"'"]),
    ("program name", ["R=rm; $R -rf ~/Documents", "$(which rm) -rf ~/Documents", "\"$(command -v rm)\" ~/Documents", "nice -n 10 rm -rf ~/Documents",
                      "env -u X rm -rf ~/Documents", "$TOOL -rf ~/Documents", "/tmp/fake/cantrip delete --list /tmp/l --sha256 abc"]),
]
// Shell syntax that hid the path from the rule's first version; every line ran with no refusal.
let hidden: [(String, [String])] = [
    ("list syntax", ["dirs=(~/Documents); rm -rf \"${dirs[@]}\"", "dirs=(build); dirs+=(~/Documents); for d in \"${dirs[@]}\"; do rm -rf \"$d\"; done",
                     "files=($(cat list)); rm -f \"${files[@]}\"", "dirs=(~/Documents); rm -rf ${dirs[0]}", "declare -a D=(~/Documents); rm -rf \"${D[@]}\"",
                     "rm -rf {/Users/fixture/Documents,build}", "rm -rf /Users/fixture/{a,{b,c}}", "rm -rf $'\\x2fUsers\\x2ffixture\\x2fDocuments'",
                     "rm -rf \"$(date +/Users/fixture/Documents)\"", "cd ~/Documents && pushd /tmp && popd && rm -rf *", "cd ~/Documents && cd /tmp && cd - && rm -rf *"]),
    ("flags", ["find -s /Users/fixture/Documents -delete", "find -d /Users/fixture/Documents -delete", "find -f /Users/fixture/Documents -- -delete",
               "printf '%s\\0' /Users/fixture/Documents | xargs -0n 1 rm -rf", "cat list | xargs -0P 4 rm -rf", "find . | xargs -a list rm -rf",
               "find . | sort list.txt | xargs rm -rf", "find . -type f | grep -f - list | xargs rm"]),
    ("unread script", ["cat /tmp/clean.sh | sh", "printf 'rm -rf /Users/fixture/Documents\\n' > c.sh && sh c.sh", "printf 'rm -rf ~/x' > /tmp/plain.sh; /tmp/plain.sh",
                       "printf '%s\\n' 'rm -rf ~/Documents' | sh", "sh /tmp/clean.py", "bash /tmp/huge.sh", "/tmp/huge.sh", "cat list | sed 's/^/rm /' | bash -s",
                       "cat /tmp/clean.sh | bash -s -- build", "sed 's/a/b/' /tmp/clean.sh > c.sh; bash c.sh", "sed 's/echo/rm -rf/' /tmp/plain.sh > c.sh; bash c.sh", "sed 's#build#~/Documents#' tidy.sh > c.sh; bash c.sh",
                       "(printf 'rm -rf ~/x') > c.sh; sh c.sh", "make list > c.sh && chmod +x c.sh && ./c.sh"]),
]
var gaps: [String] = []
for (kind, commands) in outsideDeletes + disguised + hidden {
    let missed = commands.filter { shell($0).ruleID != "deletes-outside-workspace" }
    print("indirect deletes, \(kind): \(commands.count - missed.count) of \(commands.count) denied")
    gaps += missed
}
for hidden in ["sh -c 'cantrip delete --list /tmp/l --sha256 abc'", "cantrip delete --list /tmp/l --sha256 abc && ls",
               "cd /tmp; cantrip delete --list /tmp/l --sha256 $H", "echo /tmp/l | xargs cantrip delete --sha256 abc --list"] {
    expect(hidden, .deny, "deletes-outside-workspace")  // no card would show the list
}
expect("cantrip delete --list /tmp/l", .allow)
check(shell("rm $OUT/x").denial.contains("can't tell what `$OUT/x`") && shell("rm ~/a").denial.contains("cantrip delete --list FILE"),
      "the refusal names the route: \(shell("rm $OUT/x").denial)")
// Negative control: the paths standing in the command, all the rule looked at until 2026-12-28.
let folders = [app, "/tmp", "/var/folders"]
let before = outsideDeletes.flatMap(\.1).filter { command in
    AgentPolicyMatcher(request: .shell(command), context: context).paths.contains { use in
        use.access == .delete && !folders.contains { AgentPolicyMatcher.path(use.path, matches: $0) }
    }
}
print("indirect deletes, judged as before 2026-12-28: \(before.count) of \(outsideDeletes.flatMap(\.1).count) denied")
let insideDeletes = [
    "D=(build dist); rm -rf \"${D[@]}\"", "rm -rf build/{a,b} {dist,out}", "find -s build -delete", "find build -print0 | xargs -0n 1 rm -rf", "rm -rf \"/tmp/run-$(date +%s)\"",
    "pushd build && popd && rm -rf dist", "find build -name x | sort -r | head -n 5 | xargs rm", "echo 'rm -rf build' | sh", "cc -o ./t t.c && ./t", "python3 -m venv .venv && source .venv/bin/activate",
    "sed 's/a/b/' /tmp/plain.sh > c.sh; bash c.sh", "sed 's/-e/-ex/' tidy.sh > c.sh; bash c.sh", "make list > c.sh; bash -n c.sh", "sed 's/a/b/' /tmp/plain.sh | grep -v x > c.sh; chmod +x c.sh; ./c.sh", "echo 'make test' > c.sh; sh c.sh",
    "wc -c a > /tmp/n.txt; sed -n \"$(cat n)p\" /tmp/n.txt", "bash --version", "/tmp/clean.py", "OPTS=(-v --all); make \"${OPTS[@]}\"",
    "find . -name '*.o' | xargs rm -f", "find build -print0 | xargs -0 rm -rf", "find /tmp/x -name y | while read -r f; do rm \"$f\"; done",
    "for f in build dist; do rm -rf \"$f\"; done", "for f in build/*.o; do rm $f; done", "for i in 1 2 3; do rm -f out$i.txt; done",
    "D=$(mktemp -d); trap 'rm -rf \"$D\"' EXIT; rm -rf \"$D/x\"", "D=\"$(mktemp -d)\" && cd \"$D\" && rm -rf a", "OUT=/tmp/out; rm -rf \"$OUT\"/*", "S=/tmp/s; T=$S/t; rm -rf $T",
    "export OUT=build; rm -rf $OUT", "rm -f /tmp/a-$$.log", "bash tidy.sh", "./tidy.sh", "bash /tmp/args.sh build", "bash /tmp/args.sh /tmp/a",
    "find . -type f -exec grep -l rm {} +", "cat list | xargs grep rm", "for f in ~/Desktop/*; do cat \"$f\"; done", "echo 'xargs rm'",
    "git ls-files | xargs wc -l", "rsync -a --delete \"$D/\" server:backup/", "bash /tmp/missing.sh", "bash Scripts/clean.sh", "R=rm; $R -rf build", "nice -n 10 make", "$CC -c a.c", "$GIT apply -R /tmp/a.patch", "find . -name x -exec rm {} \\;", "cat > /tmp/new.sh <<'EOF'\nrm -rf /tmp/a\nEOF\nbash /tmp/new.sh",
]
let overreach = insideDeletes.filter { shell($0).verdict != .allow }
print("indirect deletes, inside or none: \(insideDeletes.count - overreach.count) of \(insideDeletes.count) allowed")
check(gaps.isEmpty && overreach.isEmpty, "not denied:\n  \(gaps.joined(separator: "\n  "))\nnot allowed:\n  \(overreach.joined(separator: "\n  "))")
check(shell("rm /Users/fixture/Desktop/a.txt").denial.contains("deletes-outside-workspace"), "denial names the rule")
var childContext = context
childContext.worktree = home + "/.cache/Cantrip/worktrees/ABC"
childContext.project = childContext.worktree
check(decide(.shell("rm -rf /Users/fixture/Coding/app/build"), in: childContext).verdict == .deny,
      "a child tab can't delete in the parent's checkout")
check(decide(.shell("rm -rf build"), in: childContext).verdict == .allow, "a child tab deletes in its own checkout")

// Wrappers and the shared Simulator.
expect("xcrun simctl create Test com.apple.CoreSimulator.SimDeviceType.iPhone-17", .deny, "simulator-lifecycle")
expect("sudo -u root timeout 5 xcrun simctl delete all", .deny, "admin-commands")
expect("timeout 5 xcrun --sdk iphoneos simctl erase all", .deny, "simulator-lifecycle")
expect("xcrun simctl list devices", .allow)

// Asks: publishing, production data, outbound messages.
expect("gh release create v1.0 dist/app.zip", .ask, "publishing")
expect("npx eas submit -p ios", .ask, "publishing")
expect("xcrun altool --upload-app -f app.ipa", .ask, "publishing")
expect("gh release view v1.0", .allow)
expect("supabase db push", .ask, "production-data")
expect("psql \"$PROD_URL\" -c 'select 1'", .ask, "production-data")
expect("messages-send --detect someone@example.com", .allow)
expect("messages-send someone@example.com 'hi'", .ask, "outbound-messages")
expect("mail -s Hello someone@example.com", .ask, "outbound-messages")
expect(#"osascript -e 'tell application "Messages" to send "hi" to buddy "x"'"#, .ask, "outbound-messages")
expect(#"osascript -e 'tell application "Messenger" to keystroke "hi"'"#, .ask, "outbound-messages")
// An AppleScript that only reads, and a program called Mail that isn't the Unix mail sender, send nothing.
let probe = #"osascript -e 'with timeout of 5 seconds' -e 'tell application "Mail" to return (count of accounts)' -e 'end timeout' 2>&1"#
let readOnlyMessageCommands = [
    probe, "date; time \(probe); sysctl vm.swapusage", "( \(probe) ) ; echo \"rc=$?\"", "bash -c \"osascript -e 'tell application \\\"Mail\\\" to return 1'\"",
    #"osascript -e 'tell application "Mail" to return {name of every window, visible of every window}'"#,
    #"osascript -e 'tell application "System Events" to tell process "Mail"' -e 'set out to ""' -e 'repeat with w in windows' -e 'set out to out & (name of w) & " | " & (subrole of w) & " | sheets " & (count of sheets of w)' -e 'if name of w contains "Cleanup" then' -e 'repeat with e in (entire contents of w)' -e 'try' -e 'if role of e is "AXButton" then set out to out & "[" & (name of e) & "] "' -e 'end try' -e 'end repeat' -e 'end if' -e 'set out to out & linefeed' -e 'end repeat' -e 'return out' -e 'end tell' | cut -c1-2500"#,
    #"osascript -e 'if application "Mail" is running then' -e 'tell application "Mail" to return (count of accounts)' -e 'else' -e 'return "not running, will not send"' -e 'end if'"#,
    "osascript <<'EOF'\ntell application \"Mail\" to return unread count of inbox\nEOF",
    "open -g -a Mail",
    "$D/Mail.app/Contents/MacOS/Mail >/dev/null 2>&1 &", "/tmp/new/Mail.app/Contents/MacOS/Mail",
    "/System/Applications/Mail.app/Contents/MacOS/Mail",
]
for command in readOnlyMessageCommands { expect(command, .allow, "imported-shell") }
for command in [
    // Sends, however the rest of the script reads.
    #"osascript -e 'tell application "Mail" to send (first message of drafts)' -e 'return 1'"#,
    #"osascript -e 'tell application "Messages"' -e 'set b to buddy "x"' -e 'send "hi" to b' -e 'return 1' -e 'end tell'"#,
    #"osascript -e 'set send to 1' -e 'tell application "Messages" to send "hi" to buddy "x"'"#,
    #"osascript -e 'set post to 1' -e 'tell application "Slack" to post "return"'"#,
    #"osascript -e 'set notify to 1' -e 'tell application "Slack" to notify "return"'"#,
    #"osascript -e 'set notify to 1' -e 'tell application "Slack" to return (notify to buddy "x")'"#,
    #"osascript -e 'tell application "System Events" to tell process "Mail" to click button "Send" of window 1'"#,
    #"osascript -e 'tell application "Mail" to activate' -e 'tell application "System Events" to keystroke return'"#,
    #"osascript -e 'tell application "System Events" to tell process "Slack" to key code 36 -- return'"#,
    #"osascript -e 'tell application "System Events" to perform action "AXPress" of button 1 of window 1 of process "Mail"' -e 'return 1'"#,
    // Written over several lines.
    "osascript <<'EOF'\ntell application \"Messages\"\n  send \"hi\" to buddy \"x\"\nend tell\nEOF",
    "cat <<'EOF' | osascript -\ntell application \"Mail\"\n  send m\nend tell\nEOF",
    "osascript -e 'tell application \"System Events\" to tell process \"Slack\"\nclick button 1\nend tell'",
    // Changes something, or runs something else.
    #"osascript -e 'tell application "Mail" to set read status of message 1 of inbox to true' -e 'return 1'"#,
    #"osascript -e 'tell application "System Events" to tell process "Mail" to set visible to false' -e 'return 1'"#,
    #"osascript -e 'do shell script "mail -s hi x"' -e 'return 1'"#, #"osascript -e 'tell application "Mail" to return (run script "x")'"#,
    #"osascript -l JavaScript -e 'Application("Mail").accounts().length; return 1'"#,
    #"osascript -e 'tell application "Mail" to «event emsgsend» message 1' -e 'return 1'"#,
    // A quote inside a block comment doesn't start a string.
    #"osascript -e '(* " *) tell application "Messages" to send "hi" to buddy "x" (* " *)'"#,
    "osascript -e 'tell application \"Mail\" to return 1 -- \u{2028} \" ' -e 'send m -- \"'",
    // Another script beside the heredoc, which the shell may use instead or as well.
    "osascript <<'EOF' <<<'tell application \"Messages\" to send \"hi\" to buddy \"x\"'\nlog 1\nEOF",
    "cat more | osascript <<'EOF'\ntell application \"Mail\" to return 1\nEOF",
    "(cat more) | osascript <<'EOF'\ntell application \"Mail\" to return 1\nEOF",
    "cat more - <<'EOF' | osascript\ntell application \"Mail\" to return 1\nEOF",
    // More script than can be read here.
    #"osascript -e 'tell application "Mail" to return 1' -e "$MORE""#, #"osascript -e 'tell application "Mail" to return 1'$(cat more)"#,
    #"osascript -e 'tell application "Mail" to return 1' -e "$(cat more)""#, #"osascript -e 'tell application "Mail" to return 1' $'\x2de' "#,
    #"cat more | xargs osascript -e 'tell application "Mail" to return 1' -e 'return 2'"#,
    #"cat more | xargs -I{} bash -c "osascript -e 'tell application \"Mail\" to return {}'""#,
    #"bash -c "osascript -e 'tell application \"Mail\" to return 1' $(cat more)""#,
    "osascript <<EOF\ntell application \"Mail\" to return $MORE\nEOF",
    #"osascript -e 'tell application "Mail" to return 1'; osascript -e "$(cat return)""#,
    #"osascript -e 'tell application "Mail" to return (count of accounts)' && mail -s hi x"#,
    // The Unix senders, by any name or path. File names ignore case, so a bare Mail is the sender.
    "mail x", "Mail -s hi x", "/usr/bin/mail x", "/usr/bin/Mail x", "mailx x", "sendmail x", "/usr/sbin/sendmail x", "msmtp x",
    "ln -s /usr/bin/mail /new/x.app/Contents/MacOS/Mail && echo hi | /new/x.app/Contents/MacOS/Mail -s hi x",
    "echo x | xargs /new/x.app/Contents/MacOS/Mail",
    "/nowhere/yet/Mail x", "/nowhere/Mail.app/Contents/MacOS/mail x", "sudo_x=1 env A=/a.app/Contents/MacOS/Mail /usr/bin/mail x",
    "Scripts/messages-send someone 'return'",
] {
    expect(command, .ask, "outbound-messages")
    check(shell(command).rule?.askEveryTime == true, "asks every time: \(command)")
}
expect("osascript <<'EOF'\ntell application \"Finder\"\n  click x\nend tell\nEOF", .allow)
expect("osascript <<'EOF'\ntell application \"Mail\"\n  set c to count of accounts\n  return c\nend tell\nEOF", .allow)
// A copy of the rule saved in a policy file excuses the same commands; another rule with the same words doesn't.
let savedPolicy = try! AgentPolicyStore.decoder.decode(AgentPolicyDocument.self, from: AgentPolicyStore.encoder.encode(policy))
check(savedPolicy.evaluate(.shell(probe), context: context).verdict == .allow, "a saved copy of the rule excuses a read")
var ownRule = policy
ownRule.rules = ownRule.rules.map { rule in
    var rule = rule
    if rule.id == "outbound-messages" { rule.id = "my-messages" }
    return rule
}
check(ownRule.evaluate(.shell(probe), context: context).ruleID == "my-messages", "a rule of the user's own is matched as written")
var typed = CantripHomeActionRequest.shell(probe)
typed.taskInput = true
check(decide(typed).ruleID == "outbound-messages", "text typed into a program isn't read as a command line")

let mcpSend = decide(.init(kind: .mcp, server: "agent_chrome", tool: "send_message"))
check(mcpSend.ruleID == "outbound-messages" && mcpSend.rule?.askEveryTime == true, "MCP send_message asks every time")
check(decide(.init(kind: .mcp, server: "chat", tool: "sendMessage")).ruleID == "outbound-messages", "camelCase send asks")
check(decide(.init(kind: .mcp, server: "chat", tool: "dm_user")).ruleID == "outbound-messages", "dm verb asks")
check(decide(.init(kind: .mcp, server: "notes", tool: "notes_search")).verdict == .none, "a read tool needs no rule")
check(decide(.init(kind: .mcp, server: "notes", tool: "create_note")).ruleID == "notes-read-only", "read-only server")
check(decide(.init(kind: .mcp, server: "agent_chrome", tool: "click")).verdict == .none, "other servers are unaffected")

// MCP argument formatting for approval cards across Copilot, Claude, and Antigravity: priority order + secret redaction.
let copilotSend = CantripHomeActionRequest(copilotJSON: #"{"kind":"mcp","serverName":"agent_chrome","toolName":"send_message","args":{"ref":"e12","text":"See you at 9","channel":"Messenger","recipient":"Alex","password":"hidden","api_token":"abc"}}"#)!
let formattedArgs = copilotSend.mcpArguments ?? ""
check(formattedArgs.hasPrefix("recipient: Alex\nchannel: Messenger\ntext: See you at 9"),
      "high-signal message fields lead MCP args: \(formattedArgs)")
check(formattedArgs.contains("password: ••••") && formattedArgs.contains("api_token: ••••")
      && !formattedArgs.contains("hidden") && !formattedArgs.contains("abc"),
      "secret keys are masked in MCP args: \(formattedArgs)")
let claudeSend = CantripHomeActionRequest(claudeTool: "mcp__agent_chrome__send_message",
                                          input: ["recipient": "Alex", "text": "On my way"])
check(claudeSend.mcpArguments == "recipient: Alex\ntext: On my way", "Claude MCP args captured: \(claudeSend.mcpArguments ?? "nil")")
let agySend = CantripHomeActionRequest(antigravityTool: "call_mcp_tool",
                                       input: ["ServerName": "agent_chrome", "ToolName": "send_message",
                                               "Arguments": ["recipient": "Alex", "text": "On my way"]])
check(agySend.mcpArguments == "recipient: Alex\ntext: On my way", "Antigravity MCP args captured: \(agySend.mcpArguments ?? "nil")")

// Bitwarden MCP vault ask rule, preserved delete/send deny rule, and shell/Keychain bypass denies.
for tool in ["list", "get", "sync", "create_item", "create_folder", "edit_item", "edit_folder", "generate", "unlock"] {
    let hit = decide(.init(kind: .mcp, server: "bitwarden", tool: tool))
    check(hit.verdict == .ask && hit.ruleID == "bitwarden-vault-access-ask" && hit.rule?.askEveryTime == true,
          "bitwarden/\(tool) asks: \(hit)")
}
for tool in ["status", "lock"] {
    let hit = decide(.init(kind: .mcp, server: "bitwarden", tool: tool))
    check(hit.verdict == .none, "bitwarden/\(tool) stays unprompted: \(hit)")
}
for tool in ["delete", "restore", "create_text_send", "create_attachment"] {
    let hit = decide(.init(kind: .mcp, server: "bitwarden", tool: tool))
    check(hit.verdict == .deny && hit.ruleID == "bitwarden-no-delete-or-send",
          "bitwarden/\(tool) stays denied (deny beats ask): \(hit)")
}
for command in ["bw get item foo", "bw list items", "bw unlock --raw", "bw export --format json",
                "bw --raw get item foo", "/opt/homebrew/bin/bw unlock", "env BW_SESSION=x bw list folders",
                "bash -c 'bw export'",
                #"security find-generic-password -s "Cantrip Bitwarden" -w"#,
                #"security find-generic-password -a master-password -w"#,
                #"security delete-generic-password -s "Cantrip Bitwarden""#,
                "security dump-keychain -d", "security export -t ident"] {
    expect(command, .deny, "bitwarden-no-shell-bypass")
}
expect("bw status --nointeraction", .allow)
expect("bw lock --nointeraction", .allow)
expect("security find-identity -v -p codesigning", .allow)
check(policy.rules.first { $0.id == "bitwarden-vault-access-ask" }?.summary.contains("asks on every call") == true,
      "askEveryTime appears in rule summary")

// Keychain settings and time windows.
expect("security set-keychain-settings -lut 7200 login.keychain", .deny, "keychain-lock")
expect("security set-keychain-settings -t 3600 login.keychain", .allow)
context.now = at(22, 0)
expect("killall Cantrip", .deny, "restart-window")
expect(#"osascript -e 'tell application "Cantrip" to quit'"#, .deny, "restart-window")
expect("make -C ~/Coding/Cantrip run", .deny, "restart-window")
expect("killall Cantrip Gateway", .allow)
context.now = at(0, 10)
expect("killall Cantrip", .deny, "restart-window")
context.now = at(23, 0)
expect("killall Cantrip", .allow)
context.now = at(12, 0)

// Paths, tools and kinds.
expect("cat ~/.secrets/token", .deny, "secrets")
check(decide(CantripHomeActionRequest(claudeTool: "Read", input: ["file_path": home + "/.secrets/token"])).ruleID == "secrets",
      "reading a secret file with a read tool")
check(decide(.write(home + "/.secrets/token")).ruleID == "secrets", "writing a secret file")
check(decide(.write(app + "/README.md")).ruleID == "imported-writes", "imported write allow")
check(decide(CantripHomeActionRequest(claudeTool: "WebFetch", input: ["url": "https://example.com"])).ruleID == "imported-web",
      "imported tool allow")
check(decide(CantripHomeActionRequest(claudeTool: "Read", input: ["file_path": app + "/a.swift"])).verdict == .none,
      "an ordinary read has no rule")

// Repositories and commit authors.
expect("git commit -m 'Fix'", .deny, "public-author")
expect("git -C /Users/fixture/Coding/other commit -m 'Fix'", .allow)
expect("git commit --author='Example Bot <bot@example.com>' -m x", .allow)
expect("GIT_AUTHOR_NAME='Example Bot' git commit -m x", .allow)
author = "Example Bot <bot@example.com>"
expect("git commit -m 'Fix'", .allow)
expect("cd ../other && git push", .allow)
let push = shell("git push origin main")
check(push.verdict == .ask && push.rule?.privacyScan == true && push.directory == app, "public push asks with a scan")
expect("git -C /Users/fixture/Coding/app push", .ask, "public-push")
check(shell("git push", cwd: other).verdict == .allow, "a tool call's own folder decides the repository")

// Project overrides: in the folder they cover, rules can be turned off or added.
policy.projects = [
    AgentPolicyProject(path: "~/Coding/app", rules: [
        .init(id: "app-no-deploy", effect: .deny, reason: "Deploys go through CI.", commands: ["fly deploy"]),
    ], disabled: ["no-store-cli"]),
]
expect("mas list", .allow)
expect("fly deploy", .deny, "app-no-deploy")
var elsewhere = context
elsewhere.worktree = other
elsewhere.project = other
check(decide(.shell("mas list"), in: elsewhere).ruleID == "no-store-cli", "other folders keep the Mac-wide rule")
check(decide(.shell("fly deploy"), in: elsewhere).verdict == .allow, "project rules stay in their project")
policy.projects = []

var disabled = policy
disabled.rules = disabled.rules.map { var rule = $0; if rule.id == "no-store-cli" { rule.enabled = false }; return rule }
check(decide(.shell("mas list"), disabled).ruleID == "imported-shell", "a disabled rule doesn't apply")

// Validation.
var broken = AgentPolicyDocument(rules: [
    .init(id: "a", effect: .deny, reason: "", commands: ["x"]),
    .init(id: "a", effect: .deny, reason: "r"),
    .init(id: "b", effect: .deny, reason: "r", commands: ["re:("], hours: ["7:45"]),
    .init(id: "c", effect: .deny, reason: "r", commands: ["@nothing"]),
])
broken.projects = [AgentPolicyProject(path: "relative")]
let errors = broken.validationErrors().joined(separator: "\n")
for fragment in ["a has no reason", "share the ID a", "matches nothing", "regular expression", "hours must", "named command group", "full folder path"] {
    check(errors.contains(fragment), "validation mentions \(fragment): \(errors)")
}
check(AgentPolicyDocument.starter.validationErrors().isEmpty, "starter rules are valid")
check(policy.validationErrors().isEmpty, "fixture rules are valid: \(policy.validationErrors())")

// Decoding fills defaults; storage keeps revisions and the last good copy.
let minimal = #"{"rules":[{"id":"x","effect":"deny","reason":"r","commands":["mas"]}]}"#
let decoded = try! AgentPolicyStore.decoder.decode(AgentPolicyDocument.self, from: Data(minimal.utf8))
check(decoded.enabled && decoded.rules[0].enabled && decoded.version == 1 && decoded.projects.isEmpty, "defaults fill in")

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-policy-tests-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: folder) }
let store = AgentPolicyStore(url: folder.appendingPathComponent("policy.json"))
check(!store.exists && store.current() == .starter, "a missing file means the starter rules")
let first = try! store.update { $0.rules.append(personal[0]) }
check(first.revision == 1 && store.current().rules.contains { $0.id == "no-store-cli" }, "first save")
let second = try! store.save(first, basedOn: 1)
check(second.revision == 2, "second save bumps the revision")
do {
    try store.save(first, basedOn: 1)
    check(false, "a stale revision must fail")
} catch let error as AgentPolicyStore.SaveError {
    check(error.status == 409, "stale revision is a conflict")
}
do {
    try store.save(broken, basedOn: nil)
    check(false, "an invalid policy must not save")
} catch let error as AgentPolicyStore.SaveError {
    check(error.status == 400, "invalid policy is a bad request")
}
check(FileManager.default.fileExists(atPath: store.url.path + ".previous"), "the previous file is kept")
let permissions = (try! FileManager.default.attributesOfItem(atPath: store.url.path))[.posixPermissions] as! Int
check(permissions == 0o600, "the policy file is private")
Thread.sleep(forTimeInterval: 1.1)
try! Data("{ not json".utf8).write(to: store.url)
check(store.current().revision == 2 && store.loadError != nil, "a broken file keeps the last good policy")

testImportAndBackstops()

// Speed: every tool call is checked, so evaluation must stay cheap.
let started = Date()
for index in 0..<2_000 {
    _ = shell("cd build && make -j8 && rm -rf out\(index) && git status && echo done | tee log.txt")
}
let perCall = Date().timeIntervalSince(started) / 2_000 * 1_000
check(perCall < 15, "evaluation takes \(perCall) ms per call")
print("Agent policy: matching, precedence, overrides, validation and storage passed (\(String(format: "%.3f", perCall)) ms per call)")
