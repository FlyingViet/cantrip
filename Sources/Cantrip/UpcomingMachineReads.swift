import Foundation

/// What the Upcoming list reads from other processes: `ps`, for the jobs tabs left running and
/// the family of a process to stop, and launchd, for this Mac's scheduled jobs.
///
/// Both are commands, and a command can stall (launchd not answering, `ps` held up by the
/// process table). Each has a timeout, so nothing waits on one for ever.
struct UpcomingProbes: Sendable {
    /// Nil when `ps` didn't answer in time or couldn't start.
    var processes: @Sendable () -> [Int32: MachineJobs.ProcessRow]?
    /// The state is nil when launchd didn't answer in time.
    var macJobs: @Sendable () -> (jobs: [MacLaunchJobs.Job], state: MacLaunchJobs.State?)

    static let processTimeout: TimeInterval = 5

    /// `ps` by process ID; nil when it didn't answer in time or couldn't start. The tests pass a
    /// command that never answers.
    static func readProcesses(executable: String = "/bin/ps", arguments: [String] = MachineJobs.psArguments,
                              timeout: TimeInterval = processTimeout) -> [Int32: MachineJobs.ProcessRow]? {
        guard let result = try? ProcessRunner.run(executable, arguments, errorOutput: .discard, timeout: timeout, killAfter: 1),
              !result.timedOut else { return nil }
        return MachineJobs.parse(ps: String(decoding: result.output, as: UTF8.self))
    }

    static let live = UpcomingProbes(
        processes: {
            let rows = readProcesses()
            if rows == nil { Log.write("upcoming: ps didn't answer within \(Int(processTimeout)) s; keeping the last process list") }
            return rows
        },
        macJobs: {
            let jobs = MacLaunchJobs.scan()
            let state = MacLaunchJobs.readState()
            if state == nil {
                Log.write("upcoming: launchctl didn't answer within \(Int(MacLaunchJobs.launchctlTimeout)) s; keeping the last state of the Mac's jobs")
            }
            return (jobs, state)
        })
}

/// The latest of each read, and where it is made.
///
/// The Upcoming list is asked for on the main thread (Home's poll, `cantrip schedule list`, the
/// 15 s timer), where a command must not be waited for. `prepared` makes the reads its work
/// will use off this thread first, then runs the work here: by then `processes` and `macJobs`
/// answer from what was just read. A caller that can't wait its turn (a tab's queue checking its
/// waits, a test) still gets an answer at once, read here with the probes' timeouts.
@MainActor
final class UpcomingMachineReads {
    enum Read: Hashable, CaseIterable {
        case processes, macJobs

        /// How long a read is good for when nobody asked for a fresh one.
        var maxAge: TimeInterval {
            switch self {
            case .processes: return 10
            case .macJobs: return 30
            }
        }
    }

    var probes = UpcomingProbes.live
    private let queue = DispatchQueue(label: "cantrip.upcoming-reads", qos: .userInitiated)
    private var processCache: (at: Date, rows: [Int32: MachineJobs.ProcessRow])?
    private var macCache: (at: Date, jobs: [MacLaunchJobs.Job], state: MacLaunchJobs.State)?
    /// Read again for the work running right now, so its `fresh` reads answer from the cache.
    private var freshNow: Set<Read> = []
    private var reading = 0
    private var waiting: [(reads: Set<Read>, work: @MainActor () -> Void)] = []
    /// Reads made on the main thread and off it, for the log and the tests.
    private(set) var inlineReads = 0
    private(set) var backgroundReads = 0

    private func isStale(_ read: Read, at date: Date) -> Bool {
        let readAt: Date?
        switch read {
        case .processes: readAt = processCache?.at
        case .macJobs: readAt = macCache?.at
        }
        return readAt.map { date.timeIntervalSince($0) >= read.maxAge } ?? true
    }

    /// Runs `work` on the main thread once `reads` are recent enough and `fresh` were read again:
    /// at once when nothing has to be read, otherwise after reading off this thread.
    func prepared(reads: Set<Read>, fresh: Set<Read> = [], now: @escaping () -> Date, _ work: @escaping @MainActor () -> Void) {
        let date = now()
        let needed = fresh.union(reads.filter { isStale($0, at: date) })
        guard !needed.isEmpty else {
            work()
            return
        }
        // Several clients poll the list: they share the read that's on its way.
        if reading > 0, fresh.isEmpty {
            waiting.append((reads, work))
            return
        }
        reading += 1
        let probes = probes
        queue.async {
            let rows = needed.contains(.processes) ? probes.processes() : nil
            let mac = needed.contains(.macJobs) ? probes.macJobs() : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.reading -= 1
                    self.backgroundReads += needed.count
                    let date = now()
                    if needed.contains(.processes) { self.keep(processes: rows, at: date) }
                    if let mac { self.keep(mac: mac, at: date) }
                    self.freshNow = fresh
                    work()
                    self.freshNow = []
                    let shared = self.waiting
                    self.waiting = []
                    for next in shared { self.prepared(reads: next.reads, now: now, next.work) }
                }
            }
        }
    }

    /// `ps` by process ID. `fresh`: read for this call (or by `prepared` for the work calling it).
    func processes(fresh: Bool = false, now date: Date) -> [Int32: MachineJobs.ProcessRow] {
        if let cache = processCache, fresh ? freshNow.contains(.processes) : !isStale(.processes, at: date) { return cache.rows }
        inlineReads += 1
        keep(processes: probes.processes(), at: date)
        return processCache?.rows ?? [:]
    }

    func macJobs(fresh: Bool = false, now date: Date) -> (jobs: [MacLaunchJobs.Job], state: MacLaunchJobs.State) {
        if let cache = macCache, fresh ? freshNow.contains(.macJobs) : !isStale(.macJobs, at: date) { return (cache.jobs, cache.state) }
        inlineReads += 1
        keep(mac: probes.macJobs(), at: date)
        return macCache.map { ($0.jobs, $0.state) } ?? ([], MacLaunchJobs.State(disabled: [], loaded: []))
    }

    /// A job was paused or resumed: the next list reads launchd again.
    func forgetMacJobs() {
        macCache = nil
        freshNow.remove(.macJobs)
    }

    /// A read that failed keeps what the last one found, and isn't tried again before it's due.
    private func keep(processes rows: [Int32: MachineJobs.ProcessRow]?, at date: Date) {
        processCache = (date, rows ?? processCache?.rows ?? [:])
    }

    private func keep(mac: (jobs: [MacLaunchJobs.Job], state: MacLaunchJobs.State?), at date: Date) {
        if let state = mac.state ?? macCache?.state {
            macCache = (date, mac.jobs, state)
        } else {
            // Nothing says which jobs are paused: none are listed, rather than all of them as paused.
            macCache = (date, [], MacLaunchJobs.State(disabled: [], loaded: []))
        }
    }
}
