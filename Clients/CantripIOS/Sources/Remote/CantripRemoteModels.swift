import Foundation

enum CantripRemoteConnectionState: Equatable {
    case disconnected
    case reconnecting
    case connected
}

enum CantripDeliveryMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case queue
    case interrupt
    case inject

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto"
        case .queue: return "Queue"
        case .interrupt: return "Redirect"
        case .inject: return "Inject"
        }
    }
}

struct CantripRemoteActivity: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let toolName: String
    let state: String
    var input: String? = nil
    var output: String? = nil
    /// Set when the Mac left a large step's input and output out (`steps=summary`): their size. They
    /// load with `CantripRemoteModel.stepDetails` when the step is opened.
    var detailBytes: Int? = nil
    /// From the Mac's `browser` MCP server (agent-only Chrome): the reply shows a live preview card.
    var browser: Bool? = nil
    var startedAt: TimeInterval? = nil
    var finishedAt: TimeInterval? = nil
}

enum CantripRemoteSubagentStatus: Equatable {
    /// Launched but not started: Copilot starts a background agent only once
    /// the main agent waits for it or ends its turn.
    case queued
    case running
    case idle
    case completed
    case failed
    case cancelled
    case working

    init(rawValue: String) {
        switch rawValue {
        case "queued": self = .queued
        case "running": self = .running
        case "idle": self = .idle
        case "completed": self = .completed
        case "failed": self = .failed
        case "cancelled": self = .cancelled
        default: self = .working
        }
    }

    var isLive: Bool {
        switch self {
        case .queued, .running, .idle, .working: return true
        case .completed, .failed, .cancelled: return false
        }
    }

    var isCancellableState: Bool {
        switch self {
        case .queued, .running, .idle: return true
        case .completed, .failed, .cancelled, .working: return false
        }
    }

    var displayText: String {
        switch self {
        case .queued: return "Queued"
        case .running: return "Running"
        case .idle: return "Waiting"
        case .completed: return "Done"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        case .working: return "Working"
        }
    }
}

extension CantripRemoteSubagentStatus: Decodable {
    init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self.init(rawValue: raw)
    }
}

struct CantripRemoteSubagentStep: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let toolName: String
    let state: String

    enum CodingKeys: String, CodingKey {
        case title, toolName, state
    }

    init(title: String = "", toolName: String = "", state: String = "") {
        self.title = title
        self.toolName = toolName
        self.state = state
        self.id = [title, toolName, state].joined(separator: "\u{1f}")
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: container.decodeLenient(String.self, forKey: .title, default: ""),
            toolName: container.decodeLenient(String.self, forKey: .toolName, default: ""),
            state: container.decodeLenient(String.self, forKey: .state, default: "")
        )
    }
}

/// One titled step of a reply's (or subagent's) reasoning, split by the Mac host.
struct CantripRemoteReasoningStep: Decodable, Equatable {
    let title: String
    let text: String
    /// 1-based position in the whole reply or subagent run; subagents send only their latest steps.
    let number: Int?
    let timestamp: TimeInterval?

    enum CodingKeys: String, CodingKey {
        case title, text, number, timestamp
    }

    init(title: String, text: String = "", number: Int? = nil, timestamp: TimeInterval? = nil) {
        self.title = title
        self.text = text
        self.number = number
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: container.decodeLenient(String.self, forKey: .title, default: ""),
            text: container.decodeLenient(String.self, forKey: .text, default: ""),
            number: container.decodeLenient(Int.self, forKey: .number),
            timestamp: container.decodeLenient(TimeInterval.self, forKey: .timestamp)
        )
    }
}

struct CantripRemoteBuildStep: Decodable, Equatable {
    let current: Int
    let total: Int
}

struct CantripRemoteBuildRun: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let verb: String
    var project: String? = nil
    let state: String
    let startedAt: TimeInterval?
    var finishedAt: TimeInterval? = nil
    var duration: TimeInterval? = nil
    var exitCode: Int? = nil
    var expectedSeconds: Double? = nil
    var timedRuns: Int? = nil
    var isTransfer: Bool? = nil
    var queue: String? = nil
    var step: CantripRemoteBuildStep? = nil
    var logText: String? = nil
}

struct CantripTurnActivityEvent: Decodable, Equatable, Identifiable {
    let id: String
    let kind: String
    var title: String
    var detail: String? = nil
    var state: String
    var startedAt: TimeInterval? = nil
    var finishedAt: TimeInterval? = nil
    var timelineAt: TimeInterval
    var sequence: Int
    var durationSeconds: Double? = nil
    var toolName: String? = nil
    var exitCode: Int? = nil
    var project: String? = nil
    var isTransfer: Bool? = nil
    var agentName: String? = nil
    var agentAccent: String? = nil
    var delegationID: String? = nil
    var tabID: String? = nil
    var isAsk: Bool? = nil
    var fullOutput: String? = nil
    var logText: String? = nil
    var stepNumber: Int? = nil
    var activityID: String? = nil
    var detailBytes: Int? = nil

    var isActive: Bool {
        state == "running" || state == "working" || state == "needsInput" || state == "queued" || state == "idle"
    }
}

struct CantripRemoteSubagent: Decodable, Equatable, Identifiable {
    let id: String
    let agentID: String
    let name: String
    let agentType: String
    let summary: String
    let model: String?
    let effort: String?
    let background: Bool
    var status: CantripRemoteSubagentStatus
    let startedAt: TimeInterval?
    let finishedAt: TimeInterval?
    let intent: String?
    let currentStep: String?
    let latestMessage: String?
    let steps: Int
    let tokens: Int
    let error: String?
    var canCancel: Bool
    let recentSteps: [CantripRemoteSubagentStep]
    let reasoning: [CantripRemoteReasoningStep]
    /// A finished card follows this many reply blocks; nil from hosts that don't place cards.
    let textBlock: Int?

    /// A background agent this copy shows running that the Mac no longer lists as running.
    func isStale(running: Set<String>) -> Bool {
        background && status.isLive && !running.contains(id)
    }

    var settled: CantripRemoteSubagent {
        var finished = self
        finished.status = .completed
        finished.canCancel = false
        return finished
    }

    enum CodingKeys: String, CodingKey {
        case id, agentID, name, agentType, summary, model, effort, background, status
        case startedAt, finishedAt, intent, currentStep, latestMessage, steps, tokens, error
        case canCancel, recentSteps, reasoning, textBlock
    }

    init(
        id: String,
        agentID: String,
        name: String = "",
        agentType: String = "",
        summary: String = "",
        model: String? = nil,
        effort: String? = nil,
        background: Bool = false,
        status: CantripRemoteSubagentStatus = .working,
        startedAt: TimeInterval? = nil,
        finishedAt: TimeInterval? = nil,
        intent: String? = nil,
        currentStep: String? = nil,
        latestMessage: String? = nil,
        steps: Int = 0,
        tokens: Int = 0,
        error: String? = nil,
        canCancel: Bool = false,
        recentSteps: [CantripRemoteSubagentStep] = [],
        reasoning: [CantripRemoteReasoningStep] = [],
        textBlock: Int? = nil
    ) {
        self.id = id
        self.agentID = agentID
        self.name = name
        self.agentType = agentType
        self.summary = summary
        self.model = model
        self.effort = effort
        self.background = background
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.intent = intent
        self.currentStep = currentStep
        self.latestMessage = latestMessage
        self.steps = steps
        self.tokens = tokens
        self.error = error
        self.canCancel = canCancel
        self.recentSteps = recentSteps
        self.reasoning = reasoning
        self.textBlock = textBlock
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            agentID: try container.decode(String.self, forKey: .agentID),
            name: container.decodeLenient(String.self, forKey: .name, default: ""),
            agentType: container.decodeLenient(String.self, forKey: .agentType, default: ""),
            summary: container.decodeLenient(String.self, forKey: .summary, default: ""),
            model: container.decodeLenient(String.self, forKey: .model),
            effort: container.decodeLenient(String.self, forKey: .effort),
            background: container.decodeLenient(Bool.self, forKey: .background, default: false),
            status: container.decodeLenient(CantripRemoteSubagentStatus.self, forKey: .status, default: .working),
            startedAt: container.decodeLenient(TimeInterval.self, forKey: .startedAt),
            finishedAt: container.decodeLenient(TimeInterval.self, forKey: .finishedAt),
            intent: container.decodeLenient(String.self, forKey: .intent),
            currentStep: container.decodeLenient(String.self, forKey: .currentStep),
            latestMessage: container.decodeLenient(String.self, forKey: .latestMessage),
            steps: container.decodeLenient(Int.self, forKey: .steps, default: 0),
            tokens: container.decodeLenient(Int.self, forKey: .tokens, default: 0),
            error: container.decodeLenient(String.self, forKey: .error),
            canCancel: container.decodeLenient(Bool.self, forKey: .canCancel, default: false),
            recentSteps: container.decodeLenient([CantripRemoteSubagentStep].self, forKey: .recentSteps, default: []),
            reasoning: container.decodeLenient([CantripRemoteReasoningStep].self, forKey: .reasoning, default: []),
            textBlock: container.decodeLenient(Int.self, forKey: .textBlock)
        )
    }
}

/// Work Cantrip Home handed to an open project tab, tracked as a nested task.
struct CantripRemoteDelegation: Decodable, Equatable, Identifiable {
    enum Status: String, Decodable, Equatable {
        case queued, running, completed, failed, cancelled

        var isActive: Bool { self == .queued || self == .running }
    }

    let id: String
    let tabID: String
    let tabTitle: String
    let summary: String
    let prompt: String
    let status: Status
    let startedAt: TimeInterval?
    let finishedAt: TimeInterval?
    let latestStatus: String?
    /// The tab is waiting for the user's answer to one of its questions.
    let needsInput: Bool
    let result: String?
    let error: String?
    var isAgent: Bool? = nil
    var agentIcon: String? = nil
    var agentAccent: String? = nil
    var consultedAgents: [String]? = nil
    var batchIndex: Int? = nil
    var batchTotal: Int? = nil
    var dependsOnHandoffID: String? = nil
    var onCompleteSummary: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, tabID, tabTitle, summary, prompt, status, startedAt, finishedAt
        case latestStatus, needsInput, result, error
        case isAgent, agentIcon, agentAccent, consultedAgents
        case batchIndex, batchTotal, dependsOnHandoffID, onCompleteSummary
    }

    init(
        id: String,
        tabID: String,
        tabTitle: String = "",
        summary: String = "",
        prompt: String = "",
        status: Status = .running,
        startedAt: TimeInterval? = nil,
        finishedAt: TimeInterval? = nil,
        latestStatus: String? = nil,
        needsInput: Bool = false,
        result: String? = nil,
        error: String? = nil,
        isAgent: Bool? = nil,
        agentIcon: String? = nil,
        agentAccent: String? = nil,
        consultedAgents: [String]? = nil,
        batchIndex: Int? = nil,
        batchTotal: Int? = nil,
        dependsOnHandoffID: String? = nil,
        onCompleteSummary: String? = nil
    ) {
        self.id = id
        self.tabID = tabID
        self.tabTitle = tabTitle
        self.summary = summary
        self.prompt = prompt
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.latestStatus = latestStatus
        self.needsInput = needsInput
        self.result = result
        self.error = error
        self.isAgent = isAgent
        self.agentIcon = agentIcon
        self.agentAccent = agentAccent
        self.consultedAgents = consultedAgents
        self.batchIndex = batchIndex
        self.batchTotal = batchTotal
        self.dependsOnHandoffID = dependsOnHandoffID
        self.onCompleteSummary = onCompleteSummary
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: container.decodeLenient(String.self, forKey: .id, default: UUID().uuidString),
            tabID: container.decodeLenient(String.self, forKey: .tabID, default: ""),
            tabTitle: container.decodeLenient(String.self, forKey: .tabTitle, default: ""),
            summary: container.decodeLenient(String.self, forKey: .summary, default: ""),
            prompt: container.decodeLenient(String.self, forKey: .prompt, default: ""),
            status: container.decodeLenient(Status.self, forKey: .status, default: .running),
            startedAt: container.decodeLenient(TimeInterval.self, forKey: .startedAt),
            finishedAt: container.decodeLenient(TimeInterval.self, forKey: .finishedAt),
            latestStatus: container.decodeLenient(String.self, forKey: .latestStatus),
            needsInput: container.decodeLenient(Bool.self, forKey: .needsInput, default: false),
            result: container.decodeLenient(String.self, forKey: .result),
            error: container.decodeLenient(String.self, forKey: .error),
            isAgent: container.decodeLenient(Bool.self, forKey: .isAgent),
            agentIcon: container.decodeLenient(String.self, forKey: .agentIcon),
            agentAccent: container.decodeLenient(String.self, forKey: .agentAccent),
            consultedAgents: try? container.decodeIfPresent([String].self, forKey: .consultedAgents),
            batchIndex: container.decodeLenient(Int.self, forKey: .batchIndex),
            batchTotal: container.decodeLenient(Int.self, forKey: .batchTotal),
            dependsOnHandoffID: container.decodeLenient(String.self, forKey: .dependsOnHandoffID),
            onCompleteSummary: container.decodeLenient(String.self, forKey: .onCompleteSummary)
        )
    }
}

/// Cantrip Home only: what a handed-off tab reported, posted once into Home's chat as a message
/// with role `handoff`. `detail` is the tab's own text, so it is shown as plain data in a card.
struct CantripRemoteHandoffResult: Decodable, Equatable {
    enum State: String, Decodable, Equatable {
        /// The user answered the tab's question and it is working again.
        case working
        case needsInput, completed, failed, cancelled
        /// A state from a newer Mac.
        case other
    }

    let delegationID: String
    let tabID: String
    let tabTitle: String
    let summary: String
    let state: State
    let detail: String
    /// Complete formatted Markdown output from a Specialist Agent (protocol blocks stripped).
    var fullOutput: String? = nil
    let startedAt: TimeInterval?
    let finishedAt: TimeInterval?
    let updatedAt: TimeInterval?
    /// "ask": the card for a `tab ask` question another tab answers (`summary` is the question).
    var kind: String? = nil
    /// Earlier failed runs and the tab's resumes after them, oldest first (nil from an older Mac).
    /// `state` is the latest run's; this is only what came before it.
    var history: [RunEvent]? = nil
    var isAgent: Bool? = nil
    var agentIcon: String? = nil
    var agentAccent: String? = nil
    var consultedAgents: [String]? = nil

    /// One step before the current run: `failed`, `resumed`, or a kind from a newer Mac.
    struct RunEvent: Decodable, Equatable {
        let at: TimeInterval
        let event: String
    }

    /// "Failed 1:05 PM · resumed 1:20 PM" (the Mac's `CantripHomeHandoffRunEvent.line`); an event
    /// from another day than `now` carries its date. Nil without history.
    func historyText(now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let history, !history.isEmpty else { return nil }
        let line = history.map { event -> String in
            let date = Date(timeIntervalSince1970: event.at)
            let time = calendar.isDate(date, inSameDayAs: now)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            return "\(event.event) \(time)"
        }.joined(separator: " · ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    var isAsk: Bool { kind == "ask" }
    /// Preferred full formatted Markdown text for expandable/modal display, falling back to `detail`.
    var formattedOutput: String {
        let full = (fullOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !full.isEmpty { return full }
        return detail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    enum CodingKeys: String, CodingKey {
        case delegationID, tabID, tabTitle, summary, state, detail, fullOutput, startedAt, finishedAt, updatedAt, kind
        case isAgent, agentIcon, agentAccent, consultedAgents, history
    }

    init(
        delegationID: String = UUID().uuidString,
        tabID: String,
        tabTitle: String = "",
        summary: String = "",
        state: State,
        detail: String = "",
        fullOutput: String? = nil,
        startedAt: TimeInterval? = nil,
        finishedAt: TimeInterval? = nil,
        updatedAt: TimeInterval? = nil
    ) {
        self.delegationID = delegationID
        self.tabID = tabID
        self.tabTitle = tabTitle
        self.summary = summary
        self.state = state
        self.detail = detail
        self.fullOutput = fullOutput
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = container.decodeLenient(String.self, forKey: .state, default: "")
        self.init(
            delegationID: container.decodeLenient(String.self, forKey: .delegationID, default: UUID().uuidString),
            tabID: container.decodeLenient(String.self, forKey: .tabID, default: ""),
            tabTitle: container.decodeLenient(String.self, forKey: .tabTitle, default: ""),
            summary: container.decodeLenient(String.self, forKey: .summary, default: ""),
            state: State(rawValue: raw) ?? .other,
            detail: container.decodeLenient(String.self, forKey: .detail, default: ""),
            fullOutput: container.decodeLenient(String.self, forKey: .fullOutput),
            startedAt: container.decodeLenient(TimeInterval.self, forKey: .startedAt),
            finishedAt: container.decodeLenient(TimeInterval.self, forKey: .finishedAt),
            updatedAt: container.decodeLenient(TimeInterval.self, forKey: .updatedAt)
        )
        kind = container.decodeLenient(String.self, forKey: .kind)
        history = try? container.decodeIfPresent([RunEvent].self, forKey: .history)
        isAgent = container.decodeLenient(Bool.self, forKey: .isAgent)
        agentIcon = container.decodeLenient(String.self, forKey: .agentIcon)
        agentAccent = container.decodeLenient(String.self, forKey: .agentAccent)
        consultedAgents = try? container.decodeIfPresent([String].self, forKey: .consultedAgents)
    }
}

/// Child tabs (`supportsChildTabs`): where a child tab's work stands, from running through its
/// merge back into the parent's branch.
enum CantripChildTabState: String, Decodable, Equatable {
    case working, needsInput, finished, merging, merged, conflict, unmerged, noChanges, failed, stopped, discarded
    /// Run in the parent instead: the request went back to the front of its queue.
    case requeued
    /// A state from a newer Mac.
    case other

    var isRunning: Bool { self == .working || self == .needsInput }
}

/// A child tab's own listing: it runs a queued message from its parent (`parentID`) in its own
/// tab and, in a git repository, its own branch that merges back.
struct CantripRemoteChildTab: Decodable, Equatable {
    let state: CantripChildTabState
    let title: String
    let parentTitle: String
    /// "Working", "Merging into main", … as the Mac words it.
    let statusLine: String
    var branch: String? = nil
    var baseBranch: String? = nil
    var repoName: String? = nil
    var stackedOnID: String? = nil
    var stackedOnTitle: String? = nil
    var stackedOnBranch: String? = nil
    var stackedBaseLost = false
    var stackedBaseLostReason: String? = nil
    /// Its merge waits for your approval, on an action card.
    var waitsForApproval = false

    enum CodingKeys: String, CodingKey {
        case state, title, parentTitle, statusLine, branch, baseBranch, repoName, waitsForApproval
        case stackedOnID, stackedOnTitle, stackedOnBranch, stackedBaseLost, stackedBaseLostReason
    }

    init(state: CantripChildTabState, title: String, parentTitle: String, statusLine: String,
         branch: String? = nil, baseBranch: String? = nil, repoName: String? = nil,
         stackedOnID: String? = nil, stackedOnTitle: String? = nil, stackedOnBranch: String? = nil,
         stackedBaseLost: Bool = false, stackedBaseLostReason: String? = nil, waitsForApproval: Bool = false) {
        self.waitsForApproval = waitsForApproval
        self.state = state
        self.title = title
        self.parentTitle = parentTitle
        self.statusLine = statusLine
        self.branch = branch
        self.baseBranch = baseBranch
        self.repoName = repoName
        self.stackedOnID = stackedOnID
        self.stackedOnTitle = stackedOnTitle
        self.stackedOnBranch = stackedOnBranch
        self.stackedBaseLost = stackedBaseLost
        self.stackedBaseLostReason = stackedBaseLostReason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = container.decodeLenient(String.self, forKey: .state, default: "")
        self.init(
            state: CantripChildTabState(rawValue: raw) ?? .other,
            // Titles come from the message: a tab mention reads "@Label".
            title: CantripTabMentions.plain(container.decodeLenient(String.self, forKey: .title, default: "")),
            parentTitle: CantripTabMentions.plain(container.decodeLenient(String.self, forKey: .parentTitle, default: "")),
            statusLine: container.decodeLenient(String.self, forKey: .statusLine, default: ""),
            branch: container.decodeLenient(String.self, forKey: .branch),
            baseBranch: container.decodeLenient(String.self, forKey: .baseBranch),
            repoName: container.decodeLenient(String.self, forKey: .repoName),
            stackedOnID: container.decodeLenient(String.self, forKey: .stackedOnID),
            stackedOnTitle: container.decodeLenient(String.self, forKey: .stackedOnTitle).map(CantripTabMentions.plain),
            stackedOnBranch: container.decodeLenient(String.self, forKey: .stackedOnBranch),
            stackedBaseLost: container.decodeLenient(Bool.self, forKey: .stackedBaseLost, default: false),
            stackedBaseLostReason: container.decodeLenient(String.self, forKey: .stackedBaseLostReason),
            waitsForApproval: container.decodeLenient(Bool.self, forKey: .waitsForApproval, default: false)
        )
    }
}

/// A child tab's card in its parent's transcript (a message with `childResult`), updated in place
/// from start to merge. Only the Mac's one-line summary of it reaches the parent's model.
struct CantripRemoteChildResult: Decodable, Equatable, Identifiable {
    struct FileChange: Decodable, Equatable {
        let path: String
        let added: Int
        let removed: Int

        private enum CodingKeys: String, CodingKey { case path, added, removed }

        init(path: String, added: Int, removed: Int) {
            self.path = path
            self.added = added
            self.removed = removed
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(path: container.decodeLenient(String.self, forKey: .path, default: ""),
                      added: container.decodeLenient(Int.self, forKey: .added, default: 0),
                      removed: container.decodeLenient(Int.self, forKey: .removed, default: 0))
        }
    }

    /// The child tab's session ID.
    let id: String
    let title: String
    /// The queued request, as written.
    let prompt: String
    let state: CantripChildTabState
    let statusLine: String
    let summary: String
    /// A few of the child's replies, for the card's expanded thread.
    let replies: [String]
    let files: [FileChange]
    var branch: String? = nil
    var baseBranch: String? = nil
    var repoName: String? = nil
    var stackedOnID: String? = nil
    var stackedOnTitle: String? = nil
    var stackedOnBranch: String? = nil
    var stackedBaseLost = false
    var stackedBaseLostReason: String? = nil
    var mergeCommit: String? = nil
    var conflictFiles: [String] = []
    var conflictExcerpt: String? = nil
    /// Files that merged cleanly beside a conflict.
    var cleanFileCount: Int = 0
    /// Why a merge is waiting or stopped, in plain words.
    var note: String? = nil
    /// What the card offers now (`POST …/children/{id}/{action}`): open, requeue, discard,
    /// resolve, keepParent, keepChild, leave, retry, merge, moveToBase.
    var actions: [String] = []
    /// Its merge waits for your approval, on an action card.
    var waitsForApproval = false

    enum CodingKeys: String, CodingKey {
        case waitsForApproval
        case id, title, prompt, state, statusLine, summary, replies, files, branch, baseBranch, repoName
        case stackedOnID, stackedOnTitle, stackedOnBranch, stackedBaseLost, stackedBaseLostReason
        case mergeCommit, conflictFiles, conflictExcerpt, cleanFileCount, note, actions
    }

    init(id: String, title: String, prompt: String = "", state: CantripChildTabState, statusLine: String = "",
         summary: String = "", replies: [String] = [], files: [FileChange] = [], branch: String? = nil,
         baseBranch: String? = nil, repoName: String? = nil, stackedOnID: String? = nil,
         stackedOnTitle: String? = nil, stackedOnBranch: String? = nil, stackedBaseLost: Bool = false,
         stackedBaseLostReason: String? = nil, mergeCommit: String? = nil,
         conflictFiles: [String] = [], conflictExcerpt: String? = nil, cleanFileCount: Int = 0,
         note: String? = nil, actions: [String] = [], waitsForApproval: Bool = false) {
        self.waitsForApproval = waitsForApproval
        self.id = id
        self.title = title
        self.prompt = prompt
        self.state = state
        self.statusLine = statusLine
        self.summary = summary
        self.replies = replies
        self.files = files
        self.branch = branch
        self.baseBranch = baseBranch
        self.repoName = repoName
        self.stackedOnID = stackedOnID
        self.stackedOnTitle = stackedOnTitle
        self.stackedOnBranch = stackedOnBranch
        self.stackedBaseLost = stackedBaseLost
        self.stackedBaseLostReason = stackedBaseLostReason
        self.mergeCommit = mergeCommit
        self.conflictFiles = conflictFiles
        self.conflictExcerpt = conflictExcerpt
        self.cleanFileCount = cleanFileCount
        self.note = note
        self.actions = actions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = container.decodeLenient(String.self, forKey: .state, default: "")
        self.init(
            id: container.decodeLenient(String.self, forKey: .id, default: ""),
            // Titles come from the message: a tab mention reads "@Label".
            title: CantripTabMentions.plain(container.decodeLenient(String.self, forKey: .title, default: "")),
            prompt: container.decodeLenient(String.self, forKey: .prompt, default: ""),
            state: CantripChildTabState(rawValue: raw) ?? .other,
            statusLine: container.decodeLenient(String.self, forKey: .statusLine, default: ""),
            summary: container.decodeLenient(String.self, forKey: .summary, default: ""),
            replies: container.decodeLenient([String].self, forKey: .replies, default: []),
            files: container.decodeLenient([FileChange].self, forKey: .files, default: []),
            branch: container.decodeLenient(String.self, forKey: .branch),
            baseBranch: container.decodeLenient(String.self, forKey: .baseBranch),
            repoName: container.decodeLenient(String.self, forKey: .repoName),
            stackedOnID: container.decodeLenient(String.self, forKey: .stackedOnID),
            stackedOnTitle: container.decodeLenient(String.self, forKey: .stackedOnTitle).map(CantripTabMentions.plain),
            stackedOnBranch: container.decodeLenient(String.self, forKey: .stackedOnBranch),
            stackedBaseLost: container.decodeLenient(Bool.self, forKey: .stackedBaseLost, default: false),
            stackedBaseLostReason: container.decodeLenient(String.self, forKey: .stackedBaseLostReason),
            mergeCommit: container.decodeLenient(String.self, forKey: .mergeCommit),
            conflictFiles: container.decodeLenient([String].self, forKey: .conflictFiles, default: []),
            conflictExcerpt: container.decodeLenient(String.self, forKey: .conflictExcerpt),
            cleanFileCount: container.decodeLenient(Int.self, forKey: .cleanFileCount, default: 0),
            note: container.decodeLenient(String.self, forKey: .note),
            actions: container.decodeLenient([String].self, forKey: .actions, default: []),
            waitsForApproval: container.decodeLenient(Bool.self, forKey: .waitsForApproval, default: false)
        )
    }
}

/// What the Mac suggests for a queued message while its tab works (`supportsQueuePlans`): run it in
/// a child tab, together with related work, after a one-at-a-time action, or after the current task.
struct CantripRemoteQueuePlan: Decodable, Equatable {
    enum Kind: String, Decodable, Equatable {
        case fork, batch, wait, queue
        /// A plan from a newer Mac.
        case other
    }

    let kind: Kind
    /// Shown on the queue row ("Independent: can run in a child tab").
    let reason: String
    /// A short name for the child tab.
    let title: String
    var repo: String? = nil

    enum CodingKeys: String, CodingKey { case kind, reason, title, repo }

    init(kind: Kind, reason: String, title: String = "", repo: String? = nil) {
        self.kind = kind
        self.reason = reason
        self.title = title
        self.repo = repo
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = container.decodeLenient(String.self, forKey: .kind, default: "")
        self.init(kind: Kind(rawValue: raw) ?? .other,
                  reason: container.decodeLenient(String.self, forKey: .reason, default: ""),
                  title: container.decodeLenient(String.self, forKey: .title, default: ""),
                  repo: container.decodeLenient(String.self, forKey: .repo))
    }
}

extension KeyedDecodingContainer {
    func decodeLenient<T: Decodable>(_ type: T.Type, forKey key: Key, default defaultValue: @autoclosure () -> T) -> T {
        (try? decodeIfPresent(type, forKey: key)) ?? defaultValue()
    }

    func decodeLenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}

/// A user message's quote-reply reference to a specific earlier response (or a message inside
/// a child tab's conversation), returned by the Mac host.
struct CantripRemoteMessageReply: Codable, Equatable, Sendable {
    let messageID: String
    let excerpt: String
    var author: String? = nil
    var sourceSessionID: String? = nil
    var quote: String? = nil

    enum CodingKeys: String, CodingKey {
        case messageID, excerpt, author, sourceSessionID, quote
    }

    init(messageID: String, excerpt: String, author: String? = nil,
         sourceSessionID: String? = nil, quote: String? = nil) {
        self.messageID = messageID
        self.excerpt = excerpt
        self.author = author
        self.sourceSessionID = sourceSessionID
        self.quote = quote
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            messageID: container.decodeLenient(String.self, forKey: .messageID, default: ""),
            excerpt: container.decodeLenient(String.self, forKey: .excerpt, default: ""),
            author: container.decodeLenient(String.self, forKey: .author),
            sourceSessionID: container.decodeLenient(String.self, forKey: .sourceSessionID),
            quote: container.decodeLenient(String.self, forKey: .quote)
        )
    }
}

/// A child tab's full conversation fetched inline (`GET /api/v1/sessions/{parent}/children/{child}/conversation`),
/// so closed/merged child tabs replay their full context and generated images without restoring a tab.
struct CantripRemoteChildConversation: Decodable, Equatable {
    let childID: String
    let parentID: String
    let title: String
    let isOpen: Bool
    let messages: [CantripRemoteMessage]
}

/// Additive structured metadata emitted by newer Macs on automated wake-up turns
/// (`cantrip schedule wait` / `cantrip schedule add`). Older transcripts fall back to text parsing.
struct CantripAutomatedNoticePayload: Codable, Equatable, Hashable, Sendable {
    let kind: String
    let title: String
    var detail: String? = nil
    var exitCode: Int? = nil
    var timedOut: Bool? = nil
    var stopped: Bool? = nil
    var duration: String? = nil
    var scheduledFor: String? = nil
    var logPath: String? = nil
    var earlierCount: Int? = nil
    var late: Bool? = nil
    var waitID: String? = nil
}

struct CantripRemoteMessage: Decodable, Equatable, Identifiable {
    let id: String
    let role: String
    var text: String
    let thinking: String
    let author: String?
    var activities: [CantripRemoteActivity]
    let apps: [CantripRemoteMCPAppSummary]?
    var subagents: [CantripRemoteSubagent]?
    /// Reasoning split into titled steps; absent from Mac hosts before this field existed.
    var reasoning: [CantripRemoteReasoningStep]? = nil
    var displayText: String? = nil
    var images: [ChatMessageImage]? = nil
    var isPreview: Bool? = nil
    var isLocalPrivate: Bool? = nil
    /// Context size and token use for a prompt; absent from older Mac hosts.
    var promptUsage: CantripPromptUsage? = nil
    /// Cantrip Home work handed to project tabs; absent from older Mac hosts.
    var delegations: [CantripRemoteDelegation]? = nil
    /// Cantrip Home only: a handoff's result card (role `handoff`).
    var handoffResult: CantripRemoteHandoffResult? = nil
    /// A child tab's card in its parent (role `assistant`; `text` is a plain fallback).
    var childResult: CantripRemoteChildResult? = nil
    /// The prompt that started this message's thread; absent from older Mac hosts and older history.
    var threadID: String? = nil
    /// Explicit quote-reply to a specific earlier response; absent from older Mac hosts.
    var replyTo: CantripRemoteMessageReply? = nil
    /// Cantrip Home: set when this reply belongs to a different thread than the message above it.
    var thread: CantripRemoteThreadTag? = nil
    /// Public web link preview cards resolved on the Mac; absent when disabled or from older hosts.
    var linkPreviews: [CantripLinkPreview]? = nil
    /// Interactive map card with place pins resolved on the Mac; absent when there are no places.
    var placeCard: CantripPlaceCard? = nil
    /// Forecast card for the reply's `weather` block (Open-Meteo, fetched on the Mac).
    var weatherCard: CantripWeatherCard? = nil
    /// Every card under the reply as blocks (weather, places, links, tool results); absent from
    /// older Macs, which send only the three fields above.
    var cards: [CantripCard]? = nil
    /// Tier 3 unconstrained inline live canvases (`cantrip-canvas`) embedded inside this reply.
    var inlineCanvases: [CantripInlineCanvas]? = nil
    /// Cantrip Home prompts: the Privacy Gate's decision, which can arrive a moment after the
    /// message. Absent from Macs before the gate.
    var privacy: CantripPrivacyBadge? = nil
    /// A Muse request Home wrote (role `handoff`), sent only when the user taps Send. Absent from
    /// older Macs, which show `text` instead.
    var museRequest: CantripRemoteMuseRequest? = nil
    var actionCard: CantripRemoteActionCard? = nil
    /// Where the reply's progress notes end and its answer begins. Absent from older Macs.
    var work: CantripRemoteWork? = nil
    /// Set when `reasoning` holds step titles only (`reasoning=summary`): the reasoning's size on the
    /// Mac. The text loads when the reasoning is opened (`reasoningSteps`). Absent from older Macs.
    var reasoningBytes: Int? = nil
    /// Message creation and completion timestamps (Unix seconds); absent on older transcripts.
    var createdAt: TimeInterval? = nil
    var completedAt: TimeInterval? = nil
    /// Owning assistant message ID for folded consultation `.handoff` rows.
    var activityOwnerMessageID: String? = nil
    /// Structured build/test/transfer runs attached to this turn.
    var builds: [CantripRemoteBuildRun]? = nil
    /// Chronological completion-ordered turn activity timeline.
    var activityTimeline: [CantripTurnActivityEvent]? = nil
    /// Additive metadata for automated wake-up prompts; absent on older Mac hosts and transcripts.
    var automatedNotice: CantripAutomatedNoticePayload? = nil
    /// Why the turn ended when it didn't simply finish; absent from older Macs.
    var turnEnd: CantripTurnEnd? = nil
    /// Non-intrusive shadow-index git checkpoint summary when this coding turn edited files.
    var checkpoint: CantripTurnCheckpointSummary? = nil

    var presentedText: String { displayText ?? text }
    /// Result cards Cantrip posts into Home's chat; never a model reply.
    var isHandoffResult: Bool { role == "handoff" }
    /// The divider Cantrip adds when a tab starts fresh; never a model reply.
    var isFreshStart: Bool { role == "freshStart" }
    /// A real model reply (not a prompt, error, handoff card, child-tab card, or fresh-start divider).
    /// Child-tab cards travel with wire `role == "assistant"` for older clients, so `childResult` must be excluded.
    var isAssistantReply: Bool {
        role != "user" && role != "error" && !isHandoffResult && !isFreshStart && childResult == nil
    }

    func settlingBackgroundAgents(running: Set<String>) -> CantripRemoteMessage {
        guard let subagents, subagents.contains(where: { $0.isStale(running: running) }) else { return self }
        var message = self
        message.subagents = subagents.map { $0.isStale(running: running) ? $0.settled : $0 }
        return message
    }
}

/// The Mac's structured reason for a turn's end. `label` is what every client shows; the backend's own
/// words stay in the message. A reason this build doesn't know still has its label.
struct CantripTurnEnd: Decodable, Equatable {
    let reason: String
    var label: String? = nil
    var code: String? = nil
}

struct CantripRemoteQueuedPrompt: Decodable, Equatable, Identifiable {
    let id: String
    let text: String
    var displayText: String? = nil
    var images: [ChatMessageImage]? = nil
    /// The Mac's suggestion for this message while the tab works; nil from Macs before child tabs.
    var plan: CantripRemoteQueuePlan? = nil
    var handoffID: String? = nil
    var handoffSummary: String? = nil
    /// Explicit dependencies declared by a queued Home handoff (`Depends on:`).
    var dependsOn: [String]? = nil
    /// True when this queued item is an automated wake-up notice for a finished `schedule wait`.
    var isWaitNotice: Bool? = nil
    var waitNoticeTitle: String? = nil
    /// Number of queued items consolidated into this entry via queue merge.
    var mergedCount: Int? = nil
    /// Number of related queued items planned to run together as one batch.
    var batchedWithCount: Int? = nil

    var presentedText: String { displayText ?? text }
}

/// One active `cantrip schedule wait` registered by a tab, exposed additively on session snapshots.
struct CantripRemoteActiveWait: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    var detail: String? = nil
    var until: TimeInterval? = nil
    var createdAt: TimeInterval? = nil

    var untilDate: Date? {
        until.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }
}

struct CantripRemoteSession: Decodable, Equatable, Identifiable {
    let id: String
    let title: String
    let workdir: String
    var isStreaming: Bool
    let canResume: Bool
    let councilMode: Bool
    var queuedCount: Int
    var status: String?
    var messages: [CantripRemoteMessage]?
    let supportsImageAttachments: Bool?
    let queued: [CantripRemoteQueuedPrompt]?
    var supportsAutoDelivery: Bool? = nil
    /// Cantrip's own panel on the Mac may send its selection and screenshots (`CantripMacContext`).
    var supportsMacContext: Bool? = nil
    var deliveryStatus: String? = nil
    /// Why this tab's queue is currently held (e.g. waiting on an active `cantrip schedule wait`).
    var queueHoldReason: String? = nil
    /// Number of running tab-owned `cantrip schedule wait` waiters.
    var activeWaitCount: Int? = nil
    /// Titles of running tab-owned `cantrip schedule wait` waiters holding this tab's queue.
    var activeWaitTitles: [String]? = nil
    /// Structured active `cantrip schedule wait` entries (with optional detail & deadline).
    var activeWaits: [CantripRemoteActiveWait]? = nil
    /// Earliest deadline (Unix seconds) among active tab-owned waits, if any.
    var activeWaitUntil: TimeInterval? = nil
    /// True when the host considers this tab in the passive Waiting state (idle with active wait).
    var isWaiting: Bool? = nil
    /// True while a child tab's branch is actively merging into this tab's checkout.
    var childMergeHold: Bool? = nil
    /// Cantrip's own work runs for this tab outside its conversation: a child tab's merge and its
    /// pre-merge gates (on the child and on the parent it holds), or the post-turn gate. Nil from
    /// older Macs. `checksDetail` is one short line ("Merging · running checks (make check)").
    var checksRunning: Bool? = nil
    var checksDetail: String? = nil
    /// True when an interrupted or failed turn holds the queue until Continue/Send now.
    var queueHeldByFailedRun: Bool? = nil
    /// Concise 1-line summary of the currently running or interrupted task.
    var currentTaskSummary: String? = nil
    /// Host supports non-destructive `POST .../pauseQueue` (pauses queue without stopping the turn).
    var supportsQueuePauseControl: Bool? = nil
    var supportsQueueRemoval: Bool? = nil
    /// The Mac can deliver a queued message now; absent from older hosts.
    var supportsQueueSendNow: Bool? = nil
    var supportsQueueEdit: Bool? = nil
    var supportsQueueMerge: Bool? = nil
    var supportsQueueReorder: Bool? = nil
    var supportsTabSteering: Bool? = nil
    var supportsCleanPause: Bool? = nil
    /// Clean pause checkpoint or paused queue state on the host.
    var tabPaused: Bool? = nil
    var tabPausedReason: String? = nil
    /// Recently injected live steering note (clears automatically once acknowledged).
    var steeredNote: String? = nil
    var steeredAt: TimeInterval? = nil
    /// Stop paused the queue: it waits for Resume. Absent from Macs whose Stop clears the queue.
    var queuePaused: Bool? = nil
    var customTitle: String? = nil
    var isLocked: Bool? = nil
    var supportsTabMetadata: Bool? = nil
    var supportsTabReordering: Bool? = nil
    /// The tab can be filed under a section (`sectionID`); nil from Macs without sections.
    var supportsTabSections: Bool? = nil
    /// The section this tab is filed under; nil shows it under Tabs.
    var sectionID: String? = nil
    /// Where the tab runs when that isn't the paired Mac, and how a move goes; nil otherwise.
    var device: CantripTabDevice? = nil
    var supportsPagedHistory: Bool? = nil
    /// Mac host deduplicates `POST /messages` by `clientMessageID` and supports `?ack=compact`.
    var supportsIdempotentSend: Bool? = nil
    var supportsVideoAttachments: Bool? = nil
    /// Any document as an attachment; absent from Macs before file uploads.
    var supportsFileAttachments: Bool? = nil
    /// Photos, a video and files together in one message; older Macs take images or one video.
    var supportsMixedAttachments: Bool? = nil
    var historyRevision: String? = nil
    var historyStartID: String? = nil
    var hasOlderMessages: Bool? = nil
    /// Paged responses only: UUID of the message immediately preceding `messages[0]` on the host
    /// (nil when `messages[0]` is index 0). Enables gapless stitching even when a >128 KB reply
    /// causes `recentExchanges` to drop the prior exchange and return only `[U_new, A_new]`.
    var previousMessageID: String? = nil
    /// True when the host returned an incremental tail starting at `deltaAnchorID` in response to
    /// `?afterMessageID=` or `?afterSeq=`. Absent on full/paged responses and older hosts.
    var isDelta: Bool? = nil
    var deltaAnchorID: String? = nil
    /// Unified durable monotonic per-session sequence cursor shared by SSE `Last-Event-ID` and `?afterSeq=`.
    var supportsSeqSync: Bool? = nil
    var latestSeq: UInt64? = nil
    /// UI-only high water mark. A progress frame is not a complete HTTP transcript checkpoint.
    var liveProgressSeq: UInt64? = nil
    var afterSeq: UInt64? = nil
    /// Host supports Server-Sent Events live token/status streaming (`GET …/events`). Absent on older hosts.
    var supportsSSE: Bool? = nil
    /// Cantrip Home: "N Replies" for each prompt whose thread other messages split up, by prompt
    /// ID, for the whole conversation. Nil from older Macs.
    var threadReplies: [String: Int]? = nil
    var supportsModelSettings: Bool? = nil
    var modelSettingsRevision: String? = nil
    /// The backend this tab runs on ("Copilot", "Claude Code", "Codex", "Antigravity"); nil from older Macs.
    var backend: String? = nil
    /// Seatbelt workspace sandbox fields (absent from older Macs).
    var supportsSandbox: Bool? = nil
    var sandboxMode: String? = nil
    var sandboxOverride: String? = nil
    var sandboxInherited: Bool? = nil
    var sandboxProjectDefault: String? = nil
    var sandboxVerified: Bool? = nil
    var sandboxViolationCount: Int? = nil
    /// Main-tab `.cantrip/gate.json` post-turn verification gate status & opt-in settings (absent from older Macs).
    var supportsMainTabGate: Bool? = nil
    var mainTabGate: CantripMainTabGateSnapshot? = nil
    /// Whether this tab explicitly chose its own backend rather than following the Mac's default.
    var hasOwnBackend: Bool? = nil
    var isLocalPrivate: Bool? = nil
    /// The Muse tab: the user's Muse chat; everything sent there goes to Muse. Nil from older Macs.
    var isMuse: Bool? = nil
    var isCantripHome: Bool? = nil
    /// Dedicated Familiar companion session, separate from Cantrip Home. Nil from older Macs.
    var isFamiliar: Bool? = nil
    /// Dedicated Specialist Agent session, isolated from coding project tabs. Nil from older Macs.
    var isSpecialistAgent: Bool? = nil
    var specialistAgentID: String? = nil
    var supportsPrivateLocalSettings: Bool? = nil
    var supportsInputRequests: Bool? = nil
    var pendingInputCount: Int? = nil
    var supportsChatInputReplies: Bool? = nil
    /// Cantrip Home only: the Mac lists scheduled-task and incident runs.
    var supportsBackgroundRuns: Bool? = nil
    /// Cantrip Home only: background runs running or waiting on the Mac.
    var backgroundActiveCount: Int? = nil
    /// Cantrip Home only: requests from background runs waiting on the user.
    var backgroundInputCount: Int? = nil
    /// Background agents (watchers, parallel requests) still running in this tab; nil when none.
    var backgroundTaskCount: Int? = nil
    /// Their `subagents[].id`s (`[]` when none); nil from older Macs. A cached older reply can still
    /// show a finished background agent running, so any not listed is settled as finished.
    var backgroundTaskIDs: [String]? = nil
    /// Cantrip Home only: builds holding a slot in the Mac's build queue. Nil while the queue is off.
    var buildsRunning: Int? = nil
    /// Cantrip Home only: builds waiting for a slot.
    var buildsWaiting: Int? = nil
    var pendingInputs: [CantripInputRequest]? = nil
    /// Seconds since 1970 of the tab's latest run: when it started while working, else when it
    /// finished. Nil from older hosts and for tabs that have not run.
    var lastActivityAt: Double? = nil
    /// One line about the tab's latest reply, for tab lists. Nil from older hosts.
    var preview: String? = nil
    /// The tab can start its next prompt in a new model session, keeping its history. Nil from
    /// older Macs; false for Cantrip Home.
    var supportsStartFresh: Bool? = nil
    var supportsTurnCheckpoints: Bool? = nil
    /// The Mac lists this tab's backend slash commands and skills
    /// (`GET /api/v1/sessions/{id}/commands`). Nil from older Macs, which never get that call.
    var supportsBackendCommands: Bool? = nil
    /// The latest message, when it is an error repeating the one before it with no reply between.
    var repeatedErrorMessageID: String? = nil
    /// The Mac continues a failed run from its error message (`POST …/resume` with a messageID).
    /// Nil from older Macs, which only resume the tab's paused run.
    var supportsContinueFromMessage: Bool? = nil
    /// Error rows that offer Continue: each failed run's latest error; empty while the tab works.
    var continuableMessageIDs: [String]? = nil
    /// The Mac deletes a message and the rest of its exchange (`POST …/delete-message`). Nil from
    /// older Macs, which never offer Delete Message.
    var supportsDeleteMessage: Bool? = nil
    /// The Mac uses a message's `location` (Settings › Location). Nil from older Macs, which
    /// answer for the Mac's location.
    var supportsClientLocation: Bool? = nil
    /// Messages deleted from this tab, on any device. Every cached page drops them.
    var deletedMessageIDs: [String]? = nil
    /// The tab's persistent shell is open to paired clients (`…/terminal`). Nil from older Macs;
    /// false for Private Local.
    var supportsTerminal: Bool? = nil
    /// A command (the user's or the agent's) is running in that shell.
    var terminalBusy: Bool? = nil
    /// Queued messages can run in child tabs (`POST …/queue/{id}/fork`). Nil from older Macs.
    var supportsChildTabs: Bool? = nil
    /// Full inline child tab conversations (`GET …/children/{id}/conversation`). Nil from older Macs.
    var supportsChildConversation: Bool? = nil
    /// Quote-replying to specific responses (`POST …/messages` with `replyTo`). Nil from older Macs.
    var supportsMessageReplies: Bool? = nil
    /// Queued messages carry the Mac's suggested `plan`. Nil from older Macs.
    var supportsQueuePlans: Bool? = nil
    /// Why this tab can't start a child tab right now (caps full, a child itself, …).
    var childTabsUnavailableReason: String? = nil
    /// A child tab: the tab whose queued message it runs. The Mac lists it right after its parent.
    var parentID: String? = nil
    var child: CantripRemoteChildTab? = nil
    /// "@" in this tab's (or Home's) composer suggests tabs, sent as `@[Label](cantrip-tab:<ID>)`
    /// (`CantripTabMentions`). Nil from older Macs and false for private tabs: no mention UI.
    var supportsTabMentions: Bool? = nil
    /// Other composers may suggest this tab. Nil (older Macs) counts as false.
    var mentionable: Bool? = nil

    var transcript: [CantripRemoteMessage] { messages ?? [] }
    /// Sidebar/list metadata-only copy without duplicated message transcripts.
    var listingSummary: CantripRemoteSession {
        guard messages != nil else { return self }
        var copy = self
        copy.messages = nil
        return copy
    }
    /// A start status can arrive before the new reply. Don't reopen the previous turn's footer.
    var liveReplyID: String? {
        guard isStreaming, let last = transcript.last(where: \.isAssistantReply), last.completedAt == nil else { return nil }
        return last.id
    }
    /// Runs a parent's queued message in its own tab (and branch) until its work merges back.
    var isChildTab: Bool { parentID != nil }
    var lastActivityDate: Date? { lastActivityAt.map(Date.init(timeIntervalSince1970:)) }

    /// Count of active `cantrip schedule wait` waiters on this tab (compatible with older hosts
    /// that only send `activeWaitCount` / `activeWaitTitles`).
    var effectiveActiveWaitCount: Int {
        let titled = (activeWaitTitles ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        return max(activeWaitCount ?? 0, activeWaits?.count ?? 0, titled, isWaiting == true ? 1 : 0)
    }

    var hasActiveWaits: Bool { effectiveActiveWaitCount > 0 }

    /// Passive waiting state (precedence: Needs input > Working > Checks running > Waiting > Idle).
    var isWaitingOnWait: Bool {
        (pendingInputCount ?? 0) == 0 && !isStreaming && !isRunningChecks && hasActiveWaits
    }

    /// Checks running: busy with Cantrip's own work (merge, gates) while its agent isn't replying.
    /// Listed under Active like a working tab, with its own dot and label.
    var isRunningChecks: Bool {
        (pendingInputCount ?? 0) == 0 && !isStreaming && checksRunning == true
    }

    /// "Checks running" or the host's line for what runs.
    var checksSummary: String {
        let detail = checksDetail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return detail.isEmpty ? Self.checksRunningLabel : detail
    }

    static let checksRunningLabel = "Checks running"

    var primaryActiveWaitTitle: String? {
        if let first = activeWaits?.first?.title.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty {
            return first
        }
        if let first = activeWaitTitles?.first?.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty {
            return first
        }
        return nil
    }

    var primaryActiveWaitDetail: String? {
        let detail = activeWaits?.first?.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail?.isEmpty == false ? detail : nil
    }

    var nextActiveWaitUntilDate: Date? {
        let fromList = activeWaits?.compactMap(\.untilDate).min()
        if let fromList { return fromList }
        return activeWaitUntil.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
    }

    /// Formats a wait deadline ("10:30 PM" today, "Dec 13, 10:30 PM" on another day).
    static func formatWaitDeadline(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        CantripSharedFormatters.shared.waitDeadline(
            date, sameDay: calendar.isDate(date, inSameDayAs: now), calendar: calendar
        )
    }

    /// Concise summary of active registered wait(s), including deadline when exposed by the host.
    func activeWaitSummary(now: Date = Date(), includeDeadline: Bool = true) -> String? {
        let count = effectiveActiveWaitCount
        guard count > 0 else { return nil }
        let deadlineSuffix: String
        if includeDeadline, let until = nextActiveWaitUntilDate {
            deadlineSuffix = " · until \(Self.formatWaitDeadline(until, now: now))"
        } else {
            deadlineSuffix = ""
        }
        if count == 1, let title = primaryActiveWaitTitle {
            return "Waiting on “\(title)”\(deadlineSuffix)"
        }
        if count > 1 {
            return "Waiting on \(count) waits\(deadlineSuffix)"
        }
        return "Waiting on an active wait\(deadlineSuffix)"
    }

    /// Shows background agents the Mac no longer runs as finished. Replies paged in earlier are
    /// kept without being fetched again, so a watcher that finished after its reply left the
    /// recent window would otherwise stay "running" here, with a Stop the Mac answers "finished".
    mutating func settleBackgroundAgents() {
        guard let ids = backgroundTaskIDs, let current = messages else { return }
        let running = Set(ids)
        let settled = current.map { $0.settlingBackgroundAgents(running: running) }
        if settled != current { messages = settled }
    }
}

/// A task's schedule. Screens show the Mac's `summary` ("Last day of every month at 9:30 PM"),
/// so a kind this app doesn't know yet still reads correctly.
struct CantripHomeSchedule: Decodable, Equatable {
    enum Kind: String, Decodable {
        case once
        case interval
        case weekdays
        case monthly
        /// A kind from a newer Mac.
        case other
    }

    /// A monthly schedule's day: a day number (days a month doesn't have run on its last day)
    /// or the last day. JSON: a number or "last".
    enum MonthDay: Decodable, Equatable {
        case day(Int)
        case last

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let day = try? container.decode(Int.self) {
                self = day == -1 ? .last : .day(day)
            } else if try container.decode(String.self).lowercased() == "last" {
                self = .last
            } else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "monthDay is a day number or \"last\""
                )
            }
        }
    }

    let kind: Kind
    let summary: String
    let timeZone: String
    let startAt: Date?
    let intervalMinutes: Int?
    let weekdays: [Int]?
    let hour: Int?
    let minute: Int?
    /// Monthly schedules only. Macs send them as `weekdays` plus `monthDay`, a kind older
    /// apps decode.
    let monthDay: MonthDay?

    enum CodingKeys: String, CodingKey {
        case kind, summary, timeZone, startAt, intervalMinutes, weekdays, hour, minute, monthDay
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        monthDay = try? container.decodeIfPresent(MonthDay.self, forKey: .monthDay)
        let known = Kind(rawValue: try container.decode(String.self, forKey: .kind)) ?? .other
        kind = monthDay != nil && (known == .weekdays || known == .monthly) ? .monthly : known
        summary = try container.decode(String.self, forKey: .summary)
        timeZone = try container.decode(String.self, forKey: .timeZone)
        startAt = try container.decodeIfPresent(Date.self, forKey: .startAt)
        intervalMinutes = try container.decodeIfPresent(Int.self, forKey: .intervalMinutes)
        weekdays = try container.decodeIfPresent([Int].self, forKey: .weekdays)
        hour = try container.decodeIfPresent(Int.self, forKey: .hour)
        minute = try container.decodeIfPresent(Int.self, forKey: .minute)
    }
}

struct CantripHomeTaskRun: Decodable, Equatable, Identifiable {
    let id: UUID
    let startedAt: Date
    let finishedAt: Date
    let status: String
    let summary: String
    /// The model the run used; older Macs and runs omit it.
    var model: String? = nil
    /// Cards from the run's weather, places and card blocks; older Macs omit them.
    var cards: [CantripCard]? = nil
}

/// A scheduled-task or incident run on the Mac: in its own hidden session, or handed to the
/// project tab that owns it.
struct CantripHomeBackgroundRun: Decodable, Equatable, Identifiable {
    let id: UUID
    let kind: String
    let label: String
    var taskID: UUID? = nil
    let startedAt: Date
    var finishedAt: Date? = nil
    let status: String
    let summary: String
    /// The live hidden session, while it runs.
    var sessionID: String? = nil
    /// "hidden" or "tab"; older Macs omit it.
    var route: String? = nil
    var repeats: Int? = nil
    var handoffs: [CantripRemoteDelegation]? = nil
    /// This run's own live status; older Macs send one shared activity instead.
    var activity: String? = nil
    var canStop: Bool? = nil
    /// Approvals and questions the live run waits on, answered through its `sessionID`.
    var inputs: [CantripInputRequest]? = nil
    /// The model a hidden run used; older Macs omit it.
    var model: String? = nil
    /// Cards from the run's weather, places and card blocks; older Macs omit them.
    var cards: [CantripCard]? = nil

    var isIncident: Bool { kind == "incident" }
    var isRunning: Bool { status == "running" }
    var isHandedOff: Bool { route == "tab" }
    var tabHandoff: CantripRemoteDelegation? { isHandedOff ? handoffs?.last : nil }
    var needsInput: Bool { isRunning && (!(inputs ?? []).isEmpty || activity == "Needs your input") }
}

struct CantripHomeBackgroundQueuedRun: Decodable, Equatable, Identifiable {
    let id: UUID
    let kind: String
    let label: String
    var reason: String? = nil
    var repeats: Int? = nil
}

struct CantripHomeBackgroundSnapshot: Decodable, Equatable {
    let sessionID: String
    let runs: [CantripHomeBackgroundRun]
    let queued: [CantripHomeBackgroundQueuedRun]
    var activity: String? = nil
    let revision: String
    var maxParallel: Int? = nil
    var runningCount: Int? = nil
    var supportsStop: Bool? = nil
    /// The Mac's build queue ("Heavy builds take turns"); nil while it's off or from older Macs.
    var builds: CantripBuildQueueSnapshot? = nil
    /// Tabs with background agents still running, in tab order; nil when none or from older Macs.
    var tabTasks: [CantripTabBackgroundTasks]? = nil
    /// Multi-device compute fleet telemetry (`~/.cache/Cantrip/fleet/workers.json`); nil when unconfigured.
    var fleet: CantripFleetSnapshot? = nil
}

struct CantripFleetWorkerSnapshot: Decodable, Equatable, Identifiable {
    let id: String
    let label: String
    let transport: String
    let os: String
    let arch: String
    let state: String
    let capabilities: [String]
    let maxSlots: Int
    let activeSlots: Int
    let cores: Int
    let totalRAMGB: Double
    let freeRAMGB: Double
    let freeDiskGB: Double
    let cpuIdlePct: Double
    let headroomScore: Double
    var protectedProcess: String? = nil
    var backoffUntil: Double? = nil
    var note: String? = nil
    let probedAt: Double
}

struct CantripFleetSnapshot: Decodable, Equatable {
    let workers: [CantripFleetWorkerSnapshot]
    let generatedAt: Double
    let onlineCount: Int
    let totalCount: Int
}

/// A tab's running background agents, as its replies list them.
struct CantripTabBackgroundTasks: Decodable, Equatable, Identifiable {
    let tabID: String
    let tabTitle: String
    let tasks: [CantripRemoteSubagent]

    var id: String { tabID }
}

/// Builds on the Mac taking turns for a few build slots.
struct CantripBuildQueueSnapshot: Decodable, Equatable {
    struct Build: Decodable, Equatable {
        let pid: Int
        let title: String
        /// "tab", "child", "ci" or "background".
        let source: String
        /// When it got its slot, or when it started waiting.
        let since: Double
        var tabID: String? = nil
        var tabTitle: String? = nil
        /// A CI job's "repo · workflow".
        var job: String? = nil
        /// "job" for other long work on the Mac (not a build-queue build); source "other" when no tab started it.
        var kind: String? = nil
        /// "running", "waitingOnDisk", "idle" or "paused".
        var state: String? = nil
        var project: String? = nil
        /// What it's doing now.
        var step: String? = nil
        var logFile: String? = nil
        var logLine: String? = nil
        var logUpdatedAt: Double? = nil
        /// Percent of the whole Mac, memory in bytes, processes in its group.
        var cpu: Double? = nil
        var memory: Int64? = nil
        var processes: Int? = nil
        /// Its steps and the one it's on, when the Mac knows them (its log's `[3/6] Name` lines, or
        /// the commands its shell runs one after another).
        var pipeline: Pipeline? = nil

        struct Pipeline: Decodable, Equatable {
            /// Step names in order; "" for a step it hasn't named yet.
            let steps: [String]
            /// The step it's on, from 1; the ones before it are done.
            let current: Int
            /// How far the current step is (0...1), when its log prints a percentage.
            var fraction: Double? = nil
        }
    }

    let enabled: Bool
    /// The Builds at once setting.
    let slots: Int
    /// Builds that may run now: 1 while the Mac is busy or short of memory.
    let limit: Int
    var reason: String? = nil
    let running: [Build]
    let waiting: [Build]

    var isEmpty: Bool { running.isEmpty && waiting.isEmpty }
}

struct CantripHomeTaskField: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable {
        case text
        case longText
        case number
        case boolean
        case date
        case dateTime
        case choice
        case url
    }

    let key: String
    let label: String
    let kind: Kind
    let required: Bool
    let options: [String]?

    var id: String { key }
}

/// One collapsible section of a grouped workspace list.
struct CantripHomeTaskListGroup: Decodable, Equatable {
    let title: String
    let values: [String]
    /// Starts collapsed until the user expands it on this device.
    var collapsed: Bool? = nil
}

struct CantripHomeTaskListPresentation: Decodable, Equatable {
    let titleField: String
    let subtitleFields: [String]
    let badgeField: String?
    let dateField: String?
    /// A choice field that splits the list into sections; older Macs never send it.
    var groupField: String? = nil
    var groups: [CantripHomeTaskListGroup]? = nil
}

struct CantripHomeTaskDetailSection: Decodable, Equatable, Identifiable {
    let title: String?
    let fields: [String]

    var id: String { "\(title ?? ""):\(fields.joined(separator: ","))" }
}

struct CantripHomeTaskRecord: Decodable, Equatable, Identifiable {
    let id: UUID
    let values: [String: String]
    let createdAt: Date
    let updatedAt: Date
}

struct CantripHomeTaskWorkspace: Decodable, Equatable {
    let recordLabel: String
    let recordLabelPlural: String?
    let icon: String
    let fields: [CantripHomeTaskField]
    let list: CantripHomeTaskListPresentation
    let detailSections: [CantripHomeTaskDetailSection]
    let records: [CantripHomeTaskRecord]
    /// What the Mac builds from the records; a record's detail asks for its weather and map cards.
    var cards: [CantripHomeTaskCardSpec]? = nil

    var hasRecordCards: Bool { (cards ?? []).contains { $0.kind == "weather" || $0.kind == "map" } }
}

/// One of a workspace's cards, as far as this app needs to know: what kind it is.
struct CantripHomeTaskCardSpec: Decodable, Equatable {
    let kind: String

    init(from decoder: Decoder) throws {
        kind = (try? decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .kind)) ?? ""
    }

    enum Keys: String, CodingKey { case kind }
}

struct CantripHomeTask: Decodable, Equatable, Identifiable {
    let id: UUID
    var title: String
    var prompt: String
    let schedule: CantripHomeSchedule
    let hasSchedule: Bool?
    let workspace: CantripHomeTaskWorkspace?
    var enabled: Bool
    let createdAt: Date
    let updatedAt: Date
    let nextRunAt: Date?
    let lastRunAt: Date?
    let state: String
    let activeRunID: UUID?
    let runs: [CantripHomeTaskRun]
    /// The task's own Copilot model and effort; nil runs on Home's model.
    var model: String? = nil
    var effort: String? = nil
    /// Cards the Mac built from the workspace's records (`workspaceCards` in the tasks snapshot).
    var workspaceCards: [CantripCard]? = nil

    var isScheduled: Bool { hasSchedule != false }
    /// "claude-sonnet-5.5 · high", or nil when the task follows Home's model.
    var modelSummary: String? {
        guard model != nil || effort != nil else { return nil }
        return [model ?? "Home's model", effort.map { "\($0) effort" }].compactMap { $0 }
            .joined(separator: " · ")
    }
}

struct CantripHomeArtifact: Decodable, Equatable, Identifiable {
    let id: UUID
    let title: String
    let relativePath: String
    let kind: String
    let mimeType: String
    let size: Int
    let createdAt: Date
}

/// One build on the Mac's private over-the-air install page (Home's Builds tab).
struct CantripOTABuild: Decodable, Equatable, Identifiable, Sendable {
    /// `<bundle id>/<build folder>` on the Mac; also addresses the icon.
    let id: String
    let bundleID: String
    let title: String
    let version: String
    let build: String
    let note: String?
    let hasIcon: Bool
    let size: Int64?
    let sizeLabel: String?
    let profileName: String?
    let profileKind: String?
    let profileExpires: String?
    let publishedAt: Date
    let publishedLabel: String?
    let sourceCommit: String?
    /// The https manifest the install link points at (tailnet-only).
    let manifestURL: String
    /// `itms-services://?action=download-manifest&url=…`
    let installURL: String
}

/// One install-page entry: builds sharing a page key, newest first.
struct CantripOTAApp: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let bundleID: String
    let builds: [CantripOTABuild]
}

struct CantripOTABuildsSnapshot: Decodable, Equatable, Sendable {
    let apps: [CantripOTAApp]
    let pageURL: String?
    /// False when the Mac has no install page folder at all.
    let available: Bool
    let skipped: Int
    let revision: String
}

struct CantripOTAIconResponse: Decodable {
    let data: Data
}

struct CantripHomeTasksResponse: Decodable {
    /// Absent when the host answers `unchanged` for the revision the client already has.
    let tasks: [CantripHomeTask]?
    let revision: String
    let error: String?
    let supportsReordering: Bool?
    let unchanged: Bool?
    /// Each workspace's cards built from its records, by task ID; older Macs omit it.
    var workspaceCards: [String: [CantripCard]]? = nil
    /// The Mac serves Home's views (`/api/v1/home/views`); older Macs omit it.
    var supportsViews: Bool? = nil

    /// The tasks with their workspace cards attached.
    var tasksWithCards: [CantripHomeTask]? {
        tasks?.map { task in
            var task = task
            task.workspaceCards = workspaceCards?[task.id.uuidString]
            return task
        }
    }
}

struct CantripHomeRecordCardsResponse: Decodable {
    var cards: [CantripCard]? = nil
    var refreshAfter: Int? = nil
}

struct CantripHomeLiveCardsResponse: Decodable {
    struct Entry: Decodable {
        let runID: UUID
        let card: CantripCard
    }

    /// Absent when the Mac answers `unchanged` for the revision the client already has.
    var cards: [CantripLossy<Entry>]? = nil
    let revision: String
    var staleAfter: TimeInterval? = nil
    var liveWindow: TimeInterval? = nil
    var unchanged: Bool? = nil
}

/// The current versions of the latest runs' live cards (a forecast the Mac keeps current), which
/// the tasks list sends as stored (`liveCards=separate`), so a rebuilt forecast doesn't resend the
/// list. A live card older than `staleAfter` is being rebuilt and says "Updating…" until it lands.
struct CantripHomeLiveCards: Equatable {
    /// By `key(runID:cardID:)`.
    var cards: [String: CantripCard] = [:]
    var revision = ""
    var staleAfter: TimeInterval = 15 * 60
    /// After this long from its run's end a card isn't kept current, and shows as it last was.
    var liveWindow: TimeInterval = 24 * 3_600

    static func key(runID: UUID, cardID: String) -> String { "\(runID.uuidString)/\(cardID)" }

    /// A task's latest run's cards as they should show at `now`: each live card's current version
    /// when fetched, and which are out of date. Before any is fetched, an old one reads as updating.
    static func shown(_ run: CantripHomeTaskRun, live: CantripHomeLiveCards?,
                      now: Date = Date()) -> (cards: [CantripCard], updating: Set<String>) {
        let limits = live ?? CantripHomeLiveCards()
        let kept = now.timeIntervalSince(run.finishedAt) < limits.liveWindow
        var updating = Set<String>()
        let cards = (run.cards ?? []).map { card -> CantripCard in
            guard card.live == true else { return card }
            let current = live?.cards[key(runID: run.id, cardID: card.id)] ?? card
            let updated = current.source?.updatedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
            if kept, updated.map({ now.timeIntervalSince($0) >= limits.staleAfter }) ?? true {
                updating.insert(card.id)
            }
            return current
        }
        return (cards, updating)
    }

    /// Whether any task's latest run has a card the Mac still keeps current.
    static func needed(_ tasks: [CantripHomeTask], live: CantripHomeLiveCards?, now: Date = Date()) -> Bool {
        let window = live?.liveWindow ?? CantripHomeLiveCards().liveWindow
        return tasks.contains { task in
            guard let run = task.runs.first, now.timeIntervalSince(run.finishedAt) < window else { return false }
            return run.cards?.contains { $0.live == true } == true
        }
    }
}

typealias CantripHomeTasksSnapshot = (
    tasks: [CantripHomeTask], revision: String, error: String?, supportsReordering: Bool, supportsViews: Bool
)

struct CantripHomeViewsResponse: Decodable {
    /// Absent when the host answers `unchanged` for the revision the client already has.
    let views: [CantripLossy<CantripHomeViewSummary>]?
    let revision: String
    let unchanged: Bool?
    let supportsViewActions: Bool?
}

/// `POST …/views/<id>/pin` answers the view's summary (bare, or under `view`).
struct CantripHomeViewPinResponse: Decodable {
    let view: CantripHomeViewSummary

    enum Keys: String, CodingKey { case view }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: Keys.self),
           let view = try? container.decode(CantripHomeViewSummary.self, forKey: .view) {
            self.view = view
        } else {
            view = try CantripHomeViewSummary(from: decoder)
        }
    }
}

struct CantripHomeArtifactsResponse: Decodable {
    let artifacts: [CantripHomeArtifact]?
    let revision: String
    let unchanged: Bool?
    /// The Mac streams original files (`…/file`) and folder zips (`…/folder`).
    let supportsDownloads: Bool?
}

struct CantripHomeArtifactDataResponse: Decodable {
    struct Summary: Decodable {
        let id: UUID
        let title: String
        let mimeType: String
    }
    let artifact: Summary
    let data: Data
}

/// Optional per-section revision tokens advertised by `GET /api/v1/sessions` and multiplexed SSE
/// `homeRevisions` events so clients skip unchanged or off-screen Home sub-tab HTTP fetches.
struct CantripHomeSectionRevisions: Equatable, Sendable {
    var tasks: String? = nil
    var artifacts: String? = nil
    var views: String? = nil
    var spaces: String? = nil
    var goals: String? = nil
    var decisions: String? = nil
    var leases: String? = nil
    var liveCards: String? = nil
    /// Open action cards; nil from Macs that can't list them.
    var approvals: String? = nil

    var isEmpty: Bool {
        tasks == nil && artifacts == nil && views == nil && spaces == nil
            && goals == nil && decisions == nil && leases == nil && liveCards == nil && approvals == nil
    }
}

struct CantripSessionsResponse: Decodable {
    var sessions: [CantripRemoteSession]
    /// Cantrip Home's summary, listed alongside the tabs by hosts with Home enabled.
    var home: CantripRemoteSession?
    /// Familiar's summary, listed alongside the tabs by hosts with Home enabled.
    var familiar: CantripRemoteSession?
    /// Named groups for the tab lists, in order; nil from Macs without sections.
    var sections: [CantripTabSection]?
    var supportsTabSections: Bool?
    /// The cluster's Macs a tab can run on; nil with a single one.
    var devices: [CantripClusterDevice]?
    /// The host keeps a key for each paired app, so that it can follow a new coordinator.
    var clusterClients: Bool?
    /// Moves whenever one of the Mac's settings changes (`/api/v1/settings`); nil from older Macs.
    var settingsRevision: String?
    /// Mac apps agents use in background windows; nil from older Macs.
    var agentWindows: Int?
    var privateMascotRevision: String?
    var privateMascotError: String?
    var mascotProfile: CantripHostMascotProfile?
    var mascotCatalogRevision: String?
    var supportsSpecialistAgents: Bool?
    var agentsRevision: String?
    var rulesRevision: String?
    var agentSessions: [String: CantripRemoteSession]?
    /// Optional Home section revision tokens (nil on older Macs -> legacy polling fallback).
    var tasksRevision: String?
    var artifactsRevision: String?
    var viewsRevision: String?
    var spacesRevision: String?
    var goalsRevision: String?
    var decisionsRevision: String?
    var leasesRevision: String?
    var liveCardsRevision: String?
    var approvalsRevision: String?

    var homeRevisions: CantripHomeSectionRevisions? {
        let rev = CantripHomeSectionRevisions(
            tasks: tasksRevision,
            artifacts: artifactsRevision,
            views: viewsRevision,
            spaces: spacesRevision,
            goals: goalsRevision,
            decisions: decisionsRevision,
            leases: leasesRevision,
            liveCards: liveCardsRevision,
            approvals: approvalsRevision
        )
        return rev.isEmpty ? nil : rev
    }
}

struct CantripTabSectionsResponse: Decodable {
    let sections: [CantripTabSection]
    var section: CantripTabSection?
}

struct CantripSessionResponse: Decodable {
    let session: CantripRemoteSession
}

/// Lightweight reply from `POST /api/v1/sessions/{id}/messages?ack=compact`.
struct CantripMessageAckResponse: Decodable, Equatable, Sendable {
    let ok: Bool
    let accepted: Bool
    let deduplicated: Bool
    let sessionID: String
    let clientMessageID: String?
    let messageID: String?
    let queued: Bool
    let isStreaming: Bool
    let queuedCount: Int
    let historyRevision: String?
    var latestSeq: UInt64? = nil
    /// Present only if an older host ignored `?ack=compact` and returned the full session payload.
    var fallbackSession: CantripRemoteSession? = nil

    enum CodingKeys: String, CodingKey {
        case ok, accepted, deduplicated, sessionID, clientMessageID, messageID,
             queued, isStreaming, queuedCount, historyRevision, latestSeq
    }
}

struct CantripChildForkResponse: Decodable {
    let session: CantripRemoteSession
    let childID: String
}

struct CantripSessionUpdate: Decodable {
    let session: CantripRemoteSession?
    let unchanged: Bool?
}

struct CantripErrorResponse: Decodable {
    let error: String
}

struct CantripMCPAppServerResponse: Decodable {
    let result: [String: MCPAppJSONValue]
}

struct CantripMCPAppMessageResponse: Decodable {
    let accepted: Bool
    let text: String
}

struct CantripMCPAppAcceptedResponse: Decodable {
    let accepted: Bool
}

struct CantripSubagentCancelResponse: Decodable {
    let cancelled: Bool
}

