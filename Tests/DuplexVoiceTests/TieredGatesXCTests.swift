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
            specialistInvoker: specialistInvoker
        )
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
        guard WorkspaceSandbox.isAvailableOnHost else {
            throw XCTSkip("/usr/bin/sandbox-exec is unavailable")
        }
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
