import Foundation
import XCTest
@testable import Cantrip

/// The normalized turn-event contract (`Specs/turn-events/`): the macOS host's types, its
/// checkpoint engine and its backends' declarations against the checked-in contract, capability
/// table and shared fixtures. The Windows host replays the same files in
/// `tests/checkpoint-contract.test.ts`, so both engines give the same decisions or one of the
/// two suites fails.
final class TurnContractConformanceXCTests: XCTestCase {
    static let specs = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Specs/turn-events")

    static func read(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: specs.appendingPathComponent(name))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], name)
    }

    static func policy(_ overrides: [String: Any]) -> ContextCheckpointPolicy {
        var policy = ContextCheckpointPolicy()
        if let value = overrides["enabled"] as? Bool { policy.enabled = value }
        if let value = overrides["contextTokens"] as? Int { policy.contextTokens = value }
        if let value = overrides["minToolCalls"] as? Int { policy.minToolCalls = value }
        if let value = overrides["toolCalls"] as? Int { policy.toolCalls = value }
        if let value = overrides["inputTokens"] as? Int { policy.inputTokens = value }
        if let value = overrides["wallSeconds"] as? Int { policy.wallSeconds = TimeInterval(value) }
        if let value = overrides["floorTokens"] as? Int { policy.floorTokens = value }
        if let value = overrides["retrySpacing"] as? Int { policy.retrySpacing = value }
        if let value = overrides["maxRequestsPerSegment"] as? Int { policy.maxRequestsPerSegment = value }
        if let value = overrides["moving"] as? Bool { policy.moving = value }
        return policy
    }

    /// What the gate's reference checks (`Verification/reference/turn_contract.py`).
    private static let outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let url = env.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-verify-traces-\(getpid())")
            : URL(fileURLWithPath: env)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private func canonical(_ value: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    private func segmentJSON(_ record: ContextCheckpointSegmentRecord) -> [String: Any] {
        var object: [String: Any] = [
            "index": record.index, "toolCalls": record.toolCalls, "modelCalls": record.modelCalls,
            "inputTokens": record.inputTokens, "firstContextTokens": record.firstContextTokens ?? NSNull(),
            "peakContextTokens": record.peakContextTokens ?? NSNull(), "wallMS": record.wallMS,
            "endedBy": record.endedBy?.rawValue ?? NSNull(),
        ]
        if record.estimated == true { object["estimated"] = true }
        return object
    }

    func testTheSwiftTypesDeclareTheContract() throws {
        let contract = try Self.read("turn-events.v1.json")
        XCTAssertEqual(contract["version"] as? Int, TurnEventContract.version)
        let events = try XCTUnwrap(contract["events"] as? [String: Any])
        let decisions = try XCTUnwrap(contract["decisions"] as? [String: Any])
        XCTAssertEqual(Set(TurnEvent.typeNames), Set(events.keys))
        XCTAssertEqual(Set(CheckpointDecision.typeNames), Set(decisions.keys))

        func values(_ section: [String: Any], _ name: String, _ field: String) -> [String] {
            (((section[name] as? [String: Any])?["fields"] as? [String: Any])?[field] as? [String: Any])?["values"] as? [String] ?? []
        }
        XCTAssertEqual(values(events, "toolEnded", "state"), TurnEvent.ToolEndState.allCases.map(\.rawValue))
        XCTAssertEqual(values(events, "hold", "why"), TurnEvent.HoldReason.allCases.map(\.rawValue))
        XCTAssertEqual(values(events, "noteDelivery", "state"), TurnEvent.NoteDeliveryState.allCases.map(\.rawValue))
        XCTAssertEqual(values(decisions, "carryOn", "why"), CheckpointDecision.CarryOnReason.allCases.map(\.rawValue))
        let reasons: [ContextCheckpointPolicy.Reason] = [.context, .toolCalls, .inputTokens, .wallTime, .move]
        XCTAssertEqual(values(decisions, "request", "reason"), reasons.map(\.rawValue))

        let fields = try XCTUnwrap((contract["capabilities"] as? [String: Any])?["fields"] as? [String: [String: Any]])
        XCTAssertEqual(Set(BackendTurnCapabilities.fieldNames), Set(fields.keys))
        func allowed(_ field: String) -> Set<String> { Set((fields[field]?["values"] as? [String: Any] ?? [:]).keys) }
        XCTAssertEqual(allowed("noteDelivery"), Set(BackendTurnCapabilities.NoteDelivery.allCases.map(\.rawValue)))
        XCTAssertEqual(allowed("contextUsage"), Set(BackendTurnCapabilities.ContextUsage.allCases.map(\.rawValue)))
        XCTAssertEqual(allowed("sessionReset"), Set(BackendTurnCapabilities.SessionReset.allCases.map(\.rawValue)))
        XCTAssertEqual(allowed("backgroundWork"), Set(BackendTurnCapabilities.BackgroundWork.allCases.map(\.rawValue)))

        let policy = try XCTUnwrap(contract["policy"] as? [String: Any])
        XCTAssertEqual(Self.policy(policy), ContextCheckpointPolicy(), "the contract's policy is the Swift default")
        XCTAssertEqual(Set(policy.keys), ["enabled", "contextTokens", "minToolCalls", "toolCalls", "inputTokens", "wallSeconds",
                                          "floorTokens", "retrySpacing", "maxRequestsPerSegment", "moving"])
        let estimate = try XCTUnwrap(contract["estimate"] as? [String: Any])
        XCTAssertEqual(estimate["overheadTokens"] as? Int, ContextEstimate.overheadTokens)
        XCTAssertEqual(estimate["charactersPerToken"] as? Int, ContextEstimate.charactersPerToken)

        let checkpoint = try XCTUnwrap(contract["checkpoint"] as? [String: Any])
        XCTAssertEqual(checkpoint["fence"] as? String, ContextCheckpoint.fence)
        XCTAssertEqual(checkpoint["sections"] as? [String], ContextCheckpoint.sections)
        XCTAssertEqual(checkpoint["required"] as? [String], ContextCheckpoint.required)
        let phrases = try XCTUnwrap(checkpoint["reasonPhrases"] as? [String: String])
        for reason in reasons {
            XCTAssertEqual(phrases[reason.rawValue], reason.phrase)
            let note = ContextCheckpoint.requestNote(reason)
            XCTAssertTrue(note.contains(reason.phrase))
            for section in ContextCheckpoint.sections { XCTAssertTrue(note.contains("\n\(section): "), section) }
            XCTAssertTrue(note.contains("under about \(try XCTUnwrap(checkpoint["noteTarget"] as? String)) characters"))
            XCTAssertTrue(note.contains("give its path or hash"), "what a file already holds is pointed to, not copied")
        }
        let carryOn = try XCTUnwrap(checkpoint["carryOnPhrases"] as? [String: String])
        for why in CheckpointDecision.CarryOnReason.allCases { XCTAssertEqual(carryOn[why.rawValue], why.phrase) }
    }

    /// Every event and decision keeps its wire form through Swift.
    func testEventsRoundTripThroughTheirWireForm() throws {
        let turns = try XCTUnwrap(try Self.read("fixtures/turns.json")["turns"] as? [[String: Any]])
        var seen = Set<String>()
        for turn in turns {
            for step in turn["steps"] as? [[String: Any]] ?? [] {
                let wire = try XCTUnwrap(step["event"] as? [String: Any])
                let event = try XCTUnwrap(TurnEvent(json: wire), canonical(wire))
                XCTAssertEqual(canonical(event.json), canonical(wire))
                seen.insert(event.typeName)
            }
        }
        XCTAssertEqual(seen, Set(TurnEvent.typeNames), "the fixtures use every event of the contract")
    }

    func testEveryMacBackendDeclaresWhatTheCapabilityTableSays() throws {
        let table = try XCTUnwrap((try Self.read("capabilities.v1.json")["hosts"] as? [String: Any])?["macOS"] as? [String: [String: Any]])
        let backends: [(String, Backend)] = [
            (BackendKind.claudeCode.rawValue, ClaudeCodeBackend(persistsSession: false)),
            (BackendKind.copilot.rawValue, CopilotBackend()),
            (BackendKind.codex.rawValue, CodexBackend(persistKey: "contract-\(UUID().uuidString)", persistsSession: false)),
            (BackendKind.antigravity.rawValue, AntigravityBackend(persistKey: "contract-\(UUID().uuidString)", persistsSession: false)),
            (BackendKind.acp.rawValue, ACPBackend(persistKey: "contract-\(UUID().uuidString)", persistsSession: false)),
        ]
        XCTAssertEqual(Set(table.keys), Set(backends.map(\.0)))
        for (name, backend) in backends {
            let row = try XCTUnwrap(table[name])
            let declared = backend.turnCapabilities
            XCTAssertEqual(BackendTurnCapabilities(json: row), declared, name)
            // A backend is only called supported with a test that proves it.
            if declared.supportsCheckpoints {
                XCTAssertFalse((row["proof"] as? String ?? "").isEmpty, "\(name) names no proof")
            } else {
                XCTAssertFalse((row["gap"] as? String ?? "").isEmpty, "\(name) names no gap")
            }
            if declared.noteDelivery == .toolResult || declared.contextUsage == .estimated {
                XCTAssertFalse((row["fallback"] as? String ?? "").isEmpty, "\(name) describes no fallback")
            }
        }
        // Read-only seats never checkpoint, whatever the backend.
        XCTAssertEqual(CodexBackend(persistKey: "contract-ro", readOnly: true, persistsSession: false).turnCapabilities, .unsupported)
        XCTAssertEqual(ACPBackend(persistKey: "contract-ro", readOnly: true, persistsSession: false).turnCapabilities, .unsupported)
        XCTAssertEqual(AntigravityBackend(persistKey: "contract-ro", readOnly: true, persistsSession: false).turnCapabilities,
                       .unsupported)
    }

    /// Three recorded long turns on the real engine. Their contexts passed 180,000 tokens after 20 to
    /// 26 tool calls, and a minimum of 40 kept each of them growing to 234,000 or more. With the
    /// default minimum the same calls cost at least a tenth fewer tokens, extra checkpoints included.
    func testRecordedLongTurnsAreCutNearTheContextLimit() throws {
        struct Cost: Equatable { var modelCalls = 1, segments = 1, inputTokens = 0, medianPeak = 0 }
        let block = "```cantrip-checkpoint\nGoal: g\nState: s\nOpen waits: none\nNext steps: n\n```"
        let capabilities = ClaudeCodeBackend(persistsSession: false).turnCapabilities
        func replay(_ start: Int, _ calls: [Int], _ policy: ContextCheckpointPolicy) throws -> Cost {
            let origin = Date(timeIntervalSinceReferenceDate: 0)
            var engine = ContextCheckpointMonitor(started: origin)
            var cost = Cost(), context = start, tool = 0, peaks: [Int] = []
            func feed(_ json: [String: Any]) throws -> [String] {
                let event = try XCTUnwrap(TurnEvent(json: json), "\(json)")
                return engine.handle(event, policy: policy, capabilities: capabilities, now: origin).compactMap { $0.json["type"] as? String }
            }
            func call() throws {
                _ = try feed(["type": "modelCall", "inputTokens": context])
                cost.inputTokens += context
            }
            try call()
            for index in stride(from: 0, to: calls.count, by: 2) {
                for _ in 0..<calls[index + 1] {
                    tool += 1
                    _ = try feed(["type": "toolStarted", "id": "t\(tool)"])
                }
                context += calls[index]
                try call()
                cost.modelCalls += 1
                guard try feed(["type": "safePoint"]).contains("request") else { continue }
                _ = try feed(["type": "noteDelivery", "state": "sent"])
                try call()
                _ = try feed(["type": "text", "text": block])
                XCTAssertEqual(try feed(["type": "turnEnded"]), ["switch"])
                _ = try feed(["type": "sessionReset"])
                peaks.append(context)
                context = start
                try call()
                cost.modelCalls += 2
                cost.segments += 1
            }
            cost.medianPeak = peaks.isEmpty ? 0 : peaks.sorted()[(peaks.count - 1) / 2]
            return cost
        }
        for turn in try XCTUnwrap(try Self.read("long-turns.json")["turns"] as? [[String: Any]]) {
            let name = try XCTUnwrap(turn["name"] as? String)
            let start = try XCTUnwrap(turn["startTokens"] as? Int), calls = try XCTUnwrap(turn["calls"] as? [Int])
            let expected = try XCTUnwrap(turn["expected"] as? [String: [String: Int]])
            func recorded(_ key: String) throws -> Cost {
                let row = try XCTUnwrap(expected[key])
                return Cost(modelCalls: row["modelCalls"]!, segments: row["segments"]!, inputTokens: row["inputTokens"]!, medianPeak: row["medianPeak"]!)
            }
            var held = ContextCheckpointPolicy()
            held.minToolCalls = 40
            // The backstops are not what this measures.
            var now = ContextCheckpointPolicy()
            (held.inputTokens, now.inputTokens) = (.max, .max)
            let before = try replay(start, calls, held), after = try replay(start, calls, now)
            print("[long-turns] \(name): \(before.inputTokens) -> \(after.inputTokens) tokens, median peak "
                + "\(before.medianPeak) -> \(after.medianPeak), segments \(before.segments) -> \(after.segments)")
            XCTAssertEqual(before, try recorded("40"), name)
            XCTAssertEqual(after, try recorded("25"), name)
            XCTAssertGreaterThan(before.medianPeak, 230_000, name)
            XCTAssertLessThan(after.medianPeak, 215_000, name)
            XCTAssertLessThan(after.inputTokens, before.inputTokens * 9 / 10, name)
        }
    }

    /// The shared fixtures, replayed by the Swift engine: the decisions after every event, the
    /// segments and the checkpoint count must be the fixture's.
    func testTheSharedFixturesReplayWithTheFixturesDecisions() throws {
        let turns = try XCTUnwrap(try Self.read("fixtures/turns.json")["turns"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(turns.count, 20)
        var replayed: [String] = []
        var recorded: [[String: Any]] = []
        for turn in turns {
            let name = try XCTUnwrap(turn["name"] as? String)
            let capabilities = try XCTUnwrap(BackendTurnCapabilities(json: turn["capabilities"] as? [String: Any] ?? [:]), name)
            let policy = Self.policy(turn["policy"] as? [String: Any] ?? [:])
            let origin = Date(timeIntervalSinceReferenceDate: 0)
            var engine = ContextCheckpointMonitor(started: origin)
            var at = 0.0
            var decided: [[[String: Any]]] = []
            for (number, step) in (turn["steps"] as? [[String: Any]] ?? []).enumerated() {
                at = (step["at"] as? NSNumber)?.doubleValue ?? at
                let event = try XCTUnwrap(TurnEvent(json: step["event"] as? [String: Any] ?? [:]), "\(name) step \(number)")
                let decisions = engine.handle(event, policy: policy, capabilities: capabilities,
                                              now: origin.addingTimeInterval(at)).map(\.json)
                decided.append(decisions)
                XCTAssertEqual(canonical(decisions), canonical(step["decisions"] ?? [Any]()),
                               "\(name) step \(number) (\(event.typeName))")
            }
            let now = origin.addingTimeInterval(at)
            let segments: Any = engine.records(now: now).map { $0.map(segmentJSON) } ?? NSNull()
            XCTAssertEqual(canonical(segments), canonical(turn["segments"] ?? NSNull()), "\(name) segments")
            XCTAssertEqual(engine.checkpoints, turn["checkpoints"] as? Int, "\(name) checkpoints")
            replayed.append("\(name)=\(engine.checkpoints)")
            recorded.append(["name": name, "decisions": decided, "segments": segments, "checkpoints": engine.checkpoints])
        }
        // Printed so a run's output shows which fixtures were decided, next to the Windows run's.
        print("turn-event fixtures replayed (Swift): \(replayed.count) turns; checkpoints \(replayed.joined(separator: " "))")
        let data = try JSONSerialization.data(withJSONObject: ["engine": "swift", "turns": recorded], options: [.sortedKeys])
        try data.write(to: Self.outputDirectory.appendingPathComponent("turn_contract.json"), options: .atomic)
    }

    func testCheckpointBlocksAndEstimatesAreReadAsTheFixturesSay() throws {
        let support = try Self.read("fixtures/support.json")
        for item in support["parse"] as? [[String: Any]] ?? [] {
            let name = item["name"] as? String ?? "?"
            let parsed = ContextCheckpoint.parse(item["reply"] as? String ?? "")
            switch parsed {
            case .none:
                XCTAssertEqual(item["kind"] as? String, "none", name)
            case .incomplete(let missing):
                XCTAssertEqual(item["kind"] as? String, "incomplete", name)
                XCTAssertEqual(missing, item["missing"] as? [String], name)
            case .valid(let block):
                XCTAssertEqual(item["kind"] as? String, "valid", name)
                XCTAssertEqual(block.text, item["text"] as? String, name)
                if let sections = item["sections"] as? [String: String] { XCTAssertEqual(block.sections, sections, name) }
            }
        }
        let estimates = support["estimate"] as? [[String: Any]] ?? []
        XCTAssertFalse(estimates.isEmpty)
        for item in estimates {
            XCTAssertEqual(ContextEstimate.tokens(characters: item["characters"] as? Int ?? -1), item["tokens"] as? Int)
        }
    }
}
