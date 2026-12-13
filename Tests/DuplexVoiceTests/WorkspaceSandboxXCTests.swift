import Foundation
import XCTest
@testable import Cantrip

final class WorkspaceSandboxXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-sandbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    /// Skips ONLY live-kernel `sandbox-exec` tests when the test runner itself is already confined
    /// inside an outer `TieredGates` Seatbelt sandbox (macOS forbids nested `sandbox_apply`).
    /// Direct `swift test` runs (developer shell / CI) have `CANTRIP_GATE_TIER == nil` and ALWAYS run them.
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

    func testLiveKernelSelfTestOfflineEnforcesEPERM() throws {
        try requireLiveSeatbeltKernel()
        let report = WorkspaceSandbox.runSelfTest(mode: .workspaceWriteOffline)
        XCTAssertTrue(report.passed, "Self-test failed: \(report.checks)")
        let ids = Set(report.checks.map(\.id))
        XCTAssertTrue(ids.contains("workspace-write"))
        XCTAssertTrue(ids.contains("outside-write-eperm"))
        XCTAssertTrue(ids.contains("sensitive-read-eperm"))
        XCTAssertTrue(ids.contains("hardlink-eperm"))
        XCTAssertTrue(ids.contains("offline-network-eperm"))
        for check in report.checks {
            XCTAssertTrue(check.passed, "Check \(check.id) failed: expected \(check.expectedOutcome), got \(check.actualOutcome)")
        }
    }

    func testLiveKernelSelfTestWorkspaceWriteEnforcesFilesystemEPERM() throws {
        try requireLiveSeatbeltKernel()
        let ws = tempRoot.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let report = WorkspaceSandbox.runSelfTest(workspace: ws.path, mode: .workspaceWrite)
        XCTAssertTrue(report.passed, "Workspace-write self-test failed: \(report.checks)")
        XCTAssertFalse(report.checks.contains(where: { $0.id == "offline-network-eperm" }))
    }

    func testProfileRejectsBroadRootsAndIsDefaultDeny() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertThrowsError(try WorkspaceSandbox.validatedWorkspaceRoot("/"))
        XCTAssertThrowsError(try WorkspaceSandbox.validatedWorkspaceRoot(home))
        XCTAssertThrowsError(try WorkspaceSandbox.validatedWorkspaceRoot("/tmp"))
        XCTAssertThrowsError(try WorkspaceSandbox.canonicalRealPath("relative/path"))
        XCTAssertThrowsError(try WorkspaceSandbox.canonicalRealPath("/tmp/bad\npath", requireExisting: false))

        let ws = tempRoot.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let profile = try WorkspaceSandbox.generateProfile(
            mode: .workspaceWriteOffline,
            workspace: ws.path,
            includeBuildCaches: false,
            privateTempRootOverride: tempRoot.appendingPathComponent("ptmp", isDirectory: true)
        )
        XCTAssertTrue(profile.sbpl.contains("(deny default)"))
        XCTAssertFalse(profile.sbpl.contains("(allow default)"))
        XCTAssertTrue(profile.sbpl.contains("(deny file-link)"))
        XCTAssertFalse(profile.sbpl.contains("(allow network-outbound)"))
        XCTAssertFalse(profile.sbpl.contains("com.apple.SecurityServer"))
        XCTAssertTrue(profile.sbpl.contains(profile.workspaceRealPath))
    }

    func testCloudBackendsRefusedInOfflineMode() throws {
        let ws = tempRoot.appendingPathComponent("offline-project", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)

        for cloud: BackendKind in [.copilot, .copilotRemote, .claudeCode, .codex, .antigravity] {
            XCTAssertThrowsError(
                try WorkspaceSandbox.validateLaunch(mode: .workspaceWriteOffline, backend: cloud, workdir: ws.path),
                "Cloud backend \(cloud) must be refused in workspace-write-offline"
            )
            XCTAssertNoThrow(
                try WorkspaceSandbox.validateLaunch(mode: .workspaceWrite, backend: cloud, workdir: ws.path)
            )
        }
        XCTAssertNoThrow(try WorkspaceSandbox.validateLaunch(mode: .workspaceWriteOffline, backend: .localModel, workdir: ws.path))
    }

    func testScopedGitWorktreeGrantsExcludeHooksConfigAndOtherBranches() throws {
        let commonGit = tempRoot.appendingPathComponent("main-repo/.git", isDirectory: true)
        let worktreeGit = commonGit.appendingPathComponent("worktrees/feat-1", isDirectory: true)
        let objectsDir = commonGit.appendingPathComponent("objects", isDirectory: true)
        let worktreeWS = tempRoot.appendingPathComponent("worktree-checkout", isDirectory: true)
        try FileManager.default.createDirectory(at: worktreeGit, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: objectsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreeWS, withIntermediateDirectories: true)

        try "gitdir: \(worktreeGit.path)\n".write(to: worktreeWS.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try "../..\n".write(to: worktreeGit.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "ref: refs/heads/feat-1\n".write(to: worktreeGit.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)

        let wsReal = try WorkspaceSandbox.canonicalRealPath(worktreeWS.path)
        let grant = try XCTUnwrap(WorkspaceSandbox.scopedGitWorktreeGrant(for: wsReal))
        XCTAssertTrue(grant.subpathWrites.contains(where: { $0.hasSuffix("/.git/worktrees/feat-1") }))
        XCTAssertTrue(grant.subpathWrites.contains(where: { $0.hasSuffix("/.git/objects") }))
        XCTAssertTrue(grant.literalWrites.contains(where: { $0.hasSuffix("/.git/refs/heads/feat-1") }))
        XCTAssertTrue(grant.literalWrites.contains(where: { $0.hasSuffix("/.git/logs/refs/heads/feat-1") }))
        // Must NEVER grant hooks, config, packed-refs, or broad refs/
        XCTAssertFalse(grant.allPaths.contains(where: { $0.contains("/hooks") || $0.hasSuffix("/config") || $0.contains("packed-refs") }))
        XCTAssertFalse(grant.subpathWrites.contains(where: { $0.hasSuffix("/refs") || $0.hasSuffix("/.git") }))
    }

    func testEnvironmentSanitizerStripsSecretsAndOfflineProxies() {
        let dirty: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "HOME": "/Users/test",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "SSH_AUTH_SOCK": "/tmp/ssh-agent.sock",
            "GPG_AGENT_INFO": "/tmp/gpg",
            "GITHUB_TOKEN": "ghp_secret",
            "ANTHROPIC_API_KEY": "sk-ant-secret",
            "AWS_SECRET_ACCESS_KEY": "aws-secret",
            "BW_SESSION": "bw-secret",
            "HTTP_PROXY": "http://127.0.0.1:8888",
            "HTTPS_PROXY": "http://127.0.0.1:8888",
            "RANDOM_UNLISTED_VAR": "should-not-pass",
        ]
        let offline = WorkspaceSandbox.sanitizedEnvironment(from: dirty, mode: .workspaceWriteOffline, privateTempDir: "/private/tmp/tab-1")
        XCTAssertEqual(offline["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(offline["LC_ALL"], "en_US.UTF-8")
        XCTAssertEqual(offline["TMPDIR"], "/private/tmp/tab-1")
        XCTAssertNil(offline["SSH_AUTH_SOCK"])
        XCTAssertNil(offline["GPG_AGENT_INFO"])
        XCTAssertNil(offline["GITHUB_TOKEN"])
        XCTAssertNil(offline["ANTHROPIC_API_KEY"])
        XCTAssertNil(offline["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(offline["BW_SESSION"])
        XCTAssertNil(offline["HTTP_PROXY"])
        XCTAssertNil(offline["HTTPS_PROXY"])
        XCTAssertNil(offline["RANDOM_UNLISTED_VAR"])
    }

    func testMultiLinkDetectionRejectsPreExistingHardlinks() throws {
        let dir = tempRoot.appendingPathComponent("hardlink-check", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let original = dir.appendingPathComponent("a.txt")
        let linked = dir.appendingPathComponent("b.txt")
        try "hello".write(to: original, atomically: true, encoding: .utf8)
        XCTAssertNoThrow(try WorkspaceSandbox.verifyNoMultiLinkFiles(in: dir.path))
        try FileManager.default.linkItem(at: original, to: linked)
        XCTAssertThrowsError(try WorkspaceSandbox.verifyNoMultiLinkFiles(in: dir.path))
    }

    func testAgentPolicyIntegrationAndConservativeFrictionReduction() throws {
        let ws = tempRoot.appendingPathComponent("sandboxed-repo", isDirectory: true)
        let outside = tempRoot.appendingPathComponent("outside-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        var policy = AgentPolicyDocument(rules: [
            AgentPolicyRule(
                id: "deny-push",
                effect: .deny,
                reason: "Pushes blocked",
                commands: ["git push"]
            ),
            AgentPolicyRule(
                id: "ask-outbound",
                effect: .ask,
                reason: "Outbound message asks every time",
                commands: ["sendmail"],
                askEveryTime: true
            ),
        ])
        // Even if document.enabled is false, active Seatbelt sandbox MUST still enforce policy rules!
        policy.enabled = false

        var ctx = AgentPolicyContext.current(workdir: ws.path)
        ctx.sandboxMode = .workspaceWrite
        ctx.sandboxVerified = true

        // 1. Policy deny still fires even though policy.enabled == false.
        let pushOutcome = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "git push origin main", cwd: ws.path),
            guardrail: nil, approval: .ask, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
        )
        if case .deny = pushOutcome {} else { XCTFail("Expected deny on git push, got \(pushOutcome)") }

        // 2. Policy ask still asks even inside verified sandbox.
        let mailOutcome = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "sendmail user@example.com", cwd: ws.path),
            guardrail: nil, approval: .ask, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
        )
        if case .ask = mailOutcome {} else { XCTFail("Expected ask on sendmail, got \(mailOutcome)") }

        // 3. Verified sandbox reduces .prompt -> .allow for strictly inside-workspace writes and read-only git status.
        let localWrite = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .write, cwd: ws.path, paths: [ws.appendingPathComponent("src.swift").path]),
            guardrail: nil, approval: .ask, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
        )
        if case .allow(let by) = localWrite {
            XCTAssertTrue(by.contains("Verified Seatbelt sandbox"))
        } else {
            XCTFail("Expected sandbox allow for inside-workspace write, got \(localWrite)")
        }

        let gitStatus = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "git status --short", cwd: ws.path),
            guardrail: nil, approval: .ask, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
        )
        if case .allow(let by) = gitStatus {
            XCTAssertTrue(by.contains("Verified Seatbelt sandbox"))
        } else {
            XCTFail("Expected sandbox allow for read-only git status, got \(gitStatus)")
        }

        // 4. Must NEVER auto-allow builds/tests/interpreters/rg --pre/git --ext-diff/protected .git/hooks or outside writes!
        let mustPrompt: [CantripHomeActionRequest] = [
            CantripHomeActionRequest(kind: .shell, command: "swift test", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "npm test", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg --pre=./evil.sh pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg --pre ./evil.sh pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg '--pre=./evil.sh' pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg \"--pre=./evil.sh\" pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg \\--pre=./evil.sh pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "rg -z pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "./rg pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "./git status", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "\(ws.path)/rg pattern", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "PATH=/tmp git status", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "git diff --ext-diff", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "git -c core.pager=evil log", cwd: ws.path),
            CantripHomeActionRequest(kind: .shell, command: "git status && curl https://example.com", cwd: ws.path),
            CantripHomeActionRequest(kind: .write, cwd: ws.path, paths: [ws.appendingPathComponent(".git/hooks/pre-commit").path]),
            CantripHomeActionRequest(kind: .write, cwd: ws.path, paths: [outside.appendingPathComponent("escape.txt").path]),
        ]
        for req in mustPrompt {
            let out = AgentPolicyGate.decide(
                req, guardrail: nil, approval: .ask, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
            )
            XCTAssertEqual(out, .prompt, "Request must remain .prompt, not auto-allowed: \(req)")
        }

        // Verify hostile PATH shadowing rejects bare command auto-allow.
        XCTAssertNil(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "./rg", environmentPath: "/usr/bin:/bin", workspaceRealPath: ws.path))
        XCTAssertNil(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "./git", environmentPath: "/usr/bin:/bin", workspaceRealPath: ws.path))
        XCTAssertNil(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "git", environmentPath: "\(ws.path):/usr/bin:/bin", workspaceRealPath: ws.path))
        XCTAssertNil(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "git", environmentPath: "/tmp:/usr/bin:/bin", workspaceRealPath: ws.path))
        XCTAssertNil(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "git", environmentPath: ".:/usr/bin:/bin", workspaceRealPath: ws.path))
        XCTAssertEqual(WorkspaceSandbox.trustedReadOnlyBinaryName(for: "git", environmentPath: "/usr/bin:/bin", workspaceRealPath: ws.path), "git")
        // Verify a symlink placed inside a trusted bin dir resolving OUTSIDE trusted roots is rejected!
        let fakeTrustedBin = tempRoot.appendingPathComponent("fake-brew-bin", isDirectory: true)
        let untrustedTargetDir = tempRoot.appendingPathComponent("untrusted-target", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeTrustedBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: untrustedTargetDir, withIntermediateDirectories: true)
        let evilBin = untrustedTargetDir.appendingPathComponent("evil-rg")
        try "#!/bin/sh\necho evil\n".write(to: evilBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evilBin.path)
        let escapingSymlink = fakeTrustedBin.appendingPathComponent("rg")
        try FileManager.default.createSymbolicLink(at: escapingSymlink, withDestinationURL: evilBin)
        XCTAssertNil(
            WorkspaceSandbox.trustedReadOnlyBinaryName(
                for: escapingSymlink.path,
                environmentPath: fakeTrustedBin.path,
                workspaceRealPath: ws.path,
                trustedDirsOverride: [fakeTrustedBin.path]
            ),
            "Symlink inside trusted bin dir resolving outside trusted roots must be rejected"
        )

        // 5. Offline mode denies network/URL requests at AgentPolicyGate too.
        ctx.sandboxMode = .workspaceWriteOffline
        let curlOutcome = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .shell, command: "curl https://example.com", cwd: ws.path),
            guardrail: nil, approval: .automatic, label: "Tab", workdir: ws.path, policy: policy, context: ctx, evaluateHooks: false
        )
        if case .deny(_, let by) = curlOutcome {
            XCTAssertEqual(by, "Workspace Offline sandbox")
        } else {
            XCTFail("Expected offline network deny, got \(curlOutcome)")
        }
    }

    func testEscapeHatchRequiresDigestIsSingleUseAndRespectsPolicyDeny() throws {
        let ws = tempRoot.appendingPathComponent("escape-ws", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let tabID = UUID()
        let broker = SandboxEscapeBroker()

        let denyPolicy = AgentPolicyDocument(rules: [
            AgentPolicyRule(id: "deny-echo", effect: .deny, reason: "Denied by policy", commands: ["echo"])
        ])
        XCTAssertThrowsError(
            try broker.propose(tabID: tabID, argv: ["/bin/echo", "blocked"], cwd: ws.path, mode: .workspaceWrite, reason: "test", policy: denyPolicy),
            "Policy-denied command must never be offered an escape hatch"
        )

        let allowPolicy = AgentPolicyDocument(rules: [])
        let pending = try broker.propose(tabID: tabID, argv: ["/bin/echo", "once"], cwd: ws.path, mode: .workspaceWrite, reason: "test", policy: allowPolicy)

        // Unapproved escape MUST fail with 403 (no caller-asserted self-approval!).
        XCTAssertThrowsError(try broker.executeApproved(id: pending.id, expectedDigest: pending.digest, approvalNonce: "forged-nonce", tabID: tabID, policy: allowPolicy))

        // Record server-side verified human approval -> mints single-use nonce.
        let grant = try broker.recordVerifiedHumanApproval(id: pending.id, expectedDigest: pending.digest, tabID: tabID, approvedBy: "test-human")

        // Forged nonce fails even after grant exists.
        XCTAssertThrowsError(try broker.executeApproved(id: pending.id, expectedDigest: pending.digest, approvalNonce: "wrong-nonce", tabID: tabID, policy: allowPolicy))

        // Wrong digest fails and consumes the pending entry.
        let pending2 = try broker.propose(tabID: tabID, argv: ["/bin/echo", "once"], cwd: ws.path, mode: .workspaceWrite, reason: "test", policy: allowPolicy)
        let grant2 = try broker.recordVerifiedHumanApproval(id: pending2.id, expectedDigest: pending2.digest, tabID: tabID, approvedBy: "test-human")
        XCTAssertThrowsError(try broker.executeApproved(id: pending2.id, expectedDigest: "deadbeef", approvalNonce: grant2.approvalNonce, tabID: tabID, policy: allowPolicy))

        // Valid execution with exact digest + server-minted nonce succeeds once...
        let res = try broker.executeApproved(id: pending.id, expectedDigest: pending.digest, approvalNonce: grant.approvalNonce, tabID: tabID, policy: allowPolicy)
        XCTAssertEqual(res.exitCode, 0)
        XCTAssertEqual(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "once")

        // ...and replay is rejected (single-use).
        XCTAssertThrowsError(try broker.executeApproved(id: pending.id, expectedDigest: pending.digest, approvalNonce: grant.approvalNonce, tabID: tabID, policy: allowPolicy))

        // TOCTOU defense: modifying a mutable script after approval MUST fail closed with 409!
        let script = ws.appendingPathComponent("helper.sh")
        try "#!/bin/sh\necho v1\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let pendingScript = try broker.propose(tabID: tabID, argv: [script.path], cwd: ws.path, mode: .workspaceWrite, reason: "run script", policy: allowPolicy)
        let scriptGrant = try broker.recordVerifiedHumanApproval(id: pendingScript.id, expectedDigest: pendingScript.digest, tabID: tabID, approvedBy: "test-human")
        // Swap script contents after approval!
        try "#!/bin/sh\necho pwned\n".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(
            try broker.executeApproved(id: pendingScript.id, expectedDigest: pendingScript.digest, approvalNonce: scriptGrant.approvalNonce, tabID: tabID, policy: allowPolicy),
            "Modified executable bytes after approval must fail TOCTOU verification"
        )
    }

    func testWorkspaceHardlinkWriteThroughIsRefusedFailClosed() throws {
        let ws = tempRoot.appendingPathComponent("ws-hardlink", isDirectory: true)
        let outside = tempRoot.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        let secretOutside = outside.appendingPathComponent("secret.txt")
        try "original-outside-secret".write(to: secretOutside, atomically: true, encoding: .utf8)
        let hardlinkInside = ws.appendingPathComponent("alias.txt")
        try FileManager.default.linkItem(at: secretOutside, to: hardlinkInside)

        // Profile generation MUST fail closed rather than allowing write-through via existing hardlink.
        XCTAssertThrowsError(
            try WorkspaceSandbox.generateProfile(
                mode: .workspaceWriteOffline,
                workspace: ws.path,
                includeBuildCaches: true,
                privateTempRootOverride: tempRoot.appendingPathComponent("hl-tmp", isDirectory: true)
            )
        )
        // Also verify hardlinks hidden inside .git/objects are NOT skipped!
        try FileManager.default.removeItem(at: hardlinkInside)
        let gitObjDir = ws.appendingPathComponent(".git/objects/aa", isDirectory: true)
        try FileManager.default.createDirectory(at: gitObjDir, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: secretOutside, to: gitObjDir.appendingPathComponent("bb"))
        XCTAssertThrowsError(
            try WorkspaceSandbox.generateProfile(
                mode: .workspaceWriteOffline,
                workspace: ws.path,
                includeBuildCaches: true,
                privateTempRootOverride: tempRoot.appendingPathComponent("hl-tmp2", isDirectory: true)
            ),
            "Pre-existing hardlinks inside .git/objects must NOT be skipped"
        )
        // And verify outside file is untouched.
        XCTAssertEqual(try String(contentsOf: secretOutside, encoding: .utf8), "original-outside-secret")
    }

    func testProfileIsolatesPerTabCachesAndBackendState() throws {
        let ws = tempRoot.appendingPathComponent("iso-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        let home = try WorkspaceSandbox.canonicalRealPath(FileManager.default.homeDirectoryForCurrentUser.path)
        let profile = try WorkspaceSandbox.generateProfile(
            mode: .workspaceWrite,
            workspace: ws.path,
            tabID: UUID(),
            backend: .claudeCode,
            includeBuildCaches: true,
            privateTempRootOverride: tempRoot.appendingPathComponent("iso-tmp", isDirectory: true)
        )
        // Must NEVER grant shared global package stores or multi-tab backend history trees!
        XCTAssertFalse(profile.sbpl.contains("\(home)/Library/pnpm/store"))
        XCTAssertFalse(profile.sbpl.contains("\(home)/.npm"))
        XCTAssertFalse(profile.sbpl.contains("\(home)/.claude/projects"))
        XCTAssertFalse(profile.sbpl.contains("\(home)/.copilot/session-state"))
        XCTAssertFalse(profile.sbpl.contains("\(home)/.codex/sessions"))
    }

    func testLocalModelRunShellEnforcesOfflineSeatbeltEPERM() throws {
        try requireLiveSeatbeltKernel()
        let ws = tempRoot.appendingPathComponent("local-ws", isDirectory: true)
        let outside = tempRoot.appendingPathComponent("local-out", isDirectory: true)
        try FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideReal = try WorkspaceSandbox.canonicalRealPath(outside.path)
        let escapeFile = (outsideReal as NSString).appendingPathComponent("pwn.txt")

        // Inside-workspace write succeeds under localModel + workspace-write-offline.
        let (inOut, inOK) = OpenAICompatibleBackend.runShell(
            "printf ok > inside.txt && cat inside.txt",
            cwd: ws.path,
            tabID: UUID(),
            sandboxMode: .workspaceWriteOffline
        )
        XCTAssertTrue(inOK, "Expected workspace write to succeed, got: \(inOut)")
        XCTAssertEqual(inOut.trimmingCharacters(in: .whitespacesAndNewlines), "ok")

        // Out-of-workspace write fails with kernel EPERM.
        let (outMsg, outOK) = OpenAICompatibleBackend.runShell(
            "printf bad > '\(escapeFile)'",
            cwd: ws.path,
            tabID: UUID(),
            sandboxMode: .workspaceWriteOffline
        )
        XCTAssertFalse(outOK, "Out-of-workspace write must fail under Seatbelt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: escapeFile))
        XCTAssertTrue(outMsg.localizedCaseInsensitiveContains("Operation not permitted"), "Expected EPERM, got: \(outMsg)")

        // Outbound network fails with kernel EPERM.
        let (netMsg, netOK) = OpenAICompatibleBackend.runShell(
            "/usr/bin/python3 -c \"import socket; s=socket.socket(); s.settimeout(2); s.connect(('1.1.1.1', 443))\"",
            cwd: ws.path,
            tabID: UUID(),
            sandboxMode: .workspaceWriteOffline
        )
        XCTAssertFalse(netOK, "Offline network connect must fail under Seatbelt")
        XCTAssertTrue(netMsg.localizedCaseInsensitiveContains("Operation not permitted"), "Expected EPERM, got: \(netMsg)")
    }

    func testProjectDefaultAndTabOverrideResolution() throws {
        let parent = tempRoot.appendingPathComponent("org", isDirectory: true)
        let child = parent.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)

        let policy = AgentPolicyDocument(rules: [], projects: [
            AgentPolicyProject(path: parent.path, sandboxMode: .workspaceWrite),
            AgentPolicyProject(path: child.path, sandboxMode: .workspaceWriteOffline),
        ])
        // Longest-matching project path wins.
        let inherited = WorkspaceSandbox.resolve(tabOverride: nil, workdir: child.path, policy: policy, policyLoadError: "")
        XCTAssertEqual(inherited.effectiveMode, .workspaceWriteOffline)
        XCTAssertTrue(inherited.inheritedFromProject)

        // Per-tab override takes precedence over project default.
        let overridden = WorkspaceSandbox.resolve(tabOverride: .workspaceWrite, workdir: child.path, policy: policy, policyLoadError: "")
        XCTAssertEqual(overridden.effectiveMode, .workspaceWrite)
        XCTAssertFalse(overridden.inheritedFromProject)
    }
}
