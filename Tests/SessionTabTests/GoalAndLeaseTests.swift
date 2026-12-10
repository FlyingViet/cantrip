import Foundation

extension SessionTabTests {
    @MainActor
    static func testGoalEngineAndResourceLeases() async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("cantrip-autonomy-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        // MARK: 1. ResourceLeaseManager — exclusive, counted-slot, RAM pressure, TTL & dead-owner reclamation
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        var simulatedMemory = SimulatorPool.Memory(pressureLevel: 1, availableBytes: 8 * 1_073_741_824)
        var alivePIDs: Set<Int32> = [4242, 4343]
        var aliveTabs: Set<UUID> = []

        let leaseFile = scratch.appendingPathComponent("resource-leases.json")
        let leaseMgr = ResourceLeaseManager(
            fileURL: leaseFile,
            now: { currentTime },
            memoryProvider: { simulatedMemory },
            pidAlive: { alivePIDs.contains($0) },
            tabAlive: { aliveTabs.contains($0) }
        )

        // Exclusive resource (`remote-gpu`, capacity 1)
        let gpu1: ResourceLease
        switch leaseMgr.acquire(resource: "remote-gpu", ownerLabel: "Runner A", ownerPID: 4242) {
        case .acquired(let lease): gpu1 = lease
        default: preconditionFailure("Expected remote-gpu acquisition")
        }
        switch leaseMgr.acquire(resource: "remote-gpu", ownerLabel: "Runner B", ownerPID: 4343) {
        case .deniedCapacity(let name, let cap, let active, _):
            precondition(name == "remote-gpu" && cap == 1 && active == 1)
        default: preconditionFailure("Expected capacity denial on exclusive remote-gpu")
        }

        // Dead PID reclamation frees exclusive resource automatically.
        alivePIDs.remove(4242)
        switch leaseMgr.acquire(resource: "remote-gpu", ownerLabel: "Runner B", ownerPID: 4343) {
        case .acquired(let lease):
            precondition(lease.id != gpu1.id && lease.ownerLabel == "Runner B")
            _ = leaseMgr.release(id: lease.id)
        default: preconditionFailure("Dead owner PID must be reclaimed automatically")
        }

        // Counted-slot resource (`build-slot`, capacity 2) + RAM-pressure admission control.
        simulatedMemory = SimulatorPool.Memory(pressureLevel: 2, availableBytes: 6 * 1_073_741_824)
        switch leaseMgr.acquire(resource: "build-slot", ownerLabel: "Build 1") {
        case .deniedMemoryPressure(let name, let mem):
            precondition(name == "build-slot" && mem.pressureLevel == .warning && !mem.admitsBuildSlot)
        default: preconditionFailure("Warning memory pressure must deny build-slot")
        }
        simulatedMemory = SimulatorPool.Memory(pressureLevel: 1, availableBytes: 2 * 1_073_741_824)
        switch leaseMgr.acquire(resource: "build-slot", ownerLabel: "Build 1") {
        case .deniedMemoryPressure(_, let mem):
            precondition(mem.pressureLevel == .normal && mem.availableGB < 3.0 && !mem.admitsBuildSlot)
        default: preconditionFailure("Low available GB (<3 GB) must deny build-slot")
        }

        simulatedMemory = SimulatorPool.Memory(pressureLevel: 1, availableBytes: 8 * 1_073_741_824)
        let tab1 = UUID()
        aliveTabs.insert(tab1)
        guard case .acquired(let slot1) = leaseMgr.acquire(resource: "build-slot", ownerLabel: "Build 1", ttlSeconds: 60, ownerTabID: tab1),
              case .acquired(let slot2) = leaseMgr.acquire(resource: "build-slot", ownerLabel: "Build 2", ttlSeconds: 120) else {
            preconditionFailure("Two build-slot leases must be admitted under normal RAM")
        }
        guard case .deniedCapacity(let name, let cap, let active, _) = leaseMgr.acquire(resource: "build-slot", ownerLabel: "Build 3") else {
            preconditionFailure("3rd build-slot must be denied at capacity 2")
        }
        precondition(name == "build-slot" && cap == 2 && active == 2)

        // Atomic multi-lease acquireAll rolls back newly acquired leases if any lease fails.
        let batchGoalID = UUID()
        let batchResult = leaseMgr.acquireAll(
            resources: ["shared-repo", "build-slot"],
            ownerLabel: "Atomic rollback test",
            ownerGoalID: batchGoalID,
            ownerMilestoneID: "m1"
        )
        guard case .denied(.deniedCapacity("build-slot", _, _, _)) = batchResult else {
            preconditionFailure("acquireAll must fail when build-slot is full")
        }
        precondition(leaseMgr.activeLeases(forResource: "shared-repo").isEmpty,
                     "acquireAll must roll back shared-repo when build-slot fails")

        // TTL expiry reclaims slot1 while slot2 remains active.
        currentTime = currentTime.addingTimeInterval(65)
        let remainingAfterTTL = leaseMgr.activeLeases(forResource: "build-slot")
        precondition(remainingAfterTTL.count == 1 && remainingAfterTTL.first?.id == slot2.id)

        // Persistence across reload.
        let reloadedLeases = ResourceLeaseManager(fileURL: leaseFile, now: { currentTime }, memoryProvider: { simulatedMemory })
        precondition(reloadedLeases.activeLeases(forResource: "build-slot").map(\.id) == [slot2.id])
        _ = leaseMgr.release(id: slot2.id)
        _ = slot1

        // MARK: 2. Error-Fingerprint Normalization & Predicate Security
        let fp1 = GoalErrorFingerprint.fingerprint("2026-12-09T21:05:18.487Z pid=10421 /tmp/build-991/out.o:12:4 error: undefined symbol at 0x104a8f0c (14.2s) id=11111111-1111-1111-1111-111111111111")
        let fp2 = GoalErrorFingerprint.fingerprint("2026-12-10T03:44:01Z pid=88201 /private/tmp/build-222/out.o:88:19 error: undefined symbol at 0x7fffa004 (2.1s) id=22222222-2222-2222-2222-222222222222")
        precondition(fp1 == fp2 && !fp1.isEmpty, "Error fingerprint must normalize volatile timestamps/PIDs/UUIDs/hex/tmp paths")
        let fpDifferent = GoalErrorFingerprint.fingerprint("error: missing module FooKit")
        precondition(fp1 != fpDifferent)

        // Disallowed interpreters, symlinks, Cantrip state reads, and LLM-emitted command predicates rejected.
        for badExe in ["/bin/sh", "/usr/bin/env", "/usr/bin/python3"] {
            do {
                try GoalPredicateEvaluator.validate(GoalPredicate(
                    id: "bad-exe", kind: .commandExit, label: "Disallow \(badExe)",
                    executable: badExe, arguments: []
                ))
                preconditionFailure("\(badExe) must be rejected for commandExit predicates")
            } catch let err as CantripHomeError {
                precondition(err.status == 403)
            }
        }
        let symlinkToSh = scratch.appendingPathComponent("safe-check")
        try fm.createSymbolicLink(atPath: symlinkToSh.path, withDestinationPath: "/bin/sh")
        do {
            try GoalPredicateEvaluator.validate(GoalPredicate(
                id: "bad-symlink", kind: .commandExit, label: "Symlink bypass",
                executable: symlinkToSh.path, arguments: []
            ))
            preconditionFailure("Symlink resolving to /bin/sh must be rejected")
        } catch let err as CantripHomeError {
            precondition(err.status == 403)
        }
        do {
            try GoalPredicateEvaluator.validate(GoalPredicate(
                id: "bad-state-read", kind: .jsonMetric, label: "Read Cantrip state",
                jsonPath: CantripPaths.cache("home/goals.json").path, fieldPath: "0.title", op: .exists
            ))
            preconditionFailure("Reading Cantrip state folder via jsonMetric must be rejected")
        } catch let err as CantripHomeError {
            precondition(err.status == 403)
        }
        do {
            try GoalPredicateEvaluator.validate(GoalPredicate(
                id: "llm-cmd", kind: .commandExit, label: "LLM emitted command",
                executable: "/usr/bin/true", arguments: []
            ), allowCommandExecution: false)
            preconditionFailure("LLM cantrip-goal blocks must not attach commandExit predicates")
        } catch let err as CantripHomeError {
            precondition(err.status == 403)
        }

        // MARK: 3. Goal Engine DAG Validation, Multi-Stage Auto-Advancement & Lease Integration
        let goalsFile = scratch.appendingPathComponent("goals.json")
        let metricFile = scratch.appendingPathComponent("metrics.json")
        try Data(#"{"perf":{"fps":62.5,"passed":true},"summary":"all green"}"#.utf8).write(to: metricFile)

        var handoffStatuses: [UUID: GoalPredicateContext.HandoffSnapshot] = [:]
        var waiterStatuses: [UUID: GoalPredicateContext.WaiterSnapshot] = [:]
        var escalations: [GoalEngine.EscalationEvent] = []

        let engine = GoalEngine(
            fileURL: goalsFile,
            leases: leaseMgr,
            now: { currentTime },
            predicateContextProvider: {
                GoalPredicateContext(
                    now: { currentTime },
                    lookupHandoff: { handoffStatuses[$0] },
                    lookupWaiter: { waiterStatuses[$0] },
                    runCommand: { exe, _, _, _ in
                        let code = exe == "/usr/bin/true" ? 0 : 1
                        return .init(exitCode: code, stdout: Data(), stderr: Data("command failed".utf8), timedOut: false)
                    }
                )
            }
        )
        engine.onEscalate = { escalations.append($0) }

        // Cyclic DAG rejected with 400.
        do {
            _ = try engine.createGoal(
                title: "Cyclic test",
                milestones: [
                    .init(id: "a", title: "A", dependsOn: ["b"]),
                    .init(id: "b", title: "B", dependsOn: ["a"]),
                ]
            )
            preconditionFailure("Cyclic DAG must be rejected")
        } catch let err as CantripHomeError {
            precondition(err.status == 400 && err.message.contains("cycle"))
        }

        // Multi-milestone DAG: m1 (commandExit + required build-slot) -> m2 (jsonMetric) -> m3 (handoffComplete + waiterComplete)
        let delegationID = UUID()
        let waiterID = UUID()
        var goal = try engine.createGoal(
            title: "Ship release pipeline",
            summary: "Build, verify metrics, and settle handoff + waiter",
            milestones: [
                .init(
                    id: "m1-build",
                    title: "Compile release",
                    dependsOn: [],
                    predicates: [.init(id: "p-cmd", kind: .commandExit, label: "Exit 0", executable: "/usr/bin/true", arguments: [])],
                    requiredLeases: ["build-slot"],
                    preMergeGateID: "gate-default"
                ),
                .init(
                    id: "m2-metrics",
                    title: "Verify performance threshold",
                    dependsOn: ["m1-build"],
                    predicates: [
                        .init(id: "p-fps", kind: .jsonMetric, label: "FPS >= 60", jsonPath: metricFile.path, fieldPath: "perf.fps", op: .gte, expectedNumber: 60),
                        .init(id: "p-pass", kind: .jsonMetric, label: "Passed flag", jsonPath: metricFile.path, fieldPath: "perf.passed", op: .eq, expectedBool: true),
                    ],
                    telemetrySnapshotRef: "snap-v1"
                ),
                .init(
                    id: "m3-settle",
                    title: "Wait for handoff and deploy waiter",
                    dependsOn: ["m2-metrics"],
                    predicates: [
                        .init(id: "p-handoff", kind: .handoffComplete, label: "Handoff settled", delegationID: delegationID),
                        .init(id: "p-waiter", kind: .waiterComplete, label: "Waiter exit 0", expectedExitCode: 0, waiterID: waiterID),
                    ],
                    linkedDelegationID: delegationID,
                    linkedWaiterID: waiterID
                ),
            ],
            preMergePolicyRef: "policy-v1",
            telemetryBaselineRef: "baseline-v1"
        )

        // Defer m1 while RAM pressure is critical; verify no circuit-breaker trip.
        simulatedMemory = SimulatorPool.Memory(pressureLevel: 4, availableBytes: 1 * 1_073_741_824)
        goal = try await engine.advance(goalID: goal.id)
        precondition(goal.status == .active && goal.milestones[0].status == .ready)
        precondition(goal.milestones[0].waitingReason?.contains("RAM pressure") == true)

        // RAM pressure clears: m1 and m2 auto-advance and pass; build-slot lease is released; m3 waits on handoff+waiter.
        simulatedMemory = SimulatorPool.Memory(pressureLevel: 1, availableBytes: 8 * 1_073_741_824)
        handoffStatuses[delegationID] = .init(status: .running, outcome: nil, error: nil)
        waiterStatuses[waiterID] = .init(finished: false, exitCode: nil, summary: nil)
        goal = try await engine.advance(goalID: goal.id)
        precondition(goal.milestones[0].status == .passed && goal.milestones[1].status == .passed)
        precondition(goal.milestones[2].status == .ready)
        precondition(leaseMgr.activeLeases(forResource: "build-slot").isEmpty, "build-slot lease must be released once m1 passes")

        // Handoff settles first, waiter still running -> goal remains active.
        handoffStatuses[delegationID] = .init(status: .completed, outcome: "Merged cleanly", error: nil)
        await engine.handleDelegationSettled(CantripHomeDelegation(
            id: delegationID, tabID: UUID(), tabTitle: "Workspace", summary: "m3", prompt: "run",
            createdAt: currentTime, status: .completed, outcome: "Merged cleanly"
        ))
        precondition(engine.goal(id: goal.id)?.status == .active)

        // Waiter exits 0 -> m3 passes and entire Goal transitions to .completed!
        waiterStatuses[waiterID] = .init(finished: true, exitCode: 0, summary: "process exited 0")
        await engine.handleWaiterFinished(waitID: waiterID, exitCode: 0, summary: "process exited 0")
        let completedGoal = engine.goal(id: goal.id)!
        precondition(completedGoal.status == .completed && completedGoal.passedCount == 3)
        precondition(completedGoal.preMergePolicyRef == "policy-v1" && completedGoal.milestones[1].telemetrySnapshotRef == "snap-v1")

        // Persistence round-trip (including Phase-2 slots).
        let reloadedEngine = GoalEngine(fileURL: goalsFile, leases: leaseMgr, now: { currentTime })
        let persistedGoal = reloadedEngine.goal(id: goal.id)
        precondition(persistedGoal == completedGoal, "GoalRecord + Phase-2 fields must persist faithfully in goals.json")

        // MARK: 4. Stuck-Loop Detector & Budget Circuit Breakers
        escalations.removeAll()
        let flakyGoal = try engine.createGoal(
            title: "Fix flaky integration test",
            milestones: [
                .init(id: "m1", title: "Run tests", requiredLeases: ["remote-gpu"]),
            ],
            budget: GoalBudget(maxIterations: 6, maxWallMinutes: 30, maxConsecutiveSameError: 3)
        )
        _ = try await engine.advance(goalID: flakyGoal.id)
        precondition(leaseMgr.activeLeases(forResource: "remote-gpu").count == 1)

        // 3 failures with DIFFERENT timestamps/PIDs/UUIDs share the same normalized error fingerprint -> trips!
        _ = try engine.recordFailedAttempt(goalID: flakyGoal.id, milestoneID: "m1",
                                           errorText: "2026-12-09T10:00:01Z pid=1001 failed connecting to 0x10ab (3.2s)")
        _ = try engine.recordFailedAttempt(goalID: flakyGoal.id, milestoneID: "m1",
                                           errorText: "2026-12-09T10:01:02Z pid=2002 failed connecting to 0x99ff (1.4s)")
        precondition(engine.goal(id: flakyGoal.id)?.status == .active)
        let tripped = try engine.recordFailedAttempt(goalID: flakyGoal.id, milestoneID: "m1",
                                                     errorText: "2026-12-09T10:02:03Z pid=3003 failed connecting to 0xdead (4.9s)")
        precondition(tripped.status == .blocked && tripped.tripReason == .consecutiveSameErrorLimit)
        precondition(leaseMgr.activeLeases(forResource: "remote-gpu").isEmpty, "Tripped circuit breaker must release active leases")
        precondition(escalations.count == 1 && escalations[0].reason == .consecutiveSameErrorLimit)

        // Wall-time budget trip test.
        let wallGoal = try engine.createGoal(
            title: "Bounded soak test",
            milestones: [.init(id: "m1", title: "Soak")],
            budget: GoalBudget(maxIterations: 10, maxWallMinutes: 5, maxConsecutiveSameError: 5)
        )
        currentTime = currentTime.addingTimeInterval(6 * 60)
        let wallTripped = try await engine.advance(goalID: wallGoal.id)
        precondition(wallTripped.status == .paused && wallTripped.tripReason == .wallTimeBudgetExceeded)
        precondition(escalations.last?.reason == .wallTimeBudgetExceeded)

        // Iteration budget trip test (distinct errors so same-error limit doesn't fire first).
        let iterGoal = try engine.createGoal(
            title: "Bounded iteration test",
            milestones: [.init(id: "m1", title: "Iterate")],
            budget: GoalBudget(maxIterations: 2, maxWallMinutes: 60, maxConsecutiveSameError: 5)
        )
        _ = try engine.recordFailedAttempt(goalID: iterGoal.id, milestoneID: "m1", errorText: "Error alpha")
        let iterTripped = try engine.recordFailedAttempt(goalID: iterGoal.id, milestoneID: "m1", errorText: "Error beta")
        precondition(iterTripped.status == .paused && iterTripped.tripReason == .iterationBudgetExceeded)

        // MARK: 5. `cantrip-goal` Home Protocol Block Extraction & Application
        var reply = """
        I've created a structured goal for this pipeline.

        ```cantrip-goal
        {"title":"Protocol Goal","summary":"Created via cantrip-goal block","milestones":[{"id":"m1","title":"Step one","dependsOn":[]}]}
        ```
        """
        let extracted = CantripHomeProtocol.extractBlocks(from: &reply)
        precondition(extracted.count == 1 && extracted[0].kind == .goal)
        let decodedProposal = try CantripHomeProtocol.decode(GoalProposal.self, from: extracted[0].payload)
        let applied = try engine.applyHomeBlock(decodedProposal, originSessionID: nil)
        precondition(applied.goal.title == "Protocol Goal" && applied.notice.contains("Protocol Goal"))

        // MARK: 6. End-to-End HTTP Routes (`/api/v1/home/goals` & `/api/v1/home/leases`)
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHomeEnabled }
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, goalEngine: engine, resourceLeases: leaseMgr)
        let port = Int.random(in: 24_000...47_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 250_000_000)

        func apiCall(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: path, relativeTo: base)!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await client.data(for: req)
            let status = (resp as! HTTPURLResponse).statusCode
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return (status, obj)
        }

        let (gListStatus, gListObj) = try await apiCall("/api/v1/home/goals")
        precondition(gListStatus == 200 && (gListObj["goals"] as? [[String: Any]])?.isEmpty == false)
        let rev = gListObj["revision"] as! String
        let (gUnchangedStatus, gUnchangedObj) = try await apiCall("/api/v1/home/goals?revision=\(rev)")
        precondition(gUnchangedStatus == 200 && gUnchangedObj["unchanged"] as? Bool == true)

        let (pauseStatus, pauseObj) = try await apiCall("/api/v1/home/goals/\(applied.goal.id.uuidString)/pause", method: "POST", body: ["reason": "User pause"])
        precondition(pauseStatus == 200 && (pauseObj["goal"] as? [String: Any])?["status"] as? String == "paused")

        let (resumeStatus, resumeObj) = try await apiCall("/api/v1/home/goals/\(applied.goal.id.uuidString)/resume", method: "POST")
        precondition(resumeStatus == 200 && (resumeObj["goal"] as? [String: Any])?["status"] as? String == "active")

        let (cancelStatus, cancelObj) = try await apiCall("/api/v1/home/goals/\(applied.goal.id.uuidString)/cancel", method: "POST")
        precondition(cancelStatus == 200 && (cancelObj["goal"] as? [String: Any])?["status"] as? String == "cancelled")

        // Lease HTTP endpoints (acquire, 409 capacity, renew, release, 503 RAM pressure).
        let (acqStatus, acqObj) = try await apiCall("/api/v1/home/leases/acquire", method: "POST", body: [
            "resource": "test-device", "ownerLabel": "HTTP test", "capacity": 1, "ttlSeconds": 120,
        ])
        precondition(acqStatus == 201)
        let leaseID = (acqObj["lease"] as? [String: Any])?["id"] as! String

        let (dupStatus, dupObj) = try await apiCall("/api/v1/home/leases/acquire", method: "POST", body: [
            "resource": "test-device", "ownerLabel": "HTTP test 2",
        ])
        precondition(dupStatus == 409 && dupObj["reason"] as? String == "capacity")

        let (relStatus, relObj) = try await apiCall("/api/v1/home/leases/\(leaseID)/release", method: "POST")
        precondition(relStatus == 200 && relObj["released"] as? Bool == true)

        simulatedMemory = SimulatorPool.Memory(pressureLevel: 4, availableBytes: 1 * 1_073_741_824)
        // Verify acquire() cannot disable build-slot's built-in memory guard or widen its capacity.
        let (memDenyStatus, memDenyObj) = try await apiCall("/api/v1/home/leases/acquire", method: "POST", body: [
            "resource": "build-slot", "ownerLabel": "OOM guard bypass attempt",
            "requiresMemoryAdmission": false, "capacity": 16,
        ])
        precondition(memDenyStatus == 503 && memDenyObj["reason"] as? String == "memory_pressure")

        // Verify overflowing/invalid ownerPID returns 400 cleanly instead of trapping.
        let (badPidStatus, _) = try await apiCall("/api/v1/home/leases/acquire", method: "POST", body: [
            "resource": "test-device", "ownerLabel": "Bad PID", "ownerPID": Int(Int32.max) + 100,
        ])
        precondition(badPidStatus == 400)
    }
}
