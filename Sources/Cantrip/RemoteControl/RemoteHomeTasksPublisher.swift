import Foundation

/// Keeps the encoded Home task list for the remote snapshot (`GET /api/v1/home/tasks`), so a
/// publish encodes it only when it changed, and never on the main thread.
///
/// Encoding both variants of a 1.5 MB list on every publish was the largest part of the host's
/// main-thread stalls on 2026-12-21. A publish now takes the bytes made for the same list, or
/// takes a copy of the changed list on the main actor and has it encoded on a queue. Until those
/// bytes are in the snapshot, reads of the list go to the main actor as they do while any change is
/// under way, and the snapshot keeps the Home revisions it had: `homeRevisions` tells clients to
/// fetch the list, so it goes out only once the list it names is there.
final class RemoteHomeTasksPublisher: @unchecked Sendable {
    /// Everything the encoded lists depend on besides the encoder.
    struct Key: Equatable {
        let separateRevision: String
        let fullRevision: String
        let storageError: String?
        let warning: String?
        /// Latest runs whose cards are still kept current: a card stops being live by the clock.
        let liveRuns: [UUID]
        /// Workspace cards count days from today, in the Mac's calendar and language.
        let day: Date
        let calendar: Calendar
        let locale: String

        @MainActor
        init(store: CantripHomeStore, storageError: String?, warning: String?, now: Date,
             calendar: Calendar = .current) {
            separateRevision = store.revision.uuidString
            fullRevision = store.revisionWithLiveCards
            self.storageError = storageError
            self.warning = warning
            liveRuns = Self.liveRuns(store.tasks, now: now).map(\.id)
            day = calendar.startOfDay(for: now)
            self.calendar = calendar
            locale = Locale.current.identifier
        }

        @MainActor
        static func liveRuns(_ tasks: [CantripHomeTask], now: Date) -> [CantripHomeTaskRun] {
            tasks.compactMap(\.runs.first).filter { run in
                now.timeIntervalSince(run.finishedAt) < LiveCards.liveWindow
                    && (run.cards ?? []).contains { $0.refresh != nil }
            }
        }
    }

    /// Copies of what the lists are built from, taken on the main actor.
    struct Source {
        let tasks: [CantripHomeTask]
        let liveCards: [UUID: [CardDocument]]
        let now: Date

        @MainActor
        init(store: CantripHomeStore, now: Date) {
            tasks = store.tasks
            liveCards = CantripHomeTasksSnapshot.currentLiveCards(store.tasks, now: now)
            self.now = now
        }
    }

    struct Encoded {
        let separate: Data?
        let full: Data?
    }

    private struct Job {
        let key: Key
        let source: Source
    }

    private let hub: RemoteMVCCSnapshotHub
    private let broker: RemoteSSEBroker
    private let queue = DispatchQueue(label: "cantrip.remote-control.home-tasks", qos: .userInitiated)
    /// Held while a snapshot and its `homeRevisions` tick go out, so ticks leave in snapshot order.
    private let lock = NSLock()
    private var ready: (key: Key, encoded: Encoded)?
    private var running: Key?
    /// The newest list that changed while another was being encoded; older ones are skipped.
    private var waiting: Job?
    /// The published list still being encoded, and the tick to send with it.
    private var held: (key: Key, homeRevisionsJSON: Data?)?
    private var listsEncoded = 0

    /// Tests replace it.
    var encode: (CantripHomeTasksSnapshot) -> Data? = { try? RemoteControlServer.stableEncoder.encode($0) }
    /// How many lists (two per change) were encoded.
    var encodeCount: Int { lock.withLock { listsEncoded } }

    init(hub: RemoteMVCCSnapshotHub, broker: RemoteSSEBroker) {
        self.hub = hub
        self.broker = broker
    }

    /// Publishes a snapshot with the encoded lists for `key`, or without them (and with the Home
    /// revisions of the snapshot before it) while they are being encoded. `source` is called only
    /// when `key`'s lists are neither encoded nor on their way.
    @MainActor
    func publish(key: Key, homeRevisionsJSON: Data?, source: () -> Source,
                 snapshot: (UInt64, Encoded?, Data?) -> RemoteMVCCHostSnapshot) {
        let known = lock.withLock { ready?.key == key || running == key || waiting?.key == key }
        let job = known ? nil : Job(key: key, source: source())
        lock.withLock {
            if let ready, ready.key == key {
                held = nil
                waiting = nil
                hub.publish { snapshot($0, ready.encoded, homeRevisionsJSON) }
                tick(homeRevisionsJSON)
                return
            }
            let previous = homeRevisionsJSON == nil ? nil : hub.currentSnapshot()?.homeRevisionsJSON
            hub.publish { snapshot($0, nil, previous) }
            held = (key, homeRevisionsJSON)
            if running == key {
                waiting = nil
            } else if let job {
                if running == nil { start(job) } else { waiting = job }
            }
        }
    }

    /// Called with the lock held.
    private func start(_ job: Job) {
        running = job.key
        queue.async { [self] in
            let (key, source) = (job.key, job.source)
            let encoded = Encoded(
                separate: encode(.init(tasks: source.tasks, revision: key.separateRevision, error: key.warning,
                                       liveCards: nil, now: source.now)),
                full: encode(.init(tasks: source.tasks, revision: key.fullRevision, error: key.warning,
                                   liveCards: source.liveCards, now: source.now)))
            lock.withLock { finish(job.key, encoded) }
        }
    }

    /// Called with the lock held.
    private func finish(_ key: Key, _ encoded: Encoded) {
        listsEncoded += 2
        ready = (key, encoded)
        running = nil
        // Not installed when the list changed again: the publish that follows the change does it.
        if let held, held.key == key, hub.installHomeTasks(encoded, for: key, homeRevisionsJSON: held.homeRevisionsJSON) {
            self.held = nil
            tick(held.homeRevisionsJSON)
        }
        if let next = waiting {
            waiting = nil
            start(next)
        }
    }

    private func tick(_ homeRevisionsJSON: Data?) {
        guard let homeRevisionsJSON else { return }
        broker.publishBroadcast(event: "homeRevisions", payloadJSON: homeRevisionsJSON, deduplicateKey: "homeRevisions")
    }
}

extension CantripHomeTasksSnapshot {
    /// What clients get: run cards as they are now (the latest run's forecast stays live) and the
    /// workspaces' record cards. With `separateLiveCards` the latest run's live cards come as
    /// stored, marked `live`, so a rebuilt forecast doesn't change the list (`/api/v1/home/live-cards`).
    @MainActor
    init(tasks: [CantripHomeTask], revision: String, error: String?, separateLiveCards: Bool = false,
         now: Date = Date()) {
        self.init(tasks: tasks, revision: revision, error: error,
                  liveCards: separateLiveCards ? nil : Self.currentLiveCards(tasks, now: now), now: now)
    }

    /// The latest runs' cards as they are now, by run ID, for runs recent enough to be kept current.
    @MainActor
    static func currentLiveCards(_ tasks: [CantripHomeTask], now: Date) -> [UUID: [CardDocument]] {
        var current: [UUID: [CardDocument]] = [:]
        for run in tasks.compactMap(\.runs.first) where now.timeIntervalSince(run.finishedAt) < LiveCards.liveWindow {
            guard let cards = run.cards else { continue }
            current[run.id] = cards.map { LiveCards.shared.presented($0, live: true, now: now) }
        }
        return current
    }
}
