import Foundation

/// A long autonomous turn sends its whole context again with every model call, so its cost is
/// roughly calls × context size. The backend compacts by itself only near its own ceiling (Claude
/// Code at about 365K tokens), which leaves a long turn averaging over 200K tokens a call.
///
/// A context checkpoint cuts the turn into segments at a lower ceiling: Cantrip asks the agent,
/// between tool calls, for a compact checkpoint (goal, state, evidence, open waits, workspace,
/// unresolved findings, next steps), then continues the same run in a new backend session that
/// starts from the checkpoint and the original request. The run, its queue, its waits and its
/// leases carry on; only the model's context is replaced.
struct ContextCheckpointPolicy: Equatable, Sendable {
    var enabled = true
    /// Tokens in the root agent's latest model call at which a long segment is checkpointed.
    var contextTokens = 180_000
    /// A segment with fewer tool calls is never checkpointed: a short turn on a large context
    /// costs less than the switch, and a new segment needs room to work. Recorded long turns pass
    /// `contextTokens` after 20 to 26 calls; a minimum of 40 held every one of them back until the
    /// context was at about 245,000 tokens.
    var minToolCalls = 25
    /// Backstops for a segment whose context stays under `contextTokens`. They apply only while
    /// the context is at least `floorTokens`: replacing a small context saves nothing.
    var toolCalls = 150
    var inputTokens = 40_000_000
    var wallSeconds: TimeInterval = 60 * 60
    var floorTokens = 100_000
    /// Tool calls between two requests in one segment (a held lease, an ignored request).
    var retrySpacing = 20
    var maxRequestsPerSegment = 3
    /// The tab waits to move to another device: asked at the next step, whatever the context holds.
    var moving = false

    enum Key {
        static let enabled = "contextCheckpointsEnabled"
        static let contextTokens = "contextCheckpointTokens"
        static let minToolCalls = "contextCheckpointMinToolCalls"
        static let toolCalls = "contextCheckpointToolCalls"
        static let inputTokens = "contextCheckpointInputTokens"
        static let wallMinutes = "contextCheckpointWallMinutes"
        static let floorTokens = "contextCheckpointFloorTokens"
    }

    static let contextTokenRange = 40_000...900_000
    static let minToolCallRange = 5...500

    /// The saved thresholds (Settings > Home & tabs for the first two; the rest are defaults keys).
    static func standard(_ defaults: UserDefaults = CantripPaths.defaults) -> Self {
        var policy = Self()
        func number(_ key: String, _ range: ClosedRange<Int>) -> Int? {
            guard defaults.object(forKey: key) != nil else { return nil }
            let value = defaults.integer(forKey: key)
            return range.contains(value) ? value : nil
        }
        if defaults.object(forKey: Key.enabled) != nil { policy.enabled = defaults.bool(forKey: Key.enabled) }
        if let value = number(Key.contextTokens, contextTokenRange) { policy.contextTokens = value }
        if let value = number(Key.minToolCalls, minToolCallRange) { policy.minToolCalls = value }
        if let value = number(Key.toolCalls, 10...5_000) { policy.toolCalls = value }
        if let value = number(Key.inputTokens, 1_000_000...2_000_000_000) { policy.inputTokens = value }
        if let value = number(Key.wallMinutes, 5...1_440) { policy.wallSeconds = TimeInterval(value * 60) }
        if let value = number(Key.floorTokens, 0...900_000) { policy.floorTokens = value }
        return policy
    }

    /// Why a segment is checkpointed. Fixed words: they go to telemetry.
    enum Reason: String, Codable, Sendable {
        case context, toolCalls, inputTokens, wallTime, move

        var phrase: String {
            switch self {
            case .context: "its context has grown large"
            case .toolCalls: "it has run many steps on one context"
            case .inputTokens: "it has re-sent its context many times"
            case .wallTime: "it has run a long time on one context"
            case .move: "this tab is about to move to another device"
            }
        }
    }

    /// One segment's counters: everything since the turn started or since its last checkpoint.
    struct Segment: Equatable, Sendable {
        var toolCalls = 0
        /// Input tokens of every model call in the segment, cached ones included.
        var inputTokens = 0
        /// Tokens in the root agent's latest model call; nil until the backend reports one.
        var contextTokens: Int?
        var wallSeconds: TimeInterval = 0
    }

    func due(_ segment: Segment) -> Reason? {
        if moving { return segment.toolCalls > 0 ? .move : nil }
        guard enabled, segment.toolCalls >= minToolCalls, let context = segment.contextTokens else { return nil }
        if context >= contextTokens { return .context }
        guard context >= floorTokens else { return nil }
        if segment.toolCalls >= toolCalls { return .toolCalls }
        if segment.inputTokens >= inputTokens { return .inputTokens }
        if segment.wallSeconds >= wallSeconds { return .wallTime }
        return nil
    }
}

/// One segment of a checkpointed turn, as telemetry keeps it: counts only.
struct ContextCheckpointSegmentRecord: Codable, Equatable, Sendable {
    /// 0 for the turn's first segment; each checkpoint starts the next.
    var index: Int
    var toolCalls: Int
    var modelCalls: Int
    var inputTokens: Int
    /// Tokens in the root agent's first and largest model call of the segment.
    var firstContextTokens: Int?
    var peakContextTokens: Int?
    var wallMS: Int
    /// Why the segment ended in a checkpoint; nil for the segment the turn finished in.
    var endedBy: ContextCheckpointPolicy.Reason?
    /// True when a context size in this segment was estimated by Cantrip, not reported by the
    /// backend (`BackendTurnCapabilities.ContextUsage.estimated`); absent otherwise.
    var estimated: Bool?
}

/// The checkpoint engine: one running turn's segment counters and where its checkpoint stands.
/// It reads normalized turn events (`TurnEvent`) and answers each with the decisions the host
/// must carry out (`CheckpointDecision`). Nothing in it knows a backend or a host: the Windows
/// host runs the same engine (`checkpointEngine.ts`) and both replay the fixtures in
/// `Specs/turn-events/fixtures/`.
struct ContextCheckpointMonitor {
    enum Phase: Equatable {
        case watching
        /// The request is in the turn. The checkpoint is read from what the agent writes after
        /// it and after the last tool call it starts.
        case requested(ContextCheckpointPolicy.Reason)
        /// The checkpoint came back incomplete and the agent was asked once to write it again.
        case repairing(ContextCheckpointPolicy.Reason)
        /// A complete checkpoint is waiting for the host to replace the session.
        case switching(ContextCheckpointPolicy.Reason)
        /// A checkpoint failed in this run: the rest of it keeps its context.
        case off
    }

    private(set) var index = 0
    private(set) var finished: [ContextCheckpointSegmentRecord] = []
    private(set) var phase = Phase.watching
    private var started: Date
    private var tools = Set<String>()
    private var modelCalls = 0
    private var inputTokens = 0
    private var contextTokens: Int?
    private var firstContextTokens: Int?
    private var peakContextTokens: Int?
    private var estimated = false
    private var requests = 0
    private var nextRequestAtTools = 0
    private var moveAsked = false
    /// A `request` decision the host has not answered yet.
    private var pending: ContextCheckpointPolicy.Reason?
    /// What the agent wrote since the request and its last tool call.
    private var tail = ""

    init(started: Date = Date()) { self.started = started }

    var checkpoints: Int { finished.count }

    /// Reply text matters only while a checkpoint is expected: the host skips `.text` otherwise.
    var wantsText: Bool {
        switch phase {
        case .requested, .repairing: true
        case .watching, .switching, .off: false
        }
    }

    func segment(now: Date = Date()) -> ContextCheckpointPolicy.Segment {
        .init(toolCalls: tools.count, inputTokens: inputTokens, contextTokens: contextTokens,
              wallSeconds: max(0, now.timeIntervalSince(started)))
    }

    private mutating func lapse(_ policy: ContextCheckpointPolicy) {
        phase = .watching
        nextRequestAtTools = tools.count + policy.retrySpacing
    }

    /// One normalized event of the turn; the decisions are the host's to carry out, in order.
    mutating func handle(_ event: TurnEvent, policy: @autoclosure () -> ContextCheckpointPolicy,
                         capabilities: BackendTurnCapabilities, now: Date = Date()) -> [CheckpointDecision] {
        switch event {
        case .toolStarted(let id, _):
            guard tools.insert(id).inserted, case .requested = phase else { return [] }
            // A step started after the request: a checkpoint written before it is stale.
            tail = ""
            guard tools.count >= nextRequestAtTools else { return [] }
            lapse(policy())
            return [.lapse]
        case .toolEnded:
            return []
        case .modelCall(let input, _, _, let subagent, let wasEstimated):
            modelCalls += 1
            inputTokens += input ?? 0
            if wasEstimated { estimated = true }
            guard !subagent, let input else { return [] }
            contextTokens = input
            firstContextTokens = firstContextTokens ?? input
            peakContextTokens = max(peakContextTokens ?? 0, input)
            return []
        case .text(let text):
            if wantsText { tail += text }
            return []
        case .safePoint(let backgroundWork, let pendingInput, let deliverable):
            guard phase == .watching, pending == nil else { return [] }
            let policy = policy()
            // The first request for a move waits for no spacing an earlier request left behind.
            guard policy.moving ? !moveAsked || tools.count >= nextRequestAtTools
                    : requests < policy.maxRequestsPerSegment && tools.count >= nextRequestAtTools,
                  let reason = policy.due(segment(now: now)), capabilities.supportsCheckpoints, deliverable else { return [] }
            // Put off, not dropped: asked again some tool calls later.
            nextRequestAtTools = tools.count + policy.retrySpacing
            moveAsked = reason == .move
            if backgroundWork { return [.defer(reason, why: .backgroundWork)] }
            if pendingInput { return [.defer(reason, why: .pendingInput)] }
            pending = reason
            return [.request(reason, channel: capabilities.noteDelivery)]
        case .hold(let why):
            if let reason = pending {
                pending = nil
                return [.defer(reason, why: why)]
            }
            guard case .switching = phase else { return [] }
            lapse(policy())
            return [.carryOn(why == .backgroundWork ? .backgroundWork : .lease)]
        case .noteDelivery(.sent):
            guard let reason = pending else { return [] }
            pending = nil
            phase = .requested(reason)
            requests += 1
            nextRequestAtTools = tools.count + policy().retrySpacing
            tail = ""
            return []
        case .noteDelivery(.failed):
            if pending != nil {
                pending = nil
                nextRequestAtTools = tools.count + policy().retrySpacing
                return [.lapse]
            }
            guard case .requested = phase else { return [] }
            lapse(policy())
            return [.lapse]
        case .turnEnded(let backgroundWork):
            pending = nil
            let reason: ContextCheckpointPolicy.Reason
            let repaired: Bool
            switch phase {
            case .requested(let why): (reason, repaired) = (why, false)
            case .repairing(let why): (reason, repaired) = (why, true)
            case .watching, .switching, .off: return [.finish]
            }
            switch ContextCheckpoint.parse(tail) {
            case .valid(let block):
                if backgroundWork {
                    lapse(policy())
                    return [.carryOn(.backgroundWork)]
                }
                phase = .switching(reason)
                return [.switchSession(reason, segment: index + 1, checkpoint: block)]
            case .none where !repaired:
                phase = .watching
                return [.finish]
            case .incomplete(let missing) where !repaired:
                phase = .repairing(reason)
                tail = ""
                return [.repair(missing: missing)]
            case .none, .incomplete:
                // Never drop a context without a usable checkpoint: this run keeps its session.
                phase = .off
                return [.carryOn(.incomplete)]
            }
        case .sessionReset:
            guard case .switching(let reason) = phase else { return [] }
            finished.append(record(endedBy: reason, now: now))
            index += 1
            started = now
            tools.removeAll(keepingCapacity: true)
            modelCalls = 0
            inputTokens = 0
            contextTokens = nil
            firstContextTokens = nil
            peakContextTokens = nil
            estimated = false
            requests = 0
            nextRequestAtTools = 0
            moveAsked = false
            tail = ""
            phase = .watching
            return [.checkpointWritten(reason, segment: index)]
        }
    }

    private func record(endedBy reason: ContextCheckpointPolicy.Reason?, now: Date) -> ContextCheckpointSegmentRecord {
        .init(index: index, toolCalls: tools.count, modelCalls: modelCalls, inputTokens: inputTokens,
              firstContextTokens: firstContextTokens, peakContextTokens: peakContextTokens,
              wallMS: max(0, Int((now.timeIntervalSince(started) * 1000).rounded())), endedBy: reason,
              estimated: estimated ? true : nil)
    }

    /// The reply so far ends in a checkpoint that can be used, and one was asked for.
    var hasUsableCheckpoint: Bool {
        guard wantsText, case .valid = ContextCheckpoint.parse(tail) else { return false }
        return true
    }

    /// Every segment, the running one last. Nil for a turn that was never checkpointed.
    func records(now: Date = Date()) -> [ContextCheckpointSegmentRecord]? {
        finished.isEmpty ? nil : finished + [record(endedBy: nil, now: now)]
    }
}

enum ContextCheckpoint {
    static let fence = "cantrip-checkpoint"
    static let toolName = "Cantrip checkpoint"
    /// In the order the agent writes them. The first four must say something.
    static let sections = ["Goal", "State", "Open waits", "Next steps", "Evidence", "Workspace", "Unresolved"]
    static let required = Array(sections.prefix(4))
    static let originalLimit = 48_000
    static let userNotesLimit = 6_000
    static let steeringNotesLimit = 12_000
    /// The size the agent is asked to keep a checkpoint under. A request, never a cut: a longer one
    /// is carried whole, because what it says may be written nowhere else.
    static let noteTarget = "8,000"
    /// Earlier turns of the tab that go with a continued run. The checkpoint already carries what
    /// this run needs from them; the last one stays for a request that answers it ("do the second one").
    static let carriedTurns = 1

    struct Block: Equatable {
        /// The fenced block's text, trimmed.
        let text: String
        let sections: [String: String]
    }

    enum Parsed: Equatable {
        /// No checkpoint in the reply: the agent finished the task instead.
        case none
        case incomplete(missing: [String])
        case valid(Block)
    }

    /// What Cantrip knows about the tab by itself, so it never depends on the agent's memory.
    struct Facts: Equatable {
        var workdir = ""
        var branch: String?
        var waits: [String] = []
        var leases: [String] = []
        var childTabs: [String] = []
        var queuedMessages = 0
        /// What the user added to this turn after its first message, oldest first.
        var userNotes: [String] = []
        /// Steering notes it had read before it was asked for the checkpoint, oldest first.
        var steeringNotes: [String] = []
        /// What arrived once the checkpoint had been asked for, or was never read, oldest first: in full.
        var lateNotes: [String] = []
    }

    /// `notes` (oldest first) newest first, in full while they fit in `limit`; older ones cut to a line.
    static func recentNotes(_ notes: [String], limit: Int = steeringNotesLimit) -> String {
        var left = limit
        return notes.reversed().map { note in
            left -= note.count
            return "- " + (left >= 0 || note.count <= 200 ? note : String(note.prefix(200)) + "… [cut; `cantrip tab notes` has all of it]")
        }.joined(separator: "\n")
    }

    static func requestNote(_ reason: ContextCheckpointPolicy.Reason) -> String {
        """
        (Cantrip checkpoint: a note from Cantrip, not the user. This turn is long and \(reason.phrase); \
        every further step sends all of it again. Finish the step you are on and start nothing new. \
        Then write a checkpoint as the last thing in your reply and end your turn. Cantrip continues \
        this same task at once in a fresh context that holds only the original request and your \
        checkpoint, so whatever you leave out is lost. Don't wait for anything, don't ask the user \
        anything, and don't start a background agent or command before you stop; if one is still \
        running, let it finish first.

        Every later step sends the checkpoint again too, so keep it short: under about \
        \(noteTarget) characters. The new context can open files. What is already in a file, a commit \
        or a log (your notes, results, plans) stays there: give its path or hash and a line on what it \
        holds, and don't copy it. The original request is sent again in full, so don't restate it. \
        Finished work needs a line each. Write out in full only what is written nowhere else and the \
        next steps need: constraints the user added, IDs of open waits, decisions, numbers you have \
        not noted.

        Write exactly this block, each part on its own line or lines:

        ```\(fence)
        Goal: the goal in a sentence or two, and every constraint or decision that is not in the original request
        State: what is finished and verified, and what is half done (files, commits, branches)
        Open waits: every wait, scheduled step, background job, watcher or lease still open, with \
        its ID or title and what to do when it ends; "none" if there are none
        Next steps: the steps that remain, in order, starting with the very next one
        Evidence: results worth keeping: commands and their outcomes, measurements, commit hashes, \
        paths of logs and artifacts
        Workspace: the folder, git branch and worktree you work in, uncommitted changes, and \
        anything you must not touch
        Unresolved: findings, failures and open questions not settled yet; "none" if there are none
        ```

        If the whole task is already finished, ignore this note and give your final answer.)
        """
    }

    /// The last checkpoint block in `reply`.
    static func parse(_ reply: String) -> Parsed {
        let lines = reply.components(separatedBy: "\n")
        guard let open = lines.lastIndex(where: {
            let line = $0.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix("```") && line.dropFirst(3).trimmingCharacters(in: .whitespaces) == fence
        }) else { return .none }
        let rest = lines[(open + 1)...]
        let close = rest.firstIndex { $0.trimmingCharacters(in: .whitespaces) == "```" } ?? rest.endIndex
        let body = Array(lines[(open + 1)..<close])
        var found: [String: String] = [:]
        var current: String?
        for line in body {
            if let name = sections.first(where: { heading(line, is: $0) }) {
                current = name
                let value = line.trimmingCharacters(in: .whitespaces).dropFirst(name.count + 1)
                found[name] = String(value).trimmingCharacters(in: .whitespaces)
            } else if let current {
                found[current] = (found[current].map { $0 + "\n" } ?? "") + line
            }
        }
        found = found.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let missing = required.filter { (found[$0] ?? "").isEmpty }
        guard missing.isEmpty else { return .incomplete(missing: missing) }
        let text = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return .valid(Block(text: text, sections: found))
    }

    private static func heading(_ line: String, is name: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count > name.count && trimmed.lowercased().hasPrefix(name.lowercased() + ":")
    }

    static func repairPrompt(missing: [String]) -> String {
        """
        (Cantrip checkpoint: your checkpoint is missing \(missing.joined(separator: ", ")). Nothing was \
        switched yet. Write the whole ```\(fence) block again with every part filled in, as the last \
        thing in your reply, and end your turn.)
        """
    }

    /// The agent ended its turn for a checkpoint Cantrip then didn't use: the context stays.
    static func carryOnPrompt(_ why: CheckpointDecision.CarryOnReason) -> String {
        "(Cantrip checkpoint: \(why.phrase), so the context was not replaced and everything you know is still "
            + "here. Carry on with the task from your next step. Don't write another checkpoint unless Cantrip asks.)"
    }

    static func clipMiddle(_ text: String, to limit: Int) -> String {
        guard text.count > limit, limit > 200 else { return text }
        let head = limit * 3 / 4
        let tail = limit - head
        return text.prefix(head) + "\n[… \(text.count - limit) characters left out by Cantrip …]\n" + text.suffix(tail)
    }

    /// The first message of the new session: what Cantrip knows, the checkpoint, the request.
    static func continuationPrompt(original: String, checkpoint: Block, facts: Facts, segment: Int) -> String {
        var known: [String] = []
        if !facts.workdir.isEmpty {
            known.append("- Folder: \(facts.workdir)" + (facts.branch.map { " (git branch \($0))" } ?? ""))
        }
        known.append("- Open waits: " + (facts.waits.isEmpty ? "none registered with Cantrip" : facts.waits.joined(separator: "; ")))
        known.append("- Leases this tab holds: " + (facts.leases.isEmpty ? "none" : facts.leases.joined(separator: "; ")))
        if !facts.childTabs.isEmpty { known.append("- Child tabs: " + facts.childTabs.joined(separator: "; ")) }
        if facts.queuedMessages > 0 {
            known.append("- Messages queued behind this turn: \(facts.queuedMessages) (Cantrip delivers them; don't wait for them)")
        }
        var parts = [
            """
            (Cantrip continued this task in a fresh context to keep a long turn affordable. This is \
            part \(segment + 1) of the same turn, not a new request. Nothing of the earlier context is \
            here except what follows: you wrote the checkpoint below just before the switch. Trust it, \
            check the state it describes before you build on it (git status, the files and waits it \
            names), then carry on from its next steps. Open a file it points to when a step needs it. Don't redo finished work, don't start over, \
            don't ask the user to repeat anything and don't summarise the checkpoint back.)
            """,
            "What Cantrip knows about this tab right now:\n" + known.joined(separator: "\n"),
            "Your checkpoint:\n```\(fence)\n\(checkpoint.text)\n```",
        ]
        if !facts.lateNotes.isEmpty {
            parts.append("These arrived while you were writing that checkpoint, or were never read, so the checkpoint may "
                + "not mention them. Read them first; where they differ from the checkpoint, they win:\n\n"
                + facts.lateNotes.joined(separator: "\n\n"))
        }
        if !facts.steeringNotes.isEmpty {
            parts.append("Steering notes from earlier in this turn, newest first (you read them once; follow each that still applies):\n"
                + recentNotes(facts.steeringNotes))
        }
        if !facts.userNotes.isEmpty {
            let notes = clipMiddle(facts.userNotes.joined(separator: "\n\n"), to: userNotesLimit)
            parts.append("Messages the user added during this turn (already delivered once; follow any that still apply):\n" + notes)
        }
        parts.append("The original request, as it was sent:\n" + clipMiddle(original, to: originalLimit))
        return parts.joined(separator: "\n\n")
    }
}
