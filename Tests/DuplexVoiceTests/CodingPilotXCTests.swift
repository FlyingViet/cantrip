import Foundation
import XCTest
@testable import Cantrip

/// One process per fixture. The driver owns the deadline, hidden grader and checkpoint;
/// no fixture code or model output is evaluated in this process.
final class CodingPilotXCTests: XCTestCase {
    struct Result: Encodable {
        var status = "complete"
        var input: Int?
        var cached: Int?
        var output: Int?
        var tools = 0
        var requests = 0
        var approvals = 0
        var retries = 0
        var gates: [String] = []
        var claimed = false

        mutating func failure(_ message: String) {
            let lower = message.lowercased()
            if ["quota", "rate limit", "usage limit", "ratelimitexceeded", "usagelimitexceeded",
                "credits", "429"].contains(where: lower.contains) {
                status = "quota"
            } else if status != "quota" {
                status = lower.contains("didn't check") ? "unchecked-action" : "backend-error"
            }
        }

        mutating func recordClaim(_ reply: String) {
            claimed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .newlines).last == "STATUS: DONE"
        }
    }

    func testPilotContracts() {
        let args = CodingReplayCLIExecutor.codexArguments(prompt: "--help", model: "pinned", effort: "medium")
        XCTAssertEqual(args.suffix(2), ["--", "--help"])
        XCTAssertTrue(args.contains("model_reasoning_effort=\"medium\""))
        XCTAssertTrue(args.contains("workspace-write"))
        let gate = MainTabGateExecutionResult(
            status: .failed, gateID: nil, gateLabel: nil, summary: "", compactedOutput: nil,
            rawLogPath: nil, exitCode: 1, durationMS: 1, failureSignature: "same",
            effectiveAutoFixEnabled: true, effectiveMaxAutoFixTurns: 1, skippedBecauseClean: false
        )
        XCTAssertTrue(gate.shouldAutoFix(attempt: 0, previousSignature: nil))
        XCTAssertFalse(gate.shouldAutoFix(attempt: 0, previousSignature: "same"))
        XCTAssertFalse(gate.shouldAutoFix(attempt: 1, previousSignature: nil))
    }

    func testIsolatedReplay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CANTRIP_PILOT"] == "subscription-only", let home = env["CFFIXED_USER_HOME"] else {
            throw XCTSkip("Opt-in via Scripts/coding-pilot/run.py only")
        }
        let root = URL(fileURLWithPath: home)
        let fixture = root.appendingPathComponent("work")
        let model = try XCTUnwrap(env["PILOT_MODEL"])
        let effort = try XCTUnwrap(env["PILOT_EFFORT"])
        let executable = try XCTUnwrap(env["PILOT_CODEX"])
        let prompt = try String(contentsOf: root.appendingPathComponent("prompt"), encoding: .utf8)
        let task = CodingReplayCase(id: "pilot", label: "pilot", baseCommit: "HEAD", prompt: prompt,
                                    verifyCommand: ["./check"], timeoutSeconds: Int(env["PILOT_SECONDS"] ?? ""))
        try task.validate()
        guard CantripPaths.isXCTestHost, env["HOME"] == home,
              env["CODEX_HOME"] == root.appendingPathComponent("codex").path,
              CodingReplayOptions.isValidModelOrEffortToken(model),
              CodingReplayOptions.isValidModelOrEffortToken(effort) else {
            throw CodingReplayError.invalidManifest("Expected an isolated, pinned pilot")
        }
        let clean = env.filter { ["PATH", "HOME", "TMPDIR", "CODEX_HOME", "CFFIXED_USER_HOME", "SHELL",
                                  "LC_ALL", "PYTHONDONTWRITEBYTECODE", "GIT_CONFIG_NOSYSTEM"].contains($0.key) }
        // The checkout may itself be under Cantrip's protected cache. Run both arms
        // in the XCTest host's own allowed worktree root, never in live host state.
        let worktrees = CantripPaths.cache("worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: worktrees, withIntermediateDirectories: true)
        let work = worktrees.appendingPathComponent("work")
        try FileManager.default.moveItem(at: fixture, to: work)
        var result = Result()
        switch env["PILOT_ARM"] {
        case "native":
            let args = CodingReplayCLIExecutor.codexArguments(prompt: task.prompt, model: model, effort: effort, pilot: true)
            let proc = try ProcessRunner.run(executable, args, environment: clean, directory: work,
                                             errorOutput: .capture, timeout: task.effectiveTimeout)
            let metrics = CodingReplayCLIExecutor.parseCodexStream(proc, model: model, tier: nil)
            result.input = metrics.inputTokens
            result.cached = metrics.cachedTokens
            result.output = metrics.outputTokens
            result.tools = metrics.toolCallCount ?? 0
            var completed = false
            for line in proc.output.split(separator: 10) {
                let event = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                if event?["type"] as? String == "turn.completed" { completed = true }
                if event?["type"] as? String == "item.completed", let item = event?["item"] as? [String: Any],
                   item["type"] as? String == "agent_message", let text = item["text"] as? String {
                    result.recordClaim(text)
                }
            }
            if proc.timedOut { result.status = "timeout" }
            else if !metrics.succeeded || !completed { result.failure(proc.text + proc.errorText) }
        case "cantrip", "gate-control":
            let backend = CodexBackend(modelOverride: model, effortOverride: effort, persistsSession: false)
            defer { backend.terminateProcessForShutdown() }
            backend.isolatedCodingPilot = true
            backend.systemPromptOverride = ReplyVisibility.guidance
            backend.makeServer = { _, _, _ in
                CodexAppServer(executable: executable, arguments: ["--strict-config"] + CLIMemory.codexArguments,
                               environment: clean, directory: work)
            }
            var next = task.prompt
            var lastSignature: String?
            while true {
                let baseline = MainTabGateEngine.captureBaseline(workdir: work.path, isAutoFixTurn: result.retries > 0)
                guard baseline.gitHeadSHA != nil else { throw CodingReplayError.notAGitRepository("Missing pilot HEAD") }
                if env["PILOT_ARM"] != "gate-control" {
                    let turn = await send(next, backend: backend, work: work)
                    result.tools += turn.tools
                    result.requests += turn.requests
                    result.approvals += turn.approvals
                    result.claimed = turn.claimed
                    result.status = turn.status
                    if let i = turn.input, let c = turn.cached, let o = turn.output {
                        result.input = (result.input ?? 0) + i
                        result.cached = (result.cached ?? 0) + c
                        result.output = (result.output ?? 0) + o
                    } else if turn.status == "complete" {
                        result.status = "missing-usage"
                    }
                    guard result.status == "complete" else { break }
                }
                let gate = await MainTabGateEngine.execute(
                    workdir: work.path, baseline: baseline, tabOverride: nil, autoFixOverride: nil,
                    sandboxMode: .workspaceWriteOffline, forceRun: env["PILOT_ARM"] == "gate-control"
                )
                result.gates.append(gate.status.rawValue)
                if gate.status == .blocked { result.status = "gate-blocked" }
                guard env["PILOT_ARM"] != "gate-control",
                      gate.shouldAutoFix(attempt: result.retries, previousSignature: lastSignature) else { break }
                lastSignature = gate.failureSignature
                result.retries += 1
                next = MainTabGateEngine.buildAutoFixPrompt(
                    label: gate.gateLabel ?? "./check", attempt: result.retries,
                    maxAttempts: gate.effectiveMaxAutoFixTurns,
                    compactedOutput: gate.compactedOutput ?? gate.summary, rawLogPath: nil
                )
            }
        default: throw CodingReplayError.invalidManifest("Unknown pilot arm")
        }
        try FileManager.default.moveItem(at: work, to: fixture)
        try JSONEncoder().encode(result).write(to: root.appendingPathComponent("result.json"), options: .atomic)
    }

    private func send(_ prompt: String, backend: CodexBackend, work: URL) async -> Result {
        await withCheckedContinuation { continuation in
            var result = Result()
            var tools = Set<String>()
            var text = ""
            let request = BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: [])
            backend.send(request, workdir: work.path) { event in
                switch event {
                case .textDelta(let delta): text += delta
                case .activity(let step): tools.insert(step.id)
                case .usage(let usage):
                    result.input = usage.inputTokens
                    result.cached = usage.cachedInputTokens
                    result.output = usage.outputTokens
                case .approval(let approval):
                    if approval.decision == "approved" { result.approvals += 1 }
                case .inputRequired(let request):
                    result.requests += 1
                    do { try request.respond(InputRequestAnswer(decision: .deny)) }
                    catch { result.status = "approval-error" }
                case .usageLimit: result.status = "quota"
                case .failure(let message):
                    result.failure(message)
                    continuation.resume(returning: result)
                case .done:
                    result.tools = tools.count
                    result.recordClaim(text)
                    continuation.resume(returning: result)
                default: break
                }
            }
        }
    }
}
