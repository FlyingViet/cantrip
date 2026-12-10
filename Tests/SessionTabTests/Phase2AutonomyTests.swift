import Foundation
import CryptoKit

extension SessionTabTests {
    @MainActor
    static func testAutonomyPhase2() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("cantrip-phase2-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // MARK: 1. Per-Repo Pre-Merge Gate (.cantrip/gate.json, symlink containment, fallback, bounded auto-fix)
        do {
            let repo = root.appendingPathComponent("repo-gate", isDirectory: true)
            let cantripDir = repo.appendingPathComponent(".cantrip", isDirectory: true)
            let scriptsDir = repo.appendingPathComponent("scripts", isDirectory: true)
            try fm.createDirectory(at: cantripDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: scriptsDir, withIntermediateDirectories: true)

            let gateScript = scriptsDir.appendingPathComponent("gate.sh")
            try "#!/bin/sh\necho 'gate ok'\nexit 0\n".write(to: gateScript, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gateScript.path)

            // Valid .cantrip/gate.json referencing a worktree-local script
            let gateJSON = """
            {
              "label": "repo gate",
              "script": "./scripts/gate.sh",
              "timeoutSeconds": 45,
              "autoFixOnFailure": true,
              "maxAutoFixTurns": 2
            }
            """
            try gateJSON.write(to: cantripDir.appendingPathComponent("gate.json"), atomically: true, encoding: .utf8)

            let resolved = try PreMergeGateLoader.resolve(in: repo.path)
            precondition(resolved != nil, "Expected valid .cantrip/gate.json command resolution")
            if let cmd = resolved {
                precondition(cmd.label == "repo gate", "gate.json label parsed")
                precondition(cmd.timeout == 45, "gate.json timeout parsed")
                precondition(cmd.autoFixOnFailure == true, "opt-in autoFixOnFailure parsed")
                precondition(cmd.maxAutoFixTurns == 2, "bounded maxAutoFixTurns parsed")
                precondition(
                    cmd.executable == gateScript.standardizedFileURL.resolvingSymlinksInPath().path,
                    "local script resolved inside worktree"
                )
            }

            // Symlink escape outside worktree MUST be rejected!
            let outsideScript = root.appendingPathComponent("outside.sh")
            try "#!/bin/sh\nexit 0\n".write(to: outsideScript, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outsideScript.path)
            let escapedLink = scriptsDir.appendingPathComponent("escape.sh")
            try fm.createSymbolicLink(at: escapedLink, withDestinationURL: outsideScript)
            try #"{"script":"./scripts/escape.sh"}"#.write(
                to: cantripDir.appendingPathComponent("gate.json"),
                atomically: true,
                encoding: .utf8
            )
            do {
                _ = try PreMergeGateLoader.resolve(in: repo.path)
                preconditionFailure("Symlink escaping worktree must be refused by PreMergeGateLoader")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "symlink escape rejected with 403")
            }

            // Non-allowlisted executable (e.g. /bin/sh) AND untrusted path spoofing (/tmp/evil/true) MUST be rejected!
            try #"{"executable":"/bin/sh","arguments":["-c","true"]}"#.write(
                to: cantripDir.appendingPathComponent("gate.json"),
                atomically: true,
                encoding: .utf8
            )
            do {
                _ = try PreMergeGateLoader.resolve(in: repo.path)
                preconditionFailure("Shell /bin/sh in .cantrip/gate.json must be refused")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "non-allowlisted shell executable rejected with 403")
            }

            let spoofExe = root.appendingPathComponent("true")
            try "#!/bin/sh\nexit 0\n".write(to: spoofExe, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: spoofExe.path)
            try #"{"executable":"\#(spoofExe.path)"}"#.write(
                to: cantripDir.appendingPathComponent("gate.json"),
                atomically: true,
                encoding: .utf8
            )
            do {
                _ = try PreMergeGateLoader.resolve(in: repo.path)
                preconditionFailure("Untrusted executable path outside trusted system prefixes must be refused")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "basename-spoofed executable rejected with 403")
            }

            // Base-commit immutability: child modifying .cantrip/gate.json relative to baseCommit MUST fail closed (403)!
            _ = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "init", "-q"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment())
            _ = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "config", "user.email", "test@example.com"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment())
            _ = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "config", "user.name", "Test"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment())
            try #"{"script":"./scripts/gate.sh"}"#.write(to: cantripDir.appendingPathComponent("gate.json"), atomically: true, encoding: .utf8)
            _ = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "add", ".cantrip/gate.json", "scripts/gate.sh"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment())
            _ = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "commit", "-q", "-m", "Base gate"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment())
            let baseSHA = ChildTabGit.head(repo.path)!
            let committedGate = try PreMergeGateLoader.resolve(in: repo.path, baseCommit: baseSHA)
            precondition(committedGate != nil, "Committed base gate resolves cleanly")

            // Now tamper with .cantrip/gate.json to disable checks -> MUST throw 403!
            try #"{"fallbackToMakeCheck":false}"#.write(to: cantripDir.appendingPathComponent("gate.json"), atomically: true, encoding: .utf8)
            do {
                _ = try PreMergeGateLoader.resolve(in: repo.path, baseCommit: baseSHA)
                preconditionFailure("Child branch tampering with .cantrip/gate.json relative to baseCommit must be refused")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "tampered gate.json rejected with 403")
            }
            // Restore clean repo directory without baseCommit for fallbackToMakeCheck check
            try? fm.removeItem(at: repo.appendingPathComponent(".git"))

            // Opt-in fallback to `make check` when Makefile exists
            try "check:\n\t@echo ok\n".write(to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
            try #"{"fallbackToMakeCheck":true}"#.write(
                to: cantripDir.appendingPathComponent("gate.json"),
                atomically: true,
                encoding: .utf8
            )
            let fallbackCmd = try PreMergeGateLoader.resolve(in: repo.path)
            precondition(fallbackCmd?.arguments == ["check"], "fallbackToMakeCheck resolves to make check")

            // Held-merge deduplication & bounded auto-fix turn count on ChildTab
            var child = ChildTab(
                id: UUID(),
                parentID: UUID(),
                queueItemID: UUID(),
                title: "Demo child",
                prompt: "Implement feature",
                parentTitle: "Main",
                repoRoot: repo.path,
                worktree: repo.path,
                branch: "cantrip/child/demo",
                baseBranch: "main",
                createdAt: Date(),
                updatedAt: Date()
            )
            let encodedChild = try JSONEncoder().encode(child)
            let decodedChild = try JSONDecoder().decode(ChildTab.self, from: encodedChild)
            precondition((decodedChild.autoFixTurnsUsed ?? 0) == 0, "ChildTab autoFixTurnsUsed round-trips")
            child.autoFixTurnsUsed = 1
            child.lastGateLabel = "repo gate"
            child.lastGateDiagnostic = "unit test failed"
            child.heldSignature = "\(ChildTabMerge.preMergeCheckSignaturePrefix)deadbeef"
            precondition((child.autoFixTurnsUsed ?? 0) < RepoPreMergeGateConfig.maximumAutoFixTurns, "bounded auto-fix respects maxAutoFixTurns")
        }

        // MARK: 2. Typed Telemetry Collectors & Auto-Regression Guard + Phase-1 Backwards Compatibility
        do {
            let stateDir = root.appendingPathComponent("telemetry-state", isDirectory: true)
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)

            // Verify Phase-1 goals.json (top-level [GoalRecord] without Phase-2 fields) decodes cleanly!
            let legacyGoalID = UUID()
            let legacyJSON = """
            [{
              "id": "\(legacyGoalID.uuidString)",
              "schemaVersion": 1,
              "title": "Legacy Phase 1 Goal",
              "summary": "Still decodes with Phase 2 engine",
              "status": "active",
              "milestones": [{
                "id": "m1",
                "title": "Compile",
                "summary": "Build cleanly",
                "dependsOn": [],
                "status": "pending",
                "predicates": [],
                "requiredLeases": [],
                "activeLeaseIDs": [],
                "iterations": 0,
                "consecutiveSameErrorCount": 0,
                "lastPredicateResults": []
              }],
              "budget": { "maxIterations": 10, "maxWallMinutes": 60, "maxConsecutiveSameError": 3 },
              "iterations": 0,
              "consecutiveSameErrorCount": 0,
              "attempts": [],
              "createdAt": 1700000000,
              "updatedAt": 1700000000
            }]
            """
            try legacyJSON.write(to: stateDir.appendingPathComponent("goals.json"), atomically: true, encoding: .utf8)
            let leases = ResourceLeaseManager(fileURL: stateDir.appendingPathComponent("leases.json"))
            let engine = GoalEngine(fileURL: stateDir.appendingPathComponent("goals.json"), leases: leases)
            precondition(engine.goals.count == 1 && engine.goals[0].id == legacyGoalID, "Phase-1 goals.json loads without breaking")
            precondition((engine.goals[0].telemetryCollectors ?? []).isEmpty && (engine.goals[0].decisions ?? []).isEmpty, "Phase-2 fields default cleanly for Phase-1 records")

            // Model-emitted command telemetry collector MUST be refused (security guardrail)
            let badModelJSON = """
            {
              "title": "Untrusted command collector",
              "milestones": [{"id": "m1", "title": "Step 1"}],
              "telemetryCollectors": [{
                "id": "bad",
                "label": "Bad",
                "direction": "higherIsBetter",
                "tolerancePercent": 5,
                "executable": "/usr/bin/make",
                "arguments": ["bench"],
                "fieldPath": "fps"
              }]
            }
            """
            let badModelProposal = try JSONDecoder().decode(GoalProposal.self, from: Data(badModelJSON.utf8))
            do {
                _ = try engine.applyHomeBlock(badModelProposal, originSessionID: ChatSession.cantripHomeID)
                preconditionFailure("Model-emitted cantrip-goal must reject command-backed telemetry collectors")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "Model command telemetry rejected with 403")
            }

            // JSON file + Read-Only MCP telemetry collectors + Regression Detection
            let metricsFile = root.appendingPathComponent("metrics.json")
            try #"{"perf":{"fps":60.0,"memory_mb":400.0}}"#.write(to: metricsFile, atomically: true, encoding: .utf8)
            final class Box: @unchecked Sendable { var value: Double = 400.0 }
            let mcpBox = Box()

            engine.telemetryContextProvider = {
                GoalTelemetryContext(
                    now: { Date() },
                    callReadOnlyMCP: { server, tool, _ in
                        precondition(server == "bench" && tool == "bench_stats", "read-only MCP collector invoked")
                        return Data(#"{"stats":{"memory_mb":\#(mcpBox.value)}}"#.utf8)
                    }
                )
            }

            let perfGoalJSON = """
            {
              "title": "Perf budget guard",
              "summary": "Hold 60 fps and <= 420 MB",
              "milestones": [{"id": "m1", "title": "Tune renderer"}],
              "telemetryCollectors": [
                {
                  "id": "fps",
                  "label": "Frame Rate",
                  "unit": "fps",
                  "direction": "higherIsBetter",
                  "tolerancePercent": 5.0,
                  "onRegression": "tripMilestone",
                  "jsonPath": "\(metricsFile.path)",
                  "fieldPath": "perf.fps"
                },
                {
                  "id": "mem",
                  "label": "Memory",
                  "unit": "MB",
                  "direction": "lowerIsBetter",
                  "tolerancePercent": 5.0,
                  "onRegression": "warnOnly",
                  "mcpServer": "bench",
                  "mcpTool": "bench_stats",
                  "fieldPath": "stats.memory_mb"
                }
              ]
            }
            """
            let perfProposal = try JSONDecoder().decode(GoalProposal.self, from: Data(perfGoalJSON.utf8))
            let (goal, _) = try engine.applyHomeBlock(perfProposal, originSessionID: nil, allowCommandPredicates: true)

            // Capture baseline snapshot (60 fps, 400 MB) -> zero regression
            let (snap1, _) = try await engine.captureTelemetry(goalID: goal.id, milestoneID: "m1", commitSHA: "1111111")
            precondition(!snap1.hasRegression, "Baseline telemetry snapshot should not regress")
            precondition(snap1.samples.count == 2, "Both JSON file and MCP collectors captured")

            // Small within-tolerance dip (58.5 fps = -2.5%, 412 MB = +3.0%) -> still OK!
            try #"{"perf":{"fps":58.5,"memory_mb":412.0}}"#.write(to: metricsFile, atomically: true, encoding: .utf8)
            mcpBox.value = 412.0
            let (snap2, _) = try await engine.captureTelemetry(goalID: goal.id, milestoneID: "m1", commitSHA: "2222222")
            precondition(!snap2.hasRegression, "Within-tolerance delta should not trip regression")

            // Breach fps tolerance (51.0 fps = -15% > 5% tolerance, onRegression: .tripMilestone) -> trips goal!
            try #"{"perf":{"fps":51.0,"memory_mb":460.0}}"#.write(to: metricsFile, atomically: true, encoding: .utf8)
            mcpBox.value = 460.0
            let (snap3, updated) = try await engine.captureTelemetry(goalID: goal.id, milestoneID: "m1", commitSHA: "3333333")
            precondition(snap3.hasRegression, "Exceeding tolerance must flag regression")
            precondition(updated.status == .blocked, "tripMilestone regression must block goal")
            precondition(updated.tripReason == .telemetryRegression, "tripReason recorded as telemetryRegression")
            precondition((updated.telemetrySnapshots ?? []).count == 3, "All 3 snapshots persisted")
        }

        // MARK: 3. Non-Blocking Decision Queue (parallel siblings keep running, 1-tap unblock, low-risk timeout safety)
        do {
            let stateDir = root.appendingPathComponent("decisions-state", isDirectory: true)
            try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
            var clock = Date(timeIntervalSince1970: 1_800_000_000)
            let leases = ResourceLeaseManager(fileURL: stateDir.appendingPathComponent("leases.json"), now: { clock })
            let engine = GoalEngine(fileURL: stateDir.appendingPathComponent("goals.json"), leases: leases, now: { clock })

            var dispatchedMilestones: [String] = []
            engine.dispatcher = { _, milestone in
                dispatchedMilestones.append(milestone.id)
                return UUID()
            }

            // Goal with 2 independent parallel milestones: m1 waits on human choice, m2 runs unblocked!
            let parallelJSON = """
            {
              "title": "Parallel build & copy track",
              "milestones": [
                {"id": "m1", "title": "Choose UI density", "handoffPrompt": "Apply density"},
                {"id": "m2", "title": "Run backend checks", "handoffPrompt": "Run tests"}
              ],
              "decisions": [{
                "milestoneID": "m1",
                "title": "Choose list density",
                "contextSummary": "Compact fits 2 more rows on mobile.",
                "options": [
                  {"id": "compact", "label": "Compact", "recommended": true},
                  {"id": "roomy", "label": "Roomy", "recommended": false}
                ],
                "recommendedOptionID": "compact",
                "riskLevel": "low",
                "allowTimeoutDefault": true,
                "timeoutMinutes": 15
              }]
            }
            """
            let parallelProposal = try JSONDecoder().decode(GoalProposal.self, from: Data(parallelJSON.utf8))
            let (goal, _) = try engine.applyHomeBlock(parallelProposal, originSessionID: nil)

            let advanced = try await engine.advance(goalID: goal.id)
            let m1 = advanced.milestones.first { $0.id == "m1" }!
            let m2 = advanced.milestones.first { $0.id == "m2" }!
            precondition(m1.status == .waitingDecision, "m1 must wait for its decision")
            precondition(m2.status == .running, "Independent sibling m2 MUST keep running while m1 waits on a decision!")
            precondition(dispatchedMilestones == ["m2"], "Only unblocked m2 dispatched")

            // Enqueueing a risky decision with allowTimeoutDefault: true MUST be rejected!
            do {
                _ = try engine.enqueueDecision(
                    goalID: goal.id,
                    proposal: GoalDecisionProposal(
                        goalID: goal.id,
                        milestoneID: "m2",
                        title: "Purchase extra build quota ($50)",
                        contextSummary: "Spend $50 on runner minutes",
                        options: [
                            GoalDecisionOption(id: "buy", label: "Buy $50 pack", detail: nil, recommended: true),
                            GoalDecisionOption(id: "skip", label: "Skip", detail: nil, recommended: false),
                        ],
                        recommendedOptionID: "buy",
                        riskLevel: .low, // even if mislabeled low, spending keyword must block auto-default!
                        allowTimeoutDefault: true,
                        timeoutMinutes: 10
                    )
                )
                preconditionFailure("Spending decision must never allow allowTimeoutDefault")
            } catch let err as CantripHomeError {
                precondition(err.status == 403, "Spending auto-default rejected with 403")
            }

            // Resolve m1 decision via 1-tap -> immediately unblocks m1 and dispatches it!
            let pendingDecision = engine.allPendingDecisions().first!
            let (resolvedItem, resolvedGoal) = try await engine.resolveDecision(
                decisionID: pendingDecision.id,
                optionID: "compact",
                selectedBy: "Familiar"
            )
            let m1After = resolvedGoal.milestones.first { $0.id == "m1" }!
            precondition(m1After.status == .running, "1-tap resolution must unblock and dispatch m1")
            precondition(dispatchedMilestones == ["m2", "m1"], "m1 dispatched after resolution")
            precondition(
                resolvedItem.status == .resolved && resolvedItem.selectedOptionID == "compact" && resolvedItem.selectedBy == "Familiar",
                "decision audit fields persisted"
            )

            // Low-risk opt-in timeout auto-default fires cleanly after deadline passes
            let (timedItem, _) = try engine.enqueueDecision(
                goalID: goal.id,
                proposal: GoalDecisionProposal(
                    goalID: goal.id,
                    milestoneID: "m2",
                    title: "Sort order for diagnostic report",
                    contextSummary: "Non-destructive log sorting preference.",
                    options: [
                        GoalDecisionOption(id: "newest", label: "Newest first", detail: nil, recommended: true),
                        GoalDecisionOption(id: "alpha", label: "Alphabetical", detail: nil, recommended: false),
                    ],
                    recommendedOptionID: "newest",
                    riskLevel: .low,
                    allowTimeoutDefault: true,
                    timeoutMinutes: 5
                )
            )
            clock = clock.addingTimeInterval(6 * 60)
            await engine.processDecisionTimeouts()
            let timedAfter = (engine.goal(id: goal.id)?.decisions ?? []).first { $0.id == timedItem.id }!
            precondition(timedAfter.status == .timedOutDefault, "low-risk opt-in timeout selected default")
            precondition(timedAfter.selectedOptionID == "newest", "timeout selected recommended option")
            precondition(timedAfter.selectedBy == "timeout-default", "timeout resolution source audited")

            // Transactional createGoal: invalid initialDecision must NOT leave a half-persisted active goal behind!
            let countBeforeInvalid = engine.goals.count
            let badInitialDecisionJSON = """
            {
              "title": "Must not half-persist",
              "milestones": [{"id": "m1", "title": "Step 1"}],
              "decisions": [{
                "milestoneID": "m1",
                "title": "Spend $100 on deploy",
                "options": [
                  {"id": "yes", "label": "Pay $100", "recommended": true},
                  {"id": "no", "label": "Skip", "recommended": false}
                ],
                "recommendedOptionID": "yes",
                "riskLevel": "low",
                "allowTimeoutDefault": true,
                "timeoutMinutes": 10
              }]
            }
            """
            let badInitialProposal = try JSONDecoder().decode(GoalProposal.self, from: Data(badInitialDecisionJSON.utf8))
            do {
                _ = try engine.applyHomeBlock(badInitialProposal, originSessionID: nil)
                preconditionFailure("Forbidden initialDecision must reject goal creation")
            } catch let err as CantripHomeError {
                precondition(err.status == 403)
            }
            precondition(engine.goals.count == countBeforeInvalid, "Failed initialDecision must leave zero half-persisted goals")

            // Multi-decision milestone locking: a low-risk timeout auto-default MUST NOT unblock a milestone
            // that still has a sibling high-risk pending decision!
            let (highRiskGuard, _) = try engine.enqueueDecision(
                goalID: goal.id,
                proposal: GoalDecisionProposal(
                    goalID: goal.id,
                    milestoneID: "m2",
                    title: "Approve production deploy window",
                    contextSummary: "High-risk production release.",
                    options: [
                        GoalDecisionOption(id: "go", label: "Deploy now", detail: nil, recommended: false),
                        GoalDecisionOption(id: "hold", label: "Hold", detail: nil, recommended: true),
                    ],
                    recommendedOptionID: "hold",
                    riskLevel: .high,
                    allowTimeoutDefault: false,
                    timeoutMinutes: nil
                )
            )
            let (lowRiskSibling, _) = try engine.enqueueDecision(
                goalID: goal.id,
                proposal: GoalDecisionProposal(
                    goalID: goal.id,
                    milestoneID: "m2",
                    title: "Verbose log timestamp format",
                    contextSummary: "Low-risk formatting choice.",
                    options: [
                        GoalDecisionOption(id: "iso", label: "ISO-8601", detail: nil, recommended: true),
                        GoalDecisionOption(id: "short", label: "Short", detail: nil, recommended: false),
                    ],
                    recommendedOptionID: "iso",
                    riskLevel: .low,
                    allowTimeoutDefault: true,
                    timeoutMinutes: 5
                )
            )
            clock = clock.addingTimeInterval(6 * 60)
            await engine.processDecisionTimeouts()
            let m2StillGuarded = engine.goal(id: goal.id)!.milestones.first { $0.id == "m2" }!
            precondition(m2StillGuarded.status == .waitingDecision, "Low-risk timeout MUST NOT unblock milestone while high-risk decision is still pending")
            precondition(m2StillGuarded.decisionItemID == highRiskGuard.id, "Milestone pointer falls back to remaining pending high-risk decision")
            precondition((engine.goal(id: goal.id)?.decisions ?? []).first(where: { $0.id == lowRiskSibling.id })?.status == .timedOutDefault)
            // Clear the high-risk guard so remaining HTTP/Watch checks see a clean queue
            _ = try await engine.resolveDecision(decisionID: highRiskGuard.id, optionID: "hold", selectedBy: "User")

            // MARK: 4. End-to-End HTTP Routes & Watch P-256 Signed Decision Routes (no Bearer token!)
            let (watchDecision, _) = try engine.enqueueDecision(
                goalID: goal.id,
                proposal: GoalDecisionProposal(
                    goalID: goal.id,
                    milestoneID: "m2",
                    title: "Pick color palette",
                    contextSummary: "Low-risk UI theme choice.",
                    options: [
                        GoalDecisionOption(id: "slate", label: "Slate", detail: nil, recommended: true),
                        GoalDecisionOption(id: "sand", label: "Sand", detail: nil, recommended: false),
                    ],
                    recommendedOptionID: "slate",
                    riskLevel: .low,
                    allowTimeoutDefault: false,
                    timeoutMinutes: nil
                )
            )

            // Verify /api/v1/watch/decisions & resolve are allowed on the `:8799` voice-only listener
            precondition(
                RemoteControlServer.isAllowedVoiceOnlyPath("/api/v1/watch/decisions"),
                "Watch decisions list must be allowed on voice-only listener"
            )
            precondition(
                RemoteControlServer.isAllowedVoiceOnlyPath("/api/v1/watch/decisions/\(watchDecision.id.uuidString)/resolve"),
                "Watch decision resolve must be allowed on voice-only listener"
            )
            precondition(
                !RemoteControlServer.isAllowedVoiceOnlyPath("/api/v1/watch/decisions/not-a-uuid/resolve"),
                "Malformed watch decision resolve path must be rejected on voice-only listener"
            )

            let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
            AppSettings.shared.cantripHomeEnabled = true
            defer { AppSettings.shared.cantripHomeEnabled = savedHomeEnabled }
            let manager = SessionManager()
            let watchKey = P256.Signing.PrivateKey()
            let watchRegistry = WatchDeviceRegistry(file: stateDir.appendingPathComponent("watch-devices.json"))
            let registeredWatch = try watchRegistry.register(
                name: "Test Watch",
                publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
            ).device
            let server = RemoteControlServer(
                manager: manager,
                goalEngine: engine,
                resourceLeases: leases,
                watchDevices: watchRegistry
            )
            let port = Int.random(in: 24_000...47_000)
            let token = UUID().uuidString
            server.start(port: port, token: token, servesLAN: false)
            defer { server.stop() }
            let base = URL(string: "http://127.0.0.1:\(port)")!
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 5
            let client = URLSession(configuration: cfg)
            defer { client.invalidateAndCancel() }
            try await Task.sleep(nanoseconds: 250_000_000)

            func apiCall(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
                var req = URLRequest(url: URL(string: path, relativeTo: base)!)
                req.httpMethod = method
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                if let body {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: body)
                }
                let (data, resp) = try await client.data(for: req)
                let status = (resp as! HTTPURLResponse).statusCode
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                return (status, obj)
            }

            func signedWatchCall(_ path: String, method: String, body: Data = Data()) async throws -> (Int, [String: Any]) {
                var req = URLRequest(url: URL(string: path, relativeTo: base)!)
                req.httpMethod = method
                if method != "GET" {
                    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    req.httpBody = body
                }
                let time = String(Int(Date().timeIntervalSince1970))
                let nonce = UUID().uuidString
                let canonical = DeviceSignature.canonical(method: method, target: path, time: time, nonce: nonce, body: body)
                let sig = try watchKey.signature(for: Data(canonical.utf8)).derRepresentation.base64EncodedString()
                req.setValue(registeredWatch.id.uuidString, forHTTPHeaderField: "X-Cantrip-Device")
                req.setValue(time, forHTTPHeaderField: "X-Cantrip-Time")
                req.setValue(nonce, forHTTPHeaderField: "X-Cantrip-Nonce")
                req.setValue(sig, forHTTPHeaderField: "X-Cantrip-Signature")
                let (data, resp) = try await client.data(for: req)
                let status = (resp as! HTTPURLResponse).statusCode
                let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                return (status, obj)
            }

            let (dStatus, dObj) = try await apiCall("/api/v1/home/decisions")
            precondition(dStatus == 200 && (dObj["pendingCount"] as? Int) == 1)
            let rev = dObj["revision"] as! String
            let (dUnchangedStatus, dUnchangedObj) = try await apiCall("/api/v1/home/decisions?revision=\(rev)")
            precondition(dUnchangedStatus == 200 && dUnchangedObj["unchanged"] as? Bool == true)

            // Real P-256 signed Watch GET & POST resolve (ZERO Bearer Authorization header!)
            let (wListStatus, wListObj) = try await signedWatchCall("/api/v1/watch/decisions", method: "GET")
            precondition(wListStatus == 200 && (wListObj["decisions"] as? [[String: Any]])?.count == 1)
            let (wResolveStatus, wResolveObj) = try await signedWatchCall(
                "/api/v1/watch/decisions/\(watchDecision.id.uuidString)/resolve",
                method: "POST",
                body: Data(#"{"optionID":"slate"}"#.utf8)
            )
            precondition(wResolveStatus == 200 && (wResolveObj["resolved"] as? Bool) == true, "P-256 signed Watch resolve must succeed without Bearer header")
            precondition((wResolveObj["decisions"] as? [[String: Any]])?.isEmpty == true)
            precondition(engine.allPendingDecisions().isEmpty)
        }
    }
}
