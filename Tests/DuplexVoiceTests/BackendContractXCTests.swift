import Foundation
import XCTest
@testable import Cantrip

/// What Cantrip expects from any agent backend (`Specs/turn-events/backend-contract.v1.json`),
/// checked the same way against every backend: each replays its own recorded wire for the same
/// story through its real adapter, and the `BackendEvent`s that come out must match one shared
/// expectation. `capabilities.v1.json` declares what a backend can't do; that case still runs and
/// must show it. Nothing is skipped: a missing case, an undeclared backend or a declaration the
/// run contradicts fails. No model, token or network is used (`replay_agent.py`).
final class BackendContractXCTests: XCTestCase {
    private typealias Object = [String: Any]

    private struct Case {
        let id: String, item: String
        let steer: String?
        let image: Bool
        let expect: Object
        let whenUnsupported: Object?
    }

    /// What one replayed turn did, whichever backend ran it.
    private struct Outcome {
        var events: [BackendEvent] = []
        var steer: MidTurnDelivery?
        var received: [Object] = []
        var attached: String?

        var text: String { events.map { if case .textDelta(let text) = $0 { text } else { "" } }.joined() }
        var thinking: String { events.map { if case .thinkingDelta(let text) = $0 { text } else { "" } }.joined() }
        var tools: [ToolActivity] { events.compactMap { if case .activity(let activity) = $0 { activity } else { nil } } }
        var limits: [(index: Int, report: UsageLimitReport)] {
            events.enumerated().compactMap { if case .usageLimit(let report) = $1 { ($0, report) } else { nil } }
        }
        var turnEnds: [(index: Int, end: TurnEnd)] {
            events.enumerated().compactMap { if case .turnEnd(let end) = $1 { ($0, end) } else { nil } }
        }
        /// `done` or `failure`, with where it came in the stream.
        var terminals: [(index: Int, kind: String, message: String)] {
            events.enumerated().compactMap { index, event in
                switch event {
                case .done: (index, "done", "")
                case .failure(let message): (index, "failure", message)
                default: nil
                }
            }
        }
    }

    private static let specs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Specs/turn-events")
    private static let fixtures: [BackendKind: String] = [
        .copilot: "copilot", .claudeCode: "claude-code", .codex: "codex", .antigravity: "antigravity", .localModel: "local-model",
    ]
    private static let order: [BackendKind] = [.copilot, .claudeCode, .codex, .antigravity, .localModel]

    private var directory: URL!
    private var restore: [() -> Void] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-backend-contract-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        set(\.allowActions, true)
        set(\.localSystemPrompt, "")
        set(\.localAPIKey, "")
    }

    override func tearDown() {
        restore.reversed().forEach { $0() }
        restore = []
        try? FileManager.default.removeItem(at: directory)
    }

    private func set<Value>(_ path: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value) {
        let settings = AppSettings.shared
        let old = settings[keyPath: path]
        restore.append { settings[keyPath: path] = old }
        settings[keyPath: path] = value
    }

    private static func read(_ name: String) throws -> Object {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: specs.appendingPathComponent(name))) as? Object, name)
    }

    // MARK: - The suite

    /// One backend's results: a state per item, the cases that held, and what went wrong.
    private struct Row {
        var states: [String: String] = [:]
        var passed = 0
        var failures: [String] = []
        /// What each case came to, for the verification gate's own judge.
        var outcomes: Object = [:]

        mutating func add(_ other: Row) {
            states.merge(other.states) { $0 == "FAIL" ? $0 : $1 }
            passed += other.passed
            failures += other.failures
            outcomes.merge(other.outcomes) { $1 }
        }
    }

    private static func cases() throws -> [Case] {
        try XCTUnwrap(try read("backend-contract.v1.json")["cases"] as? [Object]).map { entry in
            Case(id: try XCTUnwrap(entry["id"] as? String), item: try XCTUnwrap(entry["item"] as? String),
                 steer: entry["steer"] as? String, image: entry["image"] as? Bool ?? false,
                 expect: try XCTUnwrap(entry["expect"] as? Object), whenUnsupported: entry["whenUnsupported"] as? Object)
        }
    }

    private static func declarations() throws -> (backends: [String: Object], notCovered: [String: String]) {
        let table = try XCTUnwrap(try read("capabilities.v1.json")["backendContract"] as? Object)
        return (try XCTUnwrap(table["backends"] as? [String: Object]), try XCTUnwrap(table["notCovered"] as? [String: String]))
    }

    private static func wires(_ kind: BackendKind) throws -> [String: Object] {
        try XCTUnwrap(try read("fixtures/backends/\(fixtures[kind] ?? "").json")["cases"] as? [String: Object])
    }

    /// The cases of a backend that run with "Act on my behalf" off. That setting is the whole app's,
    /// so they run after the backends' other cases, one at a time.
    private static func withoutActions(_ wires: [String: Object]) -> Set<String> {
        Set(wires.filter { $0.value["actions"] as? Bool == false }.keys)
    }

    /// Replays `cases` through one backend, against what `declared` says it can do.
    @MainActor
    private func check(_ kind: BackendKind, _ cases: [Case], declared: Object, wires: [String: Object],
                       change: @escaping (BackendEvent) -> BackendEvent? = { $0 }) async throws -> Row {
        var row = Row()
        let name = kind.rawValue
        for entry in cases {
            let supported = declared[entry.item] as? Bool == true
            var problems: [String]
            if !supported, (declared[entry.item] as? String ?? "").isEmpty {
                problems = ["`\(entry.item)` is not declared"]
            } else if let wire = wires[entry.id]?["wire"] as? [Any], !wire.isEmpty {
                let outcome = try await replay(kind, entry, wire: wire, change: change)
                row.outcomes[entry.id] = Self.recording(outcome)
                let delivery = declared["imageDelivery"] as? String
                problems = Self.problems(entry.expect, outcome, imageDelivery: delivery)
                if !supported {
                    if problems.isEmpty { problems = ["declared unsupported, but it works: update capabilities.v1.json"] }
                    else if let expected = entry.whenUnsupported { problems = Self.problems(expected, outcome, imageDelivery: delivery) }
                    else { problems = ["the contract doesn't let a backend leave `\(entry.item)` out"] }
                }
            } else {
                problems = ["no recorded case"]
            }
            if problems.isEmpty { row.passed += 1 }
            row.failures += problems.map { "\(name) \(entry.id): \($0)" }
            if row.states[entry.item] != "FAIL" { row.states[entry.item] = !problems.isEmpty ? "FAIL" : supported ? "pass" : "unsupported" }
        }
        return row
    }

    @MainActor
    func testEveryBackendKeepsTheContract() async throws {
        let cases = try Self.cases()
        let items = try XCTUnwrap(try Self.read("backend-contract.v1.json")["items"] as? [String: String])
        XCTAssertEqual(Set(cases.map(\.item)), Set(items.keys), "every item has a case")
        let (declared, notCovered) = try Self.declarations()
        XCTAssertEqual(Set(declared.keys).union(notCovered.keys), Set(BackendKind.allCases.map(\.rawValue)),
                       "every backend is either under the contract or named with the reason it isn't")
        XCTAssertTrue(Set(declared.keys).isDisjoint(with: notCovered.keys))
        XCTAssertEqual(Set(declared.keys), Set(Self.order.map(\.rawValue)), "every declared backend has a replay here")

        // The backends side by side; each one's cases in order.
        let tasks = try Self.order.map { kind in
            let wires = try Self.wires(kind)
            XCTAssertEqual(Set(wires.keys), Set(cases.map(\.id)), "\(kind.rawValue) has exactly the contract's cases")
            let later = Self.withoutActions(wires)
            return Task { @MainActor in
                try await self.check(kind, cases.filter { !later.contains($0.id) }, declared: declared[kind.rawValue] ?? [:], wires: wires)
            }
        }
        var rows: [Row] = []
        for task in tasks { rows.append(try await task.value) }
        set(\.allowActions, false)
        for (index, kind) in Self.order.enumerated() {
            let wires = try Self.wires(kind), later = Self.withoutActions(wires)
            rows[index].add(try await check(kind, cases.filter { later.contains($0.id) }, declared: declared[kind.rawValue] ?? [:], wires: wires))
        }
        set(\.allowActions, true)

        var order: [String] = []
        for item in cases.map(\.item) where !order.contains(item) { order.append(item) }
        let failures = rows.flatMap(\.failures)
        print("BACKEND CONTRACT TABLE")
        print("| Item | " + Self.order.map(\.rawValue).joined(separator: " | ") + " |")
        print("|---|" + Self.order.map { _ in "---|" }.joined())
        for item in order { print("| \(item) | " + rows.map { $0.states[item] ?? "FAIL" }.joined(separator: " | ") + " |") }
        failures.forEach { print("BACKEND CONTRACT FAIL \($0)") }
        print("BACKEND CONTRACT \(failures.isEmpty ? "PASS" : "FAILED") cases: "
            + zip(Self.order, rows).map { "\($0.rawValue) \($1.passed)/\(cases.count)" }.joined(separator: ", "))
        // The gate judges the same outcomes again (Verification/reference/backend_contract.py).
        let traces = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let outcomes = Dictionary(uniqueKeysWithValues: zip(Self.order.map(\.rawValue), rows.map(\.outcomes)))
        try JSONSerialization.data(withJSONObject: ["outcomes": outcomes], options: [.sortedKeys])
            .write(to: (traces.isEmpty ? directory : URL(fileURLWithPath: traces)).appendingPathComponent("backend_contract.json"), options: .atomic)
        XCTAssertTrue(failures.isEmpty, "\n" + failures.joined(separator: "\n"))
    }

    private static func recording(_ outcome: Outcome) -> Object {
        let terminals = outcome.terminals
        let steer: Any = switch outcome.steer {
        case .accepted?: "accepted"
        case .notSent?: "notSent"
        case .uncertain?: "uncertain"
        case nil: NSNull()
        }
        return [
            "text": outcome.text, "thinking": outcome.thinking, "steer": steer, "image": pictureForm(outcome) ?? NSNull(),
            "ends": terminals.map { ["kind": $0.kind, "message": $0.message] },
            "endsLast": terminals.last?.index == outcome.events.count - 1,
            "reasons": outcome.turnEnds.map { index, end in
                ["reason": end.reason.rawValue, "code": end.code ?? NSNull(), "message": end.message,
                 "beforeEnd": terminals.first?.index == index + 1] as Object
            },
            "tools": outcome.tools.map {
                ["id": "\($0.id)", "state": "\($0.state)", "command": $0.terminalCommand ?? NSNull(), "output": $0.output ?? NSNull()] as Object
            },
            "usage": outcome.events.compactMap { event -> Object? in
                guard case .usage(let usage) = event else { return nil }
                return ["input": usage.inputTokens, "cached": usage.cachedInputTokens, "output": usage.outputTokens,
                        "complete": usage.reportsInput && usage.reportsOutput && usage.reportsCached]
            },
            "limits": outcome.limits.map { limit in
                ["code": limit.report.code, "lifts": limit.report.resetsAt.map { $0 > Date() } == true,
                 "beforeEnd": terminals.first.map { limit.index < $0.index } == true] as Object
            },
        ]
    }

    /// Codex writes a reset later today without a date, and another day's with one.
    func testCodexResetTimesInWords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-01T16:00:00Z"))
        func reset(_ words: String) -> String? {
            CodexUsage.resetDate(in: words, now: now, calendar: calendar).map { ISO8601DateFormatter().string(from: $0) }
        }
        XCTAssertEqual(reset("You've hit your usage limit. Try again later or try again at 6:05 PM."), "2026-12-01T18:05:00Z")
        XCTAssertEqual(reset("or try again at 12:30 AM."), "2026-12-02T00:30:00Z")
        XCTAssertEqual(reset("or try again at Jan 2nd, 2027 12:10 PM."), "2027-01-02T12:10:00Z")
        XCTAssertNil(reset("You've hit your usage limit. Try again later."))
    }

    /// Running a backend in a test once rewrote the hook file of the Mac's own `agy` sessions.
    func testTheHookFileIsTheTestsOwn() throws {
        let home = try XCTUnwrap(CantripPaths.xctestHomeDirectory)
        XCTAssertTrue(AntigravityHook.configFile.path.hasPrefix(home.path + "/"), AntigravityHook.configFile.path)
    }

    /// Negative controls: each way a backend can drift is a failure, never a skip.
    @MainActor
    func testADriftedBackendFails() async throws {
        let cases = try Self.cases()
        let declared = try XCTUnwrap(try Self.declarations().backends["Codex"])
        let wires = try Self.wires(.codex)
        func failures(_ id: String, declared: Object, wires: [String: Object]) async throws -> [String] {
            try await check(.codex, cases.filter { $0.id == id }, declared: declared, wires: wires).failures
        }
        /// The case's wire with one word of Codex's protocol renamed, as a CLI update would.
        func renamed(_ id: String, _ old: String, _ new: String) throws -> [String: Object] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: wires[id] ?? [:], options: [.withoutEscapingSlashes]), as: UTF8.self)
            XCTAssertTrue(text.contains(old))
            let changed = try JSONSerialization.jsonObject(with: Data(text.replacingOccurrences(of: old, with: new).utf8)) as? Object
            return wires.merging([id: try XCTUnwrap(changed)]) { $1 }
        }

        let intact = try await failures("tool.fails", declared: declared, wires: wires)
        XCTAssertEqual(intact, [])
        let missing = try await failures("tool.fails", declared: declared, wires: wires.filter { $0.key != "tool.fails" })
        XCTAssertEqual(missing, ["Codex tool.fails: no recorded case"])
        let undeclared = try await failures("tool.fails", declared: declared.filter { $0.key != "tool" }, wires: wires)
        XCTAssertEqual(undeclared, ["Codex tool.fails: `tool` is not declared"])
        let works = try await failures("steering.midTurn", declared: declared.merging(["steering": "It can't."]) { $1 }, wires: wires)
        XCTAssertEqual(works, ["Codex steering.midTurn: declared unsupported, but it works: update capabilities.v1.json"])
        let excused = try await failures("tool.fails", declared: declared.merging(["tool": "It can't."]) { $1 },
                                         wires: renamed("tool.fails", "commandExecution", "shellExecution"))
        XCTAssertEqual(excused, ["Codex tool.fails: the contract doesn't let a backend leave `tool` out"])
        for (id, old, new) in [("text.streamed", "agentMessage", "agentText"), ("tool.fails", "aggregatedOutput", "output"),
                               ("usage.turn", "cachedInputTokens", "cacheReadTokens"), ("limits.reached", "codexErrorInfo", "errorInfo"),
                               ("thinking.streamed", "summaryTextDelta", "summaryDelta")] {
            let drifted = try await failures(id, declared: declared, wires: renamed(id, old, new))
            XCTAssertFalse(drifted.isEmpty, "\(id) with `\(old)` renamed still passes")
        }
    }

    /// Negative control for the reasons: a backend that turns a used-up plan into a plain failure,
    /// or calls every end the same, fails, whichever backend it is.
    @MainActor
    func testAUsageLimitMappedToAPlainFailureFails() async throws {
        let cases = try Self.cases().filter { $0.id == "reason.usageLimit" }
        let declared = try Self.declarations().backends
        for kind in Self.order {
            let table = declared[kind.rawValue] ?? [:]
            let failures = try await check(kind, cases, declared: table, wires: Self.wires(kind), change: { event in
                switch event {
                case .usageLimit: nil
                case .turnEnd(let end): .turnEnd(TurnEnd(reason: .unknown, message: end.message))
                default: event
                }
            }).failures
            failures.forEach { print("NEGATIVE CONTROL: BACKEND CONTRACT FAIL \($0)") }
            let wanted = table["limitReason"] as? Bool == true ? "usageLimit" : "serverError"
            XCTAssertEqual(failures.count, 1, "\(kind.rawValue): \(failures)")
            XCTAssertTrue(failures.first?.hasPrefix("\(kind.rawValue) reason.usageLimit: the reason is unknown") == true
                && failures.first?.hasSuffix("not \(wanted)") == true, "\(kind.rawValue): \(failures)")
        }
    }

    // MARK: - The shared expectations

    private static func problems(_ expect: Object, _ outcome: Outcome, imageDelivery: String?) -> [String] {
        var out: [String] = []
        let terminals = outcome.terminals
        if terminals.count != 1 { out.append("\(terminals.count) terminal events (\(terminals.map(\.kind))), not one") }
        if let terminal = terminals.first {
            if let wanted = expect["terminal"] as? String, terminal.kind != wanted {
                out.append("ended with \(terminal.kind) \(terminal.message.prefix(160)), not \(wanted)")
            }
            if terminal.index != outcome.events.count - 1 { out.append("events came after the terminal one") }
            if terminal.kind == "failure", terminal.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append("the failure says nothing")
            }
            if let wanted = expect["failureContains"] as? String, !terminal.message.contains(wanted) {
                out.append("the failure is \"\(terminal.message.prefix(160))\", without \"\(wanted)\"")
            }
        }
        out += reasonProblems(expect, outcome)
        if let text = expect["text"] as? String, outcome.text != text { out.append("text is \(outcome.text.debugDescription), not \(text.debugDescription)") }
        if let thinking = expect["thinking"] as? String, outcome.thinking != thinking {
            out.append("thinking is \(outcome.thinking.debugDescription), not \(thinking.debugDescription)")
        }
        if let tool = expect["tool"] as? Object { out += toolProblems(tool, outcome.tools) }
        if let usage = expect["usage"] as? [String: Int] {
            let reports = outcome.events.compactMap { if case .usage(let usage) = $0 { usage } else { nil } }
            let sums = ["input": reports.reduce(0) { $0 + $1.inputTokens }, "cached": reports.reduce(0) { $0 + $1.cachedInputTokens },
                        "output": reports.reduce(0) { $0 + $1.outputTokens }]
            if reports.isEmpty { out.append("no usage was reported") }
            else if sums != usage { out.append("usage adds up to \(sums.sorted { $0.key < $1.key }), not \(usage.sorted { $0.key < $1.key })") }
            else if !reports.allSatisfy({ $0.reportsInput && $0.reportsOutput && $0.reportsCached }) { out.append("usage has the numbers but marks some unreported") }
        }
        let limits = outcome.limits
        if expect["usageLimit"] as? Bool == true {
            if limits.count != 1 { out.append("\(limits.count) usage limit reports, not one") }
            if let limit = limits.first {
                if limit.report.code.isEmpty { out.append("the usage limit has no code") }
                if limit.report.resetsAt.map({ $0 > Date() }) != true { out.append("the usage limit doesn't say when it lifts, and the provider did") }
                if let terminal = terminals.first, limit.index > terminal.index { out.append("the usage limit came after the failure") }
            }
        } else if !limits.isEmpty, expect["reason"] as? String != "usageLimit" {
            out.append("reported a usage limit: \(limits[0].report.code)")
        }
        if let steered = expect["steered"] as? Bool {
            switch outcome.steer {
            case .accepted? where steered: break
            case .notSent? where !steered: break
            case let other: out.append("the message sent during the turn was \(other.map { "\($0)" } ?? "never tried"), expected \(steered ? "accepted" : "notSent")")
            }
        }
        if let readable = expect["imageReadable"] as? Bool {
            let found = pictureForm(outcome)
            if (found != nil) != readable { out.append(readable ? "the image didn't reach the agent" : "the image reached the agent as \(found ?? "?")") }
            else if readable, found != imageDelivery { out.append("the image went as \(found ?? "?"), declared \(imageDelivery ?? "nothing")") }
        }
        return out
    }

    /// One `turnEnd`, right before the terminal event, that says what the case expects. A turn that
    /// simply finished needs no `reason` in the contract; a failure is never called finished.
    private static func reasonProblems(_ expect: Object, _ outcome: Outcome) -> [String] {
        let ends = outcome.turnEnds
        guard ends.count == 1, let (index, end) = ends.first else { return ["\(ends.count) reasons for the end (turnEnd), not one"] }
        var out: [String] = []
        let terminal = outcome.terminals.first
        if terminal?.index != index + 1 { out.append("the reason isn't right before the terminal event") }
        let wanted = expect["reason"] as? [String] ?? (expect["reason"] as? String).map { [$0] }
            ?? (expect["terminal"] as? String == "done" ? ["finished"] : [])
        let reason = end.reason.rawValue
        if !wanted.isEmpty, !wanted.contains(reason) {
            out.append("the reason is \(reason) (\(end.message.prefix(80))), not \(wanted.joined(separator: " or "))")
        }
        if terminal?.kind == "failure" {
            if end.reason == .finished { out.append("the failure is called finished") }
            if end.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append("the reason dropped the backend's message") }
        }
        if let text = expect["reasonText"] as? String, !end.message.contains(text) {
            out.append("the reason's message is \"\(end.message.prefix(160))\", without \"\(text)\"")
        }
        return out
    }

    private static func toolProblems(_ expect: Object, _ tools: [ToolActivity]) -> [String] {
        guard let first = tools.first, let last = tools.last else { return ["no tool activity"] }
        var out: [String] = []
        if Set(tools.map(\.id)).count != 1 { out.append("one call has \(Set(tools.map(\.id)).count) IDs") }
        if first.state != .running { out.append("the call starts as \(first.state), not running") }
        if "\(last.state)" != expect["state"] as? String { out.append("the call ends as \(last.state), not \(expect["state"] ?? "?")") }
        if let command = expect["command"] as? String, first.terminalCommand != command {
            out.append("the command is \(first.terminalCommand.debugDescription), not \(command)")
        }
        if let output = expect["outputContains"] as? String, last.output?.contains(output) != true {
            out.append("the output is \(last.output.debugDescription), without \"\(output)\"")
        }
        return out
    }

    /// How the attached picture got to the agent: as an `image` input, or as the `path` of the file
    /// (or of a `copy` of it) that exists, in the text of the message. Nil when it didn't.
    private static func pictureForm(_ outcome: Outcome) -> String? {
        guard let attached = outcome.attached else { return nil }
        var strings: [String] = []
        var image = false
        func walk(_ value: Any) {
            if let object = value as? Object {
                if let path = object["path"] as? String, object["type"] as? String == "localImage", path == attached { image = true }
                object.values.forEach(walk)
            } else if let list = value as? [Any] {
                list.forEach(walk)
            } else if let text = value as? String {
                strings.append(text)
            }
        }
        outcome.received.forEach(walk)
        if image { return "image" }
        let name = (attached as NSString).lastPathComponent
        for text in strings {
            guard let start = text.range(of: "(Attached image: "), let end = text.range(of: name, range: start.upperBound..<text.endIndex) else { continue }
            let path = String(text[start.upperBound..<end.upperBound])
            guard FileManager.default.isReadableFile(atPath: path) else { continue }
            return path == attached ? "path" : "copy"
        }
        return nil
    }

    // MARK: - Replaying one case

    /// Collects a turn's events, which arrive on the adapter's own queue.
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [BackendEvent] = []
        private var steer: MidTurnDelivery?
        func add(_ event: BackendEvent) { lock.withLock { events.append(event) } }
        func add(_ delivery: MidTurnDelivery) { lock.withLock { steer = delivery } }
        var all: [BackendEvent] { lock.withLock { events } }
        var delivery: MidTurnDelivery? { lock.withLock { steer } }
        var ended: Bool { all.contains { if case .done = $0 { true } else if case .failure = $0 { true } else { false } } }
        var hasText: Bool { all.contains { if case .textDelta = $0 { true } else { false } } }
    }

    @MainActor
    private func replay(_ kind: BackendKind, _ entry: Case, wire: [Any],
                        change: @escaping (BackendEvent) -> BackendEvent?) async throws -> Outcome {
        let folder = directory.appendingPathComponent("\(Self.fixtures[kind] ?? "")-\(entry.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appendingPathComponent("received.jsonl")
        let (backend, stop) = try adapter(kind, wire: wire, folder: folder, log: log)
        defer { stop() }

        var outcome = Outcome()
        var prompt = "Run the check."
        if entry.image {
            // The prompt as the app writes it, not a wording made up here.
            let picture = folder.appendingPathComponent("picture.png")
            try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: picture)
            outcome.attached = picture.path
            let tab = ChatSession()
            tab.attachments = [picture.path]
            prompt = tab.consumeStagedContext(onto: prompt, backendKind: kind)
        }
        let recorder = Recorder()
        backend.send(BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: []), workdir: folder.path) { event in change(event).map { recorder.add($0) } }
        let deadline = Date().addingTimeInterval(60)
        var steered = false
        while !recorder.ended, Date() < deadline {
            if let steer = entry.steer, !steered, recorder.hasText {
                steered = true
                backend.injectMidTurn(steer) { recorder.add($0) }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        // Time for an event that wrongly follows the terminal one.
        try await Task.sleep(nanoseconds: 100_000_000)
        outcome.events = recorder.all
        outcome.steer = recorder.delivery
        outcome.received = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? Object
        }
        return outcome
    }

    /// The real adapter of `kind`, talking to the recorded wire instead of its CLI, SDK or server.
    @MainActor
    private func adapter(_ kind: BackendKind, wire: [Any], folder: URL, log: URL) throws -> (Backend, () -> Void) {
        let transcript = folder.appendingPathComponent("transcript.jsonl")
        let recorded = folder.appendingPathComponent("case.json")
        try JSONSerialization.data(withJSONObject: ["wire": wire, "transcript": transcript.path]).write(to: recorded)
        let agent = Self.specs.appendingPathComponent("replay_agent.py").path

        func executable(_ role: String) throws -> String {
            let script = folder.appendingPathComponent(role)
            try Data("#!/bin/sh\nexec /usr/bin/python3 '\(agent)' \(role) '\(recorded.path)' '\(log.path)' \"$@\"\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return script.path
        }

        switch kind {
        case .claudeCode:
            set(\.claudePath, try executable("claude"))
            let backend = ClaudeCodeBackend(persistKey: "contract-\(UUID().uuidString)", persistsSession: false)
            return (backend, { backend.terminateProcessForShutdown() })
        case .codex:
            let script = try executable("codex")
            let backend = CodexBackend(persistKey: "contract-\(UUID().uuidString)", persistsSession: false)
            backend.makeServer = { arguments, environment, workdir in
                CodexAppServer(executable: script, arguments: arguments, environment: environment, directory: URL(fileURLWithPath: workdir))
            }
            return (backend, { backend.terminateProcessForShutdown() })
        case .antigravity:
            set(\.agyPath, try executable("agy"))
            let key = "contract-\(UUID().uuidString)"
            let backend = AntigravityBackend(persistKey: key, persistsSession: false)
            backend.customTranscriptURL = transcript
            return (backend, {
                backend.reset()
                UserDefaults.standard.removeObject(forKey: key)
            })
        case .copilot:
            let wireText = String(decoding: try JSONSerialization.data(withJSONObject: wire), as: UTF8.self)
            let logText = String(decoding: try JSONSerialization.data(withJSONObject: log.path, options: [.fragmentsAllowed]), as: UTF8.self)
            let sdk = Self.copilotSDK.replacingOccurrences(of: "__WIRE__", with: wireText).replacingOccurrences(of: "__LOG__", with: logText)
            let url = "data:text/javascript;base64," + Data(sdk.utf8).base64EncodedString()
            XCTAssertTrue(CopilotSessionBridge.script.contains(CopilotRuntime.discoveryScript))
            let backend = CopilotBackend(bridgeScript: CopilotSessionBridge.script.replacingOccurrences(
                of: CopilotRuntime.discoveryScript,
                with: "function resolveCopilotRuntime() { return {sdk: '\(url)', runtime: 'fixture'}; }"))
            return (backend, { backend.terminateProcessForShutdown() })
        case .localModel:
            let server = Process(), output = Pipe(), input = Pipe()
            server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            server.arguments = [agent, "local", recorded.path, log.path]
            server.standardOutput = output
            server.standardInput = input
            try server.run()
            let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            let port = try XCTUnwrap(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)), "the replay server gave no port")
            let backend = OpenAICompatibleBackend()
            backend.baseURLOverride = "http://127.0.0.1:\(port)/v1"
            return (backend, {
                backend.terminateProcessForShutdown()
                try? input.fileHandleForWriting.close()
            })
        case .copilotRemote, .acp:
            throw CocoaError(.featureUnsupported)
        }
    }

    /// A Copilot SDK whose session plays the recorded events to the real session bridge.
    private static let copilotSDK = #"""
    import { appendFileSync } from 'node:fs';
    const WIRE = __WIRE__, LOG = __LOG__;
    const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
    let closed = () => {}, steered = () => {};
    const steer = new Promise(resolve => { steered = resolve; });
    export const RuntimeConnection = { forStdio: options => options };
    export class CopilotClient {
      constructor() { this.connection = { onClose: callback => { closed = callback; } }; }
      async start() {}
      async forceStop() {}
      async createSession(config) {
        const play = async () => {
          for (const entry of WIRE) {
            if (entry.$await) await steer;
            else if (entry.$pause) await sleep(entry.$pause * 1000);
            else if ('$exit' in entry) return closed();
            else config.onEvent(entry);
            await sleep(1);
          }
        };
        return {
          rpc: { tasks: { async list() { return { tasks: [] }; }, async cancel() { return { cancelled: false }; } } },
          async abort() {},
          async send(options) {
            appendFileSync(LOG, JSON.stringify(options) + '\n');
            if (options.mode === 'immediate') { steered(); return 'note'; }
            setTimeout(play, 1);
            return 'message';
          }
        };
      }
    }
    """#
}
