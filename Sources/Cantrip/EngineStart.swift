import Foundation

/// The window app's requests to start the background engine: one at a time, off the main thread.
///
/// `BackgroundEngine.start()` asks macOS to register the login agent and runs
/// `launchctl kickstart` (up to its 15 s timeout), so it must not run on the thread that draws
/// the menu and the windows. A kickstart that exits 0 only means launchd took the request:
/// when the spawn fails afterwards (`EngineRecovery`) it still exits 0. So a start that returns
/// is `requested`, never a success, and the saved error goes away only once an engine holds the
/// host lock (`engineAppeared`).
@MainActor
final class EngineStart {
    enum Outcome: Equatable {
        /// launchd was asked; nothing says the engine runs yet.
        case requested
        case failed(String)
    }

    private let start: @Sendable () throws -> Void
    private let saveError: (String?) -> Void
    private let queue: DispatchQueue
    /// A start is on its way; the next one waits for it, and so does a repair of the agent.
    private(set) var running = false

    init(start: @escaping @Sendable () throws -> Void = { try BackgroundEngine.start() },
         saveError: @escaping (String?) -> Void = { BackgroundEngine.lastError = $0 },
         queue: DispatchQueue = .global(qos: .userInitiated)) {
        self.start = start
        self.saveError = saveError
        self.queue = queue
    }

    /// Starts the engine off this thread and reports on the main thread. False (and nothing
    /// runs) while an earlier start hasn't returned.
    @discardableResult
    func begin(_ completion: @escaping @MainActor (Outcome) -> Void) -> Bool {
        guard !running else { return false }
        running = true
        let start = start
        queue.async {
            let outcome: Outcome
            do {
                try start()
                outcome = .requested
            } catch {
                outcome = .failed(error.localizedDescription)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.running = false
                    if case .failed(let message) = outcome { self.saveError(message) }
                    completion(outcome)
                }
            }
        }
        return true
    }

    /// An engine holds the host lock: the start worked, whatever the last one reported.
    func engineAppeared() {
        saveError(nil)
    }
}
