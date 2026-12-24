import Foundation
import XCTest
@testable import Cantrip

/// Why a turn ended (`TurnEnd`): how each backend's codes read, what the app does with a reason and
/// what reaches the transcript and the clients. The real adapters are replayed in `BackendContractXCTests`.
final class TurnEndXCTests: XCTestCase {
    private typealias Classifier = BackendFailoverClassifier

    // MARK: - The type and the wire

    func testAReasonFromANewerCantripReadsAsUnknownAndKeepsItsMessage() throws {
        let end = try JSONDecoder().decode(TurnEnd.self, from: Data(#"{"reason":"solarFlare","code":"x/1","message":"The sun did it"}"#.utf8))
        XCTAssertEqual(end, TurnEnd(reason: .unknown, code: "x/1", message: "The sun did it"))
    }

    func testEveryReasonButFinishedAndUnknownHasItsOwnLabel() {
        let labels = TurnEnd.Reason.allCases.compactMap(\.label)
        XCTAssertEqual(labels.count, TurnEnd.Reason.allCases.count - 2)
        XCTAssertEqual(Set(labels).count, labels.count)
        XCTAssertNil(TurnEnd.Reason.finished.label)
        XCTAssertNil(TurnEnd.Reason.unknown.label)
    }

    @MainActor
    func testTheReasonIsSavedAndSentNextToTheUnchangedMessage() throws {
        var message = ChatMessage(role: .error, text: "You've hit your limit")
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any])
        XCTAssertNil(plain["turnEnd"], "nothing is written without a reason")
        XCTAssertNil(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message)).turnEnd, "an older transcript still reads")
        XCTAssertNil(RemoteHistory.message(message)["turnEnd"])

        message.turnEnd = TurnEnd(reason: .usageLimit, code: "rate_limit", message: "You've hit your limit")
        XCTAssertEqual(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message)).turnEnd, message.turnEnd)
        let sent = RemoteHistory.message(message)
        XCTAssertEqual(sent["text"] as? String, "You've hit your limit")
        XCTAssertEqual(sent["turnEnd"] as? [String: String],
                       ["reason": "usageLimit", "label": "Usage limit reached", "code": "rate_limit"])

        message.turnEnd = TurnEnd(reason: .unknown, message: "quokka-7")
        XCTAssertEqual(RemoteHistory.message(message)["turnEnd"] as? [String: String], ["reason": "unknown"], "no label is made up")
    }

    // MARK: - What each backend's codes mean

    func testClaudeCodes() {
        func reason(_ result: [String: Any], error: String? = nil, stop: String? = nil, limited: Bool = false) -> TurnEnd.Reason {
            ClaudeCodeBackend.turnEnd(result, error: error, stopReason: stop, usageLimited: limited, message: "It stopped.").reason
        }
        XCTAssertEqual(reason([:]), .finished)
        XCTAssertEqual(reason(["is_error": true]), .unknown)
        XCTAssertEqual(reason(["is_error": true], limited: true), .usageLimit)
        XCTAssertEqual(reason(["terminal_reason": "aborted_streaming"]), .cancelled)
        XCTAssertEqual(reason(["terminal_reason": "hook_stopped"]), .denied)
        XCTAssertEqual(reason(["terminal_reason": "max_turns"]), .turnLimit)
        XCTAssertEqual(reason(["is_error": true, "terminal_reason": "prompt_too_long"]), .contextFull)
        XCTAssertEqual(reason([:], stop: "refusal"), .refusal)
        XCTAssertEqual(reason([:], stop: "max_tokens"), .outputLimit)
        XCTAssertEqual(reason(["is_error": true], error: "authentication_failed"), .unauthorized)
        XCTAssertEqual(reason(["is_error": true], error: "model_not_found"), .modelUnavailable)
        XCTAssertEqual(reason(["is_error": true, "api_error_status": 503]), .serverError)
        XCTAssertEqual(reason(["is_error": true, "api_error_status": 504]), .timedOut)
    }

    func testCodexCodes() {
        func end(_ info: Any?) -> TurnEnd { CodexBackend.turnEnd(info.map { ["codexErrorInfo": $0] } ?? [:], message: "It stopped.") }
        for (code, reason) in [("usageLimitExceeded", TurnEnd.Reason.usageLimit), ("contextWindowExceeded", .contextFull),
                               ("modelNotFound", .modelUnavailable), ("serverOverloaded", .serverError), ("cyberPolicy", .refusal),
                               ("tooManyDenials", .denied), ("unauthorized", .unauthorized), ("sessionBudgetExceeded", .turnLimit)] {
            XCTAssertEqual(end(code), TurnEnd(reason: reason, code: code, message: "It stopped."))
        }
        XCTAssertEqual(end(["responseStreamDisconnected": [String: Any]()]).reason, .network)
        XCTAssertEqual(end(["httpConnectionFailed": ["httpStatusCode": 502]]),
                       TurnEnd(reason: .serverError, code: "httpConnectionFailed/502", message: "It stopped."))
        XCTAssertEqual(end("aNewCode"), TurnEnd(reason: .unknown, code: "aNewCode", message: "It stopped."))
        XCTAssertEqual(end(nil).reason, .unknown)
    }

    func testCopilotAntigravityAndLocalCodes() {
        func copilot(_ type: String?, _ status: Int? = nil) -> TurnEnd.Reason {
            CopilotBackend.turnEnd(errorType: type, statusCode: status, code: nil, message: "It stopped.").reason
        }
        XCTAssertEqual([copilot("quota"), copilot("authentication"), copilot("context_limit"), copilot("query", 500), copilot("query"), copilot(nil)],
                       [.usageLimit, .unauthorized, .contextFull, .serverError, .unknown, .unknown])

        func agy(_ status: String, _ finished: String? = nil) -> TurnEnd.Reason {
            AntigravityBackend.turnEnd(status: status, finishedReason: finished, message: "It stopped.").reason
        }
        XCTAssertEqual([agy("SUCCESS"), agy("ERROR"), agy("CANCELED"), agy("ERROR", "print_timeout")],
                       [.finished, .unknown, .cancelled, .timedOut])

        func local(_ status: Int, _ body: String = "{}") -> TurnEnd.Reason {
            OpenAICompatibleBackend.turnEnd(httpStatus: status, body: Data(body.utf8), message: "It stopped.").reason
        }
        XCTAssertEqual([local(429), local(401), local(408), local(400), local(404, #"{"error":{"code":"model_not_found"}}"#)],
                       [.serverError, .unauthorized, .timedOut, .unknown, .modelUnavailable])
    }

    func testAMessageAloneGivesAReasonOnlyWhenItSaysOne() {
        XCTAssertEqual(TurnEnd.stated(nil, message: "Frobnicator gave up (E42)."), TurnEnd(reason: .unknown, message: "Frobnicator gave up (E42)."))
        XCTAssertEqual(TurnEnd.stated(nil, message: "HTTP 503 Service Unavailable").reason, .unknown, "words that hint at an outage state none")
        XCTAssertEqual(TurnEnd.stated(nil, message: "You've hit your usage limit").reason, .usageLimit)
        XCTAssertEqual(TurnEnd.crashed(code: "exit/1", "frobnicator: E42"), TurnEnd(reason: .crashed, code: "exit/1", message: "frobnicator: E42"))
        XCTAssertEqual(TurnEnd.crashed("You've hit your usage limit").reason, .usageLimit, "its last words say why")
    }

    // MARK: - What the app does with it

    func testFailoverFollowsTheReasonNotTheWording() {
        func kind(_ reason: TurnEnd.Reason, _ message: String = "It stopped.", online: Bool = true) -> BackendFailureKind {
            Classifier.classify(TurnEnd(reason: reason, message: message), isOnline: online)
        }
        XCTAssertEqual(kind(.usageLimit), .usageLimit(nil))
        XCTAssertEqual(kind(.modelUnavailable), .modelUnavailable(reason: "It stopped."))
        for reason in [TurnEnd.Reason.timedOut, .crashed, .unauthorized, .serverError, .network] {
            XCTAssertEqual(kind(reason), .providerOutage(reason: "It stopped."), "\(reason)")
            XCTAssertNil(Classifier.outageCooldown(for: TurnEnd(reason: reason, message: "It stopped.")), "a stated outage gets the full cooldown")
        }
        XCTAssertEqual(kind(.contextFull, "HTTP 500"), .nonFailover, "another backend's turn would not fit either")
        XCTAssertEqual(kind(.network, online: false), .nonFailover, "waits for the network instead")
        XCTAssertEqual(kind(.crashed, "Run history could not be saved"), .nonFailover)
        for reason in [TurnEnd.Reason.refusal, .denied, .cancelled, .unknown] {
            XCTAssertEqual(kind(reason), .nonFailover, "\(reason)")
        }
        XCTAssertEqual(kind(.unknown, "HTTP 503 Service Unavailable"), Classifier.classify(errorText: "HTTP 503 Service Unavailable"),
                       "without a reason the wording still decides")
    }

    // MARK: - A real tab

    private final class ScriptedBackend: Backend {
        var events: [BackendEvent] = []
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) { events.forEach(onEvent) }
        func cancel() {}
        func reset() {}
    }

    @MainActor
    private func turn(_ events: [BackendEvent], stop: Bool = false) async throws -> ChatSession {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackEntries, settings.memoryEnabled, settings.attachScreen)
        settings.backend = .copilot
        settings.limitFallbackEntries = []
        (settings.memoryEnabled, settings.attachScreen) = (false, false)
        BackendLimitTracker.shared.clear()
        defer {
            settings.backend = saved.0
            settings.limitFallbackEntries = saved.1
            (settings.memoryEnabled, settings.attachScreen) = (saved.2, saved.3)
            BackendLimitTracker.shared.clear()
        }
        let backend = ScriptedBackend()
        backend.events = events
        let tab = ChatSession(copilotBackend: backend)
        tab.workdir = FileManager.default.temporaryDirectory.path
        tab.send("Check the numbers")
        let deadline = Date().addingTimeInterval(20)
        func settled() -> Bool {
            stop ? tab.messages.contains { $0.role == .assistant && !$0.text.isEmpty }
                : !tab.isStreaming && tab.messages.contains { $0.role != .user }
        }
        while !settled(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(settled(), "the turn never ended")
        if stop { tab.cancel() }
        return tab
    }

    @MainActor
    func testATabKeepsTheReasonOnItsErrorOrReply() async throws {
        let usage = BackendEvent.usage(BackendUsage(backend: "copilot", costUSD: 0, inputTokens: 10, outputTokens: 5))
        let limit = TurnEnd(reason: .usageLimit, code: "quota", message: "Nothing left in the jar")
        let limited = try await turn([.turnEnd(limit), .failure(limit.message)])
        let error = try XCTUnwrap(limited.messages.last { $0.role == .error })
        XCTAssertEqual(error.turnEnd, limit)
        XCTAssertTrue(error.text.contains("Nothing left in the jar"), "the backend's words stay")
        limited.cancel()

        let refusal = TurnEnd(reason: .refusal, code: "content_filter")
        let refused = try await turn([.textDelta("I can't help with that."), usage, .turnEnd(refusal), .done])
        XCTAssertEqual(refused.messages.last { $0.role == .assistant }?.turnEnd, refusal)

        let finished = try await turn([.textDelta("All good."), usage, .turnEnd(.finished), .done])
        XCTAssertNil(finished.messages.last { $0.role == .assistant }?.turnEnd, "a normal finish says nothing")

        let stopped = try await turn([.textDelta("Checking the")], stop: true)
        XCTAssertEqual(stopped.messages.last { $0.role == .assistant }?.turnEnd?.reason, .cancelled)
    }
}
