import CryptoKit
import Foundation

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - `.cantrip/release-train.json`

/// One command of a release train: structured argv like a gate's (`TieredCommandGate`), never a
/// shell string. `executable` is an allowlisted verification tool, `script` a file in the repository.
struct ReleaseTrainCommand: Codable, Equatable, Sendable, Identifiable {
    let id: String
    var label: String?
    var executable: String?
    var script: String?
    var arguments: [String]?
    /// Repository-relative working directory (default: its root).
    var cwd: String?
    var timeoutSeconds: Int?
    /// It compiles: it takes a build slot first (`BuildQueue`), so the Mac's compile cap holds.
    var build: Bool?

    var title: String { label?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? id }
    var timeout: TimeInterval { TimeInterval(min(max(timeoutSeconds ?? 900, 1), 3 * 3_600)) }

    /// The same command as a gate, for the gate engine's allowlist and containment checks.
    var asGate: TieredCommandGate {
        TieredCommandGate(id: id, label: title, paths: ["**"], executable: executable, script: script,
                          arguments: arguments, cwd: cwd, cacheable: false)
    }
}

/// How a repository's finished child tabs ship together (`ReleaseTrain`). Read from the branch the
/// train lands on, never from a child's changes, and run only once it is trusted
/// (`cantrip train trust`): until then children land one at a time as before.
struct ReleaseTrainConfig: Codable, Equatable, Sendable {
    static let relativePath = ".cantrip/release-train.json"
    static let maximumBytes = 32_768
    static let defaultCollectSeconds = 120

    /// How the one build goes live.
    struct Install: Codable, Equatable, Sendable {
        /// `cantrip-host`: stage `product` beside the running Cantrip.app; the engine installs it
        /// once nothing is running. `command`: run `command` in the train's checkout.
        var kind: String
        /// The built app, relative to the checkout (`cantrip-host`).
        var product: String?
        var command: ReleaseTrainCommand?
    }

    var version = 1
    /// The combined checks, run once on the whole train before anything is pushed.
    var verify: [ReleaseTrainCommand] = []
    /// The one build, after `verify` passed.
    var build: ReleaseTrainCommand?
    var install: Install?
    /// How long the first finished child waits for others still running (0: leaves at once).
    var collectSeconds: Int?

    private enum CodingKeys: String, CodingKey { case version, verify, build, install, collectSeconds }

    init(verify: [ReleaseTrainCommand] = [], build: ReleaseTrainCommand? = nil, install: Install? = nil,
         collectSeconds: Int? = nil) {
        self.verify = verify
        self.build = build
        self.install = install
        self.collectSeconds = collectSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        verify = try container.decodeIfPresent([ReleaseTrainCommand].self, forKey: .verify) ?? []
        build = try container.decodeIfPresent(ReleaseTrainCommand.self, forKey: .build)
        install = try container.decodeIfPresent(Install.self, forKey: .install)
        collectSeconds = try container.decodeIfPresent(Int.self, forKey: .collectSeconds)
    }

    var collectWindow: TimeInterval {
        TimeInterval(min(max(collectSeconds ?? Self.defaultCollectSeconds, 0), 900))
    }

    struct Loaded: Equatable, Sendable {
        var config: ReleaseTrainConfig
        var sha256: String
    }

    /// The config as committed at `commit` in `repo` (nil: the repository has none there).
    static func load(repo: String, commit: String) throws -> Loaded? {
        guard let result = ChildTabGit.run(repo, ["show", "\(commit):\(relativePath)"], timeout: 15), result.succeeded else {
            return nil
        }
        let data = Data(result.output.utf8)
        guard data.count <= maximumBytes else {
            throw CantripHomeError(400, "\(relativePath) is larger than \(maximumBytes) bytes.")
        }
        do {
            let config = try JSONDecoder().decode(ReleaseTrainConfig.self, from: data)
            let ids = ([config.build].compactMap { $0 } + config.verify + [config.install?.command].compactMap { $0 }).map(\.id)
            guard Set(ids).count == ids.count, ids.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
                throw CantripHomeError(400, "\(relativePath): every command needs its own short id.")
            }
            return Loaded(config: config, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        } catch let error as CantripHomeError {
            throw error
        } catch {
            throw CantripHomeError(400, "\(relativePath) isn't valid: \(error.localizedDescription)")
        }
    }

    /// Hash-pinned trust per repository, like gates: `~/Library/Application Support/Cantrip/release-train-trust.json`.
    static let trustStore = TieredGatesTrustStore(fileURL: CantripPaths.appSupport("release-train-trust.json"))
}

/// This Mac's own way to build and install a repository's train, when the repository's commands
/// aren't what ships here (a signed build made from another branch, say). Kept outside every
/// repository, in `~/Library/Application Support/Cantrip/release-train-local.json`, keyed by the
/// repository's path. Its commands are the user's own files, so they may be any executable.
struct ReleaseTrainLocalConfig: Codable, Equatable, Sendable {
    struct Command: Codable, Equatable, Sendable {
        var executable: String
        var arguments: [String]?
        var timeoutSeconds: Int?
        var label: String?
    }

    struct Repository: Codable, Equatable, Sendable {
        var build: Command?
        var install: Command?
    }

    var repositories: [String: Repository] = [:]

    static var fileURL: URL { CantripPaths.appSupport("release-train-local.json") }

    static func load(from url: URL = fileURL) -> ReleaseTrainLocalConfig {
        guard let data = HarnessTelemetryStore.safeReadRegularFile(at: url) else { return ReleaseTrainLocalConfig() }
        return (try? JSONDecoder().decode(ReleaseTrainLocalConfig.self, from: data)) ?? ReleaseTrainLocalConfig()
    }
}

// MARK: - The train

/// Ships finished child tabs together: applied in finish order onto one integration checkout,
/// each one verified as it boards (its own gate stamps are reused; a gate runs again only when its
/// inputs changed in combination), then one combined check and one build for the whole train. A
/// child that breaks the train is taken off with the failing output and the rest ship: one
/// fast-forward push, one build to install. Nothing is skipped to make a train pass.
/// Docs: sessions-and-council.md "Release train".
enum ReleaseTrain {
    struct Candidate: Equatable, Sendable {
        let id: UUID
        var title: String
        var branch: String
        var finishedAt: Date
    }

    /// What its gates said about the integration checkout after one more child boarded.
    struct GateOutcome: Equatable, Sendable {
        enum Verdict: Equatable, Sendable {
            case passed
            /// The repository has no gates.
            case none
            case failed(gate: String, output: String)
            /// Stopped at its time limit: not a pass, and it says nothing about the child.
            case timedOut(gate: String, detail: String)
            /// The gates couldn't judge it yet (a busy Mac, no Simulator): not a pass, not a failure.
            case deferred(String)
        }

        var verdict: Verdict
        /// Gates that ran now.
        var ran: [String] = []
        /// Gates whose earlier pass was kept: their inputs are byte-identical to a stamped run.
        var reused: [String] = []
    }

    struct ResolvedCommand: Codable, Equatable, Sendable {
        var id: String
        var title: String
        var executable: String
        var arguments: [String]
        var workdir: String
        var timeout: TimeInterval
        var takesBuildSlot: Bool
    }

    struct CommandOutcome: Equatable, Sendable {
        var status: Int32
        var output: String
        var timedOut = false
        var seconds: Double = 0
        var succeeded: Bool { status == 0 && !timedOut }
    }

    /// What the train needs from outside; tests replace each part.
    struct Environment: Sendable {
        /// Runs the repository's pre-merge gates on `checkout`, whose changes start at `base`.
        var gates: @Sendable (_ checkout: String, _ base: String) -> GateOutcome
        /// Checks a config command against the allowlist and the checkout, as a gate's would be.
        var resolve: @Sendable (_ command: ReleaseTrainCommand, _ checkout: String) throws -> ResolvedCommand
        var run: @Sendable (_ command: ResolvedCommand, _ environment: [String: String]) -> CommandOutcome
        var log: @Sendable (String) -> Void

        static let live = Environment(
            gates: { ReleaseTrain.liveGates(checkout: $0, base: $1) },
            resolve: { try ReleaseTrain.liveResolve($0, checkout: $1) },
            run: { ReleaseTrain.liveRun($0, environment: $1) },
            log: { Log.write("release-train: \($0)") }
        )
    }

    struct Plan: Sendable {
        var trainID: String
        /// The repository (any checkout of it): child branches are read from here.
        var repo: String
        /// The train's own checkout, made on first use and kept for its build caches.
        var checkout: String
        var target: ChildTabGit.RemoteBranch
        /// In finish order.
        var children: [Candidate]
        var config: ReleaseTrainConfig
        /// This Mac's own build, replacing `config.build` (`ReleaseTrainLocalConfig`).
        var localBuild: ResolvedCommand?
    }

    enum Outcome: Equatable, Sendable {
        /// On the target branch now, as these commits.
        case merged(commits: [String])
        /// Taken off the train: `stage` failed with it on board (`tests` names what failed).
        case returned(stage: String, reason: String, tests: [String], output: String)
        /// Not judged this time (a deferred gate, a target that moved or is failing by itself):
        /// it boards the next train.
        case waiting(String)
    }

    struct ChildResult: Equatable, Sendable {
        var child: Candidate
        var outcome: Outcome
        /// Gates that ran, and gates whose stamp was reused, when it boarded.
        var gatesRan: [String] = []
        var gatesReused: [String] = []
    }

    struct Report: Equatable, Sendable {
        var trainID: String
        var target: String
        var base: String
        /// The pushed tip (nil: nothing was pushed).
        var tip: String?
        var children: [ChildResult]
        /// How often each combined check ran (more than once only while finding a failing child).
        var verifyRuns = 0
        var buildRuns = 0
        /// The build made for `tip`, ready to install (`config.build` or this Mac's own).
        var built = false
        /// The target branch fails its own combined check before any child: nothing was pushed onto it.
        var targetFailure: String?
        var log: [String] = []

        var merged: [ChildResult] { children.filter { if case .merged = $0.outcome { return true } else { return false } } }
        var returned: [ChildResult] { children.filter { if case .returned = $0.outcome { return true } else { return false } } }

        /// The report as text: the log line, `cantrip train status` and the tests' output.
        var text: String {
            var lines = ["Train \(trainID) onto \(target) from \(base.prefix(9)): "
                + "\(merged.count) merged, \(returned.count) returned, \(children.count - merged.count - returned.count) waiting"
                + (tip.map { "; pushed \($0.prefix(9))" } ?? "; nothing pushed")]
            for result in children {
                let gates = "gates: \(result.gatesRan.isEmpty ? "none ran" : "ran " + result.gatesRan.joined(separator: ", "))"
                    + (result.gatesReused.isEmpty ? "" : "; reused stamps for " + result.gatesReused.joined(separator: ", "))
                switch result.outcome {
                case .merged(let commits):
                    lines.append("  merged   “\(result.child.title)” (\(commits.count) \(commits.count == 1 ? "commit" : "commits")) · \(gates)")
                case .returned(let stage, let reason, let tests, _):
                    lines.append("  returned “\(result.child.title)”: \(stage) \(ReleaseTrain.ended(reason)) · "
                                 + (tests.isEmpty ? reason : "failing: " + tests.joined(separator: ", ")) + " · \(gates)")
                case .waiting(let reason):
                    lines.append("  waiting  “\(result.child.title)”: \(reason)")
                }
            }
            lines.append("  combined checks: \(verifyRuns) \(verifyRuns == 1 ? "run" : "runs") · build invocations: \(buildRuns)"
                         + (built ? " · build ready to install" : ""))
            if let targetFailure { lines.append("  \(target) fails by itself: \(targetFailure)") }
            return lines.joined(separator: "\n")
        }
    }

    // MARK: Running one train

    /// Runs one train to its end. Synchronous and slow (gates, tests, a build): keep it off the main actor.
    static func run(_ plan: Plan, environment: Environment) -> Report {
        var report = Report(trainID: plan.trainID, target: plan.target.name, base: "", children: [])
        func log(_ line: String) {
            report.log.append(line)
            environment.log("\(plan.trainID): \(line)")
        }
        func everyone(_ reason: String) -> Report {
            report.children = plan.children.map { ChildResult(child: $0, outcome: .waiting(reason)) }
            log("stopped: \(reason)")
            return report
        }
        func git(_ arguments: [String], timeout: TimeInterval = 120) -> StorageUpkeep.Git.Result? {
            ChildTabGit.run(plan.checkout, arguments, timeout: timeout)
        }
        func head() -> String? { ChildTabGit.head(plan.checkout) }

        // 1. The train's checkout at the target's fetched tip.
        if let problem = prepareCheckout(plan) { return everyone(problem) }
        if let error = ChildTabGit.fetch(plan.checkout, plan.target), ChildTabGit.commit(plan.checkout, plan.target.trackingRef) == nil {
            return everyone("Cantrip couldn't fetch \(plan.target.name): \(error)")
        }
        guard let base = ChildTabGit.commit(plan.checkout, plan.target.trackingRef) else {
            return everyone("\(plan.target.name) isn't available")
        }
        report.base = base
        func reset(to commit: String) -> Bool {
            git(["checkout", "--quiet", "--detach", "--force", commit])?.succeeded == true
                && git(["reset", "--quiet", "--hard", commit])?.succeeded == true
                && git(["clean", "-fdq"])?.succeeded == true
        }
        guard reset(to: base) else { return everyone("the train's checkout \(plan.checkout) couldn't be reset to \(base.prefix(9))") }
        log("\(plan.children.count) \(plan.children.count == 1 ? "child" : "children") onto \(plan.target.name) at \(base.prefix(9)): "
            + plan.children.map { "“\($0.title)”" }.joined(separator: ", "))

        // 2. Each child boards in finish order and is verified as it does.
        struct Boarded {
            var child: Candidate
            var head: String
            var commits: [String]
            var ran: [String]
            var reused: [String]
        }
        var boarded: [Boarded] = []
        var results: [UUID: ChildResult] = [:]

        /// Applies `child` on the checkout's HEAD and runs the gates. Nil: it's on board.
        func board(_ child: Candidate) -> ChildResult? {
            guard let before = head() else { return ChildResult(child: child, outcome: .waiting("the train's checkout has no HEAD")) }
            guard let tip = ChildTabGit.commit(plan.repo, "refs/heads/\(child.branch)") else {
                return ChildResult(child: child, outcome: .returned(
                    stage: "apply", reason: "its branch \(child.branch) is gone", tests: [], output: ""))
            }
            if ChildTabGit.isAncestor(plan.checkout, tip, of: before) {
                boarded.append(Boarded(child: child, head: before, commits: [], ran: [], reused: []))
                return nil
            }
            guard let mergeBase = git(["merge-base", before, tip])?.output.nonEmpty else {
                return ChildResult(child: child, outcome: .returned(
                    stage: "apply", reason: "\(child.branch) shares no history with \(plan.target.name)", tests: [], output: ""))
            }
            let applied: StorageUpkeep.Git.Result?
            if mergeBase == before {
                // Already on top of the train: its commits keep their IDs.
                applied = git(["merge", "--quiet", "--ff-only", tip])
            } else {
                applied = git(["cherry-pick", "--allow-empty", "--keep-redundant-commits", "\(mergeBase)..\(tip)"], timeout: 300)
            }
            guard applied?.succeeded == true else {
                let conflicts = git(["diff", "--name-only", "--diff-filter=U"])?.output
                    .split(separator: "\n").map(String.init) ?? []
                let detail = ((applied?.error ?? "") + "\n" + (applied?.output ?? "")).trimmingCharacters(in: .whitespacesAndNewlines)
                _ = git(["cherry-pick", "--abort"])
                _ = reset(to: before)
                let earlier = boarded.map { "“\($0.child.title)”" }.joined(separator: ", ")
                let reason = conflicts.isEmpty
                    ? "git couldn't apply it: \(detail.prefix(200))"
                    : "it conflicts in \(ChildTabMerge.fileList(conflicts)) with \(earlier.isEmpty ? plan.target.name : "work already on this train (\(earlier))")"
                return ChildResult(child: child, outcome: .returned(stage: "apply", reason: reason, tests: [], output: String(detail.suffix(2_000))))
            }
            guard let after = head() else { return ChildResult(child: child, outcome: .waiting("the train's checkout lost its HEAD")) }
            let commits = ChildTabGit.commitLines(plan.checkout, base: before, branch: after, limit: ChildTabMerge.commitLimit)
            let gate = ProtectedFileApproval.$boardingChild.withValue(child.id) { environment.gates(plan.checkout, base) }
            switch gate.verdict {
            case .passed, .none:
                boarded.append(Boarded(child: child, head: after, commits: commits, ran: gate.ran, reused: gate.reused))
                log("“\(child.title)” boarded at \(after.prefix(9)): "
                    + (gate.verdict == .none ? "no gates" : "gates ran [\(gate.ran.joined(separator: ", "))], reused stamps [\(gate.reused.joined(separator: ", "))]"))
                return nil
            case .failed(let name, let output):
                _ = reset(to: before)
                let tests = failingTests(in: output)
                log("“\(child.title)” taken off: gate \(name) failed with it on board" + (tests.isEmpty ? "" : " (\(tests.joined(separator: ", ")))"))
                return ChildResult(child: child, outcome: .returned(
                    stage: "gate \(name)", reason: "its pre-merge gate \(name) fails on top of \(boarded.isEmpty ? plan.target.name : "the children ahead of it")",
                    tests: tests, output: tail(output)), gatesRan: gate.ran, gatesReused: gate.reused)
            case .timedOut(let name, let detail):
                _ = reset(to: before)
                log("“\(child.title)” taken off: gate \(name) timed out with it on board")
                return ChildResult(child: child, outcome: .returned(
                    stage: "gate \(name)", reason: timedOutReason + detail, tests: [], output: ""), gatesRan: gate.ran, gatesReused: gate.reused)
            case .deferred(let reason):
                _ = reset(to: before)
                log("“\(child.title)” waits for the next train: \(reason)")
                return ChildResult(child: child, outcome: .waiting(
                    reason.hasPrefix(GatesApproval.notePrefix) ? reason : "its gates couldn't finish (\(reason)); it boards the next train"),
                                   gatesRan: gate.ran, gatesReused: gate.reused)
            }
        }
        for child in plan.children {
            if let result = board(child) { results[child.id] = result }
        }

        // 3. One combined check and one build for the whole train; a failure is traced to the
        //    child that brought it in, which is taken off, and the rest are checked again.
        var stages: [(command: ResolvedCommand, isBuild: Bool)] = []
        do {
            for command in plan.config.verify { stages.append((try environment.resolve(command, plan.checkout), false)) }
            if let local = plan.localBuild {
                stages.append((local, true))
            } else if let build = plan.config.build {
                stages.append((try environment.resolve(build, plan.checkout), true))
            }
        } catch {
            let reason = "the train's commands aren't usable: \(error.localizedDescription)"
            for entry in boarded { results[entry.child.id] = ChildResult(child: entry.child, outcome: .waiting(reason), gatesRan: entry.ran, gatesReused: entry.reused) }
            report.children = plan.children.compactMap { results[$0.id] }
            _ = reset(to: base)
            log("stopped: \(reason)")
            return report
        }
        func commandEnvironment(tip: String) -> [String: String] {
            ["CANTRIP_TRAIN_ID": plan.trainID, "CANTRIP_TRAIN_BASE": base, "CANTRIP_TRAIN_TIP": tip,
             "CANTRIP_TRAIN_TARGET": plan.target.name, "CANTRIP_TRAIN_CHECKOUT": plan.checkout,
             "CANTRIP_CHECK_BASE": base]
        }
        func runStage(_ stage: (command: ResolvedCommand, isBuild: Bool), at tip: String) -> CommandOutcome {
            if stage.isBuild { report.buildRuns += 1 } else { report.verifyRuns += 1 }
            let outcome = environment.run(stage.command, commandEnvironment(tip: tip))
            log("\(stage.isBuild ? "build" : "check") “\(stage.command.title)” at \(tip.prefix(9)): "
                + (outcome.succeeded ? "passed" : outcome.timedOut ? "timed out" : "failed (exit \(outcome.status))")
                + " in \(Int(outcome.seconds.rounded())) s")
            return outcome
        }
        var built = false
        attempts: while !boarded.isEmpty {
            guard let tip = head() else { break }
            var failure: (stage: (command: ResolvedCommand, isBuild: Bool), outcome: CommandOutcome)?
            for stage in stages {
                let outcome = runStage(stage, at: tip)
                if !outcome.succeeded {
                    failure = (stage, outcome)
                    break
                }
                if stage.isBuild { built = true }
            }
            guard let failure else { break }
            built = false
            // Which child brought it in? heads[i] is the checkout after i children; heads[0] is the target.
            let heads = [base] + boarded.map(\.head)
            var good = 0, bad = boarded.count
            var probed: [Int: CommandOutcome] = [bad: failure.outcome]
            func fails(_ index: Int) -> Bool {
                if let known = probed[index] { return !known.succeeded }
                guard reset(to: heads[index]) else { return true }
                let outcome = runStage(failure.stage, at: heads[index])
                probed[index] = outcome
                return !outcome.succeeded
            }
            while bad - good > 1 {
                let middle = (good + bad) / 2
                if fails(middle) { bad = middle } else { good = middle }
            }
            if bad == 1, fails(0) {
                // The target fails by itself: no child is to blame, and nothing is pushed onto it.
                let tests = failingTests(in: probed[0]?.output ?? "")
                let what = "“\(failure.stage.command.title)”" + (tests.isEmpty ? "" : " (\(tests.joined(separator: ", ")))")
                report.targetFailure = what
                for entry in boarded {
                    results[entry.child.id] = ChildResult(
                        child: entry.child,
                        outcome: .waiting("\(plan.target.name) fails \(what) by itself, so nothing is pushed onto it until that is fixed"),
                        gatesRan: entry.ran, gatesReused: entry.reused)
                }
                boarded = []
                log("\(plan.target.name) fails \(what) without any child: nothing is pushed")
                break attempts
            }
            let culprit = boarded[bad - 1]
            let output = probed[bad]?.output ?? failure.outcome.output
            let tests = failingTests(in: output)
            let kind = failure.stage.isBuild ? "build" : "check"
            results[culprit.child.id] = ChildResult(
                child: culprit.child,
                outcome: .returned(
                    stage: "\(kind) “\(failure.stage.command.title)”",
                    reason: "the combined \(kind) passes without it and fails with it"
                        + (bad > 1 ? " on top of \(boarded[..<(bad - 1)].map { "“\($0.child.title)”" }.joined(separator: ", "))" : ""),
                    tests: tests, output: tail(output)),
                gatesRan: culprit.ran, gatesReused: culprit.reused)
            log("“\(culprit.child.title)” taken off: \(kind) “\(failure.stage.command.title)” fails with it on board"
                + (tests.isEmpty ? "" : " (\(tests.joined(separator: ", ")))"))
            // The children behind it board again on the train without it (their gates run again
            // only where their inputs changed).
            let later = Array(boarded[bad...]).map(\.child)
            boarded = Array(boarded[..<(bad - 1)])
            guard reset(to: heads[bad - 1]) else {
                for entry in boarded { results[entry.child.id] = ChildResult(child: entry.child, outcome: .waiting("the train's checkout couldn't be reset")) }
                boarded = []
                break attempts
            }
            for child in later {
                if let result = board(child) { results[child.id] = result }
            }
        }

        // 4. The survivors land in one fast-forward push.
        if let tip = head(), !boarded.isEmpty, tip != base {
            let refspec = "\(tip):refs/heads/\(plan.target.branch)"
            let pushed = git(["push", "--porcelain", plan.target.remote, refspec], timeout: 300)
            if pushed?.succeeded == true {
                report.tip = tip
                report.built = built
                _ = ChildTabGit.fetch(plan.checkout, plan.target)
                for entry in boarded {
                    results[entry.child.id] = ChildResult(child: entry.child, outcome: .merged(commits: entry.commits),
                                                          gatesRan: entry.ran, gatesReused: entry.reused)
                }
                log("pushed \(tip.prefix(9)) to \(plan.target.name) with \(boarded.count) \(boarded.count == 1 ? "child" : "children")")
            } else {
                let text = ((pushed?.error ?? "") + "\n" + (pushed?.output ?? "git push didn't finish")).trimmingCharacters(in: .whitespacesAndNewlines)
                let moved = !text.contains("[remote rejected]")
                    && (text.contains("[rejected]") || text.contains("non-fast-forward") || text.contains("fetch first"))
                let reason = moved ? "\(plan.target.name) moved while the train ran; they board the next train"
                    : "Cantrip couldn't push to \(plan.target.name): \(text.prefix(200))"
                for entry in boarded {
                    results[entry.child.id] = ChildResult(child: entry.child, outcome: .waiting(reason),
                                                          gatesRan: entry.ran, gatesReused: entry.reused)
                }
                log("not pushed: \(reason)")
            }
        } else {
            for entry in boarded {
                // Nothing of theirs was new (their commits are on the target already).
                results[entry.child.id] = ChildResult(child: entry.child, outcome: .merged(commits: entry.commits),
                                                      gatesRan: entry.ran, gatesReused: entry.reused)
            }
        }
        report.children = plan.children.compactMap { results[$0.id] }
        return report
    }

    /// Makes the train's checkout (a detached worktree of `repo`) when it isn't there. Nil when ready.
    static func prepareCheckout(_ plan: Plan) -> String? {
        let files = FileManager.default
        if files.fileExists(atPath: (plan.checkout as NSString).appendingPathComponent(".git")) {
            if let operation = ChildTabGit.operationInProgress(plan.checkout) {
                // A train that was cut short (a restart): its half-applied step is dropped.
                _ = ChildTabGit.run(plan.checkout, ["cherry-pick", "--abort"], timeout: 30)
                _ = ChildTabGit.run(plan.checkout, ["merge", "--abort"], timeout: 30)
                if ChildTabGit.operationInProgress(plan.checkout) != nil {
                    return "\(operation) is unfinished in the train's checkout \(plan.checkout)"
                }
            }
            return nil
        }
        do {
            try files.createDirectory(at: URL(fileURLWithPath: plan.checkout).deletingLastPathComponent(),
                                      withIntermediateDirectories: true)
        } catch {
            return "the train's checkout couldn't be made: \(error.localizedDescription)"
        }
        _ = ChildTabGit.run(plan.repo, ["worktree", "prune"], timeout: 30)
        guard let start = ChildTabGit.commit(plan.repo, plan.target.trackingRef) ?? ChildTabGit.head(plan.repo),
              let added = ChildTabGit.run(plan.repo, ["worktree", "add", "--quiet", "--detach", plan.checkout, start], timeout: 300),
              added.succeeded else {
            return "git couldn't make the train's checkout at \(plan.checkout)"
        }
        return nil
    }

    /// Where a repository's train checkout lives: `~/.cache/Cantrip/release-train/<repoKey>/checkout`.
    static func checkoutPath(repo: String, root: URL = CantripPaths.cache("release-train", isDirectory: true)) -> String {
        let common = GateSnapshotPool.commonGitDirectory(of: repo) ?? repo
        return root.appendingPathComponent(GateSnapshotPool.repoKey(commonGitDirectory: common), isDirectory: true)
            .appendingPathComponent("checkout", isDirectory: true).path
    }

    // MARK: Reading failures

    /// The tests a failing run names, in the order printed (XCTest, Swift Testing, pytest, Jest and
    /// Vitest, Go, and plain `FAIL: name` lines), at most 8.
    static func failingTests(in output: String) -> [String] {
        let patterns = [
            #"Test Case '-\[\S+ (\w+)\]' failed"#,
            #"error: -\[\S+\.(\w+ \w+)\]"#,
            #"[✘✗] Test "?([^"\n]+?)"? (?:recorded an issue|failed)"#,
            #"^FAILED (\S+::\S+)"#,
            #"^\s*[✕×] (.+?)(?: \(\d+ ?m?s\))?$"#,
            #"^--- FAIL: (\S+)"#,
            #"^\s*(?:FAIL|FAILED|not ok)[: ]+(?:\d+ - )?([\w./:-][^\n]{0,118})$"#,
        ]
        var names: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { continue }
                let name = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, !names.contains(name) { names.append(name) }
                break
            }
            if names.count == 8 { break }
        }
        return names
    }

    /// Starts the reason of a child returned because a gate ran out of time.
    static let timedOutReason = "timed out: "
    /// How the stage that returned a child ended, for a sentence about it.
    static func ended(_ reason: String) -> String { reason.hasPrefix(timedOutReason) ? "timed out" : "failed" }

    /// The end of a failing run's output: what a child tab gets back.
    static func tail(_ output: String, limit: Int = 4_000) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? "…" + trimmed.suffix(limit) : trimmed
    }

    // MARK: The real seams

    /// The repository's own pre-merge checks on the train's checkout: exactly what a child's merge
    /// runs (`ChildTabMerge.runPreMergeCheck`), so nothing is checked less than before.
    static func liveGates(checkout: String, base: String) -> GateOutcome {
        final class Box: @unchecked Sendable {
            var ran: [String] = []
            var reused: [String] = []
        }
        let box = Box()
        let result = ChildTabMerge.runPreMergeCheck(in: checkout, baseCommit: base, gateOptions: ChildTabMerge.mergeGateOptions) { report in
            box.ran = report.entries.filter { $0.status == .passed || $0.status == .failed }.map(\.id)
            box.reused = report.entries.filter { $0.status == .cached }.map(\.id)
        }
        switch result {
        case .skipped: return GateOutcome(verdict: .none)
        case .passed: return GateOutcome(verdict: .passed, ran: box.ran, reused: box.reused)
        case .failed(let label, let detail):
            return GateOutcome(verdict: .failed(gate: label, output: detail), ran: box.ran, reused: box.reused)
        case .timedOut(let label, let detail):
            return GateOutcome(verdict: .timedOut(gate: label, detail: detail), ran: box.ran, reused: box.reused)
        case .deferred(let label, let detail):
            return GateOutcome(verdict: .deferred(GatesApproval.isApproval(label) ? GatesApproval.notePrefix + detail : "\(label): \(detail)"), ran: box.ran, reused: box.reused)
        }
    }

    static func liveResolve(_ command: ReleaseTrainCommand, checkout: String,
                            engine: TieredGatesEngine = TieredGatesEngine()) throws -> ResolvedCommand {
        let root = try WorkspaceSandbox.canonicalRealPath(checkout, requireExisting: true)
        let resolved = try engine.resolveValidatedCommand(command.asGate, repoRoot: root, approvalOverride: engine.approvalOverride)
        return ResolvedCommand(id: command.id, title: command.title, executable: resolved.executable,
                               arguments: resolved.arguments, workdir: resolved.workdir, timeout: command.timeout,
                               takesBuildSlot: command.build == true)
    }

    /// This Mac's own build or install command, run in the train's checkout.
    static func resolveLocal(_ command: ReleaseTrainLocalConfig.Command, id: String, checkout: String) throws -> ResolvedCommand {
        let path = (command.executable as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
            throw CantripHomeError(400, "This Mac's \(id) command \(command.executable) isn't an executable file.")
        }
        return ResolvedCommand(id: id, title: command.label?.nonEmpty ?? (path as NSString).lastPathComponent,
                               executable: path, arguments: command.arguments ?? [], workdir: checkout,
                               timeout: TimeInterval(min(max(command.timeoutSeconds ?? 3_600, 1), 4 * 3_600)),
                               takesBuildSlot: true)
    }

    static func liveRun(_ command: ResolvedCommand, environment extra: [String: String]) -> CommandOutcome {
        var environment = TieredGatesEngine.commandGateEnvironment(tier: .ship, gateID: command.id, sandboxActive: false)
        environment.merge(extra) { $1 }
        var hold: GateBuildSlots.Hold?
        if command.takesBuildSlot {
            hold = TieredGatesEngine.defaultBuildSlots("train \(command.id)", false, 1_800) { Log.write("release-train: \($0)") }
            guard hold != nil else {
                return CommandOutcome(status: TieredGatesEngine.deferredExitCode, output: "No build slot came free in 30 minutes.")
            }
        }
        defer { hold?.release() }
        let started = Date()
        do {
            let result = try ProcessRunner.run(command.executable, command.arguments, environment: environment,
                                               directory: URL(fileURLWithPath: command.workdir), errorOutput: .merge,
                                               timeout: command.timeout, outputLimit: 4_000_000)
            return CommandOutcome(status: result.status, output: result.text, timedOut: result.timedOut,
                                  seconds: Date().timeIntervalSince(started))
        } catch {
            return CommandOutcome(status: 127, output: "couldn't start (\(error.localizedDescription))",
                                  seconds: Date().timeIntervalSince(started))
        }
    }
}

// MARK: - Installing a train's build

/// The step after a train's push: its one build goes live, but never over a deploy hold
/// (`DeployHolds`). A newer train's build replaces one still waiting, so a held stretch ends in
/// one install of the latest, not one per train.
enum ReleaseTrainDeploy {
    struct Pending: Codable, Equatable, Sendable {
        var trainID: String
        var repo: String
        var checkout: String
        var target: String
        var tip: String
        var builtAt: Date
        /// Children whose work this build carries (their cards follow it).
        var children: [UUID]
        /// How it goes live, decided when it was built (nil: this Mac installs nothing for it).
        var install: Install?

        struct Install: Codable, Equatable, Sendable {
            /// `cantrip-host` (stage `product`) or `command`.
            var kind: String
            var product: String?
            var command: ReleaseTrain.ResolvedCommand?
        }
    }

    enum State: Equatable, Sendable {
        /// A hold is active: the build stays where it was made. Nothing was staged or installed.
        case waitingForHold([DeployHold])
        /// The fleet's answer isn't in yet: asked again on the next pass.
        case checking
        /// Staged or installed, as `detail` says.
        case installed(detail: String)
        case failed(String)
    }

    /// One pass: installs `pending` when no hold is active, and otherwise says what it waits for.
    /// `install` is called at most once, and only when `readiness` is clear.
    static func step(_ pending: Pending, readiness: DeployHoldMonitor.Readiness,
                     install: (Pending) -> Result<String, CantripHomeError>) -> State {
        switch readiness {
        case .held(let holds): return .waitingForHold(holds)
        case .checking: return .checking
        case .clear:
            switch install(pending) {
            case .success(let detail): return .installed(detail: detail)
            case .failure(let error): return .failed(error.message)
            }
        }
    }

    /// `cantrip-host`: copies the built app beside the running one as its pending update. The
    /// engine installs it once nothing is running (`Headless.watchForUpdates`), which also waits
    /// for deploy holds. Returns what was staged.
    static func stageHost(product: String, runningApp: URL = Bundle.main.bundleURL,
                          stagedBuildProblem: ((URL) -> String?)? = nil) -> Result<String, CantripHomeError> {
        let files = FileManager.default
        let source = URL(fileURLWithPath: product, isDirectory: true)
        guard files.fileExists(atPath: source.appendingPathComponent("Contents/Info.plist").path) else {
            return .failure(CantripHomeError(404, "The train's build has no app at \(product)."))
        }
        // The same rule a restart applies (`VerificationStamp.stagedBuildProblem`): a build made
        // here must carry the verification gate's stamp; release installs are outside the gate.
        let check = stagedBuildProblem ?? { CantripInstall.isRelease(runningApp) ? nil : VerificationStamp.problem(in: $0) }
        if let problem = check(source) {
            return .failure(CantripHomeError(412, "The train's build can't be installed: \(problem)"))
        }
        let pending = PendingUpdate.pendingURL(for: runningApp)
        let temporary = pending.deletingLastPathComponent().appendingPathComponent(pending.lastPathComponent + ".train")
        do {
            try? files.removeItem(at: temporary)
            try files.copyItem(at: source, to: temporary)
            try? files.removeItem(at: pending)
            try files.moveItem(at: temporary, to: pending)
        } catch {
            try? files.removeItem(at: temporary)
            return .failure(CantripHomeError(500, "Couldn't stage the train's build: \(error.localizedDescription)"))
        }
        let identity = (NSDictionary(contentsOf: pending.appendingPathComponent("Contents/Info.plist"))?["CantripBuildIdentity"] as? String) ?? "the new build"
        return .success("Staged \(identity); it installs once nothing is running.")
    }
}
