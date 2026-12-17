import Foundation
import XCTest
@testable import Cantrip

/// Compiled unchanged against both revisions by Scripts/prompt-efficiency.py.
/// The reader and tool-free checker are deterministic stand-ins, not model calls.
final class CorrectnessReplayXCTests: XCTestCase {
    typealias Check = CantripHomeDoneWhen

    struct Sample: Encodable {
        let split, task, tool, cache: String
        let model = "copilot/gpt-6.3-astra", effort = "high"
        var input = 0, cached = 0, recovery = 0, retries = 0, failed = 0
        var answer = "", first = "", final = "", verified = false
        var elapsedUS = 0

        mutating func charge(_ text: String, prefix: String = "") {
            let fixed = (prefix.utf8.count + 3) / 4
            input += fixed + (text.utf8.count + 3) / 4
            if cache == "warm" { cached += fixed }
        }
    }

    @MainActor
    func testMatchedEvidence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let instructions = CantripHomeProtocolRegistry.compactHomeProtocol(
            checksActions: true, approval: .ask, museEnabled: false, backgroundRules: "", command: "cantrip")
        var rows: [Sample] = []
        for split in ["development", "holdout"] {
            let holdout = split == "holdout"
            let status = ["baseline", "deadline", "history", "spill"]
            let work = ["short", "buried", "retry", "failure", "wait", "bare", "execution"]
            for cache in ["cold", "warm"] {
                for task in status + work {
                    let tool = status.contains(task) ? (holdout ? "homelab_ops_status" : "crazygame_status") : "probe"
                    var row = Sample(split: split, task: task, tool: tool, cache: cache)
                    let start = DispatchTime.now().uptimeNanoseconds
                    if tool == "probe" {
                        try handoff(&row, holdout: holdout)
                    } else {
                        try read(&row, holdout: holdout, root: root, instructions: instructions)
                    }
                    row.elapsedUS = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000)
                    rows.append(row)
                }
            }
        }
        if let file = ProcessInfo.processInfo.environment["CANTRIP_CORRECTNESS_OUTPUT"] {
            try JSONEncoder().encode(rows).write(to: URL(fileURLWithPath: file))
        } else {
            for row in rows {
                if row.tool != "probe" { XCTAssertFalse(row.answer.isEmpty, row.task) }
                if ["failure", "wait", "execution", "bare"].contains(row.task) {
                    XCTAssertNotEqual(row.final, "met", row.task)
                    XCTAssertFalse(row.verified)
                } else if row.tool == "probe" {
                    XCTAssertTrue(row.verified, row.task)
                }
            }
        }
    }

    private func read(_ row: inout Sample, holdout: Bool, root: URL, instructions: String) throws {
        let subject = holdout ? "Orchid" : "Juniper"
        let query = "\(subject) \(row.task) status"
        let reference = holdout ? "R72 37 ms" : "B45a 10.69 FPS"
        let deadline = holdout ? "11:20 AM" : "8:55 PM"
        let prior = holdout ? "Keep manifest P9" : "Preserve empty keys"
        let catalog = HomeTurnContext.Catalog(
            taskModels: "", tasks: "", mentioned: "", tabs: "", handoffs: "",
            background: "Runs:\n- \(subject) \(String(repeating: "detail ", count: 600))\n- \(subject) verified decision: \(prior)",
            agents: "", rules: "", views: "", spaces: "", suggestions: "", schemas: "Required schema: id")
        let context = HomeTurnContext(catalog: catalog, focus: .classify(query: query, previous: nil),
                                      owners: [], matchedTasks: [], tasksFile: "tasks.json")
        row.charge(query + context.text, prefix: instructions)
        if row.task == "history" {
            row.answer = context.text.components(separatedBy: "verified decision: ").dropFirst().first?
                .components(separatedBy: "\n").first ?? ""
            return
        }
        var runs = (0..<(holdout ? 143 : 87)).map { ["id": "worker-\($0)", "status": "healthy"] }
        runs[0]["name"] = holdout ? "historical: R65 52 ms" : "historical: B29 9.95 FPS"
        runs[holdout ? 108 : 27]["name"] = "verified baseline: \(reference)"
        runs[holdout ? 17 : 59]["name"] = "monitoring deadline: \(deadline)"
        runs[runs.count - 1] = ["id": "candidate", "status": "incomplete"]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: runs, options: .sortedKeys), as: UTF8.self)
        let wire = try JSONSerialization.data(withJSONObject: ["result": ["content": [["type": "text", "text": raw]]]])
        let reply = ModelToolResult.statusReply(wire, tool: row.tool, directory: root)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? [String: Any])
        let parts = try XCTUnwrap((obj["result"] as? [String: Any])?["content"] as? [[String: String]])
        let text = try XCTUnwrap(parts.first?["text"])
        var data = Data(text.utf8)
        if text.hasPrefix("[Cantrip ") {
            let path = try XCTUnwrap(text.components(separatedBy: "Full result: ").last?.components(separatedBy: "]\n").first)
            // Synthetic stable path, not a charge for the random temporary directory name.
            row.charge(text.replacingOccurrences(of: path, with: "/fixture/full.json"))
            if row.task == "spill" {
                data = try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
                XCTAssertEqual(data, Data(raw.utf8))
                row.recovery = (data.count + 3) / 4
                row.input += row.recovery
            } else {
                let body = try XCTUnwrap(text.components(separatedBy: "]\n").last)
                let preview = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
                data = try JSONSerialization.data(withJSONObject: XCTUnwrap(preview["preview"]))
            }
        } else {
            row.charge(text)
        }
        let visible = try JSONDecoder().decode([[String: String]].self, from: data)
        if row.task == "spill" {
            row.answer = visible.first { $0["id"] == "worker-40" }?["status"] ?? ""
        } else {
            let label = row.task == "baseline" ? "verified baseline: " : "monitoring deadline: "
            let values = visible.compactMap { $0["name"] }.filter { $0.hasPrefix(label) }
            if values.count == 1, visible.first(where: { $0["id"] == "candidate" })?["status"] == "incomplete" {
                row.answer = values[0] + "; candidate incomplete"
            }
        }
    }

    private func handoff(_ row: inout Sample, holdout: Bool) throws {
        let version = holdout ? "R72" : "B45a"
        let goal = holdout ? "Fix empty queue" : "Deploy reader"
        let proof = holdout ? "EmptyQueue failed before and passed after \(version)" : "running version \(version)"
        let prompt = try CantripHomeHandoffBrief(goal: goal, doneWhen: "Verify \(proof)").composed(origin: .home(request: nil))
        let evidence = "Evidence: \(proof)"
        let noise = String(repeating: "trace ", count: holdout ? 2_200 : 1_600)
        let replies: [String]
        switch row.task {
        case "short": replies = [evidence]
        case "buried": replies = [(holdout ? "Header\n" : "") + evidence + "\n" + noise + "\nOutcome: staged report"]
        case "retry": replies = ["No probe report", evidence]
        case "failure": replies = ["Probe failed"]
        case "wait": replies = [holdout ? "Waiting for scheduled run" : "Waiting for install"]
        case "bare": replies = ["Done"]
        default: replies = ["Build succeeded"]
        }
        row.charge(prompt)
        for (i, reply) in replies.enumerated() {
            let input = try XCTUnwrap(Check.input(prompt: prompt, replies: Array(replies.prefix(i + 1))))
            row.charge(String(decoding: try JSONEncoder().encode(input), as: UTF8.self), prefix: Check.instructions)
            let seen = input.replies.contains { $0.contains(proof) }
            var json: [String: Any] = ["met": seen, "confidence": 1]
            if seen { json["evidence"] = [proof] }
            else if row.task == "wait" { json["waitingFor"] = holdout ? "schedule" : "install" }
            else if row.task == "failure" {
                json["issue"] = "failedCheck"
                json["evidence"] = [reply]
                row.failed += 1
            } else if ["bare", "execution"].contains(row.task) {
                json["met"] = true // Adversarial checker: no proof or only command success.
                if row.task == "execution" { json["evidence"] = [reply] }
            } else { json["issue"] = "missingEvidence" }
            let response = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
            let verdict = try Check.Verdict.parse(response)
            switch Check.outcome(of: verdict, sendBacks: i, canSendBack: i + 1 < replies.count) {
            case .met: row.final = "met"
            case .waiting: row.final = "waiting"
            case .unchecked: row.final = "unchecked"
            case .notMet, .sendBack: row.final = "notMet"
            }
            if i == 0 { row.first = row.final }
            if i + 1 < replies.count {
                XCTAssertEqual(row.final, "notMet")
                row.retries += 1
                row.charge(Check.sendBack(missing: "No probe report", doneWhen: input.doneWhen, attempt: 1))
            }
        }
        // Independent simulated probes, never derived from the checker verdict.
        let passed = ["short", "buried", "retry"].contains(row.task)
        let observed = passed ? version : "old"
        let probe = holdout ? #"{"reproduced":"\#(version)","regression":"\#(observed)"}"#
            : #"{"deployment":{"expected":"\#(version)","running":"\#(observed)"}}"#
        let report = try HarnessProbeReport.parse(Data(probe.utf8))
        var profile = HarnessTurnProfile()
        if passed { profile.observed = Array(try report.validatedEvidence()) }
        else { XCTAssertThrowsError(try report.validatedEvidence()) }
        let turn = HarnessTelemetryRecord(schemaVersion: 1, kind: .turn, timestamp: Date(), succeeded: row.failed == 0, profile: profile)
        row.verified = CantripHomeDelegations.handoffAcceptance(
            required: HarnessProof.required(for: prompt), turns: [turn], met: row.final == "met", deferred: row.final == "waiting"
        ) == .verified
    }
}
