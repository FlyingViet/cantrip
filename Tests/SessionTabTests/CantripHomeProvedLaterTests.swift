import Foundation

/// `provedLater` on a Home handoff: proofs that can only exist after the turn are kept out of the
/// Done when check, wait on the handoff, and get one scheduled check each that grades only that
/// item and never sends the tab back.
extension SessionTabTests {
    @MainActor
    static func testCantripHomeProvedLater() async throws {
        try testProvedLaterSchemaAndBrief()
        try await testProvedLaterEndsDoneNowMetAndWaiting()
        try await testProvedLaterNotProvenKeepsWaitingThenFollowsUp()
        try testProvedLaterStoredFormatsStayCompatible()
        try testProvedLaterInTheHandoffReport()
        try testHandoffStatsCountWaitingApart()
        try testHandoffNotesAreInTheJSON()
        print("Cantrip Home provedLater passed")
    }

    /// The `cantrip-delegate` schema takes an optional `provedLater` array; the tab's prompt names
    /// the items outside "Done when:".
    @MainActor
    static func testProvedLaterSchemaAndBrief() throws {
        typealias Later = CantripHomeProvedLater
        func proposal(_ later: String) throws -> CantripHomeDelegationProposal {
            let json = #"{"tabID":"\#(UUID().uuidString)","summary":"Ship it","goal":"Ship the relay","doneWhen":"The relay tests pass.""#
                + later + "}"
            return try JSONDecoder().decode(CantripHomeDelegationProposal.self, from: Data(json.utf8))
        }
        try laterExpect(try proposal("").provedLater == nil && proposal(#","provedLater":null"#).provedLater == nil,
                     "provedLater is optional")
        let full = try proposal(#"""
        ,"provedLater":[{"text":"The new build is live and shows the card.","kind":"install","checkAfter":"+2h"},
        {"text":"The owner approved the TestFlight build.","kind":"approval"},
        "A day of use logs no relay errors.",
        {"text":"The 4:30 AM run reports success.","kind":"schedule","checkAfter":36}]
        """#)
        precondition(full.provedLater == [
            .init(text: "The new build is live and shows the card.", kind: .install, checkAfter: "+2h"),
            .init(text: "The owner approved the TestFlight build.", kind: .user),
            .init(text: "A day of use logs no relay errors.", kind: .time),
            .init(text: "The 4:30 AM run reports success.", kind: .schedule, checkAfter: "+36h"),
        ], "\(String(describing: full.provedLater))")
        try laterExpect(try proposal(#","provedLater":{"text":"One proof.","kind":"time"}"#).provedLater?.count == 1, "one item, not a list")
        do {
            _ = try proposal(#","provedLater":7"#)
            preconditionFailure("an unusable provedLater is refused so Home can correct it")
        } catch let error as CantripHomeError {
            precondition(error.status == 422, "\(error)")
        }

        let items = laterNeed(Later.items(from: full.provedLater))
        precondition(items.map(\.kind) == [.install, .user, .time, .schedule] && items.allSatisfy { $0.state == .waiting })
        precondition(Later.items(from: [.init(text: "  ", kind: .time)]) == nil
                     && Later.items(from: [.init(text: "Same.", kind: .time), .init(text: "same.", kind: .user)])?.count == 1,
                     "empty and repeated items are dropped")

        // The tab is told; the checker's criteria (this build's and an older one's) are only doneWhen.
        let prompt = try full.brief.composed(origin: .home(request: "ship it"))
        let later = laterNeed(prompt.range(of: Later.sectionPrefix)), done = laterNeed(prompt.range(of: "\n\nDone when: "))
        precondition(later.lowerBound < done.lowerBound, "the section comes before Done when:\n\(prompt)")
        precondition(prompt.contains("- The new build is live and shows the card. (waits on an install)")
                     && prompt.contains("- The owner approved the TestFlight build. (waits on you)"), prompt)
        precondition(CantripHomeDoneWhen.criteria(in: prompt) == "The relay tests pass.",
                     "\(String(describing: CantripHomeDoneWhen.criteria(in: prompt)))")
        // A Specialist Agent's brief has no later proofs (they aren't tracked for agents).
        try laterExpect(try !full.brief.composed(origin: .home(request: nil), isSpecialistAgent: true).contains(Later.sectionPrefix))

        // When the check runs: a relative time counts from the finish, never sooner than 5 minutes.
        let finished = Date(timeIntervalSince1970: 1_800_000_000), now = finished.addingTimeInterval(30)
        precondition(Later.checkDate(items[0], finishedAt: finished, now: now) == finished.addingTimeInterval(2 * 3_600))
        precondition(Later.checkDate(items[1], finishedAt: finished, now: now) == finished.addingTimeInterval(24 * 3_600),
                     "a day after it finished by default")
        precondition(Later.checkDate(.init(text: "x", kind: .time, checkAfter: "+1m"), finishedAt: finished, now: now)
                     == now.addingTimeInterval(Later.minimumDelay))
        precondition(Later.checkDate(.init(text: "x", kind: .time, checkAfter: "+90d"), finishedAt: finished, now: now)
                     == now.addingTimeInterval(Later.maximumDelay))

        // What one later check decides: met only when confirmed, failed only on an observed failure.
        typealias Verdict = CantripHomeDoneWhen.Verdict
        precondition(Later.decision(for: .success(.init(met: true, evidence: ["v2 is live and the card shows it."]))).state == .met)
        precondition(Later.decision(for: .success(.init(met: false, missing: "No install yet.", confidence: 0.9, issue: .missingEvidence)))
                     == .init(state: .waiting, note: "Missing evidence: No install yet."), "missing proof keeps waiting")
        precondition(Later.decision(for: .success(.init(met: false, missing: "The run failed.", confidence: 0.9, issue: .failedCheck,
                                                        evidence: ["exit 1: 3 tests failed"]))).state == .failed)
        precondition(Later.decision(for: .success(.init(met: false, missing: "Waits for review.", waitingFor: .user))).state == .waiting
                     && Later.decision(for: .failure(MessageRoutingError.unavailable("down"))).state == .waiting)
    }

    /// (1) and (2): doneWhen proved, provedLater unproved -> done now met plus waiting, nothing sent
    /// back; each item gets exactly one scheduled check, which grades only that item.
    @MainActor
    static func testProvedLaterEndsDoneNowMetAndWaiting() async throws {
        let fixture = try DoneWhenFixture()
        defer { fixture.close() }
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: fixture.scratch.appendingPathComponent("upcoming.json"))
        fixture.manager.upcoming = upcoming
        fixture.verdicts = [.init(met: true, evidence: ["RelayTests: 12 passed"])]
        let handoff = try fixture.handOff("Ship the relay", doneWhen: "The relay tests pass.", later: [
            .init(text: "The installed build shows the relay card.", kind: .install, checkAfter: "+2h"),
            .init(text: "The owner approved the TestFlight build.", kind: .user),
        ])
        precondition(handoff.provedLater?.count == 2
                     && fixture.tab.messages.contains { $0.role == .user && $0.text.contains(CantripHomeProvedLater.sectionPrefix) },
                     "the tab's prompt names them: \(fixture.tab.messages.map(\.text))")
        try await fixture.finishTab("RelayTests: 12 passed. Built and staged v2; the install is pending.\n\nOutcome: tests pass, v2 staged.")
        fixture.delegations.refresh()
        try await waitForJournalTest { fixture.current(handoff)?.doneWhenState == .met }
        try await waitForJournalTest { fixture.current(handoff)?.provedLater?.allSatisfy { $0.stepID != nil } == true }
        let done = laterNeed(fixture.current(handoff))

        // The turn-end check saw only doneWhen; the later proofs were named as not part of it.
        precondition(fixture.asked.count == 1 && fixture.asked[0].doneWhen == "The relay tests pass."
                     && fixture.asked[0].provedLater == ["The installed build shows the relay card.", "The owner approved the TestFlight build."],
                     "\(fixture.asked)")
        precondition(done.status == .completed && done.doneWhenState == .met && done.doneWhenWaiting == nil
                     && done.doneWhenSendBacks == nil && done.doneWhenHistory?.map(\.state) == ["met"], "\(done)")
        precondition(done.provedLater?.map(\.state) == [.waiting, .waiting], "\(String(describing: done.provedLater))")
        precondition(!fixture.tab.messages.contains { $0.text.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) } && fixture.tab.queued.isEmpty,
                     "nothing was sent back to the tab")
        precondition(CantripHomeProvedLater.label(done.doneWhenState, waiting: done.doneWhenWaiting, later: done.provedLater) == "waitingInstall"
                     && CantripHomeProvedLater.standing(done.doneWhenState, waiting: done.doneWhenWaiting, later: done.provedLater) == .waiting)
        let card = try fixture.card(handoff)
        precondition(card.state == .completed && card.doneWhenState == .met
                     && card.detail.contains("Done now ✓ · waiting on an install, you.")
                     && card.detail.contains("- The installed build shows the relay card. (Cantrip checks ")
                     && !card.detail.contains("not met"), card.detail)
        let check = laterNeed(card.snapshot["doneWhen"] as? [String: Any])
        precondition(check["state"] as? String == "waitingInstall" && check["doneNow"] as? String == "met"
                     && check["summary"] as? String == "Done now ✓ · waiting on an install, you"
                     && (check["later"] as? [[String: Any]])?.count == 2, "\(check)")
        print("  card: \(card.detail.replacingOccurrences(of: "\n", with: " / "))")

        // Exactly one scheduled check per item, at its time, however often Home refreshes.
        fixture.delegations.refresh()
        fixture.delegations.refresh()
        let steps = upcoming.records.steps.filter { $0.handoffCheck?.handoffID == handoff.id }
        let items = laterNeed(fixture.current(handoff)?.provedLater)
        precondition(steps.count == 2 && upcoming.records.steps.count == 2, "\(upcoming.records.steps)")
        for item in items {
            let own = steps.filter { $0.handoffCheck?.itemID == item.id }
            precondition(own.count == 1 && own[0].id == item.stepID && own[0].runAt == item.checkAt && own[0].status == .scheduled,
                         "one step for \(item.text): \(own)")
            precondition(own[0].tabID == fixture.homeChat.id && own[0].title.hasPrefix("Checks a later proof of “Ship the relay”"),
                         "it belongs to Home, never the tab: \(own[0])")
        }
        let finished = laterNeed(done.finishedAt)
        precondition(abs(laterNeed(items[0].checkAt).timeIntervalSince(finished) - 2 * 3_600) < 1
                     && abs(laterNeed(items[1].checkAt).timeIntervalSince(finished) - 24 * 3_600) < 1, "\(items)")
        let listed = upcoming.items().filter { $0.kind == .step }
        precondition(listed.count == 2 && listed.allSatisfy { $0.owner == "Cantrip Home" || $0.ownerTabID == fixture.homeChat.id.uuidString },
                     "both show in Upcoming: \(listed)")

        // Before it's due nothing is graded.
        upcoming.tick()
        precondition(fixture.asked.count == 1)

        // The install happens and the tab says so in a later turn; then the first item's check is due.
        fixture.tab.submitRemote("v2 is installed. Show the relay card.", mode: .queue)
        try await fixture.finishTab("v2 is live: the relay card shows “Relay connected”.\n\nOutcome: installed build shows the relay card.")
        fixture.verdicts = [.init(met: true, evidence: ["v2 is live: the relay card shows"])]
        upcoming.now = { laterNeed(items[0].checkAt).addingTimeInterval(1) }
        upcoming.tick()
        try await waitForJournalTest { fixture.current(handoff)?.provedLater?.first?.state == .met }
        let after = laterNeed(fixture.current(handoff))
        // That check graded only its own item, from the later reply.
        precondition(fixture.asked.count == 2 && fixture.asked[1].doneWhen == "The installed build shows the relay card."
                     && fixture.asked[1].provedLater == nil && fixture.asked[1].goal == "Ship the relay"
                     && fixture.asked[1].replies.last?.contains("v2 is live: the relay card shows") == true
                     && fixture.asked[1].replies.first?.contains("RelayTests: 12 passed") == true, "\(fixture.asked[1])")
        precondition(after.provedLater?.map(\.state) == [.met, .waiting] && after.provedLater?[0].checks == 1
                     && after.doneWhenState == .met && after.doneWhenRechecks == nil && after.doneWhenHistory?.count == 1,
                     "only that item changed: \(after)")
        precondition(upcoming.records.steps.first { $0.id == items[0].stepID }?.status == .delivered
                     && upcoming.records.steps.first { $0.id == items[1].stepID }?.status == .scheduled)
        precondition(!fixture.tab.messages.contains { $0.text.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) } && fixture.tab.queued.isEmpty
                     && !fixture.homeChat.messages.contains { $0.role == .user && $0.text.contains("later proof") },
                     "the check sent nothing to the tab or to Home")
        let waitingCard = try fixture.card(handoff)
        precondition(waitingCard.detail.contains("Done now ✓ · waiting on you.")
                     && !waitingCard.detail.contains("The installed build shows the relay card."), waitingCard.detail)
        // A second tick or refresh doesn't run it again.
        upcoming.tick()
        fixture.delegations.refresh()
        precondition(fixture.asked.count == 2)

        // The second item's check: the owner's approval shows up, and the handoff is met as a whole.
        fixture.tab.submitRemote("Approved; ship the TestFlight build.", mode: .queue)
        try await fixture.finishTab("The owner approved build 412 for TestFlight; it is processing.\n\nOutcome: approved build 412.")
        fixture.verdicts = [.init(met: true, evidence: ["The owner approved build 412 for TestFlight"])]
        upcoming.now = { laterNeed(items[1].checkAt).addingTimeInterval(1) }
        upcoming.tick()
        try await waitForJournalTest { fixture.current(handoff)?.provedLater?.allSatisfy { $0.state == .met } == true }
        let met = laterNeed(fixture.current(handoff))
        precondition(fixture.asked.count == 3 && fixture.asked[2].doneWhen == "The owner approved the TestFlight build.", "\(fixture.asked[2])")
        precondition(CantripHomeProvedLater.label(met.doneWhenState, waiting: nil, later: met.provedLater) == "met"
                     && CantripHomeProvedLater.standing(met.doneWhenState, waiting: nil, later: met.provedLater) == .met)
        try laterExpect(try fixture.card(handoff).detail.contains("Done now ✓ · later proofs met."), try fixture.card(handoff).detail)
        precondition(upcoming.records.steps.allSatisfy { $0.status == .delivered } && upcoming.records.steps.count == 2)
    }

    /// A later proof that isn't shown when its check is due keeps waiting (never failed, never sent
    /// back); a new reply grades it again; an observed failure is the only way it fails; a
    /// cancelled check stops promising one.
    @MainActor
    static func testProvedLaterNotProvenKeepsWaitingThenFollowsUp() async throws {
        let fixture = try DoneWhenFixture()
        defer { fixture.close() }
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: fixture.scratch.appendingPathComponent("upcoming.json"))
        fixture.manager.upcoming = upcoming
        fixture.verdicts = [.init(met: true, evidence: ["SamplerTests: 4 passed"])]
        let handoff = try fixture.handOff("Add the sampler", doneWhen: "The sampler tests pass.", later: [
            .init(text: "A day of sampling logs at least 20 samples.", kind: .time, checkAfter: "+24h"),
            .init(text: "The nightly run reports success.", kind: .schedule, checkAfter: "+30h"),
            .init(text: "The store listing is approved.", kind: .user, checkAfter: "+48h"),
        ])
        try await fixture.finishTab("SamplerTests: 4 passed.\n\nOutcome: sampler added, tests pass.")
        fixture.delegations.refresh()
        try await waitForJournalTest { fixture.current(handoff)?.provedLater?.allSatisfy { $0.stepID != nil } == true }
        let items = laterNeed(fixture.current(handoff)?.provedLater)
        precondition(fixture.current(handoff)?.doneWhenState == .met && upcoming.records.steps.count == 3)
        func item(_ index: Int) throws -> CantripHomeProvedLater.Item { laterNeed(fixture.current(handoff)?.provedLater?[index]) }

        // Due with nothing said since: no model call, still waiting, and the card says why.
        upcoming.now = { laterNeed(items[0].checkAt).addingTimeInterval(1) }
        upcoming.tick()
        precondition(fixture.asked.count == 1, "nothing to grade yet")
        try laterExpect(try item(0).state == .waiting && item(0).checks == nil && item(0).checkedAt != nil
                     && item(0).note == "No reply since the handoff finished shows this yet.", "\(try item(0))")
        try laterExpect(try fixture.card(handoff).detail.contains("- A day of sampling logs at least 20 samples. (not proven yet: No reply"),
                     try fixture.card(handoff).detail)

        // A later reply without the proof: graded once, still waiting with the checker's note.
        fixture.verdicts = [.init(met: false, missing: "Only 6 samples so far.", confidence: 0.9, issue: .missingEvidence)]
        fixture.tab.submitRemote("How many samples so far?", mode: .queue)
        try await fixture.finishTab("6 samples logged so far.\n\nOutcome: 6 samples.")
        fixture.delegations.refresh()
        try await waitForJournalTest { (try? item(0).checks) == 1 }
        try laterExpect(fixture.asked.count == 2 && fixture.asked[1].doneWhen == "A day of sampling logs at least 20 samples."
                     && item(0).state == .waiting && item(0).note == "Missing evidence: Only 6 samples so far.", "\(try item(0))")
        precondition(fixture.current(handoff)?.doneWhenState == .met && fixture.current(handoff)?.doneWhenSendBacks == nil
                     && !fixture.tab.messages.contains { $0.text.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) } && fixture.tab.queued.isEmpty,
                     "missing later proof is never sent back")
        // The same reply isn't graded twice.
        fixture.delegations.refresh()
        fixture.delegations.refresh()
        precondition(fixture.asked.count == 2)

        // A new reply with the proof: the follow-up flips it to met.
        fixture.verdicts = [.init(met: true, evidence: ["24 samples logged over the day"])]
        fixture.tab.submitRemote("And now?", mode: .queue)
        try await fixture.finishTab("24 samples logged over the day.\n\nOutcome: 24 samples in a day.")
        fixture.delegations.refresh()
        try await waitForJournalTest { (try? item(0).state) == .met }
        try laterExpect(fixture.asked.count == 3 && item(0).checks == 2 && item(1).state == .waiting)

        // The nightly run is seen failing: that item fails, with the checker's evidence-backed note.
        fixture.verdicts = [.init(met: false, missing: "The nightly run exited 1.", confidence: 0.9, issue: .failedCheck,
                                  evidence: ["nightly: exit 1"])]
        fixture.tab.submitRemote("How did the nightly run go?", mode: .queue)
        try await fixture.finishTab("nightly: exit 1, 2 samples rejected.\n\nOutcome: the nightly run failed.")
        upcoming.now = { laterNeed(items[1].checkAt).addingTimeInterval(1) }
        upcoming.tick()
        try await waitForJournalTest { (try? item(1).state) == .failed }
        let failed = laterNeed(fixture.current(handoff))
        precondition(fixture.asked.count == 4 && fixture.asked[3].doneWhen == "The nightly run reports success.")
        precondition(CantripHomeProvedLater.label(failed.doneWhenState, waiting: nil, later: failed.provedLater) == "laterFailed"
                     && CantripHomeProvedLater.standing(failed.doneWhenState, waiting: nil, later: failed.provedLater) == .failed)
        try laterExpect(try fixture.card(handoff).detail.contains("Done now ✓ · a later proof failed · waiting on you.")
                     && fixture.card(handoff).detail.contains("- The nightly run reports success. (failed: Failed check: The nightly run exited 1.)"),
                     try fixture.card(handoff).detail)
        precondition(!fixture.tab.messages.contains { $0.text.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) } && fixture.tab.queued.isEmpty,
                     "a failed later proof isn't sent back either")

        // Cancelling the third item's step in Upcoming: it keeps waiting, with no check promised.
        let stepID = laterNeed(items[2].stepID)
        _ = try upcoming.cancel("step:\(stepID.uuidString)")
        try laterExpect(try item(2).state == .waiting && item(2).checkAt == nil && item(2).note == "Its scheduled check was cancelled.",
                     "\(try item(2))")
        upcoming.now = { laterNeed(items[2].checkAt).addingTimeInterval(1) }
        upcoming.tick()
        fixture.delegations.refresh()
        precondition(fixture.asked.count == 4, "a cancelled check never runs")
    }

    /// (3) Stored formats: an old handoff-log.json still loads, and what this build writes (the
    /// log, Home's chat handoffs and cards, upcoming.json) decodes on the previous build's types.
    @MainActor
    static func testProvedLaterStoredFormatsStayCompatible() throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-proved-later-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        var item = CantripHomeProvedLater.Item(text: "The installed build shows the card.", kind: .install, checkAfter: "+2h")
        item.checkAt = created.addingTimeInterval(7_200)
        item.stepID = UUID()
        item.note = "No install yet."
        item.checks = 1
        var handoff = CantripHomeDelegation(tabID: UUID(), tabTitle: "Cantrip", summary: "Ship the relay", prompt: "Goal: Ship it",
                                            createdAt: created)
        handoff.status = .completed
        handoff.finishedAt = created.addingTimeInterval(600)
        handoff.doneWhenState = .met
        handoff.doneWhenHistory = [.init(at: created.addingTimeInterval(600), state: "met", note: nil, recheck: false)]
        handoff.provedLater = [item]

        // Old log -> this build: the previous build's file (no provedLater) loads unchanged.
        let old = LegacyHandoffRecord(
            id: UUID(), summary: "Compare the rounds", status: .completed, needsInput: false, doneWhen: .notMet,
            doneWhenWaiting: .schedule, doneWhenNote: "The 10 PM round hasn't run yet.", doneWhenRechecks: 1,
            doneWhenHistory: [.init(at: created, state: "waitingSchedule", note: "The 10 PM round hasn't run yet.", recheck: false)],
            createdAt: created, finishedAt: created.addingTimeInterval(60), source: .homeChat, targetID: UUID(), targetTitle: "Bass Compass")
        let oldURL = scratch.appendingPathComponent("old-handoff-log.json")
        try PrivateFile.write([old], to: oldURL)
        let loaded = laterNeed(HandoffLog(url: oldURL).records[old.id])
        precondition(loaded.summary == old.summary && loaded.doneWhen == .notMet && loaded.doneWhenWaiting == .schedule
                     && loaded.doneWhenNote == old.doneWhenNote && loaded.doneWhenHistory == old.doneWhenHistory
                     && loaded.provedLater == nil && loaded.targetTitle == "Bass Compass", "\(loaded)")
        precondition(CantripHomeProvedLater.label(loaded.doneWhen, waiting: loaded.doneWhenWaiting, later: nil) == "waitingSchedule")

        // New log -> previous build: every record decodes; the stored state is a value it knows.
        let newURL = scratch.appendingPathComponent("handoff-log.json")
        let log = HandoffLog(url: newURL)
        log.record([HandoffRecord(handoff, source: .homeChat, child: nil)], hidden: { _ in false }, now: created.addingTimeInterval(900))
        let raw = try Data(contentsOf: newURL)
        precondition(String(decoding: raw, as: UTF8.self).contains("\"provedLater\""), "the new log carries the items")
        let onPrevious = try JSONDecoder().decode([LegacyHandoffRecord].self, from: raw)
        precondition(onPrevious.count == 1 && onPrevious[0].id == handoff.id && onPrevious[0].doneWhen == .met
                     && onPrevious[0].doneWhenWaiting == nil && onPrevious[0].status == .completed, "\(onPrevious)")
        precondition(HandoffLog(url: newURL).records[handoff.id]?.provedLater?.first?.note == "No install yet.", "and reloads here")

        // Home's chat: the handoff and its card, as this build saves them, decode on the previous types.
        let card = laterNeed(CantripHomeHandoffResult(handoff, now: created.addingTimeInterval(900)))
        let savedHandoff = try JSONEncoder().encode(handoff), savedCard = try JSONEncoder().encode(card)
        let oldHandoff = try JSONDecoder().decode(LegacyHomeDelegation.self, from: savedHandoff)
        let oldCard = try JSONDecoder().decode(LegacyHandoffResult.self, from: savedCard)
        precondition(oldHandoff.id == handoff.id && oldHandoff.doneWhenState == .met && oldHandoff.status == .completed
                     && oldCard.delegationID == handoff.id && oldCard.doneWhenState == .met && oldCard.state == .completed,
                     "\(oldHandoff) \(oldCard)")
        // And what the previous build saved (no provedLater) decodes here.
        let fromOld = try JSONDecoder().decode(CantripHomeDelegation.self, from: JSONEncoder().encode(oldHandoff))
        precondition(fromOld.provedLater == nil && fromOld.doneWhenState == .met && fromOld.id == handoff.id)

        // upcoming.json: a check step decodes as an ordinary step for Home on the previous build.
        var step = ScheduledStep(title: "Checks a later proof", message: "Check it by hand.", tabID: ChatSession.cantripHomeID,
                                 runAt: created.addingTimeInterval(7_200))
        step.handoffCheck = .init(handoffID: handoff.id, itemID: item.id)
        let store = UpcomingStore(url: scratch.appendingPathComponent("upcoming.json"))
        try store.save(UpcomingRecords(steps: [step]), now: created)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let oldSteps = try decoder.decode(LegacyUpcomingRecords.self, from: Data(contentsOf: store.url)).steps
        precondition(oldSteps.count == 1 && oldSteps[0].id == step.id && oldSteps[0].tabID == ChatSession.cantripHomeID
                     && oldSteps[0].status == "scheduled" && oldSteps[0].message == "Check it by hand.", "\(oldSteps)")
        precondition(store.load().steps.first?.handoffCheck == step.handoffCheck)

        // An item a newer build wrote differently never costs the whole handoff.
        let future = #"[{"id":"not-a-uuid","text":"A proof.","kind":"moonPhase","state":"deferred","checks":"two","extra":{"a":1}}]"#
        let lenient = try JSONDecoder().decode([CantripHomeProvedLater.Item].self, from: Data(future.utf8))
        precondition(lenient.count == 1 && lenient[0].text == "A proof." && lenient[0].kind == .time && lenient[0].state == .waiting
                     && lenient[0].checks == nil, "\(lenient)")
    }

    /// `cantrip handoffs` shows a handoff's finish line both ways: what the tab proved in its turn
    /// (`doneNow`) and what it still waits for, with each later proof.
    @MainActor
    static func testProvedLaterInTheHandoffReport() throws {
        let fixture = try LaterReportFixture()
        defer { fixture.close() }
        let json = fixture.report(notes: false)
        let waiting = fixture.entry(json, "Waits on its install")
        precondition(waiting["doneWhen"] as? String == "waitingInstall" && waiting["doneNow"] as? String == "met"
                     && waiting["doneWhenSummary"] as? String == "Done now ✓ · waiting on an install"
                     && (waiting["provedLater"] as? [[String: Any]])?.first?["state"] as? String == "waiting", "\(waiting)")
        precondition(fixture.entry(json, "Waits on a day of use")["doneWhen"] as? String == "waitingTime"
                     && fixture.entry(json, "Later proof failed")["doneWhen"] as? String == "laterFailed"
                     && fixture.entry(json, "All proofs in")["doneWhen"] as? String == "met"
                     && fixture.entry(json, "Old-style wait on the user")["doneWhen"] as? String == "waitingUser"
                     && fixture.entry(json, "Missed")["doneWhen"] as? String == "notMet"
                     && fixture.entry(json, "No finish line")["doneWhen"] is NSNull)
        // Without notes the checker's words stay out, for the later proofs too.
        precondition(fixture.entry(json, "Later proof failed")["doneWhenNote"] is NSNull
                     && (fixture.entry(json, "Later proof failed")["provedLater"] as? [[String: Any]])?.first?["note"] is NSNull)
        let text = HandoffReport.text(try fixture.wire(json))
        precondition(text.contains("completed, Done now ✓ · waiting on an install · “Waits on its install”")
                     && text.contains("completed, Done when notMet · “Missed”")
                     && text.contains("    later: Proof that waits on a scheduled run. (schedule, failed, checks ")
                     && !text.contains("Failed check: the nightly run exited 1."), text)
    }

    /// (4) The handoff and telemetry stats count met, failed, waiting and unchecked apart, and
    /// first-try acceptance is out of the graded handoffs only.
    @MainActor
    static func testHandoffStatsCountWaitingApart() throws {
        let fixture = try LaterReportFixture()
        defer { fixture.close() }
        typealias Later = CantripHomeProvedLater
        let json = fixture.report(notes: false)
        let stats = laterNeed(json["doneWhenStats"] as? [String: Any])
        precondition(stats["met"] as? Int == 3 && stats["failed"] as? Int == 2 && stats["waiting"] as? Int == 4
                     && stats["unchecked"] as? Int == 1, "\(stats)")
        precondition(stats["waitingBy"] as? [String: Int] == ["install": 1, "schedule": 1, "user": 1, "time": 1], "\(stats)")
        // First try: of the 7 handoffs whose done-now check gave a verdict (6 met, 1 missed), 5 passed
        // without a send-back. The 2 old-style waits and the undecided one are neither.
        precondition(stats["firstTry"] as? [String: Int] == ["passed": 5, "graded": 7], "\(stats)")
        let text = HandoffReport.text(try fixture.wire(json))
        let expected = "Done when, finished handoffs: 3 met · 2 failed · 4 waiting (install 1, schedule 1, user 1, time 1)"
            + " · 1 unchecked · first try 5 of 7 graded."
        precondition(text.contains(expected), text)
        print("  cantrip handoffs (sample): \(expected)")

        // Telemetry: the same split, from each handoff's final record.
        let now = fixture.now
        let telemetry = HarnessTelemetryStore(fileURL: fixture.scratch.appendingPathComponent("telemetry.jsonl"),
                                              keyURL: fixture.scratch.appendingPathComponent("telemetry.key"))
        for handoff in fixture.handoffs {
            let checked = handoff.doneWhenState != nil
            let firstPass = handoff.doneWhenHistory?.first.map { $0.state == "met" } ?? false
            telemetry.recordHandoff(
                tabID: fixture.tab.id, handoffID: handoff.id, turnsToDone: 1, wallClockMS: 1_000, doneWhenChecked: checked,
                doneWhenFirstPass: checked ? firstPass : nil, doneWhenAttempts: checked ? 1 : 0, acceptance: .partiallyVerified,
                deferred: handoff.doneWhenWaiting != nil,
                standing: Later.standing(handoff.doneWhenState, waiting: handoff.doneWhenWaiting, later: handoff.provedLater),
                waitingFor: Later.waitingKind(handoff.doneWhenState, waiting: handoff.doneWhenWaiting, later: handoff.provedLater),
                timestamp: now)
        }
        // A row from before the split: checked, not first-pass, no standing.
        telemetry.recordHandoff(tabID: fixture.tab.id, handoffID: UUID(), turnsToDone: 2, wallClockMS: 1_000, doneWhenChecked: true,
                                doneWhenFirstPass: false, doneWhenAttempts: 2, timestamp: now)
        let summary = telemetry.summary(now: now.addingTimeInterval(1))
        precondition(summary.doneWhenStandingCounts == ["met": 3, "failed": 2, "waiting": 4, "unchecked": 1, "legacy": 1],
                     "\(String(describing: summary.doneWhenStandingCounts))")
        precondition(summary.doneWhenWaitingCounts == ["install": 1, "schedule": 1, "user": 1, "time": 1])
        // Graded: the 7 with a done-now verdict, plus the older row; waiting and undecided ones are out.
        precondition(summary.doneWhenCheckedCount == 8 && summary.doneWhenFirstPassCount == 5, "\(summary.doneWhenCheckedCount) \(summary.doneWhenFirstPassCount)")
        let line = laterNeed(summary.doneWhenLine)
        precondition(line == "Done-When handoffs: 3 met · 2 failed · 4 waiting (install 1, schedule 1, user 1, time 1) · 1 unchecked"
                     + " · 1 recorded before the split · 1st-pass 5/8 graded", line)
        print("  cantrip telemetry (sample): \(line)")
    }

    /// (4) `cantrip handoffs --json` carries the checker's notes unless `--no-notes`; the text list
    /// takes them with `--notes`.
    @MainActor
    static func testHandoffNotesAreInTheJSON() throws {
        try laterExpect(try CantripCLI.parseHandoffs(["--json"]).notes && !CantripCLI.parseHandoffs(["--json", "--no-notes"]).notes
                     && !CantripCLI.parseHandoffs([]).notes && CantripCLI.parseHandoffs(["--notes"]).notes
                     && CantripCLI.parseHandoffs(["--no-notes", "--json", "--days", "2"]).days == 2)
        precondition(DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip handoffs --json --no-notes --days 2")
                     && !DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip handoffs fork --no-notes"),
                     "voice may read the report without notes, and still can't fork")
        let fixture = try LaterReportFixture()
        defer { fixture.close() }
        // What `--json` prints (notes on), and what `--json --no-notes` prints.
        let json = fixture.report(notes: try CantripCLI.parseHandoffs(["--json"]).notes)
        let bare = fixture.report(notes: try CantripCLI.parseHandoffs(["--json", "--no-notes"]).notes)
        precondition(fixture.entry(json, "Missed")["doneWhenNote"] as? String == "Missing evidence: the tests never ran."
                     && fixture.entry(bare, "Missed")["doneWhenNote"] is NSNull)
        let failed = (fixture.entry(json, "Later proof failed")["provedLater"] as? [[String: Any]])?.first
        precondition(failed?["note"] as? String == "Failed check: the nightly run exited 1.", "\(String(describing: failed))")
        // The same report through the JSON the CLI receives, as text.
        let text = HandoffReport.text(try fixture.wire(json))
        let bareText = HandoffReport.text(try fixture.wire(bare))
        precondition(text.contains("    note: Missing evidence: the tests never ran.")
                     && text.contains("    later: Proof that waits on a scheduled run. (schedule, failed, ")
                     && text.contains("Failed check: the nightly run exited 1.")
                     && !bareText.contains("    note: "), text)
        print("  cantrip handoffs --notes (sample):")
        for line in text.split(separator: "\n") where line.contains("Done") || line.hasPrefix("    ") { print("    \(line)") }
    }

    /// Eleven finished handoffs, one of each kind the report tells apart.
    @MainActor
    final class LaterReportFixture {
        typealias Later = CantripHomeProvedLater
        let scratch: URL
        let manager = SessionManager()
        let tab = ChatSession(copilotBackend: CantripHomeBackendFixture())
        let now = Date()
        let handoffs: [CantripHomeDelegation]
        private let store: ChildTabStore
        private let log: HandoffLog

        init() throws {
            scratch = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-proved-later-stats-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try tab.updateTab(name: "Cantrip")
            manager.sessions = [tab]
            let now = now, tabID = tab.id
            func handoff(_ summary: String, _ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting? = nil,
                         note: String? = nil, later: [Later.Item]? = nil, sentBack: Bool = false) -> CantripHomeDelegation {
                var handoff = CantripHomeDelegation(tabID: tabID, tabTitle: "Cantrip", summary: summary, prompt: "Goal: \(summary)",
                                                    createdAt: now.addingTimeInterval(-3_600))
                handoff.status = .completed
                handoff.finishedAt = now.addingTimeInterval(-1_800)
                handoff.doneWhenState = state
                handoff.doneWhenWaiting = waiting
                handoff.doneWhenNote = note
                handoff.provedLater = later
                if let state {
                    let label = CantripHomeDoneWhen.label(state, waiting: waiting) ?? ""
                    handoff.doneWhenHistory = (sentBack ? [.init(at: now, state: "missingEvidence", note: note, recheck: false)] : [])
                        + [.init(at: now, state: label, note: note, recheck: false)]
                }
                return handoff
            }
            func later(_ kind: Later.Kind, _ state: Later.State, note: String? = nil) -> Later.Item {
                var item = Later.Item(text: "Proof that waits on \(kind.phrase).", kind: kind, state: state)
                item.checkAt = now.addingTimeInterval(3_600)
                item.note = note
                return item
            }
            handoffs = [
                handoff("Met at once", .met),
                handoff("Met after a send-back", .met, sentBack: true),
                handoff("Missed", .notMet, note: "Missing evidence: the tests never ran."),
                handoff("Waits on its install", .met, later: [later(.install, .waiting)]),
                handoff("Waits on a day of use", .met, later: [later(.time, .waiting), later(.install, .met)]),
                handoff("Old-style wait on the user", .notMet, waiting: .user, note: "Needs the owner's approval."),
                handoff("Old-style wait on a round", .notMet, waiting: .schedule, note: "The 10 PM round hasn't run yet."),
                handoff("Undecided", .unchecked, note: "The check didn't run."),
                handoff("Later proof failed", .met, later: [later(.schedule, .failed, note: "Failed check: the nightly run exited 1.")]),
                handoff("All proofs in", .met, later: [later(.install, .met)]),
                handoff("No finish line", nil),
            ]
            var reply = ChatMessage(role: .assistant, text: "Handing these off.")
            reply.delegations = handoffs
            manager.homeSession.messages = [ChatMessage(role: .user, text: "do these"), reply]
            store = ChildTabStore(url: scratch.appendingPathComponent("child-tabs.json"))
            log = HandoffLog(url: scratch.appendingPathComponent("handoff-log.json"))
        }

        func report(notes: Bool) -> [String: Any] {
            HandoffReport.snapshot(manager: manager, now: now, runs: [], childStore: store, log: log, notes: notes)
        }

        func entry(_ report: [String: Any], _ summary: String) -> [String: Any] {
            guard let found = (report["handoffs"] as? [[String: Any]])?.first(where: { $0["summary"] as? String == summary }) else {
                preconditionFailure("no handoff “\(summary)” in the report")
            }
            return found
        }

        /// A report as the CLI receives it: through JSON.
        func wire(_ report: [String: Any]) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: try JSONSerialization.data(withJSONObject: report)) as? [String: Any] ?? [:]
        }

        func close() {
            tab.cancel()
            try? FileManager.default.removeItem(at: scratch)
        }
    }

    private static func laterNeed<T>(_ value: T?, line: UInt = #line) -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }

    /// `precondition` for a condition that can throw.
    private static func laterExpect(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () throws -> String = "",
                                    line: UInt = #line) throws {
        let holds = try condition()
        let detail = holds ? "" : (try? message()) ?? ""
        precondition(holds, "line \(line): \(detail)")
    }
}

extension SessionTabTests.DoneWhenFixture {
    /// A handoff with its own finish line and proofs that can only exist later.
    @MainActor
    func handOff(_ summary: String, doneWhen: String, later: [CantripHomeProvedLater.Proposal]) throws -> CantripHomeDelegation {
        let prompt = try CantripHomeHandoffBrief(goal: summary, context: [], constraints: [], doneWhen: doneWhen, provedLater: later)
            .composed(origin: .home(request: nil))
        let handoff = try delegations.dispatch(.init(tabID: tab.id, summary: summary, prompt: prompt, provedLater: later))
        var reply = ChatMessage(role: .assistant, text: "Handing this to Cantrip.")
        reply.delegations = [handoff]
        homeChat.messages.append(ChatMessage(role: .user, text: summary))
        homeChat.messages.append(reply)
        return handoff
    }
}

// MARK: - The previous build's stored types (origin/main 7f56efbd), frozen

/// `HandoffRecord` as the build before `provedLater` declared it: what an older build or a rollback
/// decodes handoff-log.json with. Fields and types are that build's; never update them.
struct LegacyHandoffRecord: Codable, Equatable {
    let id: UUID
    var summary: String
    var status: CantripHomeDelegation.Status
    var needsInput: Bool
    var doneWhen: CantripHomeDoneWhen.State?
    var doneWhenWaiting: CantripHomeDoneWhen.Waiting?
    var doneWhenNote: String?
    var doneWhenRechecks: Int?
    var doneWhenHistory: [CantripHomeDoneWhen.HistoryEntry]?
    var runHistory: [CantripHomeHandoffRunEvent]?
    let createdAt: Date
    var finishedAt: Date?
    var source: HandoffRecord.Source
    var targetID: UUID
    var targetTitle: String
    var childID: UUID?
    var childTitle: String?
    var childState: ChildTab.State?
    var childStatus: String?
    var startedChild: Bool?
}

/// `CantripHomeDelegation` (a handoff in Home's chat) as that build declared it.
struct LegacyHomeDelegation: Codable, Equatable {
    var id = UUID()
    var tabID: UUID
    var tabTitle: String
    var summary: String
    var prompt: String
    let createdAt: Date
    var status: CantripHomeDelegation.Status = .queued
    var anchorMessageID: UUID?
    var queueItemID: UUID? = nil
    var mergedFromIDs: [UUID]? = nil
    var mergedIntoID: UUID? = nil
    var tabMessageID: UUID?
    var parentTabID: UUID?
    var parentTabTitle: String?
    var childState: ChildTab.State?
    var childStatus: String?
    var latestStatus: String?
    var needsInput: Bool?
    var question: String?
    var result: String?
    var outcome: String?
    var fullOutput: String? = nil
    var error: String?
    var finishedAt: Date?
    var doneWhenState: CantripHomeDoneWhen.State?
    var doneWhenNote: String?
    var doneWhenSendBacks: Int?
    var doneWhenWaiting: CantripHomeDoneWhen.Waiting?
    var doneWhenRechecks: Int?
    var doneWhenCheckedThrough: UUID?
    var doneWhenHistory: [CantripHomeDoneWhen.HistoryEntry]?
    var runHistory: [CantripHomeHandoffRunEvent]?
    var childTabRequest: String?
    var isAgent: Bool? = nil
    var agentIcon: String? = nil
    var agentAccent: String? = nil
    var consultedAgents: [String]? = nil
    var originSessionID: UUID? = nil
    var reportBackPostedAt: Date? = nil
    var batchIndex: Int? = nil
    var batchTotal: Int? = nil
    var dependsOnHandoffID: UUID? = nil
    var onComplete: [CantripHandoffOnCompleteHook]? = nil
    var onCompleteFiredAt: Date? = nil
    var chainDepth: Int? = nil
}

/// `CantripHomeHandoffResult` (a handoff's card in Home's chat) as that build declared it.
struct LegacyHandoffResult: Codable, Equatable {
    let delegationID: UUID
    var tabID: UUID
    var tabTitle: String
    var parentTabTitle: String?
    var childStatus: String?
    var summary: String
    var state: CantripHomeHandoffResult.State
    var detail: String
    var fullOutput: String? = nil
    let startedAt: Date
    var finishedAt: Date?
    var updatedAt: Date
    var doneWhenState: CantripHomeDoneWhen.State?
    var doneWhenNote: String?
    var doneWhenWaiting: CantripHomeDoneWhen.Waiting?
    var history: [CantripHomeHandoffRunEvent]?
    var kind: String?
    var isAgent: Bool? = nil
    var agentIcon: String? = nil
    var agentAccent: String? = nil
    var consultedAgents: [String]? = nil
}

/// upcoming.json as that build read it (`ScheduledStep` without `handoffCheck`).
struct LegacyUpcomingRecords: Decodable {
    struct Step: Decodable {
        var id: UUID
        var title: String
        var message: String
        var tabID: UUID
        var runAt: Date
        var whenHomeIsQuiet: Bool
        var deadline: Date?
        var createdAt: Date
        var status: String
        var finishedAt: Date?
        var waitID: UUID?
    }
    var steps: [Step]
}
