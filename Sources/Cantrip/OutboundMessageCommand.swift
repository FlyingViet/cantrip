import Foundation

/// Commands the built-in message rule finds by name that send nothing: an AppleScript that only reads from
/// an app, and a program that happens to be called Mail. Only a command that is fully understood is excused;
/// anything else keeps asking.
enum OutboundMessageCommand {
    /// The built-in rule, also as a copy saved in a policy file: what it excuses is decided here, so a saved
    /// copy needs no change.
    static func isBuiltInRule(_ rule: AgentPolicyRule) -> Bool {
        rule.id == "outbound-messages" && rule.effect == .ask
    }

    static func isScriptPattern(_ pattern: String) -> Bool { pattern.lowercased().hasPrefix("re:^osascript") }

    // MARK: osascript

    /// Whether every osascript in `command` only reads. Its runs are the ones the policy matches.
    static func scriptsOnlyRead(_ command: String, runs: [AgentPolicyMatcher.Run]) -> Bool {
        let scripts = runs.filter(isScript)
        guard !scripts.isEmpty, scripts.allSatisfy(onlyReads) else { return false }
        // One named in text, a variable or a substitution isn't one of those runs.
        let named = command.lowercased().components(separatedBy: "osascript").count - 1
        return named == scripts.filter { !$0.isHeredocBody }.count
    }

    /// Whether a substitution or `xargs` adds text to a command that can't be read here.
    static func isCompletedElsewhere(_ segment: ShellCommandText.Segment) -> Bool {
        ["$(", "`", "("].contains(segment.separator)
            || segment.text.range(of: #"\bxargs\b"#, options: .regularExpression) != nil
    }

    static func isScript(_ run: AgentPolicyMatcher.Run) -> Bool {
        AgentPolicyMatcher.innerCommand(run.words).first == "osascript"
    }

    static func onlyReads(_ run: AgentPolicyMatcher.Run) -> Bool {
        let words = AgentPolicyMatcher.innerCommand(run.words)
        guard words.first == "osascript" else { return false }
        if run.isHeredocBody {
            // The shell fills in an unquoted body first.
            return !run.isCompletedElsewhere && words.count == 3 && !words[2].contains { "$`\\".contains($0) } && AppleScriptReading.onlyReads(words[2])
        }
        let text = run.segment
        guard !run.isCompletedElsewhere, !text.contains("$"), !text.contains("`"), quotesClose(text) else { return false }
        let arguments = Array(words.dropFirst())
        if arguments.isEmpty || arguments == ["-"] {
            // The script is the heredoc, which is a run of its own.
            return readsOneHeredoc(text)
        }
        var lines: [String] = []
        var index = 0
        while index < arguments.count {
            guard arguments[index] == "-e", index + 1 < arguments.count else { return false }
            lines.append(arguments[index + 1])
            index += 2
        }
        return AppleScriptReading.onlyReads(lines.joined(separator: "\n"))
    }

    /// A script of several lines that sends, types or clicks, as one line for the rule's pattern (which reads
    /// a line at a time). Only those words count here: `return` alone was never enough across lines.
    static func actingScript(_ run: AgentPolicyMatcher.Run) -> String? {
        let words = AgentPolicyMatcher.innerCommand(run.words)
        guard words.first == "osascript", words.contains(where: { $0.contains(where: \.isNewline) }), !onlyReads(run) else { return nil }
        let line = words.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.range(of: #"\b(send|keystroke|click)\b"#, options: [.regularExpression, .caseInsensitive]) == nil ? nil : line
    }

    /// Whether a heredoc is all a command reads: with another `<` beside it, the shell may use that one instead.
    static func readsOneHeredoc(_ segment: String) -> Bool {
        ShellCommandText.heredocMarkers(in: segment).count == 1 && segment.filter { $0 == "<" }.count == 2
    }

    private static func quotesClose(_ text: String) -> Bool {
        var quote: Character?
        var escaped = false
        for character in text {
            if escaped { escaped = false; continue }
            if character == "\\", quote != "'" { escaped = true; continue }
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
            }
        }
        return quote == nil && !escaped
    }

    // MARK: Programs called Mail

    private static let senders = ["mail", "mailx", "sendmail", "msmtp"]

    /// A program named by its path that isn't the Unix mail sender: the Mail app's own program, or another
    /// file called Mail. A bare `Mail` is the sender: file names ignore case on a Mac.
    static func isOtherMailProgram(_ run: AgentPolicyMatcher.Run, context: AgentPolicyContext) -> Bool {
        let command = AgentPolicyMatcher.innerCommand(run.words)
        guard command.first == "mail", let word = run.words.suffix(command.count).first,
              word.contains("/"), (word as NSString).lastPathComponent == "Mail" else { return false }
        if let path = AgentPolicyMatcher.resolve(word, cwd: run.directory ?? "$UNKNOWN", context: context),
           FileManager.default.fileExists(atPath: path) {
            let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard let file = identity(real) else { return false }
            return !senders.contains((real as NSString).lastPathComponent)
                && !["/usr/bin/mail", "/usr/bin/mailx", "/usr/sbin/sendmail"].contains { identity($0) == file }
        }
        // Not there yet, or in a folder only the shell knows: an app's own program can still be told, and the
        // sender under that name sends nothing without a recipient.
        return command.count == 1 && !run.isCompletedElsewhere && word.hasSuffix(".app/Contents/MacOS/Mail")
    }

    private static func identity(_ path: String) -> [Int]? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let device = attributes[.systemNumber] as? Int, let file = attributes[.systemFileNumber] as? Int else { return nil }
        return [device, file]
    }
}

/// Reads an AppleScript to tell that it only looks: every word has to be one that reads, or a variable the
/// script set itself. A word that isn't known (`send`, `click`, `keystroke`, `do shell script`, `activate`,
/// an app's own command) means the script isn't understood.
enum AppleScriptReading {
    private enum Token: Equatable {
        case word(String), text, number, symbol(Character), end
    }

    private static let vocabulary: Set<String> = Set("""
        tell to end if then else repeat while until times from by exit try with timeout of in seconds second minutes minute
        hours days set return get count exists log delay not and or is are equal equals contains contain starts begins ends
        does greater less than as whose where its it every each first last some any middle front back before after through
        thru index item items number numbers text string integer real boolean list record class reference a an the true false
        missing value linefeed tab space quote quoted form character characters word words paragraph paragraphs length rest
        entire contents div mod current date application app process processes id name names version running frontmost visible
        enabled properties window windows title role subrole description position size focused selected
        sheet sheets group groups button buttons row rows table tables column columns static field fields area areas
        element elements ui scroll toolbar toolbars menu menus bar bars unix
        account accounts mailbox mailboxes inbox outbox drafts sent trash junk unread read status message messages subject
        sender address addresses recipient recipients received content flagged email user
        chat chats buddy buddies participant participants service services handle full
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Never a variable's name: inside an app it would be the command.
    private static let commands: Set<String> = Set("""
        send reply forward redirect bounce click press perform keystroke key keyboard type select pick make move copy
        duplicate delete remove add open close quit launch reopen activate run do load save print synchronize check extract
        import start stop invite join post publish share login logout
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// What may follow a variable, so that a word an app reads as a command never gets something to act on.
    private static let afterVariable: Set<String> = ["then", "is", "as", "and", "or", "contains", "equals", "equal", "starts",
                                                     "begins", "ends", "does", "div", "mod", "times"]

    static func onlyReads(_ script: String) -> Bool {
        guard let tokens = tokens(script) else { return false }
        guard let variables = variables(tokens) else { return false }
        for (index, token) in tokens.enumerated() {
            guard case .word(let word) = token else { continue }
            let next = index + 1 < tokens.count ? tokens[index + 1] : .end
            let previous = index > 0 ? tokens[index - 1] : .end
            if word == "on" || word == "error" {
                // Only `on error`, inside a try.
                guard word == "on" ? next == .word("error") : previous == .word("on") else { return false }
                continue
            }
            if vocabulary.contains(word) { continue }
            guard variables.contains(word) else { return false }
            switch previous {
            case .end, .word("then"), .word("else"), .word("not"): return false
            case .word("to") where statementTells(tokens, before: index): return false
            default: break
            }
            switch next {
            case .end: break
            case .symbol(let symbol) where ")},&=<>+-*/≠≤≥".contains(symbol): break
            case .word(let after) where afterVariable.contains(after): break
            // `set n to`, `set end of list to`, `repeat with w in`, `from first to last`, `on error reason number code`.
            case .word("to") where [.word("set"), .word("of"), .word("from")].contains(previous): break
            case .word("in") where previous == .word("with"), .word("from") where previous == .word("with"): break
            case .word("number") where previous == .word("error"): break
            default: return false
            }
        }
        return true
    }

    /// The names the script sets itself (`set n to …`, `repeat with w in …`, `on error reason number code`).
    /// nil when it sets anything else, such as a property of the app.
    private static func variables(_ tokens: [Token]) -> Set<String>? {
        var found: Set<String> = []
        func declare(_ index: Int) -> Bool {
            guard index < tokens.count, case .word(let name) = tokens[index],
                  !vocabulary.contains(name), !commands.contains(name), name != "on", name != "error" else { return false }
            found.insert(name)
            return true
        }
        func word(_ index: Int) -> String? {
            guard tokens.indices.contains(index), case .word(let word) = tokens[index] else { return nil }
            return word
        }
        for index in tokens.indices {
            switch word(index) {
            case "set":
                if word(index + 1) == "end", word(index + 2) == "of" {
                    guard let name = word(index + 3), found.contains(name), word(index + 4) == "to" else { return nil }
                } else {
                    guard declare(index + 1), word(index + 2) == "to" else { return nil }
                }
            case "repeat" where word(index + 1) == "with":
                guard declare(index + 2), ["in", "from"].contains(word(index + 3)) else { return nil }
            case "with" where word(index - 1) != "repeat":
                guard word(index + 1) == "timeout" else { return nil }
            case "error" where word(index + 1) != nil && word(index + 1) != "number":
                guard declare(index + 1) else { return nil }
                if word(index + 2) == "number" { guard declare(index + 3) else { return nil } }
            case "error" where word(index + 1) == "number":
                guard declare(index + 2) else { return nil }
            default: break
            }
        }
        return found
    }

    /// Whether the `to` right before `index` belongs to a `tell`, so what follows is a command.
    private static func statementTells(_ tokens: [Token], before index: Int) -> Bool {
        let statement = tokens[..<index].reversed().prefix { $0 != .end }
        // The nearest of `set` and `tell` owns the `to`.
        return statement.first { $0 == .word("set") || $0 == .word("tell") } == .word("tell")
    }

    /// nil when the text holds something that isn't plain AppleScript: raw codes, `|names|`, a string that never ends.
    private static func tokens(_ script: String) -> [Token]? {
        // Line breaks only some readers take for one, and `(* *)`, whose quotes don't start a string.
        guard !script.unicodeScalars.contains(where: { "\u{0B}\u{0C}\u{85}\u{2028}\u{2029}".unicodeScalars.contains($0) }),
              !script.contains("(*") else { return nil }
        let characters = Array(script)
        var tokens: [Token] = []
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next: Character? = index + 1 < characters.count ? characters[index + 1] : nil
            if character.isNewline {
                tokens.append(.end)
                index += 1
            } else if character == " " || character == "\t" {
                index += 1
            } else if character == "¬" {
                // The statement goes on in the next line.
                index += 1
                while index < characters.count, characters[index] == " " || characters[index] == "\t" { index += 1 }
                guard index < characters.count, characters[index].isNewline else { return nil }
                index += 1
            } else if character == "-", next == "-" {
                while index < characters.count, !characters[index].isNewline { index += 1 }
            } else if character == "\"" {
                index += 1
                while index < characters.count, characters[index] != "\"" { index += characters[index] == "\\" ? 2 : 1 }
                guard index < characters.count else { return nil }
                index += 1
                tokens.append(.text)
            } else if character == "'", next == "s" || next == "S", index + 2 >= characters.count || !characters[index + 2].isLetter {
                // `window's name`: joins two values, like an operator.
                tokens.append(.symbol("&"))
                index += 2
            } else if character.isASCII, character.isNumber {
                while index < characters.count, characters[index].isASCII, characters[index].isNumber || characters[index] == "." { index += 1 }
                if index < characters.count, characters[index].isLetter || characters[index] == "_" { return nil }
                tokens.append(.number)
            } else if character.isASCII, character.isLetter || character == "_" {
                var word = ""
                while index < characters.count, characters[index].isLetter || characters[index].isNumber || characters[index] == "_" {
                    guard characters[index].isASCII else { return nil }
                    word.append(characters[index])
                    index += 1
                }
                tokens.append(.word(word.lowercased()))
            } else if "(){},&=<>+-*/≠≤≥:".contains(character) {
                tokens.append(.symbol(character))
                index += 1
            } else {
                return nil
            }
        }
        return tokens
    }
}
