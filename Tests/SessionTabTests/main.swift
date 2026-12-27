import Foundation
import ImageIO
import JavaScriptCore
import os
import UniformTypeIdentifiers

@main
struct SessionTabTests {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--cantrip-askpass" { exit(RemoteAskpass.runHelper()) }
        if CommandLine.arguments.dropFirst().first == "--build-queue-run" { exit(runBuildQueueHelper(CommandLine.arguments)) }
        if CommandLine.arguments.dropFirst().first == AntigravityHook.helperArgument { exit(AntigravityHook.runHelper()) }
        if CommandLine.arguments.dropFirst().first == AgentPolicyBackstop.hookArgument {
            let client = CommandLine.arguments.dropFirst(2).first ?? "copilot"
            print(AgentPolicyBackstop.runHelper(client: client, input: FileHandle.standardInput.readDataToEndOfFile()))
            exit(0)
        }
        // Texts leave out the time zone when it is this Mac's: the same one on every machine.
        setenv("TZ", "America/Los_Angeles", 1)
        tzset()
        // Exec a fresh process so Foundation resolves every data path under the
        // temporary home before any app singleton or UserDefaults is created.
        guard ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_HOME"] != nil else {
            if ProcessInfo.processInfo.environment["CANTRIP_STEERING_LIVE_TEST"] == "1" {
                try await testCopilotLiveSteering()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_RECOVERY_LIVE_TEST"] == "1" {
                try await testCopilotRuntimeRecoveryLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_SENDNOW_LIVE_TEST"] == "1" {
                try await testQueueSendNowLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_NARRATION_LIVE_TEST"] == "1" {
                try await testReplyVisibilityLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_STARTFRESH_LIVE_TEST"] == "1" {
                try await testStartFreshLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_WATCHER_LIVE_TEST"] == "1" {
                try await testBackgroundWatcherLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_OPENAI_LIVE_TEST"] == "1" {
                try await testOpenAIEndpointLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_POLICY_LIVE_TEST"] == "1" {
                try await testAgentPolicyLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_TABASK_LIVE_TEST"] == "1" {
                try await testTabAskLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_CODEX_LIVE_TEST"] == "1" {
                try await testCodexLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_HOME_LIVE_TEST"] == "1" {
                try await testCantripHomeLive()
                return
            }
            if ProcessInfo.processInfo.environment["CANTRIP_QUOTA_LIVE_TEST"] == "1" {
                let result = await withCheckedContinuation { continuation in
                    QuotaFetcher.fetchCopilotQuota { continuation.resume(returning: $0) }
                }
                let account = try result.get()
                precondition(!account.buckets.isEmpty)
                print("Live Copilot account: \(account.primary?.summary ?? "No primary allowance")")
            }
            func start(_ extra: [String: String]) throws -> (Process, () -> Void) {
                let home = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cantrip-tab-tests-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                // Always a private copy: a binary in a folder macOS reads as a bundle (a checkout with an
                // Info.plist) takes that bundle's ID, and Cantrip's would point every test at Cantrip's
                // real settings. The copy's folder holds nothing else, so the run's settings are its own.
                let source = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
                    .resolvingSymlinksInPath()
                // Preferences go by the binary's name and a temporary HOME doesn't move them, so two
                // runs of one binary would share, and delete, each other's settings.
                let binary = home.appendingPathComponent(".bin", isDirectory: true)
                    .appendingPathComponent("\(source.lastPathComponent)-\(getpid())")
                try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: source, to: binary)
                let process = Process()
                process.executableURL = binary
                var environment = ProcessInfo.processInfo.environment
                environment["CFFIXED_USER_HOME"] = home.path
                environment["HOME"] = home.path
                environment["CANTRIP_TAB_TEST_HOME"] = home.path
                process.environment = environment.merging(extra) { $1 }
                try process.run()
                return (process, {
                    removeTestPreferences(domain: binary.lastPathComponent)
                    try? FileManager.default.removeItem(at: home)
                })
            }
            guard ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == nil else {
                let (process, cleanUp) = try start([:])
                process.waitUntilExit()
                cleanUp()
                exit(process.terminationStatus)
            }
            let outcome = try SuiteRunner.runAll(start: start)
            print(outcome.summary)
            exit(outcome.failed.isEmpty ? 0 : 1)
        }
        let home = ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_HOME"]!
        // A stand-in for a tab's `cantrip schedule wait -- …` (UpcomingWaitTests): start the waiter, print it, exit.
        if let command = ProcessInfo.processInfo.environment["CANTRIP_TEST_START_WAITER"] {
            let waiter = try CantripCLI.startWaiter(["/bin/sh", "-c", command])
            print("\(waiter.pid)\t\(waiter.output)\t\(waiter.status)")
            exit(0)
        }
        precondition(Bundle.main.bundleIdentifier == nil,
                     "Tests must not run with a bundle ID (\(Bundle.main.bundlePath)): its settings would be an app's")
        precondition(FileManager.default.homeDirectoryForCurrentUser.path == home)
        precondition(SessionManager.chatsDir.path.hasPrefix(home + "/"))
        // Queue planning and routing never reach the real Copilot CLI here.
        AppSettings.shared.copilotPath = "/usr/bin/false"
        // Keep Proactive Scout from spawning uninvited background runs during daytime tests.
        _ = try? HomeSuggestions.shared.updateConfig(.init(
            enabled: false, intervalMinutes: nil, quietHoursStart: nil, quietHoursEnd: nil,
            dailyPushLimit: nil, focusGoals: nil, model: nil, clearModel: nil
        ))
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "copilot-sdk" {
            try await testCopilotSteering()
            try await testCopilotModels()
            try await testCopilotUsage()
            try await testCopilotRuntimeRecovery()
            try await testCopilotDiscoveryCache()
            try testCopilotRuntimeActivity()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "backend-updates" {
            try await testBackendUpdates()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "upcoming-waits" {
            try await testUpcomingWaits()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "tab-control" {
            try await testLiveTabSteerAndCleanPause()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "action-broker" {
            try await testActionBrokerAndBitwardenInjection()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "triggers" {
            try await testEventAndThresholdTriggers()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "handoff-batch" {
            try await testMultiItemHandoffBatchingAndChaining()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "hardware-leases" {
            try await testHardwareAwareLeases()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "six-features" {
            try await testLiveTabSteerAndCleanPause()
            try await testActionBrokerAndBitwardenInjection()
            try await testEventAndThresholdTriggers()
            try await testMultiItemHandoffBatchingAndChaining()
            try await testHardwareAwareLeases()
            try await testRunMetricAndVisualDiffLedger()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "run-ledger" {
            try await testRunMetricAndVisualDiffLedger()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "activity-timeline" {
            try await testActivityTimelineAndTimestamps()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "wait-queue-suite" {
            try await testUpcomingWaits()
            try await testWaitNoticesDuringTurn()
            try await testHeldQueueDoesNotHoldUpdate()
            try await testQueueManagementAndGracefulRestart()
            try await testStopPausesTheQueue()
            try await testQueueSendNow()
            try await testQueueGrouping()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "remote-http" {
            try await testRemoteHistory()
            try await testRemoteCompression()
            try await testRemoteEntityTags()
            try await testRemoteStepSummaries()
            try await testRemoteLiveCardsSeparate()
            try testRemoteWebRevalidation()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "start-fresh" {
            try await testStartFresh()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "maintenance" {
            try await testRemoteMaintenance()
            try await testRemoteMaintenanceRelease()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_PRIVACY_CLASSIFIER_LIVE_TEST"] == "1" {
            try await testPrivacyClassifierLive()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_LOCAL_PROFILE_LIVE_TEST"] == "1" {
            try await testHomeLocalLive()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "tab-backend" {
            try await testSessionModelSettings()
            try await testTabBackend()
            try await testUsageLimitFallback()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "usage-read-lift" {
            try await testUsageReadLiftsLimits()
            try await testPerModelUsageLimits()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "per-model-limits" {
            try await testPerModelUsageLimits()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "usage-reads" {
            try await testCopilotUsage()
            try await testClaudeUsage()
            try await testAntigravityUsage()
            try await testCodexBackend()
            try await testUsageReadLiftsLimits()
            try await testPerModelUsageLimits()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "claude-model-names" {
            try await testSessionModelSettings()   // the web page's picker
            try await testClaudeModelNames()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "silent-backend" {
            try await testSilentBackendRuns()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "empty-turn" {
            try await testEmptyTurnFailsOver()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "outage-failover" {
            try await testOutageFailover()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "gateway-failover" {
            try await testGatewayFailover()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "failover-suite" {
            try await testOutageFailover()
            try await testGatewayFailover()
            try await testRunContinuity()
            try await testModelTiers()
            try await testBackendStatus()
            try await testOpenAIEndpoint()
            try await testRunWatchdog()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "donewhen-router" {
            try await testDoneWhenRouterFallback()
            try await testCantripHomeDoneWhen()
            try await testCantripHomeDoneWhenRechecks()
            try await testCantripHomeProvedLater()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "prompt-efficiency" {
            try await testModelTiers()
            try await testCantripHomeDoneWhen()
            try await testCantripHomeDoneWhenRechecks()
            try await testWaitingTabSnapshotAndHomeSummary()
            try await testPromptPreparation()
            try await testPromptUsage()
            try testHomeLocalProfile()
            try testHomeRepeatedData()
            try await testMemoryFollowUpQueries()
            try await testClaudeBackendParity()
            try await testCodexBackend()
            try await testCopilotRuntimeRecovery()
            try await testUsageLimitFallback()
            try await testPrivacyGate()
            try await testPrivacyContentRouting()
            print("Prompt efficiency: preparation, usage, memory, backend continuity, fallback and privacy passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "home-tokens" {
            try testHomeLocalProfile()
            try testHomeRepeatedData()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "tab-ask" {
            try await testTabInsight()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "work" {
            try testSubagentPlacement()
            try await testReplyWorkSplit()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "reasoning-steps" {
            try testLauncherFollowScroll()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "code-mode" {
            try await testCodeMode()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "private-local-tools" {
            try await testPrivateLocalTools()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "shadow" {
            try await testCantripHomeShadow()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "muse" {
            try await testMuse()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "privacy" {
            try testHomeLocalProfile()
            try await testPrivacyGate()
            try await testPrivacyContentRouting()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "home-handoffs" {
            try await testCantripHomeNewTabs()
            try await testCantripHomeListsEveryOpenTab()
            try await testCantripHomeDoneWhen()
            try await testCantripHomeDoneWhenRechecks()
            try await testCantripHomeProvedLater()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "handoff-resume" {
            try await testCantripHomeHandoffResume()
            try await testHandoffCardsOnWeb()
            print("Handoff cards on the web passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "composer-keys" {
            try testComposerKeys()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "handoffs" {
            try await testHandoffReport()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "pause-delivery" {
            try await testQueuedHandoffAtPause()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "update-hold" {
            try await testUpdateHoldNotice()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "wait-notices" {
            try await testWaitNoticesDuringTurn()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "automated-notice" {
            try testAutomatedNotices()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "journal-deltas" {
            try await testSubagentJournalDeltas()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "journal-recovery" {
            try await testJournalRecoversAfterDiskFull()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "held-queue" {
            try await testHeldQueueDoesNotHoldUpdate()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "child-progress" {
            try await testChildTabProgress()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "child-busy-merge" {
            try await testChildTabBusyMerge()
            try await testChildTabPreMergeCheckGate()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "thread-tags" {
            try await testThreadTags()
            print("Thread tags tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "home-child-tabs" {
            try await testHomeRequestedChildTabs()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "child-tabs" {
            try await testChildTabs()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "policy" {
            try await testAgentPolicyGate()
            try await testAgentPolicyRemote()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "input" {
            try await testOpenEndedPrompt()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "notifications" {
            try await testRemoteNotifications()
            try await testRemoteBadges()
            try await testRemoteInput()
            try await testHomeSpacesAndSuggestions()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "memory-index" {
            try await testMemorySearchIndexRetrieval()
            try await testMemoryFollowUpQueries()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "artifacts" {
            try await testCantripHomeArtifactThumbnails()
            try await testPanelArtifacts()
            print("Artifacts tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "build-queue" {
            try testBuildQueue()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "build-cards" {
            try await testBuildCards()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "cards" {
            try await testCardDocuments()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "private-local" {
            try await testPrivateLocal()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "private-local-live" {
            try await testPrivateLocalLive()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "views-stress" {
            let rounds = Int(ProcessInfo.processInfo.environment["CANTRIP_VIEWS_STRESS_ROUNDS"] ?? "") ?? 50
            try await testHomeViewParallelToolSources(rounds: rounds)
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "views" {
            try await testHomeViews()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "spaces" {
            try await testHomeSpacesAndSuggestions()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "remote-request" {
            try await testRemoteRequestIsolation()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "duplex-voice" {
            try await testDuplexVoiceGateway()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "watch-surfaces" {
            try await testWatchSurfaces()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "watch-all" {
            try await testVoiceTurns()
            try await testWatchDevices()
            try await testWatchSurfaces()
            try await testDuplexVoiceGateway()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "client-location" {
            try await testRemoteClientLocation()
            try await testCantripHomeGuardrails()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "mcp" {
            try testCopilotMemoryLimits()
            try testCantripHomeTaskServers()
            try await testMCPSharing()
            print("MCP sharing tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "settings" {
            try testSettingsIdentity()
            try testCLIPathRepair()
            try await testSettingsManifest()
            print("Settings manifest tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "child-conversation-reply" {
            try await testChildConversationAndMessageReplies()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "idempotency" {
            try await testRemoteMessageIdempotency()
            print("Remote idempotency & compact ACK tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "state-engine" {
            try await testStartFresh()
            try await testDeleteMessage()
            try await testPrivateLocal()
            try await testPrivateLocalTools()
            try await testRemoteMessageIdempotency()
            try await testRemoteHistory()
            try await testSessionModelSettings()
            try await testJournalDelivery()
            try await testRunContinuity()
            try testCantripHomeSchedules()
            try testCantripHomeMonthlySchedules()
            do {
                let savedPolicy = PrivacyGate.shared.policy
                PrivacyGate.shared.policy = {
                    var doc = AgentPolicyDocument()
                    doc.privacyGate.enabled = false
                    return doc
                }
                defer { PrivacyGate.shared.policy = savedPolicy }
                try await testCantripHome()
            }
            try await testHandoffReport()
            try await testCantripHomeHandoffResults()
            try await testMemorySearchIndexRetrieval()
            try await testTabInsight()
            try await testChildConversationAndMessageReplies()
            try await testSubagentJournalDeltas()
            try await testJournalRecoversAfterDiskFull()
            try await testQueueManagementAndGracefulRestart()
            print("State engine regression suite passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "autonomy" {
            try await testGoalEngineAndResourceLeases()
            try await testAutonomyPhase2()
            print("Goal Engine Phase 1 & Phase 2 (Pre-Merge Gates, Telemetry, Decision Queue) & Resource Lease tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "queue-restart" {
            try await testQueueManagementAndGracefulRestart()
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "hooks" {
            try await testCantripHooks()
            print("Cantrip Hooks engine, AgentPolicyGate precedence, and hash-pinned repo trust tests passed")
            return
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TAB_TEST_ONLY"] == "antigravity" {
            try await testAntigravityModels()
            try await testAntigravityPermissionModes()
            try await testAntigravityRestartKeepsNextTurn()
            try await testAntigravityIntermediateSteps()
            print("Antigravity models, effort compatibility, SIGPIPE safety, hooks and orphan reaping tests passed")
            return
        }

        var metadata = SessionTabMetadata()
        try metadata.rename("  Work\n  tab  ")
        precondition(metadata.customTitle == "Work tab")
        do {
            try metadata.rename(String(repeating: "a", count: 81))
            preconditionFailure("Oversized names must fail")
        } catch SessionTabError.nameTooLong {}
        precondition(metadata.customTitle == "Work tab")
        try metadata.rename(" \n ")
        precondition(metadata.customTitle == nil)
        try metadata.rename(String(repeating: "a", count: 80))
        precondition(metadata.customTitle?.count == 80)

        let manager = SessionManager()
        let chat = manager.active
        chat.messages = [ChatMessage(role: .user, text: "Original prompt")]
        try chat.updateTab(name: "My project", isLocked: true)
        let restored = ChatSession(id: chat.id)
        precondition(restored.title == "My project" && restored.isLocked)
        precondition(restored.messages == chat.messages)
        chat.isStreaming = true
        manager.closeSelectedTab()
        precondition(manager.sessions.first?.id == chat.id && chat.isStreaming)
        precondition(manager.tabActionError != nil)
        chat.newConversation()
        precondition(chat.messages.count == 1 && chat.isStreaming)
        precondition(chat.tabActionError != nil)
        chat.isStreaming = false
        try chat.updateTab(isLocked: false)
        manager.closeSelectedTab()
        precondition(!manager.sessions.contains { $0.id == chat.id })
        precondition(manager.archivedSessions().first?.title == "My project")
        try chat.updateTab(isLocked: true)
        manager.deleteArchived(chat.id)
        precondition(manager.archivedSessions().contains { $0.id == chat.id })
        manager.restore(chat.id)
        precondition(manager.active.title == "My project" && manager.active.isLocked)
        try manager.active.updateTab(name: "", isLocked: false)
        precondition(manager.active.title == "Original prompt")

        let empty = manager.newSession()
        try empty.updateTab(name: "Empty saved tab", isLocked: true)
        let afterRelaunch = SessionManager()
        precondition(afterRelaunch.sessions.contains {
            $0.id == empty.id && $0.title == "Empty saved tab" && $0.isLocked
        })
        empty.isPrivate = true
        try empty.updateTab(name: "Unsaved name")
        precondition(SessionTabMetadata.load(id: empty.id).customTitle == nil)
        precondition(!FileManager.default.fileExists(
            atPath: SessionManager.chatsDir.appendingPathComponent("\(empty.id).json").path
        ))
        precondition(empty.title == "Unsaved name" && empty.isLocked)
        empty.isPrivate = false
        precondition(ChatSession(id: empty.id).title == "Unsaved name")

        let historyID = UUID()
        let historyURL = SessionManager.chatsDir.appendingPathComponent("\(historyID).json")
        let history = (0..<50).map { ChatMessage(role: .user, text: "Message \($0)") }
        let historyData = try JSONEncoder().encode(history)
        try historyData.write(to: historyURL)
        let historyChat = ChatSession(id: historyID)
        try historyChat.updateTab(name: "Long conversation", isLocked: true)
        let preservedHistory = try Data(contentsOf: historyURL)
        precondition(preservedHistory == historyData, "Metadata changes must not truncate existing transcripts")

        // Most fixtures stand in for Copilot, which isn't the backend new tabs start with.
        AppSettings.shared.backend = .copilot
        var suite = SuiteRunner()
        try await suite.run("testWebTabControls") { try testWebTabControls() }
        try await suite.run("testNativeTabDragging") { try testNativeTabDragging() }
        try await suite.run("testPanelStaysOpenForAttachedConfirmation") { try await testPanelStaysOpenForAttachedConfirmation() }
        try await suite.run("testTabReordering") { try await testTabReordering() }
        try await suite.run("testTabSections") { try await testTabSections() }
        try await suite.run("testChildTabs") { try await testChildTabs() }
        try await suite.run("testChildConversationAndMessageReplies") { try await testChildConversationAndMessageReplies() }
        try await suite.run("testTabListPreviews") { try await testTabListPreviews() }
        try await suite.run("testRemoteLANPort") { try await testRemoteLANPort() }
        try await suite.run("testPromptPaging") { try testPromptPaging() }
        try await suite.run("testPromptPreparation") { try await testPromptPreparation() }
        try await suite.run("testCopilotUsage") { try await testCopilotUsage() }
        try await suite.run("testClaudeUsage") { try await testClaudeUsage() }
        try await suite.run("testAntigravityUsage") { try await testAntigravityUsage() }
        try await suite.run("testCopilotModels") { try await testCopilotModels() }
        try await suite.run("testSessionModelSettings") { try await testSessionModelSettings() }
        try await suite.run("testTabBackend") { try await testTabBackend() }
        try await suite.run("testClaudeModelNames") { try await testClaudeModelNames() }
        try await suite.run("testStartFresh") { try await testStartFresh() }
        try await suite.run("testDeleteMessage") { try await testDeleteMessage() }
        try await suite.run("testHeadless") { try await testHeadless() }
        try await suite.run("testRemoteInput") { try await testRemoteInput() }
        try await suite.run("testRemoteDesktop") { try await testRemoteDesktop() }
        try await suite.run("testPrivateLocal") { try await testPrivateLocal() }
        try await suite.run("testRemoteRequestIsolation") { try await testRemoteRequestIsolation() }
        try await suite.run("testRemoteMessageIdempotency") { try await testRemoteMessageIdempotency() }
        try await suite.run("testGoalEngineAndResourceLeases") { try await testGoalEngineAndResourceLeases() }
        try await suite.run("testAutonomyPhase2") { try await testAutonomyPhase2() }
        try await suite.run("testCantripHooks") { try await testCantripHooks() }
        try await suite.run("testRemoteHistory") { try await testRemoteHistory() }
        try await suite.run("testRemoteCompression") { try await testRemoteCompression() }
        try await suite.run("testRemoteEntityTags") { try await testRemoteEntityTags() }
        try await suite.run("testRemoteStepSummaries") { try await testRemoteStepSummaries() }
        try await suite.run("testRemoteLiveCardsSeparate") { try await testRemoteLiveCardsSeparate() }
        try await suite.run("testRemoteWebRevalidation") { try testRemoteWebRevalidation() }
        try await suite.run("testRemoteMemory") { try await testRemoteMemory() }
        try await suite.run("testRemoteVoiceVocabulary") { try await testRemoteVoiceVocabulary() }
        try await suite.run("testVoiceTurns") { try await testVoiceTurns() }
        try await suite.run("testWatchDevices") { try await testWatchDevices() }
        try await suite.run("testWatchSurfaces") { try await testWatchSurfaces() }
        try await suite.run("testRemoteMaintenance") { try await testRemoteMaintenance() }
        try await suite.run("testRemoteMaintenanceRelease") { try await testRemoteMaintenanceRelease() }
        try await suite.run("testRemoteNotifications") { try await testRemoteNotifications() }
        try await suite.run("testRemoteBadges") { try await testRemoteBadges() }
        try await suite.run("testSharedAPNsToken") { try await testSharedAPNsToken() }
        try await suite.run("testLiveStatus") { try await testLiveStatus() }
        try await suite.run("testRemoteVideos") { try await testRemoteVideos() }
        try await suite.run("testRemoteFiles") { try await testRemoteFiles() }
        try await suite.run("testRemoteGeneratedImages") { try await testRemoteGeneratedImages() }
        try await suite.run("testJournalDelivery") { try await testJournalDelivery() }
        try await suite.run("testCopilotSteering") { try await testCopilotSteering() }
        try await suite.run("testCopilotRuntimeRecovery") { try await testCopilotRuntimeRecovery() }
        try await suite.run("testCopilotDiscoveryCache") { try await testCopilotDiscoveryCache() }
        try await suite.run("testCopilotRuntimeActivity") { try testCopilotRuntimeActivity() }
        try await suite.run("testRunContinuity") { try await testRunContinuity() }
        try await suite.run("testModelTiers") { try await testModelTiers() }
        try await suite.run("testUsageLimitFallback") { try await testUsageLimitFallback() }
        try await suite.run("testSilentBackendRuns") { try await testSilentBackendRuns() }
        try await suite.run("testSettingsIdentity") { try testSettingsIdentity() }
        try await suite.run("testCLIPathRepair") { try testCLIPathRepair() }
        try await suite.run("testSettingsManifest") { try await testSettingsManifest() }
        try await suite.run("testBackendStatus") { try await testBackendStatus() }
        try await suite.run("testBackendUpdates") { try await testBackendUpdates() }
        try await suite.run("testOpenAIEndpoint") { try await testOpenAIEndpoint() }
        try await suite.run("testStopPausesTheQueue") { try await testStopPausesTheQueue() }
        try await suite.run("testMCPSharing") { try await testMCPSharing() }
        try await suite.run("testCopilotMemoryLimits") { try testCopilotMemoryLimits() }
        try await suite.run("testCantripHomeTaskServers") { try testCantripHomeTaskServers() }
        try await suite.run("testFolderRulesReachEveryBackend") { try testFolderRulesReachEveryBackend() }
        try await suite.run("testSkillsAPI") { try await testSkillsAPI() }
        try await suite.run("testMCPSettingsFitThePane") { await testMCPSettingsFitThePane() }
        try await suite.run("testRunWatchdog") { try await testRunWatchdog() }
        try await suite.run("testRemoteTerminal") { try await testRemoteTerminal() }
        try await suite.run("testMCPAppTranscripts") { try await testMCPAppTranscripts() }
        try await suite.run("testMCPAppRemote") { try await testMCPAppRemote() }
        try await suite.run("testRichCardsRemote") { try await testRichCardsRemote() }
        try await suite.run("testWeatherCardsRemote") { try await testWeatherCardsRemote() }
        try await suite.run("testCardDocuments") { try await testCardDocuments() }
        try await suite.run("testBuildCards") { try await testBuildCards() }
        try await suite.run("testHomeCards") { try await testHomeCards() }
        try await suite.run("testHomeViews") { try await testHomeViews() }
        try await suite.run("testHomeSpacesAndSuggestions") { try await testHomeSpacesAndSuggestions() }
        try await suite.run("testDuplexVoiceGateway") { try await testDuplexVoiceGateway() }
        try await suite.run("testCantripHomeSchedules") { try testCantripHomeSchedules() }
        try await suite.run("testCantripHomeMonthlySchedules") { try testCantripHomeMonthlySchedules() }
        try await suite.run("testCantripHome") { try await testCantripHome() }
        try await suite.run("testCantripHomeArtifactThumbnails") { try await testCantripHomeArtifactThumbnails() }
        try await suite.run("testPanelArtifacts") { try await testPanelArtifacts() }
        try await suite.run("testMemorySearchIndexRetrieval") { try await testMemorySearchIndexRetrieval() }
        try await suite.run("testMemoryFollowUpQueries") { try await testMemoryFollowUpQueries() }
        try await suite.run("testCantripHomeBuilds") { try await testCantripHomeBuilds() }
        try await suite.run("testCantripHomeGuardrails") { try await testCantripHomeGuardrails() }
        try await suite.run("testAgentPolicyGate") { try await testAgentPolicyGate() }
        try await suite.run("testAgentPolicyRemote") { try await testAgentPolicyRemote() }
        try await suite.run("testAntigravityModels") { try await testAntigravityModels() }
        try await suite.run("testAntigravityIntermediateSteps") { try await testAntigravityIntermediateSteps() }
        try await suite.run("testCantripHomeHandoffResults") { try await testCantripHomeHandoffResults() }
        try await suite.run("testHandoffReport") { try await testHandoffReport() }
        try await suite.run("testComposerKeys") { try testComposerKeys() }
        try await suite.run("testCantripHomeDoneWhen") { try await testCantripHomeDoneWhen() }
        try await suite.run("testDoneWhenRouterFallback") { try await testDoneWhenRouterFallback() }
        try await suite.run("testGatewayFailover") { try await testGatewayFailover() }
        try await suite.run("testCantripHomeDoneWhenRechecks") { try await testCantripHomeDoneWhenRechecks() }
        try await suite.run("testCantripHomeProvedLater") { try await testCantripHomeProvedLater() }
        try await suite.run("testCantripHomeHandoffResume") { try await testCantripHomeHandoffResume() }
        try await suite.run("testCantripHomeNewTabs") { try await testCantripHomeNewTabs() }
        try await suite.run("testCantripHomeListsEveryOpenTab") { try await testCantripHomeListsEveryOpenTab() }
        try await suite.run("testHomeLocalProfile") { try testHomeLocalProfile() }
        try await suite.run("testHomeRepeatedData") { try testHomeRepeatedData() }
        try await suite.run("testPrivacyGate") { try await testPrivacyGate() }
        try await suite.run("testPrivacyContentRouting") { try await testPrivacyContentRouting() }
        try await suite.run("testCantripHomeShadow") { try await testCantripHomeShadow() }
        try await suite.run("testPrivateLocalTools") { try await testPrivateLocalTools() }
        try await suite.run("testCodeMode") { try await testCodeMode() }
        try await suite.run("testMuse") { try await testMuse() }
        try await suite.run("testBuildQueue") { try testBuildQueue() }
        try await suite.run("testAutomatedNotices") { try testAutomatedNotices() }
        try await suite.run("testThreadTags") { try await testThreadTags() }
        try await suite.run("testCantripHomeRunSummaries") { try testCantripHomeRunSummaries() }
        try await suite.run("testSubagentPlacement") { try testSubagentPlacement() }
        try await suite.run("testReplyWorkSplit") { try await testReplyWorkSplit() }
        try await suite.run("testLauncherFollowScroll") { try testLauncherFollowScroll() }
        try await suite.run("testSubagentMonitor") { try await testSubagentMonitor() }
        try await suite.run("testBackgroundWatcherContinuation") { try await testBackgroundWatcherContinuation() }
        try await suite.run("testQueuedHandoffAtPause") { try await testQueuedHandoffAtPause() }
        try await suite.run("testUpdateHoldNotice") { try await testUpdateHoldNotice() }
        try await suite.run("testWaitNoticesDuringTurn") { try await testWaitNoticesDuringTurn() }
        try await suite.run("testSubagentJournalDeltas") { try await testSubagentJournalDeltas() }
        try await suite.run("testJournalRecoversAfterDiskFull") { try await testJournalRecoversAfterDiskFull() }
        try await suite.run("testHeldQueueDoesNotHoldUpdate") { try await testHeldQueueDoesNotHoldUpdate() }
        try await suite.run("testBackgroundRuntimeWake") { try await testBackgroundRuntimeWake() }
        try await suite.run("testQueueSendNow") { try await testQueueSendNow() }
        try await suite.run("testQueueManagementAndGracefulRestart") { try await testQueueManagementAndGracefulRestart() }
        try await suite.run("testParallelRequestRouting") { try await testParallelRequestRouting() }
        try await suite.run("testQueueGrouping") { try await testQueueGrouping() }
        try await suite.run("testPromptUsage") { try await testPromptUsage() }
        try await suite.run("testUpcomingWaits") { try await testUpcomingWaits() }
        try await suite.run("testRemoteClientLocation") { try await testRemoteClientLocation() }
        try await suite.run("testChildTabBusyMerge") { try await testChildTabBusyMerge() }
        try await suite.run("testChildTabPreMergeCheckGate") { try await testChildTabPreMergeCheckGate() }
        try await suite.run("testHostProtection") { try await testHostProtection(manager: manager) }
        try suite.finish()
    }

    static func testPromptPaging() throws {
        let text = String(repeating: "A long prompt 👩🏽‍💻 cafe\u{301}\n", count: 50_000)
        let prompt = PromptText(text)
        precondition(prompt.isLong && prompt.preview.count == PromptText.previewLimit)
        var restored = ""
        var start = text.startIndex
        while start < text.endIndex {
            let page = prompt.page(from: start)
            precondition(page.text.count <= PromptText.pageLimit && page.end > start)
            restored += page.text
            start = page.end
        }
        precondition(restored == text, "Paging must preserve every Unicode character")
        precondition(!PromptText(String(repeating: "x", count: 1_200)).isLong)
        precondition(PromptText(String(repeating: "x", count: 1_201)).isLong)

        let context = JSContext()!
        context.exceptionHandler = { _, error in
            fatalError("Prompt JavaScript failed: \(error?.toString() ?? "")")
        }
        let source = RemoteControlServer.webAppTemplate
        let from = source.range(of: "function promptSlice")!
        let to = source.range(of: "function render(session,", range: from.upperBound..<source.endIndex)!
        context.evaluateScript("""
        const elements={};
        function node(){return {textContent:"",children:[],append(...items){this.children.push(...items)},
          addEventListener(){},showModal(){},close(){}}}
        const $=id=>elements[id]||(elements[id]=node()),document={createElement:node,addEventListener(){}};
        \(source[from.lowerBound..<to.lowerBound])
        const longText="x".repeat(1199)+"👩🏽‍💻"+"\\n**plain text**".repeat(100000);
        const parent=node();appendPrompt(parent,longText);
        if(parent.children[0].textContent.length>1200||parent.children.length!==2)throw Error("Unbounded preview");
        parent.children[1].onclick();
        let restored=$("promptPage").textContent;
        while(!$("promptNext").disabled){$("promptNext").onclick();if($("promptPage").textContent.length>4000)throw Error("Unbounded page");restored+=$("promptPage").textContent}
        if(restored!==longText)throw Error("Prompt data lost");
        """)
    }

    @MainActor
    static func testPromptPreparation() async throws {
        let settings = AppSettings.shared
        let home = FileManager.default.homeDirectoryForCurrentUser
        let vault = home.appendingPathComponent("prompt-fixture")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let note = String(repeating: "swift actor network\n\n", count: 10_000)
        try note.write(to: vault.appendingPathComponent("fixture.md"), atomically: true, encoding: .utf8)
        settings.memoryPath = vault.path
        settings.memoryEnabled = true
        settings.backend = .copilot
        settings.copilotPath = "/usr/bin/false"
        settings.attachScreen = false
        settings.shareCalendar = false
        settings.fileRAGEnabled = false
        settings.shareLocation = false

        let text = String(repeating: "swift actor network ", count: 50_000) + "End."
        let chat = ChatSession()
        // Memory can't be read while its queue is held, so a submission that waited for it would
        // only return once the queue is let go. No clock: a busy Mac doesn't change the answer.
        // (What the main thread pays per character is SmartTierRoutingXCTests' business.)
        let letGo = OSAllocatedUnfairLock(initialState: false)
        MemoryStore.preparationQueue.suspend()
        let rescue = DispatchWorkItem {
            letGo.withLock { $0 = true }
            MemoryStore.preparationQueue.resume()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: rescue)
        chat.submitRemote(text)
        precondition(!letGo.withLock { $0 }, "Submission must yield before memory retrieval")
        rescue.cancel()
        MemoryStore.preparationQueue.resume()
        precondition(chat.preparationTask != nil && chat.statusText == "Preparing context..." && chat.isStreaming,
                     "Memory is prepared after the submission returns")
        precondition(chat.messages.first?.text == text)
        chat.submitRemote("Additional details", mode: .inject)
        precondition(chat.queued.first?.text == "Additional details")
        chat.cancel()
        let countAfterCancel = chat.messages.count

        var ticks = 0
        let heartbeat = Task { @MainActor in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 10_000_000) }
                catch { return }
                ticks += 1
            }
        }
        let block = await MemoryStore.contextBlock(
            query: text, path: vault.path, isPrivate: true, isLocal: false
        )
        heartbeat.cancel()
        precondition(ticks > 0, "Main actor must remain responsive during memory preparation")
        precondition(block.contains("fixture.md") && block.contains("READ-ONLY"))
        precondition(!chat.isStreaming && chat.messages.count == countAfterCancel,
                     "Cancelled preparation must not start a backend or append late events")
        precondition(chat.queued.isEmpty)
        precondition(MemoryStore.score("swift swift network", terms: ["swift", "network"]) == 3)
    }

    @MainActor
    static func testHostProtection(manager: SessionManager) async throws {
        let chat = manager.newSession()
        try chat.updateTab(name: "Host tab", isLocked: true)
        var quotaCalls = 0
        let usage = UsageTracker(quotaLoader: { completion in
            quotaCalls += 1
            completion(.failure(CopilotQuotaError.authentication))
        }, claudeLoader: nil, antigravityLoader: { nil }, codexLoader: { nil })
        let server = RemoteControlServer(manager: manager, usage: usage)
        let port = Int.random(in: 20_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        func request(_ path: String, method: String = "POST", body: String? = nil,
                     authenticated: Bool = true) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: base.appendingPathComponent(path))
            request.httpMethod = method
            request.timeoutInterval = 3
            if authenticated { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            request.httpBody = body.map { Data($0.utf8) }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as! HTTPURLResponse).statusCode,
                    try JSONSerialization.jsonObject(with: data) as! [String: Any])
        }
        func expectStatus(_ expected: Int, _ path: String, body: String? = nil,
                          authenticated: Bool = true) async throws {
            let response = try await request(path, body: body, authenticated: authenticated)
            precondition(response.0 == expected, "\(path): expected \(expected), got \(response.0)")
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let (page, pageResponse) = try await URLSession.shared.data(from: base)
        precondition((pageResponse as! HTTPURLResponse).statusCode == 200)
        try await testRemoteTabScrolling(html: String(decoding: page, as: UTF8.self), baseURL: base)
        let listed = try await request("api/v1/sessions", method: "GET")
        let uiRevision = listed.1["uiRevision"] as! String
        precondition(uiRevision.count == 64 && uiRevision.allSatisfy { $0.isHexDigit })
        precondition(String(decoding: page, as: UTF8.self).contains("const uiRevision=\"\(uiRevision)\""))
        precondition((pageResponse as! HTTPURLResponse).value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let listedAgain = try await request("api/v1/sessions", method: "GET")
        precondition(listedAgain.1["uiRevision"] as? String == uiRevision, "UI revisions remain stable across polls")
        try await testRemoteUIUpdates(html: String(decoding: page, as: UTF8.self), baseURL: base,
                                      token: token, sessionID: chat.id, revision: uiRevision)
        let buildsPath = "api/v1/github/builds"
        let unauthorizedBuilds = try await request(buildsPath, method: "GET", authenticated: false)
        precondition(unauthorizedBuilds.0 == 401)
        try await expectStatus(405, buildsPath)
        let builds = try await request(buildsPath, method: "GET")
        precondition(builds.0 == 200 && builds.1["isRefreshing"] is Bool)
        precondition(builds.1["repositories"] is [Any])
        let usagePath = "api/v1/copilot/usage"
        let unauthorizedUsage = try await request(usagePath, method: "GET", authenticated: false)
        precondition(unauthorizedUsage.0 == 401 && quotaCalls == 0)
        try await expectStatus(405, usagePath)
        precondition(quotaCalls == 0)
        let quota = try await request(usagePath, method: "GET")
        precondition(quota.0 == 200 && quota.1["isRefreshing"] as? Bool == true)
        let failedQuota = try await request(usagePath, method: "GET")
        precondition(failedQuota.1["error"] as? String == CopilotQuotaError.authentication.localizedDescription)
        precondition(failedQuota.1["account"] == nil && quotaCalls == 1)
        let path = "api/v1/sessions/\(chat.id)"
        try await expectStatus(409, path + "/close")
        try await expectStatus(409, path + "/new-conversation")
        precondition(manager.sessions.contains { $0.id == chat.id })
        try await expectStatus(401, path + "/metadata", body: #"{"isLocked":false}"#, authenticated: false)
        for body in [#"{"isLocked":1}"#, #"{"isLocked":"false"}"#,
                     #"{"customTitle":null}"#, #"{"unknown":true}"#,
                     #"{"customTitle":"Changed","isLocked":null}"#] {
            try await expectStatus(400, path + "/metadata", body: body)
            precondition(chat.title == "Host tab" && chat.isLocked)
        }
        try await expectStatus(200, path + "/metadata", body: #"{"customTitle":"Renamed"}"#)
        precondition(chat.title == "Renamed" && chat.isLocked)
        let detail = try await request(path, method: "GET").1["session"] as! [String: Any]
        precondition(detail["isLocked"] as? Bool == true && detail["customTitle"] as? String == "Renamed")
        precondition(detail["supportsTabMetadata"] as? Bool == true)
        let longPrompt = String(repeating: "Long prompt 👩🏽‍💻\n", count: 30_000) + "End."
        chat.isStreaming = true
        let upload = try JSONSerialization.data(withJSONObject: ["text": longPrompt, "mode": "queue"])
        let accepted = try await request(path + "/messages", body: String(decoding: upload, as: UTF8.self))
        precondition(accepted.0 == 202 && chat.queued.last?.text == longPrompt)
        let queued = (accepted.1["session"] as! [String: Any])["queued"] as! [[String: Any]]
        precondition(queued.last?["text"] as? String == longPrompt,
                     "Long prompts must round-trip intact through the live server")
        precondition(queued.last?["displayText"] == nil && queued.last?["images"] == nil,
                     "Do not double the payload of ordinary long prompts")
        let health = try await request("health", method: "GET", authenticated: false)
        precondition(health.0 == 200)
        let pixels = CGContext(data: nil, width: 640, height: 320, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let imageData = NSMutableData()
        let imageDestination = CGImageDestinationCreateWithData(imageData, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(imageDestination, pixels.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(imageDestination))
        let imageUpload = try JSONSerialization.data(withJSONObject: [
            "text": "Look at this", "mode": "queue",
            "images": [["data": (imageData as Data).base64EncodedString()]],
        ])
        let imageAccepted = try await request(path + "/messages", body: String(decoding: imageUpload, as: UTF8.self))
        precondition(imageAccepted.0 == 202)
        let imageQueue = (imageAccepted.1["session"] as! [String: Any])["queued"] as! [[String: Any]]
        let queuedImage = imageQueue.last!
        precondition(queuedImage["displayText"] as? String == "Look at this")
        precondition((queuedImage["text"] as! String).contains("(Attached image: "))
        let imageID = (queuedImage["images"] as! [[String: String]])[0]["id"]!
        let imagePath = path + "/attachments/" + imageID
        let unauthorizedImage = try await request(imagePath, method: "GET", authenticated: false)
        precondition(unauthorizedImage.0 == 401)
        try await expectStatus(405, imagePath)
        let fullImage = try await request(imagePath, method: "GET")
        precondition(fullImage.0 == 200 && fullImage.1["data"] as? String == (imageData as Data).base64EncodedString())
        let thumbnail = try await request(imagePath + "/thumbnail", method: "GET")
        let thumbnailData = Data(base64Encoded: thumbnail.1["data"] as! String)!
        let source = CGImageSourceCreateWithData(thumbnailData as CFData, nil)!
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        precondition(properties[kCGImagePropertyPixelWidth] as? Int == 320)
        chat.messages.append(ChatMessage(role: .user, text: chat.queued.last!.text))
        let imageDetail = try await request(path, method: "GET").1["session"] as! [String: Any]
        let imageMessage = (imageDetail["messages"] as! [[String: Any]]).last!
        precondition(imageMessage["displayText"] as? String == "Look at this")
        precondition((imageMessage["images"] as! [[String: String]])[0]["id"] == imageID)
        chat.isPrivate = true
        let privateImage = try await request(imagePath, method: "GET")
        precondition(privateImage.0 == 404)
        chat.isPrivate = false
        let wrongSession = try await request("api/v1/sessions/\(manager.sessions[0].id)/attachments/" + imageID, method: "GET")
        precondition(wrongSession.0 == 404)
        let missingImage = try await request(path + "/attachments/\(UUID())/image-1.jpg", method: "GET")
        precondition(missingImage.0 == 404)
        chat.cancel()
        let retainedImage = try await request(imagePath, method: "GET")
        precondition(retainedImage.0 == 200, "Transcript attachments survive queue draining")
        chat.messages.removeAll()
        let removedImage = try await request(imagePath, method: "GET")
        precondition(removedImage.0 == 404, "Orphan files cannot be fetched without a live transcript or queue reference")
        try await expectStatus(200, path + "/metadata", body: #"{"isLocked":false}"#)
        for other in manager.sessions where other.id != chat.id { other.isPrivate = true }
        try await expectStatus(200, path + "/close")
        precondition(!manager.sessions.contains { $0.id == chat.id })
        precondition(manager.sessions.contains { !$0.isPrivate },
                     "Closing the last public session must not return a private replacement")
    }

    @MainActor
    static func testWebTabControls() throws {
        let source = RemoteControlServer.webAppTemplate
        let start = source.range(of: "let editingTab")!
        let end = source.range(of: "let privateEditorState", range: start.upperBound..<source.endIndex)!
        let context = JSContext()!
        context.exceptionHandler = { _, error in
            fatalError("Tab JavaScript failed: \(error?.toString() ?? "")")
        }
        context.evaluateScript("""
        const elements={};
        function node(){return {children:[],value:"",checked:false,disabled:false,
          classList:{toggle(){},add(){},remove(){},contains(){return true}},
          append(...items){this.children.push(...items)},replaceChildren(){this.children=[]},
          setAttribute(){},addEventListener(){},showModal(){this.open=true},close(){this.open=false},focus(){},select(){}}}
        const $=id=>elements[id]||(elements[id]=node());
        const document={createElement:node};let selected="a",renderedPayload="",calls=[];
        let sessionItems=[],movingTab=false,tabOrderRevision=0,token="test",sidebarLayout=false,tabSections=[],sectionsSupported=false;
        function refresh(){return Promise.resolve()}
        function closeSession(id){calls.push({close:id})}
        function api(path,options){calls.push({path,body:JSON.parse(options.body)});return Promise.resolve({})}
        \(source[start.lowerBound..<end.lowerBound])
        const tab={id:"a",title:"Automatic",customTitle:"",isLocked:true,supportsTabMetadata:true};
        """)
        context.evaluateScript("""
        editTab(tab);$("tabName").value="My project";$("tabForm").onsubmit({preventDefault(){}});
        """)
        precondition(context.evaluateScript("calls[0].path")!.toString() == "/api/v1/sessions/a/metadata")
        precondition(context.evaluateScript("calls[0].body.customTitle")!.toString() == "My project")
        precondition(context.evaluateScript("!('isLocked' in calls[0].body)")!.toBool())
        context.evaluateScript("""
        editTab(tab);$("tabLocked").checked=false;$("tabForm").onsubmit({preventDefault(){}});
        """)
        precondition(context.evaluateScript("calls[1].body.isLocked === false && !('customTitle' in calls[1].body)")!.toBool())
        precondition(context.evaluateScript("!('mergeChildTabsWhenIdle' in calls[0].body) && !('mergeChildTabsWhenIdle' in calls[1].body)")!.toBool(),
                     "only a tab that has child tabs sends it, and only when it changed")
        context.evaluateScript("""
        const parentTab={id:"p",title:"Engine",customTitle:"",isLocked:false,supportsChildTabs:true,mergeChildTabsWhenIdle:false};
        editTab(parentTab);$("tabMergeIdle").checked=true;$("tabForm").onsubmit({preventDefault(){}});
        """)
        precondition(context.evaluateScript("calls[2].path === '/api/v1/sessions/p/metadata' && calls[2].body.mergeChildTabsWhenIdle === true && Object.keys(calls[2].body).length === 1")!.toBool())
    }
}
