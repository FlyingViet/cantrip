import CryptoKit
import Foundation

private final class StubActionBrokerExecutor: ActionBrokerExecutor, @unchecked Sendable {
    var executedCards: [ActionBrokerCard] = []
    func execute(card: ActionBrokerCard, config: ActionBrokerConfig) async throws -> ActionBrokerExecutionReceipt {
        executedCards.append(card)
        return ActionBrokerExecutionReceipt(detail: "Executed \(card.kind.rawValue)", reference: card.idempotencyKey)
    }
}

extension SessionTabTests {
    @MainActor
    static func testActionBrokerAndBitwardenInjection() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-action-broker-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Prepare a pinned safe script to verify real TOCTOU-safe hash/mode/staging execution.
        let scriptURL = tmp.appendingPathComponent("ping.sh")
        let scriptContent = "#!/bin/sh\necho \"SAFE_OK:$*\"\n"
        try Data(scriptContent.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        let scriptSHA = SHA256.hash(data: Data(scriptContent.utf8)).map { String(format: "%02x", $0) }.joined()

        var config = ActionBrokerConfig()
        config.scripts["ping"] = .init(
            path: scriptURL.path,
            sha256: scriptSHA,
            workingDirectory: tmp.path,
            allowedArgKeys: ["target"],
            timeoutSeconds: 15,
            displayName: "Ping Helper"
        )

        let stub = StubActionBrokerExecutor()
        let broker = ActionBroker.shared
        broker.resetForTesting(storageDir: tmp, config: config, executor: stub)

        // 1. Propose an action card (never auto-executes).
        let proposed = try broker.propose(ActionBrokerProposal(
            kind: .mailSend,
            title: "Follow up on build",
            payload: ActionBrokerPayload(to: ["ops@example.com"], subject: "Status", body: "Build passed cleanly."),
            expiresInMinutes: 30
        ))
        precondition(proposed.state == .pending && proposed.revision == 1 && stub.executedCards.isEmpty)

        // 2. CLI cannot approve!
        let cliDenied = broker.handleCLI(["action": "approve", "id": proposed.id.uuidString])
        precondition((cliDenied["error"] as? String)?.contains("prohibited") == true)

        // 3. Non-human gesture is rejected with 403.
        var nonHumanDenied = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: proposed.revision, payloadDigest: proposed.payloadDigest,
                gesture: "agent_auto", executorLabel: "Bot"
            )
        } catch let err as ActionBrokerError {
            nonHumanDenied = err.status == 403
        }
        precondition(nonHumanDenied, "Non-human gesture must be denied")

        // 4. Edit bumps revision & digest; stale digest/revision approval MUST fail with 409 (TOCTOU defense!).
        let oldDigest = proposed.payloadDigest
        let edited = try broker.edit(
            id: proposed.id,
            newPayload: ActionBrokerPayload(to: ["ops@example.com"], subject: "Status Updated", body: "All tests green.")
        )
        precondition(edited.revision == 2 && edited.payloadDigest != oldDigest)

        var staleRejected = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: 1, payloadDigest: oldDigest,
                gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            staleRejected = err.status == 409
        }
        precondition(staleRejected, "Stale revision/digest approval must be rejected with 409")

        // 5. Valid human approval executes exactly once; replay is rejected with 409.
        let approved = try await broker.approve(
            id: proposed.id, revision: edited.revision, payloadDigest: edited.payloadDigest,
            gesture: "human_ui", executorLabel: "Cantrip iOS"
        )
        precondition(approved.state == .succeeded && stub.executedCards.count == 1)

        var replayRejected = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: edited.revision, payloadDigest: edited.payloadDigest,
                gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            replayRejected = err.status == 409
        }
        precondition(replayRejected, "Double-approval replay must be rejected")

        // 6. Real DefaultActionBrokerExecutor safe_script checks hash, permissions, arg allowlist, and executes staged copy.
        let liveExecutor = DefaultActionBrokerExecutor()
        let scriptCard = try broker.propose(ActionBrokerProposal(
            kind: .safeScript,
            title: "Run Ping",
            payload: ActionBrokerPayload(scriptID: "ping", args: ["target": "health"]),
            expiresInMinutes: 10
        ))
        let receipt = try liveExecutor.runSafeScript(payload: scriptCard.payload, config: config)
        precondition(receipt.reference == "SAFE_OK:--target health", "Expected staged safe script output, got: \(String(describing: receipt.reference))")

        // Tamper script file -> SHA-256 mismatch MUST refuse execution!
        try Data("#!/bin/sh\necho PWNED\n".utf8).write(to: scriptURL)
        var tamperBlocked = false
        do {
            _ = try liveExecutor.runSafeScript(payload: scriptCard.payload, config: config)
        } catch let err as ActionBrokerError {
            tamperBlocked = err.status == 403 && err.message.contains("SHA-256")
        }
        precondition(tamperBlocked, "Tampered safe_script must be refused by SHA-256 check")

        // 7. Watch surface bridge publishes Action Broker card and cancels cleanly.
        let watchCard = try broker.propose(ActionBrokerProposal(
            kind: .reminderCreate,
            title: "Check deploy",
            payload: ActionBrokerPayload(title: "Check deploy"),
            expiresInMinutes: 10
        ))
        let watchSurface = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.actionBrokerSurfaceID(for: watchCard.id))
        precondition(watchSurface != nil && watchSurface?.status == "active")
        _ = try broker.cancel(id: watchCard.id, actor: "watch")
        let resolvedWatch = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.actionBrokerSurfaceID(for: watchCard.id))
        precondition(resolvedWatch?.status == "cancelled")

        // 8. Zero-Exposure Bitwarden Secret Injection (`cantrip secret run --bitwarden ITEM -- CMD`).
        let plan = try BitwardenSecretRunPlan.parse(["--bitwarden", "api-creds", "--field", "API_TOKEN", "--field", "PIN", "--", "/usr/bin/env"])
        precondition(plan?.itemQuery == "api-creds" && plan?.requestedFields == ["API_TOKEN", "PIN"])

        // 8a. Denied approval fails closed BEFORE touching Bitwarden!
        var bwInvocations: [[String]] = []
        let mockBW = BitwardenCLI(executable: "/mock/bw") { args, env, _ in
            bwInvocations.append(args)
            if args.first == "unlock" {
                precondition(env[BitwardenCLI.passwordVariable] == "test-master-pw")
                return ProcessRunner.Result(status: 0, output: Data("mock-session-key\n".utf8), errorOutput: Data(), timedOut: false)
            }
            if args.first == "get" {
                let itemJSON = #"{"id":"item-1","name":"api-creds","fields":[{"name":"API_TOKEN","value":"tok_super_secret_123"},{"name":"PIN","value":"4829"}]}"#
                return ProcessRunner.Result(status: 0, output: Data(itemJSON.utf8), errorOutput: Data(), timedOut: false)
            }
            if args.first == "lock" {
                return ProcessRunner.Result(status: 0, output: Data(), errorOutput: Data(), timedOut: false)
            }
            return ProcessRunner.Result(status: 1, output: Data(), errorOutput: Data("unexpected".utf8), timedOut: false)
        }

        var deniedFailedClosed = false
        do {
            _ = try SecretBitwardenBroker.run(plan!, bitwarden: mockBW, approve: { _ in false })
        } catch let err as SecretCLI.Failure {
            deniedFailedClosed = err.code == 126
        }
        precondition(deniedFailedClosed && bwInvocations.isEmpty, "Denied approval must fail closed without touching Bitwarden")

        // 8b. Approved run strips master pw / BW_SESSION / DYLD_*, injects fields, masks even 4-byte PIN + Base64, and relocks Bitwarden!
        var seenChildEnv: [String: String] = [:]
        var maskedSample = ""
        var maskedBase64 = ""
        let exitStatus = try SecretBitwardenBroker.run(
            plan!,
            bitwarden: mockBW,
            approve: { ctx in
                precondition(ctx.itemName == "api-creds" && !ctx.approvalDigest.isEmpty && !ctx.executableSHA256.isEmpty)
                return true
            },
            passwordProvider: { _ in "test-master-pw" },
            executeChild: { _, _, env, masker in
                seenChildEnv = env
                maskedSample = masker.mask("token=tok_super_secret_123 pin=4829")
                maskedBase64 = masker.mask(Data("tok_super_secret_123".utf8).base64EncodedString())
                return 0
            }
        )
        precondition(exitStatus == 0)
        precondition(seenChildEnv["API_TOKEN"] == "tok_super_secret_123" && seenChildEnv["PIN"] == "4829")
        precondition(seenChildEnv["CANTRIP_BW_MASTER_PASSWORD"] == nil && seenChildEnv["BW_SESSION"] == nil && seenChildEnv["DYLD_INSERT_LIBRARIES"] == nil)
        precondition(!maskedSample.contains("tok_super_secret_123") && !maskedSample.contains("4829"), "All-length masking must redact short 4-byte PIN too: \(maskedSample)")
        precondition(!maskedBase64.contains(Data("tok_super_secret_123".utf8).base64EncodedString()), "Base64-encoded secret must also be redacted")
        precondition(bwInvocations.last?.first == "lock", "Bitwarden must relock immediately after child exits")

        // 8c. Lock failure must surface loudly instead of being silently ignored.
        let failingLockBW = BitwardenCLI(executable: "/mock/bw") { args, _, _ in
            if args.first == "unlock" { return ProcessRunner.Result(status: 0, output: Data("sess\n".utf8), errorOutput: Data(), timedOut: false) }
            if args.first == "get" { return ProcessRunner.Result(status: 0, output: Data(#"{"fields":[{"name":"API_TOKEN","value":"secret_val"}]}"#.utf8), errorOutput: Data(), timedOut: false) }
            return ProcessRunner.Result(status: 1, output: Data(), errorOutput: Data("vault busy".utf8), timedOut: false)
        }
        var lockFailureSurfaced = false
        do {
            _ = try SecretBitwardenBroker.run(
                plan!, bitwarden: failingLockBW,
                approve: { _ in true }, passwordProvider: { _ in "pw" },
                executeChild: { _, _, _, _ in 0 }
            )
        } catch let err as SecretCLI.Failure {
            lockFailureSurfaced = err.message.contains("lock verification failed")
        }
        precondition(lockFailureSurfaced, "Failed Bitwarden relock must surface explicitly")

        print("Action Broker & Zero-Exposure Bitwarden secret injection tests passed")
    }
}
