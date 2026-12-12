import Foundation

private final class BatchChainTestBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }

    func cancel() { sink = nil }
    func reset() { sink = nil }
}

extension SessionTabTests {
    @MainActor
    static func testMultiItemHandoffBatchingAndChaining() async throws {
        let settings = AppSettings.shared
        let savedBackend = settings.backend
        let savedMemory = settings.memoryEnabled
        let savedVoice = settings.voiceMode
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        NetworkMonitor.shared.setOnlineForTesting(true)
        defer {
            settings.backend = savedBackend
            settings.memoryEnabled = savedMemory
            settings.voiceMode = savedVoice
            CantripHandoffChaining.onHookExecuted = nil
        }

        let manager = SessionManager()
        CantripHomeDelegations.shared.attach(manager: manager)

        let backendA = BatchChainTestBackend()
        let tabA = ChatSession(copilotBackend: backendA)
        try tabA.updateTab(name: "CoreLib")
        try manager.addTab(tabA, inSection: nil)

        let backendB = BatchChainTestBackend()
        let tabB = ChatSession(copilotBackend: backendB)
        try tabB.updateTab(name: "DocsSite")
        try manager.addTab(tabB, inSection: nil)

        // Start a running turn in tabA so all 4 batched handoffs queue cleanly in order.
        tabA.submitRemote("Initial active work in CoreLib", mode: .queue)
        try await waitForJournalTest { backendA.requests.count == 1 && tabA.isStreaming }

        // 1. Emit a 4-item ordered batch for the SAME tab in ONE JSON array cantrip-delegate block,
        //    using `dependsOn: "$prev"` on steps 2..4 and `onComplete` chaining on step 4!
        let batchJSON = """
        [
          {
            "tabID": "\(tabA.id.uuidString)",
            "summary": "Step 1: Add cache layer",
            "goal": "Implement an in-memory LRU cache layer for query results in CoreLib with thread safety.",
            "doneWhen": "Cache unit tests pass."
          },
          {
            "tabID": "\(tabA.id.uuidString)",
            "summary": "Step 2: Wire cache metrics",
            "goal": "Expose cache hit/miss counters in CoreLib telemetry after the cache layer lands.",
            "dependsOn": "$prev",
            "doneWhen": "Metrics snapshot reports hits and misses."
          },
          {
            "tabID": "\(tabA.id.uuidString)",
            "summary": "Step 3: Add benchmarks",
            "goal": "Add a benchmark harness measuring cache lookup latency under concurrent reads.",
            "dependsOn": "$prev",
            "doneWhen": "Benchmark runs cleanly."
          },
          {
            "tabID": "\(tabA.id.uuidString)",
            "summary": "Step 4: Finalize API surface",
            "goal": "Review and finalize the public Swift API signatures for the CoreLib cache module.",
            "dependsOn": "$prev",
            "doneWhen": "Public API compiles cleanly.",
            "onComplete": [
              {"kind": "notify", "message": "CoreLib 4-step batch finished!"},
              {"kind": "handoffToTab", "tabID": "\(tabB.id.uuidString)", "summary": "Document CoreLib cache API", "goal": "Update DocsSite API docs with the finalized CoreLib cache module signatures.", "doneWhen": "Docs build passes."}
            ]
          }
        ]
        """

        let home = manager.homeSession
        home.messages.append(ChatMessage(role: .user, text: "Queue all 4 cache steps in CoreLib then update DocsSite."))
        home.messages.append(ChatMessage(role: .assistant, text: "Queuing the 4-step batch."))
        let msgIdx = home.messages.count - 1
        let outcome = home.saveCantripHomeDelegations(
            [CantripHomeBlock(kind: .delegate, payload: batchJSON)],
            messageIndex: msgIdx,
            lintBlocking: false
        )
        precondition(outcome.failures.isEmpty, "Batch decode/dispatch should have zero failures: \(outcome.failures)")
        let delegations = home.messages[msgIdx].delegations
        precondition(delegations.count == 4, "All 4 items targeting one tab must dispatch (old cap of 3 lifted), got \(delegations.count)")
        precondition(tabA.queued.count == 4, "All 4 items must be queued in CoreLib in order")
        precondition(delegations[0].batchIndex == 1 && delegations[0].batchTotal == 4)
        precondition(delegations[1].batchIndex == 2 && delegations[1].dependsOnHandoffID == delegations[0].id)
        precondition(delegations[1].prompt.contains("Step 1: Add cache layer"), "`$prev` must resolve to previous step summary")
        precondition(delegations[3].dependsOnHandoffID == delegations[2].id)
        precondition((delegations[3].onComplete ?? []).count == 2)
        precondition((delegations[3].snapshot["onCompleteSummary"] as? String)?.contains("Notify:") == true)

        // 2. Test idempotent `onComplete` cross-tab chaining (notify + handoffToTab) + max chain depth guard.
        var firedHooks: [String] = []
        CantripHandoffChaining.onHookExecuted = { _, hook, note in
            firedHooks.append("\(hook.kind.rawValue):\(note)")
        }
        var completedStep4 = delegations[3]
        completedStep4.status = .completed
        completedStep4.outcome = "API finalized and verified."
        let firstFire = CantripHandoffChaining.executeIfNeeded(delegation: &completedStep4, manager: manager)
        precondition(firstFire.count == 2, "Both notify and handoffToTab hooks must fire: \(firstFire)")
        precondition(completedStep4.onCompleteFiredAt != nil)
        precondition(firedHooks.count == 2)
        try await waitForJournalTest { backendB.requests.count == 1 }

        // Second call MUST be idempotent (never double-fire!).
        let secondFire = CantripHandoffChaining.executeIfNeeded(delegation: &completedStep4, manager: manager)
        precondition(secondFire.isEmpty && backendB.requests.count == 1, "onComplete hooks must fire at most once")

        // Depth limit guard prevents infinite cross-tab loops at depth == 3.
        var deepHandoff = delegations[3]
        deepHandoff.status = .completed
        deepHandoff.onCompleteFiredAt = nil
        deepHandoff.chainDepth = CantripHandoffChaining.maxChainDepth
        let deepNotices = CantripHandoffChaining.executeIfNeeded(delegation: &deepHandoff, manager: manager)
        precondition(deepNotices.contains { $0.contains("max depth") } && backendB.requests.count == 1,
                     "Chain depth cap must block runaway loops")

        print("Multi-item handoff batching & cross-tab chaining tests passed")
    }
}
