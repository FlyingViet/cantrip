import Foundation
import XCTest
@testable import Cantrip

/// Identical test-only adapter compiled against each immutable production tree.
/// The native path speaks directly to the Codex app server without Cantrip guidance or gates.
final class BenchmarkV2XCTests: XCTestCase {
    struct Plan: Decodable {
        let first, second: String
        let steer: String?
        let compact: Bool
    }

    struct Sample: Codable {
        var status = "complete"
        var input = 0, cached = 0, output = 0, tools = 0, calls = 0
        var requests = 0, approvals = 0
        var backendMS = 0, toolMS = 0
        var firstTokenMS: Int?
        var claimed = false
        var steered = false
    }

    struct Trial: Encodable {
        var turns: [Sample] = []
        var gates: [String] = []
        var checksMS: [Int] = []
        var prepareMS = 0
        var compact: Sample?
        var status = "complete"
        var serverStarts = 0
    }

    enum Failure: Error { case isolation, protocolMismatch, unavailable, invalidMode }
    static func elapsed(_ start: Date) -> Int { max(0, Int(1000 * Date().timeIntervalSince(start))) }

    private final class Events {
        let start = Date()
        var sample = Sample()
        var text = ""
        var active = Set<String>()
        var seen = Set<String>()
        var firstTool: Date?
        var steering: Task<Bool, Never>?
        var missing = false

        func receive(_ event: BackendEvent, steer: (() async -> Bool)?) -> Bool {
            switch event {
            case .activity(let step):
                if seen.insert(step.id).inserted { sample.tools += 1 }
                if step.state == .running {
                    if let steer, steering == nil { steering = Task { await steer() } }
                    if active.isEmpty { firstTool = Date() }
                    active.insert(step.id)
                } else if active.remove(step.id) != nil, active.isEmpty, let begin = firstTool {
                    sample.toolMS += elapsed(begin)
                    firstTool = nil
                }
            case .textDelta(let delta):
                if !delta.isEmpty, sample.firstTokenMS == nil { sample.firstTokenMS = elapsed(start) }
                text += delta
            case .thinkingDelta(let delta):
                if !delta.isEmpty, sample.firstTokenMS == nil { sample.firstTokenMS = elapsed(start) }
            case .usage(let usage):
                sample.input += usage.inputTokens
                sample.output += usage.outputTokens
                sample.cached += usage.cachedInputTokens
                sample.calls += usage.modelCalls
            case .usageLimit: sample.status = "quota"
            case .approval(let a): if a.decision == "approved" { sample.approvals += 1 }
            case .inputRequired(let request):
                sample.requests += 1
                request.cancel()
            case .failure(let reason):
                var result = CodingPilotXCTests.Result()
                result.failure(reason)
                if sample.status != "quota" { sample.status = result.status }
                return true
            case .done: return true
            default: break
            }
            return false
        }

        func finish() async -> Sample {
            sample.backendMS = elapsed(start)
            if let steering { sample.steered = await steering.value }
            if let firstTool { sample.toolMS += elapsed(firstTool) }
            var claim = CodingPilotXCTests.Result()
            claim.recordClaim(text)
            sample.claimed = claim.claimed
            if missing { sample.status = "missing-usage" }
            return sample
        }
    }

    private var server: CodexAppServer!
    private var backend: CodexBackend?
    private var nativeThread: String?
    private var starts = 0
    private let model = "gpt-6-luna", effort = "medium"

    func testIsolatedTrial() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CANTRIP_V2"] == "subscription-only", let home = env["CFFIXED_USER_HOME"] else {
            throw XCTSkip("Only the opt-in benchmark controller may launch live attempts.")
        }
        let root = URL(fileURLWithPath: home)
        let fixture = root.appendingPathComponent("work")
        let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: root.appendingPathComponent("plan.json")))
        let executable = try XCTUnwrap(env["PILOT_CODEX"])
        let arm = try XCTUnwrap(env["PILOT_ARM"])
        guard CantripPaths.isXCTestHost, env["HOME"] == home,
              env["CODEX_HOME"] == root.appendingPathComponent("codex").path,
              ["native", "original", "improved", "control"].contains(arm) else { throw Failure.isolation }
        let clean = env.filter { ["PATH", "HOME", "TMPDIR", "CODEX_HOME", "CFFIXED_USER_HOME", "SHELL",
                                  "LC_ALL", "PYTHONDONTWRITEBYTECODE", "GIT_CONFIG_NOSYSTEM"].contains($0.key) }
        let worktrees = CantripPaths.cache("worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: worktrees, withIntermediateDirectories: true)
        let work = worktrees.appendingPathComponent("work")
        try FileManager.default.moveItem(at: fixture, to: work)
        var trial = Trial()
        func connect() -> CodexAppServer {
            starts += 1
            let connection = CodexAppServer(executable: executable, arguments: ["--strict-config"] + CLIMemory.codexArguments,
                                           environment: clean, directory: work)
            server = connection
            return connection
        }
        defer {
            if let backend { backend.terminateProcessForShutdown() }
            else { server?.terminate() }
        }
        let before = Date()
        let native = arm == "native"
        if native {
            let raw = connect()
            try raw.start()
            try await raw.handshake()
            let response = try await raw.request("thread/start", [
                "cwd": work.path, "model": model, "ephemeral": true, "approvalPolicy": "never"
            ])
            guard (response["activePermissionProfile"] as? [String: Any])?["id"] as? String == "pilot",
                  (response["sandbox"] as? [String: Any])?["networkAccess"] as? Bool == false,
                  response["modelProvider"] as? String == "openai", response["model"] as? String == model,
                  response["reasoningEffort"] as? String == effort, response["approvalPolicy"] as? String == "never",
                  let thread = (response["thread"] as? [String: Any])?["id"] as? String else { throw Failure.isolation }
            nativeThread = thread
        } else if arm != "control" {
            let agent = CodexBackend(modelOverride: model, effortOverride: effort, persistsSession: false)
            agent.isolatedCodingPilot = true
            agent.systemPromptOverride = ReplyVisibility.guidance
            agent.makeServer = { _, _, _ in connect() }
            backend = agent
        }
        let initial = native ? nil : MainTabGateEngine.captureBaseline(workdir: work.path, isAutoFixTurn: false)
        trial.prepareMS = Self.elapsed(before)
        if arm != "control" {
            let first = try await send(plan.first, work: work, steer: nil)
            trial.turns.append(first)
            trial.status = first.status
            if trial.status == "complete" {
                let loaded = try await server.request("thread/loaded/list", [:])
                guard let ids = loaded["data"] as? [String], ids.count == 1 else { throw Failure.protocolMismatch }
                if plan.compact {
                    trial.compact = try await direct(thread: ids[0], prompt: nil, steer: nil)
                    trial.status = trial.compact?.status ?? "missing-compaction"
                }
            }
        }
        var next = plan.second
        var previous: String?
        while trial.status == "complete" {
            let retries = trial.gates.count
            let start = Date()
            let baseline = retries == 0 ? initial : MainTabGateEngine.captureBaseline(workdir: work.path, isAutoFixTurn: true)
            trial.prepareMS += Self.elapsed(start)
            if arm != "control" {
                let sample = try await send(next, work: work, steer: retries == 0 ? plan.steer : nil)
                trial.turns.append(sample)
                trial.status = sample.status
                if trial.status != "complete" { break }
            }
            if native { break }
            guard let baseline, baseline.gitHeadSHA != nil else { throw Failure.isolation }
            let check = Date()
            let gate = await MainTabGateEngine.execute(workdir: work.path, baseline: baseline,
                                                       tabOverride: nil, autoFixOverride: nil,
                                                       sandboxMode: .workspaceWriteOffline, forceRun: arm == "control")
            trial.gates.append(gate.status.rawValue)
            trial.checksMS.append(Self.elapsed(check))
            if gate.status == .blocked { trial.status = "gate-blocked" }
            guard arm != "control", gate.shouldAutoFix(attempt: retries, previousSignature: previous) else { break }
            if retries == 0 {
                // Grade this copy only after the model exits. It is outside the tool profile.
                try FileManager.default.copyItem(at: work, to: root.appendingPathComponent("pre-repair"))
            }
            previous = gate.failureSignature
            next = MainTabGateEngine.buildAutoFixPrompt(label: gate.gateLabel ?? "./check", attempt: retries + 1,
                    maxAttempts: gate.effectiveMaxAutoFixTurns, compactedOutput: gate.compactedOutput ?? gate.summary,
                    rawLogPath: nil)
        }
        trial.serverStarts = starts
        try FileManager.default.moveItem(at: work, to: fixture)
        try JSONEncoder().encode(trial).write(to: root.appendingPathComponent("result.json"), options: .atomic)
    }

    private func send(_ prompt: String, work: URL, steer: String?) async throws -> Sample {
        if let nativeThread { return try await direct(thread: nativeThread, prompt: prompt, steer: steer) }
        guard let backend else { throw Failure.invalidMode }
        let stream = AsyncStream<BackendEvent> { continuation in
            backend.send(BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: []), workdir: work.path) {
                continuation.yield($0)
                switch $0 { case .done, .failure: continuation.finish(); default: break }
            }
        }
        let events = Events()
        let inject: (() async -> Bool)? = steer.map { update in
            { await withCheckedContinuation { continuation in
                backend.injectMidTurn(update) { result in
                    if case .accepted = result { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }
            } }
        }
        for await event in stream {
            if events.receive(event, steer: inject) { return await events.finish() }
        }
        throw Failure.unavailable
    }

    private func direct(thread: String, prompt: String?, steer: String?) async throws -> Sample {
        let raw = try XCTUnwrap(server)
        let prior = raw.onNotification
        defer { raw.onNotification = prior }
        let stream = AsyncStream<(String, [String: Any])> { continuation in
            raw.onNotification = { method, params in continuation.yield((method, params)) }
        }
        let events = Events()
        var compacted = false, activeID: String?
        if let prompt {
            let started = try await raw.request("turn/start", ["threadId": thread, "model": model, "effort": effort,
                                                               "input": [["type": "text", "text": prompt]]])
            activeID = (started["turn"] as? [String: Any])?["id"] as? String
        } else {
            _ = try await raw.request("thread/compact/start", ["threadId": thread])
        }
        for await (method, params) in stream {
            let turn = params["turn"] as? [String: Any]
            switch method {
            case "turn/started": activeID = turn?["id"] as? String
            case "thread/compacted": compacted = true
            case "item/agentMessage/delta", "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
                if events.sample.firstTokenMS == nil { events.sample.firstTokenMS = Self.elapsed(events.start) }
            case "thread/tokenUsage/updated":
                let usage = (params["tokenUsage"] as? [String: Any])?["last"] as? [String: Any]
                guard let input = usage?["inputTokens"] as? Int, let cached = usage?["cachedInputTokens"] as? Int,
                      let output = usage?["outputTokens"] as? Int else { throw Failure.protocolMismatch }
                events.sample.input += input
                events.sample.cached += cached
                events.sample.output += output
                events.sample.calls += 1
            case "item/started", "item/completed":
                guard let item = params["item"] as? [String: Any] else { throw Failure.protocolMismatch }
                if method == "item/completed" {
                    if item["type"] as? String == "agentMessage" { events.text = item["text"] as? String ?? "" }
                    if item["type"] as? String == "contextCompaction" { compacted = true }
                }
                if let step = CodexBackend.activity(for: item, running: method == "item/started") {
                    let inject: (() async -> Bool)? = steer.map { update in
                        { [activeID] in
                            guard let activeID else { return false }
                            do {
                                _ = try await raw.request("turn/steer", ["threadId": thread, "expectedTurnId": activeID,
                                                                        "input": [["type": "text", "text": update]]])
                                return true
                            } catch { return false }
                        }
                    }
                    _ = events.receive(.activity(step), steer: inject)
                }
            case "turn/completed":
                guard turn?["status"] as? String == "completed" else {
                    let detail = (turn?["error"] as? [String: Any])?["message"] as? String ?? "backend-error"
                    _ = events.receive(.failure(detail), steer: nil)
                    return await events.finish()
                }
                if prompt == nil && !compacted { throw Failure.protocolMismatch }
                return await events.finish()
            default: break
            }
        }
        throw Failure.unavailable
    }
}
