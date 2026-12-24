import Foundation

// MARK: - Host Lifecycle Integration

extension GoalEngine {
    static let homeProtocolGuidance = """
    When the user asks to orchestrate a multi-stage autonomous goal with milestone dependencies, \
    machine-checkable exit criteria (`jsonMetric`, `handoffComplete`, or `waiterComplete`), \
    typed KPI telemetry regression guards (`telemetryCollectors`), non-blocking async human \
    decisions (`decisions` that pause only dependent milestones while parallel tracks keep \
    running), resource leases (`build-slot`, `remote-gpu`, `shared-repo`), or retry budgets, end \
    the reply with a fenced `cantrip-goal` JSON object matching \
    \(CantripHomeProtocol.schema(for: .goal)). Never bypass approvals or safety guardrails, and \
    never request timeout auto-defaults for spending, booking, outbound messaging, or destructive choices.
    """

    func applyHomeBlockPayload(_ payload: String, allowed: Bool, originSessionID: UUID) throws -> String {
        guard allowed else {
            throw CantripHomeError(403, "Only Cantrip Home or Familiar chat can create or modify goals. Tell the user what to change instead.")
        }
        let proposal = try CantripHomeProtocol.decode(GoalProposal.self, from: payload)
        let applied = try applyHomeBlock(proposal, originSessionID: originSessionID)
        if applied.goal.status == .active {
            let goalID = applied.goal.id
            Task { @MainActor in _ = try? await self.advance(goalID: goalID) }
        }
        return applied.notice
    }

    /// Connects the Goal Engine and Resource Lease Manager to the live `SessionManager`,
    /// `CantripHomeDelegations`, `HomeUpcoming`, and `RemoteControlServer` without ever
    /// bypassing `AgentPolicyGate` or approval guardrails.
    func attachHost(
        manager: SessionManager,
        remote: RemoteControlServer?,
        postsMacNotifications: Bool
    ) {
        leases.tabAlive = { [weak manager] tabID in
            guard let manager else { return false }
            return manager.managedSession(id: tabID) != nil
        }

        predicateContextProvider = {
            GoalPredicateContext(
                now: { Date() },
                lookupHandoff: { delegationID in
                    let all = CantripHomeDelegations.shared.allHandoffs
                    guard let found = all.first(where: { $0.id == delegationID }) else { return nil }
                    return .init(status: found.status, outcome: found.outcome, error: found.error,
                                 held: CantripHandoffRelease.standing(found).reason)
                },
                lookupWaiter: { waiterID in
                    if let finished = HomeUpcoming.shared.finishedWaitSnapshot(id: waiterID) {
                        return .init(finished: true, exitCode: finished.exitCode, summary: finished.summary)
                    }
                    if HomeUpcoming.shared.hasActiveWait(id: waiterID) {
                        return .init(finished: false, exitCode: nil, summary: nil)
                    }
                    return nil
                }
            )
        }

        dispatcher = { [weak manager] goal, milestone in
            guard let manager, let prompt = milestone.handoffPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !prompt.isEmpty else { return nil }
            let fromFamiliar = goal.originSessionID == ChatSession.familiarID
            let resolvedTargetID: UUID?
            if let agentID = milestone.targetAgentID {
                resolvedTargetID = agentID
            } else if let tabID = milestone.targetTabID {
                resolvedTargetID = tabID
            } else if !fromFamiliar, let workdir = milestone.workdir, !workdir.isEmpty {
                resolvedTargetID = CantripHomeDelegations.eligibleTabs(in: manager)
                    .first { $0.workdir == workdir }?.id
            } else {
                resolvedTargetID = nil
            }
            guard let targetID = resolvedTargetID else { return nil }
            let brief = "(Goal milestone: \(goal.title) → \(milestone.title))\n\n" + prompt
            let proposal = CantripHomeDelegationProposal(
                tabID: targetID,
                summary: "\(goal.title): \(milestone.title)",
                prompt: brief
            )
            // Always route through CantripHomeDelegations.dispatch so Familiar coding-project
            // firewall, private/reserved/Muse tab isolation, child-tab state, prompt limits, and
            // AgentPolicyGate hold unconditionally.
            do {
                let delegation = try CantripHomeDelegations.shared.dispatch(
                    proposal,
                    fromFamiliar: fromFamiliar,
                    now: Date()
                )
                let origin: ChatSession = fromFamiliar ? manager.familiarSession : manager.homeSession
                var hostMessage = ChatMessage(
                    role: .assistant,
                    text: "Advancing goal **\(goal.title)** → **\(milestone.title)** in **\(delegation.tabTitle)**."
                )
                hostMessage.delegations = [delegation]
                origin.messages.append(hostMessage)
                origin.persistTranscript()
                CantripHomeDelegations.shared.refresh()
                return delegation.id
            } catch {
                Log.write("goals: delegation blocked for \(goal.id.uuidString.prefix(8))/\(milestone.id): \(error.localizedDescription)")
                return nil
            }
        }

        onEscalate = { [weak manager, weak remote] event in
            let title = "Goal needs attention: \(event.goalTitle)"
            let body = "\(event.reason.rawValue): \(event.detail)"
            Log.write("goals: escalated \(event.goalID.uuidString.prefix(8)) (\(event.reason.rawValue)): \(event.detail)")
            if let manager {
                let origin: ChatSession = (event.originSessionID == ChatSession.familiarID)
                    ? manager.familiarSession
                    : manager.homeSession
                let notice = ChatMessage(
                    role: .assistant,
                    text: "**\(title)**\n\n\(event.detail)\n\nUse Goals to resume, adjust, or cancel."
                )
                origin.messages.append(notice)
                origin.persistTranscript()
                let isFamiliar = origin.isFamiliar
                let topic = isFamiliar ? RemotePushTopic.familiar : RemotePushTopic.cantripAgent
                remote?.notify(
                    RemoteCompletion(
                        id: UUID(),
                        sessionID: origin.id,
                        title: title,
                        summary: RemoteCompletion.preview(body),
                        completedAt: Date()
                    ),
                    topics: [topic],
                    seen: false
                )
                if !isFamiliar, postsMacNotifications {
                    MacNotices.post(MacNotice(
                        id: "goal-\(event.goalID.uuidString)",
                        title: "Cantrip — \(title)",
                        body: event.detail,
                        sessionID: origin.id.uuidString,
                        sound: true
                    ))
                }
            }
        }

        onDecisionRequested = { [weak manager, weak remote] item, originID in
            let title = "Decision: \(item.title)"
            let body = "\(item.goalTitle) · \(item.options.map(\.label).joined(separator: " / "))"
            Log.write("goals: queued decision \(item.id.uuidString.prefix(8)) for goal \(item.goalID.uuidString.prefix(8))")
            guard let manager else { return }
            let origin: ChatSession = (originID == ChatSession.familiarID)
                ? manager.familiarSession
                : manager.homeSession
            let isFamiliar = origin.isFamiliar
            let topic = isFamiliar ? RemotePushTopic.familiar : RemotePushTopic.cantripAgent
            remote?.notify(
                RemoteCompletion(
                    id: item.id,
                    sessionID: origin.id,
                    title: title,
                    summary: RemoteCompletion.preview(body),
                    completedAt: Date()
                ),
                topics: [topic],
                seen: false
            )
            if !isFamiliar, postsMacNotifications {
                MacNotices.post(MacNotice(
                    id: "decision-\(item.id.uuidString)",
                    title: "Cantrip — \(title)",
                    body: item.contextSummary.isEmpty ? body : item.contextSummary,
                    sessionID: origin.id.uuidString,
                    sound: true
                ))
            }
        }
    }
}

// MARK: - CLI Commands (`cantrip goal ...` & `cantrip lease ...`)

extension CantripCLI {
    static func goal(_ args: [String]) throws -> Int32 {
        let jsonOut = args.contains("--json")
        let filtered = args.filter { $0 != "--json" }
        let action = (filtered.first ?? "list").lowercased()
        let rest = Array(filtered.dropFirst())

        if action == "help" || action == "--help" || action == "-h" {
            print(goalUsage)
            return 0
        }

        var payload: [String: Any] = ["command": "goal", "action": action]
        switch action {
        case "list":
            break
        case "show", "resume", "cancel", "advance":
            guard let id = rest.first, UUID(uuidString: id) != nil else {
                throw Failure(message: "Usage: cantrip goal \(action) <goal-uuid> [--json]")
            }
            payload["id"] = id
        case "pause":
            guard let id = rest.first, UUID(uuidString: id) != nil else {
                throw Failure(message: "Usage: cantrip goal pause <goal-uuid> [--reason TEXT]")
            }
            payload["id"] = id
            if let idx = rest.firstIndex(of: "--reason"), idx + 1 < rest.count {
                payload["reason"] = rest[idx + 1]
            }
        case "evaluate":
            guard let id = rest.first, UUID(uuidString: id) != nil else {
                throw Failure(message: "Usage: cantrip goal evaluate <goal-uuid> [--milestone ID] [--json]")
            }
            payload["id"] = id
            if let idx = rest.firstIndex(of: "--milestone"), idx + 1 < rest.count {
                payload["milestoneID"] = rest[idx + 1]
            }
        case "create":
            let spec = try parseGoalCreate(rest)
            payload["payload"] = spec
        case "record-failure":
            guard rest.count >= 3, UUID(uuidString: rest[0]) != nil else {
                throw Failure(message: "Usage: cantrip goal record-failure <goal-uuid> <milestone-id> <error-text>")
            }
            payload["id"] = rest[0]
            payload["milestoneID"] = rest[1]
            payload["errorText"] = rest.dropFirst(2).joined(separator: " ")
        case "decisions":
            break
        case "decide":
            guard rest.count >= 2, UUID(uuidString: rest[0]) != nil else {
                throw Failure(message: "Usage: cantrip goal decide <decision-uuid> <option-id> [--json]")
            }
            payload["id"] = rest[0]
            payload["optionID"] = rest[1]
            payload["source"] = "CLI"
        case "telemetry":
            guard let id = rest.first, UUID(uuidString: id) != nil else {
                throw Failure(message: "Usage: cantrip goal telemetry <goal-uuid> [--milestone ID] [--commit SHA] [--json]")
            }
            payload["id"] = id
            if let idx = rest.firstIndex(of: "--milestone"), idx + 1 < rest.count {
                payload["milestoneID"] = rest[idx + 1]
            }
            if let idx = rest.firstIndex(of: "--commit"), idx + 1 < rest.count {
                payload["commitSHA"] = rest[idx + 1]
            }
        case "gate-check":
            payload["path"] = rest.first ?? FileManager.default.currentDirectoryPath
        default:
            throw Failure(message: "Unknown goal subcommand '\(action)'. Run `cantrip goal help`.")
        }

        let reply = try request(payload, timeout: 120)
        if let err = reply["error"] as? String {
            throw Failure(message: err)
        }
        if jsonOut {
            printJSONObject(reply)
            return 0
        }
        if action == "list", let goals = reply["goals"] as? [[String: Any]] {
            if goals.isEmpty {
                print("No goals.")
            } else {
                for g in goals {
                    let id = (g["id"] as? String ?? "").prefix(8)
                    let title = g["title"] as? String ?? "Untitled"
                    let status = g["status"] as? String ?? "?"
                    let passed = g["passedCount"] as? Int ?? 0
                    let total = g["totalMilestones"] as? Int ?? 0
                    print("\(id)  [\(status)]  \(passed)/\(total)  \(title)")
                }
            }
            return 0
        }
        if action == "decisions", let decisions = reply["decisions"] as? [[String: Any]] {
            if decisions.isEmpty {
                print("No pending decisions.")
            } else {
                for d in decisions {
                    let id = (d["id"] as? String ?? "").prefix(8)
                    let status = d["status"] as? String ?? "?"
                    let title = d["title"] as? String ?? "Untitled"
                    let opts = (d["options"] as? [[String: Any]] ?? [])
                        .compactMap { $0["id"] as? String }
                        .joined(separator: "|")
                    print("\(id)  [\(status)]  \(title)  (\(opts))")
                }
            }
            return 0
        }
        if action == "gate-check" {
            let status = reply["status"] as? String ?? "?"
            let label = reply["label"] as? String ?? "pre-merge gate"
            let detail = reply["detail"] as? String
            print("\(label): \(status)" + (detail.map { " — \($0)" } ?? ""))
            return (reply["ok"] as? Bool == false) ? 1 : 0
        }
        if let goal = reply["goal"] as? [String: Any] {
            let id = goal["id"] as? String ?? ""
            let title = goal["title"] as? String ?? ""
            let status = goal["status"] as? String ?? ""
            print("\(title) (\(id)) — \(status)")
            if let reason = goal["tripReason"] as? String {
                let detail = goal["tripDetail"] as? String ?? ""
                print("  Circuit breaker: \(reason)\(detail.isEmpty ? "" : " — \(detail)")")
            }
            if let milestones = goal["milestones"] as? [[String: Any]] {
                for m in milestones {
                    let mid = m["id"] as? String ?? ""
                    let mtitle = m["title"] as? String ?? ""
                    let mstatus = m["status"] as? String ?? ""
                    let waiting = m["waitingReason"] as? String
                    let suffix = waiting.map { " (\($0))" } ?? ""
                    print("  - [\(mstatus)] \(mid): \(mtitle)\(suffix)")
                }
            }
            return 0
        }
        printJSONObject(reply)
        return 0
    }

    static func lease(_ args: [String]) throws -> Int32 {
        let jsonOut = args.contains("--json")
        let filtered = args.filter { $0 != "--json" }
        let action = (filtered.first ?? "list").lowercased()
        let rest = Array(filtered.dropFirst())

        if action == "help" || action == "--help" || action == "-h" {
            print(leaseUsage)
            return 0
        }

        var payload: [String: Any] = ["command": "lease", "action": action]
        var waitSeconds = 0

        switch action {
        case "list":
            break
        case "status":
            if let res = rest.first, !res.hasPrefix("--") {
                payload["resource"] = res
            }
        case "acquire":
            guard let resource = rest.first, !resource.hasPrefix("--") else {
                throw Failure(message: "Usage: cantrip lease acquire <resource> [--capacity N] [--ttl SEC] [--owner TEXT] [--tab UUID] [--pid PID] [--memory-guarded] [--wait SEC] [--json]")
            }
            payload["resource"] = resource
            var idx = 1
            while idx < rest.count {
                let flag = rest[idx]
                switch flag {
                case "--capacity":
                    guard idx + 1 < rest.count, let v = Int(rest[idx + 1]) else { throw Failure(message: "--capacity requires an integer.") }
                    payload["capacity"] = v; idx += 2
                case "--ttl":
                    guard idx + 1 < rest.count, let v = Int(rest[idx + 1]) else { throw Failure(message: "--ttl requires seconds.") }
                    payload["ttl"] = v; idx += 2
                case "--owner":
                    guard idx + 1 < rest.count else { throw Failure(message: "--owner requires text.") }
                    payload["owner"] = rest[idx + 1]; idx += 2
                case "--tab":
                    guard idx + 1 < rest.count else { throw Failure(message: "--tab requires a UUID.") }
                    payload["tabID"] = rest[idx + 1]; idx += 2
                case "--goal":
                    guard idx + 1 < rest.count else { throw Failure(message: "--goal requires a UUID.") }
                    payload["goalID"] = rest[idx + 1]; idx += 2
                case "--milestone":
                    guard idx + 1 < rest.count else { throw Failure(message: "--milestone requires an ID.") }
                    payload["milestoneID"] = rest[idx + 1]; idx += 2
                case "--pid":
                    guard idx + 1 < rest.count, let v = Int(rest[idx + 1]) else { throw Failure(message: "--pid requires an integer.") }
                    payload["pid"] = v; idx += 2
                case "--min-free-gb":
                    guard idx + 1 < rest.count, let v = Double(rest[idx + 1]) else { throw Failure(message: "--min-free-gb requires a number.") }
                    payload["minFreeGB"] = v; idx += 2
                case "--wait":
                    guard idx + 1 < rest.count, let v = Int(rest[idx + 1]) else { throw Failure(message: "--wait requires seconds.") }
                    waitSeconds = max(0, v); idx += 2
                case "--memory-guarded":
                    payload["memoryGuarded"] = true; idx += 1
                default:
                    throw Failure(message: "Unknown flag '\(flag)' for `cantrip lease acquire`.")
                }
            }
            if payload["tabID"] == nil, let envTab = ProcessInfo.processInfo.environment["CANTRIP_TAB_ID"] {
                payload["tabID"] = envTab
            }
        case "release":
            var idx = 0
            while idx < rest.count {
                let arg = rest[idx]
                if arg == "--all" {
                    payload["all"] = true; idx += 1
                } else if arg == "--tab", idx + 1 < rest.count {
                    payload["tabID"] = rest[idx + 1]; idx += 2
                } else if UUID(uuidString: arg) != nil {
                    payload["id"] = arg; idx += 1
                } else {
                    payload["resource"] = arg; idx += 1
                }
            }
        case "renew":
            guard let id = rest.first, UUID(uuidString: id) != nil else {
                throw Failure(message: "Usage: cantrip lease renew <lease-uuid> [--ttl SEC]")
            }
            payload["id"] = id
            if let idx = rest.firstIndex(of: "--ttl"), idx + 1 < rest.count, let v = Int(rest[idx + 1]) {
                payload["ttl"] = v
            }
        case "gate":
            let sub = (rest.first ?? "status").lowercased()
            let subRest = Array(rest.dropFirst())
            switch sub {
            case "status":
                payload["action"] = "gate-status"
                if let res = subRest.first, !res.hasPrefix("--") { payload["resource"] = res }
            case "clear":
                guard let res = subRest.first, !res.hasPrefix("--") else {
                    throw Failure(message: "Usage: cantrip lease gate clear <resource>")
                }
                payload["action"] = "gate-clear"
                payload["resource"] = res
            case "set":
                guard let res = subRest.first, !res.hasPrefix("--") else {
                    throw Failure(message: "Usage: cantrip lease gate set <resource> [--min-ram-gb N] [--min-disk-gb N] [--max-pool-pct N] [--disk-path PATH] [--gpu-lock-path PATH] [--probe-id ID] [--no-alert]")
                }
                payload["action"] = "gate-set"
                payload["resource"] = res
                var idx = 1
                while idx < subRest.count {
                    let flag = subRest[idx]
                    switch flag {
                    case "--min-ram-gb":
                        guard idx + 1 < subRest.count, let v = Double(subRest[idx + 1]) else { throw Failure(message: "--min-ram-gb needs a number.") }
                        payload["minFreeRAMGB"] = v; idx += 2
                    case "--min-disk-gb":
                        guard idx + 1 < subRest.count, let v = Double(subRest[idx + 1]) else { throw Failure(message: "--min-disk-gb needs a number.") }
                        payload["minFreeDiskGB"] = v; idx += 2
                    case "--max-pool-pct":
                        guard idx + 1 < subRest.count, let v = Double(subRest[idx + 1]) else { throw Failure(message: "--max-pool-pct needs a number.") }
                        payload["maxPoolUsagePct"] = v; idx += 2
                    case "--disk-path":
                        guard idx + 1 < subRest.count else { throw Failure(message: "--disk-path needs a path.") }
                        payload["diskPath"] = subRest[idx + 1]; idx += 2
                    case "--gpu-lock-path":
                        guard idx + 1 < subRest.count else { throw Failure(message: "--gpu-lock-path needs a path.") }
                        payload["gpuLockPath"] = subRest[idx + 1]; idx += 2
                    case "--probe-id":
                        guard idx + 1 < subRest.count else { throw Failure(message: "--probe-id needs a configured probe ID.") }
                        payload["probeID"] = subRest[idx + 1]; idx += 2
                    case "--no-alert":
                        payload["alertOnHold"] = false; idx += 1
                    default:
                        throw Failure(message: "Unknown flag '\(flag)' for `cantrip lease gate set`.")
                    }
                }
            default:
                throw Failure(message: "Usage: cantrip lease gate set|status|clear ...")
            }
        default:
            throw Failure(message: "Unknown lease subcommand '\(action)'. Run `cantrip lease help`.")
        }

        let deadline = Date().addingTimeInterval(TimeInterval(waitSeconds))
        var reply = try request(payload, timeout: 15)
        while action == "acquire",
              reply["ok"] as? Bool == false,
              let reason = reply["reason"] as? String,
              reason == "capacity" || reason == "memory_pressure" || reason == "hardware_gate",
              Date() < deadline {
            Thread.sleep(forTimeInterval: 2.0)
            reply = try request(payload, timeout: 15)
        }

        if reply["ok"] as? Bool == false || reply["error"] != nil {
            if jsonOut { printJSONObject(reply) }
            throw Failure(message: (reply["error"] as? String) ?? "Lease request failed.")
        }
        if jsonOut {
            printJSONObject(reply)
            return 0
        }
        if action == "acquire", let lease = reply["lease"] as? [String: Any], let id = lease["id"] as? String {
            print(id)
            return 0
        }
        if action == "list" || action == "status" {
            if let mem = reply["memory"] as? [String: Any] {
                let level = mem["pressureLevel"] as? String ?? "?"
                let freeGB = mem["availableGB"] as? Double ?? 0
                let admits = (mem["admitsBuildSlot"] as? Bool ?? false) ? "admits build slots" : "deferring build slots"
                print("Memory pressure: \(level) (\(String(format: "%.1f", freeGB)) GB available · \(admits))")
            }
            let leases = reply["leases"] as? [[String: Any]] ?? []
            if leases.isEmpty {
                print("No active leases.")
            } else {
                for lease in leases {
                    let id = (lease["id"] as? String ?? "").prefix(8)
                    let res = lease["resource"] as? String ?? ""
                    let owner = lease["ownerLabel"] as? String ?? ""
                    print("\(id)  \(res)  owner=\(owner)")
                }
            }
            return 0
        }
        if let released = reply["releasedCount"] as? Int {
            print("Released \(released) lease\(released == 1 ? "" : "s").")
            return 0
        }
        if let lease = reply["lease"] as? [String: Any], let id = lease["id"] as? String {
            print("Renewed lease \(id).")
            return 0
        }
        print("OK")
        return 0
    }

    private static func parseGoalCreate(_ args: [String]) throws -> String {
        if let fileIdx = args.firstIndex(of: "--file"), fileIdx + 1 < args.count {
            return try String(contentsOfFile: args[fileIdx + 1], encoding: .utf8)
        }
        var title: String?
        var summary = ""
        var milestonesRaw: String?
        var budget: [String: Any] = [:]
        var idx = 0
        while idx < args.count {
            switch args[idx] {
            case "--title":
                guard idx + 1 < args.count else { throw Failure(message: "--title requires text.") }
                title = args[idx + 1]; idx += 2
            case "--summary":
                guard idx + 1 < args.count else { throw Failure(message: "--summary requires text.") }
                summary = args[idx + 1]; idx += 2
            case "--milestones-json":
                guard idx + 1 < args.count else { throw Failure(message: "--milestones-json requires JSON.") }
                milestonesRaw = args[idx + 1]; idx += 2
            case "--max-iterations":
                guard idx + 1 < args.count, let v = Int(args[idx + 1]) else { throw Failure(message: "--max-iterations requires an integer.") }
                budget["maxIterations"] = v; idx += 2
            case "--max-wall-minutes":
                guard idx + 1 < args.count, let v = Int(args[idx + 1]) else { throw Failure(message: "--max-wall-minutes requires an integer.") }
                budget["maxWallMinutes"] = v; idx += 2
            case "--max-same-error":
                guard idx + 1 < args.count, let v = Int(args[idx + 1]) else { throw Failure(message: "--max-same-error requires an integer.") }
                budget["maxConsecutiveSameError"] = v; idx += 2
            default:
                throw Failure(message: "Unknown flag '\(args[idx])' for `cantrip goal create`.")
            }
        }
        guard let title, let milestonesRaw,
              let milestonesObj = try? JSONSerialization.jsonObject(with: Data(milestonesRaw.utf8)) as? [[String: Any]] else {
            throw Failure(message: "Usage: cantrip goal create --title \"...\" --milestones-json '[...]' | --file spec.json")
        }
        var root: [String: Any] = ["title": title, "summary": summary, "milestones": milestonesObj]
        if !budget.isEmpty { root["budget"] = budget }
        let data = try JSONSerialization.data(withJSONObject: root)
        return String(decoding: data, as: UTF8.self)
    }

    private static func printJSONObject(_ object: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    static let goalUsage = """
    Usage:
      cantrip goal list [--json]
      cantrip goal show <goal-uuid> [--json]
      cantrip goal create (--file SPEC.json | --title "..." --milestones-json '[...]')
                          [--summary "..."] [--max-iterations N] [--max-wall-minutes N] [--max-same-error N] [--json]
      cantrip goal pause <goal-uuid> [--reason "..."] [--json]
      cantrip goal resume <goal-uuid> [--json]
      cantrip goal cancel <goal-uuid> [--json]
      cantrip goal evaluate <goal-uuid> [--milestone ID] [--json]
      cantrip goal advance <goal-uuid> [--json]
      cantrip goal decisions [--json]
      cantrip goal decide <decision-uuid> <option-id> [--json]
      cantrip goal telemetry <goal-uuid> [--milestone ID] [--commit SHA] [--json]
      cantrip goal gate-check [REPO_PATH] [--json]
      cantrip goal record-failure <goal-uuid> <milestone-id> <error-text> [--json]
    """

    static let leaseUsage = """
    Usage:
      cantrip lease list [--json]
      cantrip lease status [RESOURCE] [--json]
      cantrip lease acquire <resource> [--capacity N] [--ttl SEC] [--owner TEXT]
                            [--tab UUID] [--goal UUID] [--milestone ID] [--pid PID]
                            [--memory-guarded] [--min-free-gb N] [--wait SEC] [--json]
      cantrip lease release (<lease-uuid> | <resource> [--all] | --tab UUID) [--json]
      cantrip lease renew <lease-uuid> [--ttl SEC] [--json]
    """
}
