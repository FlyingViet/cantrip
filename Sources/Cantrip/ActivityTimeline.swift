import Foundation

/// One chronologically ordered entry in a turn's Activity Inspector timeline.
/// When an in-flight activity (build, test, tool step, subagent, or agent consultation) finishes,
/// its `timelineAt` and `sequence` advance to the exact completion moment so the reasoning/activity
/// timeline always reflects true chronological finish order rather than floating entries out of order.
struct TurnActivityEvent: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, Equatable {
        case reasoning
        case step
        case build
        case consultation
        case subagent
        case note
    }

    static let maxLogBytes = 12_288
    static let maxDetailBytes = 8_192

    var id: String
    var kind: Kind
    var title: String
    var detail: String?
    var state: String
    var startedAt: Date?
    var finishedAt: Date?
    /// Chronological placement timestamp: `startedAt` while active, `finishedAt` once terminal.
    var timelineAt: Date
    /// Monotonic per-turn tie-breaker assigned at creation and bumped at completion.
    var sequence: Int
    var durationSeconds: Double?
    var toolName: String?
    var exitCode: Int?
    var project: String?
    var isTransfer: Bool?
    var agentName: String?
    var agentAccent: String?
    var delegationID: String?
    var tabID: String?
    var isAsk: Bool?
    var fullOutput: String?
    var logText: String?
    var stepNumber: Int?
    var activityID: String?

    var isActive: Bool {
        state == "running" || state == "working" || state == "needsInput" || state == "queued" || state == "idle"
    }

    var isFailed: Bool {
        state == "failed"
    }

    var snapshot: [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "kind": kind.rawValue,
            "title": title,
            "state": state,
            "timelineAt": timelineAt.timeIntervalSince1970,
            "sequence": sequence,
        ]
        if let detail, !detail.isEmpty { obj["detail"] = detail }
        if let startedAt { obj["startedAt"] = startedAt.timeIntervalSince1970 }
        if let finishedAt { obj["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if let durationSeconds { obj["durationSeconds"] = durationSeconds }
        if let toolName, !toolName.isEmpty { obj["toolName"] = toolName }
        if let exitCode { obj["exitCode"] = exitCode }
        if let project, !project.isEmpty { obj["project"] = project }
        if let isTransfer { obj["isTransfer"] = isTransfer }
        if let agentName, !agentName.isEmpty { obj["agentName"] = agentName }
        if let agentAccent, !agentAccent.isEmpty { obj["agentAccent"] = agentAccent }
        if let delegationID, !delegationID.isEmpty { obj["delegationID"] = delegationID }
        if let tabID, !tabID.isEmpty { obj["tabID"] = tabID }
        if let isAsk { obj["isAsk"] = isAsk }
        if let fullOutput, !fullOutput.isEmpty { obj["fullOutput"] = fullOutput }
        if let logText, !logText.isEmpty { obj["logText"] = logText }
        if let stepNumber { obj["stepNumber"] = stepNumber }
        if let activityID, !activityID.isEmpty { obj["activityID"] = activityID }
        return obj
    }

    /// Compact snapshot used under `steps=summary` / `reasoning=summary` so coding turns with large
    /// build logs, tool outputs, or reasoning blocks stay well under `RemoteHistory.recentPageBytes`.
    /// Stripped step/build bodies remain fetchable on demand via `GET …/messages/<id>/steps/<stepID>`
    /// (signaled by `detailBytes`), and stripped reasoning bodies via `GET …/messages/<id>/reasoning`.
    func summarySnapshot(stripStepBodies: Bool, stripReasoningBodies: Bool) -> [String: Any] {
        guard stripStepBodies || stripReasoningBodies else { return snapshot }
        var obj: [String: Any] = [
            "id": id,
            "kind": kind.rawValue,
            "title": stripStepBodies ? RemoteHistory.preview(title, bytes: RemoteHistory.summaryTitleBytes) : title,
            "state": state,
            "timelineAt": timelineAt.timeIntervalSince1970,
            "sequence": sequence,
        ]
        if let startedAt { obj["startedAt"] = startedAt.timeIntervalSince1970 }
        if let finishedAt { obj["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if let durationSeconds { obj["durationSeconds"] = durationSeconds }
        if let toolName, !toolName.isEmpty { obj["toolName"] = toolName }
        if let exitCode { obj["exitCode"] = exitCode }
        if let project, !project.isEmpty { obj["project"] = project }
        if let isTransfer { obj["isTransfer"] = isTransfer }
        if let agentName, !agentName.isEmpty { obj["agentName"] = agentName }
        if let agentAccent, !agentAccent.isEmpty { obj["agentAccent"] = agentAccent }
        if let delegationID, !delegationID.isEmpty { obj["delegationID"] = delegationID }
        if let tabID, !tabID.isEmpty { obj["tabID"] = tabID }
        if let isAsk { obj["isAsk"] = isAsk }
        if let stepNumber { obj["stepNumber"] = stepNumber }
        if let activityID, !activityID.isEmpty { obj["activityID"] = activityID }

        switch kind {
        case .step:
            let detailBytes = (detail?.utf8.count ?? 0) + (logText?.utf8.count ?? 0)
            if stripStepBodies && detailBytes > RemoteHistory.inlineStepBytes {
                obj["detailBytes"] = detailBytes
            } else {
                if let detail, !detail.isEmpty { obj["detail"] = detail }
                if let logText, !logText.isEmpty { obj["logText"] = logText }
            }
        case .build:
            if let detail, !detail.isEmpty {
                obj["detail"] = stripStepBodies ? Self.clipped(detail, maxBytes: 256) : detail
            }
            let logBytes = logText?.utf8.count ?? 0
            if stripStepBodies && logBytes > RemoteHistory.inlineStepBytes {
                obj["detailBytes"] = logBytes
            } else if let logText, !logText.isEmpty {
                obj["logText"] = logText
            }
        case .reasoning:
            // All clients already backfill reasoning step text from `message.reasoning` (inline when
            // `reasoning=summary` is off, or on-demand via `…/reasoning` when on), so never duplicate
            // full reasoning prose a third time inside `activityTimeline`.
            if !stripStepBodies && !stripReasoningBodies, let detail, !detail.isEmpty {
                obj["detail"] = detail
            }
        case .consultation:
            if let detail, !detail.isEmpty {
                obj["detail"] = stripStepBodies ? Self.clipped(detail, maxBytes: 512) : detail
            }
            if let fullOutput, !fullOutput.isEmpty {
                obj["fullOutput"] = stripStepBodies ? Self.clipped(fullOutput, maxBytes: 4_096) : fullOutput
            }
        case .subagent, .note:
            if let detail, !detail.isEmpty {
                obj["detail"] = stripStepBodies ? Self.clipped(detail, maxBytes: RemoteHistory.inlineStepBytes) : detail
            }
            if let logText, !logText.isEmpty, !stripStepBodies {
                obj["logText"] = logText
            }
        }
        return obj
    }

    static func clipped(_ text: String?, maxBytes: Int, keepTail: Bool = false) -> String? {
        guard let raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        guard raw.utf8.count > maxBytes else { return raw }
        if keepTail {
            var idx = raw.utf8.index(raw.utf8.endIndex, offsetBy: -maxBytes)
            while idx < raw.utf8.endIndex, idx.samePosition(in: raw.unicodeScalars) == nil {
                idx = raw.utf8.index(after: idx)
            }
            return "…\n" + String(raw[idx...])
        }
        var idx = raw.utf8.index(raw.utf8.startIndex, offsetBy: maxBytes)
        while idx > raw.utf8.startIndex, idx.samePosition(in: raw.unicodeScalars) == nil {
            idx = raw.utf8.index(before: idx)
        }
        return String(raw[..<idx]) + "…"
    }
}

extension BuildRun {
    /// Structured snapshot for clients' `Inspector -> Activity` tab (builds, resolved failures, logs).
    func activitySnapshot(logText: String? = nil) -> [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "title": title,
            "verb": verb,
            "state": state.rawValue,
            "startedAt": startedAt.timeIntervalSince1970,
            "isTransfer": isTransfer,
        ]
        if let project, !project.isEmpty { obj["project"] = project }
        if let finishedAt { obj["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if let duration { obj["duration"] = duration }
        if let exitCode { obj["exitCode"] = exitCode }
        if let expectedSeconds { obj["expectedSeconds"] = expectedSeconds }
        if let timedRuns { obj["timedRuns"] = timedRuns }
        if let queue, !queue.isEmpty { obj["queue"] = queue }
        if let step { obj["step"] = ["current": step.current, "total": step.total] }
        if let log = TurnActivityEvent.clipped(logText, maxBytes: TurnActivityEvent.maxLogBytes, keepTail: true) {
            obj["logText"] = log
        }
        return obj
    }
}

extension ChatMessage {
    /// Returns the next monotonic sequence number for this turn's activity timeline.
    mutating func nextActivitySequence() -> Int {
        nextTimelineSequence += 1
        return nextTimelineSequence
    }

    /// Synchronizes reasoning steps into `activityTimeline`, preserving original timestamps/sequences
    /// for existing blocks and assigning fresh sequence numbers when new reasoning blocks begin.
    mutating func recordReasoningTimeline(at date: Date = Date()) {
        let blocks = reasoningBlocks
        guard !blocks.isEmpty else { return }
        let steps = ReasoningStep.steps(from: blocks)
        guard !steps.isEmpty else { return }
        for (idx, step) in steps.enumerated() {
            let eventID = "reasoning:\(idx + 1)"
            let blockTime = idx < reasoningTimes.count ? reasoningTimes[idx] : date
            let clippedBody = TurnActivityEvent.clipped(step.text, maxBytes: TurnActivityEvent.maxDetailBytes)
            if let existingIdx = activityTimeline.firstIndex(where: { $0.id == eventID }) {
                activityTimeline[existingIdx].title = step.title
                activityTimeline[existingIdx].detail = clippedBody
                activityTimeline[existingIdx].stepNumber = idx + 1
            } else {
                let seq = nextActivitySequence()
                activityTimeline.append(TurnActivityEvent(
                    id: eventID,
                    kind: .reasoning,
                    title: step.title,
                    detail: clippedBody,
                    state: "completed",
                    startedAt: blockTime,
                    finishedAt: blockTime,
                    timelineAt: blockTime,
                    sequence: seq,
                    stepNumber: idx + 1
                ))
            }
        }
    }

    /// Records or updates a tool/subagent step in `activityTimeline`.
    /// When a running step transitions to a terminal state, its `timelineAt` and `sequence`
    /// move to the completion moment so completed items inline at their true finish point.
    mutating func recordStepTimeline(_ activity: ToolActivity, at date: Date = Date()) {
        let isSubagent = activity.subagent != nil
        let eventID = isSubagent ? "subagent:\(activity.id)" : "step:\(activity.id)"
        let stateStr: String = {
            if let sub = activity.subagent { return sub.status.rawValue }
            switch activity.state {
            case .running: return "running"
            case .succeeded: return "succeeded"
            case .failed: return "failed"
            case .cancelled: return "cancelled"
            }
        }()
        let title = activity.subagent?.name.isEmpty == false ? activity.subagent!.name : activity.title
        let detail = activity.subagent?.summary.isEmpty == false
            ? activity.subagent?.summary
            : TurnActivityEvent.clipped(activity.terminalCommand ?? activity.input, maxBytes: 1_024)
        let logText = TurnActivityEvent.clipped(activity.outputTail ?? activity.output, maxBytes: TurnActivityEvent.maxLogBytes, keepTail: true)
        let started = activity.subagent?.startedAt ?? activity.startedAt ?? date
        let finished = activity.subagent?.finishedAt ?? activity.finishedAt
        let isTerminal = stateStr != "running" && stateStr != "queued" && stateStr != "idle"

        if let idx = activityTimeline.firstIndex(where: { $0.id == eventID }) {
            let wasActive = activityTimeline[idx].isActive
            activityTimeline[idx].title = title
            if let detail { activityTimeline[idx].detail = detail }
            activityTimeline[idx].state = stateStr
            activityTimeline[idx].toolName = activity.toolName
            if let logText { activityTimeline[idx].logText = logText }
            if isTerminal {
                let end = finished ?? date
                activityTimeline[idx].finishedAt = end
                activityTimeline[idx].durationSeconds = max(0, end.timeIntervalSince(activityTimeline[idx].startedAt ?? started))
                if wasActive {
                    // Inline at the exact chronological finish point inside the reasoning/activity history.
                    activityTimeline[idx].timelineAt = end
                    activityTimeline[idx].sequence = nextActivitySequence()
                }
            }
        } else {
            let end = isTerminal ? (finished ?? date) : nil
            let anchor = end ?? started
            let seq = nextActivitySequence()
            activityTimeline.append(TurnActivityEvent(
                id: eventID,
                kind: isSubagent ? .subagent : .step,
                title: title,
                detail: detail,
                state: stateStr,
                startedAt: started,
                finishedAt: end,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: end.map { max(0, $0.timeIntervalSince(started)) },
                toolName: activity.toolName,
                logText: logText,
                activityID: activity.id
            ))
        }
    }

    /// Records or updates a build/test/transfer run in `activityTimeline`.
    /// When the build finishes, it settles inline at its exact completion timestamp and sequence.
    mutating func recordBuildTimeline(_ run: BuildRun, logText: String? = nil, at date: Date = Date()) {
        let eventID = "build:\(run.id)"
        let clippedLog = TurnActivityEvent.clipped(logText, maxBytes: TurnActivityEvent.maxLogBytes, keepTail: true)
        let isTerminal = run.state != .running
        let end = isTerminal ? (run.finishedAt ?? date) : nil
        let detail: String? = {
            if let q = run.queue, !q.isEmpty, run.state == .running { return "Queued · \(q)" }
            if let step = run.step, run.state == .running { return "\(run.verb) \(step.current)/\(step.total)" }
            if let project = run.project, !project.isEmpty { return project }
            return nil
        }()

        if let idx = activityTimeline.firstIndex(where: { $0.id == eventID }) {
            let wasActive = activityTimeline[idx].isActive
            activityTimeline[idx].title = run.title
            activityTimeline[idx].detail = detail
            activityTimeline[idx].state = run.state.rawValue
            activityTimeline[idx].exitCode = run.exitCode
            activityTimeline[idx].project = run.project
            activityTimeline[idx].isTransfer = run.isTransfer
            if let clippedLog { activityTimeline[idx].logText = clippedLog }
            if let end {
                activityTimeline[idx].finishedAt = end
                activityTimeline[idx].durationSeconds = run.duration ?? max(0, end.timeIntervalSince(run.startedAt))
                if wasActive {
                    activityTimeline[idx].timelineAt = end
                    activityTimeline[idx].sequence = nextActivitySequence()
                }
            }
        } else {
            let anchor = end ?? run.startedAt
            let seq = nextActivitySequence()
            activityTimeline.append(TurnActivityEvent(
                id: eventID,
                kind: .build,
                title: run.title,
                detail: detail,
                state: run.state.rawValue,
                startedAt: run.startedAt,
                finishedAt: end,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: end.map { run.duration ?? max(0, $0.timeIntervalSince(run.startedAt)) },
                exitCode: run.exitCode,
                project: run.project,
                isTransfer: run.isTransfer,
                logText: clippedLog,
                activityID: run.id
            ))
        }
    }

    /// Removes a cancelled/never-ran build from `activityTimeline`.
    mutating func removeBuildTimeline(id: String) {
        activityTimeline.removeAll { $0.id == "build:\(id)" }
    }

    /// Records or updates an agent/tab consultation (`TabAsk`) in `activityTimeline`.
    /// When the consultation completes, it inlines at its exact completion point inside the turn's history.
    mutating func recordConsultationTimeline(_ card: CantripHomeHandoffResult, at date: Date = Date()) {
        let eventID = "consult:\(card.delegationID.uuidString)"
        let name = card.tabTitle.isEmpty ? "Specialist Agent" : card.tabTitle
        let title = card.isAsk ? "Consulted @\(name)" : name
        let isTerminal = card.state != .working && card.state != .needsInput
        let end = isTerminal ? (card.finishedAt ?? date) : nil
        let output = TurnActivityEvent.clipped(card.fullOutput ?? card.detail, maxBytes: 16_384)
        let summary = card.summary.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = activityTimeline.firstIndex(where: { $0.id == eventID }) {
            let wasActive = activityTimeline[idx].isActive
            activityTimeline[idx].title = title
            if !summary.isEmpty { activityTimeline[idx].detail = summary }
            activityTimeline[idx].state = card.state.rawValue
            activityTimeline[idx].agentName = name
            activityTimeline[idx].agentAccent = card.agentAccent
            activityTimeline[idx].tabID = card.tabID.uuidString
            activityTimeline[idx].isAsk = card.isAsk
            if let output { activityTimeline[idx].fullOutput = output }
            if let end {
                activityTimeline[idx].finishedAt = end
                activityTimeline[idx].durationSeconds = max(0, end.timeIntervalSince(card.startedAt))
                if wasActive {
                    activityTimeline[idx].timelineAt = end
                    activityTimeline[idx].sequence = nextActivitySequence()
                }
            }
        } else {
            let anchor = end ?? card.startedAt
            let seq = nextActivitySequence()
            activityTimeline.append(TurnActivityEvent(
                id: eventID,
                kind: .consultation,
                title: title,
                detail: summary.isEmpty ? nil : summary,
                state: card.state.rawValue,
                startedAt: card.startedAt,
                finishedAt: end,
                timelineAt: anchor,
                sequence: seq,
                durationSeconds: end.map { max(0, $0.timeIntervalSince(card.startedAt)) },
                agentName: name,
                agentAccent: card.agentAccent,
                delegationID: card.delegationID.uuidString,
                tabID: card.tabID.uuidString,
                isAsk: card.isAsk,
                fullOutput: output
            ))
        }
    }

    /// Returns this turn's chronologically ordered activity timeline (using persisted `activityTimeline`
    /// when present, and synthesizing missing entries for builds/reasoning/steps from older transcripts).
    var orderedActivityTimeline: [TurnActivityEvent] {
        var events = activityTimeline
        var seenIDs = Set(events.map(\.id))
        var syntheticSeq = (events.map(\.sequence).max() ?? 0) + 1

        // Ensure every build run is represented even on transcripts recorded before activityTimeline.
        for run in builds {
            let eid = "build:\(run.id)"
            guard !seenIDs.contains(eid) else { continue }
            seenIDs.insert(eid)
            let logText = activities.first(where: { $0.id == run.id }).flatMap { $0.outputTail ?? $0.output }
            let anchor = run.finishedAt ?? run.startedAt
            events.append(TurnActivityEvent(
                id: eid,
                kind: .build,
                title: run.title,
                detail: run.project,
                state: run.state.rawValue,
                startedAt: run.startedAt,
                finishedAt: run.finishedAt,
                timelineAt: anchor,
                sequence: syntheticSeq,
                durationSeconds: run.duration,
                exitCode: run.exitCode,
                project: run.project,
                isTransfer: run.isTransfer,
                logText: TurnActivityEvent.clipped(logText, maxBytes: TurnActivityEvent.maxLogBytes, keepTail: true),
                activityID: run.id
            ))
            syntheticSeq += 1
        }

        // Ensure reasoning steps exist for messages whose reasoning predates activityTimeline.
        let rSteps = ReasoningStep.steps(from: reasoningBlocks)
        for (idx, step) in rSteps.enumerated() {
            let eid = "reasoning:\(idx + 1)"
            guard !seenIDs.contains(eid) else { continue }
            seenIDs.insert(eid)
            let ts = idx < reasoningTimes.count ? reasoningTimes[idx] : (createdAt ?? Date.distantPast)
            events.append(TurnActivityEvent(
                id: eid,
                kind: .reasoning,
                title: step.title,
                detail: TurnActivityEvent.clipped(step.text, maxBytes: TurnActivityEvent.maxDetailBytes),
                state: "completed",
                startedAt: idx < reasoningTimes.count ? ts : nil,
                finishedAt: idx < reasoningTimes.count ? ts : nil,
                timelineAt: ts,
                sequence: syntheticSeq,
                stepNumber: idx + 1
            ))
            syntheticSeq += 1
        }

        // Ensure tool activities not already linked as builds are represented.
        let buildActivityIDs = Set(builds.map(\.id))
        for act in activities where !buildActivityIDs.contains(act.id) {
            let isSub = act.subagent != nil
            let eid = isSub ? "subagent:\(act.id)" : "step:\(act.id)"
            guard !seenIDs.contains(eid) else { continue }
            seenIDs.insert(eid)
            let started = act.subagent?.startedAt ?? act.startedAt
            let finished = act.subagent?.finishedAt ?? act.finishedAt
            let anchor = finished ?? started ?? createdAt ?? Date.distantPast
            let stateStr: String = {
                if let sub = act.subagent { return sub.status.rawValue }
                switch act.state {
                case .running: return "running"
                case .succeeded: return "succeeded"
                case .failed: return "failed"
                case .cancelled: return "cancelled"
                }
            }()
            events.append(TurnActivityEvent(
                id: eid,
                kind: isSub ? .subagent : .step,
                title: act.subagent?.name.isEmpty == false ? act.subagent!.name : act.title,
                detail: act.subagent?.summary ?? TurnActivityEvent.clipped(act.terminalCommand ?? act.input, maxBytes: 1_024),
                state: stateStr,
                startedAt: started,
                finishedAt: finished,
                timelineAt: anchor,
                sequence: syntheticSeq,
                durationSeconds: (started != nil && finished != nil) ? max(0, finished!.timeIntervalSince(started!)) : nil,
                toolName: act.toolName,
                logText: TurnActivityEvent.clipped(act.outputTail ?? act.output, maxBytes: TurnActivityEvent.maxLogBytes, keepTail: true),
                activityID: act.id
            ))
            syntheticSeq += 1
        }

        return events.sorted { lhs, rhs in
            if lhs.timelineAt != rhs.timelineAt {
                return lhs.timelineAt < rhs.timelineAt
            }
            return lhs.sequence < rhs.sequence
        }
    }
}
