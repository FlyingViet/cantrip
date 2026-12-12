import Foundation

@MainActor
func testAutomatedNotices() throws {
    let waitSample = """
    (Automated: your wait “Waits for nightly build to finish” ended: process 77469 exited with status 0 after 23 min.)

    Its last output (/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log):
    ```
    1390.83 real   4544.44 user   1168.60 sys
         17215143936 maximum resident set size
                   0 average shared memory size
    ```

    Do the step it was waiting for now, or say why not.
    """

    let parsedWait = try require(AutomatedNotice.parse(waitSample), "wait wake-up should parse")
    precondition(parsedWait.kind == .wait)
    precondition(parsedWait.title == "Waits for nightly build to finish")
    precondition(parsedWait.summary == "Automated follow-up ran after wait: Waits for nightly build to finish")
    precondition(parsedWait.statusChip == "exit 0")
    precondition(parsedWait.durationChip == "23 min")
    precondition(parsedWait.tone == .success)
    precondition(parsedWait.logPath == "/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log")
    precondition(parsedWait.rawText == waitSample, "raw prompt text must remain untouched")

    let failedWait = """
    (Automated: your wait "Build iOS archive" ended: process 9912 exited with status 2 after 45 s.)

    (This notice replaces 2 earlier ones from waits with the same title that ended while you worked: first; second.)
    """
    let parsedFailed = try require(AutomatedNotice.parse(failedWait), "non-zero exit wait should parse")
    precondition(parsedFailed.title == "Build iOS archive")
    precondition(parsedFailed.statusChip == "Failed · exit 2")
    precondition(parsedFailed.durationChip == "45 s")
    precondition(parsedFailed.earlierChip == "+2 earlier")
    precondition(parsedFailed.tone == .warning)

    let timedOutWait = "(Automated: your wait “CI deploy (prod)” ended: it was still waiting at its deadline (14:30), so Cantrip stopped it.)\n\nDo the step it was waiting for now, or say why not."
    let parsedTimeout = try require(AutomatedNotice.parse(timedOutWait), "deadline wait with nested parens should parse")
    precondition(parsedTimeout.title == "CI deploy (prod)")
    precondition(parsedTimeout.statusChip == "Timed out")
    precondition(parsedTimeout.tone == .warning)

    let killedWait = "(Automated: your wait “Benchmark” ended: process 14125 ended without an exit status (it was stopped or killed) after about 8 min.)"
    let parsedKilled = try require(AutomatedNotice.parse(killedWait), "killed wait should parse")
    precondition(parsedKilled.statusChip == "Stopped")
    precondition(parsedKilled.durationChip == "8 min")
    precondition(parsedKilled.tone == .warning)

    let scheduledStep = "(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\nRead the results.\n\n(Delivered late: Cantrip wasn't running at 19:00.)"
    let parsedStep = try require(AutomatedNotice.parse(scheduledStep), "scheduled step should parse")
    precondition(parsedStep.kind == .scheduledStep)
    precondition(parsedStep.title == "Check run 32")
    precondition(parsedStep.summary == "Automated scheduled step: Check run 32")
    precondition(parsedStep.statusChip == "Late · 19:00")
    precondition(parsedStep.tone == .warning)

    let genericAuto = "(Automated: Cantrip v2 is live.) Run the proofs."
    let parsedGeneric = try require(AutomatedNotice.parse(genericAuto), "generic automated wake-up should parse")
    precondition(parsedGeneric.kind == .automated)
    precondition(parsedGeneric.title == "Cantrip v2 is live")
    precondition(parsedGeneric.summary == "Automated follow-up: Cantrip v2 is live")
    precondition(parsedGeneric.tone == .neutral)

    // Ordinary user turns and mid-sentence mentions must never be hijacked.
    precondition(AutomatedNotice.parse("Can we make (Automated: your wait “x” ended: process 1 exited with status 0) smaller?") == nil)
    precondition(AutomatedNotice.parse("(Automated: unclosed header without paren") == nil)
    precondition(AutomatedNotice.parse("Fix the shader compile issue") == nil)

    // RemoteHistory emits additive automatedNotice while keeping raw text 100% intact (retroactive & persisted).
    let legacyUser = ChatMessage(role: .user, text: waitSample)
    let wire = RemoteHistory.message(legacyUser)
    precondition((wire["text"] as? String) == waitSample, "wire text must remain untouched for legacy transcripts")
    let wireNotice = try require(wire["automatedNotice"] as? [String: Any], "wire message should emit additive automatedNotice")
    precondition((wireNotice["kind"] as? String) == "wait")
    precondition((wireNotice["exitCode"] as? Int) == 0)
    precondition((wireNotice["duration"] as? String) == "23 min")

    // ChatMessage Codable round-trip preserves additive automatedNotice and decodes older transcripts without it.
    var tagged = ChatMessage(role: .user, text: waitSample)
    tagged.automatedNotice = AutomatedNotice.metadata(from: waitSample)
    let encoded = try JSONEncoder().encode(tagged)
    let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
    precondition(decoded.automatedNotice == tagged.automatedNotice)
    precondition(decoded.text == waitSample)

    // Previews & titles stay concise while `cantrip tab read` keeps the full raw prompt intact.
    let threadExcerpt = ThreadTags.excerpt(of: waitSample)
    precondition(!threadExcerpt.contains("(Automated:"), "thread excerpt should not leak raw boilerplate")
    precondition(threadExcerpt.contains("Automated follow-up after wait:"))
    let tabTitle = AutomatedNotice.tabTitle(for: waitSample)
    precondition(tabTitle.hasPrefix("Wait: ") && !tabTitle.contains("(Automated:"))

    let tabReadOutput = TabInsight.transcript([legacyUser, ChatMessage(role: .assistant, text: "Checked benchmark.")], turns: 1, full: true)
    precondition(tabReadOutput.contains(waitSample), "`cantrip tab read` must keep the raw automated message intact")

    print("Automated notice tests passed")
}

private func require<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw NSError(domain: "AutomatedNoticeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    return value
}
