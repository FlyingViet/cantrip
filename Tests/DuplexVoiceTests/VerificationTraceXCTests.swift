import Foundation
import XCTest
@testable import Cantrip

/// Records what the real implementation does, for `Scripts/verify-gate` to replay through the
/// executable forms of the specs in `Specs/tla/` (Verification/specs) and to compare with the
/// independent references (Verification/reference).
///
/// Each test drives production code (the classifier, `BackendLimitTracker`, `BackendFallback`,
/// `RemoteSSEBroker`, `ChatSession`'s input requests, `MCPRelay.authenticatePeer`) and writes one
/// JSON file into `CANTRIP_VERIFY_TRACE_DIR` (a temporary folder when unset). Everything recorded
/// is synthetic: seeded choices, abstract state names and sample phrases, never user content.
/// The tests themselves only check that recording worked; the verdicts are the gate's.
final class VerificationTraceXCTests: XCTestCase {
    // MARK: - Output

    private static let outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let url = env.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-verify-traces-\(getpid())")
            : URL(fileURLWithPath: env)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func write(_ name: String, _ object: Any) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: Self.outputDirectory.appendingPathComponent(name), options: .atomic)
    }

    /// SplitMix64: the same seed gives the same walk on every machine.
    private struct SeededGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func pick(_ count: Int) -> Int { Int(next() % UInt64(max(1, count))) }
        mutating func element<T>(_ items: [T]) -> T { items[pick(items.count)] }
    }

    // MARK: - Limit-phrase classification (differential)

    func testRecordLimitPhraseClassification() throws {
        let corpus = Self.repoRoot.appendingPathComponent("Verification/fixtures/corpus/limit_phrases.json")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: corpus)) as? [String: Any]
        let phrases = try XCTUnwrap(object?["phrases"] as? [String])
        XCTAssertGreaterThan(phrases.count, 100)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var rows: [[String: Any]] = []
        for text in phrases {
            let kind = BackendFailoverClassifier.classify(errorText: text, usageLimitReport: nil, isOnline: true, failClosed: true)
            let name: String
            switch kind {
            case .usageLimit: name = "usageLimit"
            case .modelUnavailable: name = "modelUnavailable"
            case .providerOutage: name = "providerOutage"
            case .nonFailover: name = "nonFailover"
            }
            var row: [String: Any] = [
                "text": text,
                "kind": name,
                "isLimit": UsageLimit.isLimitError(text),
                "unrecognised": BackendFailoverClassifier.isUnrecognised(text),
            ]
            if let reset = UsageLimit.resetDate(in: text, now: now) {
                row["resetSeconds"] = Int(reset.timeIntervalSince(now).rounded())
            }
            rows.append(row)
        }
        try write("limit_classification.json", ["rows": rows])
    }

    // MARK: - Model-scoped usage limits (differential)

    /// The real `BackendLimitTracker` and `BackendFallback` over a grid: which models a refusal
    /// blocks (a refusal naming its model blocks only that model's scope), which backup takes over,
    /// and whether a usage read at a given room lifts a limit a reading or a refusal set.
    func testRecordModelScopedLimits() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let models: [BackendKind: (run: String, probes: [String])] = [
            .claudeCode: ("claude-fable-5-2", ["claude-fable-5-2", "claude-opus-5-5", "opus", "claude-sonnet-5-5", "claude-haiku-5-5"]),
            .codex: ("gpt-6-luna", ["gpt-6-luna", "gpt-6-sol"]),
            .antigravity: ("gemini-4-argon-high", ["gemini-4-argon-high", "gemini-4-neon-xhigh", "claude-opus-5-5-high", "gpt-6-agy"]),
            .copilot: ("gpt-6-luna", ["gpt-6-luna", "claude-opus-5-5"]),
        ]
        let messages = [
            "You've hit your Fable limit · resets 8pm (America/Los_Angeles).",
            "You've hit your Opus limit",
            "You've hit your Mythos limit",
            "You've hit your usage limit.",
            "You've hit your weekly limit",
            "Rate limit reached for gpt-6-luna. Try again in 2 hours.",
            "You hit the Gemini 4 Argon limit. Resets in 2h.",
            "You've hit the Claude Opus limit",
            "Individual quota reached. Resets in 45m.",
        ]
        var rows: [[String: Any]] = []
        for kind in [BackendKind.claudeCode, .codex, .antigravity, .copilot] {
            let (run, probes) = models[kind]!
            for message in messages {
                for window in [false, true] {
                    let tracker = BackendLimitTracker()
                    let report = window ? UsageLimitReport(code: "sample", resetsAt: now.addingTimeInterval(3_600), window: "account") : nil
                    tracker.markLimited(kind, model: run, message: message, report: report, now: now)
                    var row: [String: Any] = [
                        "backend": kind.rawValue, "model": run, "message": message, "window": window,
                        "blocked": probes.map { tracker.routingBlock(kind, model: $0, now: now) != nil },
                        "probes": probes,
                    ]
                    if kind == .claudeCode {
                        let chain = [FallbackEntry(backend: BackendKind.antigravity.rawValue, model: "gemini-4-neon-xhigh"),
                                     FallbackEntry(backend: BackendKind.claudeCode.rawValue, model: "claude-opus-5-5")]
                        row["next"] = BackendFallback.next(after: kind, model: run, chain: chain, homeRun: false,
                                                           tracker: tracker, now: now).map { "\($0.backend)|\($0.model)" } ?? ""
                    }
                    rows.append(row)
                }
            }
        }
        var reads: [[String: Any]] = []
        for refused in [false, true] {
            for room in [0, 0.4, 1, 3, 4.9, 5, 20, 60] {
                let tracker = BackendLimitTracker()
                let report = UsageLimitReport(code: "usage/gemini-5h", resetsAt: now.addingTimeInterval(4 * 3_600),
                                              scope: "gemini", window: "gemini-5h")
                tracker.markLimited(.antigravity, message: "limit", report: report, predicted: !refused, now: now)
                let reading = BackendLimitTracker.QuotaReading(window: "gemini-5h", scope: "gemini", roomPercent: room, exhausted: room <= 0)
                tracker.applyReadings(.antigravity, [reading], sentAt: now.addingTimeInterval(60), now: now.addingTimeInterval(61))
                reads.append(["refused": refused, "room": room,
                              "lifted": tracker.usageLimitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: now.addingTimeInterval(61)) == nil])
            }
        }
        XCTAssertGreaterThan(rows.count, 50)
        try write("model_scoped_limits.json", ["rows": rows, "reads": reads])
    }

    // MARK: - Replay window selection (differential)

    func testRecordReplayWindowSelection() throws {
        var cases: [[String: Any]] = []
        for ringCap in [1, 2, 3, 8] {
            for gap in [2, 4, 128] {
                for published in [0, 1, 2, 3, 5, 9, 12] {
                    let broker = RemoteSSEBroker()
                    broker.maxReplayFramesPerSession = ringCap
                    broker.maxReplaySeqGap = UInt64(gap)
                    let session = UUID()
                    let message = UUID()
                    var seqs: [UInt64] = []
                    for i in 0..<published {
                        seqs.append(broker.publishTextDelta(sessionID: session, messageID: message, delta: "x", offset: i))
                    }
                    XCTAssertFalse(seqs.contains(0))
                    let index = Dictionary(uniqueKeysWithValues: seqs.enumerated().map { ($1, $0 + 1) })
                    let base = (seqs.first ?? 1) - 1
                    for cursor in 0...published + 2 {
                        let afterSeq = cursor == 0 ? base : cursor > published ? (seqs.last ?? base) + UInt64(cursor - published) : seqs[cursor - 1]
                        for budget in [Int.max, 3] {
                            let preview = broker.catchUpPreview(sessionID: session, afterSeq: afterSeq, frameBudget: budget)
                            var row: [String: Any] = ["ringCap": ringCap, "maxGap": gap, "published": published, "cursor": cursor]
                            if budget != .max { row["frameBudget"] = budget }
                            switch preview {
                            case .replay(let ids):
                                row["kind"] = "replay"
                                row["frames"] = ids.map { index[$0] ?? -1 }
                            case .resync(let reason, let latest):
                                row["kind"] = "resync"
                                row["reason"] = reason
                                row["latest"] = index[latest] ?? (published == 0 ? 0 : -1)
                            }
                            cases.append(row)
                        }
                    }
                }
            }
        }
        try write("replay_window.json", ["cases": cases])
    }

    // MARK: - SSE resync / replay (trace)

    /// The host side is the real broker: its ring and its catch-up decision. The client follows
    /// the spec's merge rules (the clients' own code is tested in their suites).
    func testRecordSSEResyncTraces() throws {
        let maxSeq = 8, ringCap = 2, maxGap = 3
        var traces: [[String: Any]] = []
        for seed in 1...24 {
            var rng = SeededGenerator(state: UInt64(seed) &* 7_919)
            let broker = RemoteSSEBroker()
            broker.maxReplayFramesPerSession = ringCap
            broker.maxReplaySeqGap = UInt64(maxGap)
            let session = UUID(), message = UUID()
            var seqs: [UInt64] = []
            var mode = "live", resyncPending = false, cursor = 0, snapBase = 0
            var delivered: [Int] = [], buffer: [Int] = []
            var lastKind = "none", lastReplay: [Int] = []

            func merge(_ chunk: Int) { if chunk > delivered.count { delivered.append(chunk) } }
            func state() -> [String: Any] {
                let kept = broker.replayCount(for: session)
                return [
                    "publishedSeq": seqs.count,
                    "ringFloor": kept == 0 ? 1 : seqs.count - kept + 1,
                    "durableAvailable": false,
                    "clientMode": mode, "resyncPending": resyncPending, "clientCursor": cursor,
                    "clientDelivered": delivered, "resyncSnapBase": snapBase, "resyncBuffer": buffer,
                    "lastCatchUpKind": lastKind, "lastReplaySeqs": lastReplay,
                ]
            }
            let initial = state()
            var steps: [[String: Any]] = []
            for _ in 0..<40 {
                var enabled = ["ClientDisconnect", "ClientReconnect", "CompleteResyncSnapshot"]
                if seqs.count < maxSeq { enabled += ["PublishDelta", "PublishDelta", "PublishDelta"] }
                let action = rng.element(enabled)
                switch action {
                case "PublishDelta":
                    seqs.append(broker.publishTextDelta(sessionID: session, messageID: message, delta: "x", offset: seqs.count))
                    if mode == "live" { cursor = seqs.count; merge(seqs.count) }
                    else if mode == "resyncing" { buffer.append(seqs.count) }
                case "ClientDisconnect":
                    guard mode != "disconnected" else { continue }
                    mode = "disconnected"; buffer = []
                case "ClientReconnect":
                    guard mode == "disconnected" else { continue }
                    let base = (seqs.first ?? 1) - 1
                    let preview = broker.catchUpPreview(sessionID: session, afterSeq: cursor == 0 ? base : seqs[cursor - 1])
                    let index = Dictionary(uniqueKeysWithValues: seqs.enumerated().map { ($1, $0 + 1) })
                    if resyncPending {
                        mode = "resyncing"; snapBase = seqs.count; buffer = []; lastKind = "resync"; lastReplay = []
                    } else {
                        switch preview {
                        case .replay(let ids) where ids.isEmpty:
                            mode = "live"; lastKind = "empty"; lastReplay = []
                        case .replay(let ids):
                            let frames = ids.map { index[$0] ?? -1 }
                            frames.forEach(merge)
                            mode = "live"; cursor = frames.last ?? cursor; lastKind = "replay"; lastReplay = frames
                        case .resync:
                            mode = "resyncing"; resyncPending = true; snapBase = seqs.count; buffer = []
                            lastKind = "resync"; lastReplay = []
                        }
                    }
                case "CompleteResyncSnapshot":
                    guard mode == "resyncing" else { continue }
                    delivered = Array(1...max(1, seqs.count)).filter { $0 <= seqs.count }
                    buffer.forEach(merge)
                    mode = "live"; resyncPending = false; cursor = seqs.count; buffer = []
                default:
                    continue
                }
                steps.append(["action": action, "state": state()])
            }
            traces.append([
                "spec": "SSEResyncReplay", "seed": seed,
                "constants": ["MaxSeq": maxSeq, "RingCap": ringCap, "MaxReplayGap": maxGap],
                "init": initial, "steps": steps,
            ])
        }
        try write("sse_traces.json", ["traces": traces])
    }

    // MARK: - Backend failover (trace)

    private static let errorSamples: [String: [String]] = [
        "usage_limit": ["You have hit your limit for this period.", "Error: quota exceeded", "usage limit reached, try again in 2 hours"],
        "individual_quota": ["Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s."],
        "outage": ["HTTP 503 Service Unavailable", "The backend exited with status 1", "overloaded_error"],
        "unrecognised": ["something odd happened", "zzz"],
        "explicit_non_failover": ["Context limit reached", "Cancelled by user"],
    ]

    /// The decision kernel is real: `BackendFailoverClassifier`, a private `BackendLimitTracker`,
    /// `BackendFallback.next` and `ChatSession.emptyTurnFailure`. The loop calls them in the order
    /// `ChatSession.automaticFailover` and the pre-send skip do (pinned by a source contract).
    @MainActor
    func testRecordBackendFailoverTraces() throws {
        let kinds: [BackendKind] = [.copilot, .codex, .antigravity]
        let chain = kinds.map { FallbackEntry(backend: $0.rawValue) }
        let now = Date()
        var traces: [[String: Any]] = []
        for seed in 1...24 {
            var rng = SeededGenerator(state: UInt64(seed) &* 104_729)
            let tracker = BackendLimitTracker()
            let session = ChatSession()
            defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: session.id) }
            var turnState = "idle", active = 0, attempted: [Int] = [], lastFailure = "none", fallbackCount = 0
            var replyID: UUID?

            // The tracker can hold a usage limit and an outage for one backend at once; the spec has
            // one health value per backend, in which an outage outranks a limit.
            func health(_ kind: BackendKind) -> String {
                if tracker.unavailableReason(kind) != nil || tracker.outageState(kind, model: "", now: now) != nil { return "outage" }
                guard tracker.usageLimitedUntil(kind, model: "", now: now) != nil else { return "healthy" }
                return tracker.blockedOnlyByReading(kind, model: "", now: now) ? "predicted_limited" : "refused_limited"
            }
            // The attempt's run stays on the session after it ends, as the spec's hasOutput does.
            func hasOutput() -> Bool { session.currentRunID != nil && session.emptyTurnFailure() == nil }
            func state() -> [String: Any] {
                [
                    "turnState": turnState, "activeBackend": active, "hasOutput": hasOutput(),
                    "backendHealth": kinds.map(health), "attempted": ["set": attempted.sorted()],
                    "lastFailure": lastFailure, "fallbackCount": fallbackCount,
                ]
            }
            func beginAttempt(_ backend: Int) {
                let runID = UUID()
                var reply = ChatMessage(role: .assistant, text: "")
                reply.runID = runID
                replyID = reply.id
                session.messages = [reply]
                session.currentRunID = runID
                session.currentRunPrompt = "sample question"
                session.currentRunOutputTokens = 0
                session.currentRunBackend = kinds[backend - 1]
                active = backend
            }
            func failOver(reason: String) {
                let excluding = Set(attempted.map { FallbackEntry(backend: kinds[$0 - 1].rawValue) })
                let next = BackendFallback.next(after: kinds[active - 1], model: "", chain: chain, homeRun: false,
                                                excluding: excluding, lastResort: true, tracker: tracker, now: now)
                lastFailure = reason
                if let kind = next?.kind, let index = kinds.firstIndex(of: kind) {
                    attempted.append(index + 1)
                    fallbackCount += 1
                    beginAttempt(index + 1)
                } else {
                    turnState = "exhausted"; active = 0
                }
            }
            func fail(with text: String) {
                let kind = kinds[active - 1]
                switch BackendFailoverClassifier.classify(errorText: text, usageLimitReport: nil, isOnline: true, failClosed: true) {
                case .nonFailover:
                    turnState = "failed_non_failover"; active = 0; lastFailure = "explicit_non_failover"
                case .usageLimit:
                    tracker.markLimited(kind, model: "", message: text, report: nil, now: now)
                    failOver(reason: text.lowercased().contains("individual quota") ? "individual_quota" : "usage_limit")
                case .modelUnavailable(let reason), .providerOutage(let reason):
                    let unrecognised = BackendFailoverClassifier.isUnrecognised(text)
                    tracker.markOutage(kind, model: "", modelSpecific: false, reason: reason,
                                       cooldown: unrecognised ? BackendFailoverClassifier.unrecognisedCooldown : nil, now: now)
                    failOver(reason: text.contains("finished without an answer") ? "silent_empty"
                        : unrecognised ? "unrecognised" : "outage")
                }
            }

            let initial = state()
            var steps: [[String: Any]] = []
            for _ in 0..<36 {
                var label: String
                switch turnState {
                case "idle":
                    let choice = rng.pick(5)
                    let backend = rng.pick(kinds.count) + 1
                    let kind = kinds[backend - 1]
                    if choice == 0, health(kind) == "healthy" {
                        tracker.markLimited(kind, model: "", message: "usage read",
                                            report: UsageLimitReport(code: "read", resetsAt: now.addingTimeInterval(3_600), window: "sample"),
                                            predicted: true, now: now)
                        label = "MarkPredictedLimit(\(backend))"
                    } else if choice == 1, health(kind) != "healthy" {
                        tracker.clear(kind)
                        label = "ExpireCooldown(\(backend))"
                    } else {
                        // ChatSession's pre-send skip: leave the primary only for a usable backup.
                        var start = 1
                        if tracker.routingBlock(kinds[0], model: "", now: now) != nil,
                           let fallback = BackendFallback.next(after: kinds[0], model: "", chain: chain, homeRun: false,
                                                               tracker: tracker, now: now)?.kind,
                           let index = kinds.firstIndex(of: fallback) {
                            start = index + 1
                        }
                        turnState = "running"; attempted = [start]; lastFailure = "none"
                        fallbackCount = start > 1 ? 1 : 0
                        beginAttempt(start)
                        label = "StartTurn"
                    }
                case "running":
                    let choice = rng.pick(8)
                    if choice <= 1, !hasOutput(), let replyID, let at = session.messages.firstIndex(where: { $0.id == replyID }) {
                        session.messages[at].text = "sample reply"
                        session.currentRunOutputTokens = 12
                        label = "EmitOutput"
                    } else if choice <= 3 {
                        label = "BackendFinishes"
                        if let failure = session.emptyTurnFailure() {
                            fail(with: failure)
                        } else {
                            turnState = "completed"; active = 0; lastFailure = "none"
                        }
                    } else {
                        let intent = rng.element(["usage_limit", "individual_quota", "outage", "unrecognised", "explicit_non_failover"])
                        label = "BackendErrors(\(intent))"
                        fail(with: rng.element(Self.errorSamples[intent] ?? [""]))
                    }
                default:
                    turnState = "idle"; active = 0; attempted = []; lastFailure = "none"; fallbackCount = 0
                    session.currentRunID = nil
                    label = "ResetToIdle"
                }
                steps.append(["action": label, "state": state()])
            }
            traces.append([
                "spec": "BackendFailoverLifecycle", "seed": seed, "constants": ["NumBackends": kinds.count],
                "init": initial, "steps": steps,
            ])
        }
        try write("failover_traces.json", ["traces": traces])
    }

    // MARK: - Prompt delivery, host side (trace)

    /// Real `ChatSession` input requests: raising, answering, a fixed lifetime running out, an
    /// open-ended prompt staying open, and the turn stopping. The client columns keep the spec's
    /// initial values except `sseStatusDelivered`, which every host change resets (the clients'
    /// reaction is model-checked and tested in their own suites).
    @MainActor
    func testRecordPromptDeliveryTraces() async throws {
        let maxEvents = 6
        var traces: [[String: Any]] = []
        for seed in 1...6 {
            var rng = SeededGenerator(state: UInt64(seed) &* 15_485_863)
            let session = ChatSession()
            defer { WorkspaceSandboxRuntimeRegistry.shared.removeTab(id: session.id) }
            session.isStreaming = true
            var promptState = "none", lastKind = "none", events = 0, statusDelivered = true
            var current: BackendInputRequest?
            var decision: InputRequestAnswer.Decision?

            func observe() {
                if let request = current, session.pendingInputs.contains(where: { $0.id == request.snapshot.id }) {
                    promptState = request.expires ? "pending_timed" : "pending_open_ended"
                } else if current != nil {
                    switch decision {
                    case .submit?, .approve?, .deny?: promptState = "answered"
                    case .unanswered?: promptState = "expired_unanswered"
                    case .cancel?: promptState = "cancelled"
                    case nil: break
                    }
                }
            }
            func state() -> [String: Any] {
                observe()
                return [
                    "turnStreaming": session.isStreaming, "hostPromptState": promptState, "lastPromptKind": lastKind,
                    "hostPendingCount": session.pendingInputs.count, "eventCount": events,
                    "sseConnected": true, "sseStatusDelivered": statusDelivered, "clientTabOpen": true,
                    "clientSidebarCount": 0, "clientShownCount": 0, "clientRefreshPending": false,
                ]
            }
            let initial = state()
            var steps: [[String: Any]] = []
            for _ in 0..<14 {
                observe()
                var label = ""
                let pending = session.pendingInputs.count == 1
                if session.isStreaming, !pending, events < maxEvents, rng.pick(4) != 0 {
                    let timed = rng.pick(2) == 0
                    decision = nil
                    let request = BackendInputRequest(
                        kind: .question, source: "verification", title: "Sample question", detail: "",
                        allowsFreeform: true, lifetime: timed ? 0.15 : nil
                    ) { answer in decision = answer.decision }
                    current = request
                    session.receiveInput(request)
                    lastKind = timed ? "timed" : "open_ended"
                    events += 1
                    label = "HostRaisesPrompt(\(lastKind))"
                } else if pending, let request = current {
                    switch rng.pick(3) {
                    case 0:
                        if request.expires {
                            let deadline = Date().addingTimeInterval(5)
                            while !session.pendingInputs.isEmpty, Date() < deadline {
                                try await Task.sleep(for: .milliseconds(20))
                            }
                            label = "TimerElapsed"
                        } else {
                            // An open-ended prompt has no timer: after a wait it is still pending.
                            try await Task.sleep(for: .milliseconds(250))
                            label = "Wait"
                        }
                    case 1:
                        try session.respondToInput(id: request.snapshot.id, answer: .init(decision: .submit, text: "sample answer"))
                        label = "UserResponds"
                    default:
                        session.streamGeneration += 1
                        session.isStreaming = false
                        label = "TurnStops"
                    }
                } else if session.isStreaming {
                    session.streamGeneration += 1
                    session.isStreaming = false
                    label = "TurnStops"
                } else if events < maxEvents {
                    session.isStreaming = true
                    current = nil; decision = nil; promptState = "none"; lastKind = "none"
                    events += 1
                    label = "TurnRestarts"
                } else {
                    break
                }
                await Task.yield()
                if label != "Wait" { statusDelivered = false }
                steps.append(["action": label, "state": state()])
            }
            session.streamGeneration += 1
            session.isStreaming = false
            traces.append([
                "spec": "InputPromptDelivery", "seed": seed, "constants": ["MaxEvents": maxEvents],
                "init": initial, "steps": steps,
            ])
        }
        try write("prompt_traces.json", ["traces": traces])
    }

    // MARK: - MCP relay caller identity (decisions and trace)

    private static let relayBackends: [(spec: String, kind: BackendKind)] = [
        ("ClaudeCode", .claudeCode), ("Codex", .codex), ("Copilot", .copilot),
    ]

    private struct RelayWorld {
        let registry = WorkspaceSandboxRuntimeRegistry()
        let tabs: [String: UUID] = ["home": UUID(), "project": UUID()]
        let stranger = UUID()

        func specBackend(_ raw: String?) -> String {
            guard let raw else { return "none" }
            return VerificationTraceXCTests.relayBackends.first { $0.kind.rawValue == raw }?.spec ?? raw
        }

        /// One hello through the real `MCPRelay.authenticatePeer`, in the spec's vocabulary.
        func authenticate(kind: String, verifiedTab: String, stamp: String, claimedTab: String, claimedBackend: String)
            -> (outcome: String, tab: String, backend: String) {
            let hostPID: pid_t = 9_999
            func raw(_ name: String) -> String? {
                switch name {
                case "none": return nil
                case "CantripViews": return "Cantrip views"
                case "SpoofBackend": return "made-up"
                case "InvalidStamp": return "not-a-backend"
                default: return VerificationTraceXCTests.relayBackends.first { $0.spec == name }?.kind.rawValue
                }
            }
            let claimed: String?
            switch claimedTab {
            case "none": claimed = nil
            case "spoof_other": claimed = stranger.uuidString
            default: claimed = tabs[claimedTab]?.uuidString
            }
            let hello = MCPRelay.Hello(server: "sample", tab: claimed, backend: raw(claimedBackend))
            let result = MCPRelay.authenticatePeer(
                hello, peerPID: kind == "host" ? hostPID : 4_242, hostPID: hostPID,
                resolveCaller: { _ in
                    switch kind {
                    case "tab": return .tab(self.tabs[verifiedTab] ?? self.stranger)
                    case "terminal": return .terminal
                    default: return .unverified
                    }
                },
                resolveBackend: { _ in raw(stamp) },
                tabState: { self.registry.state(for: $0) },
                resolutionForTab: { id, dir in self.registry.resolution(for: id, workdir: dir) }
            )
            switch result {
            case .failure: return ("reject", "none", "none")
            case .success(let peer):
                if kind == "host" { return ("accept", "host", "host") }
                let tab = tabs.first { $0.value.uuidString == peer.hello.tab }?.key ?? "none"
                return ("accept", tab, specBackend(peer.hello.backend))
            }
        }
    }

    func testRecordRelayIdentityDecisions() throws {
        let backends = Self.relayBackends
        let stamps = backends.map(\.spec) + ["none", "InvalidStamp"]
        let claimedTabs = ["home", "project", "none", "spoof_other"]
        let claimedBackends = backends.map(\.spec) + ["none", "CantripViews", "SpoofBackend"]
        var rows: [[String: Any]] = []
        var unsynced: [[String: Any]] = []
        for configured in backends {
            for mask in 0..<(1 << backends.count) {
                let launched = backends.enumerated().filter { mask & (1 << $0.offset) != 0 }.map(\.element)
                let world = RelayWorld()
                world.registry.syncTab(id: world.tabs["home"]!, override: nil, workdir: "/tmp/sample-home", backend: .copilot)
                world.registry.syncTab(id: world.tabs["project"]!, override: nil, workdir: "/tmp/sample-project", backend: configured.kind)
                launched.forEach { world.registry.recordBackendLaunch(tabID: world.tabs["project"]!, backend: $0.kind) }
                for kind in ["host", "tab", "terminal", "unverified"] {
                    for stamp in kind == "tab" ? stamps : ["none"] {
                        for claimedTab in claimedTabs {
                            for claimedBackend in claimedBackends {
                                let verified = kind == "tab" ? "project" : "none"
                                let got = world.authenticate(kind: kind, verifiedTab: verified, stamp: stamp,
                                                             claimedTab: claimedTab, claimedBackend: claimedBackend)
                                rows.append([
                                    "configured": configured.spec, "launched": launched.map(\.spec),
                                    "kind": kind, "verifiedTab": verified, "stamp": stamp,
                                    "claimedTab": claimedTab, "claimedBackend": claimedBackend,
                                    "outcome": got.outcome, "acceptedTab": got.tab, "acceptedBackend": got.backend,
                                ])
                            }
                        }
                    }
                }
            }
        }
        // A tab the registry has never been told about: what the relay does with a backend claim.
        let world = RelayWorld()
        for stamp in stamps {
            for claimedBackend in claimedBackends {
                let got = world.authenticate(kind: "tab", verifiedTab: "project", stamp: stamp,
                                             claimedTab: "none", claimedBackend: claimedBackend)
                unsynced.append(["stamp": stamp, "claimedBackend": claimedBackend,
                                 "outcome": got.outcome, "acceptedBackend": got.backend])
            }
        }
        try write("relay_decisions.json", ["rows": rows, "unsynced": unsynced])
    }

    func testRecordRelayIdentityTraces() throws {
        let backends = Self.relayBackends
        var traces: [[String: Any]] = []
        for seed in 1...12 {
            var rng = SeededGenerator(state: UInt64(seed) &* 32_452_843)
            let world = RelayWorld()
            var configured = ["home": backends[0], "project": backends[0]]
            var launched: [String: Set<String>] = ["home": [], "project": []]
            for (tab, id) in world.tabs {
                world.registry.syncTab(id: id, override: nil, workdir: "/tmp/sample-\(tab)", backend: configured[tab]!.kind)
            }
            var last: [String: Any] = [
                "lastCallerKind": "none", "lastVerifiedTab": "none", "lastStamp": "none", "lastClaimedTab": "none",
                "lastClaimedBack": "none", "lastOutcome": "none", "acceptedTab": "none", "acceptedBackend": "none",
            ]
            let cleared = last
            func state() -> [String: Any] {
                var out = last
                out["configured"] = configured.mapValues(\.spec)
                out["launched"] = launched.mapValues { ["set": $0.sorted()] }
                // What the registry itself holds must be what the walk believes it launched.
                for (tab, id) in world.tabs {
                    let real = Set(world.registry.state(for: id).launchedBackends.map { world.specBackend($0.rawValue) })
                    XCTAssertEqual(real, launched[tab])
                }
                return out
            }
            let initial = state()
            var steps: [[String: Any]] = []
            for _ in 0..<30 {
                let tab = rng.element(["home", "project"])
                let id = world.tabs[tab]!
                let backend = rng.element(backends)
                var label: String
                switch rng.pick(6) {
                case 0:
                    guard !launched[tab]!.contains(backend.spec) else { continue }
                    world.registry.recordBackendLaunch(tabID: id, backend: backend.kind)
                    launched[tab]!.insert(backend.spec)
                    last = cleared
                    label = "HostLaunchesBackend(\(tab),\(backend.spec))"
                case 1:
                    guard configured[tab]!.spec != backend.spec else { continue }
                    world.registry.syncTab(id: id, override: nil, workdir: "/tmp/sample-\(tab)", backend: backend.kind)
                    configured[tab] = backend
                    last = cleared
                    label = "HostChangesConfigured(\(tab),\(backend.spec))"
                case 2:
                    guard !launched[tab]!.isEmpty else { continue }
                    // The spec's closed tab keeps its configuration: a tab closed and opened again.
                    world.registry.removeTab(id: id)
                    world.registry.syncTab(id: id, override: nil, workdir: "/tmp/sample-\(tab)", backend: configured[tab]!.kind)
                    launched[tab] = []
                    last = cleared
                    label = "HostClosesTab(\(tab))"
                default:
                    let kind = rng.element(["tab", "tab", "tab", "tab", "host", "terminal", "unverified"])
                    let stamp = kind == "tab" ? rng.element(backends.map(\.spec) + ["none", "none", "InvalidStamp"]) : "none"
                    let claimedTab = rng.element(["home", "project", "none", "none", "spoof_other"])
                    let claimedBackend = rng.element(backends.map(\.spec) + ["none", "none", "CantripViews", "SpoofBackend"])
                    let verified = kind == "tab" ? tab : "none"
                    let got = world.authenticate(kind: kind, verifiedTab: verified, stamp: stamp,
                                                 claimedTab: claimedTab, claimedBackend: claimedBackend)
                    last = [
                        "lastCallerKind": kind, "lastVerifiedTab": verified, "lastStamp": stamp,
                        "lastClaimedTab": claimedTab, "lastClaimedBack": claimedBackend,
                        "lastOutcome": got.outcome, "acceptedTab": got.tab, "acceptedBackend": got.backend,
                    ]
                    label = "AuthenticatePeer"
                }
                steps.append(["action": label, "state": state()])
            }
            traces.append([
                "spec": "MCPRelayIdentity", "seed": seed, "ghost": ["lastLegitimate"],
                "constants": ["Tabs": ["home", "project"], "Backends": backends.map(\.spec)],
                "init": initial, "steps": steps,
            ])
        }
        try write("relay_traces.json", ["traces": traces])
    }
}
