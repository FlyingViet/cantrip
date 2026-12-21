import Foundation
import XCTest
@testable import Cantrip

/// Opt-in: one turn on the real Claude Code CLI that outgrows a small ceiling, to see the agent
/// answer Cantrip's checkpoint request and the new session finish the task. Uses the signed-in
/// account, so it never runs unless asked for:
///
///     CANTRIP_CHECKPOINT_LIVE=1 swift test --filter ContextCheckpointLiveXCTests
final class ContextCheckpointLiveXCTests: XCTestCase {
    private typealias Policy = ContextCheckpointPolicy

    @MainActor
    func testARealClaudeTurnWritesACheckpointAndFinishesInAFreshContext() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["CANTRIP_CHECKPOINT_LIVE"] == "1" else { throw XCTSkip("Opt-in: runs a real Claude Code turn") }

        // A chain of files, each naming the next: the agent can only read them one step at a time.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-checkpoint-live-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var generator = SystemRandomNumberGenerator()
        let names = (0..<12).map { _ in "notes-\(String(UInt32.random(in: 0..<UInt32.max, using: &generator), radix: 36)).txt" }
        let marks = names.map { _ in "mark-\(String(UInt32.random(in: 0..<UInt32.max, using: &generator), radix: 36))" }
        for (index, name) in names.enumerated() {
            var lines = (1...360).map { "row \($0): reading \(index + 1) of 12, filler value \($0 * 7919 % 10007)" }
            lines.append("Mark of this file: \(marks[index])")
            lines.append(index + 1 < names.count ? "Next file: \(names[index + 1])" : "This is the last file.")
            try lines.joined(separator: "\n").write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.voiceMode,
                     settings.allowActions, settings.claudePermissionMode)
        settings.backend = .claudeCode
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (false, false, false)
        settings.allowActions = false
        settings.claudePermissionMode = "default"
        let defaults = CantripPaths.defaults
        defaults.set(true, forKey: Policy.Key.enabled)
        defaults.set(Policy.contextTokenRange.lowerBound, forKey: Policy.Key.contextTokens)
        defaults.set(Policy.minToolCallRange.lowerBound, forKey: Policy.Key.minToolCalls)
        let backend = ClaudeCodeBackend(persistsSession: false)
        backend.strictMCPConfig = true
        backend.modelOverride = env["CANTRIP_CHECKPOINT_LIVE_MODEL"] ?? "claude-sonnet-5-5"
        backend.effortOverride = "low"
        defer {
            backend.terminateProcessForShutdown()
            (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.voiceMode,
             settings.allowActions, settings.claudePermissionMode) = saved
            [Policy.Key.enabled, Policy.Key.contextTokens, Policy.Key.minToolCalls].forEach { defaults.removeObject(forKey: $0) }
        }

        let tab = ChatSession(backendOverrides: [.claudeCode: backend])
        tab.workdir = folder.path
        let request = """
            In this folder, read \(names[0]) with the Read tool. Its last line names the next file: read that one, \
            and so on until a file says it is the last. Read one file per step, never two at once, and read each \
            file whole. Every file has a line "Mark of this file: …". When you have read the last file, reply with \
            the marks of the first and the last file and how many files you read. Don't write or run anything.
            """
        let started = Date()
        tab.send(request)
        let deadline = started.addingTimeInterval(600)
        while !tab.isStreaming, Date() < started.addingTimeInterval(20) { try await Task.sleep(nanoseconds: 50_000_000) }
        while tab.isStreaming, Date() < deadline { try await Task.sleep(nanoseconds: 200_000_000) }
        if tab.isStreaming {
            tab.cancel()
            return XCTFail("the turn did not end in 10 minutes; status: \(tab.statusText)")
        }

        let reply = try XCTUnwrap(tab.messages.last { $0.role == .assistant })
        let markers = reply.activities.filter { $0.toolName == ContextCheckpoint.toolName }
        let reads = reply.activities.filter { $0.toolName == "Read" }
        let record = HarnessTelemetryStore.shared.loadRecords(since: started.addingTimeInterval(-5)).last
        let segments = record?.profile?.segments ?? []
        print("[context-checkpoint-live] model \(backend.modelOverride ?? "?"), \(Int(Date().timeIntervalSince(started))) s, "
            + "\(reads.count) reads, \(markers.count) checkpoints, turn input tokens \(record?.inputTokens ?? -1)")
        for segment in segments {
            print("[context-checkpoint-live] segment \(segment.index): \(segment.toolCalls) tool calls, \(segment.modelCalls) model calls, "
                + "context \(segment.firstContextTokens ?? -1) -> \(segment.peakContextTokens ?? -1), "
                + "input \(segment.inputTokens), ended by \(segment.endedBy?.rawValue ?? "the task")")
        }
        for marker in markers {
            print("[context-checkpoint-live] \(marker.title):\n\(marker.output ?? "")")
        }
        print("[context-checkpoint-live] reply ends: \(reply.text.suffix(400))")

        XCTAssertGreaterThanOrEqual(markers.count, 1, "the real agent wrote no usable checkpoint")
        XCTAssertGreaterThanOrEqual(reads.count, names.count, "every file was read")
        XCTAssertTrue(reply.text.contains(marks[names.count - 1]), "the continuation finished the task")
        XCTAssertTrue(reply.text.contains(marks[0]), "the first file's mark survived the checkpoint")
        XCTAssertEqual(record?.profile?.checkpoints, markers.count)
        XCTAssertEqual(segments.count, markers.count + 1)
        if segments.count >= 2, let peak = segments[0].peakContextTokens, let first = segments[1].firstContextTokens {
            XCTAssertLessThan(first, peak, "the new session starts below the context it replaced")
        }
        XCTAssertEqual(record?.succeeded, true)
    }
}
