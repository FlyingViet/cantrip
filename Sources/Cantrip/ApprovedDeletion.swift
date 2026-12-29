import CryptoKit
import Foundation

/// The one way an agent deletes files outside its own folders: it lists them in a file, the user sees
/// every path and size on one card, and `cantrip delete` removes exactly those after a yes.
///
///     cantrip delete --list FILE                  checks the list, removes nothing, prints the next command
///     cantrip delete --list FILE --sha256 HASH    asks; the hash ties the answer to the list on the card
enum ApprovedDeletion {
    static let mostPaths = 500
    static let largestList = 512 * 1024

    struct Command: Equatable {
        var list: String
        /// nil: only checks the list.
        var hash: String?
    }

    struct Item: Equatable {
        var path: String
        /// nil: measuring took too long.
        var bytes: Int64?
    }

    struct Plan: Equatable {
        var items: [Item]
        var hash: String
        var bytes: Int64 { items.reduce(0) { $0 + ($1.bytes ?? 0) } }
        var isMeasured: Bool { !items.contains { $0.bytes == nil } }

        var headline: String {
            let count = items.count == 1 ? "1 item" : "\(items.count) items"
            let size = ApprovedDeletion.format(bytes)
            return isMeasured ? "\(count) (\(size))" : "\(count) (at least \(size))"
        }

        var lines: String {
            items.map { "\($0.path) (\($0.bytes.map(ApprovedDeletion.format) ?? "not measured"))" }.joined(separator: "\n")
        }
    }

    struct Failure: Error, Equatable { var message: String }

    // MARK: Reading the command

    /// The command when `line` is this and nothing else: no second command, variable, glob or redirection,
    /// so what runs after the answer is what the card showed.
    static func command(in line: String) -> Command? {
        let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.contains(where: { "$`;&|<>()*?[]{}\n\r\\!#".contains($0) }) else { return nil }
        let words = ShellCommandText.plainWords(line)
        guard let program = words.first, isCantrip(program) else { return nil }
        return command(Array(words.dropFirst()))
    }

    /// Cantrip's own program, not a file that is only named like it.
    static func isCantrip(_ program: String) -> Bool {
        program == "cantrip" || [NSHomeDirectory() + "/.local/bin/cantrip", "/Applications/Cantrip.app/Contents/MacOS/Cantrip",
                                 Bundle.main.executablePath].contains(program)
    }

    /// `delete --list FILE [--sha256 HASH]`
    static func command(_ arguments: [String]) -> Command? {
        guard arguments.count == 3 || arguments.count == 5, arguments[0] == "delete", arguments[1] == "--list",
              arguments[2].hasPrefix("/"), arguments.count == 3 || arguments[3] == "--sha256" else { return nil }
        return Command(list: arguments[2], hash: arguments.count == 5 ? arguments[4].lowercased() : nil)
    }

    // MARK: The list

    /// Reads and checks the list: full paths that exist, one per line. Throws on the first one that can't be
    /// shown for what it is, so nothing is left out quietly.
    static func plan(_ command: Command, home: String = NSHomeDirectory(), measuringFor limit: TimeInterval = 5) throws -> Plan {
        guard let data = FileManager.default.contents(atPath: command.list) else { throw Failure(message: "Can't read \(command.list).") }
        guard data.count <= largestList, let text = String(data: data, encoding: .utf8) else {
            throw Failure(message: "The list must be text of at most \(largestList / 1024) KB.")
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let wanted = command.hash, wanted != hash {
            throw Failure(message: "The list changed since it was checked. Run `cantrip delete --list` on it again.")
        }
        var paths: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) where !line.isEmpty && !paths.contains(line) {
            if let problem = problem(line, home: home) { throw Failure(message: "\(line): \(problem)") }
            paths.append(line)
        }
        guard !paths.isEmpty else { throw Failure(message: "The list is empty.") }
        guard paths.count <= mostPaths else { throw Failure(message: "The list has \(paths.count) paths; one card takes at most \(mostPaths).") }
        let end = Date().addingTimeInterval(limit)
        return Plan(items: paths.map { Item(path: $0, bytes: size($0, until: end)) }, hash: hash)
    }

    /// Why a path can't be on the list.
    static func problem(_ path: String, home: String) -> String? {
        guard path.hasPrefix("/") else { return "write the full path." }
        guard path == URL(fileURLWithPath: path).standardizedFileURL.path || path == AgentPolicyMatcher.canonical(path) else {
            return "write the path without `.`, `..` or a slash at the end."
        }
        guard !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return "it has a control character." }
        let parts = path.split(separator: "/")
        let resolved = realFolder((path as NSString).deletingLastPathComponent)
        guard AgentPolicyMatcher.canonical(resolved) == AgentPolicyMatcher.canonical((path as NSString).deletingLastPathComponent) else {
            return "its folder is a link to \(resolved). Write the real path."
        }
        let plain = AgentPolicyMatcher.canonical(path), homeFolder = AgentPolicyMatcher.canonical(home)
        if parts.count < 2 || homeFolder == plain || homeFolder.hasPrefix(plain + "/")
            || (parts.first == "Volumes" && parts.count < 3) || (parts.first == "Users" && parts.count < 3)
            || ["System", "bin", "sbin", "usr", "etc", "dev"].contains(String(parts[0])) {
            return "it holds the system, a volume or a home folder."
        }
        var status = stat()
        return lstat(path, &status) == 0 ? nil : "there is nothing there."
    }

    private static func realFolder(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    private static func size(_ path: String, until end: Date) -> Int64? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        guard status.st_mode & S_IFMT == S_IFDIR else { return Int64(status.st_blocks) * 512 }
        guard let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
                                                          options: [], errorHandler: { _, _ in true }) else { return nil }
        var total: Int64 = 0, seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen % 256 == 0, Date() > end { return nil }
            total += Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        }
        return Date() > end && seen == 0 ? nil : total
    }

    static func format(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    // MARK: The card

    /// The first line of every card's detail, by which a small screen knows the whole list has to be read.
    static let warning = "Outside its own folder. This can't be undone."

    enum Card: Equatable {
        case ask(title: String, detail: String)
        case refuse(String)
    }

    /// The card for a command line that would delete; nil for one that isn't this command or only checks.
    static func card(for line: String, label: String, home: String = NSHomeDirectory()) -> Card? {
        guard let command = command(in: line), command.hash != nil else { return nil }
        do {
            let plan = try plan(command, home: home)
            return .ask(title: "\(label) wants to delete \(plan.headline)",
                        detail: "\(warning)\n\n\(plan.lines)")
        } catch {
            return .refuse((error as? Failure)?.message ?? error.localizedDescription)
        }
    }

    // MARK: Running it

    /// `cantrip delete`, after the card was answered.
    static func run(_ arguments: [String], home: String = NSHomeDirectory(), say: (String) -> Void, log: (String) -> Void) -> Int32 {
        guard let command = command(["delete"] + arguments) else {
            say("Usage: cantrip delete --list FILE [--sha256 HASH]\nFILE is a full path to a text file with one full path per line.")
            return 2
        }
        let plan: Plan
        do { plan = try Self.plan(command, home: home) } catch {
            say((error as? Failure)?.message ?? error.localizedDescription)
            return 1
        }
        guard command.hash != nil else {
            say("\(plan.lines)\n\nNothing was removed. To delete \(plan.headline), run this alone; the user sees the whole list and answers once:\n"
                + "cantrip delete --list '\(command.list)' --sha256 \(plan.hash)")
            return 0
        }
        var failed = 0
        for item in plan.items {
            do {
                try FileManager.default.removeItem(atPath: item.path)
                log("approved deletion: removed \(item.path) (\(item.bytes.map(format) ?? "not measured"))")
            } catch {
                failed += 1
                say("\(item.path): \(error.localizedDescription)")
                log("approved deletion: couldn't remove \(item.path): \(error.localizedDescription)")
            }
        }
        say("Deleted \(plan.items.count - failed) of \(plan.items.count) items.")
        return failed == 0 ? 0 : 1
    }
}
