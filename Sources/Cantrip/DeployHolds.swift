import Foundation

/// Something a Cantrip install or restart must not interrupt: a measurement that needs the running
/// build, a benchmark, a sweep on another Mac that this host drives. While one is active a staged
/// update stays staged (`Headless.watchForUpdates`), `cantrip restart --when-idle` waits and `--now`
/// is refused (`GracefulRestartCoordinator`), and the release train keeps its build for later
/// (`ReleaseTrain`). Docs: sessions-and-council.md "Deploy holds".
struct DeployHold: Codable, Equatable, Identifiable {
    enum Source: String, Codable {
        /// A `cantrip schedule wait` started with `--hold-deploys`, or named by a saved hold.
        case wait
        /// A `cantrip lease` that marks an exclusive job (the fleet's `exclusiveLeases`, or named by a saved hold).
        case lease
        /// Saved with `cantrip deploy-hold add`; ends at its time.
        case manual
        /// A protected process running on a fleet worker right now.
        case fleet
    }

    /// `wait:<uuid>`, `lease:<name>`, `hold:<uuid>` or `fleet:<worker>`.
    var id: String
    var source: Source
    /// What is running, in plain words.
    var title: String
    var until: Date?

    /// One line for logs, `cantrip status` and cards.
    var summary: String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let what = name.isEmpty ? id : "“\(name)”"
        return until.map { "\(what) (until \(HomeUpcoming.clock($0)))" } ?? what
    }

    var json: [String: Any] {
        var object: [String: Any] = ["id": id, "source": source.rawValue, "title": title]
        object["until"] = until?.timeIntervalSince1970
        return object
    }
}

/// A hold saved with `cantrip deploy-hold add`. It always ends on its own: at `until`, when the
/// wait it names ends, or when the lease it names is released.
struct DeployHoldRecord: Codable, Equatable, Identifiable {
    var id = UUID()
    var title: String
    var createdAt = Date()
    var until: Date?
    var waitID: UUID?
    var lease: String?
    /// The tab that asked for it, when one did.
    var tabID: UUID?

    /// The longest a saved hold lasts without a wait or lease to end it.
    static let maximumDuration: TimeInterval = 14 * 86_400
    static let defaultDuration: TimeInterval = 86_400
}

/// `~/.cache/Cantrip/deploy-holds.json` (0600). Read by the host and by the CLI without the host,
/// so a hold can be declared while an older build is running.
struct DeployHoldStore {
    let url: URL

    static var standard: DeployHoldStore { DeployHoldStore(url: CantripPaths.cache("deploy-holds.json")) }

    private struct File: Codable { var holds: [DeployHoldRecord] = [] }

    func load() -> [DeployHoldRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return (try? decoder.decode(File.self, from: data))?.holds ?? []
    }

    func save(_ holds: [DeployHoldRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(File(holds: holds)).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Adds `record`, dropping saved holds that have ended (`ended`).
    @discardableResult
    func add(_ record: DeployHoldRecord, ended: (DeployHoldRecord) -> Bool) throws -> DeployHoldRecord {
        var holds = load().filter { !ended($0) && $0.id != record.id }
        holds.append(record)
        try save(holds)
        return record
    }

    /// Removes the hold whose ID is, or starts with, `id` (8+ characters). Nil when none matches.
    func remove(_ id: String) throws -> DeployHoldRecord? {
        var holds = load()
        let wanted = id.lowercased()
        guard wanted.count >= 8,
              let index = holds.firstIndex(where: { $0.id.uuidString.lowercased().hasPrefix(wanted) }) else { return nil }
        let removed = holds.remove(at: index)
        try save(holds)
        return removed
    }
}

enum DeployHolds {
    /// What the holds are judged against: the waits Cantrip still lists, the leases held, and the
    /// leases the fleet's workers name as exclusive (`gateOffload.exclusiveLeases`, `fleet-exclusive:<id>`).
    struct Facts {
        var now: Date
        var waits: [RegisteredWait]
        var leases: [ResourceLease]
        var exclusiveLeaseNames: Set<String>
        var records: [DeployHoldRecord]
    }

    /// The holds active for `facts`, in a stable order (waits, leases, saved holds). A pure function.
    ///
    /// A wait holds while Cantrip still lists it, not while its process runs: it leaves the list in
    /// the same step that wakes its tab, so the tab is already working (and holding the install
    /// itself) when the hold ends. No gap for an install to slip through before the wait's result
    /// is reported.
    static func active(_ facts: Facts) -> [DeployHold] {
        var holds: [DeployHold] = []
        var seen: Set<String> = []
        func add(_ hold: DeployHold) {
            if seen.insert(hold.id).inserted { holds.append(hold) }
        }
        let waits = Dictionary(facts.waits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let held = Dictionary(facts.leases.filter { $0.expiresAt > facts.now }.map { ($0.resource, $0) },
                              uniquingKeysWith: { first, _ in first })
        for wait in facts.waits where wait.holdsDeploys == true {
            add(DeployHold(id: "wait:\(wait.id.uuidString)", source: .wait, title: wait.title, until: wait.until))
        }
        for name in facts.exclusiveLeaseNames.sorted() {
            guard let lease = held[name] else { continue }
            add(DeployHold(id: "lease:\(name)", source: .lease, title: "Lease \(name) (\(lease.ownerLabel))",
                           until: lease.expiresAt))
        }
        for record in facts.records where !ended(record, facts: facts) {
            if let waitID = record.waitID, let wait = waits[waitID] {
                // The saved hold and the wait's own flag are one hold.
                add(DeployHold(id: "wait:\(waitID.uuidString)", source: .wait,
                               title: record.title.isEmpty ? wait.title : record.title,
                               until: record.until ?? wait.until))
            } else if let name = record.lease.flatMap(ResourceDefinition.normalizedName), let lease = held[name] {
                add(DeployHold(id: "lease:\(name)", source: .lease,
                               title: record.title.isEmpty ? "Lease \(name)" : record.title,
                               until: record.until ?? lease.expiresAt))
            } else {
                add(DeployHold(id: "hold:\(record.id.uuidString)", source: .manual, title: record.title, until: record.until))
            }
        }
        return holds
    }

    /// Whether a saved hold is over: past its time, or the wait or lease it names is gone.
    static func ended(_ record: DeployHoldRecord, facts: Facts) -> Bool {
        if let until = record.until, until <= facts.now { return true }
        if let waitID = record.waitID, !facts.waits.contains(where: { $0.id == waitID }) { return true }
        if let name = record.lease {
            guard let normalized = ResourceDefinition.normalizedName(name),
                  facts.leases.contains(where: { $0.resource == normalized && $0.expiresAt > facts.now }) else { return true }
        }
        // A hold with nothing to end it ends a day after it was made.
        if record.until == nil, record.waitID == nil, record.lease == nil {
            return record.createdAt.addingTimeInterval(DeployHoldRecord.defaultDuration) <= facts.now
        }
        return false
    }

    /// The leases that mark an exclusive job on a fleet worker, from the fleet's own (local) config.
    static func exclusiveLeaseNames(config: FleetConfigFile) -> Set<String> {
        config.workers.reduce(into: Set<String>()) { $0.formUnion(GateFleetDispatcher.exclusiveLeaseNames(for: $1)) }
    }

    /// The facts as saved on disk: for the CLI, and for the host's leases and saved holds.
    static func savedFacts(now: Date = Date(), waits: [RegisteredWait]? = nil,
                           store: DeployHoldStore = .standard,
                           fleet: FleetCoordinator = .shared) -> Facts {
        Facts(now: now, waits: waits ?? UpcomingStore.standard.load().waits,
              leases: GateFleetDispatcher.persistedLeases(now: now),
              exclusiveLeaseNames: exclusiveLeaseNames(config: fleet.loadConfig()),
              records: store.load())
    }

    /// What keeps a staged build where it is as Cantrip launches: the holds saved on disk (the
    /// fleet's Macs aren't asked; a launch doesn't wait on SSH). A wait whose process ended while
    /// Cantrip was down still holds here until the host has woken its tab and dropped it.
    static func launchHold(_ facts: Facts? = nil) -> String? {
        let holds = active(facts ?? savedFacts())
        return holds.isEmpty ? nil : "a deploy hold is active: " + holds.map(\.summary).joined(separator: ", ")
    }

    /// Protected processes running on the fleet's other Macs right now (a benchmark or sweep this
    /// host drives over SSH). One round trip per worker that names any; keep it off the main actor.
    /// A worker that doesn't answer holds nothing: a Mac that is off isn't running a sweep.
    static func remoteWorkloads(environment: GateFleetEnvironment = .live) -> [DeployHold] {
        environment.coordinator.loadConfig().workers.compactMap { worker -> DeployHold? in
            guard worker.transport == .ssh, !GateFleetDispatcher.protectedProcesses(for: worker).isEmpty,
                  let process = environment.probe(worker)?.protectedProcess else { return nil }
            return DeployHold(id: "fleet:\(worker.id.lowercased())", source: .fleet,
                              title: "\(process) running on \(worker.id)", until: nil)
        }
    }
}

/// The host's view of the deploy holds. The local ones (waits, leases, saved holds) are read on
/// every call; the fleet's protected processes need SSH, so they're probed in the background and
/// a result older than `remoteFreshness` doesn't count as clear.
@MainActor
final class DeployHoldMonitor {
    static let shared = DeployHoldMonitor()

    /// How long a fleet probe's answer stands.
    static var remoteFreshness: TimeInterval = 90

    var now: () -> Date = Date.init
    /// The waits Cantrip lists now (the host's own, not the saved file).
    var waits: () -> [RegisteredWait] = { HomeUpcoming.shared.registeredWaits }
    var store: DeployHoldStore = .standard
    var savedFacts: (Date, [RegisteredWait], DeployHoldStore) -> DeployHolds.Facts = { now, waits, store in
        DeployHolds.savedFacts(now: now, waits: waits, store: store)
    }
    /// Probes the fleet (off the main actor). Tests replace it.
    var probeRemote: @Sendable () -> [DeployHold] = { DeployHolds.remoteWorkloads() }

    private var remote: (at: Date, holds: [DeployHold])?
    private var probing = false
    private var loggedSummary: String?

    /// Holds from waits, leases and saved holds. Cheap: two small files.
    func local() -> [DeployHold] {
        DeployHolds.active(savedFacts(now(), waits(), store))
    }

    enum Readiness: Equatable {
        case clear
        case held([DeployHold])
        /// The fleet hasn't been asked recently: an answer is on its way, try again shortly.
        case checking
    }

    /// Whether an install may go ahead now. Never blocks: a stale fleet answer starts a new probe
    /// and reports `.checking`.
    func readiness() -> Readiness {
        let holds = local()
        if !holds.isEmpty {
            note(holds)
            return .held(holds)
        }
        if let remote, now().timeIntervalSince(remote.at) <= Self.remoteFreshness {
            if !remote.holds.isEmpty {
                note(remote.holds)
                return .held(remote.holds)
            }
            note([])
            return .clear
        }
        refreshRemote()
        return .checking
    }

    /// The holds known now, without waiting for the fleet (for status lines).
    func known() -> [DeployHold] {
        local() + (remote.map { now().timeIntervalSince($0.at) <= Self.remoteFreshness ? $0.holds : [] } ?? [])
    }

    func refreshRemote(then done: (@MainActor () -> Void)? = nil) {
        guard !probing else { return }
        probing = true
        let probe = probeRemote
        Task { [weak self] in
            let holds = await Task.detached(priority: .utility) { probe() }.value
            guard let self else { return }
            self.remote = (self.now(), holds)
            self.probing = false
            done?()
        }
    }

    /// Tests set the fleet's answer directly.
    func setRemote(_ holds: [DeployHold]) { remote = (now(), holds) }

    private func note(_ holds: [DeployHold]) {
        let summary = holds.map(\.summary).joined(separator: ", ")
        guard summary != (loggedSummary ?? "") else { return }
        loggedSummary = summary
        Log.write(summary.isEmpty ? "deploy-hold: clear; installs may go ahead"
                                  : "deploy-hold: installs and restarts wait for \(summary)")
    }
}

// MARK: - CLI (`cantrip deploy-hold`)

extension CantripCLI {
    static let deployHoldUsage = """
    Usage:
      cantrip deploy-hold list [--json]
          Holds active now: waits started with --hold-deploys, exclusive leases, saved holds.
      cantrip deploy-hold add --title TEXT [--until TIME] [--wait WAIT_ID] [--lease NAME]
          Keep Cantrip installs and restarts away until TIME (22:35, 2026-11-20 08:00, +2h; at most
          14 days), until that `cantrip schedule wait` ends, or while that `cantrip lease` is held.
          With none of them it lasts a day. A staged update stays staged, `cantrip restart` waits
          and the release train keeps its build for later.
      cantrip deploy-hold release HOLD_ID
          End a saved hold now (the ID `list` shows after `hold:`; its first 8 characters are enough).
    """

    /// `cantrip deploy-hold …`: works on the saved file, so it needs no running host.
    static func deployHold(_ arguments: [String], store: DeployHoldStore = .standard,
                           facts: () -> DeployHolds.Facts = { DeployHolds.savedFacts() }) throws -> Int32 {
        var options: [String: String] = [:]
        var flags: Set<String> = []
        var words: [String] = []
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if argument == "--json" {
                flags.insert(argument)
            } else if argument.hasPrefix("--") {
                index += 1
                guard index < arguments.count else { throw Failure(message: "\(argument) needs a value.", code: 2) }
                options[argument] = arguments[index]
            } else {
                words.append(argument)
            }
            index += 1
        }
        switch words.first {
        case nil, "list":
            let holds = DeployHolds.active(facts())
            if flags.contains("--json") {
                let data = try JSONSerialization.data(withJSONObject: holds.map(\.json), options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
            } else if holds.isEmpty {
                print("No deploy hold is active: installs and restarts may go ahead.")
            } else {
                for hold in holds { print("\(hold.id)\t\(hold.summary)") }
            }
            return 0
        case "add":
            guard let title = options["--title"]?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
                throw Failure(message: deployHoldUsage, code: 2)
            }
            let current = facts()
            var record = DeployHoldRecord(title: String(title.prefix(160)), createdAt: current.now)
            if let text = options["--until"] {
                guard let date = UpcomingTime.parse(text, now: current.now), date > current.now else {
                    throw Failure(message: "--until \"\(text)\": use 22:35, 2026-11-20 08:00 or +2h.", code: 2)
                }
                guard date.timeIntervalSince(current.now) <= DeployHoldRecord.maximumDuration else {
                    throw Failure(message: "A deploy hold lasts at most 14 days.", code: 2)
                }
                record.until = date
            }
            if let raw = options["--wait"] {
                let wanted = raw.replacingOccurrences(of: "wait:", with: "").lowercased()
                guard wanted.count >= 8,
                      let wait = current.waits.first(where: { $0.id.uuidString.lowercased().hasPrefix(wanted) }) else {
                    throw Failure(message: "No wait \(raw) is listed (see `cantrip schedule list`).", code: 1)
                }
                record.waitID = wait.id
                record.tabID = wait.tabID
            }
            if let raw = options["--lease"] {
                guard let name = ResourceDefinition.normalizedName(raw) else {
                    throw Failure(message: "--lease \"\(raw)\" isn't a lease name.", code: 2)
                }
                record.lease = name
            }
            if record.tabID == nil {
                record.tabID = ProcessInfo.processInfo.environment[TabInsight.tabIDVariable].flatMap(UUID.init(uuidString:))
            }
            if record.until == nil, record.waitID == nil, record.lease == nil {
                record.until = current.now.addingTimeInterval(DeployHoldRecord.defaultDuration)
            }
            try store.add(record) { DeployHolds.ended($0, facts: current) }
            var ends: [String] = []
            if record.waitID != nil { ends.append("when that wait ends") }
            if let lease = record.lease { ends.append("when the \(lease) lease is released") }
            if let until = record.until { ends.append("at \(HomeUpcoming.clock(until))") }
            print("Holding deploys for “\(record.title)” (hold:\(record.id.uuidString)); it ends \(ends.joined(separator: " or ")).")
            return 0
        case "release":
            guard words.count == 2 else { throw Failure(message: deployHoldUsage, code: 2) }
            let id = words[1].replacingOccurrences(of: "hold:", with: "")
            guard let removed = try store.remove(id) else {
                throw Failure(message: "No saved hold \(words[1]). Holds from a wait or a lease end with it.", code: 1)
            }
            print("Released “\(removed.title)”.")
            return 0
        case "help", "--help", "-h":
            print(deployHoldUsage)
            return 0
        default:
            throw Failure(message: deployHoldUsage, code: 2)
        }
    }
}
