import Foundation

extension SessionTabTests {
    @MainActor
    static func testActivityTimelineAndTimestamps() async throws {
        let base = Date(timeIntervalSince1970: 1_765_500_000)

        var msg = ChatMessage(role: .assistant, text: "Checking build and consulting reviewers.")
        msg.createdAt = base

        // t+0: Reasoning block #1
        msg.appendThinking("**Plan checks**\nRun swift test and review layout.", at: base)
        precondition(msg.reasoningTimes.count == 1)

        // t+2: Build `swift test` starts
        let buildCmd = BuildCommand(title: "swift test", verb: "Testing", directory: "/tmp/SampleRepo", key: "swift-test", isTransfer: false, route: nil)
        var build = BuildRun(id: "call-build-1", command: buildCmd, startedAt: base.addingTimeInterval(2), estimate: nil)
        msg.apply(build)
        msg.recordBuildTimeline(build, logText: nil, at: base.addingTimeInterval(2))

        // t+5: Earlier failed build finishes at t+8
        var failedBuild = BuildRun(id: "call-build-0", command: buildCmd, startedAt: base.addingTimeInterval(5), estimate: nil)
        msg.apply(failedBuild)
        msg.recordBuildTimeline(failedBuild, logText: nil, at: base.addingTimeInterval(5))
        failedBuild.finish(.failed, exitCode: 1, at: base.addingTimeInterval(8))
        msg.apply(failedBuild)
        msg.recordBuildTimeline(failedBuild, logText: "error: test failed", at: base.addingTimeInterval(8))

        // t+10: Tool step starts and finishes at t+11
        var step = ToolActivity(
            id: "step-read-1",
            title: "Read transcript view",
            toolName: "view",
            state: .running,
            input: "path=ChatTurnViews.swift",
            output: nil,
            fileChanges: [],
            terminalCommand: nil,
            startedAt: base.addingTimeInterval(10),
            finishedAt: nil
        )
        msg.activities.append(step)
        msg.recordStepTimeline(step, at: base.addingTimeInterval(10))
        step.state = .succeeded
        step.finishedAt = base.addingTimeInterval(11)
        step.output = "ok"
        msg.activities[0] = step
        msg.recordStepTimeline(step, at: base.addingTimeInterval(11))

        // t+15: Reasoning block #2 starts after tool call
        msg.appendThinking("\n\n**Wait for tests**\nMonitoring swift test while consulting reviewers.", at: base.addingTimeInterval(15))

        // t+20: Consultation @Design Critic starts
        let askID = UUID()
        let tabID = UUID()
        var tracking = CantripHomeDelegation(
            id: askID,
            tabID: tabID,
            tabTitle: "Design Critic",
            summary: "Review Option 1 layout",
            prompt: "Review Option 1 layout",
            createdAt: base.addingTimeInterval(20),
            status: .running
        )
        tracking.isAgent = true
        tracking.agentIcon = "paintbrush"
        tracking.agentAccent = "pink"
        var ask = TabAsk(
            id: askID,
            askerID: nil,
            askerTitle: "SampleTab",
            question: "Review Option 1 layout",
            steer: false,
            tracking: tracking,
            reply: nil,
            fullReply: nil,
            delivered: false,
            updatedAt: base.addingTimeInterval(20),
            temporary: true
        )
        let consultWorking = CantripHomeHandoffResult(ask: ask, now: base.addingTimeInterval(20))
        msg.recordConsultationTimeline(consultWorking, at: base.addingTimeInterval(20))

        // t+56: Build `swift test` finishes (0:54) — MUST inline AFTER Reasoning #2 (t+15), BEFORE Reasoning #3 (t+60)!
        build.finish(.succeeded, exitCode: 0, at: base.addingTimeInterval(56))
        msg.apply(build)
        msg.recordBuildTimeline(build, logText: "Test Suite 'All tests' passed.", at: base.addingTimeInterval(56))

        // t+60: Reasoning block #3 starts after text growth
        msg.text += "\n\nTests passed cleanly."
        msg.appendThinking("\n\n**Apply feedback**\nIntegrating review notes.", at: base.addingTimeInterval(60))

        // t+133: Consultation finishes (1m 53s) — MUST inline AFTER Reasoning #3 (t+60)!
        ask.tracking.status = .completed
        ask.tracking.finishedAt = base.addingTimeInterval(133)
        ask.reply = "GO — looks clean."
        ask.fullReply = "GO — Option 1 strip and Inspector Activity meet contrast and spacing rules."
        ask.updatedAt = base.addingTimeInterval(133)
        let consultDone = CantripHomeHandoffResult(ask: ask, now: base.addingTimeInterval(133))
        msg.recordConsultationTimeline(consultDone, at: base.addingTimeInterval(133))
        msg.completedAt = base.addingTimeInterval(140)

        let ordered = msg.orderedActivityTimeline
        let ids = ordered.map(\.id)
        let expectedOrder = [
            "reasoning:1",
            "build:call-build-0",
            "step:step-read-1",
            "reasoning:2",
            "build:call-build-1",
            "reasoning:3",
            "consult:\(askID.uuidString)",
        ]
        precondition(ids == expectedOrder,
                     "Completed activities must inline at their exact chronological finish point. Got \(ids), expected \(expectedOrder)")

        // Verify build log & duration + consultation output & duration are captured accurately.
        let passedBuild = ordered.first(where: { $0.id == "build:call-build-1" })!
        precondition(passedBuild.durationSeconds == 54 && passedBuild.logText?.contains("All tests") == true)
        let doneConsult = ordered.first(where: { $0.id == "consult:\(askID.uuidString)" })!
        precondition(doneConsult.durationSeconds == 113 && doneConsult.fullOutput?.contains("Option 1") == true)

        // Verify persistence round-trip preserves timestamps & timeline order.
        let encoded = try JSONEncoder().encode(msg)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
        precondition(decoded.createdAt == base && decoded.completedAt == base.addingTimeInterval(140))
        precondition(decoded.orderedActivityTimeline.map(\.id) == expectedOrder)

        // Verify legacy message without createdAt decodes with nil createdAt (never fabricated).
        let legacyJSON = Data(#"{"id":"11111111-1111-1111-1111-111111111111","role":"assistant","text":"Old message"}"#.utf8)
        let legacy = try JSONDecoder().decode(ChatMessage.self, from: legacyJSON)
        precondition(legacy.createdAt == nil && legacy.completedAt == nil, "Legacy messages must not fabricate timestamps")

        // Verify RemoteHistory serialization emits createdAt, completedAt, builds, activityTimeline, reasoning timestamps & step times.
        let remote = RemoteHistory.message(msg)
        precondition((remote["createdAt"] as? Double) == base.timeIntervalSince1970)
        precondition((remote["completedAt"] as? Double) == base.addingTimeInterval(140).timeIntervalSince1970)
        let remoteBuilds = remote["builds"] as? [[String: Any]] ?? []
        precondition(remoteBuilds.count == 2)
        let remoteTimeline = remote["activityTimeline"] as? [[String: Any]] ?? []
        precondition(remoteTimeline.compactMap { $0["id"] as? String } == expectedOrder)
        let remoteReasoning = remote["reasoning"] as? [[String: Any]] ?? []
        precondition(remoteReasoning.count == 3 && remoteReasoning.allSatisfy { $0["timestamp"] != nil })
        let remoteSteps = remote["activities"] as? [[String: Any]] ?? []
        precondition(remoteSteps.first?["startedAt"] != nil && remoteSteps.first?["finishedAt"] != nil)

        print("ActivityTimeline: chronological inline completion, timestamps, persistence, and RemoteHistory passed")
    }
}
