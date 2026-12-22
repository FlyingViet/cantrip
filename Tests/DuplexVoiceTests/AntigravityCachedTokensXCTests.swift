import Foundation
import XCTest
@testable import Cantrip

/// agy reports a turn's cached prompt tokens beside `input_tokens`; Cantrip's records count them as
/// part of the input. Turn records from before showed more cached tokens than input, also under the
/// backend a run failed over to, since one record adds up every backend the run used.
final class AntigravityCachedTokensXCTests: XCTestCase {
    /// Two turns of one agy process, its session totals as agy reports them: mostly cached.
    private static let agy = #"""
    #!/usr/bin/env python3
    import json, sys
    totals = [(134174, 613959, 9962), (154647, 2491032, 13562)]
    turn = 0
    for line in sys.stdin:
        try:
            json.loads(line)
        except ValueError:
            continue
        fresh, cached, output = totals[min(turn, 1)]
        turn += 1
        for event in [
            {'event': 'init', 'conversation_id': 'conv-cached', 'init': {'model': 'gemini-3.1-pro-high'}},
            {'event': 'result', 'conversation_id': 'conv-cached', 'result': {
                'status': 'SUCCESS', 'response': 'Turn %d done.' % turn,
                'usage': {'input_tokens': fresh, 'output_tokens': output, 'cache_read_tokens': cached}}},
        ]:
            print(json.dumps(event), flush=True)
    """#

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var usages: [BackendUsage] = []
        private var ended = false
        func add(_ event: BackendEvent) {
            lock.withLock {
                switch event {
                case .usage(let usage): usages.append(usage)
                case .done, .failure: ended = true
                default: break
                }
            }
        }
        var finished: Bool { lock.withLock { ended } }
        var all: [BackendUsage] { lock.withLock { usages } }
    }

    private func turn(_ backend: AntigravityBackend, _ prompt: String, in folder: URL) async throws -> BackendUsage {
        let events = Events()
        backend.send(BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: []), workdir: folder.path) { events.add($0) }
        let deadline = Date().addingTimeInterval(30)
        while !events.finished, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(events.finished)
        return try XCTUnwrap(events.all.last)
    }

    @MainActor
    func testATurnsCachedTokensArePartOfItsInput() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-cached-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("agy")
        try Data(Self.agy.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let settings = AppSettings.shared
        let saved = (settings.agyPath, settings.allowActions)
        settings.agyPath = script.path
        settings.allowActions = true
        let key = "test-agy-cached-\(UUID().uuidString)"
        let backend = AntigravityBackend(persistKey: key)
        defer {
            backend.reset()
            (settings.agyPath, settings.allowActions) = saved
            UserDefaults.standard.removeObject(forKey: key)
            try? FileManager.default.removeItem(at: folder)
        }

        let first = try await turn(backend, "First", in: folder)
        XCTAssertEqual(first.inputTokens, 748_133)
        XCTAssertEqual(first.cachedInputTokens, 613_959)
        let second = try await turn(backend, "Second", in: folder)
        XCTAssertEqual(second.inputTokens, 20_473 + 1_877_073)
        XCTAssertEqual(second.cachedInputTokens, 1_877_073)

        // The run then fails over to Claude: its one record adds both backends' tokens.
        let profiler = HarnessTurnProfiler(prompt: "Fix it")
        profiler.usage(first)
        profiler.usage(second)
        profiler.usage(BackendUsage(backend: "Claude Code", costUSD: 0, inputTokens: 2_406_431, outputTokens: 11_365,
                                    cachedInputTokens: 2_269_213, reportsCached: true))
        let input = try XCTUnwrap(profiler.input), cached = try XCTUnwrap(profiler.cached)
        XCTAssertEqual(PromptUsage.uncached(input: input, cached: cached), 134_174 + 20_473 + 137_218)

        // Negative control: agy's own `input_tokens` as the input is the record the fault made.
        let old = HarnessTurnProfiler(prompt: "Fix it")
        for usage in [first, second] {
            old.usage(BackendUsage(backend: usage.backend, costUSD: 0, inputTokens: usage.inputTokens - usage.cachedInputTokens,
                                   outputTokens: usage.outputTokens, cachedInputTokens: usage.cachedInputTokens, reportsCached: true))
        }
        XCTAssertGreaterThan(try XCTUnwrap(old.cached), try XCTUnwrap(old.input))
    }

    func testAOneShotAnswersCachedTokensArePartOfItsInput() throws {
        let answer = Data(#"{"status":"SUCCESS","response":"pong","usage":{"input_tokens":798,"output_tokens":27,"cache_read_tokens":6000}}"#.utf8)
        let result = try OneShotCompletion.antigravityResult(answer, status: 0, errorText: "",
                                                             target: OneShotTarget(backend: .antigravity, model: "gemini-3.8-flash-medium"))
        XCTAssertEqual(result.inputTokens, 6_798)
        XCTAssertEqual(result.cachedInputTokens, 6_000)
    }
}
