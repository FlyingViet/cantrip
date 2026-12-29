import Foundation

/// What a shell command line deletes, also when the paths reach `rm` through `xargs`, a loop, a variable,
/// `find`, a trap or a script file. A target it can't work out has no path, and the rule counts it as
/// outside every folder. It follows values, not control flow: a variable stands for everything the line
/// gave it before that point.
struct AgentPolicyDeletes {
    struct Target: Equatable {
        /// nil: Cantrip can't tell what is deleted.
        var path: String?
        /// The words as written, for the message.
        var text: String
        var directory: String?
    }

    static func targets(in command: String, cwd: String?, context: AgentPolicyContext) -> [Target] {
        // On its own it asks with the whole list on a card (`AgentPolicyGate`).
        if ApprovedDeletion.command(in: command) != nil { return [] }
        var reader = Self(context: context)
        reader.madeExecutable = command.contains("chmod")
        var values: Values = [:]
        reader.read(command, cwd: cwd, values: &values, depth: 0)
        return reader.found
    }

    /// A variable's possible values, not yet expanded; nil is a value nobody can know.
    private typealias Values = [String: [String?]]

    private let context: AgentPolicyContext
    private var found: [Target] = []
    /// Script files this same line writes with a heredoc, before it runs them.
    private var written: [String: String] = [:]
    /// `$(…)` commands that only compute a value, by the placeholder that took their place.
    private var substitutions: [String: String] = [:]
    private static let deleters: Set<String> = ["rm", "unlink", "rmdir", "srm", "trash"]
    private static let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh"]
    private static let filters: Set<String> = ["sort", "head", "tail", "grep", "egrep", "uniq", "tac"]
    private static let mostValues = 64
    /// Files this line writes in a way that can't be followed, such as `printf … > c.sh`.
    private var overwritten: Set<String> = []
    private var pushed: [String?] = []
    /// The line has a `chmod`: a file it wrote can be a script it runs by its path.
    private var madeExecutable = false
    /// Stands for a name that can't change the folder a path is in.
    private static let name = "_"

    private init(context: AgentPolicyContext) { self.context = context }

    // MARK: Reading a line

    private mutating func read(_ command: String, cwd: String?, values: inout Values, depth: Int) {
        guard depth < 6 else { return found.append(Target(path: nil, text: String(command.prefix(80)), directory: cwd)) }
        let text = ShellCommandText.splitHeredocs(Self.decodingEscapes(command))
        // In a function `$1` is what its caller gives, and `set --` and `shift` change it.
        if text.code.range(of: #"\w\s*\(\s*\)|\bfunction\b|\bset\s+--|\bshift\b"#, options: .regularExpression) != nil {
            for name in (1...9).map(String.init) + ["@", "*"] { values[name] = [nil] }
        }
        let segments = ShellCommandText.scopedSegments(of: takingOutSubstitutions(text.code))
        var folders: [String?] = [cwd]
        for (index, segment) in segments.enumerated() {
            while folders.count > segment.depth + 1 { folders.removeLast() }
            while folders.count < segment.depth + 1 { folders.append(folders.last ?? nil) }
            let here = folders[segment.depth]
            var words = ShellCommandText.plainWords(segment.text)
            // `rm "$(cat list)"`: the last word goes on in a substitution nobody can read.
            if ["$(", "`"].contains(segment.separator) {
                let ends = segment.text.last.map { "\"'= ".contains($0) } ?? true
                let bare = segment.text.last == "=" || segment.text.hasSuffix("=\"")
                if let last = words.last, !last.isEmpty, bare || !ends {
                    words[words.count - 1] = last + "${?}"
                } else {
                    if words.last == "" { words.removeLast() }
                    words.append("${?}")
                }
            }
            let input = segments[..<index].last?.separator == "|" ? source(segments, before: index, cwd: here, values: values) : nil
            words = settingVariables(words, input: input, cwd: here, values: &values)
            if segment.separator == "(", let last = ShellCommandText.plainWords(segment.text).last, let (name, value) = Self.assignment(last), value.isEmpty {
                values[name, default: []] += list(segments, after: index, cwd: here, values: values)
            }
            if ShellCommandText.heredocMarkers(in: segment.text).isEmpty {
                noteWrites(segments, at: index, cwd: here, values: values)
            }
            guard let first = words.first else { continue }
            if ["cd", "pushd", "popd"].contains(first), !["|", "&"].contains(segment.separator) {
                if first == "pushd" { pushed.append(here) }
                if first == "popd" { folders[segment.depth] = pushed.popLast() ?? nil; continue }
                if words.dropFirst().contains(where: { $0 == "-" || $0.hasPrefix("+") }) || (first == "pushd" && words.count == 1) {
                    folders[segment.depth] = nil  // back to a folder from before
                    continue
                }
                let target = words.dropFirst().first { !$0.hasPrefix("-") } ?? "~"
                let places = expand(target, cwd: here, values: values).map { $0.flatMap { resolve($0, cwd: here) } }
                folders[segment.depth] = places.count == 1 ? places[0] : nil
                continue
            }
            let bodies = ShellCommandText.heredocMarkers(in: segment.text).compactMap { $0 < text.heredocs.count ? text.heredocs[$0] : nil }
            if let body = bodies.first, ["cat", "tee"].contains(first) {
                let files = ShellCommandText.redirectTargets(segment.text) + (first == "tee" ? words.dropFirst().filter { !$0.hasPrefix("-") } : [])
                for file in files {
                    if let path = resolve(file.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")), cwd: here) { written[path] = body }
                }
            }
            let stdin: Input
            if let body = bodies.first {
                stdin = .text(body)
            } else if index > 0, segments[index - 1].separator == "|" {
                stdin = typed(segments, before: index, cwd: here, values: values).map { .text($0) } ?? .unknown
            } else if let file = standardInputFile(segment.text) {
                stdin = resolve(file, cwd: here).flatMap { shellText($0) }.map { .text($0) } ?? .unknown
            } else {
                stdin = .none
            }
            judge(words, input: input, stdin: stdin, cwd: here, values: &values, depth: depth)
        }
    }

    /// What a shell without a file reads its commands from.
    private enum Input { case none, unknown, text(String) }

    /// What one simple command deletes.
    private mutating func judge(_ given: [String], input: [String?]?, stdin: Input, cwd: String?, values: inout Values, depth: Int) {
        let inner = AgentPolicyMatcher.innerCommand(given)
        guard let name = inner.first else { return }
        let words = Array(given.suffix(inner.count)), args = Array(words.dropFirst())
        if words[0].contains("$") {  // `$RM -rf x`: whatever the variable can be
            for program in expand(words[0], cwd: cwd, values: values) {
                if let program, !program.contains("$") {
                    if !program.isEmpty { judge([program] + args, input: input, stdin: stdin, cwd: cwd, values: &values, depth: depth) }
                } else if args.contains(where: { $0 == "-delete" || $0.range(of: #"^-(?=.*[rR])(?=.*f)[a-zA-Z]{2,4}$"#, options: .regularExpression) != nil }) {
                    found.append(Target(path: nil, text: words.joined(separator: " "), directory: cwd))
                }
            }
            return
        }
        switch name {
        case _ where Self.deleters.contains(name):
            for word in operands(args) { delete(word, cwd: cwd, values: values) }
        case "rsync":
            if args.contains(where: { $0.hasPrefix("--delete") }), let destination = operands(args).last,
               destination.range(of: #"^[^/]+:"#, options: .regularExpression) == nil { // host:folder is on another computer
                delete(destination + "/_", cwd: cwd, values: values)
            }
        case "xargs", "parallel", "gxargs":
            let (command, mark, readsFile) = Self.xargs(args)
            guard !command.isEmpty else { return }
            var inside = values
            inside["XARGS"] = readsFile ? [nil] : input ?? [nil]
            judge(mark.map { mark in command.map { $0.replacingOccurrences(of: mark, with: "${XARGS}") } } ?? command + ["${XARGS}"],
                  input: nil, stdin: .none, cwd: cwd, values: &inside, depth: depth + 1)
        case "find", "gfind":
            let roots = Self.roots(args)
            if args.contains("-delete") { roots.forEach { delete($0 + "/_", cwd: cwd, values: values) } }
            var inside = values
            inside["FOUND"] = roots.map { $0 + "/_" }
            var rest = args[...]
            while let start = rest.firstIndex(where: { ["-exec", "-execdir", "-ok", "-okdir"].contains($0) }) {
                let command = rest[(start + 1)...].prefix { $0 != ";" && $0 != "+" }
                judge(command.map { $0.replacingOccurrences(of: "{}", with: "${FOUND}") }, input: nil, stdin: .none, cwd: cwd,
                      values: &inside, depth: depth + 1)
                rest = rest[command.endIndex...]
            }
        case "cantrip" where ApprovedDeletion.isCantrip(words[0]) && args.first == "delete" && !(args.count == 3 && args[1] == "--list"):
            // Inside a script, a loop or a longer line there is no card to show.
            found.append(Target(path: nil, text: words.joined(separator: " "), directory: cwd))
        case "eval":
            read(args.joined(separator: " "), cwd: cwd, values: &values, depth: depth + 1)
        case "trap":
            if args.count > 1, let action = args.first(where: { !$0.hasPrefix("-") }) { read(action, cwd: cwd, values: &values, depth: depth + 1) }
        case "source", ".":
            if let file = args.first { run(file, byShell: true, arguments: Array(args.dropFirst()), cwd: cwd, values: &values, depth: depth) }
        case _ where Self.shells.contains(name):
            var inside = values
            var rest = args[...]
            var takesText = false, readsInput = false
            while let flag = rest.first, flag.count > 1, flag.hasPrefix("-") || flag.hasPrefix("+") {
                rest.removeFirst()
                if flag == "--" { break }
                if flag.hasPrefix("-"), !flag.hasPrefix("--"), flag.contains("n") { return }  // only checks the syntax
                if !flag.hasPrefix("--"), flag.contains("c") { takesText = true }
                if !flag.hasPrefix("--"), flag.contains("s") { readsInput = true }
                if !flag.hasPrefix("--"), flag.hasSuffix("o") { rest = rest.dropFirst() }
            }
            if takesText, let code = rest.first {
                setArguments(Array(rest.dropFirst(2)), zero: rest.dropFirst().first, in: &inside)
                read(code, cwd: cwd, values: &inside, depth: depth + 1)
            } else if let file = rest.first, !readsInput {
                run(file, byShell: true, arguments: Array(rest.dropFirst()), cwd: cwd, values: &inside, depth: depth)
            } else if case .text(let code) = stdin {
                setArguments(Array(rest), zero: name, in: &inside)
                read(code, cwd: cwd, values: &inside, depth: depth + 1)
            } else if case .unknown = stdin {
                found.append(Target(path: nil, text: words.joined(separator: " "), directory: cwd))
            }
        default:
            // A script run by its path. A name without a folder is a program from PATH.
            guard let file = words.first, file.contains("/") else { return }
            var inside = values
            run(file, byShell: false, arguments: args, cwd: cwd, values: &inside, depth: depth)
        }
    }

    private mutating func delete(_ word: String, cwd: String?, values: Values) {
        let choices = Self.braces(word)
        if choices.count > 1 { return choices.forEach { delete($0, cwd: cwd, values: values) } }
        for value in expand(word, cwd: cwd, values: values) where value != "" {  // `rm ""` deletes nothing
            let target = Target(path: value.flatMap { resolve($0, cwd: cwd) }, text: word, directory: cwd)
            if !found.contains(target) { found.append(target) }
        }
    }

    /// `byShell`: `sh FILE` or `. FILE`, which reads the file as shell text whatever it is.
    private mutating func run(_ file: String, byShell: Bool, arguments: [String], cwd: String?, values: inout Values, depth: Int) {
        for value in expand(file, cwd: cwd, values: values) {
            guard let path = value.flatMap({ resolve($0, cwd: cwd) }) else { continue }
            switch script(path) {
            case .text(let text):
                setArguments(arguments, zero: path, in: &values)
                read(text, cwd: cwd, values: &values, depth: depth + 1)
            case .missing: break  // it runs nothing
            case .other where !byShell: break  // a program or another language
            case .tooLarge where !byShell && overwritten.contains(path) && !madeExecutable: break  // a file it reads
            default: found.append(Target(path: nil, text: file, directory: cwd))
            }
        }
    }

    /// Remembers what a redirection puts in a file, in case the line then runs it: `sed … a.sh > b.sh`.
    private mutating func noteWrites(_ segments: [ShellCommandText.Segment], at index: Int, cwd: String?, values: Values) {
        let files = ShellCommandText.redirectTargets(segments[index].text)
            .compactMap { resolve($0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")), cwd: cwd) }.filter { !$0.hasPrefix("/dev/") }
        guard !files.isEmpty else { return }
        let text = filtered(segments, at: index, cwd: cwd, values: values)
        for file in files {
            written[file] = text
            if text == nil { overwritten.insert(file) } else { overwritten.remove(file) }
        }
    }

    private static let deleting = #"\b(rm|unlink|rmdir|srm|trash|delete|rsync|eval|cantrip)\b|\\x|base64"#
    private static let elsewhere = #"~|\$[A-Za-z{]|\.\.|/Users|/Volumes"#

    /// What `echo`, `cat` or a filter writes. An edit that brings in a delete, or a folder into a text that
    /// deletes, leaves it unknown.
    private mutating func filtered(_ segments: [ShellCommandText.Segment], at index: Int, cwd: String?, values: Values) -> String? {
        let piped = index > 0 && segments[index - 1].separator == "|"
        let words = ShellCommandText.commandWords(segments[index].text)
        guard let name = words.first else { return nil }
        if !piped, let text = output(words, cwd: cwd, values: values) { return text }
        guard name == "sed" || name == "tr" || Self.filters.contains(name), !words.contains("-f") else { return nil }
        var text = "", edit = ""
        if piped {
            guard let given = filtered(segments, at: index - 1, cwd: cwd, values: values) else { return nil }
            text = given
        }
        for word in words.dropFirst() {
            let path = word.hasPrefix("-") ? nil : expand(word, cwd: cwd, values: values).first.flatMap { $0 }.flatMap { resolve($0, cwd: cwd) }
            switch path.map({ script($0) }) ?? .missing {
            case .text(let file): text += file + "\n"
            case .missing: edit += word + "\n"
            default: return nil
            }
        }
        func has(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: .regularExpression) != nil }
        return has(Self.deleting, edit) || has(Self.deleting, text) && has(Self.elsewhere, edit) ? nil : text
    }

    private func script(_ path: String) -> AgentPolicyScripts.File {
        if let text = written[path] { return AgentPolicyScripts.isShell(text) == false ? .other : .text(text) }
        return overwritten.contains(path) ? .tooLarge : context.script(path)
    }

    private func shellText(_ path: String) -> String? {
        if case .text(let text) = script(path) { return text }
        return nil
    }

    // MARK: Values

    private mutating func setArguments(_ arguments: [String], zero: String?, in values: inout Values) {
        // Expanded now: they may name the caller's own `$1`.
        let expanded = arguments.map { expand($0, cwd: nil, values: values) }
        for index in 1...9 { values["\(index)"] = index <= expanded.count ? expanded[index - 1] : [""] }
        values["@"] = expanded.isEmpty ? [""] : Array(expanded.joined())
        values["*"] = values["@"]
        values["0"] = [zero]
    }

    /// Drops keywords and assignments from the front of a command, noting what they set.
    private mutating func settingVariables(_ given: [String], input: [String?]?, cwd: String?, values: inout Values) -> [String] {
        var words = given[...]
        while let first = words.first {
            if ["if", "then", "else", "elif", "do", "while", "until", "!", "{", "time"].contains(first) { words.removeFirst(); continue }
            guard let (name, value) = Self.assignment(first) else { break }
            set(name, value, cwd: cwd, values: &values)
            words.removeFirst()
        }
        switch words.first {
        case "export", "local", "declare", "readonly", "typeset":
            for word in words.dropFirst() {
                if let (name, value) = Self.assignment(word) { set(name, value, cwd: cwd, values: &values) }
            }
            return []
        case "for", "select":
            guard let name = words.dropFirst().first else { return [] }
            let list = words.dropFirst(2).first == "in" ? Array(words.dropFirst(3)) : ["$@"]
            values[name, default: []] += list.flatMap(Self.braces).flatMap { expand($0, cwd: cwd, values: values) }
            return []
        case "read":
            for name in words.dropFirst() where !name.hasPrefix("-") && name.range(of: #"^[A-Za-z_]\w*$"#, options: .regularExpression) != nil {
                values[name, default: []] += input ?? [nil]
            }
            return []
        default:
            return Array(words)
        }
    }

    private mutating func set(_ name: String, _ value: String, cwd: String?, values: inout Values) {
        values[name, default: []] += expand(value, cwd: cwd, values: values)
    }

    /// The words of `NAME=( … )`. What a command in it prints isn't known.
    private mutating func list(_ segments: [ShellCommandText.Segment], after index: Int, cwd: String?, values: Values) -> [String?] {
        let depth = segments[index].depth
        var result: [String?] = []
        for segment in segments[(index + 1)...].prefix(while: { $0.depth > depth }) {
            if segment.depth > depth + 1 || ["$(", "`"].contains(segment.separator) { result.append(nil) }
            for word in ShellCommandText.plainWords(segment.text) where segment.depth == depth + 1 {
                let item = word.replacingOccurrences(of: #"^\[[^\]]*\]="#, with: "", options: .regularExpression)
                result += Self.braces(item).flatMap { expand($0, cwd: cwd, values: values) }
            }
        }
        return result
    }

    private static let brace = try! NSRegularExpression(pattern: #"(?<!\$)\{((?:[^{}]|\$\{[^{}]*\})*,(?:[^{}]|\$\{[^{}]*\})*)\}"#)

    /// `{a,b}` stands for both, innermost first.
    private static func braces(_ word: String) -> [String] {
        var words = [word]
        while words.count <= mostValues, let index = words.firstIndex(where: { brace.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) {
            let word = words.remove(at: index)
            guard let match = brace.firstMatch(in: word, range: NSRange(word.startIndex..., in: word)),
                  let whole = Range(match.range, in: word), let inner = Range(match.range(at: 1), in: word) else { break }
            words += word[inner].split(separator: ",", omittingEmptySubsequences: false).map { word.replacingCharacters(in: whole, with: $0) }
        }
        return words.count > mostValues ? ["${?}"] : words
    }

    private static let ansiQuoted = try! NSRegularExpression(pattern: #"\$'((?:[^'\\]|\\.)*)'"#, options: .dotMatchesLineSeparators)
    private static let escape = try! NSRegularExpression(pattern: #"\\(?:x([0-9a-fA-F]{1,2})|[uU]([0-9a-fA-F]{1,8})|([0-7]{1,3}))"#)

    /// `$'\x2f'` is a slash.
    private static func decodingEscapes(_ code: String) -> String {
        guard code.contains("$'") else { return code }
        var code = code
        for quoted in ansiQuoted.matches(in: code, range: NSRange(code.startIndex..., in: code)).reversed() {
            guard let range = Range(quoted.range, in: code) else { continue }
            var text = String(code[range])
            for match in escape.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(match.range, in: text) else { continue }
                let digits = (1...3).lazy.compactMap { index in Range(match.range(at: index), in: text).map { (String(text[$0]), index == 3 ? 8 : 16) } }.first
                guard let (number, base) = digits, let value = UInt32(number, radix: base), let scalar = Unicode.Scalar(value),
                      scalar != "'", scalar != "\\" else { continue }
                text.replaceSubrange(whole, with: String(scalar))
            }
            code.replaceSubrange(range, with: text)
        }
        return code
    }

    private static func assignment(_ word: String) -> (String, String)? {
        guard let equals = word.firstIndex(of: "="),
              word[..<equals].range(of: #"^[A-Za-z_]\w*\+?$"#, options: .regularExpression) != nil else { return nil }
        return (word[..<equals].filter { $0 != "+" }, String(word[word.index(after: equals)...]))
    }

    private static let variable = try! NSRegularExpression(pattern: #"\$\{([^{}]*)\}|\$([A-Za-z_]\w*|[0-9@*#?$!-])"#)

    /// Every value a word can have. An unknown part below a folder that is known stays below it.
    private mutating func expand(_ word: String, cwd: String?, values: Values) -> [String?] {
        var results: [String?] = [""]
        var position = word.startIndex
        for match in Self.variable.matches(in: word, range: NSRange(word.startIndex..., in: word)) {
            guard let range = Range(match.range, in: word) else { continue }
            let plain = String(word[position..<range.lowerBound])
            position = range.upperBound
            let name = (Range(match.range(at: 1), in: word) ?? Range(match.range(at: 2), in: word)).map { String(word[$0]) } ?? ""
            let options = value(name, cwd: cwd, values: values)
            results = results.flatMap { result -> [String?] in
                guard let result else { return [nil] }
                return options.map { option in
                    if let option { return result + plain + option }
                    return (result + plain).contains("/") ? result + plain + Self.name : nil
                }
            }
            if results.count > Self.mostValues { return [nil] }
        }
        let rest = String(word[position...])
        // What follows an unknown part must not climb back out of the folder.
        return results.map { $0.map { $0 + rest } }.map { $0?.contains("\(Self.name)/..") == true ? nil : $0 }
    }

    private mutating func value(_ name: String, cwd: String?, values: Values) -> [String?] {
        if let command = substitutions[name] { return compute(command, cwd: cwd, values: values) }
        if let known = values[name] { return known }
        switch name {
        case "BASH_SOURCE", "BASH_SOURCE[0]": return values["0"] ?? [nil]
        case "HOME": return [context.home]
        case "PWD": return [cwd]
        case "TMPDIR", "TMPDIR:-/tmp", "TMPDIR:-/tmp/", "TMPDIR%/": return [context.temporaryRoots.last ?? "/tmp"]
        case "$", "!", "#", "RANDOM", "UID", "EUID", "PPID", "SECONDS", "USER", "LOGNAME", "EPOCHSECONDS": return [Self.name]
        default: break
        }
        // `${f##*/}` is a file's name; `${D:?}` and `${D%/}` are the variable or nothing.
        if name.hasPrefix("#") { return [Self.name] }  // a length
        guard let end = name.firstIndex(where: { !$0.isLetter && !$0.isNumber && $0 != "_" }), end > name.startIndex else { return [nil] }
        let base = String(name[..<end]), change = String(name[end...])
        if change == "##*/" { return [Self.name] }
        if change.hasPrefix(":?") || change.hasPrefix("?") || change == "%/" || change.hasPrefix("[") { return value(base, cwd: cwd, values: values) }
        if change.hasPrefix(":-"), values[base] != nil { return value(base, cwd: cwd, values: values) + expand(String(change.dropFirst(2)), cwd: cwd, values: values) }
        return [nil]
    }

    private func resolve(_ value: String, cwd: String?) -> String? {
        value.isEmpty ? "/" : AgentPolicyMatcher.resolve(value, cwd: cwd ?? "$UNKNOWN", context: context)
    }

    // MARK: Substitutions that only compute a value

    private static let substitution = try! NSRegularExpression(pattern: #"(?<!\\)\$\(([^()`]*)\)|(?<!\\)`([^`$()]*)`"#)

    /// `$(mktemp -d)`, `$(dirname "$0")` and the like become variables, innermost first. Any other
    /// substitution stays, so what it runs is read too.
    private mutating func takingOutSubstitutions(_ code: String) -> String {
        var code = code
        var from = 0
        while from < code.utf16.count, let match = Self.substitution.firstMatch(in: code, range: NSRange(location: from, length: code.utf16.count - from)),
              let range = Range(match.range, in: code) {
            let command = (Range(match.range(at: 1), in: code) ?? Range(match.range(at: 2), in: code)).map { String(code[$0]) } ?? ""
            guard Self.computes(command) else { from = match.range.location + 1; continue }
            let name = "SUBSTITUTION\(substitutions.count)"
            substitutions[name] = command
            code.replaceSubrange(range, with: "${\(name)}")
            from = 0
        }
        return code
    }

    /// `which rm`, `command -v rm`: the program they look up.
    private static func program(_ command: String) -> String? {
        let words = ShellCommandText.plainWords(command)
        return words.count == 2 && words[0] == "which" || words.count == 3 && ["command -v", "type -P"].contains(words[0] + " " + words[1])
            ? words.last : nil
    }

    private static func computes(_ command: String) -> Bool {
        if program(command) != nil { return true }
        let segments = ShellCommandText.scopedSegments(of: command)
        let names = segments.map { ShellCommandText.commandWords($0.text).first ?? "" }
        guard let first = names.first, !command.contains("<<") else { return false }
        if segments.count == 1 { return ["mktemp", "pwd", "dirname", "basename", "realpath", "date", "id", "uname", "git", "uuidgen", "whoami", "getconf"].contains(first) }
        return first == "cd" && names.last == "pwd" && segments.count == 2
    }

    private mutating func compute(_ command: String, cwd: String?, values: Values) -> [String?] {
        if let program = Self.program(command) { return [program] }
        let parts = ShellCommandText.scopedSegments(of: command).map { ShellCommandText.commandWords($0.text) }
        guard let words = parts.first, let name = words.first else { return [nil] }
        let operand = operands(Array(words.dropFirst())).first
        switch name {
        case "mktemp":
            let template = operand.flatMap { $0.contains("/") ? $0 : nil }
            return expand(template ?? "$TMPDIR/_", cwd: cwd, values: values)
        case "pwd": return [cwd]
        case "cd", "realpath":
            guard let operand else { return [nil] }
            return expand(operand, cwd: cwd, values: values).map { $0.flatMap { resolve($0, cwd: cwd) } }
        case "dirname":
            guard let operand else { return [nil] }
            return expand(operand, cwd: cwd, values: values).map { $0.flatMap { resolve($0, cwd: cwd) }.map { ($0 as NSString).deletingLastPathComponent } }
        case "git": return words.contains("--show-toplevel") ? [context.project] : [nil]
        case "getconf": return command.contains("DARWIN_USER_TEMP_DIR") ? expand("$TMPDIR/", cwd: cwd, values: values) : [nil]
        default:
            // A date, a user or a file's name, unless the format holds a path.
            let odd = words.dropFirst().contains { ($0.hasPrefix("+") && $0.contains("/")) || $0.hasSuffix("..") }
            return [odd ? nil : Self.name]
        }
    }

    // MARK: Pieces of a command

    private func operands(_ args: [String]) -> [String] {
        var list: [String] = []
        var onlyOperands = false
        for arg in args {
            if !onlyOperands, arg == "--" { onlyOperands = true } else if onlyOperands || !arg.hasPrefix("-") || arg == "-" { list.append(arg) }
        }
        return list
    }

    /// The folders `find` starts in.
    private static func roots(_ args: [String]) -> [String] {
        var rest = args[...]
        var roots: [String] = []
        while let flag = rest.first, flag == "--" || flag.range(of: #"^-[HLPEXdsx]*f?$"#, options: .regularExpression) != nil {
            rest.removeFirst()
            if flag == "--" { break }
            if flag.hasSuffix("f"), let root = rest.popFirst() { roots.append(root) }
        }
        roots += rest.prefix { !$0.hasPrefix("-") && !["(", "!"].contains($0) }
        if args.contains(where: { $0.hasPrefix("-files0") }) { roots.append("${?}") }
        return roots.isEmpty ? ["."] : roots
    }

    /// The command xargs runs, the mark it puts each name in place of, and whether the names are in a file.
    private static func xargs(_ args: [String]) -> ([String], String?, Bool) {
        var rest = args[...]
        var mark: String?
        var readsFile = false
        while let flag = rest.first, flag.hasPrefix("-") {
            rest.removeFirst()
            if flag == "--" { break }
            if flag.hasPrefix("--") {
                if flag.hasPrefix("--arg-file") { readsFile = true }
                if ["--max-args", "--max-procs", "--delimiter", "--arg-file", "--max-chars", "--jobs"].contains(flag) { rest = rest.dropFirst() }
                continue
            }
            // `-0n 1`: letters share a dash, and the first that takes a value takes the rest.
            var letters = flag.dropFirst()
            while let letter = letters.popFirst() {
                if letter == "i" { mark = letters.isEmpty ? "{}" : String(letters); break }
                guard "IJnPLsERSdaj".contains(letter) else { continue }
                let value = letters.isEmpty ? rest.popFirst() : String(letters)
                if letter == "I" || letter == "J" { mark = value }
                if letter == "a" { readsFile = true }
                break
            }
        }
        return (Array(rest), mark, readsFile)
    }

    /// The names a pipe hands on: what `find` lists is below its roots. nil when nobody can know.
    private mutating func source(_ segments: [ShellCommandText.Segment], before index: Int, cwd: String?, values: Values) -> [String?] {
        var position = index - 1
        while position >= 0, segments[position].separator == "|" {
            let words = ShellCommandText.commandWords(segments[position].text)
            guard let name = words.first.map(ShellCommandText.baseName) else { break }
            if name == "find" {
                return Self.roots(Array(words.dropFirst())).flatMap { expand($0 + "/_", cwd: cwd, values: values) }
            }
            if name == "git", words.dropFirst().first == "ls-files" { return ["./_"] }
            guard Self.filters.contains(name) else { break }
            // With a file named it reads that instead of the pipe.
            let operands = words.dropFirst().filter { !$0.hasPrefix("-") && Int($0) == nil }
            if operands.count > (name.hasSuffix("grep") ? 1 : 0) || words.contains(where: { $0.range(of: #"^-\w*[of]"#, options: .regularExpression) != nil }) { break }
            position -= 1
        }
        return [nil]
    }

    /// `echo 'rm x' | sh`, `cat clean.sh | sh`
    private mutating func typed(_ segments: [ShellCommandText.Segment], before index: Int, cwd: String?, values: Values) -> String? {
        if index > 1, segments[index - 2].separator == "|" { return nil }
        return output(ShellCommandText.commandWords(segments[index - 1].text), cwd: cwd, values: values)
    }

    /// What `echo`, `printf` or `cat` prints; nil when it isn't one of them or can't be known.
    private mutating func output(_ words: [String], cwd: String?, values: Values) -> String? {
        var args = Array(words.dropFirst())
        switch words.first {
        case "echo", "printf":
            if words[0] == "printf", args.count > 1, args[0].contains("%") { args.removeFirst() }
            // `$X` in the text is already gone when the script runs.
            if args.contains(where: { $0.contains("SUBSTITUTION") || $0.contains("${?}") }) { return nil }
            return args.joined(separator: " ").replacingOccurrences(of: #"\\?\\n"#, with: "\n", options: .regularExpression)
        case "cat":
            let texts = args.map { word -> String? in
                let options = expand(word, cwd: cwd, values: values)
                guard options.count == 1, let path = options[0].flatMap({ resolve($0, cwd: cwd) }) else { return nil }
                return shellText(path)
            }
            return texts.isEmpty || texts.contains(nil) ? nil : texts.compactMap { $0 }.joined(separator: "\n")
        default: return nil
        }
    }

    private func standardInputFile(_ segment: String) -> String? {
        guard let range = segment.range(of: #"(?<![<&0-9])<\s*("[^"]+"|'[^']+'|[^\s<>&;|()]+)"#, options: .regularExpression) else { return nil }
        return segment[range].dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
    }
}
