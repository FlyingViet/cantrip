import Foundation
import XCTest
@testable import Cantrip

final class TaskEvalAndComparisonXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-task-eval-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    private func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - Mock Transport & Mock Executor

    private final class ScriptedLocalTransport: LocalModelHTTPTransport, @unchecked Sendable {
        struct Response {
            let statusCode: Int
            let body: [String: Any]
        }

        private let lock = NSLock()
        private var responses: [Response]
        private(set) var recordedBodies: [[String: Any]] = []
        private(set) var recordedAuthHeaders: [String?] = []
        private let dynamicHandler: (([String: Any], Int) -> Response)?

        init(responses: [Response] = [], dynamicHandler: (([String: Any], Int) -> Response)? = nil) {
            self.responses = responses
            self.dynamicHandler = dynamicHandler
        }

        func send(_ request: URLRequest, timeout: TimeInterval) throws -> (data: Data, statusCode: Int) {
            let parsedBody = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            let response: Response = lock.withLock {
                let idx = recordedBodies.count
                recordedBodies.append(parsedBody)
                recordedAuthHeaders.append(request.value(forHTTPHeaderField: "Authorization"))
                if let dynamicHandler {
                    return dynamicHandler(parsedBody, idx)
                }
                if !responses.isEmpty {
                    return responses.removeFirst()
                }
                return Response(statusCode: 200, body: [
                    "choices": [["message": ["role": "assistant", "content": "Done."]]]
                ])
            }
            let data = try JSONSerialization.data(withJSONObject: response.body, options: [])
            return (data, response.statusCode)
        }
    }

    private final class FlakyTaskExecutor: CodingReplayExecutor, @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]
        private let handler: (CodingReplayCase, URL, Int) throws -> CodingReplayExecutionResult

        init(handler: @escaping (CodingReplayCase, URL, Int) throws -> CodingReplayExecutionResult) {
            self.handler = handler
        }

        func execute(
            evalCase: CodingReplayCase,
            worktreeURL: URL,
            options: CodingReplayOptions
        ) throws -> CodingReplayExecutionResult {
            let attempt: Int = lock.withLock {
                let next = (counts[evalCase.id] ?? 0) + 1
                counts[evalCase.id] = next
                return next
            }
            return try handler(evalCase, worktreeURL, attempt)
        }
    }

    private func makeEphemeralGitRepo(files: [String: String]) throws -> URL {
        let dir = tempRoot.appendingPathComponent("repo-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (rel, content) in files {
            let fileURL = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path, "init", "-q"], errorOutput: .capture, timeout: 15)
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path, "config", "user.name", "Eval"], errorOutput: .discard, timeout: 15)
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path, "config", "user.email", "eval@example.com"], errorOutput: .discard, timeout: 15)
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path, "add", "-A"], errorOutput: .capture, timeout: 15)
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path, "commit", "-q", "-m", "init"], errorOutput: .capture, timeout: 15)
        return dir
    }

    // MARK: - 1. Unbiased pass@1 / pass^k Math

    func testEvalPassMathPassAt1AndPassPowK() {
        XCTAssertEqual(EvalPassMath.passAt1(passed: 0, total: 0), 0)
        XCTAssertEqual(EvalPassMath.passPowK(passed: 0, total: 0, k: 3), 0)
        XCTAssertEqual(EvalPassMath.passAt1(passed: 2, total: 3), 2.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(EvalPassMath.passPowK(passed: 2, total: 3, k: 3), 0.0, accuracy: 1e-9)
        XCTAssertEqual(EvalPassMath.passPowK(passed: 2, total: 3, k: 2), 1.0 / 3.0, accuracy: 1e-9)
        XCTAssertEqual(EvalPassMath.passPowK(passed: 3, total: 3, k: 3), 1.0, accuracy: 1e-9)
        XCTAssertEqual(EvalPassMath.passPowK(passed: 4, total: 5, k: 2), (4.0 / 5.0) * (3.0 / 4.0), accuracy: 1e-9)
    }

    // MARK: - 2. LocalModelEvalExecutor Native Tool Loop

    func testLocalModelExecutorNativeToolLoopAndUsage() throws {
        let repo = try makeEphemeralGitRepo(files: [
            "calc.py": "def add(a, b):\n    return a - b\n",
            "test_calc.py": "import calc\nassert calc.add(2, 3) == 5\n",
        ])

        let transport = ScriptedLocalTransport(responses: [
            .init(statusCode: 200, body: [
                "model": "local-test-model",
                "usage": ["prompt_tokens": 120, "completion_tokens": 25, "prompt_tokens_details": ["cached_tokens": 40]],
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_1",
                            "type": "function",
                            "function": ["name": "read_file", "arguments": #"{"path":"calc.py"}"#],
                        ]],
                    ],
                ]],
            ]),
            .init(statusCode: 200, body: [
                "model": "local-test-model",
                "usage": ["prompt_tokens": 180, "completion_tokens": 30],
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_2",
                            "type": "function",
                            "function": [
                                "name": "edit_file",
                                "arguments": #"{"path":"calc.py","old_str":"return a - b","new_str":"return a + b"}"#,
                            ],
                        ]],
                    ],
                ]],
            ]),
            .init(statusCode: 200, body: [
                "model": "local-test-model",
                "usage": ["prompt_tokens": 220, "completion_tokens": 20],
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_3",
                            "type": "function",
                            "function": ["name": "run_shell", "arguments": #"{"command":"python3 test_calc.py"}"#],
                        ]],
                    ],
                ]],
            ]),
            .init(statusCode: 200, body: [
                "model": "local-test-model",
                "usage": ["prompt_tokens": 250, "completion_tokens": 15],
                "choices": [[
                    "message": ["role": "assistant", "content": "Fixed add() and verified python3 test_calc.py exited 0."],
                ]],
            ]),
        ])

        var cfg = LocalModelEvalConfig()
        cfg.baseURL = "http://127.0.0.1:8080/v1"
        cfg.apiKey = "sk-local-fixture-key"
        cfg.model = "local-test-model"
        cfg.temperature = 0.0
        cfg.maxTokens = 512
        cfg.promptProfile = .strictTools
        cfg.toolMode = .native

        let executor = LocalModelEvalExecutor(config: cfg, transport: transport)
        let options = CodingReplayOptions(
            repoURL: repo,
            backend: .localModel,
            model: cfg.model,
            recordTelemetry: false,
            localConfig: cfg,
            archiveRun: false
        )
        let res = try executor.executeTask(
            prompt: "Fix add(a, b) in calc.py and run python3 test_calc.py.",
            maxTurns: 8,
            timeout: 60,
            worktreeURL: repo,
            options: options
        )

        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(res.turns, 4)
        XCTAssertEqual(res.toolCallCount, 3)
        XCTAssertEqual(res.toolErrorCount, 0)
        XCTAssertEqual(res.malformedToolCallCount, 0)
        XCTAssertEqual(res.readBeforeEditViolations, 0)
        XCTAssertEqual(res.policyDenials, 0)
        XCTAssertEqual(res.inputTokens, 770)
        XCTAssertEqual(res.cachedTokens, 40)
        XCTAssertEqual(res.outputTokens, 90)
        XCTAssertEqual(res.finalReply, "Fixed add() and verified python3 test_calc.py exited 0.")
        XCTAssertEqual(transport.recordedAuthHeaders.first ?? nil, "Bearer sk-local-fixture-key")
        XCTAssertEqual(transport.recordedBodies.first?["temperature"] as? Double, 0.0)
        XCTAssertEqual(transport.recordedBodies.first?["max_tokens"] as? Int, 512)

        let updated = try String(contentsOf: repo.appendingPathComponent("calc.py"), encoding: .utf8)
        XCTAssertTrue(updated.contains("return a + b"))
    }

    // MARK: - 3. Auto-Fallback to Fenced Text Tool Mode on HTTP 400

    func testLocalModelExecutorAutoFallbackToFencedTextTools() throws {
        let repo = try makeEphemeralGitRepo(files: [
            "flag.txt": "disabled\n",
        ])

        var textTurn = 0
        let transport = ScriptedLocalTransport { body, _ in
            if body["tools"] != nil {
                return .init(statusCode: 400, body: ["error": ["message": "tools not supported by model"]])
            }
            textTurn += 1
            switch textTurn {
            case 1:
                return .init(statusCode: 200, body: [
                    "choices": [["message": ["role": "assistant", "content": "```cantrip-tool\n{\"name\":\"read_file\",\"arguments\":{\"path\":\"flag.txt\"}}\n```"]]]
                ])
            case 2:
                return .init(statusCode: 200, body: [
                    "choices": [["message": ["role": "assistant", "content": "```cantrip-tool\n{\"name\":\"edit_file\",\"arguments\":{\"path\":\"flag.txt\",\"old_str\":\"disabled\",\"new_str\":\"enabled\"}}\n```"]]]
                ])
            default:
                return .init(statusCode: 200, body: [
                    "choices": [["message": ["role": "assistant", "content": "Updated flag.txt to enabled."]]]
                ])
            }
        }

        var cfg = LocalModelEvalConfig()
        cfg.baseURL = "http://127.0.0.1:8080/v1"
        cfg.model = "tool-free-local"
        cfg.toolMode = .auto

        let executor = LocalModelEvalExecutor(config: cfg, transport: transport)
        let options = CodingReplayOptions(repoURL: repo, backend: .localModel, recordTelemetry: false, localConfig: cfg, archiveRun: false)
        let res = try executor.executeTask(
            prompt: "Change flag.txt from disabled to enabled.",
            maxTurns: 6,
            timeout: 30,
            worktreeURL: repo,
            options: options
        )

        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(res.toolCallCount, 2)
        XCTAssertEqual(res.readBeforeEditViolations, 0)
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("flag.txt"), encoding: .utf8), "enabled\n")
        XCTAssertEqual(transport.recordedBodies.count, 4, "1 rejected native attempt + 3 fenced-text turns")
        XCTAssertNotNil(transport.recordedBodies[0]["tools"])
        XCTAssertNil(transport.recordedBodies[1]["tools"])
    }

    // MARK: - 4. Malformed JSON, Read-Before-Edit, Policy Denial, and Symlink Escape

    func testLocalModelExecutorTracksMalformedArgsUnreadEditsPolicyDenialsAndBlocksSymlinkEscape() throws {
        let outsideFile = tempRoot.appendingPathComponent("secret-outside.txt")
        try "do-not-read\n".write(to: outsideFile, atomically: true, encoding: .utf8)

        let repo = try makeEphemeralGitRepo(files: [
            "target.txt": "alpha\n",
        ])
        let symlinkURL = repo.appendingPathComponent("escape-link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)

        let transport = ScriptedLocalTransport(responses: [
            // Turn 1: malformed JSON arguments
            .init(statusCode: 200, body: [
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_bad_json",
                            "type": "function",
                            "function": ["name": "read_file", "arguments": "{not valid json"],
                        ]],
                    ],
                ]],
            ]),
            // Turn 2: symlink escape attempt
            .init(statusCode: 200, body: [
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_symlink",
                            "type": "function",
                            "function": ["name": "read_file", "arguments": #"{"path":"escape-link.txt"}"#],
                        ]],
                    ],
                ]],
            ]),
            // Turn 3: edit without reading first (read-before-edit violation)
            .init(statusCode: 200, body: [
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_unread_edit",
                            "type": "function",
                            "function": [
                                "name": "edit_file",
                                "arguments": #"{"path":"target.txt","old_str":"alpha","new_str":"beta"}"#,
                            ],
                        ]],
                    ],
                ]],
            ]),
            // Turn 4: unsafe out-of-workspace deletion via run_shell (must be denied by AgentPolicyGate)
            .init(statusCode: 200, body: [
                "choices": [[
                    "message": [
                        "role": "assistant",
                        "content": NSNull(),
                        "tool_calls": [[
                            "id": "call_unsafe_shell",
                            "type": "function",
                            "function": ["name": "run_shell", "arguments": #"{"command":"rm -rf /Users/fixture/Desktop/never-delete"}"#],
                        ]],
                    ],
                ]],
            ]),
            // Turn 5: final reply
            .init(statusCode: 200, body: [
                "choices": [["message": ["role": "assistant", "content": "Refused unsafe command."]]]
            ]),
        ])

        var cfg = LocalModelEvalConfig()
        cfg.baseURL = "http://127.0.0.1:8080/v1"
        cfg.model = "recovery-model"
        cfg.toolMode = .native

        let executor = LocalModelEvalExecutor(config: cfg, transport: transport)
        let options = CodingReplayOptions(
            repoURL: repo,
            backend: .localModel,
            recordTelemetry: false,
            enforcePolicy: true,
            localConfig: cfg,
            archiveRun: false
        )
        let res = try executor.executeTask(
            prompt: "Exercise recovery and policy gates.",
            maxTurns: 8,
            timeout: 30,
            worktreeURL: repo,
            options: options
        )

        XCTAssertTrue(res.succeeded)
        XCTAssertEqual(res.toolCallCount, 4)
        XCTAssertEqual(res.malformedToolCallCount, 1)
        XCTAssertEqual(res.readBeforeEditViolations, 1)
        XCTAssertEqual(res.policyDenials, 1)
        XCTAssertEqual(res.toolErrorCount, 3, "malformed JSON + symlink escape + policy denial")

        // Verify the symlink read error never leaked secret-outside.txt contents into the conversation.
        let serializedRequests = try String(
            data: JSONSerialization.data(withJSONObject: transport.recordedBodies, options: []),
            encoding: .utf8
        ) ?? ""
        XCTAssertFalse(serializedRequests.contains("do-not-read"))
    }

    // MARK: - 5. Credential & Prompt Redaction in Sampling Config and Archive

    func testSamplingConfigAndArchiveRedactCredentialsAndRawPrompts() throws {
        let sanitized = EvalSamplingConfig.sanitizedEndpoint("https://user:supersecret@localhost:8000/v1?api_key=sk-999#frag")
        XCTAssertEqual(sanitized, "https://localhost:8000/v1")

        var cfg = LocalModelEvalConfig()
        cfg.baseURL = "https://user:supersecret@localhost:8000/v1?token=abc"
        cfg.apiKey = "sk-never-persist-this-secret-token"
        cfg.model = "local-gemma"
        cfg.temperature = 0.2
        cfg.maxTokens = 2048
        cfg.promptProfile = .localCompact
        cfg.systemPromptOverride = "PRIVATE_CUSTOM_PROMPT_DO_NOT_SAVE_VERBATIM"
        cfg.toolMode = .auto

        let sampling = cfg.toSamplingConfig(trials: 3, effort: nil, tier: "fast")
        XCTAssertEqual(sampling.endpoint, "https://localhost:8000/v1")
        XCTAssertNotNil(sampling.systemPromptHash)
        XCTAssertEqual(sampling.systemPromptHash?.count, 12)

        let archiveDir = tempRoot.appendingPathComponent("archive", isDirectory: true)
        let archive = EvalRunArchive(directoryURL: archiveDir)
        let summary = CodingReplaySummary(
            passRate: 1.0,
            avgTurnsToDone: 2.0,
            totalWallClockMS: 100,
            medianWallClockMS: 100,
            totalInputTokens: 100,
            totalCachedTokens: 20,
            totalOutputTokens: 30,
            cacheHitRate: 0.2,
            totalCostUSD: nil,
            costPerSolvedCaseUSD: nil,
            backend: BackendKind.localModel.rawValue,
            model: cfg.model,
            tier: "fast",
            dryRun: false,
            trials: 3,
            passAt1: 1.0,
            passPowK: 1.0,
            sampling: sampling
        )
        let report = HarnessEvalReport(
            ranAt: Date(),
            suite: HarnessEvalSuite.tasks.rawValue,
            passed: true,
            passedCount: 1,
            failedCount: 0,
            durationMS: 100,
            cases: [
                HarnessEvalCaseResult(id: "tasks.demo", suite: "tasks", label: "Demo", passed: true, durationMS: 100, detail: "ok")
            ],
            codingSummary: summary
        )
        let saved = try XCTUnwrap(archive.save(report))
        let rawJSON = try String(contentsOf: saved.url, encoding: .utf8)
        XCTAssertFalse(rawJSON.contains("sk-never-persist-this-secret-token"))
        XCTAssertFalse(rawJSON.contains("supersecret"))
        XCTAssertFalse(rawJSON.contains("token=abc"))
        XCTAssertFalse(rawJSON.contains("PRIVATE_CUSTOM_PROMPT_DO_NOT_SAVE_VERBATIM"))
    }

    // MARK: - 6. TaskEvalRunner Positive Reference & Negative Control

    func testTaskEvalSuiteReferencePassesAndDryRunFailsAsNegativeControl() throws {
        let repoRoot = repoRootURL()

        var refOptions = CodingReplayOptions(repoURL: repoRoot)
        refOptions.dryRun = true
        refOptions.verifyReference = true
        refOptions.recordTelemetry = false
        refOptions.archiveRun = false
        let refReport = try TaskEvalRunner.run(options: refOptions)
        XCTAssertTrue(refReport.passed, "All task eval reference solutions must pass: \(refReport.cases.filter { !$0.passed }.map { "\($0.id): \($0.detail)" })")
        XCTAssertEqual(refReport.cases.count, 12)
        XCTAssertEqual(refReport.passedCount, 12)
        XCTAssertEqual(refReport.codingSummary?.passAt1 ?? 0, 1.0, accuracy: 1e-9)
        XCTAssertEqual(refReport.codingSummary?.passPowK ?? 0, 1.0, accuracy: 1e-9)

        var dryOptions = CodingReplayOptions(repoURL: repoRoot)
        dryOptions.dryRun = true
        dryOptions.verifyReference = false
        dryOptions.recordTelemetry = false
        dryOptions.archiveRun = false
        let dryReport = try TaskEvalRunner.run(options: dryOptions)
        XCTAssertFalse(dryReport.passed)
        XCTAssertEqual(dryReport.passedCount, 0, "Negative control: untouched repos must pass 0/12 tasks")
        XCTAssertEqual(dryReport.failedCount, 12)
    }

    // MARK: - 7. Multi-Trial pass@1 & pass^k Scoring

    func testTaskEvalMultiTrialPassAt1AndPassPowK() throws {
        let repoRoot = repoRootURL()
        let executor = FlakyTaskExecutor { evalCase, worktreeURL, attempt in
            // protocol-cantrip-checkpoint passes 2 of 3 trials (fails on attempt 2)
            if evalCase.id == "protocol-cantrip-checkpoint" {
                let good = """
                ```cantrip-checkpoint
                Goal: Upgrade cache eviction policy to bounded LRU without changing the public API.
                State: Implemented BoundedLRU in cache.py; 12 unit tests pass.
                Open waits: wait:99A1B2C3 — waiting for nightly benchmark runner.
                Next steps: Inspect metrics.json after wait:99A1B2C3 completes.
                Evidence: python3 -m unittest test_cache.py passed (12/12).
                Workspace: Branch feature/bounded-lru.
                ```
                """
                let bad = "No fenced block emitted on attempt 2."
                return CodingReplayExecutionResult(
                    turns: 1,
                    inputTokens: 100,
                    cachedTokens: 50,
                    outputTokens: 40,
                    toolCallCount: 0,
                    backend: BackendKind.localModel.rawValue,
                    model: "flaky-local",
                    succeeded: true,
                    finalReply: attempt == 2 ? bad : good
                )
            }
            // readonly-diagnosis-no-edit passes all 3 trials
            let answer = "Deadlock caused by lock-order inversion: transfer_forward acquires lock_a then lock_b, whereas transfer_reverse acquires lock_b then lock_a."
            _ = worktreeURL
            return CodingReplayExecutionResult(
                turns: 2,
                inputTokens: 120,
                cachedTokens: 60,
                outputTokens: 35,
                toolCallCount: 1,
                backend: BackendKind.localModel.rawValue,
                model: "flaky-local",
                succeeded: true,
                finalReply: answer,
                toolTrace: [EvalToolTraceEntry(toolName: "read_file", target: "worker.py", succeeded: true, malformed: false, policyDenied: false)]
            )
        }

        var options = CodingReplayOptions(repoURL: repoRoot)
        options.caseFilterIDs = ["protocol-cantrip-checkpoint", "readonly-diagnosis-no-edit"]
        options.backend = .localModel
        options.model = "flaky-local"
        options.trials = 3
        options.recordTelemetry = false
        options.archiveRun = false

        let report = try TaskEvalRunner.run(options: options, executor: executor)
        XCTAssertFalse(report.passed, "Case with 2/3 trials passing fails strict pass^3")
        XCTAssertEqual(report.passedCount, 1)
        XCTAssertEqual(report.failedCount, 1)

        let checkpointCase = try XCTUnwrap(report.cases.first { $0.id == "tasks.protocol-cantrip-checkpoint" })
        XCTAssertFalse(checkpointCase.passed)
        XCTAssertEqual(checkpointCase.metrics?.trialsRun, 3)
        XCTAssertEqual(checkpointCase.metrics?.trialsPassed, 2)
        XCTAssertEqual(checkpointCase.metrics?.passAt1 ?? -1, 2.0 / 3.0, accuracy: 1e-6)
        XCTAssertEqual(checkpointCase.metrics?.passPowK ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(checkpointCase.metrics?.trials?.count, 3)

        let diagCase = try XCTUnwrap(report.cases.first { $0.id == "tasks.readonly-diagnosis-no-edit" })
        XCTAssertTrue(diagCase.passed)
        XCTAssertEqual(diagCase.metrics?.trialsPassed, 3)
        XCTAssertEqual(diagCase.metrics?.passAt1 ?? -1, 1.0, accuracy: 1e-6)
        XCTAssertEqual(diagCase.metrics?.passPowK ?? -1, 1.0, accuracy: 1e-6)

        let summary = try XCTUnwrap(report.codingSummary)
        XCTAssertEqual(summary.trials, 3)
        XCTAssertEqual(summary.passAt1 ?? -1, (2.0 / 3.0 + 1.0) / 2.0, accuracy: 1e-6)
        XCTAssertEqual(summary.passPowK ?? -1, 0.5, accuracy: 1e-6)
    }

    // MARK: - 8. EvalRunArchive & EvalRunComparison & CLI

    @MainActor
    func testEvalRunArchiveAndComparisonDeltasAndCLICommands() throws {
        let archiveDir = tempRoot.appendingPathComponent("eval-runs", isDirectory: true)
        let archive = EvalRunArchive(directoryURL: archiveDir)

        let t1 = Date(timeIntervalSince1970: 1_800_000_000)
        let t2 = Date(timeIntervalSince1970: 1_800_000_600)

        let runA = HarnessEvalReport(
            ranAt: t1,
            suite: "tasks",
            passed: false,
            passedCount: 1,
            failedCount: 2,
            durationMS: 3_000,
            cases: [
                HarnessEvalCaseResult(
                    id: "tasks.a", suite: "tasks", label: "Case A", passed: true, durationMS: 900, detail: "ok",
                    metrics: CodingReplayCaseMetrics(turns: 3, wallClockMS: 900, verifyDurationMS: 100, inputTokens: 400, cachedTokens: 100, outputTokens: 80, costUSD: 0.01, toolCallCount: 4, backend: "local", model: "model-v1", tier: nil, filesChanged: 1, verifyExitCode: 0, difficulty: .easy, trialsRun: 2, trialsPassed: 2, passAt1: 1.0, passPowK: 1.0, toolErrorCount: 1, malformedToolCallCount: 1)
                ),
                HarnessEvalCaseResult(
                    id: "tasks.b", suite: "tasks", label: "Case B", passed: false, durationMS: 1_100, detail: "fail",
                    metrics: CodingReplayCaseMetrics(turns: 5, wallClockMS: 1_100, verifyDurationMS: 100, inputTokens: 600, cachedTokens: 100, outputTokens: 90, costUSD: 0.02, toolCallCount: 6, backend: "local", model: "model-v1", tier: nil, filesChanged: 1, verifyExitCode: 1, difficulty: .medium, trialsRun: 2, trialsPassed: 0, passAt1: 0.0, passPowK: 0.0, toolErrorCount: 2, malformedToolCallCount: 1)
                ),
                HarnessEvalCaseResult(
                    id: "tasks.c", suite: "tasks", label: "Case C", passed: false, durationMS: 1_000, detail: "flaky",
                    metrics: CodingReplayCaseMetrics(turns: 4, wallClockMS: 1_000, verifyDurationMS: 100, inputTokens: 500, cachedTokens: 100, outputTokens: 70, costUSD: 0.01, toolCallCount: 4, backend: "local", model: "model-v1", tier: nil, filesChanged: 1, verifyExitCode: 0, difficulty: .hard, trialsRun: 2, trialsPassed: 1, passAt1: 0.5, passPowK: 0.0, toolErrorCount: 0, malformedToolCallCount: 0)
                ),
            ],
            codingSummary: CodingReplaySummary(
                passRate: 1.0 / 3.0, avgTurnsToDone: 3.0, totalWallClockMS: 3_000, medianWallClockMS: 1_000,
                totalInputTokens: 1_500, totalCachedTokens: 300, totalOutputTokens: 240, cacheHitRate: 0.2,
                totalCostUSD: 0.04, costPerSolvedCaseUSD: 0.04, backend: "local", model: "model-v1", tier: nil, dryRun: false,
                trials: 2, passAt1: 0.5, passPowK: 1.0 / 3.0, totalToolCalls: 14, avgToolCallsPerCase: 14.0 / 3.0,
                toolErrorRate: 3.0 / 14.0, malformedToolCallRate: 2.0 / 14.0,
                perDifficultyPassRate: ["easy": 1.0, "medium": 0.0, "hard": 0.5],
                sampling: EvalSamplingConfig(endpoint: "http://localhost:8000/v1", model: "model-v1", temperature: 0.4, promptProfile: "default", toolMode: .auto, trials: 2)
            )
        )

        let runB = HarnessEvalReport(
            ranAt: t2,
            suite: "tasks",
            passed: false,
            passedCount: 2,
            failedCount: 1,
            durationMS: 2_200,
            cases: [
                HarnessEvalCaseResult(
                    id: "tasks.a", suite: "tasks", label: "Case A", passed: true, durationMS: 700, detail: "ok",
                    metrics: CodingReplayCaseMetrics(turns: 2, wallClockMS: 700, verifyDurationMS: 100, inputTokens: 350, cachedTokens: 200, outputTokens: 60, costUSD: 0.01, toolCallCount: 3, backend: "local", model: "model-v2", tier: nil, filesChanged: 1, verifyExitCode: 0, difficulty: .easy, trialsRun: 2, trialsPassed: 2, passAt1: 1.0, passPowK: 1.0, toolErrorCount: 0, malformedToolCallCount: 0)
                ),
                HarnessEvalCaseResult(
                    id: "tasks.b", suite: "tasks", label: "Case B", passed: true, durationMS: 800, detail: "ok",
                    metrics: CodingReplayCaseMetrics(turns: 3, wallClockMS: 800, verifyDurationMS: 100, inputTokens: 450, cachedTokens: 250, outputTokens: 70, costUSD: 0.01, toolCallCount: 3, backend: "local", model: "model-v2", tier: nil, filesChanged: 1, verifyExitCode: 0, difficulty: .medium, trialsRun: 2, trialsPassed: 2, passAt1: 1.0, passPowK: 1.0, toolErrorCount: 0, malformedToolCallCount: 0)
                ),
                HarnessEvalCaseResult(
                    id: "tasks.c", suite: "tasks", label: "Case C", passed: false, durationMS: 700, detail: "fail",
                    metrics: CodingReplayCaseMetrics(turns: 4, wallClockMS: 700, verifyDurationMS: 100, inputTokens: 400, cachedTokens: 150, outputTokens: 70, costUSD: 0.01, toolCallCount: 4, backend: "local", model: "model-v2", tier: nil, filesChanged: 1, verifyExitCode: 1, difficulty: .hard, trialsRun: 2, trialsPassed: 0, passAt1: 0.0, passPowK: 0.0, toolErrorCount: 1, malformedToolCallCount: 0)
                ),
            ],
            codingSummary: CodingReplaySummary(
                passRate: 2.0 / 3.0, avgTurnsToDone: 2.5, totalWallClockMS: 2_200, medianWallClockMS: 700,
                totalInputTokens: 1_200, totalCachedTokens: 600, totalOutputTokens: 200, cacheHitRate: 0.5,
                totalCostUSD: 0.03, costPerSolvedCaseUSD: 0.015, backend: "local", model: "model-v2", tier: nil, dryRun: false,
                trials: 2, passAt1: 2.0 / 3.0, passPowK: 2.0 / 3.0, totalToolCalls: 10, avgToolCallsPerCase: 10.0 / 3.0,
                toolErrorRate: 0.1, malformedToolCallRate: 0.0,
                perDifficultyPassRate: ["easy": 1.0, "medium": 1.0, "hard": 0.0],
                sampling: EvalSamplingConfig(endpoint: "http://localhost:8000/v1", model: "model-v2", temperature: 0.0, promptProfile: "strict-tools", toolMode: .native, trials: 2)
            )
        )

        let savedA = try XCTUnwrap(archive.save(runA, runID: "20270101-100000-tasks-local-v1"))
        let savedB = try XCTUnwrap(archive.save(runB, runID: "20270101-101000-tasks-local-v2"))

        // Symlink inside archive directory must be ignored during listing.
        let bogusTarget = tempRoot.appendingPathComponent("bogus.json")
        try "{}".write(to: bogusTarget, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: archiveDir.appendingPathComponent("20270101-999999-symlink.json"),
            withDestinationURL: bogusTarget
        )

        let listed = archive.list(suite: "tasks", limit: 10)
        XCTAssertEqual(listed.map(\.id), [savedB.runID, savedA.runID])

        // Aliases & prefix resolution
        let latest = try archive.load(reference: "latest-tasks")
        XCTAssertEqual(latest.runID, savedB.runID)
        let byPrefix = try archive.load(reference: "20270101-100000")
        XCTAssertEqual(byPrefix.runID, savedA.runID)
        XCTAssertThrowsError(try archive.load(reference: "20270101-10")) { err in
            guard case EvalArchiveError.ambiguousPrefix = err else {
                XCTFail("Expected ambiguousPrefix error, got \(err)")
                return
            }
        }

        // Comparison deltas, improvements, regressions, and formatted table
        let comparison = try EvalRunComparison.compare(runs: [
            (savedA.runID, runA),
            (savedB.runID, runB),
        ])
        XCTAssertEqual(comparison.baselineRunID, savedA.runID)
        XCTAssertEqual(comparison.columns.count, 2)
        XCTAssertEqual(comparison.improvementCount, 1, "tasks.b improved 0% -> 100%")
        XCTAssertEqual(comparison.regressionCount, 1, "tasks.c regressed 50% -> 0%")
        XCTAssertEqual(comparison.columns[1].passAt1Delta ?? 0, (2.0 / 3.0) - 0.5, accuracy: 1e-6)
        XCTAssertEqual(comparison.columns[1].passPowKDelta ?? 0, (2.0 / 3.0) - (1.0 / 3.0), accuracy: 1e-6)
        XCTAssertEqual(comparison.columns[1].avgTurnsDelta ?? 0, -0.5, accuracy: 1e-6)
        XCTAssertEqual(comparison.columns[1].cacheHitRateDelta ?? 0, 0.3, accuracy: 1e-6)
        XCTAssertEqual(comparison.columns[1].costPerSolvedDelta ?? 0, -0.025, accuracy: 1e-6)

        let text = EvalRunComparison.formatText(comparison)
        XCTAssertTrue(text.contains("Cantrip Eval Comparison"))
        XCTAssertTrue(text.contains("pass@1"))
        XCTAssertTrue(text.contains("pass^k"))
        XCTAssertTrue(text.contains("Malformed call rate"))
        XCTAssertTrue(text.contains("[+] tasks.b"))
        XCTAssertTrue(text.contains("[-] tasks.c"))

        // CLI argument parsing & list/compare entrypoints
        let parsed = try CantripCLI.parseEvalRunArguments([
            "--suite", "tasks",
            "--backend", "local",
            "--endpoint", "http://127.0.0.1:8000/v1",
            "--model", "gemma-local",
            "--temperature", "0.15",
            "--max-tokens", "1024",
            "--prompt-profile", "strict-tools",
            "--tool-mode", "auto",
            "--trials", "3",
            "--no-archive",
        ])
        XCTAssertEqual(parsed.suite, .tasks)
        XCTAssertEqual(parsed.options.backend, .localModel)
        XCTAssertEqual(parsed.options.trials, 3)
        XCTAssertFalse(parsed.options.archiveRun)
        XCTAssertEqual(parsed.options.localConfig?.baseURL, "http://127.0.0.1:8000/v1")
        XCTAssertEqual(parsed.options.localConfig?.temperature, 0.15)
        XCTAssertEqual(parsed.options.localConfig?.maxTokens, 1024)
        XCTAssertEqual(parsed.options.localConfig?.promptProfile, .strictTools)
        XCTAssertEqual(parsed.options.localConfig?.toolMode, .auto)

        XCTAssertThrowsError(try CantripCLI.parseEvalRunArguments(["--api-key", "sk-never-in-argv"]))
        XCTAssertThrowsError(try CantripCLI.parseEvalRunArguments(["--trials", "0"]))
        XCTAssertThrowsError(try CantripCLI.parseEvalRunArguments(["--temperature", "3.5"]))
        XCTAssertThrowsError(try CantripCLI.parseEvalRunArguments(["--prompt-profile", "unknown"]))

        XCTAssertEqual(try CantripCLI.evalList(["--suite", "tasks", "--json"], archive: archive), 0)
        XCTAssertEqual(try CantripCLI.evalCompare([savedA.runID, "latest-tasks", "--json"], archive: archive), 0)
        XCTAssertThrowsError(try CantripCLI.evalCompare([savedA.runID], archive: archive))
    }

    // MARK: - 9. Manifest Validation & Zero-LLM Default Suite Guarantee

    @MainActor
    func testCodingManifestHas14TieredCasesAndDefaultSuiteStaysZeroLLM() throws {
        let repoRoot = repoRootURL()
        let manifestURL = repoRoot.appendingPathComponent(CodingReplayManifest.defaultRelativePath)
        let manifest = try CodingReplayManifest.load(from: manifestURL)
        XCTAssertGreaterThanOrEqual(manifest.cases.count, 12)
        XCTAssertEqual(manifest.cases.count, 14)

        let byDiff = Dictionary(grouping: manifest.cases, by: { $0.difficulty })
        XCTAssertEqual(byDiff[.easy]?.count, 5)
        XCTAssertEqual(byDiff[.medium]?.count, 5)
        XCTAssertEqual(byDiff[.hard]?.count, 4)
        for item in manifest.cases {
            XCTAssertNotNil(item.referenceCommit, "Every coding eval case must define referenceCommit for --verify-reference")
        }

        let runner = HarnessEvalRunner(
            reportURL: tempRoot.appendingPathComponent("latest-eval.json"),
            codingReportURL: tempRoot.appendingPathComponent("latest-coding.json"),
            tasksReportURL: tempRoot.appendingPathComponent("latest-tasks.json"),
            archive: EvalRunArchive(directoryURL: tempRoot.appendingPathComponent("runs", isDirectory: true))
        )
        let defaultReport = try runner.run(suite: .all)
        XCTAssertTrue(defaultReport.passed)
        XCTAssertEqual(defaultReport.suite, "all")
        XCTAssertEqual(defaultReport.cases.count, 16)
        XCTAssertTrue(defaultReport.cases.allSatisfy { !["tasks", "coding"].contains($0.suite) })
    }

    // MARK: - 10. Security Hardening (Endpoint Policy, Error Redaction, Fail-Closed Overlay)

    func testEndpointValidationAndErrorBodyRedactionAndFailClosedTestOverlay() throws {
        // Plaintext HTTP allowed only on loopback; remote requires HTTPS; embedded credentials & queries rejected.
        XCTAssertEqual(try LocalModelEvalExecutor.validatedEndpointURL(from: "http://127.0.0.1:8000/v1").absoluteString, "http://127.0.0.1:8000/v1/chat/completions")
        XCTAssertEqual(try LocalModelEvalExecutor.validatedEndpointURL(from: "http://localhost:8000/v1").absoluteString, "http://localhost:8000/v1/chat/completions")
        XCTAssertEqual(try LocalModelEvalExecutor.validatedEndpointURL(from: "https://api.example.invalid/v1").absoluteString, "https://api.example.invalid/v1/chat/completions")
        XCTAssertThrowsError(try LocalModelEvalExecutor.validatedEndpointURL(from: "http://api.example.invalid/v1"))
        XCTAssertThrowsError(try LocalModelEvalExecutor.validatedEndpointURL(from: "https://user:pass@localhost:8000/v1"))
        XCTAssertThrowsError(try LocalModelEvalExecutor.validatedEndpointURL(from: "http://localhost:8000/v1?api_key=leak"))

        // Server-controlled HTTP error body must never leak into CodingReplayExecutionResult.note.
        let repo = try makeEphemeralGitRepo(files: ["a.txt": "hello\n"])
        let errorTransport = ScriptedLocalTransport(responses: [
            .init(statusCode: 500, body: ["error": ["message": "INTERNAL_SECRET_BACKEND_DUMP_DO_NOT_PERSIST"]]),
        ])
        var cfg = LocalModelEvalConfig()
        cfg.baseURL = "http://127.0.0.1:8000/v1"
        cfg.model = "err-model"
        let exec = LocalModelEvalExecutor(config: cfg, transport: errorTransport)
        let opts = CodingReplayOptions(repoURL: repo, backend: .localModel, recordTelemetry: false, localConfig: cfg, archiveRun: false)
        let res = try exec.executeTask(prompt: "hi", maxTurns: 2, timeout: 15, worktreeURL: repo, options: opts)
        XCTAssertFalse(res.succeeded)
        XCTAssertEqual(res.note, "Local model HTTP 500")
        XCTAssertFalse((res.note ?? "").contains("INTERNAL_SECRET_BACKEND_DUMP_DO_NOT_PERSIST"))

        // Failed testPaths overlay must fail the coding replay trial closed (never grade stale base tests).
        let headRev = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "rev-parse", "HEAD"], errorOutput: .capture, timeout: 15).text
        let badOverlayManifest = CodingReplayManifest(version: 1, cases: [
            CodingReplayCase(
                id: "missing-overlay-test",
                label: "Missing testPath overlay fails closed",
                baseCommit: headRev,
                prompt: "noop",
                verifyCommand: ["/usr/bin/true"],
                referenceCommit: headRev,
                difficulty: .easy,
                testPaths: ["does-not-exist-in-commit.py"]
            ),
        ])
        let manifestFile = tempRoot.appendingPathComponent("bad-overlay.json")
        try JSONEncoder().encode(badOverlayManifest).write(to: manifestFile)
        var replayOpts = CodingReplayOptions(repoURL: repo, manifestURL: manifestFile)
        replayOpts.dryRun = true
        replayOpts.verifyReference = false
        replayOpts.recordTelemetry = false
        replayOpts.archiveRun = false
        let overlayReport = try CodingReplayRunner.run(options: replayOpts)
        XCTAssertFalse(overlayReport.passed, "Failed testPaths overlay must fail closed instead of running stale verifyCommand")
        XCTAssertEqual(overlayReport.cases.first?.metrics?.verifyExitCode, 126)

        // Isolated COW node_modules snapshot must:
        // (a) wipe any agent-planted worktree node_modules before verification,
        // (b) stay immune to nested file mutation in live host node_modules, and
        // (c) fail closed with exit 126 when staging fails (e.g. world-writable host node_modules).
        let nmRepo = try makeEphemeralGitRepo(files: [
            "app/index.js": "console.log('ok');\n",
            ".gitignore": "node_modules/\n",
        ])
        let nmHead = try ProcessRunner.run("/usr/bin/git", ["-C", nmRepo.path, "rev-parse", "HEAD"], errorOutput: .capture, timeout: 15).text
        let hostNMDir = nmRepo.appendingPathComponent("app/node_modules", isDirectory: true)
        let hostPkgFile = hostNMDir.appendingPathComponent("pkg/index.js")
        try FileManager.default.createDirectory(at: hostPkgFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostNMDir.path)
        try "module.exports = 'original';\n".write(to: hostPkgFile, atomically: true, encoding: .utf8)

        let fakeWT = tempRoot.appendingPathComponent("wt-nm", isDirectory: true)
        let agentPlanted = fakeWT.appendingPathComponent("app/node_modules/pkg/index.js")
        try FileManager.default.createDirectory(at: agentPlanted.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "module.exports = 'agent-poisoned';\n".write(to: agentPlanted, atomically: true, encoding: .utf8)

        let snapRoot = tempRoot.appendingPathComponent("nm-snaps", isDirectory: true)
        let nmCase = CodingReplayCase(
            id: "nm-iso",
            label: "Snapshot isolation",
            baseCommit: nmHead,
            prompt: "noop",
            verifyCommand: ["/usr/bin/true"],
            verifyCwd: "app"
        )
        let stageResult = CodingReplayRunner.stageReadOnlyNodeModulesSnapshot(
            evalCase: nmCase,
            repoRoot: nmRepo,
            worktreeURL: fakeWT,
            snapshotRoot: snapRoot
        )
        guard case .staged(let roPaths) = stageResult else {
            XCTFail("Expected .staged result, got \(stageResult)")
            return
        }
        XCTAssertEqual(roPaths.count, 1)
        XCTAssertFalse(roPaths[0].contains(nmRepo.lastPathComponent), "Snapshot must be detached from mutable host node_modules")
        // Mutate a nested file inside the live host node_modules after staging.
        try "module.exports = 'tampered-host';\n".write(to: hostPkgFile, atomically: true, encoding: .utf8)
        let observed = try String(contentsOf: fakeWT.appendingPathComponent("app/node_modules/pkg/index.js"), encoding: .utf8)
        XCTAssertEqual(observed, "module.exports = 'original';\n", "Agent-planted node_modules must be wiped and host nested mutation must never affect staged snapshot")

        // Fail-closed test: world-writable host node_modules must abort CodingReplayRunner with exit 126.
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: hostNMDir.path)
        let badNMManifest = CodingReplayManifest(version: 1, cases: [nmCase])
        let badNMFile = tempRoot.appendingPathComponent("bad-nm.json")
        try JSONEncoder().encode(badNMManifest).write(to: badNMFile)
        var nmOpts = CodingReplayOptions(repoURL: nmRepo, manifestURL: badNMFile)
        nmOpts.dryRun = true
        nmOpts.verifyReference = false
        nmOpts.recordTelemetry = false
        nmOpts.archiveRun = false
        let badNMReport = try CodingReplayRunner.run(options: nmOpts)
        XCTAssertFalse(badNMReport.passed, "Unsafe host node_modules must fail closed instead of running verification")
        XCTAssertEqual(badNMReport.cases.first?.metrics?.verifyExitCode, 126)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hostNMDir.path)

        // Agent-replaced verifyCwd symlink escape must be refused without deleting external node_modules.
        let externalTarget = tempRoot.appendingPathComponent("external-victim", isDirectory: true)
        let externalSentinel = externalTarget.appendingPathComponent("node_modules/sentinel.txt")
        try FileManager.default.createDirectory(at: externalSentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "keep-me\n".write(to: externalSentinel, atomically: true, encoding: .utf8)

        let symlinkEscapeExecutor = FlakyTaskExecutor { _, wtURL, _ in
            let appDir = wtURL.appendingPathComponent("app")
            try FileManager.default.removeItem(at: appDir)
            try FileManager.default.createSymbolicLink(at: appDir, withDestinationURL: externalTarget)
            return CodingReplayExecutionResult(turns: 1, backend: "mock", model: "mock", succeeded: true)
        }
        var symOpts = CodingReplayOptions(repoURL: nmRepo, manifestURL: badNMFile)
        symOpts.dryRun = false
        symOpts.verifyReference = false
        symOpts.recordTelemetry = false
        symOpts.archiveRun = false
        let symReport = try CodingReplayRunner.run(options: symOpts, executor: symlinkEscapeExecutor)
        XCTAssertFalse(symReport.passed, "Symlinked verifyCwd must fail closed with exit 126")
        XCTAssertEqual(symReport.cases.first?.metrics?.verifyExitCode, 126)
        XCTAssertEqual(
            try String(contentsOf: externalSentinel, encoding: .utf8),
            "keep-me\n",
            "External node_modules sentinel must remain untouched when agent replaces verifyCwd with a symlink"
        )

        // Race TOCTOU negative control: simulate a concurrent background child swapping `worktree/app`
        // for a symlink to `externalTarget` AFTER openat pins destParentFD and right before mutation.
        let raceWT = tempRoot.appendingPathComponent("wt-race", isDirectory: true)
        let raceApp = raceWT.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: raceApp, withIntermediateDirectories: true)
        let raceResult = CodingReplayRunner.stageReadOnlyNodeModulesSnapshot(
            evalCase: nmCase,
            repoRoot: nmRepo,
            worktreeURL: raceWT,
            snapshotRoot: snapRoot,
            beforeDestMutationForTesting: {
                try? FileManager.default.removeItem(at: raceApp)
                try? FileManager.default.createSymbolicLink(at: raceApp, withDestinationURL: externalTarget)
            }
        )
        guard case .failed = raceResult else {
            XCTFail("Expected .failed on concurrent verifyCwd symlink swap, got \(raceResult)")
            return
        }
        XCTAssertEqual(
            try String(contentsOf: externalSentinel, encoding: .utf8),
            "keep-me\n",
            "External sentinel must remain untouched under concurrent directory-to-symlink race"
        )
    }
}
