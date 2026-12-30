import Foundation
import Combine

@MainActor
extension ChatSession {
    // MARK: - Council mode (multi-model orchestration)

    /// Fan the prompt out to every council seat in parallel — each seat
    /// is its own backend instance with its own model and scratch session,
    /// so the same backend can hold multiple seats (e.g. two Copilot
    /// models). When every answer is in, the session's own backend chairs
    /// a synthesis round and delivers the joint verdict.

    func councilBackend(index: Int, member: CouncilMember) -> Backend {
        let key = "\(index)|\(member.id)"
        if let existing = councilInstances[key] { return existing }
        let fresh: Backend
        switch member.kind ?? .claudeCode {
        case .claudeCode:
            let b = ClaudeCodeBackend(persistKey: TabDefaults.councilClaude(id, seat: index, model: member.model))
            b.modelOverride = member.model.isEmpty ? nil : member.model
            b.readOnly = true   // advisors deliberate; only the worker executes
            fresh = b
        case .copilot:
            let b = CopilotBackend()
            b.modelOverride = member.model.isEmpty ? nil : member.model
            b.readOnly = true
            fresh = b
        case .copilotRemote:
            let b = CopilotACPBackend()
            // No per-session model override in ACP; readOnly makes the
            // seat decline every tool-permission request instead.
            b.readOnly = true
            fresh = b
        case .codex:
            fresh = CodexBackend(persistKey: TabDefaults.councilCodex(id, seat: index, model: member.model),
                                 readOnly: true, modelOverride: member.model.isEmpty ? nil : member.model)
        case .antigravity:
            fresh = AntigravityBackend(
                persistKey: TabDefaults.councilAntigravity(id, seat: index, model: member.model),
                readOnly: true,
                modelOverride: member.model.isEmpty ? nil : member.model
            )
        case .acp:
            fresh = ACPBackend(
                persistKey: TabDefaults.councilACP(id, seat: index, model: member.model),
                readOnly: true,
                modelOverride: member.model.isEmpty ? nil : member.model
            )
        case .localModel:
            let b = OpenAICompatibleBackend()
            b.modelOverride = member.model.isEmpty ? nil : member.model
            b.readOnly = true
            fresh = b
        }
        councilInstances[key] = fresh
        WorkspaceSandboxRuntimeRegistry.shared.recordBackendLaunch(tabID: id, backend: member.kind ?? .claudeCode, running: false)
        return fresh
    }

    func cancelCouncilBackends() {
        for backend in councilInstances.values { backend.cancel() }
    }

    func sendCouncil(
        _ text: String,
        includesAmbientContext: Bool = true,
        consumesStagedContext: Bool = true,
        queuedItem: QueuedPrompt? = nil,
        replyTo: MessageReplyReference? = nil
    ) {
        let effectiveReply = replyTo ?? queuedItem?.replyTo
        if isLocalPrivate {
            send(text, includesAmbientContext: false, consumesStagedContext: false, queuedItem: queuedItem,
                 replyTo: effectiveReply)
            return
        }
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isStreaming else { return }
        // Shell/skill/instant prompts don't need a council.
        if prompt.hasPrefix("!") || prompt.hasPrefix("/")
            || (selectionContext == nil && InstantAnswers.answer(for: prompt) != nil) {
            send(
                prompt,
                includesAmbientContext: includesAmbientContext,
                consumesStagedContext: consumesStagedContext,
                queuedItem: queuedItem,
                replyTo: effectiveReply
            )
            return
        }
        // Councils are for planning and review — implementation is one
        // worker's job, and N models implementing in parallel is waste.
        if settings.councilScope == "planReview", Self.looksLikeExecution(prompt) {
            Log.write("council: execution prompt — routed to the worker (\(effectiveBackendKind.rawValue))")
            send(
                prompt,
                includesAmbientContext: includesAmbientContext,
                consumesStagedContext: consumesStagedContext,
                queuedItem: queuedItem,
                replyTo: effectiveReply
            )
            return
        }
        let members = settings.councilMembers.filter { $0.kind != nil }
        guard members.count >= 2 else {
            send(
                prompt,
                includesAmbientContext: includesAmbientContext,
                consumesStagedContext: consumesStagedContext,
                queuedItem: queuedItem,
                replyTo: effectiveReply
            )
            return
        }

        // Seats removed/reordered since the last round: kill their live
        // backend processes so nothing leaks.
        let activeKeys = Set(members.enumerated().map { "\($0.offset)|\($0.element.id)" })
        for (key, backend) in councilInstances where !activeKeys.contains(key) {
            backend.cancel()
            councilInstances.removeValue(forKey: key)
        }

        Log.write("council: \(members.map(\.label).joined(separator: " + ")) → \"\(prompt.prefix(60))\"")
        canResume = false
        currentRunPrompt = nil   // council rounds aren't single-backend resumable
        beginRun(
            prompt: prompt,
            mode: .council,
            backends: members.map(\.label) + ["Chair: \(effectiveBackendKind.rawValue)"],
            backend: nil,
            includesAmbientContext: includesAmbientContext,
            queueItemID: queuedItem?.id, queuedAt: queuedItem?.queuedAt
        )
        let isFirstOfConversation = messages.isEmpty
        let previousTurns = completedConversationTurns()
        if automaticTitle == "New chat" { automaticTitle = AutomatedNotice.tabTitle(for: prompt) }
        var userMessage = ChatMessage(role: .user, text: prompt)
        userMessage.replyTo = effectiveReply
        userMessage.typedByUser = queuedItem.map(\.typedByUser) ?? claimUserText(prompt)
        userMessage.automatedNotice = AutomatedNotice.metadata(from: prompt, waitNotice: queuedItem?.waitNotice)
        appendRunMessage(userMessage)
        isStreaming = true
        councilRunning = true
        councilAnswers = []
        councilFinished = []
        councilSynthesizing = false
        statusText = "Council of \(members.count) deliberating…"

        let councilPrompt = effectiveReply.map { replyContextNote(for: $0) + "\n\n" + prompt } ?? prompt
        let composed = composeContext(onto: councilPrompt, query: prompt,
                                      isFirstOfConversation: isFirstOfConversation,
                                      backendKind: nil,
                                      includesAmbientContext: includesAmbientContext,
                                      consumesStagedContext: consumesStagedContext)
        let councilInstructions = """


        (You are one of \(members.count) AI advisors — \(members.map(\.label).joined(separator: ", ")) — \
        each answering this same request independently and in parallel. This is a \
        READ-ONLY deliberation: analyze, plan, or review. If you have read-only \
        tools, you may inspect files and state; if tools are unavailable, reason \
        from the provided context without complaining about it. Do NOT modify \
        anything or run commands with side effects; a single worker implements \
        later, after the chair's verdict. Give your OWN best, complete answer; \
        be substantive and take positions rather than hedging.)
        """

        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration

        prepareMemory(onto: composed, query: prompt, previous: previousTurns.last, backendKind: nil,
                      generation: generation) { [weak self] prepared in
            guard let self else { return }
            self.statusText = "Council of \(members.count) deliberating…"
            self.turnProfiler?.dispatch()
            for (index, member) in members.enumerated() {
                guard self.checkScopedDispatch() else { return }
                let message = ChatMessage(role: .assistant, text: "", author: member.label)
                let messageID = message.id
                self.appendRunMessage(message)
                self.councilAnswers.append((kind: member.kind ?? .claudeCode, messageID: messageID))
                if let kind = member.kind { UsageTracker.shared.recordQuery(backend: kind) }
                let request = BackendRequest(prompt: prepared + councilInstructions, userMessage: prompt,
                                             previousTurns: previousTurns)
                self.councilBackend(index: index, member: member)
                    .send(request, workdir: self.workdir) { [weak self] event in
                        DispatchQueue.main.async {
                            guard let self, self.streamGeneration == generation else { return }
                            self.handleCouncilEvent(event, messageID: messageID,
                                                    prompt: prompt, generation: generation)
                        }
                    }
            }
        }
    }

    func handleCouncilEvent(_ event: BackendEvent, messageID: UUID,
                                    prompt: String, generation: Int) {
        armWatchdog()
        switch event {
        case .inputRequired(let request):
            request.cancel()
        case .textDelta(let delta):
            if !delta.isEmpty { turnProfiler?.token() }
            appendCouncil(text: delta, to: messageID)
            recordOutput(delta, messageID: messageID)
        case .thinkingDelta(let delta):
            if !delta.isEmpty { turnProfiler?.token() }
            appendCouncil(thinking: delta, to: messageID)
        case .status:
            break // council status is the X/N counter, not per-member
        case .activity(let activity):
            turnProfiler?.activity(activity)
            if let idx = messages.firstIndex(where: { $0.id == messageID }) {
                if let aIdx = messages[idx].activities.firstIndex(where: { $0.id == activity.id }) {
                    messages[idx].activities[aIdx] = activity
                } else {
                    messages[idx].activities.append(activity)
                }
                attachApp(from: activity, toMessageAt: idx)
                shell.mirror(activity)
                recordActivity(activity, messageID: messageID)
            }
        case .usage(let usage):
            recordUsage(usage)
        case .context, .backgroundWake, .commandFinished, .usageLimit, .heartbeat, .inputRead, .turnContinues, .turnEnd:
            break // several models share the prompt
        case .processExit(let exit):
            recordBackendExit(exit)
        case .approval(let approval):
            recordApproval(approval)
        case .done:
            councilMemberFinished(messageID: messageID, prompt: prompt)
        case .failure(let message):
            appendCouncil(text: "\n\n_(this advisor failed: \(message.prefix(300)))_",
                          to: messageID)
            councilMemberFinished(messageID: messageID, prompt: prompt)
        }
    }

    func appendCouncil(text: String? = nil, thinking: String? = nil, to id: UUID) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        if let text { messages[idx].text += text }
        if let thinking { messages[idx].appendThinking(thinking) }
    }

    func councilMemberFinished(messageID: UUID, prompt: String) {
        // Set-based dedup: a backend can emit several terminal events for
        // one run (e.g. a stream error followed by process exit).
        guard councilFinished.insert(messageID).inserted else { return }
        let total = councilAnswers.count
        statusText = "Council: \(councilFinished.count)/\(total) answered…"
        guard councilFinished.count >= total, !councilSynthesizing else { return }
        councilSynthesizing = true
        startSynthesis(prompt: prompt)
    }

    func startSynthesis(prompt: String) {
        guard checkScopedDispatch() else { return }
        // New generation: orphans any straggler events from the member
        // round (late duplicate terminals, lingering processes).
        streamGeneration += 1
        let generation = streamGeneration
        let answers: [(label: String, text: String)] = councilAnswers.compactMap { entry in
            guard let message = messages.first(where: { $0.id == entry.messageID }) else { return nil }
            return (message.author ?? entry.kind.rawValue, message.text)
        }
        let chairLabel = settings.backendLabel(effectiveBackendKind)
        statusText = "Chair (\(chairLabel)) synthesizing…"
        var message = ChatMessage(role: .assistant, text: "")
        message.author = "Verdict · \(chairLabel)"
        let messageID = message.id
        appendRunMessage(message)

        var synthesisPrompt = """
        (COUNCIL SYNTHESIS — you are the chair. The user asked:
        "\(prompt.prefix(2000))"

        \(answers.count) AI advisors answered independently. Produce the council's \
        joint, conclusive answer, matched to the kind of task: for a decision, plan, \
        or review — state points where the advisors agree as settled; where they \
        disagree, adjudicate explicitly and justify the call; end with one clear \
        recommendation. For research or investigation — merge the findings into one \
        comprehensive picture: combine complementary discoveries, flag facts the \
        advisors contradict each other on (say which said what), and preserve unique \
        findings noting which advisor surfaced them. Either way, do NOT summarize \
        each answer in turn — deliver one unified result. If one of the answers is \
        your own, give it no special weight. Do NOT start implementing anything — \
        deliver the verdict; implementation happens separately when the user says \
        to proceed.
        """
        for answer in answers {
            synthesisPrompt += "\n\n=== ANSWER from \(answer.label) ===\n\(answer.text.prefix(8000))"
        }
        synthesisPrompt += "\n)"

        UsageTracker.shared.recordQuery(backend: effectiveBackendKind)
        let request = BackendRequest(prompt: synthesisPrompt, userMessage: prompt,
                                     previousTurns: [])
        activeBackend.send(request, workdir: workdir) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else { return }
                self.armWatchdog()
                switch event {
                case .inputRequired(let request):
                    self.receiveInput(request)
                case .textDelta(let delta):
                    if !delta.isEmpty { self.turnProfiler?.token() }
                    self.appendCouncil(text: delta, to: messageID)
                    self.recordOutput(delta, messageID: messageID)
                case .thinkingDelta(let delta):
                    if !delta.isEmpty { self.turnProfiler?.token() }
                    self.appendCouncil(thinking: delta, to: messageID)
                case .status:
                    break
                case .activity(let activity):
                    self.turnProfiler?.activity(activity)
                    if let idx = self.messages.firstIndex(where: { $0.id == messageID }) {
                        if let aIdx = self.messages[idx].activities.firstIndex(
                            where: { $0.id == activity.id }) {
                            self.messages[idx].activities[aIdx] = activity
                        } else {
                            self.messages[idx].activities.append(activity)
                        }
                        self.attachApp(from: activity, toMessageAt: idx)
                        self.shell.mirror(activity)
                        self.recordActivity(activity, messageID: messageID)
                    }
                case .usage(let usage):
                    self.recordUsage(usage)
                case .context, .backgroundWake, .commandFinished, .usageLimit, .heartbeat, .inputRead, .turnContinues:
                    break
                case .turnEnd(let end):
                    self.turnEnd.note(end)
                case .processExit(let exit):
                    self.recordBackendExit(exit)
                case .approval(let approval):
                    self.recordApproval(approval)
                case .done:
                    self.turnProfiler?.backendDone()
                    self.streamGeneration += 1 // orphan chair double-terminals
                    self.noteTurnEnd(self.turnEnd.finish())
                    self.councilRunning = false
                    self.finalizeRunningActivities(as: .succeeded)
                    let summary = self.messages.first(where: { $0.id == messageID })?.text ?? ""
                    self.completeRun(status: "succeeded", summary: summary)
                    self.finishStream()
                case .failure(let message):
                    self.streamGeneration += 1
                    self.councilRunning = false
                    var failure = ChatMessage(role: .error, text: "Synthesis failed: \(message)")
                    failure.turnEnd = self.turnEnd.fail(message)
                    self.appendRunMessage(failure)
                    self.completeRun(status: "failed", summary: message)
                    self.finishStream()
                }
            }
        }
    }

    /// Councils deliberate; workers execute. Route obvious execution
    /// prompts straight to the worker so N advisors don't burn tokens
    /// re-planning something already decided. Review/planning wording
    /// wins over execution wording when both appear.
    static func looksLikeExecution(_ prompt: String) -> Bool {
        let p = prompt.lowercased()
        // Whole-word matching — "commit" must not match "committee",
        // "push" not "pushback", "go" not "good idea?".
        func hasWord(_ needle: String) -> Bool {
            p.range(of: "\\b" + NSRegularExpression.escapedPattern(for: needle) + "\\b",
                    options: .regularExpression) != nil
        }
        // A prompt that OPENS with an execution verb is a go-signal even
        // when it mentions "the plan" ("implement the plan").
        let strongStarts = ["implement", "go ahead", "proceed", "apply ",
                            "build ", "execute", "ship "]
        if strongStarts.contains(where: p.hasPrefix) { return true }
        let deliberation = ["review", "plan", "planning", "compare", "should",
                            "what do you think", "opinion", "evaluate", "assess",
                            "critique", "pros and cons", "which approach",
                            "design", "how would", "what's the best", "discuss",
                            "audit", "look over", "thoughts", "risk", "tradeoff",
                            // Research is deliberation: parallel seats
                            // surface different findings to compare.
                            "research", "investigate", "explore", "look into",
                            "dig into", "find out", "learn about", "read up",
                            "summarize", "explain", "understand"]
        if deliberation.contains(where: hasWord) { return false }
        // Questions are deliberation by nature.
        if p.hasSuffix("?") { return false }
        let execution = ["implement", "go ahead", "proceed", "do it", "apply",
                         "make the change", "make those changes", "build it",
                         "fix it", "ship it", "execute", "write the code",
                         "commit", "push", "run it", "rebuild", "refactor",
                         "add the", "create the", "update the", "delete the"]
        if execution.contains(where: hasWord) { return true }
        // Short whole-phrase affirmatives right after a verdict are
        // go-signals ("yes", "ok do that", "sounds good").
        if p.count < 25 {
            let trimmed = p.trimmingCharacters(in: CharacterSet(charactersIn: " .!,"))
            let affirmatives = ["yes", "ok", "okay", "sure", "sounds good",
                                "lgtm", "approved", "go", "go for it", "do that"]
            if affirmatives.contains(trimmed) { return true }
            if affirmatives.contains(where: { trimmed.hasPrefix($0 + " ") || trimmed.hasPrefix($0 + ",") }) {
                return true
            }
        }
        return false
    }

    /// What a `tab ask` question's temporary child is given: the finished turns and, while this
    /// tab works, the turn it's on (its request, steps so far and words so far).
    struct QuestionContext {
        struct Current {
            var request: String
            var steps: [ToolActivity]
            var reply: String
            var startedAt: Date?
        }
        var turns: [ConversationTurn]
        var current: Current?
        var queued: [String]
    }

    func questionContext() -> QuestionContext {
        var end = messages.count
        var current: QuestionContext.Current?
        if isStreaming, var start = messages.lastIndex(where: { $0.role == .user }) {
            // Queued messages combined into one run are one request.
            while start > 0, messages[start - 1].role == .user, let run = messages[start].runID,
                  messages[start - 1].runID == run {
                start -= 1
            }
            let running = messages[start...]
            let replies = running.filter { $0.role == .assistant }
            current = .init(
                request: running.filter { $0.role == .user }.map(\.text).joined(separator: "\n\n"),
                steps: replies.flatMap(\.activities),
                reply: replies.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n"),
                startedAt: currentRunStartedAt
            )
            end = start
        }
        return QuestionContext(turns: completedConversationTurns(upTo: end), current: current,
                               queued: queued.map(\.text))
    }

    func completedConversationTurns(upTo end: Int? = nil, includeLocalOnly: Bool = false) -> [ConversationTurn] {
        var turns: [(threadID: UUID?, turn: ConversationTurn)] = []
        var promptByThread: [UUID: String] = [:]
        var pendingUser: String?
        var pendingThreadID: UUID?
        var previous: ChatMessage?
        for message in messages.prefix(end ?? messages.count) {
            // Result cards hold tab output for the user, not Home's own words.
            if message.role == .handoff { continue }
            defer { previous = message }
            switch message.role {
            case .user:
                let cleanText = ConversationContextBuilder.stripInjectedEnvelopes(message.text)
                // Queued messages combined into one run are one turn.
                if let pending = pendingUser, let runID = message.runID,
                   previous?.role == .user, previous?.runID == runID {
                    pendingUser = pending + "\n\n" + cleanText
                } else {
                    pendingUser = cleanText
                    pendingThreadID = message.threadID ?? message.id
                }
                if let tid = pendingThreadID, let text = pendingUser {
                    promptByThread[tid] = text
                }
            case .assistant:
                guard !message.text.isEmpty else { continue }
                let isConsolidated = message.consolidatedFromMessageID != nil
                    || SpecialistAgentReportBack.isConsolidatedAuthor(message.author)
                if isConsolidated, pendingUser == nil {
                    // Never replay a localOnly consolidated reply into cloud conversation history.
                    if message.consolidatedLocalOnly == true && !includeLocalOnly { continue }
                    // Preserve agent summary/consolidated recommendations in conversation history so
                    // follow-up turns remember them on stateless backends too.
                    let label = message.author ?? SpecialistAgentReportBack.consolidatedAuthorPrefix
                    if let last = turns.last,
                       message.threadID == nil || last.threadID == nil || last.threadID == message.threadID {
                        turns.removeLast()
                        turns.append((
                            threadID: last.threadID ?? message.threadID,
                            turn: ConversationTurn(
                                user: last.turn.user,
                                assistant: last.turn.assistant + "\n\n[\(label)]:\n" + message.text,
                                toolCalls: last.turn.toolCalls
                            )
                        ))
                    } else if let tid = message.threadID, let origin = promptByThread[tid] {
                        let excerpt = ThreadTags.excerpt(of: origin)
                        turns.append((
                            threadID: tid,
                            turn: ConversationTurn(
                                user: "(\(label) for earlier prompt: \"\(excerpt)\")",
                                assistant: message.text,
                                toolCalls: message.toolCalls
                            )
                        ))
                    } else {
                        turns.append((
                            threadID: message.threadID,
                            turn: ConversationTurn(
                                user: "(Specialist Agent report delivered)",
                                assistant: message.text,
                                toolCalls: message.toolCalls
                            )
                        ))
                    }
                    continue
                }
                guard let user = pendingUser else { continue }
                // Council rounds put several assistant messages after one
                // user turn: individual seat answers (author set) stay out
                // of history — the chair's Verdict IS the turn's answer.
                if let author = message.author,
                   !author.hasPrefix("Verdict"),
                   !SpecialistAgentReportBack.isConsolidatedAuthor(author) { continue }
                turns.append((
                    threadID: pendingThreadID ?? message.threadID,
                    turn: ConversationTurn(user: user, assistant: message.text, toolCalls: message.toolCalls)
                ))
                pendingUser = nil
                pendingThreadID = nil
            case .error:
                pendingUser = nil
                pendingThreadID = nil
            case .freshStart:
                // Start Fresh: nothing above the divider reaches the model.
                turns.removeAll()
                promptByThread.removeAll()
                pendingUser = nil
                pendingThreadID = nil
            case .handoff:
                continue
            }
        }
        return turns.map(\.turn)
    }

    /// The user's words for the turn whose last user message is at `index`: queued messages
    /// combined into one run are consecutive user messages sharing its run ID.
    func turnUserText(endingAt index: Int) -> String {
        var texts = [messages[index].text]
        guard let runID = messages[index].runID else { return texts[0] }
        var probe = index - 1
        while probe >= 0 {
            let message = messages[probe]
            probe -= 1
            if message.role == .handoff { continue }
            guard message.role == .user, message.runID == runID else { break }
            texts.insert(message.text, at: 0)
        }
        return texts.joined(separator: "\n\n")
    }


    /// `!command` — run directly via the login shell, streaming output
    /// into the transcript as a code block.
    func runShellCommand(_ command: String) {
        guard !command.isEmpty, !isStreaming else { return }
        Log.write("shell: \(command.prefix(100))")
        canResume = false
        currentRunPrompt = nil // shell runs aren't LLM-resumable
        beginRun(
            prompt: "! " + command,
            mode: .shell,
            backends: ["Shell"],
            backend: nil,
            includesAmbientContext: false
        )
        if automaticTitle == "New chat" { automaticTitle = "! " + String(command.prefix(30)) }
        appendRunMessage(ChatMessage(role: .user, text: "! " + command))
        let assistantID = appendRunMessage(ChatMessage(role: .assistant, text: "```\n"))
        isStreaming = true
        statusText = "Running: \(command.prefix(40))…"
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        var shellEnvironment = ProcessInfo.processInfo.environment
        // Login files reorder PATH, so the project's profile is sourced again after them.
        if EnvironmentProfiles.apply(to: &shellEnvironment, workdir: workdir) != nil {
            p.arguments = ["-l", "-c", ". \"$\(EnvironmentProfiles.fileVariable)\"; " + command]
        } else {
            p.arguments = ["-l", "-c", command]
        }
        p.currentDirectoryURL = URL(fileURLWithPath: workdir)
        p.standardInput = FileHandle.nullDevice
        do {
            let broker = try RemoteAskpass(process: p) { [weak self] request in
                Task { @MainActor in
                    guard let self, self.streamGeneration == generation else { request.cancel(); return }
                    self.receiveInput(request)
                }
            }
            p.environment = shellEnvironment.merging(broker.environment) { _, new in new }
            shellAskpass = broker
        } catch {
            handleRunInterruption(errorText: "Could not prepare secure command input. The command was not started.")
            return
        }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else { return }
                self.armWatchdog()
                if let idx = self.messages.lastIndex(where: { $0.role == .assistant }) {
                    // Keep runaway output bounded in the transcript.
                    if self.messages[idx].text.count < 30_000 {
                        self.messages[idx].text += chunk
                        self.recordOutput(chunk, messageID: assistantID)
                    }
                }
            }
        }

        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else { return }
                if let idx = self.messages.lastIndex(where: { $0.role == .assistant }) {
                    var text = self.messages[idx].text
                    var suffix = ""
                    if text == "```\n" { suffix += "(no output)\n" }
                    suffix += "\n```"
                    if proc.terminationStatus != 0 {
                        suffix += "\nexit \(proc.terminationStatus)"
                    }
                    text += suffix
                    self.messages[idx].text = text
                    self.recordOutput(suffix, messageID: assistantID)
                }
                self.shellProcess = nil
                self.shellAskpass?.stop()
                self.shellAskpass = nil
                let summary = self.messages.last(where: { $0.role == .assistant })?.text ?? ""
                self.completeRun(
                    status: proc.terminationStatus == 0 ? "succeeded" : "failed",
                    summary: summary
                )
                self.finishStream()
            }
        }

        startJournaledProcess(p, output: pipe.fileHandleForReading, generation: generation,
                              failurePrefix: "Failed to run")
    }

    /// `/name args` — run a skill script, streaming stdout into the
    /// transcript as markdown (skills are expected to emit markdown).
    func runScriptCommand(_ command: ScriptCommand, args: String) {
        guard !isStreaming else { return }
        Log.write("skill: /\(command.name) \(args.prefix(60))")
        canResume = false
        currentRunPrompt = nil // script runs aren't LLM-resumable
        let displayPrompt = "/\(command.name)\(args.isEmpty ? "" : " \(args)")"
        beginRun(
            prompt: displayPrompt,
            mode: .script,
            backends: ["Skill: /\(command.name)"],
            backend: nil,
            includesAmbientContext: false
        )
        if automaticTitle == "New chat" { automaticTitle = "/" + command.name }
        appendRunMessage(ChatMessage(role: .user, text: displayPrompt))
        let assistantID = appendRunMessage(ChatMessage(role: .assistant, text: ""))
        isStreaming = true
        statusText = "Running /\(command.name)…"
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration

        let p = Process()
        p.executableURL = URL(fileURLWithPath: command.path)
        p.arguments = args.isEmpty ? [] : args.components(separatedBy: " ")
        p.currentDirectoryURL = URL(fileURLWithPath: workdir)
        p.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ToolPath.value(inherited: env["PATH"])
        EnvironmentProfiles.apply(to: &env, workdir: workdir)
        env["CANTRIP_WORKDIR"] = workdir
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else { return }
                self.armWatchdog()
                if let idx = self.messages.lastIndex(where: { $0.role == .assistant }),
                   self.messages[idx].text.count < 30_000 {
                    self.messages[idx].text += chunk
                    self.recordOutput(chunk, messageID: assistantID)
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else { return }
                if let idx = self.messages.lastIndex(where: { $0.role == .assistant }) {
                    var suffix = ""
                    if self.messages[idx].text.isEmpty {
                        suffix = "*(no output)*"
                    }
                    if proc.terminationStatus != 0 {
                        suffix += "\n\n`exit \(proc.terminationStatus)`"
                    }
                    self.messages[idx].text += suffix
                    self.recordOutput(suffix, messageID: assistantID)
                }
                self.shellProcess = nil
                let summary = self.messages.last(where: { $0.role == .assistant })?.text ?? ""
                self.completeRun(
                    status: proc.terminationStatus == 0 ? "succeeded" : "failed",
                    summary: summary
                )
                self.finishStream()
            }
        }
        startJournaledProcess(p, output: pipe.fileHandleForReading, generation: generation,
                              failurePrefix: "Failed to run /\(command.name)")
    }

    func startJournaledProcess(_ process: Process, output: FileHandle,
                                       generation: Int, failurePrefix: String) {
        Task { [weak self] in
            guard let self else { output.readabilityHandler = nil; return }
            do { try await self.flushJournal() }
            catch {
                output.readabilityHandler = nil
                guard self.streamGeneration == generation else { return }
                self.reportJournalFailure(error)
                self.finishStream(dequeue: false, notify: false, waitForJournal: false)
                return
            }
            guard self.streamGeneration == generation, self.isStreaming else {
                output.readabilityHandler = nil
                return
            }
            do {
                try process.run()
                self.shellProcess = process
            } catch {
                output.readabilityHandler = nil
                let errorText = "\(failurePrefix): \(error.localizedDescription)"
                self.appendRunMessage(ChatMessage(role: .error, text: errorText))
                self.completeRun(status: "failed", summary: errorText)
                self.finishStream(dequeue: false)
            }
        }
    }

    static let watchdogCode = "cantrip/watchdog"

    /// Re-armed on every backend event; fires only if the stream goes
    /// completely silent, so long tool runs are fine.
    func armWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: inactivityLimit,
                                        repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isStreaming else { return }
                // The backend reports a background wait (watch-*, side-* or other detached work it
                // still tracks): the run is idle on purpose, not stuck.
                if self.hasActiveBackgroundWatcher || self.isWaitingOnBackgroundWatchers {
                    Log.write("watchdog: background work still active — keeping the run available")
                    self.armWatchdog()
                    return
                }
                // The agent is waiting on the user's answer: silence is expected, however long.
                if !self.pendingInputs.isEmpty {
                    Log.write("watchdog: waiting on the user's answer — keeping the run available")
                    self.armWatchdog()
                    return
                }
                Log.write("watchdog: no backend activity for \(Int(self.inactivityLimit))s — force-cancelling")
                if let shell = self.shellProcess { // hung !/command runs too
                    shell.terminate()
                    self.shellProcess = nil
                    // Close the transcript's still-open ``` block, if any
                    // (an odd number of fences means one is unclosed).
                    if let idx = self.messages.lastIndex(where: { $0.role == .assistant }),
                       self.messages[idx].text.components(separatedBy: "```").count.isMultiple(of: 2) {
                        self.messages[idx].text += "\n```"
                    }
                }
                let message = "No response for \(Int(self.inactivityLimit / 60)) minutes — request cancelled."
                self.handleRunInterruption(
                    errorText: message, end: TurnEnd(reason: .timedOut, code: Self.watchdogCode, message: message))
            }
        }
    }

    func handle(_ event: BackendEvent) {
        armWatchdog()
        if case .textDelta = event {} else if let line = deltaStream.log.flush() { Log.write(line) }
        noteSteeringReceipts(event)
        switch event {
        case .inputRequired(let request):
            receiveInput(request)
        case .textDelta(var delta):
            if !delta.isEmpty { turnProfiler?.token() }
            if contextCheckpoint != nil { noteContextCheckpoint(text: delta) }
            if let line = deltaStream.log.line(for: delta, now: ProcessInfo.processInfo.systemUptime) { Log.write(line) }
            deltaStream.coalescing = true
            defer { deltaStream.coalescing = false }
            pauseDeliveryAwaitingResume = false
            acknowledgeSteeringIfNeeded()
            if let idx = messages.lastIndex(where: { $0.role == .assistant }) {
                if messages[idx].turnEnd != nil { messages[idx].turnEnd = nil } // the reply goes on after all
                // Text after a tool call starts its own paragraph, so notes and the answer
                // never share one (`workSplit` splits at paragraphs).
                if messages[idx].breaksBeforeText, !delta.isEmpty {
                    messages[idx].breaksBeforeText = false
                    let text = messages[idx].text
                    let newlines = text.reversed().prefix { $0 == "\n" }.count + delta.prefix { $0 == "\n" }.count
                    if !text.isEmpty, newlines < 2 { delta = String(repeating: "\n", count: 2 - newlines) + delta }
                }
                let priorOffset = appendStreamedText(delta, toMessageAt: idx)
                var eventSeq: UInt64?
                if !isPrivate && !isLocalPrivate {
                    eventSeq = RemoteSSEBroker.shared.publishTextDelta(
                        sessionID: id,
                        messageID: messages[idx].id,
                        delta: delta,
                        offset: priorOffset
                    )
                }
                recordOutput(
                    delta,
                    messageID: messages[idx].id,
                    author: messages[idx].author,
                    offset: priorOffset,
                    seq: isLocalPrivate ? nil : eventSeq
                )
            }
            if statusText != currentActivity?.title { statusText = currentActivity?.title }
        case .thinkingDelta(let delta):
            if !delta.isEmpty { turnProfiler?.token() }
            deltaStream.coalescing = true
            defer { deltaStream.coalescing = false }
            if let idx = messages.lastIndex(where: { $0.role == .assistant }),
               // Skip a block-separator landing at the top of a fresh
               // bubble (e.g. right after a mid-turn injection).
               !(messages[idx].thinking.isEmpty
                 && delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                messages[idx].appendThinking(delta)
                if !isPrivate && !isLocalPrivate {
                    let steps = ReasoningStep.steps(from: messages[idx].reasoningBlocks)
                    let title = steps.last?.title ?? "Thinking…"
                    RemoteSSEBroker.shared.publishThinkingSummary(
                        sessionID: id,
                        messageID: messages[idx].id,
                        stepNumber: max(1, steps.count),
                        title: title,
                        reasoningBytes: messages[idx].thinking.utf8.count
                    )
                }
            }
            let thinkingStatus = currentActivity?.title ?? "Thinking…"
            if statusText != thinkingStatus { statusText = thinkingStatus }
        case .status(let status):
            statusText = status
            if !isPrivate && !isLocalPrivate {
                RemoteSSEBroker.shared.publishStatus(
                    sessionID: id,
                    isStreaming: isStreaming,
                    status: status,
                    queuedCount: queued.count
                )
            }
            if BackgroundWaitStatus.isWaiting(status) {
                turnProfiler?.backgroundWait(true)
                // A new pause: the turn's own work is done and only background tasks remain.
                if !isWaitingOnBackgroundWatchers { pauseDeliveryAttempted.removeAll() }
                isWaitingOnBackgroundWatchers = true
                scheduleDeliveryAtPause()
            } else if BackgroundWaitStatus.isResuming(status) {
                turnProfiler?.backgroundWait(false)
                pauseDeliveryAwaitingResume = false
                isWaitingOnBackgroundWatchers = false
            }
        case .activity(let activity):
            turnProfiler?.activity(activity)
            noteContextCheckpoint(activity)
            pauseDeliveryAwaitingResume = false
            updateActivity(activity)
            dropWaitNoticesRead(by: activity)
            shell.mirror(activity)
            if let message = messages.last(where: { $0.activities.contains { $0.id == activity.id } }) {
                recordActivity(activity, messageID: message.id)
            }
            trackBuilds(activity)
            if !isLocalPrivate,
               (activity.state == .succeeded || activity.state == .failed),
               activity.toolName != "Cantrip hook",
               activity.toolName != "Cantrip LSP",
               postToolHookFiredIDs.insert(activity.id).inserted {
                let ctx = hookContext()
                let toolName = activity.toolName
                let cmd = activity.terminalCommand
                let files = activity.fileChanges.map(\.path)
                let exitCode = activity.state == .succeeded ? 0 : 1
                let summary = activity.outputTail ?? activity.output
                Task { @MainActor [weak self] in
                    let feedback = await Task.detached(priority: .utility) {
                        await CantripHookEngine.shared.runPostToolUseAsync(
                            context: ctx,
                            tool: toolName,
                            command: cmd,
                            files: files,
                            exitCode: exitCode,
                            summary: summary,
                            skipDuplicateLSP: true
                        )
                    }.value
                    if let feedback {
                        self?.updateActivity(ToolActivity(
                            id: "hook-post-\(UUID().uuidString)",
                            title: feedback.hasPrefix("[Cantrip LSP]") ? "LSP post-edit diagnostics" : "PostToolUse hook feedback",
                            toolName: feedback.hasPrefix("[Cantrip LSP]") ? "Cantrip LSP" : "Cantrip hook",
                            state: .succeeded,
                            input: toolName,
                            output: feedback,
                            fileChanges: []
                        ))
                    }
                }
            }
            statusText = currentActivity?.title ?? "Thinking…"
        case .usage(let usage):
            recordUsage(usage)
            noteContextCheckpoint(usage)
            updatePromptUsage { promptUsage, _ in promptUsage.apply(usage) }
        case .context(let context):
            turnProfiler?.context(context)
            noteContextCheckpoint(context)
            updatePromptUsage { $0.apply(context, typedCharacters: $1) }
            if isAttendedHomeOrFamiliar, let tokens = context.tokens { homeRepeated.observe(contextTokens: tokens) }
        case .approval(let approval):
            recordApproval(approval)
            if !isLocalPrivate {
                CantripHookEngine.shared.fireAsync(
                    event: .onApproval,
                    context: hookContext(),
                    tool: approval.tool,
                    decision: approval.decision,
                    decidedBy: approval.decidedBy
                )
            }
        case .backgroundWake(let ids):
            openBackgroundResultBubble(for: ids)
        case .commandFinished(let finished):
            guard !isLocalPrivate else { break }
            applyBuildUpdates(BuildTracker.updates(for: finished, in: messages))
            let idSet = Set(finished.ids)
            let matchedActivity = messages.reversed()
                .flatMap(\.activities)
                .first { idSet.contains($0.id) }
            let dedupeKey = matchedActivity?.id ?? finished.ids.first ?? UUID().uuidString
            if postToolHookFiredIDs.insert("cmd:\(dedupeKey)").inserted {
                let ctx = hookContext()
                let cmd = matchedActivity?.terminalCommand
                let exitCode = finished.exitCode
                let out = matchedActivity?.outputTail ?? matchedActivity?.output
                Task.detached(priority: .utility) {
                    _ = CantripHookEngine.shared.runPostToolUse(
                        context: ctx, tool: "shell", command: cmd, files: nil, exitCode: exitCode, summary: out
                    )
                }
            }
        case .heartbeat, .inputRead:
            break // armWatchdog() above is the point
        case .usageLimit(let report):
            reportedUsageLimit = report
        case .turnEnd(let end):
            turnEnd.note(end)
        case .turnContinues:
            continueForLateInput()
        case .processExit(let exit):
            recordBackendExit(exit)
            if exit.recovery != nil { statusText = "Starting a new session…" }
        case .done:
            let end = turnEnd.finish()
            reportedUsageLimit = nil
            isWaitingOnBackgroundWatchers = false
            if !pendingInjections.isEmpty {
                turnEnd.note(end)
                deferredInjectionDone = true
                return
            }
            if let emptyTurn = emptyTurnFailure() {
                if end.reason != .finished { turnEnd.note(TurnEnd(reason: end.reason, code: end.code, message: emptyTurn)) }
                handle(.failure(emptyTurn))
                return
            }
            if continueAfterContextCheckpoint() { return }
            if let empty = emptyHomeReply(after: end) {
                turnEnd.note(empty)
                handle(.failure(empty.message))
                return
            }
            if continueWithCantripHomeCorrection() { return }
            requeueUnreadSteeringNotes()
            noteTurnEnd(end)
            turnProfiler?.backendDone()
            finalizeRunningActivities(as: .succeeded)
            let summary = messages.last(where: { $0.role == .assistant })?.text ?? ""
            if !isLocalPrivate {
                let ctx = hookContext()
                let generation = streamGeneration
                let finalizeAfterStopAndGate: @MainActor (Bool, String?) -> Void = { [weak self] stopPassed, stopReason in
                    guard let self, self.streamGeneration == generation else { return }
                    if !stopPassed {
                        CantripHookEngine.shared.fireAsync(
                            event: .onFailure,
                            context: ctx,
                            error: stopReason ?? "Blocked by Stop hook"
                        )
                        self.completeRun(status: "failed", summary: summary)
                        self.finishStream()
                        return
                    }
                    let handledByMainGate = self.runPostTurnMainTabGateIfNeeded(generation: generation) { [weak self] gatePassed in
                        guard let self, self.streamGeneration == generation else { return }
                        if gatePassed {
                            CantripHookEngine.shared.fireAsync(event: .onDone, context: ctx, summary: summary)
                            self.completeRun(status: "succeeded", summary: summary)
                        } else {
                            CantripHookEngine.shared.fireAsync(event: .onFailure, context: ctx, error: "Post-turn verification gate failed")
                            self.completeRun(status: "failed", summary: summary)
                        }
                        self.finishStream()
                    }
                    if !handledByMainGate {
                        CantripHookEngine.shared.fireAsync(event: .onDone, context: ctx, summary: summary)
                        self.completeRun(status: "succeeded", summary: summary)
                        self.finishStream()
                    }
                }
                if CantripHookEngine.shared.hasEnabledStopHooks {
                    Task { @MainActor [weak self] in
                        let stopRes = await Task.detached(priority: .utility) {
                            CantripHookEngine.shared.runStopGate(context: ctx, summary: summary)
                        }.value
                        guard let self, self.streamGeneration == generation else { return }
                        if stopRes.blocked {
                            let hookTitle = stopRes.hookName ?? stopRes.hookID ?? "Stop gate"
                            self.updateActivity(ToolActivity(
                                id: "hook-stop-\(UUID().uuidString)",
                                title: "Stop hook held: \(hookTitle)",
                                toolName: "Cantrip hook",
                                state: .failed,
                                input: nil,
                                output: stopRes.reason,
                                fileChanges: []
                            ))
                            finalizeAfterStopAndGate(false, stopRes.reason ?? "Blocked by Stop hook \(hookTitle)")
                        } else {
                            finalizeAfterStopAndGate(true, nil)
                        }
                    }
                    return
                }
                finalizeAfterStopAndGate(true, nil)
                return
            }
            completeRun(status: "succeeded", summary: summary)
            finishStream()
        case .failure(let message):
            isWaitingOnBackgroundWatchers = false
            // The message may never have reached the conversation: send Home's data whole next time.
            homeRepeated.reset(keepingConversation: true)
            if !isLocalPrivate {
                CantripHookEngine.shared.fireAsync(event: .onFailure, context: hookContext(), error: message)
            }
            handleRunInterruption(errorText: message, end: turnEnd.fail(message))
        }
    }

    /// Saves Home's blocks as soon as the backend finishes. When Cantrip refuses one for a
    /// reason a corrected block could fix, it asks the same backend once, inside this run and
    /// reply, so a weaker model or CLI still lands its task, record, handoff or artifact.
    func continueWithCantripHomeCorrection() -> Bool {
        guard isAttendedHomeOrFamiliar || isCantripHomeBackground, !isCantripHomeBackgroundLog else { return false }
        let canCorrect = !cantripHomeCorrectionSpent && !councilRunning && !isLocalPrivate && scopedDispatchAllowed()
            && currentRunID != nil && runningBackendKind != nil
        let failures = runCantripHomeBlockPass(lintBlocking: canCorrect)
        guard canCorrect, !failures.isEmpty, let kind = runningBackendKind,
              let index = messages.lastIndex(where: { $0.role == .assistant }) else {
            reportUnsavedHomeBlocks(failures)
            return false
        }
        cantripHomeCorrectionSpent = true
        cantripHomeHeldFailures = failures
        cantripHomeCorrection = (messages[index].id, messages[index].text)
        messages[index].text += "\n\n"
        Log.write("home: asking \(kind.rawValue) to correct \(failures.count) block(s): "
            + failures.map { "\($0.kind.rawValue): \($0.message.prefix(100))" }.joined(separator: "; "))
        let prompt = CantripHomeProtocol.correctionPrompt(failures)
        statusText = "Checking Home changes…"
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration
        let backend = backend(for: kind)
        (backend as? CantripHomeGuardedBackend)?.guardrailLabel = notificationTitle
        turnProfiler?.repair()
        turnProfiler?.dispatch()
        backend.send(
            BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: completedConversationTurns()),
            workdir: workdir
        ) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else {
                    if case .inputRequired(let request) = event { request.cancel() }
                    return
                }
                self.handle(event)
            }
        }
        return true
    }

}
