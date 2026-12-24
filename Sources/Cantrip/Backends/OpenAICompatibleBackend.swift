import Foundation

/// Streams chat completions from any OpenAI-compatible server
/// (vLLM, llama.cpp, Ollama, LM Studio…) — e.g. a locally hosted Hermes.
/// When "Act on my behalf" is enabled, exposes a `run_shell` function and
/// executes tool-call loops so the local model can act, not just chat.
final class OpenAICompatibleBackend: NSObject, Backend, URLSessionDataDelegate, CantripHomeGuardedBackend {
    /// Per-instance model override (council members run models different
    /// from the session's setting). Nil = use the configured model.
    var modelOverride: String?
    /// Replaces `settings.localSystemPrompt` for this instance (used by Full-Duplex Voice).
    var systemPromptOverride: String?
    /// When true, exposes only voice-safe read-only MCP tools (no `run_shell`).
    var voiceReadOnlyMCPTools = false
    /// When true, keeps multi-turn message history across `send` calls (used by Full-Duplex Voice).
    var preservesHistoryAcrossTurns = false
    /// The server's base URL for this run instead of the Local Model setting (Privacy Gate local routes).
    var baseURLOverride: String?
    /// A hard input budget for this run (the Privacy Gate's local route): older tool output is left
    /// out first, and the run stops rather than overflow the model's window.
    var contextBudgetTokens: Int?
    /// Earlier-turn messages at the start of `history` (the budget may drop them).
    private var replayedMessages = 0
    private var foldReads = false
    private var previewQuery: String?
    private var successfulCalls = Set<String>()
    private var usageReported = false
    /// Read-only instance (council advisors): no tool loop, regardless
    /// of global autonomy.
    var readOnly = false
    /// A Home shadow run (CantripHomeShadow): only its read-only tools, never the shell, its own
    /// step cap and result size; every call is counted.
    var shadow: (tools: CantripHomeShadowTools, run: CantripHomeShadowRun)?
    /// A shadow run's reply text so far (all steps), checked for record changes at the end.
    private var shadowReplyText = ""
    private let settings = AppSettings.shared
    private var history: [[String: Any]] = []
    private var task: URLSessionDataTask?
    private var urlSession: URLSession!
    private var onEvent: ((BackendEvent) -> Void)?
    private var assistantAccumulator = ""
    private var sseBuffer = ""
    private var finishReason: String?
    /// The server said its reply is complete (`[DONE]`; `finishReason` says it too).
    private var streamDone = false
    /// The start of an error answer's body, which says what the server refused.
    private var errorBody = Data()
    /// This turn has shown text, so a later message in it starts a new paragraph.
    private var turnHasText = false
    /// Tool-call fragments accumulated across SSE deltas, keyed by index.
    private var pendingToolCalls: [Int: (id: String, name: String, arguments: String)] = [:]
    private var iterations = 0
    private let maxIterations = 6

    override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    private var currentWorkdir = NSHomeDirectory()
    private let guardrailLock = NSLock()
    private var storedGuardrail: CantripHomeGuardrail?
    private var storedGuardrailLabel = "Cantrip Home"
    private var approvedScopes: Set<String> = []

    var tabID: UUID?
    var guardrail: CantripHomeGuardrail? {
        get { guardrailLock.withLock { storedGuardrail } }
        set { guardrailLock.withLock { storedGuardrail = newValue } }
    }

    var guardrailLabel: String {
        get { guardrailLock.withLock { storedGuardrailLabel } }
        set { guardrailLock.withLock { storedGuardrailLabel = newValue } }
    }

    func send(
        _ request: BackendRequest,
        workdir: String,
        onEvent: @escaping (BackendEvent) -> Void
    ) {
        cancel()
        self.onEvent = onEvent
        self.currentWorkdir = workdir
        foldReads = request.compactReplay
        previewQuery = request.reduceToolResults && shadow == nil && !voiceReadOnlyMCPTools ? request.userMessage : nil
        successfulCalls.removeAll()
        iterations = 0
        shadowReplyText = ""
        turnHasText = false
        guardrailLock.withLock { approvedScopes = [] }
        if !preservesHistoryAcrossTurns || history.isEmpty {
            history = (request.replay ?? ConversationContextBuilder.chatMessages(
                for: request.userMessage,
                turns: request.previousTurns
            )).map {
                ["role": $0.role, "content": $0.content]
            }
            replayedMessages = history.count
        } else if history.count > 24 {
            history = Array(history.suffix(24))
        }
        history.append(["role": "user", "content": request.prompt])
        onEvent(.status("Thinking…"))
        startRequest()
    }

    static func tools() -> [[String: Any]] {
        [[
            "type": "function",
            "function": [
                "name": "run_shell",
                "description": "Run a zsh command on the user's Mac and return stdout+stderr. Use for opening apps (open -a Name), reading/writing files, fetching URLs (curl), and system queries.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "command": ["type": "string", "description": "The shell command to run"]
                    ],
                    "required": ["command"],
                ],
            ],
        ]] + MCPManager.shared.openAITools()
    }

    static let leftOut = "[Earlier tool output left out to stay within the local model's context.]"

    /// Fits a run's messages in `budget` tokens: older tool output goes first (the two latest stay),
    /// then the oldest of the `replayed` earlier-turn messages before the run's own request. False
    /// when even that isn't enough.
    static func fit(_ history: inout [[String: Any]], budget: Int, replayed: inout Int) -> Bool {
        func size() -> Int {
            history.reduce(0) { total, message in
                let content = message["content"] as? String ?? ""
                let calls = message["tool_calls"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }.map { $0.count / 3 } ?? 0
                return total + HomeLocalProfile.estimate(content) + calls + 4
            }
        }
        let tools = history.indices.filter { history[$0]["role"] as? String == "tool" }
        for index in tools.dropLast(2) where size() > budget {
            history[index]["content"] = leftOut
        }
        while size() > budget, replayed > 0 {
            history.removeFirst()
            replayed -= 1
            // A replayed tool result can't outlive the call before it.
            while replayed > 0, history.first?["role"] as? String == "tool" {
                history.removeFirst()
                replayed -= 1
            }
        }
        return size() <= budget
    }

    private func startRequest() {
        usageReported = false
        assistantAccumulator = ""
        sseBuffer = ""
        finishReason = nil
        streamDone = false
        errorBody = Data()
        pendingToolCalls = [:]

        let base = (baseURLOverride ?? settings.localBaseURL).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: base + "/chat/completions") else {
            end(.unknown, failure: "Invalid base URL: \(baseURLOverride ?? settings.localBaseURL)")
            return
        }

        var messages: [[String: Any]] = []
        var system = (systemPromptOverride ?? settings.localSystemPrompt).trimmingCharacters(in: .whitespacesAndNewlines)
        if let extra = shadow?.run.config.instructions.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            system = system.isEmpty ? extra : system + "\n\n" + extra
        }
        if !system.isEmpty {
            messages.append(["role": "system", "content": system])
        }
        var tools: [[String: Any]]
        if let shadow {
            tools = shadow.tools.openAITools()
        } else if voiceReadOnlyMCPTools {
            tools = MCPManager.shared.openAITools().filter { entry in
                guard let fn = entry["function"] as? [String: Any],
                      let name = fn["name"] as? String else { return false }
                let req = CantripHomeActionRequest(claudeTool: name, input: [:])
                return DuplexVoiceToolPolicy.denial(for: req) == nil
            }
        } else {
            if settings.allowActions && !readOnly {
                var base = Self.tools()
                if CopilotBackend.enablesPostEditDiagnostics(
                    allowTools: true,
                    readOnly: readOnly,
                    guardrail: guardrail,
                    tabID: tabID
                ) {
                    base += LSPBridge.openAITools
                }
                tools = base
            } else {
                tools = []
            }
        }
        if shadow?.run.config.recordsTool == true { tools.append(CantripHomeShadowRun.recordsToolSchema) }
        if shadow?.run.config.memoryTools == true { tools += CantripHomeShadowRun.memoryToolSchemas }
        let pruned = ToolOutputPruner.pruneOpenAIMessages(
            &history,
            keepRecentTurns: ToolOutputPruner.activeTurnWindow,
            thresholdBytes: ToolOutputPruner.staleByteThreshold
        )
        if pruned.compactedCount > 0 {
            Log.write("local run: compacted \(pruned.compactedCount) stale tool output(s) (saved \(pruned.bytesSaved) bytes)")
        }
        if let budget = contextBudgetTokens {
            let fixed = HomeLocalProfile.estimate(system)
                + HomeLocalProfile.estimate(String(decoding: (try? JSONSerialization.data(withJSONObject: tools)) ?? Data(), as: UTF8.self))
            let before = (history.count, history.filter { $0["content"] as? String == Self.leftOut }.count)
            guard Self.fit(&history, budget: budget - fixed, replayed: &replayedMessages) else {
                Log.write("local run: over its \(budget)-token budget even after leaving out earlier output; stopped")
                end(.contextFull, failure: "This local run reached its \(budget)-token budget for the model's window. Nothing was sent to a cloud model.")
                return
            }
            let leftOut = history.filter { $0["content"] as? String == Self.leftOut }.count - before.1
            if leftOut > 0 || history.count < before.0 {
                Log.write("local run: left out \(leftOut) earlier tool outputs and \(before.0 - history.count) earlier messages to stay within \(budget) tokens")
            }
        }
        messages += history
        if foldReads || previewQuery != nil {
            _ = ToolOutputPruner.foldRepeatedReads(&messages, successful: successfulCalls)
        }
        let resultBytes = messages.filter { $0["role"] as? String == "tool" }
            .reduce(0) { $0 + (($1["content"] as? String)?.utf8.count ?? 0) }
        let schemaBytes = try? JSONSerialization.data(withJSONObject: tools).count
        onEvent?(.context(BackendContextUsage(
            replayCharacters: history.dropLast().reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) },
            schemaBytes: tools.isEmpty ? 0 : schemaBytes, toolResultBytes: resultBytes)))

        var body: [String: Any] = [
            "model": modelOverride ?? settings.localModel,
            "messages": messages,
            "stream": true,
            // Servers count a streamed reply's tokens only when asked.
            "stream_options": ["include_usage": true],
        ]
        if !tools.isEmpty { body["tools"] = tools }
        if let shadow {
            let config = shadow.run.config
            if !config.priority.isEmpty { body["priority"] = config.priority }
            if let temperature = config.temperature { body["temperature"] = temperature }
            if !config.reasoningEffort.isEmpty { body["reasoning_effort"] = config.reasoningEffort }
            shadow.run.saveRequest(body)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = settings.localAPIKey.trimmingCharacters(in: .whitespaces)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        task = urlSession.dataTask(with: request)
        task?.resume()
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func terminateProcessForShutdown(graceSeconds: TimeInterval = 0.5) {
        onEvent = nil
        cancel()
    }

    func reset() {
        cancel()
        history.removeAll()
    }

    // MARK: - URLSessionDataDelegate (SSE parsing)

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let http = dataTask.response as? HTTPURLResponse, http.statusCode >= 400 {
            if errorBody.count < 65_536 { errorBody.append(data) }
            return
        }
        guard let chunk = String(data: data, encoding: .utf8) else { return }
        sseBuffer += chunk
        while let range = sseBuffer.range(of: "\n") {
            let line = String(sseBuffer[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            sseBuffer.removeSubrange(..<range.upperBound)
            handleSSELine(line)
        }
    }

    private func handleSSELine(_ line: String) {
        guard line.hasPrefix("data:") else { return }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { streamDone = true; return }
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let usage = obj["usage"] as? [String: Any], !usageReported {
            let input = usage["prompt_tokens"] as? Int
            let output = usage["completion_tokens"] as? Int
            let cached = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
            if input != nil || output != nil {
                usageReported = true
                shadow?.run.noteUsage(prompt: input ?? 0, completion: output ?? 0)
                onEvent?(.usage(BackendUsage(backend: BackendKind.localModel.rawValue, costUSD: 0,
                                             inputTokens: input ?? 0, outputTokens: output ?? 0,
                                             cachedInputTokens: cached ?? 0, reportsInput: input != nil,
                                             reportsOutput: output != nil, reportsCached: cached != nil)))
            }
        }
        guard let choices = obj["choices"] as? [[String: Any]], let first = choices.first else { return }
        if let reason = first["finish_reason"] as? String { finishReason = reason }
        guard let delta = first["delta"] as? [String: Any] else { return }
        if let content = delta["content"] as? String, !content.isEmpty {
            if assistantAccumulator.isEmpty, turnHasText { onEvent?(.textDelta("\n\n")) }
            turnHasText = true
            assistantAccumulator += content
            onEvent?(.textDelta(content))
        }
        // Reasoning-model thinking (DeepSeek-style `reasoning_content`,
        // some servers use `reasoning`). Display-only; not fed back into
        // history on tool loops.
        if let reasoning = (delta["reasoning_content"] ?? delta["reasoning"]) as? String,
           !reasoning.isEmpty {
            onEvent?(.thinkingDelta(reasoning))
        }
        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
            for call in toolCalls {
                let index = call["index"] as? Int ?? 0
                var entry = pendingToolCalls[index] ?? (id: "", name: "", arguments: "")
                if let id = call["id"] as? String { entry.id = id }
                if let function = call["function"] as? [String: Any] {
                    if let name = function["name"] as? String { entry.name += name }
                    if let args = function["arguments"] as? String { entry.arguments += args }
                }
                pendingToolCalls[index] = entry
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { self.task = nil }
        if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                end(.cancelled)
            } else {
                let error = error as NSError
                let end = TurnEnd.stated(TurnEnd.reason(error), code: "\(error.domain)/\(error.code)", message: error.localizedDescription)
                BackendEvent.ending(end, failure: end.message).forEach { onEvent?($0) }
            }
            return
        }
        if let http = task.response as? HTTPURLResponse, http.statusCode >= 400 {
            let detail = Self.errorMessage(in: errorBody).map { ": \($0)" } ?? ""
            let end = Self.turnEnd(httpStatus: http.statusCode, body: errorBody, message: "Server returned HTTP \(http.statusCode)\(detail)")
            BackendEvent.ending(end, failure: end.message).forEach { onEvent?($0) }
            return
        }
        if !sseBuffer.isEmpty { // a last line without its newline
            let line = sseBuffer.trimmingCharacters(in: .whitespaces)
            sseBuffer = ""
            handleSSELine(line)
        }
        // A stream cut off mid-reply is never a finished answer, nor a tool call to run.
        guard streamDone || finishReason != nil else {
            end(.crashed, failure: "The local server's stream ended unexpectedly, before the reply was finished.")
            return
        }

        // Tool-call turn: execute and loop.
        if !pendingToolCalls.isEmpty, finishReason == "tool_calls" || assistantAccumulator.isEmpty {
            executeToolCallsAndContinue()
            return
        }

        shadowReplyText += assistantAccumulator
        if let shadow, shadow.run.config.validateRecords, !shadow.run.corrected {
            let problems = shadow.run.validate(shadowReplyText)
            if !problems.isEmpty {
                // One correction round, as saving would refuse them in a real run.
                shadow.run.corrected = true
                shadowReplyText = ""
                history.append(["role": "assistant", "content": assistantAccumulator])
                history.append(["role": "user", "content": CantripHomeShadowRun.correctionMessage(problems)])
                onEvent?(.textDelta("\n\n" + CantripHomeShadowRun.correctionMarker + "\n\n"))
                onEvent?(.status("Correcting record changes…"))
                startRequest()
                return
            }
        }
        if !assistantAccumulator.isEmpty {
            history.append(["role": "assistant", "content": assistantAccumulator])
        }
        BackendEvent.ending(.finished(finishReason)).forEach { onEvent?($0) }
    }

    /// Ends the turn for a reason Cantrip itself knows.
    private func end(_ reason: TurnEnd.Reason, failure: String? = nil) {
        BackendEvent.ending(TurnEnd(reason: reason, message: failure ?? ""), failure: failure).forEach { onEvent?($0) }
    }

    /// Why a refused request was refused: the error's own code or type, else the HTTP status.
    static func turnEnd(httpStatus: Int, body: Data, message: String) -> TurnEnd {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = object?["error"] as? [String: Any]
        let codes = [error?["code"], error?["type"]].compactMap { $0 as? String }
        let known: [String: TurnEnd.Reason] = [
            "insufficient_quota": .usageLimit, "context_length_exceeded": .contextFull, "model_not_found": .modelUnavailable,
            "content_policy_violation": .refusal, "content_filter": .refusal,
        ]
        let stated = codes.first { known[$0] != nil }
        return .stated(stated.flatMap { known[$0] }, httpStatus: httpStatus, code: stated, message: message)
    }

    /// What an error answer says, in the shapes OpenAI-compatible servers use.
    static func errorMessage(in body: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        let nested = object["error"] as? [String: Any]
        let message = [nested?["message"], object["error"], object["message"], object["detail"]].lazy.compactMap { $0 as? String }.first
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : String(trimmed.prefix(600))
    }

    // MARK: - Tool execution loop

    private func executeToolCallsAndContinue() {
        guard settings.allowActions || shadow != nil || voiceReadOnlyMCPTools else {
            end(.denied, failure: "Model requested tool use, but \"Act on my behalf\" is off.")
            return
        }
        iterations += 1
        let cap = shadow?.run.config.maxSteps ?? maxIterations
        guard iterations <= cap else {
            end(.turnLimit, failure: "Tool loop exceeded \(cap) iterations — stopping.")
            return
        }
        shadow?.run.noteStep()
        shadowReplyText += assistantAccumulator

        let calls = pendingToolCalls.sorted { $0.key < $1.key }.map(\.value)
        // Record the assistant turn that requested the tools.
        var assistantMessage: [String: Any] = ["role": "assistant"]
        assistantMessage["content"] = assistantAccumulator.isEmpty ? NSNull() : assistantAccumulator
        assistantMessage["tool_calls"] = calls.map { call in
            ["id": call.id, "type": "function",
             "function": ["name": call.name, "arguments": call.arguments]] as [String: Any]
        }
        history.append(assistantMessage)

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for call in calls {
                let command = (try? JSONSerialization.jsonObject(
                    with: Data(call.arguments.utf8)) as? [String: Any])?["command"] as? String
                let activity = ToolActivityFactory.start(
                    id: call.id.isEmpty ? UUID().uuidString : call.id,
                    toolName: call.name,
                    arguments: ["command": command ?? call.arguments])
                self.onEvent?(.activity(activity))

                let output: String
                let success: Bool
                var modelOutput: String?
                if let shadow = self.shadow {
                    // Only the shadow run's read-only tools; nothing else, not even the shell.
                    let args = (try? JSONSerialization.jsonObject(
                        with: Data(call.arguments.utf8)) as? [String: Any]) ?? [:]
                    let config = shadow.run.config
                    let result: (output: String, success: Bool, allowed: Bool)
                    if config.guards, let earlier = shadow.run.repeatedCall(call.name, arguments: args, step: self.iterations) {
                        result = ("You already made this exact call (step \(earlier)); its result is above. Don't repeat "
                                  + "calls: use what you have, try a different search, or write your answer.", false, true)
                    } else if call.name == CantripHomeShadowRun.recordsToolName && config.recordsTool {
                        result = (shadow.run.recordsTool(args), true, true)
                    } else if CantripHomeShadowRun.memoryToolNames.contains(call.name) && config.memoryTools {
                        let vault = URL(fileURLWithPath: (self.settings.memoryPath as NSString).expandingTildeInPath)
                        result = (CantripHomeShadowRun.memoryTool(call.name, arguments: args, vault: vault), true, true)
                    } else {
                        result = shadow.tools.call(call.name, arguments: args)
                    }
                    shadow.run.noteToolCall(call.name, allowed: result.allowed)
                    shadow.run.recordToolCall(call.name, arguments: args, output: result.output,
                                              success: result.success, allowed: result.allowed)
                    (output, success) = (result.output, result.success)
                } else {
                    let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: self.tabID, workdir: self.currentWorkdir).effectiveMode
                    let check = self.guardrailAndHookCheck(for: call.name, command: command, arguments: call.arguments, sandboxMode: sandboxMode)
                    let lspPrefix = "mcp__\(LSPBridge.serverName)__"
                    if let refusal = check.refusal {
                        (output, success) = (refusal, false)
                    } else if call.name.hasPrefix(lspPrefix) {
                        let toolName = String(call.name.dropFirst(lspPrefix.count))
                        let args = (try? JSONSerialization.jsonObject(
                            with: Data(call.arguments.utf8)) as? [String: Any]) ?? [:]
                        let hello = MCPRelay.Hello(
                            server: LSPBridge.serverName,
                            tab: self.tabID?.uuidString,
                            backend: BackendKind.localModel.rawValue
                        )
                        let (lspText, isError) = await LSPMCPHost.shared.callTool(toolName, arguments: args, hello: hello)
                        output = check.additionalContext.map { "\(lspText)\n\n[Cantrip hook]\n\($0)" } ?? lspText
                        success = !isError
                    } else if call.name == "run_shell", let effectiveCmd = check.updatedCommand ?? command, !effectiveCmd.isEmpty {
                        var execution: ProcessRunner.Result?
                        let (rawOut, ok) = Self.runShell(effectiveCmd, cwd: self.currentWorkdir, tabID: self.tabID,
                                                       sandboxMode: sandboxMode) { execution = $0 }
                        var combined = check.additionalContext.map { "\(rawOut)\n\n[Cantrip hook]\n\($0)" } ?? rawOut
                        if ok, CopilotBackend.enablesPostEditDiagnostics(
                            allowTools: true,
                            readOnly: self.readOnly,
                            guardrail: self.guardrail,
                            tabID: self.tabID
                        ) {
                            let touched = LSPPostEditDiagnostics.extractShellModifiedSourcePaths(command: effectiveCmd)
                            if !touched.isEmpty,
                               let lspNotes = await LSPPostEditDiagnostics.shared.collect(
                                   workspace: self.currentWorkdir,
                                   tabKind: "regular",
                                   tool: "edit",
                                   files: touched,
                                   tabID: self.tabID,
                                   sandboxMode: sandboxMode
                               ) {
                                combined += "\n\n[Cantrip LSP]\n\(lspNotes)"
                            }
                        }
                        output = combined
                        success = ok
                        if let query = self.previewQuery, !sandboxMode.isActive, let execution {
                            let cap = execution.output.count >= 1_000_000 ? "[Process capture limit reached; result may be incomplete.]\n" : ""
                            modelOutput = cap + ModelToolResult.shell(rawOut, command: effectiveCmd, exit: execution.status, query: query)
                                + combined.dropFirst(rawOut.count)
                            if ok, cap.isEmpty, check.updatedCommand == nil, check.additionalContext == nil,
                               combined == rawOut, ToolOutputPruner.isFileRead(arguments: call.arguments) {
                                self.successfulCalls.insert(call.id)
                            }
                        }
                    } else if call.name.hasPrefix("mcp__") {
                        let args = (try? JSONSerialization.jsonObject(
                            with: Data(call.arguments.utf8)) as? [String: Any]) ?? [:]
                        let (rawOut, ok) = MCPManager.shared.call(call.name, arguments: args)
                        output = check.additionalContext.map { "\(rawOut)\n\n[Cantrip hook]\n\($0)" } ?? rawOut
                        success = ok
                    } else {
                        output = "Unknown tool or missing command"
                        success = false
                    }
                }
                let maxBytes = self.shadow?.run.config.resultCharacters ?? 4_000
                let content = modelOutput ?? ToolOutputPruner.guardrailActiveOutput(
                    output, toolName: call.name, maxBytes: maxBytes).text
                if success && content == output && call.name != "run_shell" { self.successfulCalls.insert(call.id) }
                self.history.append(["role": "tool",
                                     "tool_call_id": call.id,
                                     "content": content])
                self.onEvent?(.activity(ToolActivityFactory.complete(
                    activity, id: activity.id, success: success, output: output)))
            }
            if let shadow = self.shadow, shadow.run.config.guards, self.iterations == shadow.run.config.maxSteps - 10 {
                self.history.append(["role": "user", "content": CantripHomeShadowRun.stepsLeftNote])
            }
            self.onEvent?(.status("Thinking…"))
            self.startRequest()
        }
    }

    /// Checks a tool call with Cantrip's agent policy + host PreToolUse hooks (and Home's rules in Home),
    /// waiting for the user when it asks. Returns refusal text or an optional safe rewritten command/context.
    private func guardrailAndHookCheck(for name: String, command: String?, arguments: String, sandboxMode: WorkspaceSandboxMode)
        -> (refusal: String?, updatedCommand: String?, additionalContext: String?)
    {
        guard guardrail != nil || sandboxMode.isActive || AgentPolicyGate.enforcesEverywhere || CantripHookEngine.shared.hasEnabledPreToolHooks else { return (nil, nil, nil) }
        let request: CantripHomeActionRequest
        if name == "run_shell" {
            request = .shell(command ?? "")
        } else if name.hasPrefix("mcp__") {
            request = .init(claudeTool: name, input: [:])
        } else {
            return (nil, nil, nil)
        }
        let hookCtx = CantripHookContext(
            tabID: tabID,
            workdir: currentWorkdir,
            backend: BackendKind.localModel.rawValue,
            tabKind: guardrail != nil ? "home" : "regular"
        )
        let evaluation = AgentPolicyGate.decideWithHooks(
            request, guardrail: guardrail, approval: .ask,
            label: guardrailLabel, workdir: currentWorkdir,
            context: WorkspaceSandboxRuntimeRegistry.shared.policyContext(for: tabID, workdir: currentWorkdir),
            privacy: PrivacyRunRestrictions.restriction(for: self),
            agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
            consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID),
            hookContext: hookCtx
        )
        switch evaluation.outcome {
        case .allow:
            return (nil, evaluation.updatedCommand, evaluation.additionalContext)
        case .prompt:
            guard sandboxMode.isActive else {
                return (nil, evaluation.updatedCommand, evaluation.additionalContext)
            }
            let done = DispatchSemaphore(value: 0)
            var approved = false
            var answered: InputRequestAnswer.Decision = .cancel
            let action = command ?? name
            let pending = BackendInputRequest(
                kind: .approval,
                source: "Local Model (\(sandboxMode.displayName))",
                title: "Allow \(name) in \(sandboxMode.displayName)?",
                detail: String(action.prefix(2_000))
            ) { answer in
                answered = answer.decision
                approved = answer.decision == .approve
                done.signal()
            }
            onEvent?(.inputRequired(pending))
            if done.wait(timeout: .now() + 610) == .timedOut { pending.cancel() }
            if approved {
                return (nil, evaluation.updatedCommand, evaluation.additionalContext)
            }
            return (AgentPolicyGate.declined(action, answered: answered == .deny), nil, nil)
        case .deny(let reason, let by):
            onEvent?(.activity(AgentPolicyGate.denialActivity(request, reason: reason, by: by)))
            return (reason, nil, evaluation.additionalContext)
        case .ask(let title, let detail, let scope, let source, let action):
            if guardrailLock.withLock({ approvedScopes.contains(scope) }) {
                return (nil, evaluation.updatedCommand, evaluation.additionalContext)
            }
            let done = DispatchSemaphore(value: 0)
            var approved = false
            var answered: InputRequestAnswer.Decision = .cancel
            let pending = BackendInputRequest(kind: .approval, source: source, title: title, detail: detail) { answer in
                answered = answer.decision
                approved = answer.decision == .approve
                done.signal()
            }
            Log.write("policy: asking the user before \(action)")
            onEvent?(.inputRequired(pending))
            if done.wait(timeout: .now() + 610) == .timedOut { pending.cancel() }
            if approved {
                guardrailLock.withLock { _ = approvedScopes.insert(scope) }
                return (nil, evaluation.updatedCommand, evaluation.additionalContext)
            }
            return (AgentPolicyGate.declined(action, answered: answered == .deny), nil, nil)
        }
    }

    static func runShell(
        _ command: String,
        cwd: String,
        tabID: UUID? = nil,
        sandboxMode: WorkspaceSandboxMode = .off,
        completed: ((ProcessRunner.Result) -> Void)? = nil
    ) -> (String, Bool) {
        Log.write("hermes tool: \(command.prefix(120)) [sandbox=\(sandboxMode.rawValue)]")
        let result: ProcessRunner.Result
        do {
            if sandboxMode.isActive {
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: "/bin/zsh",
                    arguments: ["-c", command],
                    baseEnvironment: ProcessInfo.processInfo.environment,
                    workspace: cwd,
                    mode: sandboxMode,
                    tabID: tabID,
                    backend: .localModel
                )
                defer { wrapped.materializedProfile.cleanup() }
                WorkspaceSandboxRuntimeRegistry.shared.markVerified(
                    tabID: tabID,
                    mode: sandboxMode,
                    profileDigest: wrapped.materializedProfile.profile.sha256
                )
                result = try ProcessRunner.run(
                    wrapped.executableURL.path,
                    wrapped.arguments,
                    environment: wrapped.environment,
                    directory: URL(fileURLWithPath: wrapped.materializedProfile.profile.workspaceRealPath),
                    errorOutput: .merge,
                    timeout: 120,
                    outputLimit: 1_000_000
                )
            } else {
                // 120s cap so a hung command can't wedge the loop; the model sees the first 4,000 characters.
                result = try ProcessRunner.run("/bin/zsh", ["-l", "-c", command], directory: URL(fileURLWithPath: cwd),
                                               errorOutput: .merge, timeout: 120, outputLimit: 1_000_000)
            }
        } catch {
            // Fail closed: never silently fall back to unsandboxed execution on sandbox failure.
            return ("Failed to launch\(sandboxMode.isActive ? " inside Seatbelt sandbox (fail-closed)" : ""): \(error.localizedDescription)", false)
        }
        if result.timedOut { return ("Command timed out after 120s", false) }
        if sandboxMode.isActive,
           let violation = WorkspaceSandbox.detectViolation(
               output: result.text,
               exitCode: result.status,
               mode: sandboxMode,
               operation: "local-model run_shell"
           ) {
            WorkspaceSandboxRuntimeRegistry.shared.recordViolation(tabID: tabID, violation)
        }
        completed?(result)
        let trimmed = result.text
        return (trimmed.isEmpty ? "(no output, exit \(result.status))" : trimmed, result.status == 0)
    }
}

extension OpenAICompatibleBackend: CodeModePolicySource {
    var codeModePolicy: CodeModePolicy {
        CodeModePolicy(guardrail: guardrail, approval: .ask, label: guardrailLabel, workdir: currentWorkdir,
                       privacy: PrivacyRunRestrictions.restriction(for: self),
                       agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
                       consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID))
    }
}
