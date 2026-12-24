import Foundation
import XCTest
@testable import Cantrip

/// A waiter notice the running turn refused is back in the queue at once, also while the run
/// history is still being saved: a later one with the same title replaces it, and a step that reads
/// its result drops it. The save is held open here; on a busy Mac it takes long enough by itself.
final class RefusedWaitNoticeXCTests: XCTestCase {
    /// Refuses every message sent into the turn.
    private final class RefusingBackend: Backend {
        var prompts: [String] = []
        var sink: ((BackendEvent) -> Void)?
        var onRefused: (() -> Void)?
        var supportsMidTurnInjection: Bool { sink != nil }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            sink = onEvent
        }
        func injectMidTurn(_ text: String) -> Bool {
            onRefused?()
            return false
        }
        func cancel() {}
        func reset() {}
    }

    /// Holds the journal's writes to disk open from `hold` to `release`.
    private final class SaveGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var held = false
        private var waiting = 0

        var isHolding: Bool { condition.withLock { held && waiting > 0 } }
        func hold() { condition.withLock { held = true } }
        func release() {
            condition.withLock {
                held = false
                condition.broadcast()
            }
        }
        func waitIfHeld() {
            condition.withLock {
                waiting += 1
                while held, condition.wait(until: Date().addingTimeInterval(30)) {}
                waiting -= 1
            }
        }
    }

    private static let refused = "Queued: the current turn couldn't take the waiter notice"
    private var saved: (backend: BackendKind, memory: Bool, screen: Bool, voice: Bool)!
    private var backend: RefusingBackend!
    private var gate: SaveGate!
    private var tab: ChatSession!

    @MainActor
    override func setUp() async throws {
        let settings = AppSettings.shared
        saved = (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.voiceMode)
        settings.backend = .copilot
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (false, false, false)
        let backend = RefusingBackend(), gate = SaveGate()
        (self.backend, self.gate) = (backend, gate)
        tab = ChatSession(copilotBackend: backend, makeJournal: { id in
            try RunJournal(sessionID: id) { handle in
                gate.waitIfHeld()
                try handle.synchronize()
            }
        })
        tab.submitRemote("Run the trace", mode: .queue)
        try await waitUntil { backend.prompts.count == 1 }
        backend.onRefused = { gate.hold() }
    }

    @MainActor
    override func tearDown() async throws {
        gate.release()
        tab.cancel()
        let settings = AppSettings.shared
        settings.backend = saved.backend
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (saved.memory, saved.screen, saved.voice)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 20, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func notice(_ name: String) -> WaitNotice {
        WaitNotice(waitID: UUID(), title: "Waits for run 32", ended: "\(name) exited with status 0",
                   files: ["/Users/someone/.cache/Cantrip/home/waits/\(name).log"])
    }

    @MainActor
    private var queuedNotices: [UUID] { tab.queued.compactMap { $0.waitNotice?.waitID } }

    /// Sends a notice the turn refuses and returns while the save after the refusal is held.
    @MainActor
    private func refuse(_ notice: WaitNotice) async throws {
        tab.receiveWaitNotice("Notice: \(notice.ended)", notice: notice)
        try await waitUntil { tab.deliveryStatus?.hasPrefix(Self.refused) == true && gate.isHolding }
        XCTAssertEqual(queuedNotices, [notice.waitID])
    }

    @MainActor
    func testALaterNoticeReplacesTheRefusedOneWhileItIsSaved() async throws {
        let first = notice("first"), second = notice("second")
        try await refuse(first)
        tab.receiveWaitNotice("Notice: second", notice: second)
        XCTAssertEqual(queuedNotices, [second.waitID], "both notices are queued, so the turn's result is handled twice")
    }

    @MainActor
    func testAStepThatReadsTheResultDropsTheRefusedNoticeWhileItIsSaved() async throws {
        let read = notice("read")
        try await refuse(read)
        backend.sink?(.activity(ToolActivityFactory.start(
            id: "read-result", toolName: "bash", arguments: ["command": "cat \(read.files[0])"])))
        try await waitUntil(timeout: 5) { queuedNotices.isEmpty }
        XCTAssertEqual(queuedNotices, [], "the notice would start a turn for a result this one has read")
    }
}
