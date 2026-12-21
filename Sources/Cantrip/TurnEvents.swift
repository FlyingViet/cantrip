import Foundation

/// The normalized turn-event contract (`Specs/turn-events/turn-events.v1.json`): what a backend
/// adapter reports about a running turn on every Cantrip host, whatever the backend's own wire
/// format. The checkpoint engine (`ContextCheckpointMonitor`) reads these and nothing else; the
/// Windows host has the same types in `turnEvents.ts`, and `make check` keeps the three in step.
enum TurnEventContract {
    static let version = 1
}

/// One normalized event of a running turn.
enum TurnEvent: Equatable {
    /// A tool call of the root agent or one of its agents began. Sent once per call ID.
    case toolStarted(id: String, subagent: Bool = false)
    case toolEnded(id: String, state: ToolEndState)
    /// One model call with the input it carried, cached tokens included. `estimated`: the host
    /// worked the size out from the transcript because the backend reports none per call.
    case modelCall(inputTokens: Int?, cachedTokens: Int? = nil, outputTokens: Int? = nil, subagent: Bool = false,
                   estimated: Bool = false)
    /// Reply text the root agent wrote.
    case text(String)
    /// A note delivered now is read by the agent before its next model call and never in the
    /// middle of a step: a root tool call has just started.
    case safePoint(backgroundWork: Bool = false, pendingInput: Bool = false, deliverable: Bool = true)
    /// The host could not act on the engine's last `request` or `switch` decision.
    case hold(HoldReason)
    case noteDelivery(NoteDeliveryState)
    case turnEnded(backgroundWork: Bool = false)
    /// The backend's session was replaced: the next message starts a new one.
    case sessionReset

    enum ToolEndState: String, CaseIterable { case succeeded, failed, cancelled }
    enum HoldReason: String, CaseIterable { case lease, backgroundWork, pendingInput }
    enum NoteDeliveryState: String, CaseIterable { case sent, failed }

    /// The contract's names, in its order.
    static let typeNames = ["toolStarted", "toolEnded", "modelCall", "text", "safePoint", "hold", "noteDelivery",
                            "turnEnded", "sessionReset"]

    var typeName: String {
        switch self {
        case .toolStarted: "toolStarted"
        case .toolEnded: "toolEnded"
        case .modelCall: "modelCall"
        case .text: "text"
        case .safePoint: "safePoint"
        case .hold: "hold"
        case .noteDelivery: "noteDelivery"
        case .turnEnded: "turnEnded"
        case .sessionReset: "sessionReset"
        }
    }

    /// The event's wire form, as the fixtures and the Windows host write it.
    var json: [String: Any] {
        var object: [String: Any] = ["type": typeName]
        switch self {
        case .toolStarted(let id, let subagent):
            object["id"] = id
            if subagent { object["subagent"] = true }
        case .toolEnded(let id, let state):
            object["id"] = id
            object["state"] = state.rawValue
        case .modelCall(let input, let cached, let output, let subagent, let estimated):
            object["inputTokens"] = input ?? NSNull()
            if let cached { object["cachedTokens"] = cached }
            if let output { object["outputTokens"] = output }
            if subagent { object["subagent"] = true }
            if estimated { object["estimated"] = true }
        case .text(let text):
            object["text"] = text
        case .safePoint(let backgroundWork, let pendingInput, let deliverable):
            if backgroundWork { object["backgroundWork"] = true }
            if pendingInput { object["pendingInput"] = true }
            if !deliverable { object["deliverable"] = false }
        case .hold(let why):
            object["why"] = why.rawValue
        case .noteDelivery(let state):
            object["state"] = state.rawValue
        case .turnEnded(let backgroundWork):
            if backgroundWork { object["backgroundWork"] = true }
        case .sessionReset:
            break
        }
        return object
    }

    init?(json object: [String: Any]) {
        func flag(_ key: String, default value: Bool = false) -> Bool { object[key] as? Bool ?? value }
        switch object["type"] as? String {
        case "toolStarted":
            guard let id = object["id"] as? String else { return nil }
            self = .toolStarted(id: id, subagent: flag("subagent"))
        case "toolEnded":
            guard let id = object["id"] as? String, let state = (object["state"] as? String).flatMap(ToolEndState.init) else { return nil }
            self = .toolEnded(id: id, state: state)
        case "modelCall":
            self = .modelCall(inputTokens: object["inputTokens"] as? Int, cachedTokens: object["cachedTokens"] as? Int,
                              outputTokens: object["outputTokens"] as? Int, subagent: flag("subagent"),
                              estimated: flag("estimated"))
        case "text":
            guard let text = object["text"] as? String else { return nil }
            self = .text(text)
        case "safePoint":
            self = .safePoint(backgroundWork: flag("backgroundWork"), pendingInput: flag("pendingInput"),
                              deliverable: flag("deliverable", default: true))
        case "hold":
            guard let why = (object["why"] as? String).flatMap(HoldReason.init) else { return nil }
            self = .hold(why)
        case "noteDelivery":
            guard let state = (object["state"] as? String).flatMap(NoteDeliveryState.init) else { return nil }
            self = .noteDelivery(state)
        case "turnEnded":
            self = .turnEnded(backgroundWork: flag("backgroundWork"))
        case "sessionReset":
            self = .sessionReset
        default:
            return nil
        }
    }
}

extension TurnEvent {
    /// A backend's own report of one model call, normalized: a `.context` event with a per-call
    /// `invocation` (Claude Code, Codex, Antigravity), or a `.usage` event for a single call
    /// (Copilot's `assistant.usage`). Nil for every other event, and for usage that covers a
    /// whole turn.
    static func modelCall(from event: BackendEvent) -> TurnEvent? {
        switch event {
        case .context(let context):
            guard let call = context.invocation else { return nil }
            return .modelCall(inputTokens: call.input, cachedTokens: call.cached, outputTokens: call.output,
                              subagent: call.subagent == true)
        case .usage(let usage):
            guard usage.modelCalls == 1, usage.reportsInput, usage.backend.lowercased() == "copilot" else { return nil }
            return .modelCall(inputTokens: usage.inputTokens, cachedTokens: usage.reportsCached ? usage.cachedInputTokens : nil,
                              outputTokens: usage.reportsOutput ? usage.outputTokens : nil, subagent: usage.subagent)
        default:
            return nil
        }
    }
}

/// What the checkpoint engine tells the host to do after an event.
enum CheckpointDecision: Equatable {
    /// Deliver the checkpoint request over `channel`, then report `noteDelivery` or `hold`.
    case request(ContextCheckpointPolicy.Reason, channel: BackendTurnCapabilities.NoteDelivery)
    /// Due, but put off; the engine asks again some tool calls later.
    case `defer`(ContextCheckpointPolicy.Reason, why: TurnEvent.HoldReason)
    /// The request did not reach the turn, or the agent kept working past it.
    case lapse
    /// The checkpoint is missing required parts: ask once more in the same session.
    case repair(missing: [String])
    /// The agent ended its turn for a checkpoint that is not used: it carries on in its session.
    case carryOn(CarryOnReason)
    /// A complete checkpoint: check the tab's leases, replace the session and report
    /// `sessionReset`, or report `hold`.
    case switchSession(ContextCheckpointPolicy.Reason, segment: Int, checkpoint: ContextCheckpoint.Block)
    /// The segment is closed and the next has begun: send the continuation prompt.
    case checkpointWritten(ContextCheckpointPolicy.Reason, segment: Int)
    /// No checkpoint is in play: the turn's end is the end of the run.
    case finish

    enum CarryOnReason: String, CaseIterable {
        case incomplete, lease, backgroundWork

        var phrase: String {
            switch self {
            case .incomplete: "the checkpoint was incomplete"
            case .lease: "this tab holds a lease"
            case .backgroundWork: "background work is still running"
            }
        }
    }

    static let typeNames = ["request", "defer", "lapse", "repair", "carryOn", "switch", "checkpointWritten", "finish"]

    /// The decision's wire form (the checkpoint's own text is not part of it).
    var json: [String: Any] {
        switch self {
        case .request(let reason, let channel): ["type": "request", "reason": reason.rawValue, "channel": channel.rawValue]
        case .defer(let reason, let why): ["type": "defer", "reason": reason.rawValue, "why": why.rawValue]
        case .lapse: ["type": "lapse"]
        case .repair(let missing): ["type": "repair", "missing": missing]
        case .carryOn(let why): ["type": "carryOn", "why": why.rawValue]
        case .switchSession(let reason, let segment, _): ["type": "switch", "reason": reason.rawValue, "segment": segment]
        case .checkpointWritten(let reason, let segment):
            ["type": "checkpointWritten", "reason": reason.rawValue, "segment": segment]
        case .finish: ["type": "finish"]
        }
    }
}

/// What a backend adapter declares about itself on this host. The same four fields, with the
/// same values, are declared by the Windows host (`BackendTurnCapabilities` in `turnEvents.ts`);
/// `Specs/turn-events/capabilities.v1.json` lists every backend's declaration on both hosts and
/// the test that proves it.
struct BackendTurnCapabilities: Equatable, Sendable {
    /// How a note reaches the agent between tool calls.
    var noteDelivery: NoteDelivery
    /// Where a model call's context size comes from.
    var contextUsage: ContextUsage
    /// How the session is replaced once a turn has ended.
    var sessionReset: SessionReset
    /// Whether the adapter can tell that agents or commands of the turn are still alive.
    var backgroundWork: BackgroundWork

    enum NoteDelivery: String, CaseIterable, Sendable {
        /// Native: the backend takes a message into the running turn.
        case midTurn
        /// Fallback: the note is added to the next tool result Cantrip itself returns to this
        /// tab's agent: one from its MCP relay, or the output of a terminal the host runs for
        /// an ACP agent.
        case toolResult
        case none
    }

    enum ContextUsage: String, CaseIterable, Sendable {
        /// Native: the backend reports each call's input tokens.
        case reported
        /// Fallback: the host estimates it from the characters the session was sent and produced.
        case estimated
    }

    enum SessionReset: String, CaseIterable, Sendable { case native, none }
    enum BackgroundWork: String, CaseIterable, Sendable { case tracked, none }

    static let fieldNames = ["noteDelivery", "contextUsage", "sessionReset", "backgroundWork"]

    /// A backend that has not been taken through the contract: its turns keep one context.
    static let unsupported = Self(noteDelivery: .none, contextUsage: .estimated, sessionReset: .none, backgroundWork: .none)

    /// A long turn on this backend can be checkpointed: a note can reach the agent and the
    /// session can be replaced afterwards.
    var supportsCheckpoints: Bool { noteDelivery != .none && sessionReset == .native }

    var json: [String: String] {
        ["noteDelivery": noteDelivery.rawValue, "contextUsage": contextUsage.rawValue,
         "sessionReset": sessionReset.rawValue, "backgroundWork": backgroundWork.rawValue]
    }

    init(noteDelivery: NoteDelivery, contextUsage: ContextUsage, sessionReset: SessionReset, backgroundWork: BackgroundWork) {
        self.noteDelivery = noteDelivery
        self.contextUsage = contextUsage
        self.sessionReset = sessionReset
        self.backgroundWork = backgroundWork
    }

    init?(json object: [String: Any]) {
        guard let delivery = (object["noteDelivery"] as? String).flatMap(NoteDelivery.init),
              let usage = (object["contextUsage"] as? String).flatMap(ContextUsage.init),
              let reset = (object["sessionReset"] as? String).flatMap(SessionReset.init),
              let background = (object["backgroundWork"] as? String).flatMap(BackgroundWork.init) else { return nil }
        self.init(noteDelivery: delivery, contextUsage: usage, sessionReset: reset, backgroundWork: background)
    }
}

/// The context size of a backend that reports none per call: a fixed share for the system prompt
/// and tool definitions, plus the characters its session was sent and produced.
enum ContextEstimate {
    static let overheadTokens = 20_000
    static let charactersPerToken = 4

    static func tokens(characters: Int) -> Int {
        overheadTokens + (max(0, characters) + charactersPerToken - 1) / charactersPerToken
    }
}

/// Checkpoint requests waiting to go out in a tool result (`noteDelivery` `toolResult`): the MCP
/// relay and the ACP host terminal ask here, on their own queues, each time they return a tool
/// result to a tab.
final class ToolResultNotes: @unchecked Sendable {
    static let shared = ToolResultNotes()

    private let lock = NSLock()
    private var waiting: [String: (note: String, delivered: () -> Void)] = [:]

    /// `delivered` runs once, on the caller's queue of `claim`, when the note went out.
    func post(tab: UUID, note: String, delivered: @escaping () -> Void) {
        lock.withLock { waiting[tab.uuidString] = (note, delivered) }
    }

    func withdraw(tab: UUID) {
        lock.withLock { _ = waiting.removeValue(forKey: tab.uuidString) }
    }

    var isEmpty: Bool { lock.withLock { waiting.isEmpty } }

    /// `message`, a tool result on its way to `tab`, with that tab's waiting note added. The note
    /// goes out exactly once; nil when nothing waits or this result can't carry it.
    func deliver(tab: String?, into message: Data) -> Data? {
        guard let tab, let key = UUID(uuidString: tab)?.uuidString else { return nil }
        let taken: (data: Data, delivered: () -> Void)? = lock.withLock {
            guard let entry = waiting[key], let data = Self.adding(entry.note, toResult: message) else { return nil }
            waiting.removeValue(forKey: key)
            return (data, entry.delivered)
        }
        taken?.delivered()
        return taken?.data
    }

    /// The tab's waiting note, taken, for a host that adds it to a plain-text tool result (a
    /// terminal Cantrip runs for an ACP agent).
    func take(tab: UUID?) -> String? {
        guard let tab, let entry = lock.withLock({ waiting.removeValue(forKey: tab.uuidString) }) else { return nil }
        entry.delivered()
        return entry.note
    }

    /// A tool result with `note` added as one more text block. Results that are errors, or not
    /// a `tools/call` result at all, are returned unchanged (nil).
    static func adding(_ note: String, toResult message: Data) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              var result = object["result"] as? [String: Any], result["isError"] as? Bool != true,
              var content = result["content"] as? [[String: Any]] else { return nil }
        content.append(["type": "text", "text": note])
        result["content"] = content
        object["result"] = result
        return try? JSONSerialization.data(withJSONObject: object)
    }
}
