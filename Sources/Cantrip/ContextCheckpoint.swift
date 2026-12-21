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
    /// costs less than the switch, and a new segment needs room to work.
    var minToolCalls = 40
    /// Backstops for a segment whose context stays under `contextTokens`. They apply only while
    /// the context is at least `floorTokens`: replacing a small context saves nothing.
    var toolCalls = 150
    var inputTokens = 40_000_000
    var wallSeconds: TimeInterval = 60 * 60
    var floorTokens = 100_000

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
        case context, toolCalls, inputTokens, wallTime

        var phrase: String {
            switch self {
            case .context: "its context has grown large"
            case .toolCalls: "it has run many steps on one context"
            case .inputTokens: "it has re-sent its context many times"
            case .wallTime: "it has run a long time on one context"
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
}

/// A running turn's segment counters and where its checkpoint request stands.
struct ContextCheckpointMonitor {
    enum Phase: Equatable {
        case watching
        /// The request is in the turn. `replyOffset` is where the reply `messageID` stood when it
        /// went in: the checkpoint is read from what the agent wrote after that.
        case requested(ContextCheckpointPolicy.Reason, messageID: UUID?, replyOffset: Int)
        /// The checkpoint came back incomplete and the agent was asked once to write it again.
        case repairing(ContextCheckpointPolicy.Reason, messageID: UUID?, replyOffset: Int)
        /// A checkpoint failed in this run: the rest of it keeps its context.
        case off
    }

    /// Tool calls between two requests in one segment (a held lease, an ignored request).
    static let retrySpacing = 20
    static let maxRequestsPerSegment = 3

    private(set) var index = 0
    private(set) var finished: [ContextCheckpointSegmentRecord] = []
    var phase = Phase.watching
    private var started: Date
    private var tools = Set<String>()
    private var modelCalls = 0
    private var inputTokens = 0
    private var contextTokens: Int?
    private var firstContextTokens: Int?
    private var peakContextTokens: Int?
    private var requests = 0
    private var nextRequestAtTools = 0

    init(started: Date = Date()) { self.started = started }

    var checkpoints: Int { finished.count }

    /// A tool call the root agent or one of its agents started. True when it is new.
    @discardableResult
    mutating func tool(_ id: String) -> Bool { tools.insert(id).inserted }

    mutating func call(input: Int?, subagent: Bool) {
        modelCalls += 1
        inputTokens += input ?? 0
        guard !subagent, let input else { return }
        contextTokens = input
        firstContextTokens = firstContextTokens ?? input
        peakContextTokens = max(peakContextTokens ?? 0, input)
    }

    func segment(now: Date = Date()) -> ContextCheckpointPolicy.Segment {
        .init(toolCalls: tools.count, inputTokens: inputTokens, contextTokens: contextTokens,
              wallSeconds: max(0, now.timeIntervalSince(started)))
    }

    /// The reason to ask now, or nil: not due, already asked, or asked too recently.
    func reasonToRequest(_ policy: ContextCheckpointPolicy, now: Date = Date()) -> ContextCheckpointPolicy.Reason? {
        guard phase == .watching, requests < Self.maxRequestsPerSegment, tools.count >= nextRequestAtTools else { return nil }
        return policy.due(segment(now: now))
    }

    /// A request went out, or was put off (a lease is held, background work is running).
    mutating func asked(sent: Bool) {
        if sent { requests += 1 }
        nextRequestAtTools = tools.count + Self.retrySpacing
    }

    /// The agent has run `retrySpacing` more tool calls since the request without stopping.
    var requestOverdue: Bool {
        if case .requested = phase { return tools.count >= nextRequestAtTools }
        return false
    }

    /// The agent kept working past the request: ask again later in the segment.
    mutating func requestLapsed() {
        phase = .watching
        nextRequestAtTools = tools.count + Self.retrySpacing
    }

    private func record(endedBy reason: ContextCheckpointPolicy.Reason?, now: Date) -> ContextCheckpointSegmentRecord {
        .init(index: index, toolCalls: tools.count, modelCalls: modelCalls, inputTokens: inputTokens,
              firstContextTokens: firstContextTokens, peakContextTokens: peakContextTokens,
              wallMS: max(0, Int((now.timeIntervalSince(started) * 1000).rounded())), endedBy: reason)
    }

    /// Closes the running segment at a checkpoint and starts the next one.
    mutating func checkpointed(_ reason: ContextCheckpointPolicy.Reason, now: Date = Date()) {
        finished.append(record(endedBy: reason, now: now))
        index += 1
        started = now
        tools.removeAll(keepingCapacity: true)
        modelCalls = 0
        inputTokens = 0
        contextTokens = nil
        firstContextTokens = nil
        peakContextTokens = nil
        requests = 0
        nextRequestAtTools = 0
        phase = .watching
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

        Write exactly this block, each part on its own line or lines:

        ```\(fence)
        Goal: what the user asked for, what done means, and the constraints they set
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
    static func carryOnPrompt(_ why: String) -> String {
        "(Cantrip checkpoint: \(why), so the context was not replaced and everything you know is still "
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
            names), then carry on from its next steps. Don't redo finished work, don't start over, \
            don't ask the user to repeat anything and don't summarise the checkpoint back.)
            """,
            "What Cantrip knows about this tab right now:\n" + known.joined(separator: "\n"),
            "Your checkpoint:\n```\(fence)\n\(checkpoint.text)\n```",
        ]
        if !facts.userNotes.isEmpty {
            let notes = clipMiddle(facts.userNotes.joined(separator: "\n\n"), to: userNotesLimit)
            parts.append("Messages the user added during this turn (already delivered once; follow any that still apply):\n" + notes)
        }
        parts.append("The original request, as it was sent:\n" + clipMiddle(original, to: originalLimit))
        return parts.joined(separator: "\n\n")
    }
}
