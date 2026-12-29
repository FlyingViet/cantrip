import Foundation

/// One run of a CLI's own sign-in that prints a link and takes the code its page shows, as a pipe:
/// `claude auth login` and `agy login --no-browser`. Used on the main queue only.
///
/// The code goes to the CLI's input and nowhere else. Nothing the CLI prints is passed on except
/// the sign-in link: its output can repeat the code, so messages here are always our own words.
final class PasteCodeSignIn {
    /// Where the person is, as every client shows it (`BackendStatus.SignIn.codeEntry`).
    enum Step: String {
        /// The CLI hasn't printed its link yet.
        case starting
        /// The link is out and the CLI waits for a code.
        case waiting
        /// A code went to the CLI, which hasn't answered.
        case checking
    }

    enum Ending: Equatable {
        case signedIn
        /// It stopped before printing a link, or never printed one: this CLI can't sign in this way.
        case noLink
        /// It stopped while waiting for a code.
        case beforeCode
        case codeRefused
        case timedOut
    }

    enum Submission: Equatable {
        case sent
        /// The code can't be one (empty, spaces inside, too long): the CLI still waits.
        case unusable
        case notWaiting
    }

    static let codeLimit = 4096
    /// How long the CLI may take to print its link, then to answer a code before another may be pasted.
    static var linkTimeout: TimeInterval = 60
    static var answerTimeout: TimeInterval = 20

    private(set) var step = Step.starting
    private(set) var url: String?
    private(set) var message: String
    var changed: () -> Void = {}
    var ended: (Ending) -> Void = { _ in }

    private let name: String
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var reader: DispatchSourceRead?
    /// Output not yet understood: until the link, then only what follows the last code.
    private var text = Data()
    private var submissions = 0
    private var finished = false

    init(name: String, path: String, arguments: [String], environment: [String: String]) {
        self.name = name
        message = "Starting \(name) sign-in…"
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
    }

    func start() throws {
        // Our ends never block the main queue, and a CLI that has gone can't end Cantrip with SIGPIPE.
        let (read, write) = (output.fileHandleForReading.fileDescriptor, input.fileHandleForWriting.fileDescriptor)
        for descriptor in [read, write] { _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK) }
        _ = fcntl(write, F_SETNOSIGPIPE, 1)
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.exited() }
        }
        try process.run()
        let source = DispatchSource.makeReadSource(fileDescriptor: read, queue: .main)
        source.setEventHandler { [weak self] in self?.readOutput() }
        // The descriptor stays open until the source lets go of it.
        source.setCancelHandler { [output] in withExtendedLifetime(output) {} }
        reader = source
        source.resume()
        // check:allow-timer: a CLI that never prints a link must not leave the person waiting
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linkTimeout) { [weak self] in self?.linkIsLate() }
    }

    /// Sends a pasted code to the CLI.
    func submit(_ pasted: String) -> Submission {
        guard !finished, step == .waiting else { return .notWaiting }
        guard let code = Self.usableCode(pasted) else {
            message = "That doesn't look like the whole code. Copy it again and paste it here."
            changed()
            return .unusable
        }
        text.removeAll()
        submissions += 1
        let submission = submissions
        step = .checking
        message = "Checking the code…"
        // A failed write means the CLI is going: its exit says how the sign-in ended.
        try? input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8))
        // check:allow-timer: a CLI that asks again in words Cantrip doesn't know must still get another code
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.answerTimeout) { [weak self] in self?.answerIsLate(submission) }
        changed()
        return .sent
    }

    static func usableCode(_ pasted: String) -> String? {
        let code = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.utf8.count <= codeLimit,
              code.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return code
    }

    /// Stops the CLI without reporting an ending.
    func stop() {
        guard !finished else { return }
        close()
        if process.isRunning { BackendStatusMonitor.stopTree(process.processIdentifier) }
    }

    func linkIsLate() {
        guard !finished, step == .starting else { return }
        stop()
        ended(.noLink)
    }

    /// `submission` is the code the wait began with: a later one has its own.
    func answerIsLate(_ submission: Int) {
        guard !finished, step == .checking, submission == submissions else { return }
        waitAgain("\(name) hasn't answered yet. If it stays like this, paste the code again or cancel.")
    }

    // MARK: Output

    private func readOutput() {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(output.fileHandleForReading.fileDescriptor, &buffer, buffer.count)
            if count > 0 {
                // Far more than any sign-in prints: a CLI that floods can't grow this.
                if text.count < 262_144 { text.append(contentsOf: buffer.prefix(count)) }
                continue
            }
            if count == 0 { reader?.cancel(); reader = nil }
            break
        }
        guard !finished else { return }
        let printed = String(decoding: text, as: UTF8.self)
        switch step {
        case .starting:
            guard let link = Self.link(in: printed) else { return }
            url = link
            text.removeAll()
            step = .waiting
            message = "Open the link on any device and sign in. Copy the code on that page and paste it here."
            changed()
        case .checking where Self.asksAgain(printed):
            waitAgain("\(name) didn't take that code. Copy the whole code and paste it again.")
        case .waiting, .checking:
            break
        }
    }

    private func waitAgain(_ words: String) {
        text.removeAll()
        step = .waiting
        message = words
        changed()
    }

    /// The sign-in page's address, once all of it has arrived: something must follow it, because a
    /// read can end in the middle. Help links carry no `client_id`.
    static func link(in text: String) -> String? {
        let end = #"[\s\x{00}-\x{1F}\x{7F}]"#
        let address = #"https://[^\s\x{00}-\x{1F}\x{7F}"'<>]*[?&]client_id=[^\s\x{00}-\x{1F}\x{7F}"'<>]+(?="# + end + ")"
        return text.range(of: address, options: .regularExpression).map { String(text[$0]) }
    }

    static func asksAgain(_ text: String) -> Bool {
        text.range(of: "invalid|full code|try again", options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Ending

    private func exited() {
        guard !finished else { return }
        readOutput()
        let succeeded = process.terminationReason == .exit && process.terminationStatus == 0
        let ranOut = String(decoding: text, as: UTF8.self).lowercased().contains("timed out")
        close()
        if succeeded { ended(.signedIn) }
        else if step == .starting { ended(.noLink) }
        else if ranOut { ended(.timedOut) }
        // A code was sent and nothing asked for another.
        else if step == .checking || submissions > 0 { ended(.codeRefused) }
        else { ended(.beforeCode) }
    }

    private func close() {
        finished = true
        text.removeAll()
        reader?.cancel()
        reader = nil
        process.terminationHandler = nil
        try? input.fileHandleForWriting.close()
    }
}
