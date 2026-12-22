import Foundation

/// Transcript saves handed off the main thread, one at a time in the order they were asked for.
///
/// A save reads every stored row of its tab and rewrites the changed ones with their search index
/// inside one write transaction: seconds on a large tab, or while another thread holds the write
/// connection. Each save works on the messages as they were when it was asked for.
///
/// Lock order: a save holds none of this file's locks while it runs, and never waits for the main
/// thread. A thread inside its own open transaction never waits for a save, which would be
/// waiting for that transaction.
final class TranscriptSaveQueue: @unchecked Sendable {
    private let queue = DispatchQueue(label: "cantrip.state.transcripts", qos: .userInitiated)
    private let onQueue = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var lastToken: UInt64 = 0
    /// Saves not finished yet, by token (tokens rise in the order the saves were asked for).
    /// `done` is a group because any number of threads may wait for one save, and a
    /// `DispatchWorkItem` traps on the second.
    private var items: [UInt64: (session: UUID, done: DispatchGroup)] = [:]
    private var cancelled: Set<UInt64> = []
    private var running: UInt64?

    init() {
        queue.setSpecific(key: onQueue, value: true)
    }

    /// Whether the calling thread is running a save.
    var isCurrent: Bool { DispatchQueue.getSpecific(key: onQueue) == true }

    func add(_ session: UUID, _ save: @escaping () -> Void) {
        lock.withLock {
            lastToken += 1
            let token = lastToken
            let done = DispatchGroup()
            done.enter()
            items[token] = (session, done)
            // Queued under the lock, so the queue's order is the tokens' order.
            queue.async { [self] in
                let wanted: Bool = lock.withLock {
                    guard cancelled.remove(token) == nil else { return false }
                    running = token
                    return true
                }
                if wanted { save() }
                lock.withLock {
                    running = nil
                    items[token] = nil
                }
                done.leave()
            }
        }
    }

    /// Tabs with a save that hasn't finished.
    var pendingSessions: Set<UUID> {
        lock.withLock { Set(items.filter { !cancelled.contains($0.key) }.values.map(\.session)) }
    }

    /// Returns once every save asked for so far, of `session` or (nil) of any tab, has finished.
    func wait(for session: UUID?) {
        guard !isCurrent else { return }
        let last = lock.withLock {
            items.filter { session == nil || $0.value.session == session }.max { $0.key < $1.key }?.value.done
        }
        last?.wait()
    }

    /// Drops `session`'s saves that haven't started and waits for one that has.
    func cancel(_ session: UUID) {
        let current: DispatchGroup? = lock.withLock {
            for (token, entry) in items where entry.session == session && token != running { cancelled.insert(token) }
            return running.flatMap { items[$0] }.flatMap { $0.session == session ? $0.done : nil }
        }
        if !isCurrent { current?.wait() }
    }
}

extension StateStore {
    /// Runs `save` for `sessionID` after every save asked for before it, off the calling thread.
    func saveTranscriptInBackground(_ sessionID: UUID, _ save: @escaping (StateStore) -> Void) {
        transcriptSaves.add(sessionID) { [self] in save(self) }
    }

    /// Returns once the saves asked for so far have finished: `sessionID`'s, or (nil) every tab's.
    /// Whatever reads, rewrites or exports transcript rows calls it first.
    func waitForTranscriptSaves(of sessionID: UUID? = nil) {
        guard !database.ownsOpenTransaction() else { return }
        transcriptSaves.wait(for: sessionID)
    }
}
