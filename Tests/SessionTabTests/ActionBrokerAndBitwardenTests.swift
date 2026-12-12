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

        // 2. CLI cannot approve AND CLI snapshots never expose approvalNonce!
        let cliList = broker.handleCLI(["action": "list"])
        let cliFirst = (cliList["actions"] as? [[String: Any]])?.first
        precondition(cliFirst?["approvalNonce"] == nil, "CLI snapshot must never expose approvalNonce")
        let cliDenied = broker.handleCLI(["action": "approve", "id": proposed.id.uuidString])
        precondition((cliDenied["error"] as? String)?.contains("prohibited") == true)

        // 3. Non-human gesture or invalid approvalNonce is rejected.
        var nonHumanDenied = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: proposed.revision, payloadDigest: proposed.payloadDigest,
                approvalNonce: proposed.approvalNonce, gesture: "agent_auto", executorLabel: "Bot"
            )
        } catch let err as ActionBrokerError {
            nonHumanDenied = err.status == 403
        }
        precondition(nonHumanDenied, "Non-human gesture must be denied")

        var badNonceDenied = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: proposed.revision, payloadDigest: proposed.payloadDigest,
                approvalNonce: "forged-nonce", gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            badNonceDenied = err.status == 409
        }
        precondition(badNonceDenied, "Forged approvalNonce must be rejected with 409")

        // 4. Edit bumps revision, digest & nonce; stale digest/revision/nonce approval MUST fail with 409 (TOCTOU defense!).
        let oldDigest = proposed.payloadDigest
        let oldNonce = proposed.approvalNonce
        let edited = try broker.edit(
            id: proposed.id,
            newPayload: ActionBrokerPayload(to: ["ops@example.com"], subject: "Status Updated", body: "All tests green.")
        )
        precondition(edited.revision == 2 && edited.payloadDigest != oldDigest && edited.approvalNonce != oldNonce)

        var staleRejected = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: 1, payloadDigest: oldDigest,
                approvalNonce: oldNonce, gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            staleRejected = err.status == 409
        }
        precondition(staleRejected, "Stale revision/digest approval must be rejected with 409")

        // 5. Valid human approval executes exactly once; replay is rejected with 409.
        let approved = try await broker.approve(
            id: proposed.id, revision: edited.revision, payloadDigest: edited.payloadDigest,
            approvalNonce: edited.approvalNonce, gesture: "human_ui", executorLabel: "Cantrip iOS"
        )
        precondition(approved.state == .succeeded && stub.executedCards.count == 1)

        var replayRejected = false
        do {
            _ = try await broker.approve(
                id: proposed.id, revision: edited.revision, payloadDigest: edited.payloadDigest,
                approvalNonce: edited.approvalNonce, gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            replayRejected = err.status == 409
        }
        precondition(replayRejected, "Double-approval replay must be rejected")

        // 5b. Mutating config between proposal and approval MUST fail manifest verification with 409!
        let manifestCard = try broker.propose(ActionBrokerProposal(
            kind: .safeScript,
            title: "Pinned Manifest Check",
            payload: ActionBrokerPayload(scriptID: "ping", args: ["target": "ok"]),
            expiresInMinutes: 10
        ))
        var mutatedCfg = config
        mutatedCfg.scripts["ping"]?.sha256 = String(repeating: "0", count: 64)
        broker.configProvider = { mutatedCfg }
        var manifestDriftBlocked = false
        do {
            _ = try await broker.approve(
                id: manifestCard.id, revision: manifestCard.revision, payloadDigest: manifestCard.payloadDigest,
                approvalNonce: manifestCard.approvalNonce, gesture: "human_ui", executorLabel: "Cantrip iOS"
            )
        } catch let err as ActionBrokerError {
            manifestDriftBlocked = err.status == 409 && err.message.contains("configuration changed")
        }
        precondition(manifestDriftBlocked, "Config mutation after proposal must invalidate approval with 409")
        broker.configProvider = { config }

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

        // 7. Watch surface bridge publishes Action Broker card; bearer + forged Watch headers MUST get 403 and leave card untouched!
        let watchCard = try broker.propose(ActionBrokerProposal(
            kind: .reminderCreate,
            title: "Check deploy",
            payload: ActionBrokerPayload(title: "Check deploy"),
            expiresInMinutes: 10
        ))
        let watchSurface = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.actionBrokerSurfaceID(for: watchCard.id))
        precondition(watchSurface != nil && watchSurface?.status == "active")

        let server = RemoteControlServer(manager: SessionManager())
        let port = Int.random(in: 22_000...46_000)
        let bearerToken = UUID().uuidString
        server.start(port: port, token: bearerToken, servesLAN: false)
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(port)")!
        let httpCfg = URLSessionConfiguration.ephemeral
        httpCfg.timeoutIntervalForRequest = 5
        let httpClient = URLSession(configuration: httpCfg)
        defer { httpClient.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 250_000_000)

        var forgedWatchReq = URLRequest(url: URL(string: "/api/v1/voice/inputs/\(watchCard.id.uuidString)", relativeTo: baseURL)!)
        forgedWatchReq.httpMethod = "POST"
        forgedWatchReq.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        forgedWatchReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        forgedWatchReq.setValue("forged-watch-id", forHTTPHeaderField: "X-Cantrip-Device")
        forgedWatchReq.setValue("forged-sig", forHTTPHeaderField: "X-Cantrip-Signature")
        forgedWatchReq.setValue(String(Int(Date().timeIntervalSince1970)), forHTTPHeaderField: "X-Cantrip-Timestamp")
        forgedWatchReq.httpBody = Data(#"{"decision":"approve"}"#.utf8)
        let (_, forgedResp) = try await httpClient.data(for: forgedWatchReq)
        precondition((forgedResp as! HTTPURLResponse).statusCode == 403,
                     "Bearer + forged Watch headers must return 403")
        precondition(broker.card(id: watchCard.id)?.state == .pending,
                     "Forged Watch approval must leave Action Broker card untouched")

        // Edit via plain bearer token must NOT leak approvalNonce in response!
        var editReq = URLRequest(url: URL(string: "/api/v1/actions/\(watchCard.id.uuidString)/edit", relativeTo: baseURL)!)
        editReq.httpMethod = "POST"
        editReq.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        editReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        editReq.httpBody = Data(#"{"payload":{"title":"Check deploy edited"}}"#.utf8)
        let (editData, editResp) = try await httpClient.data(for: editReq)
        precondition((editResp as! HTTPURLResponse).statusCode == 200)
        let editJSON = (try? JSONSerialization.jsonObject(with: editData) as? [String: Any]) ?? [:]
        let editActionObj = editJSON["action"] as? [String: Any]
        precondition(editActionObj?["approvalNonce"] == nil,
                     "Plain bearer edit response must never leak approvalNonce")

        // Valid P-256 signed Watch request (NO bearer token) approves and executes cleanly without double-verify replay failure!
        let watchKey = P256.Signing.PrivateKey()
        let reg = try server.watchDevices.register(
            name: "Test Watch",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        )
        defer { _ = try? server.watchDevices.remove(reg.device.id) }
        let approvePath = "/api/v1/voice/inputs/\(watchCard.id.uuidString)"
        let approveBody = Data(#"{"decision":"approve"}"#.utf8)
        let nowSec = String(Int(Date().timeIntervalSince1970))
        let watchNonce = "watch-nonce-\(UUID().uuidString)"
        let canonical = DeviceSignature.canonical(
            method: "POST", target: approvePath, time: nowSec, nonce: watchNonce, body: approveBody
        )
        let sigData = try watchKey.signature(for: Data(canonical.utf8)).derRepresentation
        var signedWatchReq = URLRequest(url: URL(string: approvePath, relativeTo: baseURL)!)
        signedWatchReq.httpMethod = "POST"
        signedWatchReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        signedWatchReq.setValue(reg.device.id.uuidString, forHTTPHeaderField: DeviceSignature.deviceHeader)
        signedWatchReq.setValue(nowSec, forHTTPHeaderField: DeviceSignature.timeHeader)
        signedWatchReq.setValue(watchNonce, forHTTPHeaderField: DeviceSignature.nonceHeader)
        signedWatchReq.setValue(sigData.base64EncodedString(), forHTTPHeaderField: DeviceSignature.signatureHeader)
        signedWatchReq.httpBody = approveBody
        let (_, watchApproveResp) = try await httpClient.data(for: signedWatchReq)
        precondition((watchApproveResp as! HTTPURLResponse).statusCode == 200,
                     "Valid P-256 signed Watch approval must succeed with 200")
        try await waitForJournalTest { broker.card(id: watchCard.id)?.state == .succeeded }
        let resolvedWatch = WatchSurfaceStore.shared.surface(id: WatchSurfaceBuilder.actionBrokerSurfaceID(for: watchCard.id))
        precondition(resolvedWatch?.status == "succeeded", "Watch surface should transition to succeeded after signed Watch approval")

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
