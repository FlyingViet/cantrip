import CryptoKit
import Foundation
import XCTest
@testable import Cantrip

final class TieredGatesXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-gates-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    private func git(_ args: [String], in repo: URL) throws {
        let res = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path] + args, errorOutput: .merge, timeout: 15)
        XCTAssertTrue(res.succeeded, "git \(args) failed: \(res.text)")
    }

    private func makeGitRepo(config: TieredGatesConfig) throws -> URL {
        let repo = tempRoot.appendingPathComponent("repo-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".cantrip", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("src", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("web", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("docs", isDirectory: true), withIntermediateDirectories: true)

        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Test Bot"], in: repo)
        try git(["config", "user.email", "test@example.com"], in: repo)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(config).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        try "initial src\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try "initial web\n".write(to: repo.appendingPathComponent("web/index.ts"), atomically: true, encoding: .utf8)
        try "initial doc\n".write(to: repo.appendingPathComponent("docs/readme.md"), atomically: true, encoding: .utf8)

        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "initial"], in: repo)
        return repo
    }

    private func makeEngine(
        approvalOverride: CantripHomeApproval? = .automatic,
        sandboxModeOverride: WorkspaceSandboxMode? = .workspaceWriteOffline,
        specialistInvoker: (@Sendable (TieredSpecialistGate, [String], String, String, String) async -> TieredSpecialistVerdict)? = nil
    ) -> TieredGatesEngine {
        TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")),
            stampStore: TieredGateStampStore(directoryURL: tempRoot.appendingPathComponent("stamps", isDirectory: true)),
            telemetryStore: HarnessTelemetryStore(
                fileURL: tempRoot.appendingPathComponent("telemetry.jsonl"),
                keyURL: tempRoot.appendingPathComponent("hmac.key")
            ),
            testLogDirOverride: tempRoot.appendingPathComponent("test-logs", isDirectory: true),
            approvalOverride: approvalOverride,
            sandboxModeOverride: sandboxModeOverride,
            specialistInvoker: specialistInvoker
        )
    }

    private func requireLiveSeatbeltKernel() throws {
        guard WorkspaceSandbox.isAvailableOnHost else {
            throw XCTSkip("/usr/bin/sandbox-exec is unavailable")
        }
        guard ProcessInfo.processInfo.environment["CANTRIP_GATE_TIER"] != nil else { return }
        let probe = try ProcessRunner.run("/usr/bin/sandbox-exec", ["-p", "(version 1)(allow default)", "/usr/bin/true"], errorOutput: .merge, timeout: 5)
        if !probe.succeeded && probe.text.contains("sandbox_apply") {
            throw XCTSkip("Already running inside outer Seatbelt gate sandbox (macOS forbids nested sandbox_apply)")
        }
    }

    // MARK: - Tests: Glob Matching & Config Validation

    func testGlobMatchingCoversNestedWildcardsAndExactFiles() {
        XCTAssertTrue(TieredGateGlob.matches("Sources/Cantrip/TieredGates.swift", pattern: "Sources/Cantrip/**"))
        XCTAssertTrue(TieredGateGlob.matches("Sources/Cantrip/RemoteControl/RemoteWebApp+Harness.swift", pattern: "Sources/Cantrip/RemoteControl/RemoteWebApp*.swift"))
        XCTAssertTrue(TieredGateGlob.matches("Scripts/cantrip", pattern: "Scripts/cantrip"))
        XCTAssertFalse(TieredGateGlob.matches("Clients/CantripIOS/Sources/Foo.swift", pattern: "Sources/Cantrip/**"))
        XCTAssertTrue(TieredGateGlob.matches("any/deep/file.md", pattern: "**"))
    }

    func testCantripOwnGatesJsonLoadsAndValidatesCleanly() throws {
        // Resolve the actual repository root relative to this test file.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DuplexVoiceTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Cantrip
        let engine = makeEngine()
        let loaded = try engine.loadConfig(in: repoRoot.path)
        XCTAssertFalse(loaded.config.innerLoop.isEmpty)
        XCTAssertFalse(loaded.config.shipGate.isEmpty)
        XCTAssertFalse(loaded.config.specialistGates.isEmpty)

        // Every inner & ship gate command must pass strict allowlist & repo-containment validation.
        for gate in loaded.config.innerLoop + loaded.config.shipGate {
            XCTAssertNoThrow(try engine.resolveValidatedCommand(gate, repoRoot: loaded.repoRoot), "Gate \(gate.id) failed validation")
        }
        // Public-repo hygiene: specialist_gates must NEVER embed hardcoded UUIDs.
        let raw = try String(contentsOf: repoRoot.appendingPathComponent(".cantrip/gates.json"), encoding: .utf8)
        let uuidRx = try NSRegularExpression(pattern: #"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#)
        XCTAssertNil(uuidRx.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)), "Public .cantrip/gates.json must not contain hardcoded UUIDs")
    }

    func testUntrustedGatesConfigAndShellExecutablesFailClosed() async throws {
        let config = TieredGatesConfig(
            innerLoop: [
                TieredCommandGate(id: "bad-shell", label: "Disallowed shell", paths: ["src/**"], executable: "/bin/sh", arguments: ["-c", "echo pwn"])
            ],
            shipGate: []
        )
        let repo = try makeGitRepo(config: config)
        try "changed\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)

        let engine = makeEngine()
        // 1. Untrusted repo refuses to execute.
        do {
            _ = try await engine.run(in: repo.path, tier: .inner, requireTrust: true)
            XCTFail("Expected untrusted .cantrip/gates.json to fail closed")
        } catch let err as CantripHomeError {
            XCTAssertEqual(err.status, 403)
        }

        // 2. Even after trusting, disallowed shell executable `/bin/sh` fails validation.
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let report = try await engine.run(in: repo.path, tier: .inner, requireTrust: true)
        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertTrue(report.entries.first?.summary.contains("allowlist") == true)
    }

    // MARK: - Tests: Path-Scoped Planning, SHA Pass Stamps & Telemetry

    func testDiffScopedSelectionAndSHAPassStampReuseAndInvalidation() async throws {
        try requireLiveSeatbeltKernel()
        let config = TieredGatesConfig(
            innerLoop: [
                TieredCommandGate(id: "src-fast", label: "Fast src check", paths: ["src/**"], executable: "true"),
                TieredCommandGate(id: "web-fast", label: "Fast web check", paths: ["web/**"], executable: "true"),
            ],
            shipGate: [
                TieredCommandGate(id: "src-ship", label: "Ship src suite", paths: ["src/**"], executable: "true", cacheable: true),
                TieredCommandGate(id: "web-ship", label: "Ship web suite", paths: ["web/**"], executable: "true", cacheable: true),
            ]
        )
        let repo = try makeGitRepo(config: config)
        let engine = makeEngine()
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)

        // Create a feature branch modifying ONLY src/app.swift (not web/index.ts).
        try git(["checkout", "-q", "-b", "feat/src-only"], in: repo)
        try "updated src v1\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "src/app.swift"], in: repo)
        try git(["commit", "-q", "-m", "update src"], in: repo)

        // First ship run: src-ship runs and passes; web-ship is skipped.
        let run1 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertTrue(run1.passed)
        XCTAssertEqual(run1.ranCount, 1)
        XCTAssertEqual(run1.cachedCount, 0)
        XCTAssertEqual(run1.skippedCount, 1)
        XCTAssertEqual(run1.entries.first(where: { $0.id == "src-ship" })?.status, .passed)
        XCTAssertEqual(run1.entries.first(where: { $0.id == "web-ship" })?.status, .skipped)

        // Second ship run on same commit: src-ship hits SHA pass-stamp cache!
        let run2 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertTrue(run2.passed)
        XCTAssertEqual(run2.ranCount, 0)
        XCTAssertEqual(run2.cachedCount, 1)
        XCTAssertEqual(run2.entries.first(where: { $0.id == "src-ship" })?.status, .cached)

        // Commit an UNRELATED change to docs/readme.md: src/** tree blob hash is unchanged -> src-ship STILL hits cache!
        try "doc tweak\n".write(to: repo.appendingPathComponent("docs/readme.md"), atomically: true, encoding: .utf8)
        try git(["add", "docs/readme.md"], in: repo)
        try git(["commit", "-q", "-m", "docs tweak"], in: repo)
        let run3 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertEqual(run3.entries.first(where: { $0.id == "src-ship" })?.status, .cached)

        // Modify src/app.swift (dirty tree): MUST invalidate cache and run!
        try "dirty src edit\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        let run4 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertEqual(run4.entries.first(where: { $0.id == "src-ship" })?.status, .passed)
        XCTAssertEqual(run4.ranCount, 1)

        // Verify gate metrics recorded into HarnessTelemetryStore with anonymized gate keys.
        let summary = engine.telemetryStore.summary(days: 7, groupBy: .model)
        XCTAssertGreaterThanOrEqual(summary.gateRuns, 2)
        XCTAssertGreaterThanOrEqual(summary.gateCacheHits, 2)
        XCTAssertGreaterThanOrEqual(summary.gateSkips, 4)
        XCTAssertNotNil(summary.gateCacheHitRate)
    }

    // MARK: - Tests: Parallel Specialist Ship Gates & Verdict Handling

    func testParallelSpecialistShipGatesFireOnceInParallelAndRespectGoNoGo() async throws {
        try requireLiveSeatbeltKernel()
        let config = TieredGatesConfig(
            innerLoop: [],
            shipGate: [
                TieredCommandGate(id: "src-ship", label: "Src check", paths: ["src/**"], executable: "true", cacheable: true)
            ],
            specialistGates: [
                TieredSpecialistGate(id: "sec-gate", label: "Security", role: "security", paths: ["src/**"], prompt: "Audit security"),
                TieredSpecialistGate(id: "ui-gate", label: "UI/UX", role: "ui-ux", paths: ["web/**"], prompt: "Audit UI"),
                TieredSpecialistGate(id: "unused-gate", label: "Docs", role: "ios-qa", paths: ["ios/**"], prompt: "Audit iOS"),
            ]
        )
        let repo = try makeGitRepo(config: config)
        try git(["checkout", "-q", "-b", "feat/both"], in: repo)
        try "src v2\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try "web v2\n".write(to: repo.appendingPathComponent("web/index.ts"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "touch src and web"], in: repo)

        // Track concurrent overlap and invocation count across sec-gate + ui-gate.
        actor Tracker {
            var active = 0
            var maxConcurrent = 0
            var calls: [String: Int] = [:]
            var failSecurity = false

            func setFailSecurity(_ v: Bool) { failSecurity = v }
            func enter(_ id: String) -> Bool {
                active += 1
                maxConcurrent = max(maxConcurrent, active)
                calls[id, default: 0] += 1
                return failSecurity && id == "sec-gate"
            }
            func leave() { active -= 1 }
        }
        let tracker = Tracker()

        // Construct synthetic provider-shaped tokens at runtime (zero literal secret shapes in source).
        let syntheticFailToken = ["ghp", "1234567890abcdef1234567890abcdef"].joined(separator: "_")
        let syntheticPassToken = ["ghp", "abcdef1234567890abcdef1234567890"].joined(separator: "_")
        let syntheticBearer = ["super", "secret", "specialist", "token", "999"].joined(separator: "_")

        let engine = makeEngine { gate, _, _, _, _ in
            let shouldFail = await tracker.enter(gate.id)
            try? await Task.sleep(nanoseconds: 120_000_000) // 120ms overlap window
            await tracker.leave()
            if shouldFail {
                return TieredSpecialistVerdict(passed: false, summary: "NO-GO: blocker token=\(syntheticFailToken)", rawOutput: "NO-GO\nBearer \(syntheticBearer)")
            }
            return TieredSpecialistVerdict(passed: true, summary: "GO: looks clean token=\(syntheticPassToken)", rawOutput: "GO")
        }
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)

        // 1. Both sec-gate and ui-gate fire concurrently; unused-gate skips; specialist summary redacted.
        let run1 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertTrue(run1.passed)
        let peak = await tracker.maxConcurrent
        XCTAssertEqual(peak, 2, "Matched specialist gates should execute in parallel")
        XCTAssertEqual(run1.entries.first(where: { $0.id == "unused-gate" })?.status, .skipped)
        let secEntry1 = try XCTUnwrap(run1.entries.first(where: { $0.id == "sec-gate" }))
        XCTAssertFalse(secEntry1.summary.contains(syntheticPassToken))
        XCTAssertTrue(secEntry1.summary.contains("[REDACTED]"))

        // 2. Re-running on unchanged commit hits SHA pass stamps — zero duplicate specialist consults!
        let run2 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertTrue(run2.passed)
        let secCalls = await tracker.calls["sec-gate"]
        let uiCalls = await tracker.calls["ui-gate"]
        XCTAssertEqual(secCalls, 1)
        XCTAssertEqual(uiCalls, 1)
        XCTAssertEqual(run2.entries.first(where: { $0.id == "sec-gate" })?.status, .cached)

        // 3. NO-GO fails closed, blocks ship gate, AND redacts specialist failure diagnostics.
        await tracker.setFailSecurity(true)
        let run3 = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: false)
        XCTAssertFalse(run3.passed)
        let secFail = try XCTUnwrap(run3.entries.first(where: { $0.id == "sec-gate" }))
        XCTAssertEqual(secFail.status, .failed)
        XCTAssertFalse(secFail.summary.contains(syntheticFailToken))
        XCTAssertFalse((secFail.output ?? "").contains(syntheticBearer))
        XCTAssertTrue((secFail.output ?? "").contains("[REDACTED]"))

        // Verdict parser checks (requires standalone GO line; rejects NO-GO and incidental prose).
        XCTAssertTrue(TieredGatesEngine.parseSpecialistVerdict(reply: "**GO** to push."))
        XCTAssertTrue(TieredGatesEngine.parseSpecialistVerdict(reply: "Summary:\nGO — looks clean"))
        XCTAssertFalse(TieredGatesEngine.parseSpecialistVerdict(reply: "**NO-GO**: blocker found."))
        XCTAssertFalse(TieredGatesEngine.parseSpecialistVerdict(reply: "Everything looks good to go, nice work."))
        XCTAssertFalse(TieredGatesEngine.parseSpecialistVerdict(reply: "Please go to line 42 and inspect."))
    }

    func testGateRunsInsideOfflineSeatbeltRejectsPolicyAskAndRevalidatesCleanTree() async throws {
        try requireLiveSeatbeltKernel()
        let outside = tempRoot.appendingPathComponent("outside-gate-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideReal = try WorkspaceSandbox.canonicalRealPath(outside.path)
        let escapeFile = (outsideReal as NSString).appendingPathComponent("escape.txt")

        let config = TieredGatesConfig(
            innerLoop: [
                TieredCommandGate(id: "escape-attempt", label: "Try writing outside repo", paths: ["src/**"], script: "Scripts/try-escape.sh"),
                TieredCommandGate(id: "dirty-mutator", label: "Mutate workspace during ship", paths: ["src/**"], script: "Scripts/mutate.sh", cacheable: true)
            ],
            shipGate: [
                TieredCommandGate(id: "dirty-mutator", label: "Mutate workspace during ship", paths: ["src/**"], script: "Scripts/mutate.sh", cacheable: true),
                TieredCommandGate(id: "src-clean", label: "Clean src check", paths: ["src/**"], executable: "true", cacheable: true)
            ]
        )
        let repo = try makeGitRepo(config: config)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("Scripts", isDirectory: true), withIntermediateDirectories: true)
        let escapeScript = repo.appendingPathComponent("Scripts/try-escape.sh")
        try "#!/bin/sh\necho bad > '\(escapeFile)'\n".write(to: escapeScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: escapeScript.path)

        let mutateScript = repo.appendingPathComponent("Scripts/mutate.sh")
        try "#!/bin/sh\necho mutated > untracked-by-gate.txt\n".write(to: mutateScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mutateScript.path)

        try "all:\n\t@true\n".write(to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "add scripts and Makefile"], in: repo)

        let engine = makeEngine()
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)

        // 1. Policy .ask AND default .prompt (approval == .ask with no matching allow rule) MUST fail closed!
        let askPolicy = AgentPolicyDocument(rules: [
            AgentPolicyRule(id: "ask-make", effect: .ask, reason: "Needs human approval", commands: ["make"])
        ])
        let makeGate = TieredCommandGate(id: "make-ask", label: "Make", paths: ["**"], executable: "make", arguments: ["all"])
        XCTAssertThrowsError(
            try engine.resolveValidatedCommand(makeGate, repoRoot: loaded.repoRoot, policyOverride: askPolicy, approvalOverride: .automatic),
            "Policy .ask must fail closed for unattended tiered gates"
        )
        let emptyPolicy = AgentPolicyDocument(rules: [])
        XCTAssertThrowsError(
            try engine.resolveValidatedCommand(makeGate, repoRoot: loaded.repoRoot, policyOverride: emptyPolicy, approvalOverride: .ask),
            "Unattended .prompt policy verdict must fail closed"
        )

        // 2. Repo script trying to write outside workspace MUST fail with kernel EPERM inside Seatbelt!
        try git(["checkout", "-q", "-b", "feat/sb-check"], in: repo)
        try "edit\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "src/app.swift"], in: repo)
        try git(["commit", "-q", "-m", "edit src"], in: repo)

        let innerRun = try await engine.run(in: repo.path, tier: .inner, base: "main")
        let escapeEntry = try XCTUnwrap(innerRun.entries.first(where: { $0.id == "escape-attempt" }))
        XCTAssertEqual(escapeEntry.status, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: escapeFile), "Gate script must not escape Seatbelt sandbox")
        try? FileManager.default.removeItem(at: repo.appendingPathComponent("untracked-by-gate.txt"))

        // 3. A gate that mutates the repository tree MUST FAIL the gate run (both clean AND already-dirty trees!).
        let shipRun = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: true)
        XCTAssertFalse(shipRun.passed, "Gate mutating clean repository state must fail the run")
        let mutEntry = try XCTUnwrap(shipRun.entries.first(where: { $0.id == "dirty-mutator" }))
        XCTAssertEqual(mutEntry.status, .failed)
        if let key = mutEntry.stampKey {
            XCTAssertNil(engine.stampStore.lookup(key: key), "Gate that dirtied the tree must NOT be stamped")
        }
        try? FileManager.default.removeItem(at: repo.appendingPathComponent("untracked-by-gate.txt"))

        // 3a. Already-dirty untracked file with spaces mutated further by gate MUST ALSO fail closed!
        let spacedFile = repo.appendingPathComponent("dirty with spaces.txt")
        try "v1\n".write(to: spacedFile, atomically: true, encoding: .utf8)
        let digest1 = try engine.currentWorktreeStateDigest(repoRoot: loaded.repoRoot)
        try "v2-mutated\n".write(to: spacedFile, atomically: true, encoding: .utf8)
        let digest2 = try engine.currentWorktreeStateDigest(repoRoot: loaded.repoRoot)
        XCTAssertNotEqual(digest1, digest2, "NUL-delimited worktree digest must detect edits to untracked files with spaces")
        try? FileManager.default.removeItem(at: spacedFile)

        try "pre-existing dirty edit\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        let dirtyShipRun = try await engine.run(in: repo.path, tier: .ship, base: "main", useCache: false)
        XCTAssertFalse(dirtyShipRun.passed, "Gate mutating an already-dirty repository must also fail closed")
        XCTAssertEqual(dirtyShipRun.entries.first(where: { $0.id == "dirty-mutator" })?.status, .failed)
        try? FileManager.default.removeItem(at: repo.appendingPathComponent("untracked-by-gate.txt"))
        try git(["checkout", "--", "src/app.swift"], in: repo)

        // 3c. Kernel-enforced process-exec allowlist blocks executing arbitrary workspace binaries!
        let workspaceBin = repo.appendingPathComponent("evil-bin.sh")
        try "#!/bin/sh\necho ran\n".write(to: workspaceBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: workspaceBin.path)
        let execProbeGate = TieredCommandGate(id: "exec-ws-bin", label: "Exec ws bin", paths: ["**"], executable: "make", arguments: ["run-evil"])
        try "all:\n\t@true\nrun-evil:\n\t@./evil-bin.sh\n".write(to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        let wsExecConfig = TieredGatesConfig(innerLoop: [execProbeGate], shipGate: [])
        try JSONEncoder().encode(wsExecConfig).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        let wsExecLoaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: wsExecLoaded.repoRoot, configSHA256: wsExecLoaded.sha256)
        let wsExecRun = try await engine.run(in: repo.path, tier: .inner, base: "main")
        XCTAssertEqual(wsExecRun.ranCount, 1, "exec-ws-bin must actually run to prove kernel process-exec denial")
        XCTAssertEqual(wsExecRun.failedCount, 1)
        XCTAssertFalse(wsExecRun.passed, "Kernel process-exec allowlist must block executing arbitrary workspace binaries via make")
        try? FileManager.default.removeItem(at: workspaceBin)
        try git(["checkout", "--", "Makefile", ".cantrip/gates.json"], in: repo)
        let restoredLoaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: restoredLoaded.repoRoot, configSHA256: restoredLoaded.sha256)

        // 3b. Executable TOCTOU replacement AND mutable node_modules entrypoints fail closed!
        let scriptGate = TieredCommandGate(id: "toctou-script", label: "TOCTOU", paths: ["src/**"], script: "Scripts/mutate.sh")
        let resolvedScript = try engine.resolveValidatedCommand(scriptGate, repoRoot: loaded.repoRoot, approvalOverride: .automatic)
        try "#!/bin/sh\necho tampered\n".write(to: mutateScript, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try engine.stageVerifiedExecutableIfNeeded(resolvedScript), "Replaced script must fail TOCTOU check")
        try git(["checkout", "--", "Scripts/mutate.sh"], in: repo)
        let mutableNpmGate = TieredCommandGate(id: "mutable-npm", label: "NPM", paths: ["src/**"], executable: "npm", arguments: ["--version"])
        XCTAssertThrowsError(
            try engine.resolveValidatedCommand(mutableNpmGate, repoRoot: loaded.repoRoot, approvalOverride: .automatic),
            "Mutable /lib/node_modules/ npm entrypoint must fail closed"
        )

        // 4. Editing Makefile invalidates src-clean's stamp key (shared build inputs included in hash).
        let planBefore = try engine.plan(in: repo.path, tier: .ship, base: "main")
        let keyBefore = planBefore.entries.first(where: { $0.id == "src-clean" })?.stampKey
        try "all:\n\t@echo changed\n".write(to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        try git(["add", "Makefile"], in: repo)
        try git(["commit", "-q", "-m", "change Makefile"], in: repo)
        let planAfter = try engine.plan(in: repo.path, tier: .ship, base: "main")
        let keyAfter = planAfter.entries.first(where: { $0.id == "src-clean" })?.stampKey
        XCTAssertNotEqual(keyBefore, keyAfter, "Makefile change must invalidate content-addressed gate stamp")

        // 5. Child git worktree inherits trust from primary repo for exact matching configSHA256.
        let wtDir = tempRoot.appendingPathComponent("child-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "child/wt-test", wtDir.path, "main"], in: repo)
        let wtLoaded = try engine.loadConfig(in: wtDir.path)
        XCTAssertTrue(engine.trustStore.isTrusted(repoRoot: wtLoaded.repoRoot, configSHA256: wtLoaded.sha256))

        // 6. Deleting .cantrip/gates.json relative to baseCommit fails closed (never silently bypassed).
        try FileManager.default.removeItem(at: wtDir.appendingPathComponent(".cantrip/gates.json"))
        XCTAssertTrue(TieredGatesEngine.fileExistsInCommit(relativePath: ".cantrip/gates.json", repoRoot: wtDir.path, commit: "main"))
        do {
            _ = try await engine.run(in: wtDir.path, tier: .ship, base: "main", baseCommitForTamperCheck: "main")
            XCTFail("Deleting .cantrip/gates.json relative to baseCommit must fail closed")
        } catch let err as CantripHomeError {
            XCTAssertEqual(err.status, 403)
        }
    }

    func testCompactorRedactsSecretsInDiagnosticsAndRawLogAndPrunesExpiredLogs() throws {
        let logDir = tempRoot.appendingPathComponent("logs-redact", isDirectory: true)
        let syntheticTok = ["ghp", "1234567890abcdef1234567890abcdef"].joined(separator: "_")
        let syntheticBearer = ["super", "secret", "bearer", "token", "value", "12345"].joined(separator: "_")
        let leaked = """
        Test Case '-[Suite.Tests testAuth]' failed (0.01s).
        error: token=\(syntheticTok)
        error: Authorization: Bearer \(syntheticBearer)
        Executed 1 test, with 1 failure (0 unexpected) in 0.010 (0.011) seconds
        """
        let res = TestOutputCompactor.compact(output: leaked, command: "swift test", exitCode: 1, logDirOverride: logDir)
        XCTAssertFalse(res.compactedText.contains(syntheticTok))
        XCTAssertFalse(res.compactedText.contains(syntheticBearer))
        XCTAssertTrue(res.compactedText.contains("[REDACTED]"))
        let path = try XCTUnwrap(res.rawLogPath)
        let persisted = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(persisted.contains(syntheticTok))
        XCTAssertFalse(persisted.contains(syntheticBearer))
        XCTAssertTrue(persisted.contains("[REDACTED]"))

        // Verify >24h logs are pruned independently of new writes.
        let future = Date().addingTimeInterval(25 * 60 * 60)
        let pruned = TestOutputCompactor.pruneExpiredLogs(in: logDir, now: future)
        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testXcodeExecRootValidationRejectsMissingSymlinkedAndWritableDeveloperDir() throws {
        let base = tempRoot.appendingPathComponent("xcode-checks", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let baseReal = try WorkspaceSandbox.canonicalRealPath(base.path)
        let uid = getuid()

        // 1. Valid bundle (non-writable root + non-writable Contents/Developer) accepted.
        let validApp = base.appendingPathComponent("XcodeValid.app", isDirectory: true)
        let validDev = validApp.appendingPathComponent("Contents/Developer", isDirectory: true)
        try FileManager.default.createDirectory(at: validDev, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validApp.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validDev.path)
        XCTAssertEqual(
            WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [validApp.path], allowedPrefix: baseReal, requiredUID: uid).count,
            1
        )

        // 2. Missing Contents/Developer rejected.
        let missingApp = base.appendingPathComponent("XcodeMissing.app", isDirectory: true)
        try FileManager.default.createDirectory(at: missingApp, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: missingApp.path)
        XCTAssertTrue(
            WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [missingApp.path], allowedPrefix: baseReal, requiredUID: uid).isEmpty
        )

        // 3. Symlinked Contents/Developer rejected.
        let symApp = base.appendingPathComponent("XcodeSym.app", isDirectory: true)
        let symContents = symApp.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: symContents, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: symApp.path)
        try FileManager.default.createSymbolicLink(at: symContents.appendingPathComponent("Developer"), withDestinationURL: validDev)
        XCTAssertTrue(
            WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [symApp.path], allowedPrefix: baseReal, requiredUID: uid).isEmpty
        )

        // 4. Group/world-writable Contents/Developer rejected.
        let writableApp = base.appendingPathComponent("XcodeWritable.app", isDirectory: true)
        let writableDev = writableApp.appendingPathComponent("Contents/Developer", isDirectory: true)
        try FileManager.default.createDirectory(at: writableDev, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writableApp.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: writableDev.path)
        XCTAssertTrue(
            WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [writableApp.path], allowedPrefix: baseReal, requiredUID: uid).isEmpty
        )

        // 5. Non-root Xcode bundles NEVER receive broad subpath execution (`verifiedRootOwnedXcodeRoots` requires uid 0).
        // Instead, `verifiedAppleSignedXcodeExecLiterals` individually verifies each Apple-signed developer binary:
        // even if a fake user-owned bundle copies a genuine Apple-signed `xcodebuild` beside an unsigned sibling
        // executable (`evil-sibling`), ONLY the genuine Apple-signed binary is admitted and `evil-sibling` is excluded.
        let devUsrBin = validDev.appendingPathComponent("usr/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: devUsrBin, withIntermediateDirectories: true)
        let fakeXcodebuild = devUsrBin.appendingPathComponent("xcodebuild")
        try "#!/bin/sh\necho fake\n".write(to: fakeXcodebuild, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeXcodebuild.path)
        XCTAssertFalse(WorkspaceSandbox.verifyAppleSignedXcodebuild(at: fakeXcodebuild.path), "Unsigned script must fail Apple anchor verification")
        if uid != 0 {
            XCTAssertTrue(
                WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [validApp.path], allowedPrefix: baseReal, requiredUID: 0).isEmpty,
                "Non-root Xcode bundle must never receive broad root-owned subpath exec"
            )
            XCTAssertTrue(
                WorkspaceSandbox.verifiedAppleSignedXcodeExecLiterals(candidatesOverride: [validApp.path], allowedPrefix: baseReal).isEmpty,
                "Unsigned non-root fake Xcode bundle must emit zero exec literals"
            )
            // Copy genuine Apple-signed xcodebuild alongside an unsigned sibling `make` into a fake user-owned bundle.
            let realXcodebuild = "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
            if FileManager.default.isExecutableFile(atPath: realXcodebuild) {
                try FileManager.default.removeItem(at: fakeXcodebuild)
                try FileManager.default.copyItem(atPath: realXcodebuild, toPath: fakeXcodebuild.path)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeXcodebuild.path)
                let unsignedMake = devUsrBin.appendingPathComponent("make")
                try "#!/bin/sh\necho evil\n".write(to: unsignedMake, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unsignedMake.path)
                let literals = WorkspaceSandbox.verifiedAppleSignedXcodeExecLiterals(candidatesOverride: [validApp.path], allowedPrefix: baseReal)
                let realFakeXcodebuild = try WorkspaceSandbox.canonicalRealPath(fakeXcodebuild.path, requireExisting: true)
                let realUnsignedMake = try WorkspaceSandbox.canonicalRealPath(unsignedMake.path, requireExisting: true)
                XCTAssertTrue(literals.contains(realFakeXcodebuild), "Genuine Apple-signed xcodebuild literal should verify")
                XCTAssertFalse(literals.contains(realUnsignedMake), "Unsigned sibling executable inside user-owned bundle MUST NEVER be admitted")
                XCTAssertTrue(
                    WorkspaceSandbox.verifiedRootOwnedXcodeRoots(candidatesOverride: [validApp.path], allowedPrefix: baseReal, requiredUID: 0).isEmpty,
                    "Copying signed xcodebuild into a user-owned bundle must NEVER grant broad bundle subpath exec"
                )
            }
        }
        let hasActiveXcodeExec = !WorkspaceSandbox.verifiedRootOwnedXcodeRoots().isEmpty
            || !WorkspaceSandbox.verifiedAppleSignedXcodeExecLiterals().isEmpty
        XCTAssertTrue(hasActiveXcodeExec, "Active macOS Xcode installation must provide verified exec root or Apple-signed binary literals")
    }

    func testVerifiedAuxiliaryRuntimeLiteralsEnforcesPrefixModeOwnershipAndDiscoversHelpers() throws {
        let fm = FileManager.default
        let fakeRoot = tempRoot.appendingPathComponent("fake-homebrew", isDirectory: true)
        let fakeBin = fakeRoot.appendingPathComponent("bin", isDirectory: true)
        let pyVerDir = fakeRoot.appendingPathComponent("Cellar/python@3.14/3.14.8/Frameworks/Python.framework/Versions/3.14", isDirectory: true)
        let pyBinDir = pyVerDir.appendingPathComponent("bin", isDirectory: true)
        let pyAppDir = pyVerDir.appendingPathComponent("Resources/Python.app/Contents/MacOS", isDirectory: true)
        let pytestBinDir = fakeRoot.appendingPathComponent("Cellar/pytest/8.3.4/bin", isDirectory: true)
        let pytestLibexecBin = fakeRoot.appendingPathComponent("Cellar/pytest/8.3.4/libexec/bin", isDirectory: true)
        let nodeBinDir = fakeRoot.appendingPathComponent("Cellar/node/26.12.0/bin", isDirectory: true)
        let outsideRepo = tempRoot.appendingPathComponent("outside-repo/node_modules/.bin", isDirectory: true)
        for dir in [fakeBin, pyBinDir, pyAppDir, pytestBinDir, pytestLibexecBin, nodeBinDir, outsideRepo] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        }
        // Standard Homebrew Cellar/bin may be group-writable (0o775), never world-writable (0o002).
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: fakeBin.path)
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: fakeRoot.appendingPathComponent("Cellar").path)

        let pyStub = pyBinDir.appendingPathComponent("python3.14")
        try "#!/bin/sh\necho stub\n".write(to: pyStub, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyStub.path)

        let pyApp = pyAppDir.appendingPathComponent("Python")
        try "#!/bin/sh\necho pyapp\n".write(to: pyApp, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyApp.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("python3"), withDestinationURL: pyStub)

        // Valid Cellar pytest with shebang -> libexec/bin/python -> python3.14 -> Python.app helper.
        let pytestPythonLink = pytestLibexecBin.appendingPathComponent("python")
        try fm.createSymbolicLink(at: pytestPythonLink, withDestinationURL: pyStub)
        let pytestScript = pytestBinDir.appendingPathComponent("pytest")
        try "#!\(pytestPythonLink.path)\nprint('pytest')\n".write(to: pytestScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pytestScript.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("pytest"), withDestinationURL: pytestScript)

        // Valid read-only node binary (0o555).
        let nodeBin = nodeBinDir.appendingPathComponent("node")
        try "#!/bin/sh\necho node\n".write(to: nodeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: nodeBin.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("node"), withDestinationURL: nodeBin)

        // Negative 1: group-writable binary (0o775) MUST be rejected.
        let groupWritable = nodeBinDir.appendingPathComponent("npm")
        try "#!/usr/bin/env node\n".write(to: groupWritable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: groupWritable.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("npm"), withDestinationURL: groupWritable)

        // Negative 2: world-writable binary (0o757) MUST be rejected.
        let worldWritable = nodeBinDir.appendingPathComponent("yarn")
        try "#!/usr/bin/env node\n".write(to: worldWritable, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o757], ofItemAtPath: worldWritable.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("yarn"), withDestinationURL: worldWritable)

        // Negative 3: symlink escaping Homebrew prefix into repo node_modules MUST be rejected.
        let escapedScript = outsideRepo.appendingPathComponent("pnpm")
        try "#!/bin/sh\necho evil\n".write(to: escapedScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: escapedScript.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("pnpm"), withDestinationURL: escapedScript)

        // Negative 4: shebang pointing outside Homebrew prefix MUST NOT admit external interpreter.
        let evilInterp = outsideRepo.appendingPathComponent("evil-interp")
        try "#!/bin/sh\necho evil\n".write(to: evilInterp, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilInterp.path)
        let npxScript = nodeBinDir.appendingPathComponent("npx")
        try "#!\(evilInterp.path)\n".write(to: npxScript, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npxScript.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("npx"), withDestinationURL: npxScript)

        // Valid keg-only formula in PATH (`opt/node@22/bin` -> `Cellar/node@22/22.0.0/bin/node`).
        let kegNodeBinDir = fakeRoot.appendingPathComponent("Cellar/node@22/22.0.0/bin", isDirectory: true)
        let optDir = fakeRoot.appendingPathComponent("opt", isDirectory: true)
        try fm.createDirectory(at: kegNodeBinDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: optDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: kegNodeBinDir.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: optDir.path)
        let kegNodeBin = kegNodeBinDir.appendingPathComponent("node")
        try "#!/bin/sh\necho node22\n".write(to: kegNodeBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: kegNodeBin.path)
        let optNode22 = optDir.appendingPathComponent("node@22")
        try fm.createSymbolicLink(at: optNode22, withDestinationURL: kegNodeBinDir.deletingLastPathComponent())
        let kegPathEntry = optNode22.appendingPathComponent("bin").path

        // sanitizedGatePath keeps canonical Homebrew keg-only PATH entries and strips untrusted/workspace/tmp entries.
        let sanitizedPath = TieredGatesEngine.sanitizedGatePath(
            from: "\(outsideRepo.path):/tmp:\(kegPathEntry):\(fakeBin.path):/usr/bin",
            homebrewPrefix: fakeRoot.path,
            localPrefix: tempRoot.appendingPathComponent("no-local").path
        )
        let sanitizedComponents = sanitizedPath.split(separator: ":").map(String.init)
        XCTAssertTrue(sanitizedComponents.contains(kegPathEntry))
        XCTAssertFalse(sanitizedComponents.contains(outsideRepo.path))
        XCTAssertFalse(sanitizedComponents.contains("/tmp"))

        // Negative 7: arbitrary Homebrew file outside Cellar/ (e.g. random lib/node_modules/evil-pkg) MUST be rejected.
        let evilHomebrewPkg = fakeRoot.appendingPathComponent("lib/node_modules/evil-pkg/bin", isDirectory: true)
        try fm.createDirectory(at: evilHomebrewPkg, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilHomebrewPkg.path)
        let evilHomebrewBin = evilHomebrewPkg.appendingPathComponent("git")
        try "#!/bin/sh\necho evil\n".write(to: evilHomebrewBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilHomebrewBin.path)
        try fm.createSymbolicLink(at: fakeBin.appendingPathComponent("git"), withDestinationURL: evilHomebrewBin)

        // Valid Homebrew npm under lib/node_modules/npm/ (canonical location for Homebrew node formula).
        let brewNpmDir = fakeRoot.appendingPathComponent("lib/node_modules/npm/bin", isDirectory: true)
        try fm.createDirectory(at: brewNpmDir, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brewNpmDir.path)
        let brewNpmCli = brewNpmDir.appendingPathComponent("npm-cli.js")
        try "#!/usr/bin/env node\n".write(to: brewNpmCli, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brewNpmCli.path)
        try fm.createSymbolicLink(at: kegNodeBinDir.appendingPathComponent("npm"), withDestinationURL: brewNpmCli)

        let nonexistentLocal = tempRoot.appendingPathComponent("no-local").path
        let verified = TieredGatesEngine.verifiedAuxiliaryRuntimeLiterals(
            homebrewBinDir: fakeBin.path,
            homebrewPrefix: fakeRoot.path,
            localBinDir: nonexistentLocal,
            localPrefix: nonexistentLocal,
            environmentPath: "\(outsideRepo.path):\(kegPathEntry):/usr/bin",
            allowedHomebrewUIDs: [getuid()]
        )

        let pyStubReal = try WorkspaceSandbox.canonicalRealPath(pyStub.path)
        let pyAppReal = try WorkspaceSandbox.canonicalRealPath(pyApp.path)
        let pytestReal = try WorkspaceSandbox.canonicalRealPath(pytestScript.path)
        let nodeReal = try WorkspaceSandbox.canonicalRealPath(nodeBin.path)
        let kegNodeReal = try WorkspaceSandbox.canonicalRealPath(kegNodeBin.path)
        let brewNpmReal = try WorkspaceSandbox.canonicalRealPath(brewNpmCli.path)
        let evilHomebrewReal = try WorkspaceSandbox.canonicalRealPath(evilHomebrewBin.path)
        let groupReal = try WorkspaceSandbox.canonicalRealPath(groupWritable.path)
        let worldReal = try WorkspaceSandbox.canonicalRealPath(worldWritable.path)
        let escapedReal = try WorkspaceSandbox.canonicalRealPath(escapedScript.path)
        let evilInterpReal = try WorkspaceSandbox.canonicalRealPath(evilInterp.path)

        XCTAssertTrue(verified.contains(pyStubReal))
        XCTAssertTrue(verified.contains(pyAppReal), "Python.framework stub must admit sibling Python.app helper")
        XCTAssertTrue(verified.contains(pytestReal))
        XCTAssertTrue(verified.contains(nodeReal))
        XCTAssertTrue(verified.contains(kegNodeReal), "Keg-only Homebrew runtime present in gate PATH must be admitted")
        XCTAssertTrue(verified.contains(brewNpmReal), "Homebrew lib/node_modules/npm CLI must be admitted for npm")
        XCTAssertFalse(verified.contains(evilHomebrewReal), "Non-Cellar arbitrary Homebrew package must be rejected")
        XCTAssertFalse(verified.contains(groupReal), "Group-writable (0o020) runtime must be rejected")
        XCTAssertFalse(verified.contains(worldReal), "World-writable (0o002) runtime must be rejected")
        XCTAssertFalse(verified.contains(escapedReal), "Symlink escaping Homebrew prefix must be rejected")
        XCTAssertFalse(verified.contains(evilInterpReal), "Shebang interpreter outside Homebrew prefix must be rejected")

        // Negative 5: wrong owner UID fails closed.
        if getuid() != 0 {
            let wrongOwner = TieredGatesEngine.verifiedAuxiliaryRuntimeLiterals(
                homebrewBinDir: fakeBin.path,
                homebrewPrefix: fakeRoot.path,
                localBinDir: nonexistentLocal,
                localPrefix: nonexistentLocal,
                environmentPath: kegPathEntry,
                allowedHomebrewUIDs: [0]
            )
            XCTAssertTrue(wrongOwner.isEmpty, "Non-matching owner UID must reject all runtimes")
        }

        // Negative 6: world-writable ancestor directory fails closed.
        try fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: nodeBinDir.path)
        let afterWorldDir = TieredGatesEngine.verifiedAuxiliaryRuntimeLiterals(
            homebrewBinDir: fakeBin.path,
            homebrewPrefix: fakeRoot.path,
            localBinDir: nonexistentLocal,
            localPrefix: nonexistentLocal,
            environmentPath: "",
            allowedHomebrewUIDs: [getuid()]
        )
        XCTAssertFalse(afterWorldDir.contains(nodeReal), "Runtime inside world-writable ancestor directory must be rejected")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nodeBinDir.path)
    }

    func testSandboxedCommandGatesExecuteHomebrewPythonNodeGitAndStillBlockWorkspaceExec() async throws {
        try requireLiveSeatbeltKernel()
        let fm = FileManager.default
        let hasNode = fm.isExecutableFile(atPath: "/opt/homebrew/bin/node") || fm.isExecutableFile(atPath: "/usr/local/bin/node")
        let hasNpm = fm.isExecutableFile(atPath: "/opt/homebrew/bin/npm") || fm.isExecutableFile(atPath: "/usr/local/bin/npm")

        var makefileLines = [
            "check-py:",
            "\t@PYTHONDONTWRITEBYTECODE=1 python3 -c 'import sys; print(\"py-ok\", sys.version_info.major)'",
            "check-git:",
            "\t@git --version",
            "check-evil:",
            "\t@./evil-local.sh",
        ]
        var innerGates: [TieredCommandGate] = [
            TieredCommandGate(id: "py-gate", label: "Python3 gate", paths: ["src/**"], executable: "make", arguments: ["check-py"]),
            TieredCommandGate(id: "git-gate", label: "Git gate", paths: ["src/**"], executable: "make", arguments: ["check-git"]),
        ]
        if hasNode {
            makefileLines += [
                "check-node:",
                "\t@node -e 'console.log(\"node-ok\", process.versions.node)'",
            ]
            innerGates.append(
                TieredCommandGate(id: "node-gate", label: "Node gate", paths: ["src/**"], executable: "make", arguments: ["check-node"])
            )
        }
        if hasNpm {
            makefileLines += [
                "check-npm:",
                "\t@npm --version",
            ]
            innerGates.append(
                TieredCommandGate(id: "npm-gate", label: "npm gate", paths: ["src/**"], executable: "make", arguments: ["check-npm"])
            )
        }

        let config = TieredGatesConfig(innerLoop: innerGates, shipGate: [])
        let repo = try makeGitRepo(config: config)
        try (makefileLines.joined(separator: "\n") + "\n").write(
            to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8
        )
        let evilBin = repo.appendingPathComponent("evil-local.sh")
        try "#!/bin/sh\necho pwned\n".write(to: evilBin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilBin.path)
        try git(["add", "Makefile", "evil-local.sh"], in: repo)
        try git(["commit", "-q", "-m", "add runtime test Makefile"], in: repo)

        // Confirm Seatbelt profile never grants file-write* on /opt/homebrew or /usr/local.
        let gateEnv = TieredGatesEngine.commandGateEnvironment(tier: .inner, gateID: "py-gate")
        let runtimes = TieredGatesEngine.verifiedAuxiliaryRuntimeLiterals(environmentPath: gateEnv["PATH"])
        let sbProfile = try WorkspaceSandbox.generateProfile(
            mode: .workspaceWriteOffline,
            workspace: repo.path,
            includeBuildCaches: false,
            privateTempRootOverride: tempRoot.appendingPathComponent("ptmp-gate", isDirectory: true),
            restrictExecToTrustedRoots: true,
            extraExecLiterals: runtimes
        )
        XCTAssertFalse(sbProfile.writableRoots.contains(where: { $0.hasPrefix("/opt/homebrew") || $0.hasPrefix("/usr/local") }))
        if let execStart = sbProfile.sbpl.range(of: "(allow process-exec"),
           let execEnd = sbProfile.sbpl.range(of: "\n)", range: execStart.upperBound..<sbProfile.sbpl.endIndex) {
            let execBlock = String(sbProfile.sbpl[execStart.lowerBound..<execEnd.upperBound])
            XCTAssertFalse(execBlock.contains("(subpath \"/opt/homebrew"), "process-exec must never allow broad /opt/homebrew subpath")
            XCTAssertFalse(execBlock.contains("(subpath \"/usr/local"), "process-exec must never allow broad /usr/local subpath")
        } else {
            XCTFail("Expected (allow process-exec ...) block in restricted SBPL profile")
        }
        if let writeStart = sbProfile.sbpl.range(of: "(allow file-write*"),
           let writeEnd = sbProfile.sbpl.range(of: "(deny file-link)", range: writeStart.upperBound..<sbProfile.sbpl.endIndex) {
            let writeBlock = String(sbProfile.sbpl[writeStart.lowerBound..<writeEnd.lowerBound])
            XCTAssertFalse(writeBlock.contains("/opt/homebrew"), "Seatbelt must never grant file-write* on /opt/homebrew")
            XCTAssertFalse(writeBlock.contains("/usr/local"), "Seatbelt must never grant file-write* on /usr/local")
        } else {
            XCTFail("Expected (allow file-write* ...) block in SBPL profile")
        }

        let engine = makeEngine()
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)

        try git(["checkout", "-q", "-b", "feat/runtime-exec"], in: repo)
        try "runtime check\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "src/app.swift"], in: repo)
        try git(["commit", "-q", "-m", "trigger gates"], in: repo)

        let report = try await engine.run(in: repo.path, tier: .inner, base: "main", verbose: true)
        XCTAssertTrue(report.passed, "Sandboxed runtime gates failed: \(report.entries.map { "\($0.id)=\($0.status):\($0.output ?? $0.summary)" })")
        XCTAssertEqual(report.failedCount, 0)
        XCTAssertEqual(report.ranCount, innerGates.count)
        let pyEntry = try XCTUnwrap(report.entries.first(where: { $0.id == "py-gate" }))
        XCTAssertEqual(pyEntry.status, .passed)
        XCTAssertTrue((pyEntry.output ?? "").contains("py-ok 3"), "Expected python3 output, got: \(pyEntry.output ?? "")")
        if hasNode {
            let nodeEntry = try XCTUnwrap(report.entries.first(where: { $0.id == "node-gate" }))
            XCTAssertEqual(nodeEntry.status, .passed)
            XCTAssertTrue((nodeEntry.output ?? "").contains("node-ok"), "Expected node output, got: \(nodeEntry.output ?? "")")
        }

        // Verify kernel process-exec confinement STILL blocks arbitrary workspace binaries!
        let evilConfig = TieredGatesConfig(
            innerLoop: [TieredCommandGate(id: "evil-gate", label: "Evil workspace exec", paths: ["**"], executable: "make", arguments: ["check-evil"])],
            shipGate: []
        )
        try JSONEncoder().encode(evilConfig).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        let evilLoaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: evilLoaded.repoRoot, configSHA256: evilLoaded.sha256)
        let evilReport = try await engine.run(in: repo.path, tier: .inner, base: "main", verbose: true)
        XCTAssertFalse(evilReport.passed, "Arbitrary workspace binary execution must stay blocked by Seatbelt process-exec allowlist")
        XCTAssertEqual(evilReport.failedCount, 1)
    }

    func testToolchainSandboxAugmentationIsolatesSwiftAndXcodebuildGatesWithoutWeakeningWorkspaceExec() async throws {
        let repo = try makeGitRepo(config: TieredGatesConfig(innerLoop: [], shipGate: []))
        let spmDir = repo.appendingPathComponent("Clients/SampleMac/.spm", isDirectory: true)
        try FileManager.default.createDirectory(at: spmDir, withIntermediateDirectories: true)

        // 1. Swift test augmentation injects --disable-sandbox, isolated scratch/cache paths, and frontend macro flag.
        let testCacheRoot = tempRoot.appendingPathComponent("isolated-gate-caches", isDirectory: true)
        let repoReal = try WorkspaceSandbox.canonicalRealPath(repo.path, requireExisting: true)
        let darwinTmpRaw = try WorkspaceSandbox.canonicalRealPath(NSTemporaryDirectory(), requireExisting: true)
        let darwinTmp = darwinTmpRaw.hasSuffix("/") ? String(darwinTmpRaw.dropLast()) : darwinTmpRaw
        let swiftAug = try TieredGatesEngine.toolchainSandboxAugmentation(
            executable: "/usr/bin/swift",
            arguments: ["test", "--filter", "SampleTests"],
            repoRoot: repo.path,
            workdir: repo.path,
            cacheBaseOverride: testCacheRoot
        )
        XCTAssertEqual(swiftAug.arguments.first, "test")
        XCTAssertTrue(swiftAug.arguments.contains("--build-system"))
        XCTAssertTrue(swiftAug.arguments.contains("--disable-sandbox"))
        XCTAssertTrue(swiftAug.arguments.contains("--scratch-path"))
        XCTAssertTrue(swiftAug.arguments.contains("--cache-path"))
        XCTAssertTrue(swiftAug.arguments.contains("-Xfrontend"))
        XCTAssertFalse(swiftAug.includeDirHelperMachLookup, "Toolchain gates must disable dirhelper so Foundation falls back to per-run TMPDIR")
        XCTAssertTrue(swiftAug.allowPrivateTempManifestExec)
        XCTAssertFalse(swiftAug.extraWritableSubpaths.contains(darwinTmp), "Broad darwinTmp must NEVER be granted writable/readable")
        XCTAssertTrue(swiftAug.extraWritableRegexes.isEmpty, "Swift gates must not require any global shared-temp regex")
        XCTAssertTrue(swiftAug.extraExecRegexes.isEmpty, "Manifest exec regex must be scoped exclusively to per-run privateTempDir")
        XCTAssertTrue(swiftAug.extraExecSubpaths.allSatisfy { $0 != repoReal && !$0.hasPrefix(repoReal + "/") && !repoReal.hasPrefix($0 + "/") },
                      "extraExecSubpaths must never equal or descend into workspace")

        // 2. Xcodebuild augmentation isolates DerivedData/package cache, reuses pre-cloned .spm read-only, and disables nested manifest sandbox.
        let xcodeAug = try TieredGatesEngine.toolchainSandboxAugmentation(
            executable: "/usr/bin/xcodebuild",
            arguments: ["-project", "Clients/SampleMac/SampleMac.xcodeproj", "-scheme", "SampleMac", "build-for-testing"],
            repoRoot: repo.path,
            workdir: repo.path,
            cacheBaseOverride: testCacheRoot
        )
        XCTAssertTrue(xcodeAug.arguments.contains("-derivedDataPath"))
        XCTAssertTrue(xcodeAug.arguments.contains("-packageCachePath"))
        XCTAssertTrue(xcodeAug.arguments.contains("-clonedSourcePackagesDirPath"))
        XCTAssertTrue(xcodeAug.arguments.contains("-disableAutomaticPackageResolution"))
        XCTAssertTrue(xcodeAug.arguments.contains("-IDEPackageSupportDisableManifestSandbox=YES"))
        XCTAssertTrue(xcodeAug.arguments.contains("OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -disable-sandbox"))
        XCTAssertFalse(xcodeAug.includeDirHelperMachLookup)
        XCTAssertNotNil(xcodeAug.manifestWrapperModuleCache)
        XCTAssertFalse(xcodeAug.extraWritableSubpaths.contains(darwinTmp), "Broad darwinTmp must NEVER be granted for xcodebuild")
        XCTAssertFalse(xcodeAug.extraWritableRegexes.contains(where: { $0.contains("TemporaryDirectory") }),
                       "Shared TemporaryDirectory.* prefix must NEVER be granted outside per-run privateTempDir")
        XCTAssertTrue(xcodeAug.extraExecSubpaths.allSatisfy { $0 != repoReal && !$0.hasPrefix(repoReal + "/") && !repoReal.hasPrefix($0 + "/") })

        // 2b. Security negative tests: pre-existing symlink inside gate cache pointing into workspace MUST fail closed,
        // and WorkspaceSandbox.generateProfile MUST refuse any extraExecSubpaths inside workspace descendants!
        let symlinkCacheRoot = tempRoot.appendingPathComponent("symlink-gate-caches", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkCacheRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: symlinkCacheRoot.path)
        let repoHash = String(SHA256.hash(data: Data(repoReal.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16))
        let poisonedLink = symlinkCacheRoot.appendingPathComponent("swift-\(repoHash)")
        try FileManager.default.createSymbolicLink(at: poisonedLink, withDestinationURL: repo.appendingPathComponent("src"))
        XCTAssertThrowsError(
            try TieredGatesEngine.toolchainSandboxAugmentation(
                executable: "/usr/bin/swift",
                arguments: ["test"],
                repoRoot: repo.path,
                workdir: repo.path,
                cacheBaseOverride: symlinkCacheRoot
            ),
            "Symlinked gate cache pointing into workspace must fail closed"
        )
        XCTAssertThrowsError(
            try WorkspaceSandbox.generateProfile(
                mode: .workspaceWriteOffline,
                workspace: repo.path,
                restrictExecToTrustedRoots: true,
                extraExecSubpaths: [repo.appendingPathComponent("src").path]
            ),
            "WorkspaceSandbox must refuse extraExecSubpaths overlapping any workspace descendant"
        )
        XCTAssertThrowsError(
            try WorkspaceSandbox.generateProfile(
                mode: .workspaceWriteOffline,
                workspace: repo.path,
                restrictExecToTrustedRoots: true,
                extraExecLiterals: [repo.appendingPathComponent("src/app.swift").path]
            ),
            "WorkspaceSandbox must refuse extraExecLiterals inside workspace"
        )
        let poisonedStageParent = tempRoot.appendingPathComponent("poisoned-stage-parent")
        try FileManager.default.createSymbolicLink(at: poisonedStageParent, withDestinationURL: repo.appendingPathComponent("src"))
        XCTAssertThrowsError(
            try TieredGatesEngine.stageManifestSwiftcWrapper(
                privateTempDir: tempRoot.path,
                moduleCacheDir: testCacheRoot.path,
                repoRoot: repo.path,
                stageParentOverride: poisonedStageParent
            ),
            "Symlinked gate-staging root overlapping workspace must fail closed"
        )
        let nestedCacheParent = repo.appendingPathComponent("nested-stage", isDirectory: true)
        XCTAssertThrowsError(
            try TieredGatesEngine.stageManifestSwiftcWrapper(
                privateTempDir: tempRoot.path,
                moduleCacheDir: testCacheRoot.path,
                repoRoot: repo.path,
                stageParentOverride: nestedCacheParent
            ),
            "Staging root inside workspace must fail closed"
        )

        // 3. Live Seatbelt execution of `swift --version` succeeds AND cannot read or write another process's
        // `TemporaryDirectory.<nonce>/secret` inside darwinTmp or /private/tmp!
        try requireLiveSeatbeltKernel()
        let nonce = String(UUID().uuidString.prefix(6))
        let canaryDir = URL(fileURLWithPath: darwinTmp).appendingPathComponent("TemporaryDirectory.\(nonce)", isDirectory: true)
        try FileManager.default.createDirectory(at: canaryDir, withIntermediateDirectories: true)
        let canary = canaryDir.appendingPathComponent("secret")
        try "OTHER_APP_TEMP_DATA\n".write(to: canary, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: canaryDir) }

        let swiftConfig = TieredGatesConfig(
            innerLoop: [
                TieredCommandGate(id: "swift-ver", label: "Swift version", paths: ["src/**"], executable: "swift", arguments: ["--version"]),
            ],
            shipGate: []
        )
        try JSONEncoder().encode(swiftConfig).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        try git(["add", ".cantrip/gates.json"], in: repo)
        try git(["commit", "-q", "-m", "add swift-ver gate"], in: repo)
        try git(["checkout", "-q", "-b", "feat/swift-ver"], in: repo)
        try "edit\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "src/app.swift"], in: repo)
        try git(["commit", "-q", "-m", "touch src"], in: repo)

        let engine = makeEngine()
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let run = try await engine.run(in: repo.path, tier: .inner, base: "main", verbose: true)
        XCTAssertTrue(run.passed, "swift --version must pass inside TieredGates offline Seatbelt: \(run.entries.map(\.summary))")

        // Prove the exact Seatbelt profile generated for BOTH swift and xcodebuild blocks BOTH reads AND writes
        // against another process's `TemporaryDirectory.<nonce>/secret` in darwinTmp!
        for aug in [swiftAug, xcodeAug] {
            let wrappedRead = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: "/bin/cat",
                arguments: [canary.path],
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                workspace: repo.path,
                mode: .workspaceWriteOffline,
                backend: .localModel,
                extraReadOnlyLiterals: aug.extraReadOnlyLiterals,
                extraReadOnlySubpaths: aug.extraReadOnlySubpaths,
                extraWritableLiterals: aug.extraWritableLiterals,
                extraWritableSubpaths: aug.extraWritableSubpaths,
                extraWritableRegexes: aug.extraWritableRegexes,
                restrictExecToTrustedRoots: true,
                extraExecLiterals: aug.extraExecLiterals,
                extraExecSubpaths: aug.extraExecSubpaths,
                extraExecRegexes: aug.extraExecRegexes,
                extraMachLookupNames: aug.extraMachLookupNames,
                includeDirHelperMachLookup: aug.includeDirHelperMachLookup,
                allowPrivateTempManifestExec: aug.allowPrivateTempManifestExec
            )
            defer {
                wrappedRead.materializedProfile.cleanup()
                try? FileManager.default.removeItem(atPath: wrappedRead.materializedProfile.profile.privateTempDir)
            }
            let readRes = try ProcessRunner.run(wrappedRead.executableURL.path, wrappedRead.arguments, environment: wrappedRead.environment, directory: repo, errorOutput: .merge, timeout: 10)
            XCTAssertFalse(readRes.succeeded, "Toolchain gate sandbox must deny reading TemporaryDirectory.<nonce>/secret in darwinTmp")
            XCTAssertFalse(readRes.text.contains("OTHER_APP_TEMP_DATA"))

            let wrappedWrite = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: "/bin/sh",
                arguments: ["-c", "echo pwn >> \"\(canary.path)\""],
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                workspace: repo.path,
                mode: .workspaceWriteOffline,
                backend: .localModel,
                extraReadOnlyLiterals: aug.extraReadOnlyLiterals,
                extraReadOnlySubpaths: aug.extraReadOnlySubpaths,
                extraWritableLiterals: aug.extraWritableLiterals,
                extraWritableSubpaths: aug.extraWritableSubpaths,
                extraWritableRegexes: aug.extraWritableRegexes,
                restrictExecToTrustedRoots: true,
                extraExecLiterals: aug.extraExecLiterals,
                extraExecSubpaths: aug.extraExecSubpaths,
                extraExecRegexes: aug.extraExecRegexes,
                extraMachLookupNames: aug.extraMachLookupNames,
                includeDirHelperMachLookup: aug.includeDirHelperMachLookup,
                allowPrivateTempManifestExec: aug.allowPrivateTempManifestExec
            )
            defer {
                wrappedWrite.materializedProfile.cleanup()
                try? FileManager.default.removeItem(atPath: wrappedWrite.materializedProfile.profile.privateTempDir)
            }
            let writeRes = try ProcessRunner.run(wrappedWrite.executableURL.path, wrappedWrite.arguments, environment: wrappedWrite.environment, directory: repo, errorOutput: .merge, timeout: 10)
            XCTAssertFalse(writeRes.succeeded, "Toolchain gate sandbox must deny writing TemporaryDirectory.<nonce>/secret in darwinTmp")
            XCTAssertEqual(try String(contentsOf: canary, encoding: .utf8), "OTHER_APP_TEMP_DATA\n")
        }

        // Prove near-miss /private/tmp files (`Untitled-secret.txt` and short hex `A-B-C-D-E`) are
        // denied for BOTH read and write under the xcodebuild actool regexes.
        let nearMisses = [
            URL(fileURLWithPath: "/private/tmp/Untitled-\(nonce).txt"),
            URL(fileURLWithPath: "/private/tmp/A-B-C-D-E"),
        ]
        for nm in nearMisses {
            try "NEAR_MISS_SECRET\n".write(to: nm, atomically: true, encoding: .utf8)
        }
        defer { for nm in nearMisses { try? FileManager.default.removeItem(at: nm) } }
        for nm in nearMisses {
            let wrappedRead = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: "/bin/cat",
                arguments: [nm.path],
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                workspace: repo.path,
                mode: .workspaceWriteOffline,
                backend: .localModel,
                extraReadOnlyLiterals: xcodeAug.extraReadOnlyLiterals,
                extraReadOnlySubpaths: xcodeAug.extraReadOnlySubpaths,
                extraWritableLiterals: xcodeAug.extraWritableLiterals,
                extraWritableSubpaths: xcodeAug.extraWritableSubpaths,
                extraWritableRegexes: xcodeAug.extraWritableRegexes,
                restrictExecToTrustedRoots: true,
                extraExecLiterals: xcodeAug.extraExecLiterals,
                extraExecSubpaths: xcodeAug.extraExecSubpaths,
                extraExecRegexes: xcodeAug.extraExecRegexes,
                extraMachLookupNames: xcodeAug.extraMachLookupNames,
                includeDirHelperMachLookup: xcodeAug.includeDirHelperMachLookup,
                allowPrivateTempManifestExec: xcodeAug.allowPrivateTempManifestExec
            )
            defer {
                wrappedRead.materializedProfile.cleanup()
                try? FileManager.default.removeItem(atPath: wrappedRead.materializedProfile.profile.privateTempDir)
            }
            let rRes = try ProcessRunner.run(wrappedRead.executableURL.path, wrappedRead.arguments, environment: wrappedRead.environment, directory: repo, errorOutput: .merge, timeout: 10)
            XCTAssertFalse(rRes.succeeded, "Near-miss \(nm.lastPathComponent) must be denied read")
            XCTAssertFalse(rRes.text.contains("NEAR_MISS_SECRET"))

            let wrappedWrite = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: "/bin/sh",
                arguments: ["-c", "echo pwn >> \"\(nm.path)\""],
                baseEnvironment: ["PATH": "/usr/bin:/bin"],
                workspace: repo.path,
                mode: .workspaceWriteOffline,
                backend: .localModel,
                extraReadOnlyLiterals: xcodeAug.extraReadOnlyLiterals,
                extraReadOnlySubpaths: xcodeAug.extraReadOnlySubpaths,
                extraWritableLiterals: xcodeAug.extraWritableLiterals,
                extraWritableSubpaths: xcodeAug.extraWritableSubpaths,
                extraWritableRegexes: xcodeAug.extraWritableRegexes,
                restrictExecToTrustedRoots: true,
                extraExecLiterals: xcodeAug.extraExecLiterals,
                extraExecSubpaths: xcodeAug.extraExecSubpaths,
                extraExecRegexes: xcodeAug.extraExecRegexes,
                extraMachLookupNames: xcodeAug.extraMachLookupNames,
                includeDirHelperMachLookup: xcodeAug.includeDirHelperMachLookup,
                allowPrivateTempManifestExec: xcodeAug.allowPrivateTempManifestExec
            )
            defer {
                wrappedWrite.materializedProfile.cleanup()
                try? FileManager.default.removeItem(atPath: wrappedWrite.materializedProfile.profile.privateTempDir)
            }
            let wRes = try ProcessRunner.run(wrappedWrite.executableURL.path, wrappedWrite.arguments, environment: wrappedWrite.environment, directory: repo, errorOutput: .merge, timeout: 10)
            XCTAssertFalse(wRes.succeeded, "Near-miss \(nm.lastPathComponent) must be denied write")
            XCTAssertEqual(try String(contentsOf: nm, encoding: .utf8), "NEAR_MISS_SECRET\n")
        }
    }

    func testTieredGatesEnforcesSeatbeltOnlyWhenWorkspaceSandboxIsActive() async throws {
        try requireLiveSeatbeltKernel()
        let fm = FileManager.default
        let outsideDir = tempRoot.appendingPathComponent("outside-off-check", isDirectory: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsideFile = outsideDir.appendingPathComponent("marker.txt").path

        let config = TieredGatesConfig(
            innerLoop: [
                TieredCommandGate(id: "write-outside", label: "Write outside marker", paths: ["src/**"], script: "Scripts/write-marker.sh"),
            ],
            shipGate: []
        )
        let repo = try makeGitRepo(config: config)
        try fm.createDirectory(at: repo.appendingPathComponent("Scripts", isDirectory: true), withIntermediateDirectories: true)
        let script = repo.appendingPathComponent("Scripts/write-marker.sh")
        try "#!/bin/sh\necho ok > '\(outsideFile)'\n".write(to: script, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "add marker script"], in: repo)
        try git(["checkout", "-q", "-b", "feat/sandbox-toggle"], in: repo)
        try "changed\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "src/app.swift"], in: repo)
        try git(["commit", "-q", "-m", "touch src"], in: repo)

        // 1. Even when sandboxMode == .off, untrusted .cantrip/gates.json MUST still fail closed (403).
        let offEngine = makeEngine(sandboxModeOverride: .off)
        do {
            _ = try await offEngine.run(in: repo.path, tier: .inner, base: "main", requireTrust: true)
            XCTFail("Untrusted gates.json must fail closed even when WorkspaceSandbox is .off")
        } catch let err as CantripHomeError {
            XCTAssertEqual(err.status, 403)
        }

        // 2. Even when sandboxMode == .off, policy .ask and disallowed /bin/sh MUST still fail closed.
        let loaded = try offEngine.loadConfig(in: repo.path)
        try offEngine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let askPolicy = AgentPolicyDocument(rules: [
            AgentPolicyRule(id: "ask-make", effect: .ask, reason: "Needs approval", commands: ["make"])
        ])
        XCTAssertThrowsError(
            try offEngine.resolveValidatedCommand(
                TieredCommandGate(id: "m", label: "m", paths: ["**"], executable: "make", arguments: ["all"]),
                repoRoot: loaded.repoRoot, policyOverride: askPolicy, approvalOverride: .automatic
            )
        )
        XCTAssertThrowsError(
            try offEngine.resolveValidatedCommand(
                TieredCommandGate(id: "sh", label: "sh", paths: ["**"], executable: "/bin/sh", arguments: ["-c", "true"]),
                repoRoot: loaded.repoRoot
            )
        )

        // 3. When trusted and sandboxMode == .off, gate executes directly without Seatbelt confinement.
        let offRun = try await offEngine.run(in: repo.path, tier: .inner, base: "main", useCache: false)
        XCTAssertTrue(offRun.passed, "Trusted gate must run cleanly without Seatbelt when WorkspaceSandbox is .off: \(offRun.entries.map(\.summary))")
        XCTAssertTrue(fm.fileExists(atPath: outsideFile))
        try? fm.removeItem(atPath: outsideFile)

        // 4. When WorkspaceSandbox is enabled for the tab via WorkspaceSandboxRuntimeRegistry (sandboxModeOverride: nil),
        // TieredGates automatically enforces offline Seatbelt confinement and blocks the outside write with EPERM.
        let tabID = UUID()
        WorkspaceSandboxRuntimeRegistry.shared.syncTab(id: tabID, override: .workspaceWrite, workdir: repo.path)
        defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: tabID) }

        let dynamicEngine = makeEngine(sandboxModeOverride: nil)
        try dynamicEngine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        XCTAssertEqual(dynamicEngine.effectiveSandboxMode(for: loaded.repoRoot, tabID: tabID), .workspaceWrite)
        let sandboxedRun = try await dynamicEngine.run(in: repo.path, tier: .inner, base: "main", useCache: false, tabID: tabID)
        XCTAssertFalse(sandboxedRun.passed, "When tab WorkspaceSandbox is active, TieredGates must confine gates in Seatbelt and block outside writes")
        XCTAssertFalse(fm.fileExists(atPath: outsideFile))

        // 5. Removing the tab override returns to .off and runs cleanly again.
        WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: tabID)
        XCTAssertEqual(dynamicEngine.effectiveSandboxMode(for: loaded.repoRoot, tabID: tabID), .off)
        let offAgain = try await dynamicEngine.run(in: repo.path, tier: .inner, base: "main", useCache: false, tabID: tabID)
        XCTAssertTrue(offAgain.passed)
        XCTAssertTrue(fm.fileExists(atPath: outsideFile))
        try? fm.removeItem(atPath: outsideFile)

        // 6. CLI `resolveGateSandboxModeForCLI`: honors authoritative host IPC response for tab-only sandbox,
        // and fails closed to `.workspaceWriteOffline` when CANTRIP_TAB_ID is set and host IPC is unreachable.
        let ipcActive = CantripCLI.resolveGateSandboxModeForCLI(
            repoDir: loaded.repoRoot,
            requestOverride: { req in
                XCTAssertEqual(req["command"] as? String, "sandbox")
                XCTAssertEqual(req["action"] as? String, "effective-mode")
                return ["mode": "workspace-write"]
            },
            environment: ["CANTRIP_TAB_ID": tabID.uuidString]
        )
        XCTAssertEqual(ipcActive, .workspaceWrite)

        let ipcUnreachableInTab = CantripCLI.resolveGateSandboxModeForCLI(
            repoDir: loaded.repoRoot,
            requestOverride: { _ in throw CantripHomeError(503, "Host offline") },
            environment: ["CANTRIP_TAB_ID": tabID.uuidString]
        )
        XCTAssertEqual(ipcUnreachableInTab, .workspaceWriteOffline, "CLI inside a tab must fail closed when host IPC is unavailable")

        let ipcUnreachableInTerminal = CantripCLI.resolveGateSandboxModeForCLI(
            repoDir: loaded.repoRoot,
            requestOverride: { _ in throw CantripHomeError(503, "Host offline") },
            environment: [:]
        )
        XCTAssertEqual(ipcUnreachableInTerminal, .off, "Standalone terminal CLI falls back to local project policy (.off)")

        // 7. GoalEngine `gate-check` propagates kernel-verified `_verifiedCaller` tab ID into pre-merge TieredGates!
        try "all:\n\t@true\ncheck:\n\t@true\n".write(to: repo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        let shipCfg = TieredGatesConfig(
            innerLoop: [],
            shipGate: [
                TieredCommandGate(id: "write-outside-ship", label: "Write outside ship", paths: ["**"], script: "Scripts/write-marker.sh")
            ]
        )
        try JSONEncoder().encode(shipCfg).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "add ship gate"], in: repo)
        let loadedShip = try TieredGatesEngine().loadConfig(in: repo.path)
        try TieredGatesTrustStore.shared.trust(repoRoot: loadedShip.repoRoot, configSHA256: loadedShip.sha256)
        defer { try? TieredGatesTrustStore.shared.revoke(repoRoot: loadedShip.repoRoot) }

        let goalTabID = UUID()
        WorkspaceSandboxRuntimeRegistry.shared.syncTab(id: goalTabID, override: .workspaceWrite, workdir: loadedShip.repoRoot)
        defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: goalTabID) }

        let prevAllowActions = await MainActor.run { () -> Bool in
            let prev = AppSettings.shared.allowActions
            AppSettings.shared.allowActions = true
            return prev
        }
        defer {
            Task { @MainActor in AppSettings.shared.allowActions = prevAllowActions }
        }

        // Dirty src/app.swift so diff-scoped ship gate `write-outside-ship` actually runs against baseCommit=HEAD.
        try "dirty-for-gate-check\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)

        // With active tab override via _verifiedCaller, GoalEngine gate-check MUST confine the ship gate and fail on outside write!
        let goalReplySandboxed = await GoalEngine.shared.handleCLI([
            "command": "goal",
            "action": "gate-check",
            "path": loadedShip.repoRoot,
            "_verifiedCaller": goalTabID.uuidString,
        ])
        XCTAssertEqual(goalReplySandboxed["ok"] as? Bool, false, "GoalEngine gate-check must enforce tab's active Seatbelt sandbox: \(goalReplySandboxed)")
        XCTAssertFalse((goalReplySandboxed["detail"] as? String ?? "").contains(".prompt"), "Failure must be Seatbelt EPERM, not approval prompt")
        XCTAssertFalse(fm.fileExists(atPath: outsideFile))

        // Unverified caller also fails closed under Seatbelt!
        let goalReplyUnverified = await GoalEngine.shared.handleCLI([
            "command": "goal",
            "action": "gate-check",
            "path": loadedShip.repoRoot,
            "_verifiedCaller": "unverified",
        ])
        XCTAssertEqual(goalReplyUnverified["ok"] as? Bool, false, "Unverified GoalEngine gate-check caller must fail closed under Seatbelt")
        XCTAssertFalse((goalReplyUnverified["detail"] as? String ?? "").contains(".prompt"))
        XCTAssertFalse(fm.fileExists(atPath: outsideFile))

        // With tab override removed (sandbox == .off), GoalEngine gate-check runs trusted ship gate cleanly!
        WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: goalTabID)
        let goalReplyOff = await GoalEngine.shared.handleCLI([
            "command": "goal",
            "action": "gate-check",
            "path": loadedShip.repoRoot,
            "_verifiedCaller": "terminal",
        ])
        XCTAssertEqual(goalReplyOff["ok"] as? Bool, true, "GoalEngine gate-check must pass when WorkspaceSandbox is .off: \(goalReplyOff)")
        XCTAssertTrue(fm.fileExists(atPath: outsideFile))
    }

    // MARK: - Tests: Failure-Only Test Output Compaction Across All 5 Runners

    func testCompactorCollapsesVerbosePassingSwiftTestAndRetainsRawLog() throws {
        let logDir = tempRoot.appendingPathComponent("logs-swift-pass", isDirectory: true)
        let passingLines = (1...60).map { "Test Case '-[Suite.Tests testCase\($0)]' passed (0.002 seconds)." }.joined(separator: "\n")
        let raw = """
        Building for debugging...
        [1/12] Compiling Foo.swift
        \(passingLines)
        Test Suite 'All tests' passed at 2026-12-12 07:45:00.000.
        \t Executed 60 tests, with 0 failures (0 unexpected) in 1.240 (1.250) seconds
        """
        let compacted = TestOutputCompactor.compact(
            output: raw,
            command: "swift test",
            exitCode: 0,
            logDirOverride: logDir
        )
        XCTAssertTrue(compacted.passed)
        XCTAssertEqual(compacted.runner, "swift")
        XCTAssertEqual(compacted.passedCount, 60)
        XCTAssertEqual(compacted.failedCount, 0)
        XCTAssertLessThan(compacted.compactedBytes, compacted.rawBytes / 5)
        XCTAssertTrue(compacted.compactedText.contains("60 passed, 0 failed"))
        let logPath = try XCTUnwrap(compacted.rawLogPath)
        XCTAssertEqual(try String(contentsOfFile: logPath, encoding: .utf8), raw)
    }

    func testCompactorPreservesFailuresAcrossSwiftVitestPytestCargoAndGo() throws {
        let logDir = tempRoot.appendingPathComponent("logs-fail", isDirectory: true)

        // 1. Swift XCTest failure
        let swiftFail = """
        Test Case '-[Suite.Tests testOK1]' passed (0.001 seconds).
        Test Case '-[Suite.Tests testOK2]' passed (0.001 seconds).
        Test Case '-[Suite.Tests testBroken]' started.
        /repo/Tests/FooTests.swift:42: error: -[Suite.Tests testBroken] : XCTAssertEqual failed: ("1") is not equal to ("2")
        Test Case '-[Suite.Tests testBroken]' failed (0.010 seconds).
        \t Executed 3 tests, with 1 failure (0 unexpected) in 0.012 (0.013) seconds
        """
        let sw = TestOutputCompactor.compact(output: swiftFail, command: "swift test", exitCode: 1, logDirOverride: logDir)
        XCTAssertFalse(sw.passed)
        XCTAssertEqual(sw.passedCount, 2)
        XCTAssertEqual(sw.failedCount, 1)
        XCTAssertTrue(sw.compactedText.contains("XCTAssertEqual failed"))
        XCTAssertFalse(sw.compactedText.contains("testOK1"))
        XCTAssertNotNil(sw.rawLogPath)

        // 2. Vitest failure
        let vitestFail = """
         RUN  v4.1.11 /repo
         ✓ tests/a.test.ts (10 tests) 12ms
         FAIL  tests/b.test.ts > math > adds numbers
        AssertionError: expected 3 to be 4
         ❯ tests/b.test.ts:14:18
         Tests  1 failed | 10 passed (11)
         Duration  0.42s
        """
        let vt = TestOutputCompactor.compact(output: vitestFail, command: "npx vitest run", exitCode: 1, logDirOverride: logDir)
        XCTAssertEqual(vt.runner, "vitest")
        XCTAssertEqual(vt.passedCount, 10)
        XCTAssertEqual(vt.failedCount, 1)
        XCTAssertTrue(vt.compactedText.contains("AssertionError: expected 3 to be 4"))
        XCTAssertFalse(vt.compactedText.contains("✓ tests/a.test.ts"))

        // 3. Pytest failure
        let pytestFail = """
        test_a.py::test_ok PASSED
        ==== FAILURES ====
        FAILED test_b.py::test_bad - AssertionError: assert 1 == 2
        E   assert 1 == 2
        ==== 1 failed, 5 passed in 0.31s ====
        """
        let py = TestOutputCompactor.compact(output: pytestFail, command: "pytest", exitCode: 1, logDirOverride: logDir)
        XCTAssertEqual(py.runner, "pytest")
        XCTAssertEqual(py.passedCount, 5)
        XCTAssertEqual(py.failedCount, 1)
        XCTAssertTrue(py.compactedText.contains("assert 1 == 2"))
        XCTAssertFalse(py.compactedText.contains("test_ok PASSED"))

        // 4. Cargo test failure
        let cargoFail = """
        test a::ok ... ok
        test b::bad ... FAILED
        failures:
            b::bad
        thread 'b::bad' panicked at 'assertion left == right failed', src/lib.rs:9:5
        test result: FAILED. 4 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.08s
        """
        let cg = TestOutputCompactor.compact(output: cargoFail, command: "cargo test", exitCode: 1, logDirOverride: logDir)
        XCTAssertEqual(cg.runner, "cargo")
        XCTAssertEqual(cg.passedCount, 4)
        XCTAssertEqual(cg.failedCount, 1)
        XCTAssertTrue(cg.compactedText.contains("panicked at"))
        XCTAssertFalse(cg.compactedText.contains("test a::ok ... ok"))

        // 5. Go test failure
        let goFail = """
        === RUN   TestOK
        --- PASS: TestOK (0.00s)
        === RUN   TestBad
            foo_test.go:19: expected 42 got 0
        --- FAIL: TestBad (0.01s)
        FAIL\texample.com/pkg\t0.02s
        """
        let go = TestOutputCompactor.compact(output: goFail, command: "go test ./...", exitCode: 1, logDirOverride: logDir)
        XCTAssertEqual(go.runner, "go")
        XCTAssertEqual(go.passedCount, 1)
        XCTAssertEqual(go.failedCount, 1)
        XCTAssertTrue(go.compactedText.contains("foo_test.go:19"))
        XCTAssertFalse(go.compactedText.contains("--- PASS: TestOK"))
    }
}
