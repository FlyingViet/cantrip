import CryptoKit
import Foundation

/// Normalizes volatile runtime details (timestamps, UUIDs, PIDs, hex pointers, temp paths,
/// timing numbers) out of error messages so repeated hits of the same underlying failure produce
/// an identical SHA-256 fingerprint for Stuck-Loop circuit breakers.
enum GoalErrorFingerprint {
    private static let replacements: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"\b\d{4}-\d{2}-\d{2}[t ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:z|[+-]\d{2}:?\d{2})?\b"#, options: [.caseInsensitive]), "<ts>"),
        (try! NSRegularExpression(pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#), "<uuid>"),
        (try! NSRegularExpression(pattern: #"\b0x[0-9a-fA-F]+\b"#), "<hex>"),
        (try! NSRegularExpression(pattern: #"\bpid[=: ]+\d+\b"#, options: [.caseInsensitive]), "pid=<pid>"),
        (try! NSRegularExpression(pattern: #"(?:/var/folders|/tmp|/private/tmp)/[^\s:'"]+"#), "<tmp>"),
        (try! NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\s*(?:ms|sec|secs|seconds|s)\b"#, options: [.caseInsensitive]), "<dur>"),
        (try! NSRegularExpression(pattern: #":\d+:\d+\b"#), ":<loc>"),
    ]

    static func normalize(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return "" }
        for (regex, token) in replacements {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: token)
        }
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(512))
    }

    static func fingerprint(_ raw: String) -> String {
        let normalized = normalize(raw)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Machine-checkable exit condition attached to a `GoalMilestone`.
struct GoalPredicate: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        /// Runs a validated executable + argv (never a shell string) and checks its exit code.
        case commandExit
        /// Reads a JSON file (or validated command JSON stdout) and checks a dot-path field.
        case jsonMetric
        /// Passes once the linked Cantrip Home handoff settles cleanly with `.completed`.
        case handoffComplete
        /// Passes once the linked `cantrip schedule wait` waiter finishes with expected exit code.
        case waiterComplete
    }

    enum MetricOperator: String, Codable, Equatable, Sendable {
        case eq, ne, gt, gte, lt, lte, contains, exists
    }

    let id: String
    let kind: Kind
    var label: String

    // `.commandExit` and optional command-backed `.jsonMetric`
    var executable: String?
    var arguments: [String]?
    var workdir: String?
    var expectedExitCode: Int?
    var timeoutSeconds: Int?

    // `.jsonMetric`
    var jsonPath: String?
    var fieldPath: String?
    var op: MetricOperator?
    var expectedNumber: Double?
    var expectedString: String?
    var expectedBool: Bool?

    // `.handoffComplete` / `.waiterComplete`
    var delegationID: UUID?
    var waiterID: UUID?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "kind": kind.rawValue,
            "label": label,
        ]
        if let executable { obj["executable"] = executable }
        if let arguments { obj["arguments"] = arguments }
        if let workdir { obj["workdir"] = workdir }
        if let expectedExitCode { obj["expectedExitCode"] = expectedExitCode }
        if let timeoutSeconds { obj["timeoutSeconds"] = timeoutSeconds }
        if let jsonPath { obj["jsonPath"] = jsonPath }
        if let fieldPath { obj["fieldPath"] = fieldPath }
        if let op { obj["op"] = op.rawValue }
        if let expectedNumber { obj["expectedNumber"] = expectedNumber }
        if let expectedString { obj["expectedString"] = expectedString }
        if let expectedBool { obj["expectedBool"] = expectedBool }
        if let delegationID { obj["delegationID"] = delegationID.uuidString }
        if let waiterID { obj["waiterID"] = waiterID.uuidString }
        return obj
    }
}

struct GoalPredicateResult: Codable, Equatable, Sendable {
    let predicateID: String
    let passed: Bool
    let summary: String
    var observedValue: String?
    var errorFingerprint: String?
    let checkedAt: Date

    var json: [String: Any] {
        var obj: [String: Any] = [
            "predicateID": predicateID,
            "passed": passed,
            "summary": summary,
            "checkedAt": checkedAt.timeIntervalSince1970,
        ]
        if let observedValue { obj["observedValue"] = observedValue }
        if let errorFingerprint { obj["errorFingerprint"] = errorFingerprint }
        return obj
    }
}

/// Runtime context supplied when evaluating milestone exit predicates.
struct GoalPredicateContext {
    struct HandoffSnapshot: Sendable {
        let status: CantripHomeDelegation.Status
        let outcome: String?
        let error: String?
        /// Why one that completed isn't done yet (`CantripHandoffRelease`).
        var held: String? = nil
    }

    struct WaiterSnapshot: Sendable {
        let finished: Bool
        let exitCode: Int?
        let summary: String?
    }

    struct CommandResult: Sendable {
        let exitCode: Int
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    var now: @MainActor () -> Date = { Date() }
    var lookupHandoff: @MainActor (UUID) -> HandoffSnapshot? = { _ in nil }
    var lookupWaiter: @MainActor (UUID) -> WaiterSnapshot? = { _ in nil }
    var runCommand: @Sendable (_ executable: String, _ arguments: [String], _ workdir: String?, _ timeoutSeconds: Int) async -> CommandResult
        = { await GoalPredicateEvaluator.defaultRunCommand(executable: $0, arguments: $1, workdir: $2, timeoutSeconds: $3) }
}

/// Evaluates deterministic milestone exit predicates safely without bypassing Cantrip's command
/// policy or permitting arbitrary shell injection.
enum GoalPredicateEvaluator {
    static let maximumOutputBytes = 64 * 1024
    static let maximumTimeoutSeconds = 120

    /// Explicit allowlist of read-only / build-verification executables permitted for automated
    /// `commandExit` / command-backed `jsonMetric` predicates (never shells, interpreters, or
    /// system/network mutators).
    private static let allowedBasenames: Set<String> = [
        "true", "false", "test", "[",
        "swift", "xcodebuild", "make", "npm", "pytest", "cargo", "go", "ctest",
        "git", "jq", "stat", "cmp", "diff",
    ]

    /// Directories holding Cantrip's own cache, credentials, policy, and transcripts.
    static func forbiddenStateRoots() -> [String] {
        var roots = [CantripPaths.cache.standardizedFileURL.resolvingSymlinksInPath().path]
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            roots.append(appSupport.appendingPathComponent("Cantrip", isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath().path)
        }
        return roots
    }

    static func canonicalPath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else {
            throw CantripHomeError(400, "Path must be non-empty and contain no NUL bytes.")
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw CantripHomeError(400, "Path must be an absolute path.")
        }
        guard !expanded.split(separator: "/").contains("..") else {
            throw CantripHomeError(400, "Path must not contain '..' traversal segments.")
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Child-tab git worktrees live under `~/.cache/Cantrip/worktrees/<UUID>` and are legitimate
    /// repository workspaces for pre-merge gates, predicates, and telemetry. The parent `worktrees`
    /// directory itself is NOT exempt (only concrete worktree subdirectories inside it), and any
    /// nested `.cache/Cantrip` / `Application Support/Cantrip` or symlink escape remains blocked.
    static func allowedWorktreesRoot() -> String {
        CantripPaths.cache("worktrees", isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isInsideAllowedWorktree(_ canonicalPath: String) -> Bool {
        let root = allowedWorktreesRoot()
        guard canonicalPath.hasPrefix(root + "/") else { return false }
        let suffix = String(canonicalPath.dropFirst(root.count + 1))
        guard !suffix.isEmpty,
              !suffix.contains(".cache/Cantrip"),
              !suffix.contains("Application Support/Cantrip") else { return false }
        return true
    }

    static func assertNotInCantripState(_ canonicalPath: String, label: String) throws {
        if isInsideAllowedWorktree(canonicalPath) {
            return
        }
        for root in forbiddenStateRoots() {
            if canonicalPath == root || canonicalPath.hasPrefix(root + "/") {
                throw CantripHomeError(403, "\(label) cannot reference Cantrip's internal state folder.")
            }
        }
        if canonicalPath.contains(".cache/Cantrip") || canonicalPath.contains("Application Support/Cantrip") {
            throw CantripHomeError(403, "\(label) cannot reference Cantrip's internal state folder.")
        }
    }

    /// Trusted system/developer executable prefixes; prevents basename spoofing via `/tmp/evil/true`
    /// or worktree-local scripts masquerading as allowlisted tool names.
    private static let trustedExecutablePrefixes: [String] = [
        "/usr/bin/",
        "/bin/",
        "/opt/homebrew/bin/",
        "/opt/homebrew/opt/",
        "/usr/local/bin/",
        "/Applications/Xcode",
        "/Library/Developer/CommandLineTools/",
    ]

    static func validateExecutable(_ rawPath: String, arguments: [String], workdir: String? = nil) throws -> String {
        let canonicalExe = try canonicalPath(rawPath)
        try assertNotInCantripState(canonicalExe, label: "Predicate executable")
        guard trustedExecutablePrefixes.contains(where: { canonicalExe.hasPrefix($0) }) else {
            throw CantripHomeError(403, "Executable '\(canonicalExe)' is outside trusted system tool paths.")
        }
        let base = URL(fileURLWithPath: canonicalExe).lastPathComponent.lowercased()
        guard allowedBasenames.contains(base) else {
            throw CantripHomeError(403, "Predicate executable '\(base)' is not in the permitted verification allowlist.")
        }
        var canonicalWorkdir = FileManager.default.homeDirectoryForCurrentUser.path
        if let workdir, !workdir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            canonicalWorkdir = try canonicalPath(workdir)
            try assertNotInCantripState(canonicalWorkdir, label: "Predicate workdir")
        }
        var pathArgs: [String] = [canonicalExe, canonicalWorkdir]
        for arg in arguments {
            guard !arg.contains("\0") else {
                throw CantripHomeError(400, "Predicate argument contains invalid NUL byte.")
            }
            if arg.hasPrefix("/") || arg.hasPrefix("~") {
                let resolved = try canonicalPath(arg)
                try assertNotInCantripState(resolved, label: "Predicate argument")
                pathArgs.append(resolved)
            } else if arg.contains(".cache/Cantrip") || arg.contains("Application Support/Cantrip") {
                throw CantripHomeError(403, "Predicate arguments cannot reference Cantrip's internal state folder.")
            }
        }
        // Consult AgentPolicyGate before permitting any automated predicate command so Goals
        // never bypass Cantrip's host policy or approval rules.
        let rendered = ([canonicalExe] + arguments).joined(separator: " ")
        let request = CantripHomeActionRequest(kind: .shell, command: rendered, paths: pathArgs)
        let outcome = AgentPolicyGate.decide(
            request,
            guardrail: .unattended,
            approval: .ask,
            label: "Goal predicate",
            workdir: canonicalWorkdir
        )
        switch outcome {
        case .deny(let reason, _):
            throw CantripHomeError(403, "Goal predicate denied by Cantrip policy: \(reason)")
        case .ask(let title, _, _, _, _):
            throw CantripHomeError(403, "Goal predicate requires interactive approval (\(title)) and cannot auto-execute.")
        case .allow, .prompt:
            break
        }
        return canonicalExe
    }

    static func validate(_ predicate: GoalPredicate, allowCommandExecution: Bool = true) throws {
        guard !predicate.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              predicate.id.count <= 64 else {
            throw CantripHomeError(400, "Each predicate needs an id (1-64 chars).")
        }
        guard !predicate.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              predicate.label.count <= 160 else {
            throw CantripHomeError(400, "Each predicate needs a short label (1-160 chars).")
        }
        switch predicate.kind {
        case .commandExit:
            guard allowCommandExecution else {
                throw CantripHomeError(403, "Model-emitted cantrip-goal blocks cannot attach executable commandExit predicates; use handoffComplete, waiterComplete, or file-backed jsonMetric.")
            }
            guard let exe = predicate.executable else {
                throw CantripHomeError(400, "commandExit predicate '\(predicate.id)' requires an absolute executable path.")
            }
            _ = try validateExecutable(exe, arguments: predicate.arguments ?? [], workdir: predicate.workdir)
        case .jsonMetric:
            guard let field = predicate.fieldPath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !field.isEmpty else {
                throw CantripHomeError(400, "jsonMetric predicate '\(predicate.id)' requires fieldPath.")
            }
            let hasFile = predicate.jsonPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            let hasExe = predicate.executable?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            guard hasFile || hasExe else {
                throw CantripHomeError(400, "jsonMetric predicate '\(predicate.id)' requires jsonPath or executable.")
            }
            if let file = predicate.jsonPath, !file.isEmpty {
                let canonicalFile = try canonicalPath(file)
                try assertNotInCantripState(canonicalFile, label: "jsonPath")
            }
            if let exe = predicate.executable, !exe.isEmpty {
                guard allowCommandExecution else {
                    throw CantripHomeError(403, "Model-emitted cantrip-goal blocks cannot attach command-backed jsonMetric predicates; use jsonPath instead.")
                }
                _ = try validateExecutable(exe, arguments: predicate.arguments ?? [], workdir: predicate.workdir)
            }
            let op = predicate.op ?? .exists
            if [.gt, .gte, .lt, .lte].contains(op), predicate.expectedNumber == nil {
                throw CantripHomeError(400, "jsonMetric predicate '\(predicate.id)' with operator '\(op.rawValue)' requires expectedNumber.")
            }
            if op == .contains, predicate.expectedString == nil {
                throw CantripHomeError(400, "jsonMetric predicate '\(predicate.id)' with operator 'contains' requires expectedString.")
            }
        case .handoffComplete, .waiterComplete:
            break
        }
    }

    @MainActor
    static func evaluate(
        _ predicate: GoalPredicate,
        milestoneDelegationID: UUID?,
        milestoneWaiterID: UUID?,
        context: GoalPredicateContext
    ) async -> GoalPredicateResult {
        let checkedAt = context.now()
        switch predicate.kind {
        case .commandExit:
            guard let rawExe = predicate.executable else {
                return failure(predicate.id, "Missing executable path.", checkedAt: checkedAt)
            }
            let args = predicate.arguments ?? []
            do {
                let exe = try validateExecutable(rawExe, arguments: args, workdir: predicate.workdir)
                let validWorkdir = try predicate.workdir.flatMap { $0.isEmpty ? nil : try canonicalPath($0) }
                let timeout = min(max(predicate.timeoutSeconds ?? 30, 1), maximumTimeoutSeconds)
                let result = await context.runCommand(exe, args, validWorkdir, timeout)
                let expected = predicate.expectedExitCode ?? 0
                if result.timedOut {
                    let msg = "Command timed out after \(timeout)s."
                    return failure(predicate.id, msg, observed: "timeout", checkedAt: checkedAt)
                }
                if result.exitCode == expected {
                    return GoalPredicateResult(
                        predicateID: predicate.id,
                        passed: true,
                        summary: "Exited with \(result.exitCode).",
                        observedValue: String(result.exitCode),
                        errorFingerprint: nil,
                        checkedAt: checkedAt
                    )
                }
                let stderrText = String(decoding: result.stderr.prefix(2_048), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let stdoutText = String(decoding: result.stdout.prefix(2_048), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = !stderrText.isEmpty ? stderrText : stdoutText
                let detail = snippet.isEmpty
                    ? "Exited with \(result.exitCode) (expected \(expected))."
                    : "Exited with \(result.exitCode) (expected \(expected)): \(snippet.prefix(280))"
                return failure(predicate.id, detail, observed: String(result.exitCode),
                               fingerprintSource: "exit:\(result.exitCode) \(snippet)", checkedAt: checkedAt)
            } catch {
                return failure(predicate.id, error.localizedDescription, checkedAt: checkedAt)
            }

        case .jsonMetric:
            let data: Data
            if let exe = predicate.executable, !exe.isEmpty {
                do {
                    let validExe = try validateExecutable(exe, arguments: predicate.arguments ?? [], workdir: predicate.workdir)
                    let validWorkdir = try predicate.workdir.flatMap { $0.isEmpty ? nil : try canonicalPath($0) }
                    let timeout = min(max(predicate.timeoutSeconds ?? 30, 1), maximumTimeoutSeconds)
                    let result = await context.runCommand(validExe, predicate.arguments ?? [], validWorkdir, timeout)
                    guard !result.timedOut else {
                        return failure(predicate.id, "Metric command timed out after \(timeout)s.", checkedAt: checkedAt)
                    }
                    guard result.exitCode == 0 else {
                        let err = String(decoding: result.stderr.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        return failure(predicate.id, "Metric command exited with \(result.exitCode): \(err)",
                                       fingerprintSource: "metric-exit:\(result.exitCode) \(err)", checkedAt: checkedAt)
                    }
                    data = result.stdout
                } catch {
                    return failure(predicate.id, error.localizedDescription, checkedAt: checkedAt)
                }
            } else if let path = predicate.jsonPath, !path.isEmpty {
                do {
                    let canonicalFile = try canonicalPath(path)
                    try assertNotInCantripState(canonicalFile, label: "jsonPath")
                    let url = URL(fileURLWithPath: canonicalFile)
                    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                    if let size = attrs[.size] as? Int, size > 2_000_000 {
                        return failure(predicate.id, "JSON metric file exceeds 2 MB limit.", checkedAt: checkedAt)
                    }
                    data = try Data(contentsOf: url)
                } catch {
                    return failure(predicate.id, "Could not read JSON file: \(error.localizedDescription)", checkedAt: checkedAt)
                }
            } else {
                return failure(predicate.id, "jsonMetric requires jsonPath or executable.", checkedAt: checkedAt)
            }
            return evaluateJSONMetric(predicate, data: data, checkedAt: checkedAt)

        case .handoffComplete:
            guard let id = predicate.delegationID ?? milestoneDelegationID else {
                return failure(predicate.id, "No linked handoff yet.", observed: "unlinked", checkedAt: checkedAt)
            }
            guard let snapshot = context.lookupHandoff(id) else {
                return failure(predicate.id, "Linked handoff \(id.uuidString.prefix(8)) not found.", checkedAt: checkedAt)
            }
            switch snapshot.status {
            case .completed where snapshot.held != nil:
                // Like one still running: no attempt is charged, and a later check that finds it done passes it.
                return GoalPredicateResult(predicateID: predicate.id, passed: false, summary: snapshot.held ?? "",
                                           observedValue: "held", errorFingerprint: nil, checkedAt: checkedAt)
            case .completed:
                return GoalPredicateResult(
                    predicateID: predicate.id,
                    passed: true,
                    summary: snapshot.outcome ?? "Handoff completed.",
                    observedValue: "completed",
                    errorFingerprint: nil,
                    checkedAt: checkedAt
                )
            case .queued, .running:
                return GoalPredicateResult(
                    predicateID: predicate.id,
                    passed: false,
                    summary: "Handoff is still \(snapshot.status.rawValue).",
                    observedValue: snapshot.status.rawValue,
                    errorFingerprint: nil,
                    checkedAt: checkedAt
                )
            case .failed, .cancelled:
                let detail = snapshot.error ?? snapshot.outcome ?? "Handoff \(snapshot.status.rawValue)."
                return failure(predicate.id, detail, observed: snapshot.status.rawValue, checkedAt: checkedAt)
            }

        case .waiterComplete:
            guard let id = predicate.waiterID ?? milestoneWaiterID else {
                return failure(predicate.id, "No linked waiter yet.", observed: "unlinked", checkedAt: checkedAt)
            }
            guard let snapshot = context.lookupWaiter(id) else {
                return failure(predicate.id, "Linked waiter \(id.uuidString.prefix(8)) not found.", checkedAt: checkedAt)
            }
            guard snapshot.finished else {
                return GoalPredicateResult(
                    predicateID: predicate.id,
                    passed: false,
                    summary: "Waiter is still running.",
                    observedValue: "running",
                    errorFingerprint: nil,
                    checkedAt: checkedAt
                )
            }
            let expected = predicate.expectedExitCode ?? 0
            if let code = snapshot.exitCode, code == expected {
                return GoalPredicateResult(
                    predicateID: predicate.id,
                    passed: true,
                    summary: snapshot.summary ?? "Waiter exited with status \(code).",
                    observedValue: String(code),
                    errorFingerprint: nil,
                    checkedAt: checkedAt
                )
            }
            let observed = snapshot.exitCode.map(String.init) ?? "unknown"
            let detail = snapshot.summary ?? "Waiter exited with \(observed) (expected \(expected))."
            return failure(predicate.id, detail, observed: observed, checkedAt: checkedAt)
        }
    }

    private static func evaluateJSONMetric(
        _ predicate: GoalPredicate,
        data: Data,
        checkedAt: Date
    ) -> GoalPredicateResult {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            return failure(predicate.id, "Invalid JSON payload.", checkedAt: checkedAt)
        }
        let path = (predicate.fieldPath ?? "").split(separator: ".").map(String.init)
        let resolved = lookupField(in: root, path: path)
        let op = predicate.op ?? .exists

        if op == .exists {
            let exists = resolved != nil && !(resolved is NSNull)
            return GoalPredicateResult(
                predicateID: predicate.id,
                passed: exists,
                summary: exists ? "Field '\(predicate.fieldPath ?? "")' exists." : "Field '\(predicate.fieldPath ?? "")' is missing.",
                observedValue: resolved.map { String(describing: $0) },
                errorFingerprint: exists ? nil : GoalErrorFingerprint.fingerprint("missing:\(predicate.fieldPath ?? "")"),
                checkedAt: checkedAt
            )
        }
        guard let value = resolved, !(value is NSNull) else {
            return failure(predicate.id, "Field '\(predicate.fieldPath ?? "")' was missing or null.", checkedAt: checkedAt)
        }
        let observedText = stringify(value)

        if let expectedNum = predicate.expectedNumber, let actualNum = numericValue(value) {
            let ok: Bool = switch op {
            case .eq: abs(actualNum - expectedNum) <= 1e-9
            case .ne: abs(actualNum - expectedNum) > 1e-9
            case .gt: actualNum > expectedNum
            case .gte: actualNum >= expectedNum
            case .lt: actualNum < expectedNum
            case .lte: actualNum <= expectedNum
            case .contains: observedText.contains(String(expectedNum))
            case .exists: true
            }
            let summary = "\(predicate.fieldPath ?? "") = \(observedText) (\(op.rawValue) \(expectedNum))"
            return GoalPredicateResult(
                predicateID: predicate.id,
                passed: ok,
                summary: ok ? summary : "Threshold failed: \(summary)",
                observedValue: observedText,
                errorFingerprint: ok ? nil : GoalErrorFingerprint.fingerprint("metric:\(predicate.fieldPath ?? ""):\(op.rawValue):\(expectedNum)"),
                checkedAt: checkedAt
            )
        }

        if let expectedBool = predicate.expectedBool, let actualBool = boolValue(value) {
            let ok: Bool = switch op {
            case .eq: actualBool == expectedBool
            case .ne: actualBool != expectedBool
            default: false
            }
            let summary = "\(predicate.fieldPath ?? "") = \(actualBool) (\(op.rawValue) \(expectedBool))"
            return GoalPredicateResult(
                predicateID: predicate.id,
                passed: ok,
                summary: ok ? summary : "Boolean check failed: \(summary)",
                observedValue: String(actualBool),
                errorFingerprint: ok ? nil : GoalErrorFingerprint.fingerprint("bool:\(predicate.fieldPath ?? ""):\(actualBool)"),
                checkedAt: checkedAt
            )
        }

        if let expectedStr = predicate.expectedString {
            let ok: Bool = switch op {
            case .eq: observedText == expectedStr
            case .ne: observedText != expectedStr
            case .contains: observedText.localizedCaseInsensitiveContains(expectedStr)
            default: false
            }
            let summary = "\(predicate.fieldPath ?? "") = \"\(observedText)\" (\(op.rawValue) \"\(expectedStr)\")"
            return GoalPredicateResult(
                predicateID: predicate.id,
                passed: ok,
                summary: ok ? summary : "String check failed: \(summary)",
                observedValue: observedText,
                errorFingerprint: ok ? nil : GoalErrorFingerprint.fingerprint("str:\(predicate.fieldPath ?? ""):\(observedText)"),
                checkedAt: checkedAt
            )
        }

        return failure(predicate.id, "Observed '\(observedText)' did not match expected type for '\(op.rawValue)'.",
                       observed: observedText, checkedAt: checkedAt)
    }

    private static func lookupField(in object: Any, path: [String]) -> Any? {
        var current: Any? = object
        for key in path {
            if let dict = current as? [String: Any] {
                current = dict[key]
            } else if let array = current as? [Any], let index = Int(key), array.indices.contains(index) {
                current = array[index]
            } else {
                return nil
            }
        }
        return current
    }

    private static func boolValue(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        return CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : nil
    }

    private static func numericValue(_ value: Any) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private static func stringify(_ value: Any) -> String {
        if let str = value as? String { return str }
        if let b = boolValue(value) { return b ? "true" : "false" }
        if let num = numericValue(value) {
            return num.rounded() == num ? String(Int64(num)) : String(num)
        }
        return String(describing: value)
    }

    private static func failure(
        _ id: String,
        _ summary: String,
        observed: String? = nil,
        fingerprintSource: String? = nil,
        checkedAt: Date
    ) -> GoalPredicateResult {
        GoalPredicateResult(
            predicateID: id,
            passed: false,
            summary: summary,
            observedValue: observed,
            errorFingerprint: GoalErrorFingerprint.fingerprint(fingerprintSource ?? summary),
            checkedAt: checkedAt
        )
    }

    /// Minimal scrubbed subprocess environment so verification gates and predicates never inherit
    /// host secret tokens or private credentials from the Cantrip process environment.
    static func scrubbedCommandEnvironment() -> [String: String] {
        let parentEnv = ProcessInfo.processInfo.environment
        let home = parentEnv["HOME"] ?? NSHomeDirectory()
        var safeEnv: [String: String] = [
            "PATH": ToolPath.value(inherited: parentEnv["PATH"], home: home),
            "HOME": home,
            "LANG": parentEnv["LANG"] ?? "en_US.UTF-8",
            "TMPDIR": parentEnv["TMPDIR"] ?? NSTemporaryDirectory(),
            "PYTHONDONTWRITEBYTECODE": "1",
        ]
        if let devDir = parentEnv["DEVELOPER_DIR"] { safeEnv["DEVELOPER_DIR"] = devDir }
        if let user = parentEnv["USER"] { safeEnv["USER"] = user }
        return safeEnv
    }

    static func defaultRunCommand(
        executable: String,
        arguments: [String],
        workdir: String?,
        timeoutSeconds: Int
    ) async -> GoalPredicateContext.CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.environment = scrubbedCommandEnvironment()
                if let workdir, !workdir.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: workdir)
                }
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                var timedOut = false
                let lock = NSLock()
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + .seconds(timeoutSeconds))
                timer.setEventHandler {
                    lock.lock()
                    timedOut = true
                    lock.unlock()
                    if process.isRunning {
                        process.terminate()
                        let pid = process.processIdentifier
                        // check:allow-timer: bounded SIGKILL escalation after SIGTERM timeout
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                            if process.isRunning, pid > 1 { _ = Darwin.kill(pid, SIGKILL) }
                        }
                    }
                }
                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: .init(
                        exitCode: 127,
                        stdout: Data(),
                        stderr: Data(error.localizedDescription.utf8),
                        timedOut: false
                    ))
                    return
                }
                HostCommands.started(process)
                defer { HostCommands.ended(process) }
                timer.resume()

                var stdoutData = Data()
                var stderrData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    stdoutData = readBounded(outPipe.fileHandleForReading, limit: maximumOutputBytes)
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    stderrData = readBounded(errPipe.fileHandleForReading, limit: maximumOutputBytes)
                    group.leave()
                }
                process.waitUntilExit()
                timer.cancel()
                group.wait()

                lock.lock()
                let didTimeout = timedOut
                lock.unlock()
                continuation.resume(returning: .init(
                    exitCode: Int(process.terminationStatus),
                    stdout: stdoutData,
                    stderr: stderrData,
                    timedOut: didTimeout
                ))
            }
        }
    }

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var result = Data()
        while true {
            let chunk = handle.readData(ofLength: 4096)
            if chunk.isEmpty { break }
            // Keep draining the pipe past `limit` so noisy children never deadlock on a full pipe.
            if result.count < limit {
                result.append(chunk.prefix(limit - result.count))
            }
        }
        return result
    }
}
