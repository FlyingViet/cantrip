import Darwin
import Foundation
import LocalAuthentication
import Security

/// Stores the Bitwarden master password for Bitwarden MCP auto-unlock in its own login Keychain
/// service. Written by Cantrip's signed binary so macOS binds the Keychain ACL to that signature,
/// and never read with an interactive Keychain modal from background relay calls.
enum BitwardenMasterPasswordKeychain {
    static let service = "Cantrip Bitwarden"
    static let account = "master-password"
    static let label = "Cantrip Bitwarden: master-password"

    enum Failure: LocalizedError, Equatable {
        case locked
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .locked:
                return "The login keychain is locked or refused access to \(BitwardenMasterPasswordKeychain.service). Unlock it and run the signed Cantrip app."
            case .status(let status):
                let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
                return "Cantrip couldn't use the keychain for Bitwarden auto-unlock: \(text)"
            }
        }
    }

    struct Store {
        var read: () throws -> String?
        var write: (String) throws -> Void
        var delete: () throws -> Void
        var exists: () throws -> Bool

        static let keychain = Store(
            read: BitwardenMasterPasswordKeychain.load,
            write: BitwardenMasterPasswordKeychain.save,
            delete: BitwardenMasterPasswordKeychain.remove,
            exists: BitwardenMasterPasswordKeychain.isStored
        )

        static func memory(_ initial: String? = nil) -> Store {
            final class Box: @unchecked Sendable {
                var value: String?
                let lock = NSLock()
                init(_ value: String?) { self.value = value }
            }
            let box = Box(initial)
            return Store(
                read: { box.lock.withLock { box.value } },
                write: { password in box.lock.withLock { box.value = password } },
                delete: { box.lock.withLock { box.value = nil } },
                exists: { box.lock.withLock { box.value != nil } }
            )
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func silent(_ query: inout [String: Any]) -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        return context
    }

    static func load() throws -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = silent(&query)
        defer { context.invalidate() }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            return nil
        }
        return password
    }

    static func isStored() throws -> Bool {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let context = silent(&query)
        defer { context.invalidate() }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw failure(status) }
        return true
    }

    static func save(_ password: String) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let update = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw failure(update) }
        var item = baseQuery
        for (key, value) in attributes { item[key] = value }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw failure(added) }
    }

    static func remove() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }

    private static func failure(_ status: OSStatus) -> Failure {
        status == errSecInteractionNotAllowed || status == errSecAuthFailed ? .locked : .status(status)
    }
}

/// Pure helpers describing which MCP server/tools use Bitwarden auto-unlock and lock-error detection.
enum BitwardenAutoUnlock {
    static let serverName = "bitwarden"

    /// Tools that do not require an unlocked vault before executing.
    static let unpromptedOrUnlockedFreeTools: Set<String> = ["status", "lock", "generate"]

    /// Tools safe to retry once automatically if a concurrent `bw lock` (e.g. `cantrip secret sync`)
    /// invalidated the session between pre-flight check and `bw` execution.
    static let retryableOnLockTools: Set<String> = ["list", "get", "sync", "unlock"]

    static func isBitwardenServer(name: String, isRemote: Bool) -> Bool {
        !isRemote && name.lowercased() == serverName
    }

    static func requiresUnlock(toolName: String) -> Bool {
        !unpromptedOrUnlockedFreeTools.contains(toolName.lowercased())
    }

    static func isRetryableOnLock(toolName: String) -> Bool {
        retryableOnLockTools.contains(toolName.lowercased())
    }

    /// True when a JSON-RPC reply from `@bitwarden/mcp-server` reports that the vault is locked
    /// or its `BW_SESSION` key is no longer valid.
    static func looksLockedReply(_ message: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else {
            return false
        }
        var snippets: [String] = []
        if let error = object["error"] as? [String: Any], let text = error["message"] as? String {
            snippets.append(text)
        }
        if let result = object["result"] as? [String: Any], result["isError"] as? Bool == true {
            if let items = result["content"] as? [[String: Any]] {
                for item in items {
                    if let text = item["text"] as? String { snippets.append(text) }
                }
            }
        }
        guard !snippets.isEmpty else { return false }
        let combined = snippets.joined(separator: "\n").lowercased()
        return combined.contains("vault is locked")
            || combined.contains("not unlocked")
            || combined.contains("mac failed")
            || combined.contains("session key")
    }
}

/// Keeps a single in-memory `BW_SESSION` across all relayed Bitwarden MCP sessions in the host.
/// Re-verifies with `bw status` before vault calls and unlocks on demand from the Keychain after
/// reboots, manual `bw lock`, or `cantrip secret sync`. Never logs or persists the master password
/// or session key.
final class BitwardenSessionCoordinator: @unchecked Sendable {
    static let shared = BitwardenSessionCoordinator()

    struct Session: Equatable {
        var token: String
        var generation: Int
    }

    enum UnlockResult: Equatable {
        case unlocked(Session)
        case notEnrolledAlreadyUnlocked
        case notEnrolledLocked
    }

    enum UnlockError: LocalizedError, Equatable {
        case cliMissing
        case unauthenticated
        case keychain(String)
        case unlockFailed(String)

        var errorDescription: String? {
            switch self {
            case .cliMissing:
                return "The Bitwarden CLI (bw) isn't installed. Install it with `brew install bitwarden-cli` and log in once with `bw login`."
            case .unauthenticated:
                return "The Bitwarden CLI isn't logged in. Log in once in Terminal with `bw login`, then try again."
            case .keychain(let detail):
                return detail
            case .unlockFailed(let detail):
                return detail
            }
        }
    }

    private let store: BitwardenMasterPasswordKeychain.Store
    private let makeCLI: (_ configuredPath: String?) -> BitwardenCLI?
    private let log: (String) -> Void
    private let unlockQueue = DispatchQueue(label: "cantrip.bitwarden-session-unlock")
    private let stateLock = NSLock()
    private var cached: Session?
    private var nextGeneration = 0

    init(
        store: BitwardenMasterPasswordKeychain.Store = .keychain,
        makeCLI: @escaping (_ configuredPath: String?) -> BitwardenCLI? = BitwardenSessionCoordinator.defaultCLI,
        log: @escaping (String) -> Void = { _ in }
    ) {
        self.store = store
        self.makeCLI = makeCLI
        self.log = log
    }

    static func defaultCLI(_ configuredPath: String?) -> BitwardenCLI? {
        if let configuredPath, !configuredPath.isEmpty, FileManager.default.isExecutableFile(atPath: configuredPath) {
            return .live(configuredPath)
        }
        guard let located = BitwardenCLI.locate() else { return nil }
        return .live(located)
    }

    func currentSession() -> Session? {
        stateLock.withLock { cached }
    }

    func invalidateSession(matching generation: Int? = nil) {
        stateLock.withLock {
            guard let current = cached else { return }
            if generation == nil || current.generation == generation {
                cached = nil
            }
        }
    }

    /// Ensures the Bitwarden CLI vault is unlocked and returns the active `BW_SESSION` token and
    /// generation. Serialized so concurrent tabs share one unlock instead of clobbering each other's
    /// session key in `data.json`.
    func ensureUnlocked(bwCLIPath: String? = nil, forceUnlock: Bool = false) throws -> UnlockResult {
        try unlockQueue.sync {
            guard let cli = makeCLI(bwCLIPath) else { throw UnlockError.cliMissing }
            let existing = stateLock.withLock { cached }
            let currentStatus: String
            do {
                currentStatus = try cli.status(session: forceUnlock ? nil : existing?.token)
            } catch {
                throw UnlockError.unlockFailed(error.localizedDescription)
            }
            if currentStatus == "unauthenticated" {
                stateLock.withLock { cached = nil }
                throw UnlockError.unauthenticated
            }
            if !forceUnlock, currentStatus == "unlocked" {
                if let existing { return .unlocked(existing) }
                return .notEnrolledAlreadyUnlocked
            }
            // The cached session is gone or stale (reboot, `bw lock`, or `cantrip secret sync`).
            stateLock.withLock { cached = nil }

            let password: String?
            do {
                password = try store.read()
            } catch {
                throw UnlockError.keychain(error.localizedDescription)
            }
            guard let password, !password.isEmpty else {
                return .notEnrolledLocked
            }

            let token: String
            do {
                token = try cli.unlock(password: password)
            } catch let failure as BitwardenCLI.Failure {
                if failure.message.localizedCaseInsensitiveContains("didn't accept that master password") {
                    throw UnlockError.unlockFailed(
                        "Bitwarden rejected the saved master password. Update it locally in Terminal with `cantrip mcp bitwarden-auth set`."
                    )
                }
                throw UnlockError.unlockFailed(failure.message)
            } catch {
                throw UnlockError.unlockFailed(error.localizedDescription)
            }

            let session = stateLock.withLock { () -> Session in
                nextGeneration += 1
                let created = Session(token: token, generation: nextGeneration)
                cached = created
                return created
            }
            log("bitwarden-mcp: unlocked vault on demand (session #\(session.generation))")
            return .unlocked(session)
        }
    }
}

/// Interactive password entry for `cantrip mcp bitwarden-auth set`: hidden Terminal TTY input
/// (termios ECHO off) or a native macOS hidden-input password dialog. Never echoes or logs.
enum BitwardenPasswordPrompt {
    static let dialogScript = """
    on run argv
        set prompt to item 1 of argv
        activate
        set answer to display dialog prompt default answer "" with hidden answer with title "Cantrip — Bitwarden Auto-Unlock" buttons {"Cancel", "Save"} default button "Save" cancel button "Cancel" with icon caution giving up after 120
        if gave up of answer then return ""
        return text returned of answer
    end run
    """

    static func ask(preferDialog: Bool) throws -> String? {
        if preferDialog || isatty(STDIN_FILENO) == 0 {
            return try askViaDialog()
        }
        return try askInTerminal()
    }

    static func askViaDialog() throws -> String? {
        let prompt = "Enter your Bitwarden master password to save it in Cantrip's signed Keychain (service \"\(BitwardenMasterPasswordKeychain.service)\").\n\nCantrip uses it only on demand to unlock Bitwarden MCP after you approve each vault call."
        let result = try ProcessRunner.run("/usr/bin/osascript", ["-", prompt], input: Data(dialogScript.utf8),
                                           errorOutput: .capture, timeout: 150)
        guard result.succeeded else { return nil }
        var password = String(decoding: result.output, as: UTF8.self)
        if password.hasSuffix("\n") { password.removeLast() }
        return password.isEmpty ? nil : password
    }

    static func askInTerminal() throws -> String? {
        let openedTTY = open("/dev/tty", O_RDWR)
        let fd = openedTTY >= 0 ? openedTTY : STDIN_FILENO
        defer { if openedTTY >= 0 { close(openedTTY) } }
        let promptFD = openedTTY >= 0 ? openedTTY : STDERR_FILENO

        var original = termios()
        let hasTermios = tcgetattr(fd, &original) == 0
        if hasTermios {
            var hidden = original
            hidden.c_lflag &= ~UInt(ECHO)
            _ = tcsetattr(fd, TCSANOW, &hidden)
        }
        defer {
            if hasTermios { _ = tcsetattr(fd, TCSANOW, &original) }
        }

        let prompt = "Bitwarden master password (input hidden): "
        _ = prompt.withCString { Darwin.write(promptFD, $0, strlen($0)) }

        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(fd, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 || byte == 0x0A { break }
            if byte == 0x0D { continue }
            bytes.append(byte)
        }
        _ = "\n".withCString { Darwin.write(promptFD, $0, 1) }

        let password = String(decoding: bytes, as: UTF8.self)
        return password.isEmpty ? nil : password
    }
}

/// `cantrip mcp bitwarden-auth [set [--dialog] | clear | status]`: enrolls, checks or clears
/// the Bitwarden master password in Cantrip's signed Keychain ACL locally, without echoing,
/// logging, or accepting the password on the command line.
enum BitwardenAuthCLI {
    static let usage = """
    Usage:
      cantrip mcp bitwarden-auth status       Show whether a Bitwarden master password is saved in Cantrip's Keychain
      cantrip mcp bitwarden-auth set [--dialog]
                                              Verify your Bitwarden master password with `bw` and save it in Cantrip's
                                              signed Keychain ("\(BitwardenMasterPasswordKeychain.service)") for MCP auto-unlock
                                              (prompts without echoing; --dialog uses a macOS password dialog)
      cantrip mcp bitwarden-auth clear        Remove the saved master password from Cantrip's Keychain and lock `bw`
    """

    struct Failure: LocalizedError {
        let message: String
        var code: Int32 = 1
        var errorDescription: String? { message }
    }

    static func main(_ arguments: [String]) -> Int32 {
        do {
            return try run(arguments)
        } catch let failure as Failure {
            FileHandle.standardError.write(Data(("cantrip mcp bitwarden-auth: " + failure.message + "\n").utf8))
            return failure.code
        } catch {
            FileHandle.standardError.write(Data(("cantrip mcp bitwarden-auth: " + error.localizedDescription + "\n").utf8))
            return 1
        }
    }

    static func run(
        _ arguments: [String],
        store: BitwardenMasterPasswordKeychain.Store = .keychain,
        locateCLI: () -> BitwardenCLI? = { BitwardenSessionCoordinator.defaultCLI(nil) },
        readPassword: (_ preferDialog: Bool) throws -> String? = { try BitwardenPasswordPrompt.ask(preferDialog: $0) },
        output: (String) -> Void = { print($0) }
    ) throws -> Int32 {
        let action = arguments.first ?? "status"
        let rest = Array(arguments.dropFirst())
        switch action {
        case "status":
            guard rest.isEmpty else { throw Failure(message: usage, code: 2) }
            let enrolled = try store.exists()
            output(enrolled
                   ? "Bitwarden auto-unlock: enrolled (Keychain service \"\(BitwardenMasterPasswordKeychain.service)\")"
                   : "Bitwarden auto-unlock: not enrolled (run `cantrip mcp bitwarden-auth set`)")
            if let cli = locateCLI() {
                let bwState = (try? cli.status()) ?? "unknown"
                output("Bitwarden CLI: \(cli.executable) (\(bwState))")
            } else {
                output("Bitwarden CLI: not installed (`brew install bitwarden-cli`)")
            }
            return 0

        case "set":
            let preferDialog = rest.contains("--dialog")
            let unknown = rest.filter { $0 != "--dialog" }
            if !unknown.isEmpty {
                throw Failure(
                    message: "Never pass the Bitwarden master password as a command-line argument. Run `cantrip mcp bitwarden-auth set` and enter it when prompted.",
                    code: 2
                )
            }
            guard let cli = locateCLI() else {
                throw Failure(message: BitwardenSessionCoordinator.UnlockError.cliMissing.localizedDescription)
            }
            if try cli.status() == "unauthenticated" {
                throw Failure(message: BitwardenSessionCoordinator.UnlockError.unauthenticated.localizedDescription)
            }
            guard let password = try readPassword(preferDialog), !password.isEmpty else {
                throw Failure(message: "Cancelled. Nothing changed.")
            }
            // Verify against bw before saving, then lock again immediately so setup leaves the vault locked.
            _ = try cli.unlock(password: password)
            defer { cli.lock() }
            try store.write(password)
            output("Verified with Bitwarden and saved in Cantrip's Keychain (service \"\(BitwardenMasterPasswordKeychain.service)\", signed ACL).")
            output("The vault is locked again; Cantrip will unlock Bitwarden MCP on demand after you approve each vault call.")
            return 0

        case "clear":
            guard rest.isEmpty else { throw Failure(message: usage, code: 2) }
            try store.delete()
            locateCLI()?.lock()
            output("Removed the Bitwarden master password from Cantrip's Keychain (service \"\(BitwardenMasterPasswordKeychain.service)\") and locked the Bitwarden CLI.")
            return 0

        case "help", "-h", "--help":
            output(usage)
            return 0

        default:
            throw Failure(message: usage, code: 2)
        }
    }
}
