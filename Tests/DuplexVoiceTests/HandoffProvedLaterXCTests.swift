import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// A Home handoff's later proofs (`provedLater`) on the real code: they stay out of the Done when
/// criteria, a handoff whose done-now check passed and whose later proof is open is waiting (never
/// failed), one later check decides only met / failed / still waiting, and its Upcoming step runs
/// Cantrip's own check once without delivering a message to any tab. The decisions are recorded
/// for the gate's differential check (`Verification/reference/handoff_proved_later.py`).
@MainActor
final class HandoffProvedLaterXCTests: XCTestCase {
    private typealias Later = CantripHomeProvedLater
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("proved-later-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private static func json(_ value: String?) -> Any { value ?? NSNull() }

    func testRecordedProvedLaterDecisions() throws {
        var rows: [[String: Any]] = []

        // How a handoff stands, for every done-now state, waiting reason and set of later proofs.
        let states: [CantripHomeDoneWhen.State?] = [nil, .met, .notMet, .unchecked]
        let waits: [CantripHomeDoneWhen.Waiting?] = [nil, .install, .schedule, .user]
        let laters: [[(Later.Kind, Later.State)]] = [
            [], [(.install, .waiting)], [(.schedule, .waiting)], [(.user, .waiting)], [(.time, .waiting)],
            [(.install, .met)], [(.schedule, .failed)], [(.install, .met), (.time, .waiting)],
            [(.user, .waiting), (.install, .failed)], [(.install, .met), (.user, .met)], [(.time, .waiting), (.install, .waiting)],
        ]
        for state in states {
            for waiting in waits where waiting == nil || state == .notMet {
                for later in laters {
                    for firstTry in [true, false] {
                        let items = later.map { Later.Item(text: "Proof (\($0.0.rawValue))", kind: $0.0, state: $0.1) }
                        var stats = Later.Stats()
                        stats.add(state, waiting: waiting, later: items, firstTry: firstTry)
                        let laterRows: [[String: String]] = later.map { ["kind": $0.0.rawValue, "state": $0.1.rawValue] }
                        let event: [String: Any] = [
                            "kind": "standing", "doneNow": Self.json(state?.rawValue), "waiting": Self.json(waiting?.rawValue),
                            "later": laterRows, "firstTry": firstTry,
                        ]
                        let result: [String: Any] = [
                            "standing": Self.json(Later.standing(state, waiting: waiting, later: items)?.rawValue),
                            "waitingFor": Self.json(Later.waitingKind(state, waiting: waiting, later: items)?.rawValue),
                            "label": Self.json(Later.label(state, waiting: waiting, later: items)),
                            "graded": stats.graded, "passed": stats.firstTryPassed,
                        ]
                        rows.append(["event": event, "result": result])
                    }
                }
            }
        }

        // What one later check decides from the checker's verdict.
        typealias Verdict = CantripHomeDoneWhen.Verdict
        let issues: [Verdict.Issue?] = [nil, .missingEvidence, .failedCheck]
        let reasons: [CantripHomeDoneWhen.Waiting?] = [nil, .install, .user]
        for met in [true, false] {
            for confidence in [0.9, 0.3] {
                for issue in issues {
                    for reason in reasons {
                        for quoted in [true, false] {
                            let verdict = Verdict(met: met, missing: met ? "" : "Not shown.", confidence: confidence, waitingFor: reason,
                                                  issue: issue, evidence: quoted ? ["the build is live and shows it"] : [])
                            let event: [String: Any] = [
                                "kind": "laterCheck", "met": met, "confidence": confidence, "issue": Self.json(issue?.rawValue),
                                "waitingFor": Self.json(reason?.rawValue), "quoted": quoted, "ran": true,
                            ]
                            let state: String = Later.decision(for: .success(verdict)).state.rawValue
                            rows.append(["event": event, "result": ["state": state]])
                        }
                    }
                }
            }
        }
        let notRun: String = Later.decision(for: .failure(MessageRoutingError.unavailable("down"))).state.rawValue
        let notRunEvent: [String: Any] = ["kind": "laterCheck", "ran": false]
        rows.append(["event": notRunEvent, "result": ["state": notRun]])

        // The check at the end of the turn: its criteria are doneWhen alone, the later proofs are
        // named to the checker as not part of it, and the tab's prompt lists them apart.
        let briefs: [(String, [Later.Proposal])] = [
            ("The relay tests pass.", []),
            ("The relay tests pass.", [.init(text: "The installed build shows the relay card.", kind: .install)]),
            ("1. Tests pass.\n2. The branch is pushed.", [.init(text: "A day of use logs no relay errors.", kind: .time, checkAfter: "+24h"),
                                                         .init(text: "The store review approves it.", kind: .user)]),
            ("Commits are listed by hash.", [.init(text: "The 4:30 AM run reports success.", kind: .schedule, checkAfter: "+12h")]),
        ]
        for (doneWhen, later) in briefs {
            let brief = CantripHomeHandoffBrief(goal: "Ship the relay", context: ["It is on the relay branch."],
                                                constraints: ["Don't change the API."], doneWhen: doneWhen, provedLater: later)
            let prompt = try brief.composed(origin: .home(request: "ship it"))
            var input = try XCTUnwrap(CantripHomeDoneWhen.input(prompt: prompt, replies: ["Tests pass.\n\nOutcome: done."]))
            input.provedLater = Later.items(from: later)?.map(\.text)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
            let named: [String] = encoded["provedLater"] as? [String] ?? []
            let listed: Int = later.filter { prompt.contains("- \($0.text) (waits on ") }.count
            let event: [String: Any] = ["kind": "turnEnd", "doneWhen": doneWhen, "later": later.map(\.text)]
            let result: [String: Any] = ["criteria": input.doneWhen, "named": named, "listedForTab": listed]
            rows.append(["event": event, "result": result])
        }

        XCTAssertEqual(rows.count, 231, "154 standings, 73 later checks, 4 briefs")
        let url: URL = {
            let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
            return env.isEmpty ? directory : URL(fileURLWithPath: env)
        }()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
        try data.write(to: url.appendingPathComponent("handoff_proved_later.json"), options: .atomic)
    }

    /// The audit's case: the finish line is proved, the later proof isn't. It reads as done now plus
    /// waiting, the checker's outcome is `met` (so nothing is sent back), and the old wording is gone.
    func testDoneNowMetWithALaterProofOpenIsWaitingNotNotMet() throws {
        let verdict = CantripHomeDoneWhen.Verdict(met: true, evidence: ["RelayTests: 12 passed"])
        XCTAssertEqual(CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0), .met)
        let later = [Later.Item(text: "The installed build shows the relay card.", kind: .install)]
        XCTAssertEqual(Later.standing(.met, waiting: nil, later: later), .waiting)
        XCTAssertEqual(Later.label(.met, waiting: nil, later: later), "waitingInstall")
        XCTAssertEqual(Later.summary(.met, waiting: nil, later: later), "Done now ✓ · waiting on an install")

        var handoff = CantripHomeDelegation(tabID: UUID(), tabTitle: "Cantrip", summary: "Ship the relay", prompt: "Goal: Ship it",
                                            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        handoff.status = .completed
        handoff.finishedAt = handoff.createdAt.addingTimeInterval(600)
        handoff.doneWhenState = .met
        handoff.outcome = "Tests pass; v2 is staged."
        handoff.provedLater = later
        let card = try XCTUnwrap(CantripHomeHandoffResult(handoff, now: handoff.createdAt.addingTimeInterval(601)))
        XCTAssertEqual(card.state, .completed)
        XCTAssertTrue(card.detail.contains("Done now ✓ · waiting on an install."), card.detail)
        XCTAssertFalse(card.detail.lowercased().contains("not met"), card.detail)
        XCTAssertEqual((card.snapshot["doneWhen"] as? [String: Any])?["state"] as? String, "waitingInstall")
        XCTAssertEqual((handoff.snapshot["doneWhen"] as? [String: Any])?["doneNow"] as? String, "met")
        // Stored state stays a value every build knows: `met`, with the items beside it.
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(handoff)) as? [String: Any])
        XCTAssertEqual(saved["doneWhenState"] as? String, "met")
        XCTAssertNil(saved["doneWhenWaiting"])
        XCTAssertEqual((saved["provedLater"] as? [[String: Any]])?.first?["state"] as? String, "waiting")
    }

    /// The Upcoming step of a later proof: due -> Cantrip's own check runs exactly once and nothing
    /// is delivered as a message; before it's due, and after it ran, nothing happens.
    func testALaterProofStepRunsItsCheckOnceAndDeliversNoMessage() throws {
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var clock = start
        upcoming.now = { clock }
        var ran: [ScheduledStep.HandoffCheck] = []
        var cancelled: [ScheduledStep.HandoffCheck] = []
        upcoming.runHandoffCheck = { ran.append($0) }
        upcoming.cancelledHandoffCheck = { cancelled.append($0) }

        let check = ScheduledStep.HandoffCheck(handoffID: UUID(), itemID: UUID())
        var step = ScheduledStep(title: "Checks a later proof", message: "Check it by hand.", tabID: ChatSession.cantripHomeID,
                                 runAt: start.addingTimeInterval(7_200))
        step.handoffCheck = check
        let saved = try upcoming.addStep(step)
        upcoming.tick()
        XCTAssertTrue(ran.isEmpty, "not due yet")
        XCTAssertEqual(upcoming.items().filter { $0.kind == .step }.map(\.id), ["step:\(saved.id.uuidString)"], "listed in Upcoming")

        clock = start.addingTimeInterval(7_201)
        upcoming.tick()
        upcoming.tick()
        XCTAssertEqual(ran, [check], "its check ran once")
        XCTAssertEqual(upcoming.records.steps.first?.status, .delivered)
        XCTAssertTrue(upcoming.items().filter { $0.kind == .step }.isEmpty)
        // A reload doesn't run it again.
        let reloaded = upcoming.store.load()
        XCTAssertEqual(reloaded.steps.first?.status, .delivered)
        XCTAssertEqual(reloaded.steps.first?.handoffCheck, check)

        // Cancelling one that is still scheduled tells the handoff, and it never runs.
        var second = ScheduledStep(title: "Checks another later proof", message: "Check it by hand.", tabID: ChatSession.cantripHomeID,
                                   runAt: clock.addingTimeInterval(3_600))
        second.handoffCheck = .init(handoffID: check.handoffID, itemID: UUID())
        let other = try upcoming.addStep(second)
        _ = try upcoming.cancel("step:\(other.id.uuidString)")
        clock = clock.addingTimeInterval(7_200)
        upcoming.tick()
        XCTAssertEqual(cancelled, [try XCTUnwrap(second.handoffCheck)])
        XCTAssertEqual(ran, [check])
    }

    /// The whole path on the real delegations, Upcoming and sessions: a handoff whose finish line is
    /// proved and whose later proofs aren't ends met plus waiting with nothing sent back; however
    /// often Home refreshes, each proof has exactly one Upcoming step; and that step's check asks
    /// the checker about that one proof only, from the later reply, without a message to any tab.
    func testEachLaterProofGetsOneStepWhoseCheckGradesOnlyThatProof() async throws {
        let settings = AppSettings.shared
        let saved = (settings.memoryEnabled, settings.attachScreen, settings.voiceMode)
        settings.memoryEnabled = false
        settings.attachScreen = false
        settings.voiceMode = false
        let savedCheck = CantripHomeDoneWhen.check
        let checker = Checker()
        checker.verdicts = [.init(met: true, evidence: ["RelayTests: 12 passed"])]
        CantripHomeDoneWhen.check = { input, _ in try await checker.answer(input) }

        let backend = TabBackend()
        func session(_ id: UUID? = nil, _ backend: TabBackend) -> ChatSession {
            let overrides = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) })
            let made = id.map { ChatSession(id: $0, copilotBackend: backend, backendOverrides: overrides) }
                ?? ChatSession(copilotBackend: backend, backendOverrides: overrides)
            made.messages = []
            return made
        }
        let home = session(ChatSession.cantripHomeID, TabBackend())
        let tab = session(nil, backend)
        try tab.updateTab(name: "Cantrip")
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID, TabBackend()),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID, TabBackend()))
        manager.sessions = [tab]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        manager.upcoming = upcoming
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        defer {
            CantripHomeDoneWhen.check = savedCheck
            (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = saved
            home.cancel()
            tab.cancel()
        }

        let texts = ["The installed build shows the relay card.", "A day of use logs no relay errors."]
        let later: [Later.Proposal] = [.init(text: texts[0], kind: .install, checkAfter: "+2h"), .init(text: texts[1], kind: .time)]
        let prompt = try CantripHomeHandoffBrief(goal: "Ship the relay", context: [], constraints: [],
                                                 doneWhen: "The relay tests pass.", provedLater: later)
            .composed(origin: .home(request: nil))
        let handoff = try delegations.dispatch(.init(tabID: tab.id, summary: "Ship the relay", prompt: prompt, provedLater: later))
        var handing = ChatMessage(role: .assistant, text: "Handing this to Cantrip.")
        handing.delegations = [handoff]
        home.messages.append(ChatMessage(role: .user, text: "Ship the relay"))
        home.messages.append(handing)
        func current() -> CantripHomeDelegation? { home.messages.flatMap(\.delegations).first { $0.id == handoff.id } }
        func sentBack() -> Bool {
            tab.messages.contains { $0.text.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) || $0.text.contains("later proof") }
                || !tab.queued.isEmpty
        }

        try await waitUntil { backend.sink != nil }
        backend.complete(with: "RelayTests: 12 passed. Built and staged v2; the install is pending.\n\nOutcome: tests pass, v2 staged.")
        try await waitUntil { !tab.isStreaming }
        delegations.refresh()
        try await waitUntil { current()?.doneWhenState == .met && current()?.provedLater?.allSatisfy { $0.stepID != nil } == true }

        // The check at the end of the turn graded doneWhen alone, and the handoff waits: not "not met".
        XCTAssertEqual(checker.asked.map(\.doneWhen), ["The relay tests pass."])
        XCTAssertEqual(checker.asked.first?.provedLater, texts)
        let done = try XCTUnwrap(current())
        XCTAssertEqual(done.status, .completed)
        XCTAssertNil(done.doneWhenSendBacks)
        XCTAssertEqual(done.provedLater?.map(\.state), [.waiting, .waiting])
        XCTAssertEqual(Later.standing(done.doneWhenState, waiting: done.doneWhenWaiting, later: done.provedLater), .waiting)
        XCTAssertEqual(Later.label(done.doneWhenState, waiting: done.doneWhenWaiting, later: done.provedLater), "waitingInstall")
        XCTAssertFalse(sentBack(), "nothing goes back to the tab over a later proof")

        // One step per proof, owned by Home, however often Home refreshes.
        delegations.refresh()
        delegations.refresh()
        delegations.refresh()
        let items = try XCTUnwrap(current()?.provedLater)
        let steps = upcoming.records.steps
        XCTAssertEqual(steps.count, 2, "\(steps.map(\.title))")
        for item in items {
            let own = steps.filter { $0.handoffCheck == .init(handoffID: handoff.id, itemID: item.id) }
            XCTAssertEqual(own.map(\.id), [try XCTUnwrap(item.stepID)])
            XCTAssertEqual(own.first?.runAt, item.checkAt)
            XCTAssertEqual(own.first?.tabID, home.id)
        }

        // The install happens and the tab says so later; then the first proof's check is due.
        tab.submitRemote("v2 is installed. Show the relay card.", mode: .queue)
        try await waitUntil { backend.sink != nil }
        backend.complete(with: "v2 is live: the relay card shows it is connected.\n\nOutcome: the installed build shows the relay card.")
        try await waitUntil { !tab.isStreaming }
        let prompts = tab.messages.filter { $0.role == .user }.count
        checker.verdicts = [.init(met: true, evidence: ["v2 is live: the relay card shows"])]
        let due = try XCTUnwrap(items[0].checkAt).addingTimeInterval(1)
        upcoming.now = { due }
        upcoming.tick()
        try await waitUntil { current()?.provedLater?.first?.state == .met }
        upcoming.tick()
        delegations.refresh()

        XCTAssertEqual(checker.asked.count, 2, "one check, of one proof")
        XCTAssertEqual(checker.asked.last?.doneWhen, texts[0])
        XCTAssertNil(checker.asked.last?.provedLater)
        XCTAssertEqual(checker.asked.last?.replies.last?.contains("v2 is live: the relay card shows"), true)
        let after = try XCTUnwrap(current())
        XCTAssertEqual(after.provedLater?.map(\.state), [.met, .waiting])
        XCTAssertEqual(after.provedLater?.first?.checks, 1)
        XCTAssertEqual(after.doneWhenState, .met)
        XCTAssertNil(after.doneWhenRechecks)
        XCTAssertEqual(upcoming.records.steps.first { $0.id == items[0].stepID }?.status, .delivered)
        XCTAssertEqual(upcoming.records.steps.first { $0.id == items[1].stepID }?.status, .scheduled)
        XCTAssertEqual(tab.messages.filter { $0.role == .user }.count, prompts, "the check sent the tab nothing")
        XCTAssertFalse(sentBack())
        XCTAssertFalse(home.messages.contains { $0.role == .user && $0.text.contains("later proof") }, "nor Home a message")
    }

    @MainActor
    private final class Checker {
        var asked: [CantripHomeDoneWhen.Input] = []
        var verdicts: [CantripHomeDoneWhen.Verdict] = []
        func answer(_ input: CantripHomeDoneWhen.Input) throws -> CantripHomeDoneWhen.Verdict {
            asked.append(input)
            guard !verdicts.isEmpty else { throw MessageRoutingError.unavailable("no verdict left") }
            return verdicts.removeFirst()
        }
    }

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        var sink: ((BackendEvent) -> Void)?
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) { sink = onEvent }
        func cancel() { sink = nil }
        func reset() { sink = nil }
        func complete(with text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }
    }

    private func waitUntil(timeout: TimeInterval = 10, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Telemetry counts a handoff that waits apart from one that failed, and first-pass acceptance
    /// is out of the handoffs whose done-now check gave a verdict.
    func testTelemetryCountsWaitingApartFromFailed() throws {
        let telemetry = HarnessTelemetryStore(fileURL: directory.appendingPathComponent("telemetry.jsonl"),
                                              keyURL: directory.appendingPathComponent("telemetry.key"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tab = UUID()
        func record(_ state: CantripHomeDoneWhen.State, waiting: CantripHomeDoneWhen.Waiting? = nil, later: [Later.Item]? = nil,
                    firstPass: Bool = true) {
            telemetry.recordHandoff(
                tabID: tab, handoffID: UUID(), turnsToDone: 1, wallClockMS: 1_000, doneWhenChecked: true,
                doneWhenFirstPass: state == .met && firstPass, doneWhenAttempts: firstPass ? 1 : 2, acceptance: .partiallyVerified,
                deferred: waiting != nil, standing: Later.standing(state, waiting: waiting, later: later),
                waitingFor: Later.waitingKind(state, waiting: waiting, later: later), timestamp: now)
        }
        record(.met)
        record(.met, firstPass: false)
        record(.notMet)
        record(.met, later: [Later.Item(text: "The installed build shows it.", kind: .install)])
        record(.met, later: [Later.Item(text: "A day of use logs no errors.", kind: .time)])
        record(.notMet, waiting: .user)
        record(.unchecked)
        record(.met, later: [Later.Item(text: "The nightly run passes.", kind: .schedule, state: .failed)])
        // A row from before the split: checked, not first-pass, no standing.
        telemetry.recordHandoff(tabID: tab, handoffID: UUID(), turnsToDone: 2, wallClockMS: 1_000, doneWhenChecked: true,
                                doneWhenFirstPass: false, doneWhenAttempts: 2, timestamp: now)

        let summary = telemetry.summary(now: now.addingTimeInterval(1))
        XCTAssertEqual(summary.doneWhenStandingCounts, ["met": 2, "failed": 2, "waiting": 3, "unchecked": 1, "legacy": 1])
        XCTAssertEqual(summary.doneWhenWaitingCounts, ["install": 1, "time": 1, "user": 1])
        // Graded: 5 met done-now checks (two of them now wait on a later proof, one saw its later
        // proof fail), 1 miss and the older row. The wait on the user and the undecided one are out.
        XCTAssertEqual(summary.doneWhenCheckedCount, 7)
        XCTAssertEqual(summary.doneWhenFirstPassCount, 4)
        XCTAssertEqual(summary.doneWhenLine, "Done-When handoffs: 2 met · 2 failed · 3 waiting (install 1, user 1, time 1) · 1 unchecked"
                       + " · 1 recorded before the split · 1st-pass 4/7 graded")
    }

    /// `cantrip handoffs --json` carries the Done when notes (it printed null for them unless
    /// `--notes` was also given); `--no-notes` leaves them out, and the text list still asks.
    func testHandoffsJSONHasTheNotesUnlessToldNot() throws {
        XCTAssertTrue(try CantripCLI.parseHandoffs(["--json"]).notes)
        XCTAssertTrue(try CantripCLI.parseHandoffs(["--days", "3", "--json"]).notes)
        XCTAssertFalse(try CantripCLI.parseHandoffs(["--json", "--no-notes"]).notes)
        XCTAssertFalse(try CantripCLI.parseHandoffs(["--no-notes", "--json"]).notes)
        XCTAssertFalse(try CantripCLI.parseHandoffs([]).notes)
        XCTAssertTrue(try CantripCLI.parseHandoffs(["--notes"]).notes)
        XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip handoffs --json --no-notes"))

        let manager = SessionManager()
        let tab = ChatSession(copilotBackend: TabBackend())
        try tab.updateTab(name: "Cantrip")
        manager.sessions = [tab]
        defer { tab.cancel() }
        let now = Date()
        var handoff = CantripHomeDelegation(tabID: tab.id, tabTitle: "Cantrip", summary: "Missed", prompt: "Goal: Missed",
                                            createdAt: now.addingTimeInterval(-3_600))
        handoff.status = .completed
        handoff.finishedAt = now.addingTimeInterval(-1_800)
        handoff.doneWhenState = .notMet
        handoff.doneWhenNote = "Missing evidence: the tests never ran."
        handoff.doneWhenHistory = [.init(at: now, state: "missingEvidence", note: "Missing evidence: the tests never ran.", recheck: false)]
        var item = Later.Item(text: "The nightly run passes.", kind: .schedule, state: .failed)
        item.note = "Failed check: the nightly run exited 1."
        handoff.provedLater = [item]
        var reply = ChatMessage(role: .assistant, text: "Handing this off.")
        reply.delegations = [handoff]
        manager.homeSession.messages = [ChatMessage(role: .user, text: "do this"), reply]
        func entry(_ arguments: [String]) throws -> [String: Any] {
            let report = HandoffReport.snapshot(
                manager: manager, now: now, runs: [], childStore: ChildTabStore(url: directory.appendingPathComponent("child-tabs.json")),
                log: HandoffLog(url: directory.appendingPathComponent("handoff-log-\(UUID().uuidString).json")),
                notes: try CantripCLI.parseHandoffs(arguments).notes)
            // As the CLI prints it.
            let wire = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: report)) as? [String: Any]
            return try XCTUnwrap((wire?["handoffs"] as? [[String: Any]])?.first { $0["id"] as? String == handoff.id.uuidString })
        }
        let json = try entry(["--json"])
        XCTAssertEqual(json["doneWhenNote"] as? String, "Missing evidence: the tests never ran.")
        XCTAssertEqual((json["doneWhenHistory"] as? [[String: Any]])?.first?["note"] as? String, "Missing evidence: the tests never ran.")
        XCTAssertEqual((json["provedLater"] as? [[String: Any]])?.first?["note"] as? String, "Failed check: the nightly run exited 1.")
        let bare = try entry(["--json", "--no-notes"])
        XCTAssertTrue(bare["doneWhenNote"] is NSNull)
        XCTAssertTrue((bare["doneWhenHistory"] as? [[String: Any]])?.first?["note"] is NSNull)
        XCTAssertTrue((bare["provedLater"] as? [[String: Any]])?.first?["note"] is NSNull)
        XCTAssertEqual(bare["doneWhen"] as? String, "notMet", "states stay")
    }

    /// Items survive what a newer build may write, and an older build's handoff has none.
    func testStoredItemsDecodeLeniently() throws {
        let future = #"[{"id":"not-a-uuid","text":"A proof.","kind":"moonPhase","state":"deferred","checks":"two","extra":{"a":1}}]"#
        let items = try JSONDecoder().decode([Later.Item].self, from: Data(future.utf8))
        XCTAssertEqual(items.map(\.text), ["A proof."])
        XCTAssertEqual(items.first?.kind, .time)
        XCTAssertEqual(items.first?.state, .waiting)
        XCTAssertNil(items.first?.checks)
        let old = #"{"id":"\#(UUID().uuidString)","tabID":"\#(UUID().uuidString)","tabTitle":"Cantrip","summary":"Old","prompt":"Goal: x","createdAt":0,"status":"completed","doneWhenState":"notMet","doneWhenWaiting":"install"}"#
        let handoff = try JSONDecoder().decode(CantripHomeDelegation.self, from: Data(old.utf8))
        XCTAssertNil(handoff.provedLater)
        XCTAssertEqual(Later.label(handoff.doneWhenState, waiting: handoff.doneWhenWaiting, later: handoff.provedLater), "waitingInstall")
        XCTAssertEqual(Later.standing(handoff.doneWhenState, waiting: handoff.doneWhenWaiting, later: nil), .waiting)
    }
}
