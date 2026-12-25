import Foundation

/// Tells whether a shell command that mentions a payment word can spend money, for the
/// "approval before spending" guardrail.
///
/// The guardrail's expression (`pattern`) finds the words anywhere in a command, so it also finds
/// `echo "in live checkout"` and `git checkout main`. `isHarmless` lets such a command run only
/// when it reads the whole line and every mention is text, a search pattern, a file name or a git
/// argument of a command known to do nothing with it, and nothing that could run the text gets it.
/// Everything else keeps asking: unknown programs, scripts, web requests and syntax it can't read.
enum SpendingShellCommand {
    static let pattern = #"(?i)\b(pay|purchase|checkout|transfer|stripe|venmo|paypal)\b"#

    static func isHarmless(_ command: String) -> Bool {
        guard let commands = parse(command, depth: 0) else { return false }
        return judge(commands, onlyText: commands.allSatisfy(isTextThroughout))
    }

    static func mentions(_ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    // MARK: Judging

    /// `onlyText`: nothing in the whole line runs a program outside the list below. Text kept in a
    /// variable or a file is harmless only then, because another program could pick it up.
    private static func judge(_ commands: [Command], onlyText: Bool) -> Bool {
        let anyMention = commands.contains(where: \.mentions)
        for (index, command) in commands.enumerated() {
            // `{ …; } | sh` and `done > file` pass on what the whole block printed.
            if anyMention, command.closesBlock, command.pipes || !command.outputs.isEmpty { return false }
            guard command.mentions else { continue }
            guard command.nested.allSatisfy({ judge($0, onlyText: onlyText) }) else { return false }
            if let group = command.group {
                guard judge(group, onlyText: onlyText) else { return false }
            } else if command.words.isEmpty || command.isLoopHeader {
                guard onlyText else { return false }
            } else {
                guard !command.assignments.contains(where: { mentions($0.text) }), isText(command) else { return false }
                if let script = command.script, !judge(script, onlyText: onlyText) { return false }
            }
            guard keepsText(command, onlyText: onlyText) else { return false }
            var reader = index
            while commands[reader].pipes {
                reader += 1
                guard reader < commands.count, !commands[reader].hasKeyword, commands[reader].group == nil,
                      commands[reader].script == nil, isText(commands[reader]),
                      keepsText(commands[reader], onlyText: onlyText) else { return false }
            }
        }
        return true
    }

    /// Whether text the command writes to a file stays text: a note or a log, with nothing else in
    /// the line that could run it.
    private static func keepsText(_ command: Command, onlyText: Bool) -> Bool {
        var targets = command.outputs.filter { $0.text != "/dev/null" }
        let (name, arguments) = program(command.words) ?? ("", [])
        if name == "tee" { targets += arguments.filter { !$0.text.hasPrefix("-") } }
        if ["cp", "mv"].contains(name), !onlyText { return false }
        guard !targets.isEmpty else { return true }
        return onlyText && targets.allSatisfy {
            !$0.expands && ["md", "txt", "log", "csv", "tsv", "json"].contains(($0.text as NSString).pathExtension.lowercased())
        }
    }

    private static func isTextThroughout(_ command: Command) -> Bool {
        guard command.nested.allSatisfy({ $0.allSatisfy(isTextThroughout) }) else { return false }
        if let group = command.group { return group.allSatisfy(isTextThroughout) }
        if command.words.isEmpty || command.isLoopHeader { return true }
        return isText(command) && (command.script ?? []).allSatisfy(isTextThroughout)
    }

    /// Programs that print, search or list what they are given, or only name files.
    private static let textPrograms: Set<String> = [
        "echo", "printf", "cat", "head", "tail", "wc", "nl", "tac", "rev", "cut", "tr", "uniq", "comm", "cmp", "diff",
        "column", "fold", "paste", "jq", "grep", "egrep", "fgrep", "zgrep", "rg", "ls", "stat", "file", "du", "df",
        "readlink", "realpath", "basename", "dirname", "md5", "shasum", "pwd", "date", "sleep", "true", "false", ":",
        "test", "[", "[[", "which", "type", "pgrep", "exit",
    ]
    private static let folderPrograms: Set<String> = ["cd", "pushd", "popd", "mkdir", "touch", "rm", "rmdir", "cp", "mv", "tee"]

    private static func isText(_ command: Command) -> Bool {
        // `GIT_SSH_COMMAND='…' git fetch` runs what the variable says.
        guard command.assignments.allSatisfy({
            !$0.expands && $0.text.range(of: #"^\w+=[\w.:-]*$"#, options: .regularExpression) != nil
        }) else { return false }
        if command.script != nil { return true }
        guard let (name, arguments) = program(command.words) else { return false }
        let texts = arguments.map(\.text)
        switch name {
        case "rg":
            return !texts.contains { $0.hasPrefix("--pre") || $0.hasPrefix("--hostname-bin") }
        case _ where textPrograms.contains(name) || folderPrograms.contains(name):
            return true
        case "sort":
            return !texts.contains { $0.hasPrefix("--co") || $0.hasPrefix("-o") || $0.hasPrefix("--o") }
        case "find":
            return !texts.contains { ["-exec", "-execdir", "-ok", "-okdir", "-delete"].contains($0) || $0.hasPrefix("-fprint") || $0 == "-fls" }
        case "sed":
            return isPrintingSed(arguments)
        case "awk":
            return !texts.contains { $0.hasPrefix("-f") || $0.range(of: #"system|getline|[|>@]"#, options: .regularExpression) != nil }
        case "sqlite3":
            return isReadingSQLite(texts)
        case "git":
            return isPlainGit(arguments)
        case "xargs":
            return isTextXargs(arguments)
        default:
            return false
        }
    }

    /// The program a command runs, past `env`, `time` and the like. Only a bare name or a system
    /// folder counts: `./echo` can be anything.
    private static func program(_ words: [Word]) -> (name: String, arguments: [Word])? {
        var rest = words[...]
        while let first = rest.first {
            guard !first.expands else { return nil }
            rest = rest.dropFirst()
            let folder = (first.text as NSString).deletingLastPathComponent
            guard ["", "/bin", "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"].contains(folder) else { return nil }
            let name = (first.text as NSString).lastPathComponent
            switch name {
            case "command", "time", "nohup", "env", "builtin":
                while name == "env", let next = rest.first, !next.expands,
                      next.text.range(of: #"^\w+=[\w.:-]*$"#, options: .regularExpression) != nil, !mentions(next.text) {
                    rest = rest.dropFirst()
                }
                if name == "command", let flag = rest.first?.text, ["-v", "-V"].contains(flag) { return ("which", Array(rest.dropFirst())) }
                guard rest.first?.text.hasPrefix("-") == false else { return nil }
            case "timeout", "gtimeout":
                guard rest.first?.text.range(of: #"^[0-9.]+[smhd]?$"#, options: .regularExpression) != nil else { return nil }
                rest = rest.dropFirst()
            default:
                return (name, Array(rest))
            }
        }
        return nil
    }

    /// `sed -n '/word/p'`, `sed 's/a/b/g'`: scripts that only pick or replace text on its way out.
    private static func isPrintingSed(_ arguments: [Word]) -> Bool {
        var scripts: [Word] = []
        var others: [Word] = []
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            index += 1
            if ["-n", "-E", "-r", "-nE", "-En"].contains(word.text) { continue }
            if word.text == "-e", index < arguments.count { scripts.append(arguments[index]); index += 1; continue }
            if word.text.hasPrefix("-") { return false }
            others.append(word)
        }
        if scripts.isEmpty { scripts = Array(others.prefix(1)) }
        let address = #"(?:[0-9]+|\$|/[^/\n]*/)"#
        let printing = "^(?:\(address)(?:,\(address))?[pdq]|s([/|#,])(?:(?!\\1)[^\\n])*\\1(?:(?!\\1)[^\\n])*\\1[gpI0-9]*)$"
        return !scripts.isEmpty && scripts.allSatisfy {
            !$0.expands && $0.text.range(of: printing, options: .regularExpression) != nil
        }
    }

    /// Queries only: no writes, no `.shell`, no extension or file functions.
    private static func isReadingSQLite(_ arguments: [String]) -> Bool {
        let risky = #"(?i)\b(insert|update|delete|replace|drop|alter|create|attach|load_extension|writefile|edit)\b|^-init"#
        let command = #"(?im)^\s*\.(?!(mode|headers?|tables|schema|separator|width|timeout|nullvalue)\b)"#
        return !arguments.contains {
            // A database file such as ./data.db also starts with a dot.
            $0.range(of: risky, options: .regularExpression) != nil
                || (!$0.hasPrefix("./") && !$0.hasPrefix("../") && $0.range(of: command, options: .regularExpression) != nil)
        }
    }

    private static let gitCommands: Set<String> = [
        "add", "blame", "branch", "cat-file", "checkout", "cherry-pick", "clone", "commit", "describe", "diff", "fetch",
        "for-each-ref", "grep", "log", "ls-files", "ls-remote", "ls-tree", "merge", "merge-base", "mv", "name-rev",
        "pull", "push", "rebase", "reflog", "reset", "restore", "rev-list", "rev-parse", "rm", "shortlog", "show",
        "show-ref", "stash", "status", "switch", "symbolic-ref", "tag", "worktree",
    ]

    /// A built-in git command without an option that makes git run another program. An unknown one
    /// may be an alias or a `git-…` program.
    private static func isPlainGit(_ arguments: [Word]) -> Bool {
        var rest = arguments[...]
        while let flag = rest.first?.text, flag.hasPrefix("-") {
            rest = rest.dropFirst()
            switch flag {
            case "--no-pager", "-P", "--no-optional-locks": continue
            case "-C": rest = rest.dropFirst()
            case "-c":
                guard let setting = rest.first, !setting.expands,
                      setting.text.range(of: #"^(user\.(name|email)|color\.\w+|core\.quotepath|advice\.\w+)="#,
                                         options: .regularExpression) != nil else { return false }
                rest = rest.dropFirst()
            default: return false
            }
        }
        guard let name = rest.first, !name.expands, gitCommands.contains(name.text) else { return false }
        let runsPrograms = ["--exec", "--upload-pack", "--receive-pack", "--open-files-in-pager", "--config", "-O", "ext::"]
        return !rest.dropFirst().contains { word in
            runsPrograms.contains { word.text.hasPrefix($0) }
                || (name.text == "rebase" && word.text.hasPrefix("-x"))
                || (["clone", "ls-remote"].contains(name.text) && (word.text.hasPrefix("-u") || word.text.hasPrefix("-c")))
        }
    }

    /// `xargs grep word`: the arguments it adds are file names for a command that only reads them.
    private static func isTextXargs(_ arguments: [Word]) -> Bool {
        var rest = arguments[...]
        while let flag = rest.first?.text, flag.hasPrefix("-") {
            rest = rest.dropFirst()
            switch flag {
            case "-0", "-r": continue
            case "-n", "-P", "-I", "-L": rest = rest.dropFirst()
            default: return false
            }
        }
        guard let (name, _) = program(Array(rest)) else { return false }
        return textPrograms.contains(name) && name != "rg"
    }

    // MARK: Reading

    private struct Word {
        var text = ""
        /// Holds a variable or a substitution, so its value isn't known here.
        var expands = false
        var quoted = false
    }

    /// One simple command or one `( … )` group.
    private struct Command {
        var assignments: [Word] = []
        var words: [Word] = []
        /// Files its output goes to.
        var outputs: [Word] = []
        /// The commands in its `$(…)`, backticks and `<(…)`.
        var nested: [[Command]] = []
        var group: [Command]?
        /// What `bash -c '…'` runs.
        var script: [Command]?
        var hasKeyword = false
        var closesBlock = false
        var isLoopHeader = false
        var pipes = false
        var mentions = false
    }

    private static let openers: Set<String> = ["if", "then", "else", "elif", "do", "while", "until", "!", "{"]
    private static let closers: Set<String> = ["fi", "done", "}"]

    /// The commands of a shell line, or nil when it holds syntax this reader doesn't know.
    private static func parse(_ text: String, depth: Int) -> [Command]? {
        // Escaped blanks before `#` and typed heredoc markers would mislead the heredoc reader.
        guard depth < 5, !text.contains("HEREDOC#"), !text.contains("\r"),
              text.range(of: #"\\\s#"#, options: .regularExpression) == nil else { return nil }
        let split = ShellCommandText.splitHeredocs(text)
        var reader = Reader(characters: Array(split.code), heredocs: split.heredocs, depth: depth)
        return reader.commands()
    }

    private struct Reader {
        let characters: [Character]
        let heredocs: [String]
        let depth: Int
        var index = 0
        var current = Command()
        var start = 0
        var bodies: [String] = []
        var list: [Command] = []

        init(characters: [Character], heredocs: [String], depth: Int) {
            self.characters = characters
            self.heredocs = heredocs
            self.depth = depth
        }

        func peek(_ offset: Int = 0) -> Character? {
            index + offset < characters.count ? characters[index + offset] : nil
        }

        mutating func commands() -> [Command]? {
            while let character = peek() {
                switch character {
                case " ", "\t":
                    index += 1
                case "\n", ";":
                    guard finish(pipes: false) else { return nil }
                    index += 1
                case "&" where peek(1) == ">":
                    index += 1
                    guard redirect() else { return nil }
                case "&":
                    guard finish(pipes: false) else { return nil }
                    index += peek(1) == "&" ? 2 : 1
                case "|":
                    let isOr = peek(1) == "|"
                    guard finish(pipes: !isOr) else { return nil }
                    index += isOr || peek(1) == "&" ? 2 : 1
                case "(":
                    // A group; `name()` and `list=(…)` aren't read.
                    guard current.group == nil, current.words.isEmpty, current.assignments.isEmpty, peek(1) != "(",
                          let inner = enclosed(), let group = SpendingShellCommand.parse(inner, depth: depth + 1) else { return nil }
                    current.group = group
                case ")":
                    return nil
                case "<", ">":
                    if peek(1) == "(" {
                        guard character == "<", let word = word() else { return nil }
                        current.words.append(word)
                    } else {
                        guard redirect() else { return nil }
                    }
                default:
                    guard let word = word() else { return nil }
                    if let next = peek(), next == "<" || next == ">", !word.quoted, !word.text.isEmpty,
                       word.text.allSatisfy(\.isNumber) { continue }
                    guard add(word) else { return nil }
                }
            }
            return finish(pipes: false) ? list : nil
        }

        private mutating func add(_ word: Word) -> Bool {
            guard current.group == nil else { return false }
            if current.words.isEmpty, !word.quoted {
                if SpendingShellCommand.openers.contains(word.text), current.assignments.isEmpty {
                    current.hasKeyword = true
                    return true
                }
                if SpendingShellCommand.closers.contains(word.text) {
                    current.closesBlock = true
                    return true
                }
                if word.text == "for" { current.isLoopHeader = true }
            }
            if current.words.isEmpty, word.text.range(of: #"^[A-Za-z_]\w*\+?="#, options: .regularExpression) != nil {
                current.assignments.append(word)
                return true
            }
            current.words.append(word)
            return true
        }

        private mutating func finish(pipes: Bool) -> Bool {
            defer { current = Command(); bodies = []; start = index }
            let raw = String(characters[min(start, index)..<index])
            guard !raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n;&|")).isEmpty else { return true }
            current.pipes = pipes
            current.mentions = ([raw, current.words.map(\.text).joined(separator: " ")] + bodies)
                .contains(where: SpendingShellCommand.mentions)
            // A heredoc may run what is in its own `$(…)`.
            if bodies.contains(where: { SpendingShellCommand.mentions($0) && ($0.contains("$(") || $0.contains("`")) }) { return false }
            let names = current.words.map(\.text)
            if names.count == 3, bodies.isEmpty,
               ["bash", "sh", "zsh", "dash", "ksh"].contains(where: { [$0, "/bin/\($0)", "/usr/bin/\($0)"].contains(names[0]) }),
               names[1].range(of: "^-[eulx]*c$", options: .regularExpression) != nil,
               !current.words[2].expands {
                guard let script = SpendingShellCommand.parse(names[2], depth: depth + 1) else { return !current.mentions && append() }
                current.script = script
            }
            return append()
        }

        private mutating func append() -> Bool {
            list.append(current)
            return true
        }

        private mutating func redirect() -> Bool {
            let isOutput = peek() == ">"
            var marks = 0
            while let character = peek(), character == "<" || character == ">" { index += 1; marks += 1 }
            if isOutput, peek() == "|" { index += 1 }
            let duplicates = peek() == "&"
            if duplicates { index += 1 }
            while peek() == " " || peek() == "\t" { index += 1 }
            if !isOutput, marks == 1, peek() == "(" { return false }
            guard let target = word(), !target.text.isEmpty else { return false }
            if !isOutput, marks == 2 {
                guard let number = Int(target.text.dropFirst("HEREDOC#".count)), heredocs.indices.contains(number) else { return false }
                bodies.append(heredocs[number])
            } else if isOutput, !(duplicates && target.text.allSatisfy { $0.isNumber || $0 == "-" }) {
                current.outputs.append(target)
            }
            return true
        }

        /// One word, with its quotes taken off and its substitutions read.
        private mutating func word() -> Word? {
            var word = Word()
            var inDouble = false
            while let character = peek() {
                if character == "\\" {
                    guard let next = peek(1) else { return nil }
                    index += 2
                    if next == "\n" { continue }
                    if inDouble, !"\\\"$`".contains(next) { word.text.append(character) }
                    word.text.append(next)
                    word.quoted = true
                } else if character == "$" || character == "`" {
                    guard expansion(into: &word, inDouble: inDouble) else { return nil }
                } else if character == "\"" {
                    inDouble.toggle()
                    word.quoted = true
                    index += 1
                } else if inDouble {
                    word.text.append(character)
                    index += 1
                } else if character == "'" {
                    index += 1
                    guard let end = characters[index...].firstIndex(of: "'") else { return nil }
                    word.text += String(characters[index..<end])
                    word.quoted = true
                    index = end + 1
                } else if character == "<", peek(1) == "(", word.text.isEmpty {
                    index += 1
                    guard substitute(enclosed()) else { return nil }
                    word.expands = true
                } else if " \t\n;&|<>()".contains(character) {
                    break
                } else {
                    word.text.append(character)
                    index += 1
                }
            }
            return inDouble ? nil : word
        }

        private mutating func expansion(into word: inout Word, inDouble: Bool) -> Bool {
            if peek() == "`" {
                index += 1
                guard let end = characters[index...].firstIndex(of: "`") else { return false }
                let inner = String(characters[index..<end])
                guard !inner.contains("\\") else { return false }
                index = end + 1
                word.expands = true
                return substitute(inner)
            }
            switch peek(1) {
            case "(":
                guard peek(2) != "(" else { return false }
                index += 1
                word.expands = true
                return substitute(enclosed())
            case "{":
                guard let end = characters[index...].firstIndex(of: "}") else { return false }
                let inner = characters[index...end]
                guard !inner.dropFirst().contains(where: { "$`'\"\\".contains($0) }) else { return false }
                word.text += String(inner)
                word.expands = true
                index = end + 1
            case "'" where !inDouble, "\"" where !inDouble:
                return false
            default:
                // A lone `$` (a regular expression's end) is plain text.
                if let next = peek(1), next.isLetter || next.isNumber || "_@*#?$!-".contains(next) { word.expands = true }
                word.text.append("$")
                index += 1
            }
            return true
        }

        private mutating func substitute(_ inner: String?) -> Bool {
            guard let inner, let commands = SpendingShellCommand.parse(inner, depth: depth + 1) else { return false }
            current.nested.append(commands)
            return true
        }

        /// The text between the `(` here and its `)`.
        private mutating func enclosed() -> String? {
            let first = index + 1
            var level = 0
            // Whether each open `(` started inside double quotes.
            var quotes: [Bool] = []
            var inDouble = false
            while let character = peek() {
                if character == "\\" { index += 2; continue }
                if character == "'", !inDouble {
                    guard let end = characters[(index + 1)...].firstIndex(of: "'") else { return nil }
                    index = end + 1
                    continue
                }
                if character == "`" || (character == "<" && peek(1) == "<") { return nil }
                if character == "\"" { inDouble.toggle() }
                if character == "(", !inDouble || (index > 0 && characters[index - 1] == "$") {
                    quotes.append(inDouble)
                    inDouble = false
                    level += 1
                } else if character == ")", !inDouble {
                    level -= 1
                    inDouble = quotes.popLast() ?? false
                    if level == 0 {
                        index += 1
                        return String(characters[first..<(index - 1)])
                    }
                }
                index += 1
            }
            return nil
        }
    }
}
