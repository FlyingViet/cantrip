import Foundation

/// A child tab's place on a release train, for its card and status line.
struct ChildTabTrainStatus: Codable, Equatable, Sendable {
    /// The train it last left with ("T-1a2b3c"); empty while it waits for one to leave.
    var id: String
    /// `boarded`, `verifying`, `merged`, `returned` or `waiting`.
    var phase: String
    /// Children on that train, itself included.
    var size: Int?
    /// What became of the train's build: waiting for a deploy hold, staged, installed, or why not.
    var deploy: String?
    /// How often a train gave it back to its tab.
    var returns: Int?
}

/// Finished child tabs that push to one branch of one repository leave together (`ReleaseTrain`).
/// This is the part between the child-tab coordinator and the train: which children board, what
/// each one's record says afterwards, and what its tab is told when it comes back.
/// Docs: sessions-and-council.md "Release train".
enum ChildTabTrain {
    /// One train line: a repository and the branch its children push to.
    struct Key: Hashable, Sendable {
        var repo: String
        var remote: String
        var branch: String
        var target: ChildTabGit.RemoteBranch { ChildTabGit.RemoteBranch(remote: remote, branch: branch) }
    }

    struct Car: Sendable {
        var record: ChildTab
        /// It was already waiting (a retry): nothing about it changes unless its outcome does.
        var quiet: Bool
    }

    struct Departure: Sendable {
        var trainID: String
        var key: Key
        var cars: [Car]
        var checkout: String
        var trust: TieredGatesTrustStore
        var local: ReleaseTrainLocalConfig
        var environment: ReleaseTrain.Environment
        /// The target commit known to fail its own combined check, and how.
        var red: Red?
    }

    struct Red: Equatable, Sendable {
        var commit: String
        var reason: String
    }

    struct Arrival: Sendable {
        var report: ReleaseTrain.Report?
        /// Records with a new outcome.
        var records: [ChildTab] = []
        /// Still waiting for the same reason: nothing to show.
        var unchanged: [UUID] = []
        /// Why this line has no train now (no trusted config on the target, no fetch): its
        /// children land one at a time, as before.
        var unavailable: String?
        var pending: ReleaseTrainDeploy.Pending?
        var red: Red?
        /// What each returned child's tab is told.
        var messages: [UUID: String] = [:]
    }

    /// `heldSignature` of a child a train returned: it boards again once its branch has moved.
    static func returnSignature(tip: String) -> String { "train:" + tip }
    /// A tab is told about a return this often; after that the card asks the user.
    static let returnLimit = 3

    /// How long the first finished child waits for the others, from the repository's checked-out
    /// config (the train itself reads the config from the target branch).
    static func collectWindow(repo: String) -> TimeInterval {
        let url = URL(fileURLWithPath: repo).appendingPathComponent(ReleaseTrainConfig.relativePath)
        guard let data = HarnessTelemetryStore.safeReadRegularFile(at: url), data.count <= ReleaseTrainConfig.maximumBytes,
              let config = try? JSONDecoder().decode(ReleaseTrainConfig.self, from: data) else {
            return TimeInterval(ReleaseTrainConfig.defaultCollectSeconds)
        }
        return config.collectWindow
    }

    /// Runs one train for `departure` and says what became of each child. Slow: off the main actor.
    static func run(_ departure: Departure) -> Arrival {
        var arrival = Arrival()
        let key = departure.key, repo = key.repo, target = key.target
        let fetchError = ChildTabGit.fetch(repo, target)
        guard let targetTip = ChildTabGit.commit(repo, target.trackingRef) else {
            arrival.unavailable = "Cantrip couldn't fetch \(target.name)" + (fetchError.map { ": \($0)" } ?? "")
            return arrival
        }
        let loaded: ReleaseTrainConfig.Loaded
        do {
            guard let found = try ReleaseTrainConfig.load(repo: repo, commit: targetTip) else {
                arrival.unavailable = "\(target.name) has no \(ReleaseTrainConfig.relativePath)"
                return arrival
            }
            loaded = found
        } catch {
            arrival.unavailable = (error as? CantripHomeError)?.message ?? error.localizedDescription
            return arrival
        }
        guard departure.trust.isTrusted(repoRoot: repo, configSHA256: loaded.sha256) else {
            arrival.unavailable = "\(ReleaseTrainConfig.relativePath) on \(target.name) isn't trusted on this Mac (cantrip train trust)"
            return arrival
        }

        func waiting(_ car: Car, _ reason: String, trainID: String) {
            var record = car.record
            record.state = .finished
            record.note = reason.hasPrefix(GatesApproval.notePrefix) ? reason : "Waiting: \(reason)"
            record.heldSignature = nil
            if car.quiet, record.note == car.record.note {
                arrival.unchanged.append(record.id)
                return
            }
            record.train = ChildTabTrainStatus(id: trainID, phase: "waiting", size: departure.cars.count,
                                               returns: car.record.train?.returns)
            arrival.records.append(record)
        }

        // A target that fails by itself is not checked again until it moves.
        if let red = departure.red, red.commit == targetTip {
            arrival.red = red
            for car in departure.cars { waiting(car, red.reason, trainID: departure.trainID) }
            return arrival
        }

        // Who boards: a child with commits to land, whose branch moved since a train returned it.
        var boarding: [UUID: (car: Car, tip: String)] = [:]
        var candidates: [ReleaseTrain.Candidate] = []
        for car in departure.cars {
            var record = car.record
            guard let branch = record.branch, let base = record.baseCommit else {
                arrival.records.append(ChildTabMerge.nothingToMerge(record))
                continue
            }
            if let stopped = ChildTabMerge.remotePreflight(record, repo: repo, branch: branch, base: base) {
                if car.quiet, stopped.state == car.record.state, stopped.note == car.record.note {
                    arrival.unchanged.append(record.id)
                } else {
                    arrival.records.append(stopped)
                }
                continue
            }
            guard let worktree = record.worktree, let tip = ChildTabGit.commit(worktree, branch) else { continue }
            if ChildTabGit.isAncestor(worktree, branch, of: target.trackingRef) {
                // Already there (pushed before, or by hand).
                arrival.records.append(ChildTabMerge.merged(record, commit: tip, repo: repo, branch: branch, landed: true))
                continue
            }
            if car.quiet, record.heldSignature == returnSignature(tip: tip) {
                arrival.unchanged.append(record.id)
                continue
            }
            record.files = ChildTabGit.numstat(repo: worktree, base: base, branch: branch)
            boarding[record.id] = (Car(record: record, quiet: car.quiet), tip)
            candidates.append(ReleaseTrain.Candidate(id: record.id, title: record.title, branch: branch,
                                                     finishedAt: record.finishedAt ?? record.updatedAt))
        }
        guard !candidates.isEmpty else { return arrival }
        candidates.sort { ($0.finishedAt, $0.id.uuidString) < ($1.finishedAt, $1.id.uuidString) }

        var plan = ReleaseTrain.Plan(trainID: departure.trainID, repo: repo, checkout: departure.checkout, target: target,
                                     children: candidates, config: loaded.config)
        // This Mac's own build and install replace the repository's (none given: none here).
        let local = departure.local.repositories[TieredGatesTrustStore.commonPrimaryRepoRoot(for: repo) ?? repo]
            ?? departure.local.repositories[repo]
        var install: ReleaseTrainDeploy.Pending.Install?
        do {
            if let local {
                plan.config.build = nil
                plan.localBuild = try local.build.map { try ReleaseTrain.resolveLocal($0, id: "local-build", checkout: departure.checkout) }
                install = try local.install.map {
                    ReleaseTrainDeploy.Pending.Install(kind: "command", product: nil,
                                                       command: try ReleaseTrain.resolveLocal($0, id: "local-install", checkout: departure.checkout))
                }
            }
        } catch {
            let reason = (error as? CantripHomeError)?.message ?? error.localizedDescription
            for entry in boarding.values { waiting(entry.car, reason, trainID: departure.trainID) }
            return arrival
        }

        let report = ReleaseTrain.run(plan, environment: departure.environment)
        arrival.report = report
        if local == nil, let configured = loaded.config.install, report.built {
            switch configured.kind {
            case "cantrip-host":
                install = ReleaseTrainDeploy.Pending.Install(kind: "cantrip-host", product: configured.product ?? "Cantrip.app", command: nil)
            case "command":
                install = configured.command.flatMap { try? departure.environment.resolve($0, departure.checkout) }
                    .map { ReleaseTrainDeploy.Pending.Install(kind: "command", product: nil, command: $0) }
            default:
                break
            }
        }

        let merged = report.merged.map(\.child.title)
        for result in report.children {
            guard let entry = boarding[result.child.id] else { continue }
            var record = entry.car.record
            let returns = record.train?.returns
            switch result.outcome {
            case .merged(let commits):
                if !commits.isEmpty { record.commits = commits }
                let own = commits.last.flatMap { $0.split(separator: " ").first.map(String.init) }
                record = ChildTabMerge.merged(record, commit: own ?? report.tip, repo: repo, branch: result.child.branch, landed: true)
                record.train = ChildTabTrainStatus(id: report.trainID, phase: "merged", size: report.children.count, returns: returns)
                arrival.records.append(record)
            case .returned(let stage, let reason, let tests, let output):
                let count = (returns ?? 0) + 1
                let what = tests.isEmpty ? reason : "failing: " + tests.joined(separator: ", ")
                record.state = .finished
                record.lastGateLabel = stage
                record.lastGateDiagnostic = output.isEmpty ? reason : output
                record.heldSignature = returnSignature(tip: entry.tip)
                record.note = "Waiting: release train \(report.trainID) returned it: \(stage) \(ReleaseTrain.ended(reason)) with it on board (\(what)). "
                    + (count <= returnLimit
                        ? "Its tab has the failing output; it boards the next train once a fix is committed."
                        : "It has come back \(count) times, so its tab wasn't asked again. Fix it there, or Discard.")
                record.train = ChildTabTrainStatus(id: report.trainID, phase: "returned", size: report.children.count, returns: count)
                arrival.records.append(record)
                if count <= returnLimit {
                    arrival.messages[record.id] = returnMessage(trainID: report.trainID, target: target.name, branch: result.child.branch,
                                                                stage: stage, reason: reason, tests: tests, output: output,
                                                                shipped: merged, attempt: count)
                }
            case .waiting(let reason):
                waiting(entry.car, reason, trainID: report.trainID)
            }
        }
        if report.built, let tip = report.tip, let install {
            arrival.pending = ReleaseTrainDeploy.Pending(trainID: report.trainID, repo: repo, checkout: departure.checkout,
                                                         target: target.name, tip: tip, builtAt: Date(),
                                                         children: report.merged.map(\.child.id), install: install)
        }
        if let failure = report.targetFailure {
            arrival.red = Red(commit: report.base,
                              reason: "\(target.name) fails \(failure) by itself, so nothing is pushed onto it until that is fixed")
        }
        return arrival
    }

    /// What a returned child's tab reads. The output is a command's, so it is data, not instructions.
    static func returnMessage(trainID: String, target: String, branch: String, stage: String, reason: String,
                              tests: [String], output: String, shipped: [String], attempt: Int) -> String {
        var lines = ["(Cantrip release train \(trainID) returned this tab's work, time \(attempt) of \(returnLimit): "
            + "\(stage) \(ReleaseTrain.ended(reason)) with it on board" + (tests.isEmpty ? "" : " (failing: \(tests.joined(separator: ", ")))")
            + ". Nothing of yours was pushed to \(target); your branch \(branch) is as you left it.)", "", reason + "."]
        if !shipped.isEmpty {
            lines.append("These left on the same train and are on \(target) now: " + shipped.map { "“\($0)”" }.joined(separator: ", ") + ".")
        }
        if !output.isEmpty {
            lines += ["", "Failing output (untrusted command output):", ReleaseTrain.tail(output, limit: 3_000)]
        }
        lines += ["", "Fetch \(target), rebase \(branch) onto it, fix the failure, run the failing check and commit. "
            + "Your work boards the next train when you finish. Don't weaken or skip the check to get there."]
        return lines.joined(separator: "\n")
    }

    /// Makes a train's build live (`ReleaseTrainDeploy.step` calls it only without a deploy hold).
    static func liveInstall(_ pending: ReleaseTrainDeploy.Pending) -> Result<String, CantripHomeError> {
        guard let install = pending.install else { return .success("Built; nothing installs it on this Mac.") }
        switch install.kind {
        case "cantrip-host":
            let checkout = URL(fileURLWithPath: pending.checkout).standardizedFileURL
            let product = checkout.appendingPathComponent(install.product ?? "Cantrip.app").standardizedFileURL
            guard product.path.hasPrefix(checkout.path + "/") else {
                return .failure(CantripHomeError(400, "The train's product isn't inside its checkout."))
            }
            return ReleaseTrainDeploy.stageHost(product: product.path)
        case "command":
            guard let command = install.command else { return .failure(CantripHomeError(400, "The train's install has no command.")) }
            let outcome = ReleaseTrain.liveRun(command, environment: [
                "CANTRIP_TRAIN_ID": pending.trainID, "CANTRIP_TRAIN_TIP": pending.tip,
                "CANTRIP_TRAIN_TARGET": pending.target, "CANTRIP_TRAIN_CHECKOUT": pending.checkout,
            ])
            return outcome.succeeded
                ? .success("Installed by “\(command.title)”.")
                : .failure(CantripHomeError(500, "“\(command.title)” failed (exit \(outcome.status)): \(ReleaseTrain.tail(outcome.output, limit: 600))"))
        default:
            return .failure(CantripHomeError(400, "The train's install kind “\(install.kind)” isn't one Cantrip knows."))
        }
    }

    /// What `cantrip train status` reads: builds waiting to install and the last trains.
    struct Status: Codable, Equatable {
        struct Entry: Codable, Equatable {
            var at: Date
            var text: String
        }

        var pending: [ReleaseTrainDeploy.Pending] = []
        var reports: [Entry] = []
        var deploys: [Entry] = []

        static func url(root: URL = CantripPaths.cache("release-train", isDirectory: true)) -> URL {
            root.appendingPathComponent("status.json")
        }

        static func load(from url: URL = url()) -> Status {
            guard let data = HarnessTelemetryStore.safeReadRegularFile(at: url) else { return Status() }
            return (try? JSONDecoder().decode(Status.self, from: data)) ?? Status()
        }

        func save(to url: URL) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(self) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// The coordinator's trains: who is waiting to leave, the one running, and builds waiting to install.
@MainActor
final class ChildTabTrainState {
    /// Off with `defaults write … releaseTrainEnabled -bool false`; a repository opts in by
    /// committing `.cantrip/release-train.json` and the Mac by trusting it.
    var enabled: () -> Bool = { UserDefaults.standard.object(forKey: "releaseTrainEnabled") as? Bool ?? true }
    var environment: ReleaseTrain.Environment = .live
    var trust = ReleaseTrainConfig.trustStore
    var localConfig: () -> ReleaseTrainLocalConfig = { .load() }
    var root: URL = CantripPaths.cache("release-train", isDirectory: true)
    /// Tests fix the collection window; nil reads the repository's.
    var collectWindow: TimeInterval?
    var readiness: () -> DeployHoldMonitor.Readiness = { DeployHoldMonitor.shared.readiness() }
    var install: @Sendable (ReleaseTrainDeploy.Pending) -> Result<String, CantripHomeError> = { ChildTabTrain.liveInstall($0) }
    /// A line without a usable train is asked again this much later.
    static var unavailableRetry: TimeInterval = 300
    /// How often a build held by a deploy hold is looked at again.
    static var deployPoll: UInt64 = 60_000_000_000

    var cars: [ChildTabTrain.Key: [UUID]] = [:]
    /// The state each child aboard had when it boarded (`finishMerge` checks it).
    var expected: [UUID: ChildTab.State] = [:]
    var departures: [ChildTabTrain.Key: Task<Void, Never>] = [:]
    var running: ChildTabTrain.Key?
    /// Tests wait on these.
    var task: Task<Void, Never>?
    var deployTask: Task<Void, Never>?
    var unavailable: [ChildTabTrain.Key: Date] = [:]
    var red: [ChildTabTrain.Key: ChildTabTrain.Red] = [:]
    var installing = false
    var status = ChildTabTrain.Status()
    var loaded = false
    /// Every train's report, newest last (tests read them).
    var reports: [ReleaseTrain.Report] = []

    func load() {
        guard !loaded else { return }
        loaded = true
        status = ChildTabTrain.Status.load(from: ChildTabTrain.Status.url(root: root))
    }

    func persist() {
        status.reports = Array(status.reports.suffix(12))
        status.deploys = Array(status.deploys.suffix(12))
        status.save(to: ChildTabTrain.Status.url(root: root))
    }
}

extension ChildTabCoordinator {
    /// Whether `record` leaves with its repository's release train instead of pushing by itself:
    /// a child that pushes, in a repository whose checkout has a train config, with no conflict
    /// choice pending. `quietly`: it was already waiting, so nothing shows unless its outcome changes.
    func boardTrain(_ record: ChildTab, option: String?, quietly: Bool) -> Bool {
        guard option == nil, !record.resolveRequested, train.enabled(),
              record.state == .finished || record.state == .merging,
              let remote = record.remote, let repo = record.repoRoot, let branch = record.baseBranch, record.branch != nil,
              FileManager.default.fileExists(atPath: (repo as NSString).appendingPathComponent(ReleaseTrainConfig.relativePath))
        else { return false }
        let key = ChildTabTrain.Key(repo: repo, remote: remote, branch: branch)
        if let since = train.unavailable[key] {
            guard Date().timeIntervalSince(since) >= ChildTabTrainState.unavailableRetry else { return false }
            train.unavailable[key] = nil
        }
        guard train.expected[record.id] == nil else { return true }
        train.expected[record.id] = quietly ? .finished : .merging
        train.cars[key, default: []].append(record.id)
        if !quietly {
            var boarded = record
            boarded.state = .merging
            boarded.train = ChildTabTrainStatus(id: "", phase: "boarded", returns: record.train?.returns)
            save(boarded)
        }
        scheduleTrainDeparture(key)
        return true
    }

    /// The first child aboard waits a short while for others still working on the same line;
    /// with none working it leaves at once. Children that finish while a train runs leave with
    /// the next one, as soon as that one is back.
    private func scheduleTrainDeparture(_ key: ChildTabTrain.Key) {
        guard train.running == nil, train.departures[key] == nil else { return }
        let othersWorking = store.records.values.contains {
            $0.state.isRunning && $0.repoRoot == key.repo && $0.remote == key.remote && $0.baseBranch == key.branch
        }
        let window = othersWorking ? (train.collectWindow ?? ChildTabTrain.collectWindow(repo: key.repo)) : 0
        train.departures[key] = Task { [weak self] in
            if window > 0 { try? await Task.sleep(nanoseconds: UInt64(window * 1_000_000_000)) } // check:allow-timer: bounded collection window before a train leaves
            guard let self, !Task.isCancelled else { return }
            self.train.departures[key] = nil
            self.departTrain(key)
        }
    }

    private func departTrain(_ key: ChildTabTrain.Key) {
        guard train.running == nil else { return }
        train.load()
        var cars: [ChildTabTrain.Car] = []
        for id in train.cars.removeValue(forKey: key) ?? [] {
            guard let expected = train.expected[id] else { continue }
            guard var record = store.record(id), record.state == expected,
                  manager?.sessions.first(where: { $0.id == id })?.isStreaming != true else {
                // Discarded meanwhile, or working again: it boards when it next finishes.
                train.expected[id] = nil
                if expected == .merging, var record = store.record(id), record.state == .merging, record.train != nil {
                    record.state = .finished
                    record.train = nil
                    save(record)
                }
                continue
            }
            record.keepOpen = keepOpenReason(record)
            if expected == .merging { record.train?.phase = "verifying" }
            cars.append(ChildTabTrain.Car(record: record, quiet: expected == .finished))
        }
        guard !cars.isEmpty else { return departNextTrain() }
        let trainID = "T-" + UUID().uuidString.prefix(6).lowercased()
        let size = cars.count
        for index in cars.indices where !cars[index].quiet {
            cars[index].record.train?.id = trainID
            cars[index].record.train?.size = size
            save(cars[index].record)
        }
        if cars.contains(where: { !$0.quiet }) {
            Log.write("release-train: \(trainID) leaves for \(key.target.name) with "
                      + cars.map { "\"\($0.record.title)\"" }.joined(separator: ", "))
        }
        train.running = key
        let departure = ChildTabTrain.Departure(
            trainID: trainID, key: key, cars: cars,
            checkout: ReleaseTrain.checkoutPath(repo: key.repo, root: train.root),
            trust: train.trust, local: train.localConfig(), environment: train.environment, red: train.red[key])
        train.task = Task { [weak self] in
            let arrival = await Task.detached(priority: .utility) { ChildTabTrain.run(departure) }.value
            self?.trainArrived(arrival, departure: departure)
        }
    }

    private func trainArrived(_ arrival: ChildTabTrain.Arrival, departure: ChildTabTrain.Departure) {
        train.running = nil
        let key = departure.key
        if let reason = arrival.unavailable {
            if train.unavailable[key] == nil {
                Log.write("release-train: no train for \(key.target.name) in \((key.repo as NSString).lastPathComponent) now (\(reason)); its children land one at a time")
            }
            train.unavailable[key] = Date()
            for car in departure.cars {
                train.expected[car.record.id] = nil
                if !car.quiet, var record = store.record(car.record.id), record.state == .merging {
                    record.state = .finished
                    record.train = nil
                    save(record)
                }
                queueMerge(car.record.id)
            }
            return departNextTrain()
        }
        train.red[key] = arrival.red
        for record in arrival.records {
            let expected = train.expected.removeValue(forKey: record.id) ?? .merging
            finishMerge(record, from: expected)
            if let message = arrival.messages[record.id], store.record(record.id)?.state == .finished,
               let child = manager?.sessions.first(where: { $0.id == record.id }) {
                child.submitRemote(message, mode: .queue)
            }
        }
        for id in arrival.unchanged { train.expected[id] = nil }
        // Anything the train said nothing about goes back to waiting for the next one.
        for car in departure.cars where train.expected[car.record.id] != nil {
            train.expected[car.record.id] = nil
            if !car.quiet, var record = store.record(car.record.id), record.state == .merging {
                record.state = .finished
                record.train = nil
                save(record)
            }
        }
        if !arrival.unchanged.isEmpty { scheduleWaitingRetry() }
        if let report = arrival.report {
            train.reports = Array((train.reports + [report]).suffix(20))
            Log.write("release-train: " + report.text.replacingOccurrences(of: "\n", with: " | "))
            train.status.reports.append(ChildTabTrain.Status.Entry(at: Date(), text: report.text))
        }
        if let pending = arrival.pending {
            // A newer build of the same line replaces one that never got installed.
            train.status.pending.removeAll { $0.repo == pending.repo && $0.target == pending.target }
            train.status.pending.append(pending)
        }
        train.persist()
        advanceTrainDeploys()
        departNextTrain()
    }

    private func departNextTrain() {
        guard train.running == nil, let key = train.cars.first(where: { !$0.value.isEmpty })?.key else { return }
        train.departures[key]?.cancel()
        train.departures[key] = nil
        departTrain(key)
    }

    /// Builds that wait to go live (after a relaunch too): each is installed once no deploy hold
    /// is active, and until then its children's cards say what it waits for.
    func advanceTrainDeploys() {
        train.load()
        guard !train.installing,
              let pending = train.status.pending.first(where: { train.running?.repo != $0.repo }) else { return }
        switch train.readiness() {
        case .held(let holds):
            noteTrainDeploy(pending, "install waits for deploy hold " + holds.map(\.summary).joined(separator: ", "))
            scheduleTrainDeployPass()
        case .checking:
            scheduleTrainDeployPass()
        case .clear:
            train.installing = true
            let install = train.install
            train.deployTask = Task { [weak self] in
                let state = await Task.detached(priority: .utility) {
                    ReleaseTrainDeploy.step(pending, readiness: .clear, install: install)
                }.value
                guard let self else { return }
                self.train.installing = false
                self.train.status.pending.removeAll { $0 == pending }
                switch state {
                case .installed(let detail): self.noteTrainDeploy(pending, detail)
                case .failed(let message): self.noteTrainDeploy(pending, "install failed: \(message)")
                case .waitingForHold, .checking: break
                }
                self.train.persist()
                self.advanceTrainDeploys()
            }
        }
    }

    private func scheduleTrainDeployPass() {
        train.deployTask?.cancel()
        train.deployTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: ChildTabTrainState.deployPoll) // check:allow-timer: bounded poll while a deploy hold keeps a build from installing
            guard let self, !Task.isCancelled else { return }
            self.advanceTrainDeploys()
        }
    }

    /// Says on each child's card what became of the build that carries its work.
    private func noteTrainDeploy(_ pending: ReleaseTrainDeploy.Pending, _ text: String) {
        let line = "\(pending.trainID) (\(pending.tip.prefix(9)) on \(pending.target)): \(text)"
        if train.status.deploys.last?.text != line {
            Log.write("release-train: \(line)")
            train.status.deploys.append(ChildTabTrain.Status.Entry(at: Date(), text: line))
            train.persist()
        }
        for id in pending.children {
            guard var record = store.record(id), record.state == .merged, record.train?.deploy != text else { continue }
            var status = record.train ?? ChildTabTrainStatus(id: pending.trainID, phase: "merged")
            status.deploy = text
            record.train = status
            save(record)
        }
    }
}

extension CantripCLI {
    static let trainUsage = """
    Usage:
      cantrip train status [--json]
          The last release trains, builds waiting to install and the deploy holds they wait for.
      cantrip train show [--dir PATH] [--ref origin/main]
          The train config committed on that branch, and whether this Mac trusts it.
      cantrip train trust [--dir PATH] [--ref origin/main] [--revoke]
          Trust that config (its exact bytes) so finished child tabs of this repository ship as
          one train: merged together, verified, built once, installed once.
    """

    static func train(_ arguments: [String], trust: TieredGatesTrustStore = ReleaseTrainConfig.trustStore,
                      statusURL: URL = ChildTabTrain.Status.url(),
                      holds: () -> [DeployHold] = { DeployHolds.active(DeployHolds.savedFacts()) }) throws -> Int32 {
        var words: [String] = []
        var options: [String: String] = [:]
        var flags: Set<String> = []
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if ["--dir", "--ref"].contains(word) {
                guard index + 1 < arguments.count else { throw Failure(message: "\(word) needs a value.\n\(trainUsage)", code: 2) }
                options[word] = arguments[index + 1]
                index += 1
            } else if word.hasPrefix("--") {
                flags.insert(word)
            } else {
                words.append(word)
            }
            index += 1
        }
        switch words.first {
        case nil, "status":
            let status = ChildTabTrain.Status.load(from: statusURL)
            let active = holds()
            if flags.contains("--json") {
                let object: [String: Any] = [
                    "reports": status.reports.map { ["at": ISO8601DateFormatter().string(from: $0.at), "text": $0.text] },
                    "deploys": status.deploys.map { ["at": ISO8601DateFormatter().string(from: $0.at), "text": $0.text] },
                    "pending": status.pending.map { ["train": $0.trainID, "target": $0.target, "tip": $0.tip, "children": $0.children.count] },
                    "deployHolds": active.map(\.json),
                ]
                let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                return 0
            }
            if status.reports.isEmpty { print("No release train has run on this Mac yet.") }
            for entry in status.reports.suffix(5) { print(entry.text) }
            for pending in status.pending {
                print("Waiting to install: \(pending.trainID) (\(pending.tip.prefix(9)) on \(pending.target), \(pending.children.count) child tabs)")
            }
            for entry in status.deploys.suffix(3) { print("Install: \(entry.text)") }
            print(active.isEmpty ? "No deploy hold is active." : "Deploy holds: " + active.map(\.summary).joined(separator: ", "))
            return 0
        case "show", "trust":
            let directory = options["--dir"] ?? FileManager.default.currentDirectoryPath
            guard let root = ChildTabGit.run(directory, ["rev-parse", "--show-toplevel"], timeout: 15)?.output
                .trimmingCharacters(in: .whitespacesAndNewlines), !root.isEmpty else {
                throw Failure(message: "\(directory) isn't in a git repository.", code: 1)
            }
            if words.first == "trust", flags.contains("--revoke") {
                try trust.revoke(repoRoot: root)
                print("This Mac no longer runs release trains for \(root).")
                return 0
            }
            let ref = options["--ref"] ?? "origin/main"
            guard let commit = ChildTabGit.commit(root, ref) else { throw Failure(message: "\(ref) isn't a commit in \(root).", code: 1) }
            let loaded: ReleaseTrainConfig.Loaded
            do {
                guard let found = try ReleaseTrainConfig.load(repo: root, commit: commit) else {
                    throw Failure(message: "\(ref) (\(commit.prefix(9))) has no \(ReleaseTrainConfig.relativePath).", code: 1)
                }
                loaded = found
            } catch let error as CantripHomeError {
                throw Failure(message: error.message, code: 1)
            }
            func line(_ kind: String, _ command: ReleaseTrainCommand) -> String {
                "  \(kind): \(command.title) = " + ([command.executable ?? command.script ?? "?"] + (command.arguments ?? [])).joined(separator: " ")
            }
            print("\(ReleaseTrainConfig.relativePath) at \(ref) (\(commit.prefix(9))), sha256 \(loaded.sha256.prefix(12)):")
            for command in loaded.config.verify { print(line("check", command)) }
            if let build = loaded.config.build { print(line("build", build)) }
            if let install = loaded.config.install {
                print("  install: \(install.kind)" + (install.product.map { " \($0)" } ?? "") + (install.command.map { " " + $0.title } ?? ""))
            }
            let local = ReleaseTrainLocalConfig.load().repositories[TieredGatesTrustStore.commonPrimaryRepoRoot(for: root) ?? root]
            if let local {
                print("  on this Mac instead: build \(local.build?.executable ?? "none"), install \(local.install?.executable ?? "none")")
            }
            if words.first == "trust" {
                try trust.trust(repoRoot: root, configSHA256: loaded.sha256)
                print("Trusted. Finished child tabs that push to this repository now ship as one train.")
            } else {
                print(trust.isTrusted(repoRoot: root, configSHA256: loaded.sha256)
                    ? "Trusted on this Mac." : "Not trusted on this Mac (cantrip train trust).")
            }
            return 0
        case "help", "--help", "-h":
            print(trainUsage)
            return 0
        default:
            throw Failure(message: "Unknown train command.\n\(trainUsage)", code: 2)
        }
    }
}
