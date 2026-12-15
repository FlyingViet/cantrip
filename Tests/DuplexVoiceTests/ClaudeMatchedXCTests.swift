import Foundation
import XCTest
@testable import Cantrip

/// Same adapter for both frozen Cantrip trees. Private grades are never sent to this process.
final class ClaudeMatchedXCTests: XCTestCase {
    struct Plan: Decodable {
        let first, second: String
        let compact: Bool
        let steer: String?
    }

    struct Result: Encodable {
        var gates: [String] = []
        var checksMS: [Int] = []
        var prepareMS = 0
        var steered = false
        var requests = 0
        var approvals = 0
    }

    enum Stop: Error { case environment, missingUsage, interrupted, provider, invalidGate }

    @MainActor
    func testIsolatedClaude() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CANTRIP_CLAUDE_MATCHED"] == "subscription-only" else {
            throw XCTSkip("Opt-in Claude comparison only")
        }
        guard CantripPaths.isXCTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home,
              let launcher = env["TRIAL_LAUNCHER"], let arm = env["TRIAL_ARM"],
              ["native", "original", "improved", "control"].contains(arm)
        else { throw Stop.environment }
        let root = URL(fileURLWithPath: home)
        let plan = try JSONDecoder().decode(Plan.self, from: Data(contentsOf: root.appendingPathComponent("plan.json")))
        let work = root.appendingPathComponent("work")
        var result = Result()
        if arm == "native" {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: launcher)
            proc.arguments = ["native"]
            proc.currentDirectoryURL = work
            proc.standardInput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { throw Stop.provider }
        } else {
            let control = arm == "control"
            let backend = ClaudeCodeBackend(persistsSession: false)
            defer { backend.terminateProcessForShutdown() }
            AppSettings.shared.claudePath = launcher
            AppSettings.shared.allowActions = false
            AppSettings.shared.claudePermissionMode = "dontAsk"
            backend.strictMCPConfig = true
            backend.systemPromptOverride = ReplyVisibility.guidance
            backend.modelOverride = "claude-sonnet-5-5"
            backend.effortOverride = "medium"
            let start = Date()
            var baseline = MainTabGateEngine.captureBaseline(workdir: work.path, isAutoFixTurn: false)
            result.prepareMS = Int(Date().timeIntervalSince(start) * 1000)
            guard baseline.gitHeadSHA != nil else { throw Stop.environment }
            if !control {
                try await send(plan.first, work: work, backend: backend, result: &result)
                if plan.compact { try await send("/compact", work: work, backend: backend, result: &result) }
                try await send(plan.second, work: work, backend: backend, steer: plan.steer, result: &result)
            }
            var previous: String?
            while true {
                let attempt = result.gates.count
                let check = Date()
                let gate = await MainTabGateEngine.execute(
                    workdir: work.path, baseline: baseline, tabOverride: nil, autoFixOverride: nil,
                    sandboxMode: .workspaceWriteOffline, forceRun: control
                )
                result.gates.append(gate.status.rawValue)
                result.checksMS.append(Int(Date().timeIntervalSince(check) * 1000))
                guard gate.status != .blocked else { throw Stop.invalidGate }
                guard !control, gate.shouldAutoFix(attempt: attempt, previousSignature: previous) else { break }
                if attempt == 0 {
                    try FileManager.default.copyItem(at: work, to: root.appendingPathComponent("pre-repair"))
                }
                previous = gate.failureSignature
                let prompt = MainTabGateEngine.buildAutoFixPrompt(
                    label: gate.gateLabel ?? "./check", attempt: attempt + 1, maxAttempts: gate.effectiveMaxAutoFixTurns,
                    compactedOutput: gate.compactedOutput ?? gate.summary, rawLogPath: nil
                )
                let snapshotStart = Date()
                baseline = MainTabGateEngine.captureBaseline(workdir: work.path, isAutoFixTurn: true)
                result.prepareMS += Int(Date().timeIntervalSince(snapshotStart) * 1000)
                try await send(prompt, work: work, backend: backend, result: &result)
            }
        }
        try JSONEncoder().encode(result).write(to: root.appendingPathComponent("result.json"), options: .atomic)
    }

    @MainActor
    private func send(_ prompt: String, work: URL, backend: ClaudeCodeBackend,
                      steer: String? = nil, result: inout Result) async throws {
        let events = AsyncStream<BackendEvent> { stream in
            backend.send(BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: []), workdir: work.path) {
                stream.yield($0)
                switch $0 { case .done, .failure: stream.finish(); default: break }
            }
        }
        var usage = false
        var attempted = false
        for await event in events {
            switch event {
            case .usage: usage = true
            case .activity(let step):
                if let steer, !attempted, step.state == .running {
                    attempted = true
                    result.steered = backend.injectMidTurn(steer)
                }
            case .inputRequired(let request):
                result.requests += 1
                request.cancel()
            case .approval(let action):
                if action.decision == "approved" { result.approvals += 1 }
            case .failure, .usageLimit: throw Stop.provider
            case .done:
                guard usage || prompt == "/compact" else { throw Stop.missingUsage }
                return
            default: break
            }
        }
        throw Stop.interrupted
    }
}
