import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Familiar's suggestion cards on the real HomeSuggestions: Approve may carry an edited prompt
/// (only for `ask`/`createSpace`, 1–2,000 characters) and the approved suggestion carries it;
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
        return try XCTUnwrap(try HomeSuggestions.shared.apply(proposal, now: now, calendar: calendar).suggestion)
    }

    func testRecordedApprovalDecisions() throws {
        let store = HomeSuggestions.shared
        let long = String(repeating: "a", count: 2_001)
        let edits: [String?] = [nil, "Do it my way", "  trimmed  ", "", "   ", long]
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
                                                             "prompt": accepted.action.prompt ?? NSNull()]])
                } catch let error as CantripHomeError {
                    let still = store.activeSuggestions(now: now).contains { $0.id == item.id }
                    rows.append(["event": event, "result": ["outcome": "refused", "status": error.status, "stillActive": still]])
                }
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

        XCTAssertEqual(rows.count, 27)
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
