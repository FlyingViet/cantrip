import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Familiar's suggestion cards on the real HomeSuggestions: Approve may carry an edited prompt
/// (only for `ask`/`createSpace`, 1–6,000 characters) and the approved suggestion carries it;
/// Dismiss keeps the topic out of the list and out of new proposals; the Scout may suggest
/// anything when no focus goals are set and never does the work before approval.
@MainActor
final class FamiliarApprovalXCTests: XCTestCase {
    private var directory: URL!
    private var calendar = Calendar(identifier: .gregorian)

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("approvals-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = HomeSuggestions.shared
        store.reset(loading: true)
        store.tasks = { [] }
        store.spaces = { [] }
    }

    override func tearDown() async throws {
        HomeSuggestions.shared.reset()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    private func propose(_ key: String, kind: String, prompt: String?) throws -> HomeSuggestion {
        let action: HomeSuggestionAction
        switch kind {
        case "openURL": action = .init(kind: kind, label: "Open", url: "https://example.com/\(key)")
        default: action = .init(kind: kind, label: "Go", prompt: prompt)
        }
        let proposal = HomeSuggestionProposal(topicKey: key, category: "idea", title: "Card \(key)", summary: "About \(key).",
                                              whyNow: nil, urgency: "normal", expiresInHours: 48, private: false, action: action)
        // Applied first: XCTUnwrap reports a thrown refusal as a failure.
        let applied = try HomeSuggestions.shared.apply(proposal, now: now, calendar: calendar)
        return try XCTUnwrap(applied.suggestion)
    }

    func testRecordedApprovalDecisions() throws {
        let store = HomeSuggestions.shared
        let long = String(repeating: "a", count: 6_001)
        let full = String(repeating: "b", count: 6_000)
        let edits: [String?] = [nil, "Do it my way", "  trimmed  ", "", "   ", long, full]
        var rows: [[String: Any]] = []
        var count = 0
        for kind in ["ask", "createSpace", "openURL"] {
            for edit in edits {
                count += 1
                let item = try propose("rec-\(count)", kind: kind, prompt: kind == "openURL" ? nil : "Original \(count)")
                let event: [String: Any] = ["kind": kind, "original": item.action.prompt ?? NSNull(),
                                            "edit": edit.map { $0.count > 100 ? "<\($0.count) chars>" : $0 } ?? NSNull(),
                                            "editLength": edit?.count ?? -1]
                do {
                    let accepted = try store.accept(item.id, editedPrompt: edit, now: now)
                    rows.append(["event": event, "result": ["outcome": "accepted", "status": accepted.status.rawValue,
                                                             "prompt": accepted.action.prompt.map { $0.count > 100 ? "<\($0.count) chars>" : $0 } ?? NSNull()]])
                } catch let error as CantripHomeError {
                    let still = store.activeSuggestions(now: now).contains { $0.id == item.id }
                    rows.append(["event": event, "result": ["outcome": "refused", "status": error.status, "stillActive": still]])
                }
            }
        }
        // A suggested request is saved and approved whole, or refused: never cut.
        for length in [1_200, 1_201, 2_500, 6_000, 6_001] {
            let ending = " Done when: it is written down."
            let request = String(repeating: "x", count: length - ending.count) + ending
            let event: [String: Any] = ["kind": "request", "length": length]
            do {
                let item = try propose("request-\(length)", kind: "ask", prompt: request)
                let accepted = try store.accept(item.id, now: now)
                rows.append(["event": event, "result": ["outcome": "accepted", "length": accepted.action.prompt?.count ?? 0,
                                                         "keepsEnding": accepted.action.prompt?.hasSuffix(ending) == true]])
            } catch let error as CantripHomeError {
                let saved = store.activeSuggestions(now: now).contains { $0.topicKey == "request-\(length)" }
                rows.append(["event": event, "result": ["outcome": "refused", "status": error.status, "saved": saved]])
            }
        }
        // Approving a card that was already approved or dismissed is refused.
        for previous in ["accepted", "dismissed"] {
            let item = try propose("again-\(previous)", kind: "ask", prompt: "Original again")
            if previous == "accepted" { _ = try store.accept(item.id, now: now) } else { _ = try store.dismiss(item.id, now: now) }
            do {
                let again = try store.accept(item.id, now: now)
                rows.append(["event": ["kind": "again", "previous": previous],
                             "result": ["outcome": "accepted", "status": again.status.rawValue]])
            } catch let error as CantripHomeError {
                rows.append(["event": ["kind": "again", "previous": previous],
                             "result": ["outcome": "refused", "status": error.status]])
            }
        }
        // Privacy: money and message cards are private whatever the flag says; a missing flag is private.
        for (category, flag) in [("finance", false), ("message", false), ("idea", false), ("idea", true), ("travel", nil)] as [(String, Bool?)] {
            let proposal = HomeSuggestionProposal(topicKey: "private-\(category)-\(String(describing: flag))", category: category,
                                                  title: "Card", summary: "About it.", whyNow: nil, urgency: "normal",
                                                  expiresInHours: 48, private: flag, action: .init(kind: "ask", label: "Go", prompt: "Go"))
            let item = try XCTUnwrap(try store.apply(proposal, now: now, calendar: calendar).suggestion)
            rows.append(["event": ["kind": "privacy", "category": category, "flag": flag.map { $0 as Any } ?? NSNull()],
                         "result": ["private": item.private]])
        }
        // Dismiss: gone from the list, and a new proposal on the same topic is suppressed for a week.
        let dismissed = try propose("dismiss-me", kind: "ask", prompt: "Original dismiss")
        _ = try store.dismiss(dismissed.id, now: now)
        let listed = store.activeSuggestions(now: now).contains { $0.topicKey == "dismiss-me" }
        let again = try store.apply(HomeSuggestionProposal(topicKey: "dismiss-me", category: "idea", title: "Again",
                                                             summary: "Same topic.", whyNow: nil, urgency: "normal",
                                                             expiresInHours: 48, private: false,
                                                             action: .init(kind: "ask", label: "Go", prompt: "Again")),
                                    now: now.addingTimeInterval(3600), calendar: calendar)
        let later = try store.apply(HomeSuggestionProposal(topicKey: "dismiss-me", category: "idea", title: "Later",
                                                             summary: "Same topic.", whyNow: nil, urgency: "normal",
                                                             expiresInHours: 48, private: false,
                                                             action: .init(kind: "ask", label: "Go", prompt: "Later")),
                                    now: now.addingTimeInterval(8 * 86_400), calendar: calendar)
        rows.append(["event": ["kind": "dismiss"], "result": ["listed": listed, "suppressedWithinWeek": again.suppressed,
                                                              "suppressedAfterWeek": later.suppressed]])
        // Scout scope with no focus goals, and the list's capability flag.
        let prompt = store.scoutPrompt(now: now)
        rows.append(["event": ["kind": "scout"], "result": [
            "openScope": prompt.contains(HomeSuggestions.openScoutScope),
            "anyArea": prompt.contains("no topic is off limits"),
            "onlyAfterApproval": prompt.contains("only when the user approves"),
            "supportsEditedApproval": store.listPayload(now: now)["supportsEditedApproval"] as? Bool ?? false,
        ]])

        XCTAssertEqual(rows.count, 35)
        let url: URL = {
            let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
            return env.isEmpty ? directory : URL(fileURLWithPath: env)
        }()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
        try data.write(to: url.appendingPathComponent("familiar_approvals.json"), options: .atomic)
    }

    func testEditedPromptIsWhatTheApprovedSuggestionCarries() throws {
        let item = try propose("edit", kind: "ask", prompt: "Draft a reply to the landlord")
        let accepted = try HomeSuggestions.shared.accept(item.id, editedPrompt: "Draft a short, polite reply", now: now)
        XCTAssertEqual(accepted.status, .accepted)
        XCTAssertEqual(accepted.action.prompt, "Draft a short, polite reply")
        XCTAssertFalse(HomeSuggestions.shared.activeSuggestions(now: now).contains { $0.id == item.id })
    }

    func testALongRequestIsRefusedWithItsLengthSoItCanBeShortened() throws {
        let request = String(repeating: "word ", count: 1_400) + "Done when: it is sent."
        XCTAssertThrowsError(try propose("too-long", kind: "ask", prompt: request)) { error in
            let problem = error as? CantripHomeError
            XCTAssertEqual(problem?.status, 422)
            XCTAssertTrue(problem?.message.contains("\(request.count) characters") == true)
            XCTAssertTrue(CantripHomeProtocol.isCorrectable(error), "The model is asked once to shorten it")
        }
        // What it is asked to shorten is the whole request, ending included.
        let correction = CantripHomeProtocol.correctionPrompt([.init(kind: .suggestion, payload: request, message: "too long", notice: "")])
        XCTAssertTrue(correction.contains("Done when: it is sent."))
        XCTAssertTrue(CantripHomeProtocol.sentBlock(String(repeating: "a", count: 10_001)).contains("only the first 10000 characters"))
    }

    /// Approve on the phone, over HTTP: a long request reaches Familiar's chat whole, ending
    /// included, both as suggested and as edited (the old cut was 1,200 characters, the old body 4 KB).
    func testALongRequestReachesFamiliarsChatWholeOverHTTP() async throws {
        let savedHome = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHome }
        let manager = SessionManager()
        // Busy, so the approved request queues instead of starting a CLI.
        manager.familiarSession.isStreaming = true
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let token = UUID().uuidString, port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(10)
        while !server.isHTTPListenerReady {
            guard Date() < deadline else { return XCTFail("the server didn't start") }
            try await Task.sleep(for: .milliseconds(20))
        }
        for edited in [false, true] {
            let ending = "Never install or restart it. Done when: the \(edited ? "edited" : "suggested") plan is written down."
            let long = String(repeating: "Look at the ☔️ plan again. ", count: 200) + ending
            XCTAssertGreaterThan(long.count, 5_000)
            let card = try propose("whole-\(edited)", kind: "ask", prompt: edited ? "Short" : long)
            _ = try HomeSuggestions.shared.snooze(card.id, until: Date().addingTimeInterval(3_600), now: now)
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/home/suggestions/\(card.id.uuidString)/accept")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: edited ? ["prompt": long] : [:])
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertTrue(manager.familiarSession.queued.contains { $0.text == long },
                          "\(edited ? "Edited" : "Suggested") request arrived cut")
        }
    }

    func testTheScoutIsToldTheLimits() {
        for text in [HomeSuggestions.shared.scoutPrompt(now: now), HomeSuggestions.protocolGuidance] {
            XCTAssertTrue(text.contains("6000 characters"))
            XCTAssertTrue(text.contains("Done when"))
        }
    }

    func testCardTextEndsOnAWholeWord() throws {
        let sentence = "The order window closes Friday at noon and the price goes up after that"
        XCTAssertEqual(HomeSuggestionValidation.displayText(sentence, limit: 30), "The order window closes…")
        XCTAssertEqual(HomeSuggestionValidation.displayText("Closes Friday, then more", limit: 15), "Closes Friday…")
        XCTAssertEqual(HomeSuggestionValidation.displayText("  Closes Friday  ", limit: 13), "Closes Friday")
        XCTAssertEqual(HomeSuggestionValidation.displayText(String(repeating: "a", count: 12), limit: 5), "aaaa…")
        XCTAssertNil(HomeSuggestionValidation.displayText("  ", limit: 5))
        for limit in 2...sentence.count {
            XCTAssertLessThanOrEqual(HomeSuggestionValidation.displayText(sentence, limit: limit)?.count ?? 0, limit)
        }
    }

    func testALinkThatIsTooLongIsRefusedNotCut() throws {
        let url = "https://example.com/" + String(repeating: "a", count: 500)
        let proposal = HomeSuggestionProposal(topicKey: "long-link", category: "idea", title: "Link", summary: "A link.",
                                              whyNow: nil, urgency: "normal", expiresInHours: 48, private: false,
                                              action: .init(kind: "openURL", label: "Open", url: url))
        XCTAssertThrowsError(try HomeSuggestions.shared.apply(proposal, now: now, calendar: calendar))
    }

    func testAnApprovedOrDismissedCardCannotBeApprovedAgain() throws {
        let approved = try propose("twice", kind: "ask", prompt: "Look it up")
        _ = try HomeSuggestions.shared.accept(approved.id, now: now)
        XCTAssertThrowsError(try HomeSuggestions.shared.accept(approved.id, editedPrompt: "Do more", now: now))
        let dismissed = try propose("gone", kind: "ask", prompt: "Look it up")
        _ = try HomeSuggestions.shared.dismiss(dismissed.id, now: now)
        XCTAssertThrowsError(try HomeSuggestions.shared.accept(dismissed.id, now: now))
    }

    func testEditsAreRefusedForLinksAndLeaveTheCardActive() throws {
        let item = try propose("link", kind: "openURL", prompt: nil)
        XCTAssertThrowsError(try HomeSuggestions.shared.accept(item.id, editedPrompt: "Something else", now: now))
        XCTAssertTrue(HomeSuggestions.shared.activeSuggestions(now: now).contains { $0.id == item.id })
    }
}
