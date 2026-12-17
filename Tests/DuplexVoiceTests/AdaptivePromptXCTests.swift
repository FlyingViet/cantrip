import Foundation
import SwiftUI
import XCTest

@testable import Cantrip

final class AdaptivePromptXCTests: XCTestCase {
    private let sonnet = AdaptivePrompt.Route(
        backend: .claudeCode, model: "claude-sonnet-5-5", effort: "medium", tools: true)
    private let luna = AdaptivePrompt.Route(backend: .codex, model: "gpt-6-luna", effort: "medium", tools: true)
    private let copilot = AdaptivePrompt.Route(backend: .copilot, model: "gpt-6.3-astra", effort: "high", tools: true)

    func testProfileIsBoundToRouteTaskAndObservedCache() {
        let warm = AdaptivePrompt.Observation(route: copilot, reuse: 0.91, contextLimit: 64_000)
        XCTAssertEqual(AdaptivePrompt.select(copilot, job: .project, enabled: true, previous: warm).style, .stable)
        XCTAssertEqual(AdaptivePrompt.select(copilot, job: .project, enabled: true).style, .baseline)
        let switched = AdaptivePrompt.Route(backend: .copilot, model: "gemini-4-neon", effort: "high", tools: true)
        XCTAssertEqual(AdaptivePrompt.select(switched, job: .project, enabled: true, previous: warm).style, .baseline)
        XCTAssertEqual(AdaptivePrompt.select(sonnet, job: .project, enabled: true, previous: warm).style, .concise)
        XCTAssertFalse(AdaptivePrompt.select(sonnet, job: .project, enabled: true, previous: warm).stablePrefix)
        XCTAssertEqual(AdaptivePrompt.select(luna, job: .project, enabled: true).style, .guided)
        var other = sonnet
        other.effort = "low"
        XCTAssertEqual(AdaptivePrompt.select(other, job: .project, enabled: true).style, .baseline)
        other = sonnet
        other.tools = false
        XCTAssertEqual(AdaptivePrompt.select(other, job: .project, enabled: true).style, .baseline)
        other = sonnet
        other.restricted = true
        XCTAssertEqual(AdaptivePrompt.select(other, job: .project, enabled: true).style, .baseline)
        for name in ["default", "claude-sonnet-5-5-custom", "claude-sonnet-5-6"] {
            let route = AdaptivePrompt.Route(
                backend: .claudeCode, model: name, effort: "medium", window: 1_000_000, tools: true)
            XCTAssertEqual(AdaptivePrompt.select(route, job: .project, enabled: true).style, .baseline)
        }
        for job in [AdaptivePrompt.Job.structured, .attachment, .command, .recall] {
            XCTAssertEqual(AdaptivePrompt.select(sonnet, job: job, enabled: true).style, .baseline)
        }
    }

    @MainActor
    func testDispatchPreservesManualSelectionVerbatimScopeAndRollback() async throws {
        let defaults = CantripPaths.defaults
        let settings = AppSettings.shared
        let previous = defaults.object(forKey: AdaptivePrompt.preference)
        let saved = settings.adaptivePromptConstruction
        let routing = settings.smartTierRoutingEnabled
        defer {
            settings.adaptivePromptConstruction = saved
            defaults.set(previous, forKey: AdaptivePrompt.preference)
        }
        let tab = ChatSession()
        let before = tab.modelSelection
        let text = try CantripHomeHandoffBrief(
            goal: "Fix the report generator",
            context: ["src/Report.swift", "src/Report.swift", "ID 8841"], constraints: ["No external calls"],
            doneWhen: "A matched regression passes", dependsOn: "case-91"
        ).composed(origin: .home(request: "Do not publish"))
        let request = BackendRequest(prompt: text, userMessage: text, previousTurns: [])
        for enabled in [false, true, false] {
            if enabled {
                _ = try await SettingsManifest.handle([
                    "revision": SettingsManifest.revision(), "changes": [AdaptivePrompt.preference: true]
                ], local: false)
            } else {
                settings.adaptivePromptConstruction = false
            }
            XCTAssertEqual(SettingsManifest.values(settings)[AdaptivePrompt.preference], .bool(enabled))
            XCTAssertEqual(defaults.bool(forKey: AdaptivePrompt.preference), enabled)
            XCTAssertEqual(settings.smartTierRoutingEnabled, routing)
            let output = tab.preparedDispatch(request, route: sonnet, materials: .init())
            XCTAssertEqual(output.userMessage, text)
            XCTAssertEqual(tab.modelSelection, before)
            if enabled {
                XCTAssertEqual(AdaptivePrompt.Job.classify(request, project: true, automated: false), .handoff)
                XCTAssertLessThan(output.prompt.count, text.count, text)
                XCTAssertEqual(CantripHomeDoneWhen.criteria(in: output.prompt), "A matched regression passes")
                for item in [
                    "ID 8841", "src/Report.swift", "Depends on: case-91", "No external calls", "> Do not publish",
                ] {
                    XCTAssertTrue(output.prompt.contains(item), item)
                }
            } else {
                XCTAssertEqual(output.prompt, text)
            }
        }
    }

    func testReplayDoesNotRestoreCompactedDataWhenSwitchingProviders() {
        let old = ConversationTurn(
            user: "Review queue migration",
            assistant:
                String(repeating: "old output\n", count: 500) + "Decision: private/unshared/queue.log")
        let recent = ConversationTurn(user: "Verify", assistant: "Approved for local testing only.")
        let turns = [old, recent, recent, recent]
        for compact in [false, true] {
            let rendered = ConversationContextBuilder.composePrompt(
                currentPrompt: "Check queue migration",
                query: "Review queue migration", turns: turns, compactReplay: compact)
            XCTAssertFalse(rendered.contains("private/unshared"))
            XCTAssertTrue(rendered.contains("read full transcript"))
        }
    }

    @MainActor
    func testStyleTransitionReusesOnlyRenderedSections() {
        let defaults = CantripPaths.defaults
        let flags = [AdaptivePrompt.preference, "homeTransitionReuse"]
        let old = flags.map { defaults.object(forKey: $0) }
        defer { for (key, value) in zip(flags, old) { defaults.set(value, forKey: key) } }
        let home = ChatSession(id: ChatSession.cantripHomeID)
        let data = "Open project tabs:\n" + String(repeating: "- Example data for the current project.\n", count: 800)
        let user = "Show the project status"
        let input = BackendRequest(prompt: user + "\n\n" + HomeRepeatedData.dataMarker + "\n" + data + ")",
                                   userMessage: user, previousTurns: [])
        func send(warm: Bool, route: AdaptivePrompt.Route? = nil) -> String {
            home.promptObservation = warm ? .init(route: copilot, reuse: 0.93) : nil
            return home.preparedDispatch(input, route: route ?? copilot, materials: .init(),
                                         repeatSections: [HomeRepeatedData.tabs(data)]).prompt
        }
        defaults.set(true, forKey: AdaptivePrompt.preference)
        defaults.set(false, forKey: flags[1])
        home.homeRepeated.observe(session: "one")
        XCTAssertEqual(send(warm: false), input.prompt)
        let before = send(warm: true)
        XCTAssertEqual(before, input.prompt)
        defaults.set(true, forKey: flags[1])
        home.homeRepeated.observe(session: "two")
        home.turnProfiler = HarnessTurnProfiler(prompt: user)
        XCTAssertEqual(send(warm: false), input.prompt)
        let after = send(warm: true)
        let dispatch = home.turnProfiler?.promptEfficiency.latest
        XCTAssertEqual(dispatch?.homeOptions?.transitionReuse, true)
        XCTAssertEqual(dispatch?.homeStyleChanged, true)
        XCTAssertEqual(dispatch?.homeRepeatedCharactersSaved, before.count - after.count)
        print("Home transition before=\(before.utf8.count) after=\(after.utf8.count) bytes")
        XCTAssertTrue(after.contains("unchanged since"))
        XCTAssertLessThan(after.utf8.count, 500)
        let warm = home.preparedDispatch(input, route: copilot, materials: .init(),
                                         repeatSections: [HomeRepeatedData.tabs(data)])
        XCTAssertEqual(warm.forCopilotSession("two").prompt, after)
        XCTAssertEqual(warm.forCopilotSession(nil).prompt, input.prompt)
        XCTAssertEqual(warm.forCopilotSession("new").prompt, input.prompt)
        XCTAssertTrue(send(warm: false).contains("unchanged since"))
        home.homeRepeated.observe(contextTokens: 50_000)
        home.homeRepeated.observe(contextTokens: 5_000)
        XCTAssertEqual(send(warm: true), input.prompt)
        home.homeRepeated.observe(session: "three")
        XCTAssertEqual(send(warm: true), input.prompt)
        var restricted = copilot
        restricted.restricted = true
        XCTAssertEqual(send(warm: true, route: restricted), input.prompt)
        XCTAssertEqual(send(warm: true), input.prompt)
        _ = send(warm: false, route: sonnet)
        XCTAssertEqual(send(warm: true), input.prompt)
        home.resetBackendConversations()
        XCTAssertEqual(send(warm: true), input.prompt)
    }

    @MainActor
    func testWarmHomeReusesOnlyTheDeliveredCatalogAndRefreshesOnRollback() throws {
        let defaults = CantripPaths.defaults
        let previous = defaults.object(forKey: AdaptivePrompt.preference)
        let transition = defaults.object(forKey: HomeRepeatedData.transitionPreference)
        defaults.set(true, forKey: HomeRepeatedData.transitionPreference)
        defer {
            defaults.set(previous, forKey: AdaptivePrompt.preference)
            defaults.set(transition, forKey: HomeRepeatedData.transitionPreference)
        }
        let home = ChatSession(id: ChatSession.cantripHomeID)
        let label = MemoryStore.NoteLabel(name: "archive.md", title: "Annual archiving conventions")
        let stable =
            "\n\n(Persistent memory — three layers, all in notes:\n\n" + String(repeating: "CORE ", count: 100)
            + "\n\nNOTES — procedures that worked; read relevant ones BEFORE acting: \(MemoryStore.index([label]))"
            + "\n\nSESSIONS — in notes/sessions\n\nMaintain memory silently.)"
        let materials = AdaptivePrompt.Materials(memory: .init(text: stable, labels: [label]))
        home.promptObservation = .init(route: copilot, reuse: 0.93)
        home.homeRepeated.observe(session: "fixture")
        func send(_ text: String) -> String {
            let input = BackendRequest(
                prompt: text + "\n\n" + HomeRepeatedData.dataMarker + ")" + stable,
                userMessage: text, previousTurns: [])
            return home.preparedDispatch(input, route: copilot, materials: materials, repeatSections: []).prompt
        }
        defaults.set(true, forKey: AdaptivePrompt.preference)
        let cold = send("List current reminders")
        XCTAssertTrue(cold.contains("archive.md"))
        XCTAssertFalse(cold.contains(label.title))
        XCTAssertTrue(send("Show reminders due tomorrow").contains("re-read MEMORY.md"))
        home.homeRepeated.observe(contextTokens: 8000)
        home.homeRepeated.observe(contextTokens: 1500)
        XCTAssertTrue(send("Check active reminders").contains("archive.md"))
        defaults.set(false, forKey: AdaptivePrompt.preference)
        XCTAssertTrue(send("List active reminders").contains(label.title))
    }

    @MainActor
    func testResumeKeepsHandoffRequirementsAndCountsRepeatedStepLabels() throws {
        let brief = try CantripHomeHandoffBrief(
            goal: "Repair import", context: [String(repeating: "Context ", count: 275)],
            constraints: ["Never publish without approval"],
            doneWhen: "Empty inputs are rejected.\n\nValid inputs still import."
        ).composed(origin: .home(request: "Do not upload the report."))
        let chat = ChatSession()
        let run = UUID()
        var reply = ChatMessage(role: .assistant, text: "In progress")
        reply.runID = run
        reply.activities = (0..<2_439).map { i in
            ToolActivity(id: "\(i)", title: i < 2409 ? "older" : "Read queue.swift", toolName: "Read",
                         state: i == 2437 ? .failed : .succeeded, input: nil, output: "not for replay", fileChanges: [])
        }
        var steering = ChatMessage(role: .user, text: "Also verify duplicates")
        steering.runID = run
        var original = ChatMessage(role: .user, text: brief)
        original.runID = run
        chat.messages = [original, reply, steering]
        let resume = chat.resumePreamble(original: brief, runs: [run])
        XCTAssertTrue(resume.contains(brief))
        XCTAssertTrue(resume.contains(steering.text))
        let steps = try XCTUnwrap(chat.interruptedStepSummary(runs: [run]))
        XCTAssertFalse(steps.contains("older"))
        XCTAssertFalse(steps.contains("not for replay"))
        XCTAssertTrue(steps.contains("28 steps"))
        XCTAssertTrue(steps.contains("[interrupted] Read: Read queue.swift\n- [done] Read: Read queue.swift"))
        XCTAssertEqual(steps.split(separator: "\n").count, 3)
        XCTAssertNil(chat.interruptedStepSummary(runs: [UUID()]))
    }

    @MainActor
    func testHandoffCheckRetainsProofAndRejectsUnrelatedOrContradictorySuccess() throws {
        typealias Check = CantripHomeDoneWhen
        let criteria = "Verify the empty input.\n\n" + String(repeating: "Check each record. ", count: 85)
            + "Do not upload anything."
        let brief = try CantripHomeHandoffBrief(goal: "Repair import", doneWhen: criteria, dependsOn: "upstream")
            .composed(origin: .home(request: "Another project also needs changes."))
        let proof = "Empty input rejected (ImportTests.empty).\n" + String(repeating: "detail ", count: 600)
            + "\nNo upload performed."
        let input = try XCTUnwrap(Check.input(prompt: brief, replies: [proof]))
        XCTAssertEqual(input.doneWhen, criteria)
        XCTAssertEqual(input.replies, [proof])
        let long = try XCTUnwrap(Check.input(prompt: brief, replies: [proof, proof, proof, proof]))
        XCTAssertLessThanOrEqual(long.replies.map(\.count).reduce(0, +), 9_000)
        XCTAssertTrue(long.replies.allSatisfy { $0.hasSuffix("No upload performed.") })
        XCTAssertNotEqual(Check.outcome(of: .init(met: true, missing: "Upload still pending"), sendBacks: 0), .met)
        XCTAssertNotEqual(Check.outcome(of: .init(met: true, waitingFor: .user), sendBacks: 0), .met)

        let run = UUID()
        var user = ChatMessage(role: .user, text: brief)
        user.runID = run
        var own = ChatMessage(role: .assistant, text: "Failed: empty input accepted")
        own.runID = run
        var other = ChatMessage(role: .assistant, text: "Other import passed")
        other.runID = UUID()
        var task = CantripHomeDelegation(tabID: UUID(), tabTitle: "A", summary: "", prompt: brief, createdAt: Date())
        task.tabMessageID = user.id
        let messages = [user, own, other]
        XCTAssertEqual(CantripHomeDelegations.handoffReplies(task, in: messages), [own.text])
        XCTAssertEqual(CantripHomeDelegations.measuredRuns(task, messages: messages, others: []), [run])
    }

    func testHandoffQuotesMustBeGroundedAndFailuresAreNotGapsOrWaits() throws {
        typealias Check = CantripHomeDoneWhen
        let reply = "Evidence: R17 empty key rejected.\n" + String(repeating: "log ", count: 3_000)
            + "\nEvidence: R17 sort failed.\nBuild succeeded."
        let input = try XCTUnwrap(Check.input(prompt: "Done when: reject empty keys", replies: [reply]))
        XCTAssertLessThanOrEqual(input.replies[0].count, 9_000)
        func outcome(_ json: String) throws -> Check.Outcome {
            Check.outcome(of: try Check.Verdict.parse(json, input: input), sendBacks: 0)
        }
        XCTAssertEqual(try outcome(#"{"met":true,"confidence":0.95,"evidence":["R17 empty key rejected."]}"#), .met)
        XCTAssertNotEqual(try outcome(#"{"met":true,"confidence":1,"evidence":["Build succeeded."]}"#), .met)
        XCTAssertNotEqual(try outcome(#"{"met":true,"confidence":0.1,"evidence":["R17 empty key rejected."]}"#), .met)
        XCTAssertThrowsError(try outcome(#"{"met":true,"confidence":1,"evidence":["R18 empty key rejected."]}"#))
        let multi = Check.Input(doneWhen: "1. Reject empty key\n2. Verify sorting", goal: nil, replies: input.replies)
        XCTAssertThrowsError(try Check.Verdict.parse(#"{"met":true,"confidence":1,"evidence":["R17 empty key rejected."]}"#, input: multi))
        XCTAssertThrowsError(try outcome(#"{"met":true,"confidence":1,"needsUser":"yes"}"#))
        XCTAssertEqual(try outcome(#"{"met":false,"confidence":1,"issue":"missingEvidence","missing":"No receipt"}"#),
                       .sendBack("Missing evidence: No receipt"))
        XCTAssertEqual(try outcome(#"{"met":false,"confidence":1,"issue":"failedCheck","missing":"Sort","evidence":["R17 sort failed."]}"#),
                       .sendBack("Failed check: Sort"))
        XCTAssertEqual(try outcome(#"{"met":false,"confidence":1,"waitingFor":"schedule","missing":"Pending"}"#),
                       .waiting(.schedule, "Pending"))
        XCTAssertNotEqual(try outcome(#"{"met":true,"confidence":1,"waitingFor":"install","evidence":["R17 empty key rejected."]}"#), .met)
    }

    func testCallLedgerNeverDividesOrDoublesTotals() throws {
        let p = HarnessTurnProfiler(prompt: "unreported-private-text")
        let request = BackendRequest(prompt: "secret-file-name", userMessage: "secret-file-name", previousTurns: [])
        let choice = AdaptivePrompt.select(sonnet, job: .project, enabled: true)
        let built = AdaptivePrompt.build(request, materials: .init(), choice: choice)
        p.promptEfficiency.record(
            built, route: sonnet, choice: choice, specialistCharacters: 0, userCharacters: 16, store: .shared)
        p.dispatch()
        p.context(.init(tokens: 1000, systemTokens: 40, toolTokens: 70, conversationTokens: 890))
        p.usage(
            .init(
                backend: "copilot", costUSD: 0, inputTokens: 13, outputTokens: 2,
                cachedInputTokens: 0, reportsCached: true, subagent: true))
        p.usage(
            .init(
                backend: "copilot", costUSD: 0, inputTokens: 1000, outputTokens: 20,
                cachedInputTokens: 900, reportsCached: true))
        let calls = p.promptEfficiency.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertNil(calls[0].schemas)
        XCTAssertEqual(calls[1].schemas, 70)
        XCTAssertEqual(calls[1].uncachedInput, 100)
        XCTAssertEqual(calls[0].uncachedInput, 13)
        XCTAssertEqual(p.input, 1013)
        XCTAssertEqual(p.cached, 900)
        let claude = HarnessTurnProfiler(prompt: "hidden")
        claude.context(
            ClaudeCodeBackend.callContext(
                [
                    "input_tokens": 50, "cache_read_input_tokens": 100,
                    "cache_creation_input_tokens": 25,
                ], subagent: false))
        claude.usage(
            .init(
                backend: "Claude Code", costUSD: 0, inputTokens: 300, outputTokens: 40,
                cachedInputTokens: 120, modelCalls: 2, reportsCached: true))
        XCTAssertEqual(claude.input, 300)
        XCTAssertEqual(claude.promptEfficiency.calls.count, 1)
        XCTAssertEqual(claude.promptEfficiency.calls.first?.uncachedInput, 75)
        XCTAssertNil(claude.promptEfficiency.calls.first?.output)
        for _ in 0..<90 { p.context(.init(invocation: .init(input: 80))) }
        XCTAssertEqual(p.promptEfficiency.calls.count, 64)
        XCTAssertEqual(p.promptEfficiency.omittedCalls, 28)
        let data = try JSONEncoder().encode(p.finish(success: true).0)
        let serialized = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(serialized.contains("secret-file-name"))
        XCTAssertFalse(serialized.contains("unreported-private-text"))
        XCTAssertEqual(try JSONDecoder().decode(HarnessTurnProfile.self, from: data).prompt?.calls.count, 64)
    }

    func testUncachedPerVerifiedCountsFailuresAndRejectsIncompleteData() throws {
        func row(_ input: Int, _ cached: Int?, _ acceptance: HarnessAcceptance) -> HarnessTelemetryRecord {
            var prompt = PromptEfficiency()
            let request = BackendRequest(prompt: "test", userMessage: "test", previousTurns: [])
            let choice = AdaptivePrompt.select(luna, job: .project, enabled: true)
            prompt.record(
                AdaptivePrompt.build(request, materials: .init(), choice: choice),
                route: luna, choice: choice, specialistCharacters: nil, userCharacters: 4, store: .shared)
            return HarnessTelemetryRecord(
                schemaVersion: 2, kind: .turn, timestamp: Date(), inputTokens: input,
                cachedTokens: cached, profile: .init(firstTokenMS: 200, prompt: prompt),
                acceptance: acceptance)
        }
        let measured = [row(1000, 700, .verified), row(500, 0, .unverified), row(100, 50, .notRequired)]
        let group = try XCTUnwrap(PromptComparison.aggregate(measured).first)
        XCTAssertEqual(group.uncachedPerVerified, 800)
        XCTAssertEqual(group.cacheReuse ?? -1, 750.0 / 1600, accuracy: 0.0001)
        let partial = try XCTUnwrap(PromptComparison.aggregate(measured + [row(150, nil, .unverified)]).first)
        XCTAssertNil(partial.uncachedPerVerified)
        XCTAssertEqual(partial.cacheReuse, group.cacheReuse)
        XCTAssertNil(row(12, 15, .verified).uncachedInput)
        var mixed = measured[0]
        mixed.fallbackCount = 1
        XCTAssertTrue(PromptComparison.aggregate([mixed]).isEmpty)

        let options = PromptEfficiency.HomeOptions(transitionReuse: true, selectiveContext: false, toolPreviews: false)
        var home = measured[0]
        home.tabKind = .home
        home.wallClockMS = 900
        home.profile?.repeatedReads = 2
        let legacy = home
        home.profile?.prompt?.dispatches[0].homeOptions = options
        var tools = home
        tools.profile?.prompt?.dispatches[0].homeOptions = .init(transitionReuse: true, selectiveContext: false, toolPreviews: true)
        tools.acceptance = .unverified
        let cohorts = PromptComparison.aggregate(measured + [legacy, home, tools])
        XCTAssertEqual(Set(cohorts.map(\.id)).count, 4)
        let reuse = try XCTUnwrap(cohorts.first { $0.homeOptions == options })
        XCTAssertEqual(reuse.uncachedPerVerified, 300)
        XCTAssertEqual(reuse.wallClockMS?.p50, 900)
        XCTAssertEqual(reuse.repeatedReads?.p95, 2)
        XCTAssertNil(cohorts.first { $0.homeOptions?.toolPreviews == true }?.uncachedPerVerified)
        let changed = try XCTUnwrap(tools.profile?.prompt?.latest)
        home.profile?.prompt?.dispatches.append(changed)
        XCTAssertTrue(PromptComparison.aggregate([home]).isEmpty)
    }

    func testReadPointersExpireWhenResultChangesAndNeverCrossRequests() throws {
        let body = String(repeating: "return 4\n", count: 150)
        let changed = body.replacingOccurrences(of: "4", with: "5")
        func history(_ results: [String]) -> [[String: Any]] {
            results.enumerated().flatMap { i, content -> [[String: Any]] in
                let call =
                    ["id": "read-\(i)", "function": ["name": "read_file", "arguments": "same-path"]] as [String: Any]
                return [
                    ["role": "assistant", "tool_calls": [call]],
                    ["role": "tool", "tool_call_id": "read-\(i)", "content": content],
                ]
            }
        }
        var messages = history([body, body, changed, body])
        XCTAssertGreaterThan(ToolOutputPruner.foldRepeatedReads(&messages), 0)
        XCTAssertEqual(messages[1]["content"] as? String, body)
        XCTAssertTrue((messages[3]["content"] as? String)?.contains("read-0") == true)
        XCTAssertEqual(messages[5]["content"] as? String, changed)
        XCTAssertEqual(messages[7]["content"] as? String, body)
        var next = history([body])
        XCTAssertEqual(ToolOutputPruner.foldRepeatedReads(&next), 0)
        let p = HarnessTurnProfiler(prompt: "review")
        p.dispatch()
        for (i, content) in [body, changed, changed].enumerated() {
            p.activity(
                ToolActivity(
                    id: String(i), title: "Read", toolName: "view", state: .succeeded,
                    input: "same-path", output: content, fileChanges: []))
        }
        XCTAssertEqual(p.finish(success: true).0.repeatedReads, 1)
    }

    func testLocalReserveAndNamedTaskSurvivePressure() {
        let route = AdaptivePrompt.Route(
            backend: .localModel, model: "local-test", window: 8192,
            restricted: true, boundedLocal: true)
        let choice = AdaptivePrompt.select(route, job: .question, enabled: true)
        XCTAssertEqual(choice.budget, 4096)
        let lines = (0..<110).map { "- \($0): " + String(repeating: "inventory ", count: 16) }
        let inputs = HomeLocalProfile.Inputs(
            request: "Locate cobalt archives reminder",
            taskIndex: lines + ["- pin-42: cobalt archives reminder"])
        let focused = HomeLocalProfile.build(inputs, budget: 4096, prioritizeMatches: true)
        XCTAssertLessThanOrEqual(focused.estimatedTokens, 4096)
        XCTAssertTrue(focused.message.contains("pin-42"))
        XCTAssertTrue(focused.system.contains("no tools"))
    }
}
