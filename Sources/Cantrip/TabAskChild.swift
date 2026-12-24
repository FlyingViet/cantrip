import Foundation

/// What a `tab ask` question's temporary child may do: look, never change. Reads are allowed, and
/// shell commands when every simple command in them is a known read-only one. Writes, other
/// programs, the web, MCP tools, subagents and messages to other tabs are refused, and nothing
/// ever waits for the user's approval.
enum TabAskPolicy {
    static let refusal = "This is an answer-only question: you may read files, logs, git state and the tab's conversation and run read-only commands, but not change anything, run other programs, use the web or MCP tools, or message other tabs. Answer from what you can see; if the answer needs a change, say what would change and suggest a handoff."

    static let conversationOnlyRefusal = "This question came from another device, so it is answered from the conversation above only: no tool may run, not even to read a file. If the conversation doesn't say, answer that."

    /// Whether a step of a conversation-only copy may have brought something in. A refused step fails without
    /// output; Codex runs simple reads without asking, and one that failed may still have printed something.
    static func mayHaveRead(_ activity: ToolActivity, _ kind: BackendKind) -> Bool {
        kind == .codex || activity.state == .succeeded || activity.children.contains { mayHaveRead($0, kind) }
    }

    /// Why `request` is refused, or nil when it may run.
    static func denial(for request: CantripHomeActionRequest) -> String? {
        switch request.kind {
        case .read:
            return nil
        case .shell:
            return request.taskInput || request.writesFiles || !isReadOnlyCommand(request.command) ? refusal : nil
        case .write, .url, .mcp, .other:
            return refusal
        }
    }

    /// Whether every simple command in `command` only reads, and its output goes only to the
    /// terminal (or /dev/null).
    static func isReadOnlyCommand(_ command: String) -> Bool {
        let text = ShellCommandText.splitHeredocs(command)
        guard text.heredocs.isEmpty else { return false }
        if ShellCommandText.redirectTargets(text.code).contains(where: { $0 != "/dev/null" }) { return false }
        let segments = ShellCommandText.scopedSegments(of: text.code)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy { $0.text.range(of: startsAnother, options: .regularExpression) == nil && isReadOnly(ShellCommandText.commandWords($0.text)) }
    }

    /// Variables set in front of a command that name a program or settings file it would run or load.
    private static let startsAnother = #"^\s*(?:env\s+(?:-\S+\s+)*)?(?:[A-Za-z_]\w*=\S*\s+)*(?:GIT_\w+|\w*PAGER|RIPGREP_CONFIG_PATH|PATH|DYLD_\w+|EDITOR|VISUAL)="#
    /// Options with which a program that otherwise only reads starts another one or writes a file.
    private static let actingOptions: [String: String] = [
        "rg": #"^--(pre|hostname-bin)(=|$)"#, "ag": "^--pag", "tree": "^-[A-Za-z]*o", "file": "^(-[A-Za-z]*C|--comp)", "sort": "^--comp",
    ]

    /// Programs that only read, whatever their other arguments.
    private static let readers: Set<String> = [
        "ls", "cat", "head", "wc", "stat", "file", "du", "df", "pwd", "echo", "printf", "date", "cal", "which",
        "whereis", "type", "ps", "pgrep", "uptime", "sw_vers", "uname", "whoami", "id", "hostname", "groups",
        "grep", "egrep", "fgrep", "rg", "ag", "tree", "cut", "tr", "nl", "column", "jq", "basename", "dirname",
        "realpath", "readlink", "diff", "cmp", "comm", "md5", "shasum", "sha1sum", "sha256sum", "md5sum",
        "cksum", "hexdump", "od", "strings", "otool", "nm", "dwarfdump", "mdls", "mdfind", "lsof", "netstat",
        "system_profiler", "ioreg", "vm_stat", "cd", "pushd", "popd", "true", "false", "test", "[", "[[",
        "sleep", "seq", "printenv", "locale", "fold", "fmt", "expand", "rev", "paste", "join", "tac",
    ]

    private static func isReadOnly(_ words: [String]) -> Bool {
        // A line of variable assignments only.
        guard let first = words.first else { return true }
        let name = ShellCommandText.baseName(first)
        let args = Array(words.dropFirst())
        if let acting = actingOptions[name], args.contains(where: { $0.range(of: acting, options: .regularExpression) != nil }) { return false }
        if readers.contains(name) { return true }
        func flag(matching pattern: String) -> Bool {
            args.contains { $0.range(of: pattern, options: .regularExpression) != nil }
        }
        let positional = args.filter { !$0.hasPrefix("-") }
        switch name {
        case "tail":
            return !flag(matching: #"^-[A-Za-z0-9]*[fF]|^--follow"#)
        case "find":
            let acting: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"]
            return !args.contains(where: acting.contains)
        case "fd":
            return !args.contains { ["-x", "-X", "--exec", "--exec-batch"].contains($0) }
        case "sort":
            return !flag(matching: #"^-[A-Za-z]*o|^--output"#)
        case "uniq":
            return positional.count <= 1
        case "xxd":
            return positional.count <= 1 && !flag(matching: #"^-r"#)
        case "sed":
            return sedIsReadOnly(args)
        case "awk", "gawk":
            return !args.contains("-f") && !args.contains { arg in
                [">", "|", "system", "getline", "close(", "fflush", "printf >"].contains { arg.contains($0) }
            }
        case "plutil":
            if args.contains(where: { ["-convert", "-replace", "-insert", "-remove", "-create"].contains($0) }) { return false }
            if let output = args.firstIndex(of: "-o") { return args.indices.contains(output + 1) && args[output + 1] == "-" }
            return args.contains { ["-p", "-lint", "-type", "-help", "-extract"].contains($0) }
        case "defaults":
            return ["read", "read-type", "domains", "find", "help"].contains(args.first ?? "")
        case "log":
            return args.first == "show"
        case "launchctl":
            return ["list", "print", "print-disabled"].contains(args.first ?? "")
        case "pmset":
            return args.first == "-g"
        case "diskutil":
            return ["list", "info"].contains(args.first ?? "")
        case "sysctl":
            return !args.contains { $0 == "-w" || $0.contains("=") }
        case "ifconfig":
            return args.count <= 1
        case "codesign":
            return args.contains { ["-d", "-v", "--display", "--verify"].contains($0) || $0.hasPrefix("-dv") || $0.hasPrefix("-vv") }
                && !args.contains { ["-s", "--sign", "-f", "--force", "--remove-signature"].contains($0) }
        case "spctl":
            return args.contains { ["-a", "--assess"].contains($0) || $0.hasPrefix("-a") }
                && !args.contains { $0.hasPrefix("--add") || $0.hasPrefix("--remove") || $0.hasPrefix("--enable")
                    || $0.hasPrefix("--disable") || $0.hasPrefix("--master") }
        case "lipo":
            return args.contains { ["-info", "-archs", "-detailed_info"].contains($0) } && !args.contains("-output")
        case "pkgutil":
            return args.contains { ["--pkgs", "--pkg-info", "--files", "--file-info"].contains($0) }
                && !args.contains { $0.hasPrefix("--forget") || $0.hasPrefix("--expand") || $0.hasPrefix("--flatten") }
        case "xcrun":
            if args.first == "simctl" { return args.dropFirst().first == "list" }
            if args.first == "xcodebuild" { return isReadOnly(Array(args)) }
            return args.first.map { $0.hasPrefix("--show") || $0 == "--find" } ?? false
        case "xcodebuild":
            let actions: Set<String> = ["build", "test", "archive", "clean", "install", "analyze", "build-for-testing",
                                        "test-without-building", "docbuild", "installsrc", "-exportArchive",
                                        "-resolvePackageDependencies", "-exportLocalizations", "-importLocalizations",
                                        "-create-xcframework", "-runFirstLaunch", "-downloadPlatform", "-downloadAllPlatforms"]
            return args.contains { ["-version", "-showsdks", "-list", "-showBuildSettings", "-showdestinations"].contains($0) }
                && !args.contains(where: actions.contains)
        case "swift", "node", "python3", "python", "ruby", "go", "java", "rustc", "cargo", "clang", "gcc":
            return args == ["--version"] || args == ["-version"] || args == ["version"]
        case "brew":
            return ["list", "ls", "info", "--version", "config", "deps", "leaves", "--prefix"].contains(args.first ?? "")
        case "npm", "pnpm", "yarn":
            return ["ls", "list", "view", "info", "why", "explain", "--version", "-v"].contains(args.first ?? "")
        case "docker":
            return ["ps", "images", "inspect", "version", "info", "logs"].contains(args.first ?? "")
                && !args.contains { $0 == "-f" || $0 == "--follow" }
        case "tailscale":
            return ["status", "ip", "version"].contains(args.first ?? "")
        case "git":
            return gitIsReadOnly(args)
        case "gh":
            return ghIsReadOnly(args)
        case "cantrip":
            // Reading tabs is fine; asking one (or anything else Cantrip does) isn't.
            if args.first == "tab" { return ["list", "read"].contains(args.dropFirst().first ?? "list") }
            if args.first == "env" { return ["list", "show"].contains(args.dropFirst().first ?? "list") }
            if args.first == "space" { return ["list", "history"].contains(args.dropFirst().first ?? "") }
            return args.first == "handoffs"
        default:
            return false
        }
    }

    /// `sed` that prints or substitutes on stdout: no in-place edit, no `w`/`e` commands.
    private static func sedIsReadOnly(_ args: [String]) -> Bool {
        var scripts: [String] = []
        var index = 0
        var sawScript = false
        while index < args.count {
            let arg = args[index]
            if arg.hasPrefix("-i") || arg.hasPrefix("-I") || arg.hasPrefix("--in-place") || arg == "-f" || arg.hasPrefix("--file") {
                return false
            }
            if arg == "-e" || arg == "--expression" {
                guard index + 1 < args.count else { return false }
                scripts.append(args[index + 1])
                sawScript = true
                index += 2
                continue
            }
            if !arg.hasPrefix("-"), !sawScript {
                scripts.append(arg)
                sawScript = true
            }
            index += 1
        }
        let address = #"(?:\d+|\$|/[^/]*/)"#
        let printRange = #"^\s*(?:\#(address)(?:\s*,\s*\#(address))?)?\s*[pd=]?\s*$"#
        let substitution = #"^\s*(?:\#(address)(?:\s*,\s*\#(address))?)?\s*s(.).*\1.*\1[gpiI0-9]*\s*$"#
        return scripts.allSatisfy { script in
            script.split(separator: ";").allSatisfy { part in
                let piece = String(part)
                return piece.range(of: printRange, options: .regularExpression) != nil
                    || piece.range(of: substitution, options: .regularExpression) != nil
            }
        }
    }

    private static func gitIsReadOnly(_ args: [String]) -> Bool {
        var rest = args[...]
        while let first = rest.first, first.hasPrefix("-") {
            switch first {
            case "-C", "--git-dir", "--work-tree", "--namespace":
                rest = rest.dropFirst(2)
            case "--no-pager", "-P", "--no-optional-locks", "--bare", "--literal-pathspecs":
                rest = rest.dropFirst()
            default:
                guard first.hasPrefix("--git-dir=") || first.hasPrefix("--work-tree=") else { return false }
                rest = rest.dropFirst()
            }
        }
        guard let command = rest.first else { return true }
        let more = Array(rest.dropFirst())
        if more.contains(where: { $0 == "--output" || $0.hasPrefix("--output=") || $0 == "-O" || $0.hasPrefix("--open-files-in-pager") }) {
            return false
        }
        let reading: Set<String> = [
            "status", "log", "show", "diff", "blame", "annotate", "rev-parse", "rev-list", "describe", "ls-files",
            "ls-tree", "ls-remote", "cat-file", "shortlog", "grep", "name-rev", "merge-base", "for-each-ref",
            "count-objects", "check-ignore", "check-attr", "var", "version", "help", "whatchanged", "cherry",
            "range-diff", "show-ref", "show-branch", "verify-commit", "verify-tag", "diff-tree", "diff-files", "diff-index",
        ]
        if reading.contains(command) { return true }
        switch command {
        case "branch", "tag":
            let changing: Set<String> = ["-d", "-D", "-m", "-M", "-c", "-C", "-f", "-a", "-s", "-u", "-F", "-t",
                                         "--delete", "--move", "--copy", "--force", "--set-upstream-to", "--unset-upstream",
                                         "--edit-description", "--track", "--no-track", "--annotate", "--sign", "--file",
                                         "--message", "--create-reflog", "-e", "--edit"]
            // -a lists every branch; for tags it annotates.
            let changes = command == "branch" ? changing.subtracting(["-a"]) : changing
            if more.contains(where: { changes.contains($0) || $0.hasPrefix("--set-upstream-to=") || $0.hasPrefix("--message=")
                || ($0.hasPrefix("-m") && $0.count > 2) }) { return false }
            let valued: Set<String> = ["--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--format", "--sort", "--column"]
            let listing = more.contains("--list") || more.contains("-l")
            var index = 0
            while index < more.count {
                let arg = more[index]
                if valued.contains(arg) { index += 2; continue }
                if !arg.hasPrefix("-"), !listing { return false }
                index += 1
            }
            return true
        case "remote":
            return more.isEmpty || more == ["-v"] || more == ["--verbose"] || ["show", "get-url"].contains(more.first ?? "")
        case "config":
            if ["get", "list"].contains(more.first ?? "") { return true }
            let setting: Set<String> = ["--unset", "--unset-all", "--add", "--replace-all", "--rename-section",
                                        "--remove-section", "-e", "--edit", "set", "unset"]
            return more.contains { ["--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l"].contains($0) }
                && !more.contains(where: setting.contains)
        case "stash":
            return ["list", "show"].contains(more.first ?? "")
        case "worktree":
            return more.first == "list"
        case "reflog":
            return !more.contains { ["expire", "delete"].contains($0) }
        case "notes":
            return ["list", "show"].contains(more.first ?? "list")
        case "submodule":
            return more.isEmpty || ["status", "summary"].contains(more.first ?? "")
        case "lfs":
            return ["ls-files", "status", "env", "version"].contains(more.first ?? "")
        default:
            return false
        }
    }

    private static func ghIsReadOnly(_ args: [String]) -> Bool {
        guard let group = args.first else { return true }
        if args.contains(where: { ["--web", "-w", "--watch"].contains($0) }) { return false }
        let action = args.dropFirst().first ?? ""
        switch group {
        case "--version", "version", "search", "status":
            return true
        case "run": return ["list", "view"].contains(action)
        case "pr": return ["list", "view", "status", "checks", "diff"].contains(action)
        case "issue": return ["list", "view", "status"].contains(action)
        case "release", "repo", "workflow", "label", "secret", "variable": return ["list", "view"].contains(action)
        case "cache": return action == "list"
        case "auth": return action == "status"
        case "api":
            var index = 1
            while index < args.count {
                let arg = args[index]
                if ["-f", "-F", "--field", "--raw-field", "--input"].contains(arg) || arg.hasPrefix("--field=")
                    || arg.hasPrefix("--raw-field=") || arg.hasPrefix("--input=") { return false }
                if arg == "-X" || arg == "--method" {
                    guard index + 1 < args.count, args[index + 1].uppercased() == "GET" else { return false }
                    index += 2
                    continue
                }
                if arg.hasPrefix("--method=") || (arg.hasPrefix("-X") && arg.count > 2) {
                    let method = arg.hasPrefix("--method=") ? String(arg.dropFirst(9)) : String(arg.dropFirst(2))
                    guard method.uppercased() == "GET" else { return false }
                }
                index += 1
            }
            return true
        default:
            return false
        }
    }
}

/// A `tab ask` question's temporary child of the tab asked: a fresh session of that tab's backend
/// and model, in its folder, given its conversation (earlier turns as a compact summary and recent
/// turns, and the turn it's on now with its steps so far) and its memory notes, read-only. It
/// answers one question (`TabAskPolicy`), and is then deleted: its backend process, session files
/// and defaults. It never joins the tab's history, queue or child tabs, so it answers at once
/// while the tab works, and the tab's turn goes on untouched.
@MainActor
final class TabAskChild {
    /// What deleting a child's backend session takes, saved with its ask so a child cut off by a
    /// crash is still deleted at the next launch.
    struct Footprint: Codable, Equatable {
        var childID: UUID
        var backend: String
        /// Where Claude Code, Codex and Antigravity keep the session ID (Cantrip's defaults).
        var persistKey: String
        /// Backend session IDs (Copilot CLI sessions, or the one Claude/Codex/Antigravity session).
        var sessions: [String] = []
        var workdir: String
    }

    struct FallbackTarget {
        let kind: BackendKind
        let selection: SessionModelSelection?
    }

    struct Spec {
        let id: UUID
        let kind: BackendKind
        let selection: SessionModelSelection?
        let workdir: String
        let label: String
        var guardrail: CantripHomeGuardrail = .answerOnly
        var allowedMCPServers: Set<String>? = nil
        /// Ordered fallback targets tried automatically if the primary hits a usage limit or outage.
        /// Empty for Private Local / `localOnly` Specialist Agents.
        var fallbackTargets: [FallbackTarget] = []
        var persistKey: String { "tabAskChild.\(id.uuidString)" }
        var model: String { selection?.model.isEmpty == false ? selection!.model : "default model" }
    }

    /// Hard total ceiling before a question's child stops and is deleted (15 minutes by default).
    /// The `tabAskTimeLimit` default (seconds) overrides it, to check a timeout on a running Mac.
    static var timeLimit: TimeInterval = 900
    /// Inactivity (stall) watchdog: stops a silent/wedged copy after this long without any tool,
    /// thinking, text, status, or heartbeat event (5 minutes by default). Re-armed on every
    /// progress event up to `timeLimit`. Overridable via `tabAskInactivityLimit`.
    static var inactivityLimit: TimeInterval = 300
    private static var effectiveTimeLimit: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "tabAskTimeLimit")
        return override > 0 ? override : timeLimit
    }
    private static var effectiveInactivityLimit: TimeInterval {
        let override = UserDefaults.standard.double(forKey: "tabAskInactivityLimit")
        let configured = override > 0 ? override : inactivityLimit
        return min(configured, effectiveTimeLimit)
    }
    /// Tests stand in for the real backends here.
    static var makeBackend: ((Spec) -> Backend)?
    /// Seconds before deleting the session (the backend's process exits after reset) and before
    /// deleting again what it wrote on its way out.
    static var cleanupDelays: (first: TimeInterval, second: TimeInterval) = (1.5, 3)
    /// Children answering now: their processes can't ask other tabs.
    private(set) static var running: Set<UUID> = []

    let spec: Spec
    private(set) var activeSpec: Spec
    private(set) var footprint: Footprint
    private(set) var retiredFootprints: [Footprint] = []
    let startedAt = Date()
    private(set) var profiler: HarnessTurnProfiler?
    var onStatus: ((String) -> Void)?
    var onFootprint: ((Footprint) -> Void)?
    var onFinish: ((Result<String, TabInsight.Failure>) -> Void)?
    var onCleaned: ((Footprint) -> Void)?
    private var backend: Backend?
    private var text = ""
    private var totalTimer: Task<Void, Never>?
    private var inactivityTimer: Task<Void, Never>?
    private var activeInactivityLimit: TimeInterval = 0
    private var hasReportedStatus = false
    private var finished = false
    private var stoppedManually = false
    /// A conversation-only copy ran a tool, on any attempt: nothing it says leaves this device.
    private var usedTool = false
    private var attemptGeneration = 0
    private var reportedUsageLimit: UsageLimitReport?
    private var turnEnd = PendingTurnEnd()
    private var savedPrompt = ""
    private var savedQuestion = ""
    private var savedTurns: [ConversationTurn] = []
    private var attemptedKeys: Set<FallbackEntry> = []
    private var attemptErrors: [(label: String, reason: String)] = []

    init(spec: Spec) {
        self.spec = spec
        self.activeSpec = spec
        footprint = Footprint(childID: spec.id, backend: spec.kind.rawValue, persistKey: spec.persistKey, workdir: spec.workdir)
    }

    func start(prompt: String, question: String, turns: [ConversationTurn]) {
        profiler = HarnessTurnProfiler(prompt: question, started: startedAt)
        Self.running.insert(spec.id)
        savedPrompt = prompt
        savedQuestion = question
        savedTurns = turns
        let totalLimit = Self.effectiveTimeLimit
        let idleLimit = Self.effectiveInactivityLimit
        activeInactivityLimit = idleLimit < totalLimit ? idleLimit : 0
        totalTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(totalLimit * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.stoppedManually = true
            self?.finish(.failure(.init("It didn't answer within \(Self.minutes(totalLimit)), so its temporary copy was stopped and deleted.")))
        }
        launchAttempt(spec: activeSpec)
    }

    private func launchAttempt(spec current: Spec) {
        activeSpec = current
        attemptGeneration += 1
        let gen = attemptGeneration
        reportedUsageLimit = nil
        text = ""
        footprint.backend = current.kind.rawValue
        let effectiveModel = AppSettings.shared.effectiveModel(current.kind, chosen: current.selection?.model ?? "")
        attemptedKeys.insert(FallbackEntry(backend: current.kind.rawValue, model: effectiveModel))
        attemptedKeys.insert(FallbackEntry(backend: current.kind.rawValue, model: current.selection?.model ?? ""))
        let backend = Self.makeBackend?(current) ?? Self.standardBackend(current) { [weak self] session in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.recordSession(session) }
            }
        }
        self.backend = backend
        if current.kind != .localModel { UsageTracker.shared.recordQuery(backend: current.kind) }
        let request = BackendRequest(prompt: savedPrompt, userMessage: savedQuestion, previousTurns: savedTurns)
        let route = AdaptivePrompt.Route(backend: current.kind, model: effectiveModel, restricted: true)
        let choice = AdaptivePrompt.Choice(style: .baseline, reason: .restricted, job: .question)
        let built = AdaptivePrompt.build(request, materials: .init(), choice: choice)
        profiler?.promptEfficiency.record(built, route: route, choice: choice, specialistCharacters: nil,
                                         userCharacters: savedPrompt.contains(savedQuestion) ? savedQuestion.count : nil,
                                         store: .shared)
        profiler?.dispatch()
        backend.send(request, workdir: current.workdir) { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.attemptGeneration == gen else { return }
                    self.handle(event)
                }
            }
        }
        armInactivityTimer()
    }

    private func armInactivityTimer() {
        inactivityTimer?.cancel()
        inactivityTimer = nil
        let idleLimit = activeInactivityLimit
        guard idleLimit > 0, !finished else { return }
        let gen = attemptGeneration
        inactivityTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(idleLimit * 1_000_000_000)) // check:allow-timer: bounded inactivity watchdog for temporary tab-ask copy
            guard !Task.isCancelled else { return }
            guard let self, self.attemptGeneration == gen else { return }
            self.handleAttemptFailure("It went quiet for \(Self.minutes(idleLimit)) without answering, so its temporary copy was stopped and deleted.", reason: .timedOut)
        }
    }

    /// Stops it now (Cantrip quitting, or the ask withdrawn).
    func stop(_ reason: String) {
        stoppedManually = true
        finish(.failure(.init(reason)))
    }

    private func recordSession(_ session: String) {
        guard !footprint.sessions.contains(session) else { return }
        footprint.sessions.append(session)
        guard !finished else {
            // Named only after it stopped: delete that session too.
            var late = footprint
            late.sessions = [session]
            let delay = Self.cleanupDelays.first
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                TabAskChildCleanup.remove(late)
                Log.write("tab-ask: child \(late.childID.uuidString.prefix(8)) deleted a session named after it stopped (\(session))")
            }
            return
        }
        onFootprint?(footprint)
    }

    private func handle(_ event: BackendEvent) {
        guard !finished else { return }
        switch event {
        case .usage(let usage):
            profiler?.usage(usage)
        case .context(let context):
            profiler?.context(context)
        case .textDelta(let delta):
            if !delta.isEmpty { profiler?.token() }
            armInactivityTimer()
            text += delta
        case .thinkingDelta:
            profiler?.token()
            armInactivityTimer()
            if !hasReportedStatus {
                hasReportedStatus = true
                onStatus?("Thinking…")
            }
        case .status(let status):
            armInactivityTimer()
            let trimmed = status.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                hasReportedStatus = true
                onStatus?(trimmed)
            }
        case .heartbeat, .inputRead, .turnContinues:
            armInactivityTimer()
        case .activity(let activity):
            profiler?.activity(activity)
            if spec.guardrail == .conversationOnly, TabAskPolicy.mayHaveRead(activity, activeSpec.kind) { usedTool = true }
            armInactivityTimer()
            if activity.state == .running {
                hasReportedStatus = true
                onStatus?(activity.title)
            }
        case .inputRequired(let request):
            // Nobody answers for a question's child: no approvals, no questions to the user.
            request.cancel()
        case .usageLimit(let report):
            reportedUsageLimit = report
        case .turnEnd(let end):
            turnEnd.note(end)
        case .done:
            _ = turnEnd.finish()
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if usedTool {
                stoppedManually = true
                finish(.failure(.init("Its answer was withheld: the temporary copy used a tool, and a question from another device is answered from the conversation only. Read the tab with `tab read` instead.")))
            } else if answer.isEmpty {
                handleAttemptFailure("Its temporary copy finished without an answer.")
            } else {
                BackendLimitTracker.shared.clearOutage(activeSpec.kind, model: activeSpec.selection?.model)
                profiler?.backendDone()
                finish(.success(answer))
            }
        case .failure(let message):
            handleAttemptFailure(String(message.prefix(300)), end: turnEnd.fail(message))
        default:
            break
        }
    }

    /// `reason` is for a failure Cantrip itself decided on; `end` is what the backend said.
    private func handleAttemptFailure(_ message: String, reason: TurnEnd.Reason? = nil, end stated: TurnEnd? = nil) {
        guard !finished else { return }
        let end = stated ?? .stated(reason, message: message)
        profiler?.interrupt()
        let report = reportedUsageLimit
        reportedUsageLimit = nil
        let effectiveModel = AppSettings.shared.effectiveModel(activeSpec.kind, chosen: activeSpec.selection?.model ?? "")
        let attemptLabel = effectiveModel.isEmpty ? activeSpec.kind.rawValue
            : "\(activeSpec.kind.rawValue) · \(AppSettings.shared.fallbackModelLabel(activeSpec.kind, effectiveModel))"
        let classification = BackendFailoverClassifier.classify(
            end, usageLimitReport: report, isOnline: NetworkMonitor.shared.isOnline, failClosed: true
        )
        switch classification {
        case .usageLimit(let lim):
            BackendLimitTracker.shared.markLimited(activeSpec.kind, model: effectiveModel, message: message, report: lim)
        case .modelUnavailable(let reason):
            BackendLimitTracker.shared.markOutage(activeSpec.kind, model: effectiveModel, modelSpecific: true, reason: reason)
        case .providerOutage(let reason):
            BackendLimitTracker.shared.markOutage(activeSpec.kind, model: effectiveModel, modelSpecific: false, reason: reason,
                                                  cooldown: BackendFailoverClassifier.outageCooldown(for: end))
        case .nonFailover:
            break
        }
        attemptErrors.append((label: attemptLabel, reason: BackendFailoverClassifier.shortReason(message)))

        // Only fail over when stop wasn't manual, no partial answer arrived, and the failure is eligible.
        if !stoppedManually, classification != .nonFailover,
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let next = spec.fallbackTargets.first(where: { candidate in
               let model = AppSettings.shared.effectiveModel(candidate.kind, chosen: candidate.selection?.model ?? "")
               let key = FallbackEntry(backend: candidate.kind.rawValue, model: model)
               let rawKey = FallbackEntry(backend: candidate.kind.rawValue, model: candidate.selection?.model ?? "")
               return !attemptedKeys.contains(key) && !attemptedKeys.contains(rawKey)
                   && BackendLimitTracker.shared.routingBlock(candidate.kind, model: model) == nil
           }) {
            // Harvest any persisted CLI session ID for the failed backend BEFORE resetting UserDefaults.
            harvestPersistedSession(into: &footprint, kind: activeSpec.kind)
            retiredFootprints.append(footprint)
            footprint = Footprint(childID: spec.id, backend: next.kind.rawValue, persistKey: spec.persistKey, workdir: spec.workdir)
            let oldBackend = backend
            backend = nil
            oldBackend?.cancel()
            oldBackend?.reset()
            let nextSpec = Spec(
                id: spec.id,
                kind: next.kind,
                selection: next.selection,
                workdir: spec.workdir,
                label: spec.label,
                guardrail: spec.guardrail,
                allowedMCPServers: spec.allowedMCPServers,
                fallbackTargets: spec.fallbackTargets
            )
            Log.write("tab-ask: \(attemptLabel) failed (\(BackendFailoverClassifier.shortReason(message))) — falling back to \(next.kind.rawValue) (\(nextSpec.model))")
            onStatus?("Retrying on \(next.kind.rawValue)…")
            launchAttempt(spec: nextSpec)
            return
        }

        if attemptErrors.count > 1 {
            let summary = "All configured backends failed: "
                + attemptErrors.enumerated().map { "\($0.offset + 1). \($0.element.label): \($0.element.reason)" }.joined(separator: "; ")
            finish(.failure(.init(summary)))
        } else {
            finish(.failure(.init(message)))
        }
    }

    private func harvestPersistedSession(into fp: inout Footprint, kind: BackendKind) {
        if kind != .copilot, kind != .copilotRemote,
           let session = UserDefaults.standard.string(forKey: fp.persistKey), !session.isEmpty,
           !fp.sessions.contains(session) {
            fp.sessions.append(session)
        }
    }

    private func finish(_ result: Result<String, TabInsight.Failure>) {
        guard !finished else { return }
        finished = true
        totalTimer?.cancel()
        totalTimer = nil
        inactivityTimer?.cancel()
        inactivityTimer = nil
        Self.running.remove(spec.id)
        // Claude Code, Codex and Antigravity keep their session ID in defaults; read it before reset.
        harvestPersistedSession(into: &footprint, kind: activeSpec.kind)
        let backend = self.backend
        self.backend = nil
        backend?.cancel()
        backend?.reset()
        onFinish?(result)
        let allFootprints = retiredFootprints + [footprint]
        let finalFootprint = footprint
        let delays = Self.cleanupDelays
        Task.detached(priority: .utility) {
            // The backend's process exits after reset; files it writes on its way out go too.
            try? await Task.sleep(nanoseconds: UInt64(delays.first * 1_000_000_000))
            for fp in allFootprints { _ = TabAskChildCleanup.remove(fp) }
            try? await Task.sleep(nanoseconds: UInt64(delays.second * 1_000_000_000))
            var left: [String] = []
            var checked: [String] = []
            for fp in allFootprints {
                left += TabAskChildCleanup.remove(fp)
                checked += TabAskChildCleanup.paths(fp).map(\.path)
            }
            await MainActor.run { [weak self] in
                if left.isEmpty {
                    Log.write("tab-ask: child \(finalFootprint.childID.uuidString.prefix(8)) deleted (\(allFootprints.map(\.backend).joined(separator: "→")); "
                              + "gone: \(checked.isEmpty ? "no session files" : checked.joined(separator: ", ")))")
                } else {
                    Log.write("tab-ask: child \(finalFootprint.childID.uuidString.prefix(8)) left \(left.count) path(s): \(left.prefix(3).joined(separator: ", "))")
                }
                self?.onCleaned?(finalFootprint)
            }
        }
    }

    nonisolated static func minutes(_ seconds: TimeInterval) -> String {
        seconds >= 60 ? "\(Int((seconds / 60).rounded())) minute\(Int((seconds / 60).rounded()) == 1 ? "" : "s")" : "\(Int(seconds)) seconds"
    }

    /// The tab's backend and model, read-only through the answer-only or agent-consult guardrail.
    static func standardBackend(_ spec: Spec, onSession: @escaping (String) -> Void) -> Backend {
        let selection = spec.selection
        let excludedMCP: Set<String> = {
            guard spec.guardrail == .agentConsult else { return [] }
            let configured = CantripHomeTaskTools.configuredServers()
            if let allowed = spec.allowedMCPServers, !allowed.isEmpty {
                return Set(configured.filter { !allowed.contains(DuplexVoiceToolPolicy.normalizeServerName($0)) })
            }
            return Set(configured.filter { AgentConsultPolicy.excludedDefaultServers.contains(DuplexVoiceToolPolicy.normalizeServerName($0)) })
        }()
        switch spec.kind {
        case .copilot, .copilotRemote:
            // Copilot Remote sessions can't be found again to delete, so its question runs on the
            // Copilot CLI with the same model.
            let copilot = CopilotBackend()
            copilot.tabID = spec.id
            copilot.modelOverride = selection?.model
            copilot.effortOverride = selection?.effort
            copilot.contextTierOverride = selection?.contextTier
            copilot.allowToolsOverride = true
            copilot.excludedTools = ["task"]
            if !excludedMCP.isEmpty { copilot.disabledMcpServers = Array(excludedMCP).sorted() }
            copilot.sessionStorageKey = nil
            copilot.guardrail = spec.guardrail
            copilot.guardrailLabel = spec.label
            copilot.onAgentSession = onSession
            return copilot
        case .claudeCode:
            let claude = ClaudeCodeBackend(persistKey: spec.persistKey)
            claude.tabID = spec.id
            claude.modelOverride = selection.map { $0.model.isEmpty ? "default" : $0.model }
            claude.effortOverride = selection?.effort
            if !excludedMCP.isEmpty { claude.excludedMcpServers = excludedMCP }
            claude.guardrail = spec.guardrail
            claude.guardrailLabel = spec.label
            return claude
        case .codex:
            let codex = CodexBackend(persistKey: spec.persistKey,
                                     modelOverride: selection.flatMap { $0.model.isEmpty ? nil : $0.model },
                                     effortOverride: selection.flatMap { $0.effort.isEmpty ? nil : $0.effort })
            codex.tabID = spec.id
            if !excludedMCP.isEmpty { codex.excludedMcpServers = excludedMCP }
            codex.guardrail = spec.guardrail
            codex.guardrailLabel = spec.label
            return codex
        case .antigravity:
            let antigravity = AntigravityBackend(persistKey: spec.persistKey,
                                                 modelOverride: selection.flatMap { $0.model.isEmpty ? nil : $0.model },
                                                 effortOverride: selection.flatMap { $0.effort.isEmpty ? nil : $0.effort })
            antigravity.tabID = spec.id
            antigravity.guardrail = spec.guardrail
            antigravity.guardrailLabel = spec.label
            return antigravity
        case .acp:
            let acp = ACPBackend(
                persistKey: spec.persistKey,
                modelOverride: selection.flatMap { $0.model.isEmpty ? nil : $0.model }
            )
            acp.tabID = spec.id
            if !excludedMCP.isEmpty { acp.excludedMcpServers = excludedMCP }
            acp.guardrail = spec.guardrail
            acp.guardrailLabel = spec.label
            return acp
        case .localModel:
            let local = OpenAICompatibleBackend()
            local.tabID = spec.id
            local.modelOverride = selection.flatMap { $0.model.isEmpty ? nil : $0.model }
            local.guardrail = spec.guardrail
            local.guardrailLabel = spec.label
            local.readOnly = spec.guardrail != .agentConsult
            return local
        }
    }

    // MARK: - The prompt

    /// The child's message: who it is and its rules, the tab's state and the turn it's on, then the
    /// question. Earlier turns travel as `previousTurns` (the backend sends a compact summary and
    /// the recent ones); `memory` is the vault's read-only block.
    static func prompt(question: String, askerTitle: String, tab: ChatSession, context: ChatSession.QuestionContext,
                       child: ChildTab?, memory: String, conversationOnly: Bool = false) -> String {
        let title = TabInsight.oneLine(tab.title, 80)
        let limits = conversationOnly ? "Answer only, from the conversation above and the turn below. The question came from another device, so use no tool at all, not even to read a file: Cantrip refuses it, and withholds an answer given after one. If the conversation doesn't say, say so." : "Answer only. You may read files, logs, git state and the conversation, and run read-only commands."
        var lines = [
            """
            (You are a temporary, read-only copy of the tab “\(title)”, started only to answer one question from \(askerTitle), sent with `tab ask`. The tab keeps working and never sees this. You have its conversation (earlier turns above as context, and the turn it's on now below), and you run in its project folder with its model.

            \(limits) Don't edit files, commit, push, deploy, start builds or simulators, create handoffs, tasks or child tabs, or message other tabs: Cantrip refuses those. If answering needs a change, say what would need to change and suggest a handoff to the tab. Answer briefly and directly; your reply goes back to \(askerTitle), and this copy is deleted afterwards.)
            """,
        ]
        var state = "Tab “\(title)” (\(tab.id.uuidString)); folder \(tab.workdir.isEmpty ? "none" : tab.workdir); " + TabInsight.state(of: tab)
        if let child { state += "; child tab of “\(TabInsight.oneLine(child.parentTitle, 60))” (\(child.statusLine.lowercased()))" }
        lines.append(state + ".")
        if let current = context.current {
            var block = ["The turn it's working on now (still running"
                         + (current.startedAt.map { ", started \(Self.clock.string(from: $0))" } ?? "") + "):",
                         "Request: " + TabInsight.clip(current.request, head: 3_000, tail: 1_000)]
            let steps = current.steps.suffix(15)
            if !steps.isEmpty {
                block.append("Steps so far" + (current.steps.count > steps.count ? " (latest \(steps.count) of \(current.steps.count))" : "") + ":")
                for step in steps {
                    let mark = switch step.state {
                    case .running: "… "
                    case .succeeded: "✓ "
                    case .failed: "✗ "
                    case .cancelled: "– "
                    }
                    block.append("- " + mark + TabInsight.oneLine(step.title, 160)
                                 + (step.state == .running ? " (running)" : ""))
                }
            }
            if !current.reply.isEmpty {
                block.append("Its reply so far: " + TabInsight.clip(current.reply, head: 1_000, tail: 3_000))
            }
            lines.append(block.joined(separator: "\n"))
        }
        if !context.queued.isEmpty {
            lines.append("Waiting in its queue: " + context.queued.prefix(3).map { "“\(TabInsight.oneLine($0, 100))”" }.joined(separator: "; ")
                         + (context.queued.count > 3 ? " and \(context.queued.count - 3) more" : "") + ".")
        }
        lines.append("Question from \(askerTitle):\n\(question)")
        return lines.joined(separator: "\n\n") + memory
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

/// Deletes a question's child: its backend session files and index rows, and its defaults.
enum TabAskChildCleanup {
    struct Roots: Sendable {
        var home: URL

        static var standard: Roots { Roots(home: FileManager.default.homeDirectoryForCurrentUser) }
        var copilotState: URL { home.appendingPathComponent(".copilot/session-state", isDirectory: true) }
        var copilotStore: URL { home.appendingPathComponent(".copilot/session-store.db") }
        var claudeProjects: URL { home.appendingPathComponent(".claude/projects", isDirectory: true) }
        var codexSessions: URL { home.appendingPathComponent(".codex/sessions", isDirectory: true) }
        var codex: URL { home.appendingPathComponent(".codex", isDirectory: true) }
        var antigravity: URL { home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true) }
    }

    /// The paths a child's sessions would leave, for checks: each must be gone after `remove`.
    static func paths(_ footprint: TabAskChild.Footprint, roots: Roots = .standard) -> [URL] {
        var paths: [URL] = []
        let files = FileManager.default
        for session in footprint.sessions where UUID(uuidString: session) != nil {
            switch BackendKind(rawValue: footprint.backend) {
            case .copilot, .copilotRemote, nil:
                paths.append(roots.copilotState.appendingPathComponent(session, isDirectory: true))
            case .claudeCode:
                let folders = (try? files.contentsOfDirectory(at: roots.claudeProjects, includingPropertiesForKeys: nil)) ?? []
                for folder in folders {
                    paths.append(folder.appendingPathComponent("\(session).jsonl"))
                    paths.append(folder.appendingPathComponent(session, isDirectory: true))
                }
                for name in ["session-env", "file-history", "todos", "tasks"] {
                    paths.append(roots.home.appendingPathComponent(".claude/\(name)/\(session)"))
                }
            case .codex:
                if let rollout = TranscriptScrubber.codexRollout(session, in: roots.codexSessions) { paths.append(rollout) }
            case .antigravity:
                paths.append(roots.antigravity.appendingPathComponent("brain/\(session)", isDirectory: true))
                for suffix in [".db", ".db-wal", ".db-shm", ".pb"] {
                    paths.append(roots.antigravity.appendingPathComponent("conversations/\(session)\(suffix)"))
                }
                paths.append(roots.antigravity.appendingPathComponent("annotations/\(session).pbtxt"))
            case .localModel, .acp:
                break
            }
        }
        return paths
    }

    /// Deletes everything; returns the paths still there.
    @discardableResult
    static func remove(_ footprint: TabAskChild.Footprint, roots: Roots = .standard) -> [String] {
        let files = FileManager.default
        let kind = BackendKind(rawValue: footprint.backend)
        if kind == .copilot || kind == .copilotRemote {
            let folders = footprint.sessions.map { roots.copilotState.appendingPathComponent($0, isDirectory: true) }
            TranscriptScrubber.waitForCopilotRuntimes(in: folders, timeout: 10)
        }
        for path in paths(footprint, roots: roots) where files.fileExists(atPath: path.path) {
            do { try files.removeItem(at: path) } catch {
                Log.write("tab-ask: couldn't delete \(path.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let sessions = footprint.sessions.filter { UUID(uuidString: $0) != nil }
        if !sessions.isEmpty {
            switch kind {
            case .copilot, .copilotRemote, nil:
                deleteRows(in: roots.copilotStore, ids: sessions, idColumn: "session_id", ownTable: "sessions")
            case .codex:
                for database in codexDatabases(roots) {
                    deleteRows(in: database, ids: sessions, idColumn: "thread_id", ownTable: "threads")
                }
            default:
                break
            }
        }
        let defaults = UserDefaults.standard
        for suffix in ["", ".seenTurns", ".folder", ".workdir", ".folderRules", ClaudeCostLedger.keySuffix] {
            defaults.removeObject(forKey: footprint.persistKey + suffix)
        }
        return paths(footprint, roots: roots).filter { files.fileExists(atPath: $0.path) }.map(\.path)
    }

    private static func codexDatabases(_ roots: Roots) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: roots.codex.path)) ?? []
        return names.filter { ($0.hasPrefix("state_") || $0.hasPrefix("thread_history_")) && $0.hasSuffix(".sqlite") }
            .map { roots.codex.appendingPathComponent($0) }
    }

    /// Removes a session's rows: every table with `idColumn`, and its own row in `ownTable`.
    static func deleteRows(in database: URL, ids: [String], idColumn: String, ownTable: String) {
        guard FileManager.default.fileExists(atPath: database.path) else { return }
        do {
            let store = try SQLiteStore(database)
            let tables = try store.rows("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.first as? String }
            try store.execute("PRAGMA secure_delete = ON")
            try store.execute("BEGIN IMMEDIATE")
            do {
                for table in tables where !table.hasPrefix("sqlite_") && !table.contains("_data") && !table.contains("_idx")
                    && !table.contains("_docsize") && !table.contains("_config") && !table.contains("_content") {
                    let columns = store.columns(table)
                    for id in ids {
                        if columns.contains(idColumn) {
                            try store.execute("DELETE FROM \"\(table)\" WHERE \(idColumn) = ?", [id])
                        }
                        if table == ownTable, columns.contains("id") {
                            try store.execute("DELETE FROM \"\(table)\" WHERE id = ?", [id])
                        }
                        if columns.contains("parent_thread_id"), columns.contains("child_thread_id") {
                            try store.execute("DELETE FROM \"\(table)\" WHERE parent_thread_id = ? OR child_thread_id = ?", [id, id])
                        }
                    }
                }
                try store.execute("COMMIT")
            } catch {
                try? store.execute("ROLLBACK")
                throw error
            }
        } catch {
            Log.write("tab-ask: couldn't remove a child's rows from \(database.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
