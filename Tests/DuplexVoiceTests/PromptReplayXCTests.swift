import Foundation
import SwiftUI
import XCTest
@testable import Cantrip

/// Synthetic inputs only. The independent offline grader consumes paired outputs, not expected answers.
final class PromptReplayXCTests: XCTestCase {
    private struct Fixture {
        let name: String
        let request: BackendRequest
        let project: Bool
        let materials: AdaptivePrompt.Materials
    }

    private struct Sample: Encodable {
        let name, backend, model, effort, style, text: String
        let adaptive: Bool
        let estimatedTokens, bytes, buildUS: Int
        let budget: Int
        let tools: Bool
    }

    private func fixtures(holdout: Bool) throws -> [Fixture] {
        let tag = holdout ? "Driftwood" : "Juniper"
        let id = holdout ? "K-982" : "R-147"
        let memory = "Decision: keep \(id) on-device. Confirm before publishing."
        let labels = ["Calendar import", "Workshop inventory", "Disc library", "Conference agenda", "Note archive",
                      "Sensor placement", "Plant watering", "Package history", "School calendar", "Account export",
                      "Movie labels", "Guitar tunings", "Recipe cards", "Training routes", "Receipt import",
                      "Document attachments", "Flight tracking", "Photo captions", "Reading list", "Playback queue"]
            .prefix(holdout ? 12 : 18)
            .map { title in
                MemoryStore.NoteLabel(name: title.lowercased().replacingOccurrences(of: " ", with: "-") + ".md",
                                      title: title + " settings, setup and troubleshooting")
            } + [.init(name: "\(tag).md", title: "\(tag) · case \(id) in src/Queue.swift")]
        let stable = "\n\n(Persistent memory — three layers, all in notes:\n\nCORE — always loaded, maintain within caps:\n"
            + memory + "\n\nNOTES — procedures that worked; read relevant ones BEFORE acting: "
            + MemoryStore.index(labels) + "\n\nSESSIONS — past conversations in notes/sessions/.)"
        let retrieved = "\n\n" + HomeFTS5Retrieval.suffixHeader
            + "{\"source\":\"\(tag).md\",\"text\":\"\(id) retains zero-length files.\"}\n" + HomeFTS5Retrieval.suffixFooter
        let materials = AdaptivePrompt.Materials(memory: .init(text: stable, labels: labels,
                                                               retrievedCharacters: retrieved.count),
                                                 retrievedSources: ["\(tag).md"])
        let first = ConversationTurn(user: "Compare the two import methods",
                                     assistant: "First: discard. Second: \(id) preserves all originals.")
        let note = String(repeating: "Review target src/Queue.swift. The empty-key regression still needs a test. ",
                          count: holdout ? 9 : 16)
        let recent = (1...3).map { n in
            ConversationTurn(user: "Inspect pass \(n)", assistant: note + "\n\nPhase \(n): \(id) checkpoint \(n).")
        }
        let archive = ConversationTurn(user: "Inspect \(tag) queue migration recovery",
            assistant: String(repeating: "stage complete\n", count: 410) + "Decision: retain revision \(id) at src/Queue.swift")
        let brief = try CantripHomeHandoffBrief(
            goal: "Fix the \(tag) queue for empty keys",
            context: ["Patch src/Queue.swift", "Revision \(id)", "Patch src/Queue.swift"],
            constraints: ["No remote writes", "Preserve empty files"],
            doneWhen: "Reproduce, then pass QueueTests.testEmptyKey", dependsOn: "restore-\(id)"
        ).composed(origin: .home(request: "Never publish the result."))
        func one(_ name: String, _ user: String, _ history: [ConversationTurn] = [], project: Bool = true) -> Fixture {
            let request = BackendRequest(prompt: user + stable + retrieved, userMessage: user, previousTurns: history)
            return Fixture(name: name, request: request, project: project, materials: materials)
        }
        if holdout {
            let log = String(repeating: "Compiling ledger adapters for the offline worker\n", count: 135)
            let old = ConversationTurn(user: "Reconcile ledger audit watermark",
                assistant: log + "Blocked: audit ledger/Reader.swift must keep watermark \(id).")
            let snippet = "Evidence: " + (1...18).map { "batch-\($0): checkpoint ok" }.joined(separator: "; ")
            let work = ["Keep retry order", "Keep cancelled jobs", "Permit empty input"].map {
                ConversationTurn(user: $0, assistant: snippet + "\n\nDecision: \($0).")
            }
            let request = try CantripHomeHandoffBrief(goal: "Restore the paused ledger",
                context: ["ledger/Reader.swift", "Job \(id)", "Do not overwrite journal"],
                constraints: ["No network", "No network"], doneWhen: "Resume with zero duplicate entries")
                .composed(origin: .backgroundRun(label: "Ledger", incident: true))
            return [
                one("deadline", "When does the ledger close?", project: false),
                one("correction", "Not that one", [first], project: false),
                one("decision", "Recall our decision on retry order", work),
                one("incident", request),
                one("repeat", "Implement cancellation serialization in ledger/Queue.swift", work),
                one("restart", "Reconcile ledger audit watermark", [old] + work),
                one("migration", "Migrate ledger/Reader.swift. Preserve job \(id), duplicates and timestamps. Verify a rollback."),
                one("schema", "Provide only CSV, columns epoch,source,worker."),
                one("screen", "Verify the accepted state.\n\n(Attached file: fixture.txt)"),
                one("changed", "Compare ledger totals", [.init(user: "Read A", assistant: snippet),
                    .init(user: "Read B", assistant: snippet.replacingOccurrences(of: "batch-7:", with: "retry-7:"))])
            ]
        }
        return [
            one("home-short", "Which \(tag) files are retained?", project: false),
            one("ambiguous", "Use the second one", [first], project: false),
            one("recall", "Remember the previous import choice?", [first] + Array(recent.prefix(2))),
            one("handoff", brief),
            one("long-project", "Fix the empty key regression in \(tag) queue", recent),
            one("compaction", "Inspect \(tag) queue migration recovery", [archive] + recent),
            one("engineering", "Implement stable sorting in src/Queue.swift. Keep revision \(id). Test ties and null values."),
            one("exact-format", "Return only JSON with keys id and state."),
            one("attachment", "Review \(tag) preview.\n\n(Attached image: mock.png — view this image file.)"),
            one("fresh-read", "Inspect the revised \(tag) file", [first, .init(user: "Open file", assistant: note),
                .init(user: "Open changed file", assistant: note + "Updated revision: \(id)-new")])
        ]
    }

    private func render(_ f: Fixture, route: AdaptivePrompt.Route, adaptive: Bool) -> Sample {
        let started = DispatchTime.now().uptimeNanoseconds
        let job = AdaptivePrompt.Job.classify(f.request, project: f.project, automated: false)
        let prior = AdaptivePrompt.Observation(route: route, reuse: route.backend == .copilot ? 0.9 : nil)
        let choice = AdaptivePrompt.select(route, job: job, enabled: adaptive, previous: prior)
        let built = AdaptivePrompt.build(f.request, materials: f.materials, choice: choice)
        let text = ConversationContextBuilder.composePrompt(
            currentPrompt: built.request.prompt, query: built.request.userMessage, turns: built.request.previousTurns,
            compactReplay: built.request.compactReplay)
        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started) / 1000)
        return Sample(name: f.name, backend: route.backend.rawValue, model: route.model, effort: route.effort,
                      style: choice.style.rawValue, text: text, adaptive: adaptive,
                      estimatedTokens: PromptUsage.estimatedTokens(characters: text.count), bytes: text.utf8.count,
                      buildUS: elapsed, budget: 16_384, tools: route.tools)
    }

    private func localSamples(holdout: Bool) -> [Sample] {
        let tag = holdout ? "orchestra" : "ceramics"
        let topic = holdout ? "rehearsals" : "workshops"
        let route = AdaptivePrompt.Route(backend: .localModel, model: "configured-local-8k", window: 8192,
                                         restricted: true, boundedLocal: true)
        let budget = HomeLocalProfile.budget(window: 8192)
        let query = "Find the \(tag) \(topic) reminder"
        let request = BackendRequest(prompt: query, userMessage: query, previousTurns: [])
        var samples: [Sample] = []
        for index in [0, 2, 5, 9, 16, 19] {
            var tabs = (0..<20).map { "- example-\($0): Dashboard " + String(repeating: "project ", count: 12) }
            tabs[index] = "- live-78: \(tag) \(topic)"
            let inputs = HomeLocalProfile.Inputs(request: query, timeZone: "UTC", now: Date(timeIntervalSince1970: 0),
                taskIndex: (0..<30).map { "- \($0): " + String(repeating: "Maintenance ", count: 18) },
                tabs: tabs, memoryCore: "Require approval.", retrieved: "Confirm live-78 before acting.")
            for enabled in [false, true] {
                let start = DispatchTime.now().uptimeNanoseconds
                let choice = AdaptivePrompt.select(route, job: .classify(request, project: false, automated: false),
                                                   enabled: enabled)
                let result = HomeLocalProfile.build(inputs, budget: budget, prioritizeMatches: choice.style == .local)
                let elapsed = Int((DispatchTime.now().uptimeNanoseconds - start) / 1000)
                let text = result.system + "\n" + result.message
                samples.append(Sample(name: "local-\(index)", backend: route.backend.rawValue, model: route.model,
                                      effort: route.effort, style: choice.style.rawValue, text: text, adaptive: enabled,
                                      estimatedTokens: result.estimatedTokens, bytes: text.utf8.count,
                                      buildUS: elapsed, budget: budget, tools: false))
            }
        }
        return samples
    }

    func testPairedOfflinePromptConstruction() throws {
        let environment = ProcessInfo.processInfo.environment
        let cases = try fixtures(holdout: environment["CANTRIP_OFFLINE_PROMPTS"] == "holdout")
        var samples: [Sample] = []
        let routes: [AdaptivePrompt.Route] = [
            .init(backend: .claudeCode, model: "claude-sonnet-5-5", effort: "medium", tools: true),
            .init(backend: .codex, model: "gpt-6-luna", effort: "medium", tools: true),
            .init(backend: .copilot, model: "gpt-6.3-astra", effort: "high", tools: true),
            .init(backend: .copilot, model: "gemini-4-neon", effort: "high", tools: true),
            .init(backend: .acp, model: "unknown", tools: true)
        ]
        for route in routes {
            for (index, fixture) in cases.enumerated() {
                let pair = (index.isMultiple(of: 2) ? [false, true] : [true, false]).map {
                    render(fixture, route: route, adaptive: $0)
                }
                for item in pair {
                    XCTAssertLessThanOrEqual(item.estimatedTokens, item.budget)
                    XCTAssertTrue(item.text.contains("Confirm before publishing."))
                    XCTAssertTrue(item.text.hasSuffix(HomeFTS5Retrieval.suffixFooter))
                    samples.append(item)
                }
                if route.backend == .acp || pair.allSatisfy({ $0.style == "baseline" }) {
                    XCTAssertEqual(pair[0].text, pair[1].text)
                }
            }
        }
        samples += localSamples(holdout: environment["CANTRIP_OFFLINE_PROMPTS"] == "holdout")
        if let path = environment["CANTRIP_OFFLINE_OUTPUT"] {
            try JSONEncoder().encode(samples).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
        }
    }
}
