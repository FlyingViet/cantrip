import Foundation
import XCTest
@testable import Cantrip

// MARK: - Seeded PRNG & Delta-Debugging Shrinker

private struct ChildTabFuzzRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

private enum ChildTabFuzzShrinker {
    static func shrink<Action>(
        _ sequence: [Action],
        isFailure: ([Action]) -> String?
    ) -> (minimal: [Action], failure: String?) {
        guard let initialFailure = isFailure(sequence) else {
            return (sequence, nil)
        }
        var current = sequence
        var lastFailure = initialFailure
        var chunkSize = max(1, current.count / 2)

        while chunkSize >= 1 && current.count > 1 {
            var improved = false
            var index = 0
            while index < current.count && current.count > 1 {
                let end = min(current.count, index + chunkSize)
                var candidate = current
                candidate.removeSubrange(index..<end)
                if !candidate.isEmpty, let failure = isFailure(candidate) {
                    current = candidate
                    lastFailure = failure
                    improved = true
                } else {
                    index += chunkSize
                }
            }
            if !improved {
                if chunkSize == 1 { break }
                chunkSize = max(1, chunkSize / 2)
            }
        }
        return (current, lastFailure)
    }
}

// MARK: - Real-Git ChildTabMerge Fuzz Actions

private enum ChildMergeGitAction: CustomStringConvertible, Equatable {
    case parentDirtyEdit(file: String, tag: Int)
    case parentStageEdit(file: String, tag: Int)
    case parentCommitAll
    case childCommit(file: String, tag: Int)
    case setCheckPasses(Bool)
    case mergeWhileBusy
    case mergeWhenIdle

    var description: String {
        switch self {
        case .parentDirtyEdit(let f, let t): return "parentDirty(\(f)#\(t))"
        case .parentStageEdit(let f, let t): return "parentStage(\(f)#\(t))"
        case .parentCommitAll: return "parentCommitAll"
        case .childCommit(let f, let t): return "childCommit(\(f)#\(t))"
        case .setCheckPasses(let p): return "setCheck(\(p ? "pass" : "fail"))"
        case .mergeWhileBusy: return "mergeWhileBusy"
        case .mergeWhenIdle: return "mergeWhenIdle"
        }
    }

    static func random(using rng: inout ChildTabFuzzRNG, step: Int) -> ChildMergeGitAction {
        let parentFiles = ["parent.txt", "shared.txt"]
        let childFiles = ["child.txt", "shared.txt"]
        switch rng.nextInt(upperBound: 7) {
        case 0: return .parentDirtyEdit(file: parentFiles[rng.nextInt(upperBound: 2)], tag: step)
        case 1: return .parentStageEdit(file: parentFiles[rng.nextInt(upperBound: 2)], tag: step)
        case 2: return .parentCommitAll
        case 3: return .childCommit(file: childFiles[rng.nextInt(upperBound: 2)], tag: step)
        case 4: return .setCheckPasses(rng.nextBool())
        case 5: return .mergeWhileBusy
        default: return .mergeWhenIdle
        }
    }
}

// MARK: - Model-Level Coordinator / Cleanup / Rollout Fuzz Actions

private enum CoordinatorMergeAction: CustomStringConvertible, Equatable {
    case childFinish(childIdx: Int, tip: Int)
    case childNewCommit(childIdx: Int, tip: Int)
    case parentToggleBusy(Bool)
    case parentCheckoutChange(sig: Int)
    case setCheckPass(childIdx: Int, pass: Bool)
    case runMergeQueue(explicitRetry: Bool)
    case requestCleanup(childIdx: Int)

    var description: String {
        switch self {
        case .childFinish(let c, let t): return "childFinish(c\(c),tip:\(t))"
        case .childNewCommit(let c, let t): return "childCommit(c\(c),tip:\(t))"
        case .parentToggleBusy(let b): return "parentBusy(\(b))"
        case .parentCheckoutChange(let s): return "parentCheckout(\(s))"
        case .setCheckPass(let c, let p): return "checkPass(c\(c),\(p))"
        case .runMergeQueue(let r): return "runMerge(retry:\(r))"
        case .requestCleanup(let c): return "cleanup(c\(c))"
        }
    }

    static func random(using rng: inout ChildTabFuzzRNG, tipCounter: inout Int) -> CoordinatorMergeAction {
        let c = rng.nextInt(upperBound: 2)
        switch rng.nextInt(upperBound: 7) {
        case 0:
            tipCounter += 1
            return .childFinish(childIdx: c, tip: tipCounter)
        case 1:
            tipCounter += 1
            return .childNewCommit(childIdx: c, tip: tipCounter)
        case 2:
            return .parentToggleBusy(rng.nextBool())
        case 3:
            return .parentCheckoutChange(sig: rng.nextInt(upperBound: 4))
        case 4:
            return .setCheckPass(childIdx: c, pass: rng.nextBool())
        case 5:
            return .runMergeQueue(explicitRetry: rng.nextInt(upperBound: 4) == 0)
        default:
            return .requestCleanup(childIdx: c)
        }
    }
}

// MARK: - Tests

final class ChildTabMergeFuzzXCTests: XCTestCase {
    private static func runGit(_ args: [String], in dir: String) throws -> String {
        let result = try ProcessRunner.run(
            "/usr/bin/git",
            args,
            directory: URL(fileURLWithPath: dir),
            errorOutput: .merge,
            timeout: 15
        )
        if !result.succeeded {
            throw NSError(domain: "ChildTabMergeFuzz", code: Int(result.status), userInfo: [
                NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed: \(result.text)",
            ])
        }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func runRealGitSequence(
        _ actions: [ChildMergeGitAction],
        injectedFault: ((ChildMergeGitAction, ChildTab, Int) -> String?)? = nil
    ) -> String? {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cantrip-fuzz-\(UUID().uuidString)", isDirectory: true)
        let repoURL = root.appendingPathComponent("repo", isDirectory: true)
        let wtRoot = root.appendingPathComponent("worktrees", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        do {
            try fm.createDirectory(at: repoURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: wtRoot, withIntermediateDirectories: true)
            let repo = repoURL.path
            _ = try runGit(["init", "-b", "main"], in: repo)
            _ = try runGit(["config", "user.name", "Cantrip Fuzz"], in: repo)
            _ = try runGit(["config", "user.email", "fuzz@example.com"], in: repo)
            try "base-parent\n".write(to: repoURL.appendingPathComponent("parent.txt"), atomically: true, encoding: .utf8)
            try "base-shared\n".write(to: repoURL.appendingPathComponent("shared.txt"), atomically: true, encoding: .utf8)
            try "base-child\n".write(to: repoURL.appendingPathComponent("child.txt"), atomically: true, encoding: .utf8)
            _ = try runGit(["add", "."], in: repo)
            _ = try runGit(["commit", "-m", "initial"], in: repo)

            let childID = UUID()
            let branch = "cantrip/fuzz-\(childID.uuidString.prefix(8).lowercased())"
            let worktreePath = wtRoot.appendingPathComponent(childID.uuidString, isDirectory: true).path
            let wt = try ChildTabGit.createWorktree(repo: repo, branch: branch, path: worktreePath)
            var record = ChildTab(
                id: childID,
                parentID: UUID(),
                queueItemID: UUID(),
                title: "Fuzz child",
                prompt: "Fuzz work",
                parentTitle: "Main",
                touches: [],
                createdAt: Date(),
                updatedAt: Date()
            )
            record.state = .finished
            record.repoRoot = repo
            record.baseBranch = wt.baseBranch
            record.baseCommit = wt.baseCommit
            record.branch = branch
            record.worktree = worktreePath

            var checkPasses = true
            var checkCalls = 0
            let prevEnabled = ChildTabMerge.preMergeCheckEnabled
            let prevOverride = ChildTabMerge.preMergeCheckOverride
            defer {
                ChildTabMerge.preMergeCheckEnabled = prevEnabled
                ChildTabMerge.preMergeCheckOverride = prevOverride
            }
            ChildTabMerge.preMergeCheckEnabled = true
            ChildTabMerge.preMergeCheckOverride = { _, _ in
                checkCalls += 1
                return checkPasses ? .passed(label: "make check") : .failed(label: "make check", detail: "fuzz check failed")
            }

            // Track exact uncommitted parent file contents so we prove they are NEVER clobbered.
            var expectedDirtyParent: [String: String] = [:]
            var expectedStagedParent: [String: String] = [:]

            for (idx, action) in actions.enumerated() {
                switch action {
                case .parentDirtyEdit(let file, let tag):
                    let content = "dirty-\(file)-\(tag)\n"
                    try content.write(to: repoURL.appendingPathComponent(file), atomically: true, encoding: .utf8)
                    expectedDirtyParent[file] = content

                case .parentStageEdit(let file, let tag):
                    let content = "staged-\(file)-\(tag)\n"
                    try content.write(to: repoURL.appendingPathComponent(file), atomically: true, encoding: .utf8)
                    _ = try runGit(["add", file], in: repo)
                    expectedStagedParent[file] = content
                    expectedDirtyParent[file] = content

                case .parentCommitAll:
                    let status = try runGit(["status", "--porcelain"], in: repo)
                    if !status.isEmpty {
                        _ = try runGit(["add", "-A"], in: repo)
                        _ = try runGit(["commit", "-m", "parent commit \(idx)"], in: repo)
                    }
                    expectedDirtyParent.removeAll()
                    expectedStagedParent.removeAll()

                case .childCommit(let file, let tag):
                    guard record.state != .merged, record.state != .noChanges,
                          let worktree = record.worktree, fm.fileExists(atPath: worktree) else {
                        break
                    }
                    let content = "child-\(file)-\(tag)\n"
                    try content.write(to: URL(fileURLWithPath: worktree).appendingPathComponent(file), atomically: true, encoding: .utf8)
                    _ = try runGit(["add", file], in: worktree)
                    _ = try runGit(["commit", "-m", "child commit \(idx)"], in: worktree)
                    // A new child commit invalidates stale held notes/conflict state when retried.
                    if record.state == .conflict { record.state = .finished }

                case .setCheckPasses(let passes):
                    checkPasses = passes

                case .mergeWhileBusy:
                    guard record.state == .finished else { break }
                    let preHeldSig = record.heldSignature
                    let preTip = ChildTabGit.commit(repo, branch)
                    let preCheckSig = preTip.map(ChildTabMerge.preMergeCheckSignature)
                    let hadStaged = !expectedStagedParent.isEmpty
                    let checkCallsBefore = checkCalls
                    let hasChildCommits = ChildTabGit.commitsAhead(repo: repo, base: wt.baseCommit, branch: branch) > 0

                    record = ChildTabMerge.performWhileBusy(record)

                    // Invariant 1: Parent dirty/staged files MUST NEVER be clobbered by performWhileBusy.
                    for (file, want) in expectedDirtyParent {
                        let actual = try String(contentsOf: repoURL.appendingPathComponent(file), encoding: .utf8)
                        if actual != want {
                            return "step \(idx) (\(action)): parent dirty file \(file) clobbered (expected \(want.debugDescription), got \(actual.debugDescription))"
                        }
                    }
                    if hadStaged && hasChildCommits && record.state == .merged {
                        return "step \(idx) (\(action)): performWhileBusy merged despite staged parent changes"
                    }
                    // Invariant 2: Pre-merge check failure MUST hold and NEVER merge.
                    if hasChildCommits && !checkPasses && record.state == .merged {
                        return "step \(idx) (\(action)): merged despite failing pre-merge check"
                    }
                    // Invariant 3: Unchanged check:<tip> heldSignature MUST NOT spin-loop re-running pre-merge check.
                    if let preCheckSig, preHeldSig == preCheckSig, checkCalls > checkCallsBefore {
                        return "step \(idx) (\(action)): spin-loop re-ran pre-merge check for unchanged heldSignature \(preCheckSig)"
                    }
                    // Invariant 4: Worktree must stay intact while not merged/noChanges, and removed once merged.
                    if let worktree = record.worktree {
                        let exists = fm.fileExists(atPath: worktree)
                        if (record.state == .finished || record.state == .conflict) && !exists {
                            return "step \(idx) (\(action)): worktree prematurely deleted while state=\(record.state)"
                        }
                        if record.state == .merged && exists {
                            return "step \(idx) (\(action)): worktree leaked after merge completed"
                        }
                    }

                case .mergeWhenIdle:
                    guard record.state == .finished else { break }
                    let preHeldSig = record.heldSignature
                    let preTip = ChildTabGit.commit(repo, branch)
                    let preCheckSig = preTip.map(ChildTabMerge.preMergeCheckSignature)
                    let checkCallsBefore = checkCalls
                    let hasChildCommits = ChildTabGit.commitsAhead(repo: repo, base: wt.baseCommit, branch: branch) > 0

                    record = ChildTabMerge.perform(record)

                    // Invariant 1: Uncommitted parent dirty files must never be silently overwritten.
                    for (file, want) in expectedDirtyParent {
                        let actual = try String(contentsOf: repoURL.appendingPathComponent(file), encoding: .utf8)
                        if actual != want {
                            return "step \(idx) (\(action)): idle merge clobbered parent uncommitted file \(file)"
                        }
                    }
                    // Invariant 2: Failing pre-merge check MUST NEVER merge.
                    if hasChildCommits && !checkPasses && record.state == .merged {
                        return "step \(idx) (\(action)): idle merge landed despite failing pre-merge check"
                    }
                    // Invariant 3: Unchanged check:<tip> heldSignature MUST NOT re-run check.
                    if let preCheckSig, preHeldSig == preCheckSig, checkCalls > checkCallsBefore {
                        return "step \(idx) (\(action)): idle merge spin-looped pre-merge check on unchanged \(preCheckSig)"
                    }
                    // Invariant 4: Worktree accounting matches terminal state.
                    if let worktree = record.worktree {
                        let exists = fm.fileExists(atPath: worktree)
                        if (record.state == .finished || record.state == .conflict) && !exists {
                            return "step \(idx) (\(action)): worktree removed while state=\(record.state)"
                        }
                        if record.state == .merged && exists {
                            return "step \(idx) (\(action)): worktree leaked after idle merge"
                        }
                    }
                }

                if let fault = injectedFault?(action, record, checkCalls) {
                    return fault
                }
            }
            return nil
        } catch {
            return "git harness error: \(error.localizedDescription)"
        }
    }

    func testChildTabMergeRealGitFuzz_WithDirtyStagedChecksAndWorktreeCleanup() {
        let baseSeed: UInt64 = ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(UInt64.init) ?? 0xC41D_2026
        let seedCount = 14
        let stepsPerSeed = 16 // 224 real git + worktree + ChildTabMerge transitions
        var totalTransitions = 0

        for offset in 0..<seedCount {
            let seed = baseSeed &+ UInt64(offset)
            var rng = ChildTabFuzzRNG(seed: seed)
            var actions: [ChildMergeGitAction] = []
            for step in 0..<stepsPerSeed {
                actions.append(ChildMergeGitAction.random(using: &rng, step: step))
            }
            totalTransitions += actions.count

            if let failure = Self.runRealGitSequence(actions) {
                let shrunk = ChildTabFuzzShrinker.shrink(actions) { candidate in
                    Self.runRealGitSequence(candidate)
                }
                XCTFail(
                    "ChildTabMerge real-git fuzz failed (seed=\(seed), shrunk \(actions.count) -> \(shrunk.minimal.count) steps): "
                    + "\(shrunk.failure ?? failure)\nMinimal trace: \(shrunk.minimal.map(\.description).joined(separator: " -> "))"
                )
                return
            }
        }
        XCTAssertEqual(totalTransitions, 224)
    }

    func testChildTabMergeHeldSignatureAndCleanupModelFuzz_1200Transitions() {
        let baseSeed: UInt64 = ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(UInt64.init) ?? 0x5160_2026
        let seedCount = 30
        let stepsPerSeed = 40 // 1,200 deterministic state-machine transitions
        var totalTransitions = 0

        struct ChildModel {
            var state: ChildTab.State = .working
            var tip: Int = 0
            var worktreePresent: Bool = true
            var checkPass: Bool = true
            var heldSignature: String? = nil
            var mergeInProgress: Bool = false
            var checkRuns: Int = 0
        }

        for offset in 0..<seedCount {
            var rng = ChildTabFuzzRNG(seed: baseSeed &+ UInt64(offset))
            var tipCounter = 0
            var children = [ChildModel(), ChildModel()]
            var parentBusy = true
            var parentCheckoutSig = 0
            var activeMergingChild: Int? = nil

            for _ in 0..<stepsPerSeed {
                totalTransitions += 1
                let action = CoordinatorMergeAction.random(using: &rng, tipCounter: &tipCounter)
                switch action {
                case .childFinish(let c, let tip):
                    if children[c].state == .working {
                        children[c].state = .finished
                        children[c].tip = tip
                    }
                case .childNewCommit(let c, let tip):
                    if children[c].worktreePresent && children[c].state != .merged {
                        children[c].tip = tip
                        if children[c].state == .conflict { children[c].state = .finished }
                    }
                case .parentToggleBusy(let busy):
                    parentBusy = busy
                    // Matches ChildTabCoordinator.swift:542 — idle transition clears checkout heldSignature,
                    // NEVER clears a pre-merge `check:<tip>` heldSignature.
                    if !busy {
                        for i in children.indices {
                            if children[i].heldSignature?.hasPrefix(ChildTabMerge.preMergeCheckSignaturePrefix) != true {
                                children[i].heldSignature = nil
                            }
                        }
                    }
                case .parentCheckoutChange(let sig):
                    parentCheckoutSig = sig
                case .setCheckPass(let c, let pass):
                    children[c].checkPass = pass
                case .runMergeQueue(let explicitRetry):
                    for i in children.indices {
                        guard children[i].state == .finished, activeMergingChild == nil else { continue }
                        let checkSig = ChildTabMerge.preMergeCheckSignature(tip: "tip-\(children[i].tip)")
                        let checkoutSig = "co-\(parentCheckoutSig)-tip-\(children[i].tip)"

                        if !explicitRetry {
                            if children[i].heldSignature == checkSig { continue }
                            if parentBusy && children[i].heldSignature == checkoutSig { continue }
                        }

                        // Acquire parent merge lock.
                        activeMergingChild = i
                        children[i].mergeInProgress = true
                        XCTAssertTrue(children[i].worktreePresent, "Active merge must always have intact worktree")

                        // Simulate pre-merge gate check.
                        children[i].checkRuns += 1
                        if !children[i].checkPass {
                            children[i].heldSignature = checkSig
                            children[i].mergeInProgress = false
                            activeMergingChild = nil
                            continue
                        }
                        if parentBusy && parentCheckoutSig == 1 {
                            // Simulated staged/dirty clash holds with checkout signature.
                            children[i].heldSignature = checkoutSig
                            children[i].mergeInProgress = false
                            activeMergingChild = nil
                            continue
                        }
                        // Clean merge -> remove worktree only after merge lands.
                        children[i].state = .merged
                        children[i].heldSignature = nil
                        children[i].worktreePresent = false
                        children[i].mergeInProgress = false
                        activeMergingChild = nil
                    }
                case .requestCleanup(let c):
                    // Cleanup guard: NEVER clean up while mergeInProgress or active child.
                    if !children[c].mergeInProgress && (children[c].state == .merged || children[c].state == .discarded) {
                        children[c].worktreePresent = false
                    }
                }

                // Invariants after every transition.
                XCTAssertNil(activeMergingChild, "Merge lock must never leak")
                for child in children {
                    if child.mergeInProgress {
                        XCTAssertTrue(child.worktreePresent, "Worktree cannot be removed during active merge")
                    }
                    if child.state == .merged {
                        XCTAssertFalse(child.worktreePresent, "Merged child must release its worktree")
                        XCTAssertNil(child.heldSignature)
                    }
                }
            }
        }
        XCTAssertEqual(totalTransitions, 1_200)
    }

    func testChildTabMergeFuzzShrinkerMinimizesInjectedInvariantViolation() {
        // Build an 18-step real-git sequence where the child commits work before random noise
        // and ends with setCheck(fail) -> mergeWhileBusy; inject a fault when held on `check:`
        // and prove delta-debugging shrinks 18 steps down to <= 3 minimal steps.
        var rng = ChildTabFuzzRNG(seed: 0xFACE_B00C)
        var actions: [ChildMergeGitAction] = [.childCommit(file: "child.txt", tag: 0), .setCheckPasses(false)]
        for step in 1..<14 {
            let next = ChildMergeGitAction.random(using: &rng, step: step)
            // Keep pre-merge check failing in the noisy prefix so earlier steps don't early-merge.
            if case .setCheckPasses(true) = next {
                actions.append(.parentDirtyEdit(file: "parent.txt", tag: step))
            } else {
                actions.append(next)
            }
        }
        actions.append(.parentCommitAll)
        actions.append(.childCommit(file: "child.txt", tag: 999))
        actions.append(.setCheckPasses(false))
        actions.append(.mergeWhileBusy)

        let fault: (ChildMergeGitAction, ChildTab, Int) -> String? = { _, record, _ in
            if record.heldSignature?.hasPrefix(ChildTabMerge.preMergeCheckSignaturePrefix) == true {
                return "injected-violation: held-on-pre-merge-check"
            }
            return nil
        }

        let shrunk = ChildTabFuzzShrinker.shrink(actions) { candidate in
            Self.runRealGitSequence(candidate, injectedFault: fault)
        }
        XCTAssertEqual(shrunk.failure, "injected-violation: held-on-pre-merge-check")
        XCTAssertLessThanOrEqual(
            shrunk.minimal.count, 3,
            "Shrinker must collapse \(actions.count)-step git trace to <= 3 steps, got: \(shrunk.minimal)"
        )
        XCTAssertTrue(shrunk.minimal.contains(.setCheckPasses(false)))
    }
}
