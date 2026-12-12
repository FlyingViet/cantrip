import CryptoKit
import Darwin
import Foundation

// MARK: - Zero-Exposure Bitwarden Secret Injection (`cantrip secret run --bitwarden ITEM`)

/// Spec for a single approval-gated Bitwarden secret execution.
struct BitwardenSecretRunPlan: Equatable {
    var itemQuery: String
    var requestedFields: [String] = []
    var envPrefix: String = ""
    var fileBindings: [(variable: String, field: String?)] = []
    var command: [String]

    /// Parses arguments following `cantrip secret run` when `--bitwarden` is present.
    static func parse(_ arguments: [String]) throws -> BitwardenSecretRunPlan? {
        guard arguments.contains("--bitwarden") else { return nil }
        guard let split = arguments.firstIndex(of: "--") else {
            throw SecretRunPlan.Failure(message: "Put `--` before the command: cantrip secret run --bitwarden ITEM -- COMMAND [ARGS...]")
        }
        let before = Array(arguments[..<split])
        let command = Array(arguments[(split + 1)...])
        guard !command.isEmpty else {
            throw SecretRunPlan.Failure(message: "Give a command to run after `--`.")
        }
        var itemQuery: String?
        var fields: [String] = []
        var prefix = ""
        var fileBindings: [(variable: String, field: String?)] = []
        var i = 0
        while i < before.count {
            let arg = before[i]
            switch arg {
            case "--bitwarden":
                i += 1
                guard i < before.count, !before[i].isEmpty else {
                    throw SecretRunPlan.Failure(message: "--bitwarden needs an item name or UUID.")
                }
                itemQuery = before[i]
            case "--field":
                i += 1
                guard i < before.count, !before[i].isEmpty else {
                    throw SecretRunPlan.Failure(message: "--field needs a field name.")
                }
                fields.append(before[i])
            case "--prefix":
                i += 1
                guard i < before.count else {
                    throw SecretRunPlan.Failure(message: "--prefix needs a variable prefix.")
                }
                prefix = before[i]
            case "--file":
                i += 1
                guard i < before.count, let eq = before[i].firstIndex(of: "=") else {
                    throw SecretRunPlan.Failure(message: "--file needs VAR or VAR=FIELD.")
                }
                let v = String(before[i][..<eq]).trimmingCharacters(in: .whitespaces)
                let f = String(before[i][before[i].index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                guard !v.isEmpty else { throw SecretRunPlan.Failure(message: "--file variable name is empty.") }
                fileBindings.append((v, f.isEmpty ? nil : f))
            default:
                throw SecretRunPlan.Failure(message: "Unknown option “\(arg)” for `--bitwarden` mode.")
            }
            i += 1
        }
        guard let itemQuery, !itemQuery.isEmpty else {
            throw SecretRunPlan.Failure(message: "--bitwarden requires an item name or ID.")
        }
        return BitwardenSecretRunPlan(
            itemQuery: itemQuery,
            requestedFields: fields,
            envPrefix: prefix,
            fileBindings: fileBindings,
            command: command
        )
    }

    static func == (lhs: BitwardenSecretRunPlan, rhs: BitwardenSecretRunPlan) -> Bool {
        lhs.itemQuery == rhs.itemQuery
            && lhs.requestedFields == rhs.requestedFields
            && lhs.envPrefix == rhs.envPrefix
            && lhs.command == rhs.command
            && lhs.fileBindings.count == rhs.fileBindings.count
            && zip(lhs.fileBindings, rhs.fileBindings).allSatisfy { $0.variable == $1.variable && $0.field == $1.field }
    }
}

/// Approval request bound to the exact item, fields, executable hash, argv, and cwd.
struct BitwardenRunApprovalContext: Equatable {
    let itemName: String
    let fields: [String]
    let executablePath: String
    let executableSHA256: String
    let arguments: [String]
    let workingDirectory: String
    let deliveryMode: String
    let approvalDigest: String

    static func build(
        plan: BitwardenSecretRunPlan,
        executablePath: String,
        executableSHA256: String,
        workingDirectory: String
    ) -> BitwardenRunApprovalContext {
        let mode = plan.fileBindings.isEmpty ? "env" : "env+temp_file"
        var hasher = SHA256()
        func feed(_ k: String, _ v: String) {
            let kb = Array(k.utf8), vb = Array(v.utf8)
            var kl = UInt32(kb.count).bigEndian, vl = UInt32(vb.count).bigEndian
            withUnsafeBytes(of: &kl) { hasher.update(bufferPointer: $0) }; hasher.update(data: kb)
            withUnsafeBytes(of: &vl) { hasher.update(bufferPointer: $0) }; hasher.update(data: vb)
        }
        feed("domain", "cantrip.bitwarden-secret-run.v1")
        feed("item", plan.itemQuery)
        feed("fields", plan.requestedFields.sorted().joined(separator: ","))
        feed("execPath", executablePath)
        feed("execSHA256", executableSHA256)
        feed("argv", plan.command.joined(separator: "\0"))
        feed("cwd", workingDirectory)
        feed("mode", mode)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return BitwardenRunApprovalContext(
            itemName: plan.itemQuery,
            fields: plan.requestedFields,
            executablePath: executablePath,
            executableSHA256: executableSHA256,
            arguments: Array(plan.command.dropFirst()),
            workingDirectory: workingDirectory,
            deliveryMode: mode,
            approvalDigest: digest
        )
    }
}

/// Serializes Bitwarden vault access across processes and performs startup recovery if a previous run died mid-unlock.
enum BitwardenVaultGuard {
    static var lockFileURL: URL {
        CantripPaths.cache
            .appendingPathComponent("secrets", isDirectory: true)
            .appendingPathComponent("bitwarden.lock")
    }

    static var tempRootURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-bw-secrets", isDirectory: true)
    }

    /// Acquires an exclusive process lock around Bitwarden vault operations.
    static func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        let dir = lockFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(lockFileURL.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else {
            throw SecretCLI.Failure(message: "Could not open Bitwarden vault lock file.")
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }
        guard flock(fd, LOCK_EX) == 0 else {
            throw SecretCLI.Failure(message: "Could not acquire Bitwarden vault lock.")
        }
        return try body()
    }

    /// Cleans up orphaned secret temp files and ensures Bitwarden is locked after a crash or SIGKILL.
    static func recoverOnStartup(bitwarden: BitwardenCLI? = nil) {
        if FileManager.default.fileExists(atPath: tempRootURL.path) {
            try? FileManager.default.removeItem(at: tempRootURL)
        }
        if let bw = bitwarden ?? BitwardenCLI.locate().map(BitwardenCLI.live) {
            _ = try? bw.lockChecked()
        }
    }
}

/// Zero-exposure Bitwarden broker: requires explicit per-run human approval, injects credentials directly into
/// a scrubbed child process environment or 0600 O_EXCL|O_NOFOLLOW temp file, masks all-length secret values
/// in stdout/stderr, and verifies `bw lock` unconditionally on exit.
enum SecretBitwardenBroker {
    static let strippedChildEnvKeys: Set<String> = [
        "CANTRIP_BW_MASTER_PASSWORD", "BW_SESSION",
        "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
        "LD_PRELOAD", "LD_LIBRARY_PATH", "NODE_OPTIONS", "PYTHONSTARTUP", "BASH_ENV", "ENV",
    ]

    typealias ApprovalHandler = (BitwardenRunApprovalContext) throws -> Bool
    typealias PasswordProvider = (String) throws -> String?
    typealias ChildExecutor = (_ executable: String, _ arguments: [String], _ environment: [String: String], _ masker: inout SecretMasker) throws -> Int32

    static func defaultApprovalPrompt(_ context: BitwardenRunApprovalContext) throws -> Bool {
        let fieldsLabel = context.fields.isEmpty ? "all fields" : context.fields.joined(separator: ", ")
        let argsSummary = context.arguments.isEmpty ? "(no args)" : context.arguments.joined(separator: " ")
        let message = """
        Allow one-time Bitwarden secret injection?

        Item: \(context.itemName) (\(fieldsLabel))
        Command: \(URL(fileURLWithPath: context.executablePath).lastPathComponent) \(String(argsSummary.prefix(120)))
        Binary SHA-256: \(String(context.executableSHA256.prefix(16)))…
        Directory: \(context.workingDirectory)
        Delivery: \(context.deliveryMode)

        Secret values are injected directly into the process environment, output is masked, and Bitwarden relocks immediately on exit.
        """
        let script = """
        on run argv
            set msg to item 1 of argv
            activate
            set choice to button returned of (display dialog msg with title "Cantrip — Approve Bitwarden Secret Run" buttons {"Cancel", "Approve & Run"} default button "Cancel" cancel button "Cancel" with icon caution giving up after 120)
            return choice
        end run
        """
        let result = try ProcessRunner.run("/usr/bin/osascript", ["-", message], input: Data(script.utf8),
                                           errorOutput: .capture, timeout: 150)
        guard result.succeeded else { return false }
        return result.text == "Approve & Run"
    }

    static func run(
        _ plan: BitwardenSecretRunPlan,
        bitwarden: BitwardenCLI,
        approve: ApprovalHandler = defaultApprovalPrompt,
        passwordProvider: PasswordProvider = { reason in try SecretPasswordDialog.ask(reason: reason) },
        executeChild: ChildExecutor = runMaskedChild
    ) throws -> Int32 {
        let execPath = try resolveExecutable(plan.command[0])
        let verifiedExec = try readAndHashExecutable(execPath)
        let cwd = FileManager.default.currentDirectoryPath
        let context = BitwardenRunApprovalContext.build(
            plan: plan,
            executablePath: execPath,
            executableSHA256: verifiedExec.sha256,
            workingDirectory: cwd
        )

        // 1. Explicit per-run human approval (fails closed if denied or non-interactive).
        guard try approve(context) else {
            throw SecretCLI.Failure(message: "Bitwarden secret run was not approved. Nothing was unlocked or executed.", code: 126)
        }

        // Stage exact hashed executable bytes for non-SIP binaries to defeat post-approval replacement TOCTOU;
        // for SIP-protected system binaries (/usr/bin, /bin, /sbin), revalidate O_NOFOLLOW + inode + SHA-256 right before launch.
        let launchInfo = try prepareVerifiedExecutableForLaunch(path: execPath, verified: verifiedExec)
        defer {
            if let cleanupDir = launchInfo.cleanupDir {
                try? FileManager.default.removeItem(at: cleanupDir)
            }
        }

        // 2. Serialized unlock -> fetch -> scrubbed child execution -> verified lock.
        return try BitwardenVaultGuard.withExclusiveLock {
            guard let password = try passwordProvider("Unlock Bitwarden once to inject “\(plan.itemQuery)” into \(URL(fileURLWithPath: execPath).lastPathComponent).") else {
                throw SecretCLI.Failure(message: "Bitwarden unlock cancelled. Nothing was executed.", code: 126)
            }
            let sessionKey = try bitwarden.unlock(password: password)
            var lockedCleanly = false
            defer {
                if !lockedCleanly {
                    do {
                        try bitwarden.lockChecked()
                    } catch {
                        Log.write("secret-broker: CRITICAL Bitwarden lock verification failed on unwind: \(error.localizedDescription)")
                    }
                }
            }

            let rawItem = try bitwarden.fetchItem(plan.itemQuery, session: sessionKey)
            let extracted = extractSecretValues(from: rawItem, requestedFields: plan.requestedFields)
            guard !extracted.isEmpty else {
                throw SecretCLI.Failure(message: "No secret fields found on Bitwarden item “\(plan.itemQuery)”.")
            }

            // Build scrubbed child environment (master password, BW_SESSION, and loader hooks stripped).
            var childEnv = ProcessInfo.processInfo.environment
            for key in strippedChildEnvKeys { childEnv.removeValue(forKey: key) }

            var maskPairs: [(label: String, value: String)] = []
            for (fieldName, value) in extracted {
                let envKey = sanitizeEnvName(plan.envPrefix + fieldName)
                if !envKey.isEmpty {
                    childEnv[envKey] = value
                }
                maskPairs.append((label: "\(plan.itemQuery).\(fieldName)", value: value))
            }

            // Optional 0600 O_EXCL|O_NOFOLLOW temp files with opaque UUID names.
            var createdFiles: [URL] = []
            defer {
                for url in createdFiles {
                    scrubAndRemoveFile(url)
                }
            }
            if !plan.fileBindings.isEmpty {
                try FileManager.default.createDirectory(
                    at: BitwardenVaultGuard.tempRootURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                for binding in plan.fileBindings {
                    let content: String
                    if let field = binding.field, let specific = extracted[field] {
                        content = specific
                    } else if let notes = extracted["NOTES"] ?? extracted["PASSWORD"] ?? extracted.values.first {
                        content = notes
                    } else {
                        throw SecretCLI.Failure(message: "Requested file field not found on “\(plan.itemQuery)”.")
                    }
                    let fileURL = try writePrivateSecretFile(content: content)
                    createdFiles.append(fileURL)
                    childEnv[binding.variable] = fileURL.path
                }
            }

            var masker = SecretMasker(maskPairs, maskAllLengths: true)
            let exitStatus = try executeChild(launchInfo.executablePath, Array(plan.command.dropFirst()), childEnv, &masker)

            // Verify vault lock succeeded explicitly before returning exit status.
            do {
                try bitwarden.lockChecked()
                lockedCleanly = true
            } catch {
                lockedCleanly = true
                Log.write("secret-broker: CRITICAL Bitwarden lock verification failed: \(error.localizedDescription)")
                throw SecretCLI.Failure(message: "Command finished (exit \(exitStatus)), but Bitwarden lock verification failed: \(error.localizedDescription)")
            }
            return exitStatus
        }
    }

    static func extractSecretValues(from item: [String: Any], requestedFields: [String]) -> [String: String] {
        var all: [String: String] = [:]
        if let login = item["login"] as? [String: Any] {
            if let u = login["username"] as? String, !u.isEmpty { all["USERNAME"] = u }
            if let p = login["password"] as? String, !p.isEmpty { all["PASSWORD"] = p }
            if let t = login["totp"] as? String, !t.isEmpty { all["TOTP"] = t }
        }
        if let notes = item["notes"] as? String, !notes.isEmpty {
            all["NOTES"] = notes
        }
        if let customFields = item["fields"] as? [[String: Any]] {
            for field in customFields {
                if let name = field["name"] as? String, let val = field["value"] as? String, !name.isEmpty, !val.isEmpty {
                    all[name] = val
                }
            }
        }
        guard !requestedFields.isEmpty else { return all }
        var filtered: [String: String] = [:]
        for req in requestedFields {
            if let exact = all[req] {
                filtered[req] = exact
            } else if let matchedKey = all.keys.first(where: { $0.caseInsensitiveCompare(req) == .orderedSame }),
                      let val = all[matchedKey] {
                filtered[req] = val
            }
        }
        return filtered
    }

    private static func sanitizeEnvName(_ raw: String) -> String {
        let mapped = raw.uppercased().map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_")) ? ch : "_"
        }
        return String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    private static func resolveExecutable(_ command: String) throws -> String {
        if command.contains("/") {
            let expanded = (command as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: url.path) else {
                throw SecretCLI.Failure(message: "Executable not found or not executable: \(command)")
            }
            return url.path
        }
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
            .split(separator: ":").map(String.init)
        for dir in paths {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(command).resolvingSymlinksInPath().path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        throw SecretCLI.Failure(message: "Command not found in PATH: \(command)")
    }

    private struct VerifiedExecutable {
        let bytes: Data
        let sha256: String
        let inode: UInt64
    }

    private static func readAndHashExecutable(_ path: String) throws -> VerifiedExecutable {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw SecretCLI.Failure(message: "Executable could not be opened safely (missing or symlink): \(path)") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SecretCLI.Failure(message: "Executable must be a regular file: \(path)")
        }
        let bytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        let sha = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return VerifiedExecutable(bytes: bytes, sha256: sha, inode: st.st_ino)
    }

    private static func prepareVerifiedExecutableForLaunch(
        path: String,
        verified: VerifiedExecutable
    ) throws -> (executablePath: String, cleanupDir: URL?) {
        let isSIPSystemBinary = path.hasPrefix("/usr/bin/") || path.hasPrefix("/bin/") || path.hasPrefix("/sbin/")
        if isSIPSystemBinary {
            let recheck = try readAndHashExecutable(path)
            guard recheck.inode == verified.inode,
                  DefaultActionBrokerExecutor.constantTimeEquals(recheck.sha256, verified.sha256) else {
                throw SecretCLI.Failure(message: "Executable changed between approval and launch; refusing execution.")
            }
            return (path, nil)
        }
        // Non-system executables/scripts are staged from the exact approved bytes into an immutable 0700 copy.
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-bw-exec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staged = stageDir.appendingPathComponent("exec")
        let fd = open(staged.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: stageDir)
            throw SecretCLI.Failure(message: "Failed creating immutable executable staging copy.")
        }
        defer { close(fd) }
        let ok = verified.bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count, offset = 0
            while remaining > 0 {
                let n = write(fd, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                remaining -= n; offset += n
            }
            return true
        }
        guard ok else {
            try? FileManager.default.removeItem(at: stageDir)
            throw SecretCLI.Failure(message: "Failed writing immutable executable staging copy.")
        }
        return (staged.path, stageDir)
    }

    private static func writePrivateSecretFile(content: String) throws -> URL {
        let url = BitwardenVaultGuard.tempRootURL.appendingPathComponent(UUID().uuidString)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw SecretCLI.Failure(message: "Could not securely create private secret file.")
        }
        defer { close(fd) }
        let bytes = Array(content.utf8)
        let ok = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = write(fd, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                remaining -= n
                offset += n
            }
            return true
        }
        guard ok else {
            unlink(url.path)
            throw SecretCLI.Failure(message: "Failed writing private secret file.")
        }
        return url
    }

    private static func scrubAndRemoveFile(_ url: URL) {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 0 {
            let zeros = Data(repeating: 0, count: min(size, 65_536))
            if let handle = try? FileHandle(forWritingTo: url) {
                try? handle.write(contentsOf: zeros)
                try? handle.close()
            }
        }
        unlink(url.path)
    }

    /// Runs child process with concurrent bounded stdout/stderr draining and timeout (prevents pipe deadlocks
    /// that would otherwise hold Bitwarden unlocked indefinitely).
    private static func runMaskedChild(
        executable: String,
        arguments: [String],
        environment: [String: String],
        masker: inout SecretMasker
    ) throws -> Int32 {
        // 2 MiB per stream keeps combined stdout + stderr strictly <= 4 MiB total.
        let result = try ProcessRunner.run(
            executable,
            arguments,
            environment: environment,
            errorOutput: .capture,
            timeout: 120,
            outputLimit: 2 * 1_048_576
        )
        if !result.output.isEmpty {
            FileHandle.standardOutput.write(masker.mask(result.output))
        }
        if !result.errorOutput.isEmpty {
            FileHandle.standardError.write(masker.mask(result.errorOutput))
        }
        if result.timedOut {
            throw SecretCLI.Failure(message: "Command timed out after 120s and was terminated; Bitwarden has been relocked.", code: 124)
        }
        return result.status
    }
}
